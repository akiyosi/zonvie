const std = @import("std");
const app_mod = @import("app.zig");
const App = app_mod.App;
const core = @import("zonvie_core");
const d3d11 = app_mod.d3d11;
const dwrite_d2d = app_mod.dwrite_d2d;
const c = app_mod.c;
const applog = app_mod.applog;
const builtin = @import("builtin");
const config_mod = app_mod.config_mod;

// Sub-module imports
const callbacks = @import("callbacks.zig");
const tabline_mod = @import("ui/tabbar.zig");
const messages = @import("ui/messages.zig");
const external_windows = @import("ui/external_windows.zig");
const scrollbar = @import("ui/scrollbar.zig");
const sidebar_caption = @import("ui/sidebar_caption.zig");
const caption_reveal = @import("ui/caption_reveal.zig");
const input = @import("input.zig");
const dialogs = @import("ui/dialogs.zig");
const drop_target = @import("ui/drop_target.zig");
const render_helpers = @import("render_pipeline_helpers.zig");
const split_plan = app_mod.split_plan;

/// The window draws its own caption (WM_NCCALCSIZE drops the native one):
/// the titlebar tabline, or a captionless window (sidebar_caption.zig).
fn customFrame(app: *const App) bool {
    return sidebar_caption.layout(app).removesNativeCaption();
}

/// Whether a left press at main-window client (x, y) outside the chrome is
/// taken before the editor, by a caption button or the scrollbar
/// (WM_LBUTTONDOWN's order): the editor's pointer shape is not shown there.
fn mainUiTakesPress(hwnd: c.HWND, app: *App, x: i32, y: i32) bool {
    if (sidebar_caption.takesPressAt(hwnd, app, x, y)) return true;
    var client: c.RECT = undefined;
    _ = c.GetClientRect(hwnd, &client);
    return scrollbar.takesPointerAt(app, scrollbar.mainBars(hwnd, app), client.right, client.bottom, x, y);
}

/// Hover reveal of the main window's self-drawn buttons. `source` is the
/// mouse message's kind, null for a leave notice. While a right sidebar pins
/// the buttons the state still follows the pointer, so it is current when
/// the pin lifts, but the unchanged band is not repainted.
fn updateMainCaptionReveal(hwnd: c.HWND, app: *App, source: ?caption_reveal.Source) void {
    if (!sidebar_caption.captionless(app)) return;
    const band_px = sidebar_caption.bandPx(app);
    const changed = caption_reveal.update(hwnd, &app.caption_buttons_revealed, band_px, source);
    if (changed and sidebar_caption.captionButtonsHoverGated(app)) sidebar_caption.repaint(hwnd, app);
}

/// dwData tag identifying a single-instance file-open message (see main.zig's
/// single-instance forwarding and the WM_COPYDATA handler below). 'ZONP': the
/// payload is a tab-per-file byte ('0'/'1') then NUL-separated raw paths. The
/// old 'ZONV' carried a client-escaped Ex command; a mismatched pair ignores
/// the other's message rather than running it.
pub const ZONVIE_COPYDATA_MAGIC: usize = 0x5A4F4E50;

/// HWND_TOPMOST / HWND_NOTOPMOST are ((HWND)-1) / ((HWND)-2); translate-c's
/// cast to HWND ([*c]HWND__, align 4) trips Zig's pointer alignment check.
/// Win32 USER handles are opaque values, never dereferenced, so redeclare
/// SetWindowPos with an align-agnostic insert-after pointer (same approach as
/// input.zig's IME overlay).
const HWND_TOPMOST_PTR: *const anyopaque = @ptrFromInt(std.math.maxInt(usize));
const HWND_NOTOPMOST_PTR: *const anyopaque = @ptrFromInt(std.math.maxInt(usize) - 1);
extern "user32" fn SetWindowPos(
    hWnd: c.HWND,
    hWndInsertAfter: ?*const anyopaque,
    X: c_int,
    Y: c_int,
    cx: c_int,
    cy: c_int,
    uFlags: c.UINT,
) callconv(.winapi) c.BOOL;

/// Add or remove WS_EX_TOPMOST on a decorated external window without moving,
/// resizing or activating it.
fn setExternalWindowTopmost(hwnd: c.HWND, topmost: bool) void {
    _ = SetWindowPos(
        hwnd,
        if (topmost) HWND_TOPMOST_PTR else HWND_NOTOPMOST_PTR,
        0,
        0,
        0,
        0,
        c.SWP_NOMOVE | c.SWP_NOSIZE | c.SWP_NOACTIVATE,
    );
}

/// Whether a drop on this target inserts a path rather than opening the file.
///
/// The drop target decides. `force_cmdline` comes from the external cmdline
/// window itself. Otherwise this is the main window: when the command line has
/// its own window the main window is purely the buffer and a drop here opens
/// the file, so only the built-in bottom row ([cmdline] external = false) makes
/// a drop mean "put the path here". The drag-time badge (ui/drop_target.zig)
/// reads the same answer, so what the pointer promises is what the drop does.
pub fn dropInsertsPath(app: *app_mod.App, force_cmdline: bool) bool {
    if (force_cmdline) return true;
    const corep = app.corep orelse return false;

    app.mu.lockUncancelable(core.clock.io());
    const has_external_cmdline = app.external_windows.contains(CMDLINE_GRID_ID);
    app.mu.unlock(core.clock.io());

    const mode_ptr: [*:0]const u8 = app_mod.zonvie_core_get_current_mode(corep);
    return core.frontend_rules.dropInsertsPath(std.mem.span(mode_ptr), has_external_cmdline, false);
}

pub fn handleDroppedFiles(app: *app_mod.App, hDrop: c.HDROP, force_cmdline: bool) void {
    const corep = app.corep orelse return;
    const file_count = c.DragQueryFileW(hDrop, 0xFFFFFFFF, null, 0);
    if (file_count == 0) return;

    // Cmdline insertion types "path1 path2 ..." escaped here. Opening goes
    // through the core with the paths as they are: the server escapes them
    // with its own fnameescape (this table missed `*`, and a `\` in a
    // Windows path is a separator to a Windows server, not an escape).
    var cmd_buf: [32768]u8 = undefined;
    var pos: usize = 0;
    var open_paths: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (open_paths.items) |p| app.alloc.free(p);
        open_paths.deinit(app.alloc);
    }

    const is_cmdline = dropInsertsPath(app, force_cmdline);

    var i: c.UINT = 0;
    while (i < file_count) : (i += 1) {
        const required_len = c.DragQueryFileW(hDrop, i, null, 0);
        if (required_len == 0) continue;

        const buf_len = required_len + 1;
        var stack_buf: [c.MAX_PATH + 1]c.WCHAR = undefined;
        const heap_buf = if (buf_len > stack_buf.len)
            std.heap.page_allocator.alloc(c.WCHAR, buf_len) catch continue
        else
            null;
        defer if (heap_buf) |hb| std.heap.page_allocator.free(hb);

        const path_buf = if (heap_buf) |hb| hb.ptr else &stack_buf;
        const len = c.DragQueryFileW(hDrop, i, path_buf, @intCast(buf_len));
        if (len == 0) continue;

        const wide_slice: []const u16 = @as([*]const u16, @ptrCast(path_buf))[0..len];

        var utf8_stack: [c.MAX_PATH * 4]u8 = undefined;
        const utf8_max = len * 4;
        const utf8_heap = if (utf8_max > utf8_stack.len)
            std.heap.page_allocator.alloc(u8, utf8_max) catch continue
        else
            null;
        defer if (utf8_heap) |hb| std.heap.page_allocator.free(hb);

        const utf8_dest = if (utf8_heap) |hb| hb else &utf8_stack;
        const utf8_len = std.unicode.utf16LeToUtf8(utf8_dest, wide_slice) catch continue;
        const utf8_path = utf8_dest[0..utf8_len];

        if (!is_cmdline) {
            const owned = app.alloc.dupe(u8, utf8_path) catch continue;
            open_paths.append(app.alloc, owned) catch {
                app.alloc.free(owned);
                continue;
            };
            continue;
        }

        // Space separator between paths, committed only with a path that
        // fits, so a refused path leaves no dangling separator.
        const sep: usize = if (pos > 0) 1 else 0;
        if (pos + sep >= cmd_buf.len) break;
        const esc = core.frontend_rules.escapePathForCmdline(cmd_buf[pos + sep ..], utf8_path, true) orelse break;
        if (sep == 1) cmd_buf[pos] = ' ';
        pos += sep + esc.len;
    }

    if (!is_cmdline) {
        // Normal/insert/visual mode: `:drop` them all.
        if (open_paths.items.len == 0) return;
        const ptrs = app.alloc.alloc([*]const u8, open_paths.items.len) catch return;
        defer app.alloc.free(ptrs);
        const lens = app.alloc.alloc(usize, open_paths.items.len) catch return;
        defer app.alloc.free(lens);
        for (open_paths.items, 0..) |p, k| {
            ptrs[k] = p.ptr;
            lens[k] = p.len;
        }
        app_mod.zonvie_core_drop_paths(corep, ptrs.ptr, lens.ptr, open_paths.items.len, 0);
        return;
    }
    if (pos == 0) return;
    // Insert paths at the cursor position.
    app_mod.zonvie_core_send_input(corep, &cmd_buf, @intCast(pos));
}

/// Open the paths a second instance forwarded: `payload[0]` is the tab-per-file
/// flag, the rest NUL-separated paths.
fn forwardedDropPaths(app: *App, corep: *app_mod.zonvie_core, payload: []const u8) void {
    const paths = payload[1..];
    const count = std.mem.count(u8, paths, "\x00") + 1;
    const ptrs = app.alloc.alloc([*]const u8, count) catch return;
    defer app.alloc.free(ptrs);
    const lens = app.alloc.alloc(usize, count) catch return;
    defer app.alloc.free(lens);
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, paths, 0);
    while (it.next()) |p| {
        if (p.len == 0) continue;
        ptrs[n] = p.ptr;
        lens[n] = p.len;
        n += 1;
    }
    if (n == 0) return;
    app_mod.zonvie_core_drop_paths(corep, ptrs.ptr, lens.ptr, n, @intFromBool(payload[0] == '1'));
}

// Load a system cursor by integer resource ID (avoids MAKEINTRESOURCE alignment issues with odd values)
const loadSystemCursor = input.loadSystemCursor;

fn messageTimerMilliseconds(timeout_ms: u32) c.UINT {
    return @min(timeout_ms, @as(u32, c.USER_TIMER_MAXIMUM));
}

// DWM titlebar immersive-dark-mode attribute. Defined locally so the code
// compiles against older mingw-w64 headers that may predate this constant.
//
// Officially documented as Windows 11 22000+ only (see DWMWINDOWATTRIBUTE).
// Works empirically on Windows 10 19041+ as well, which is what most
// Win32 dark-mode-aware apps rely on. On systems where the attribute is
// not supported, DwmSetWindowAttribute returns E_INVALIDARG and the
// titlebar simply stays at its default color — that failure is intentional
// and the HRESULT is discarded at every call site.
const DWMWA_USE_IMMERSIVE_DARK_MODE: c.DWORD = 20;

// HKEY_CURRENT_USER cannot be expressed as a Zig pointer constant: zig's
// comptime alignment check rejects the magic 0x80000001 sentinel because
// the underlying HKEY type is align(4). Bind RegGetValueW through @extern
// with a usize-typed hkey parameter — the Win64 ABI passes the pointer as
// an integer-sized register anyway.
const RegGetValueW_usizeFn = *const fn (
    hkey: usize,
    lpSubKey: ?[*:0]const u16,
    lpValue: ?[*:0]const u16,
    dwFlags: c.DWORD,
    pdwType: ?*c.DWORD,
    pvData: ?*anyopaque,
    pcbData: ?*c.DWORD,
) callconv(.winapi) c.LONG;

// Read the user's OS-wide app theme preference (Settings → Personalization
// → Colors → "Choose your mode"). Returns true if dark mode is selected,
// false otherwise (including when the registry value cannot be read).
//
// Microsoft's officially-recommended path is
// `Windows.UI.ViewManagement.UISettings.GetColorValue(UIColorType.Foreground)`
// through WinRT, but every Win32 dark-mode-aware app (Windows Terminal,
// VSCode's electron shell, Chromium) ends up reading this registry key
// directly because pulling in a WinRT activation for a one-bit query is
// disproportionate. `Personalize\AppsUseLightTheme` is a stable user-mode
// value on every supported Windows build, so the failure path here is
// effectively unreachable on a sane system; we still default to "light"
// to match the value's own missing-state semantics.
pub fn osAppThemeIsDark() bool {
    var apps_use_light_theme: c.DWORD = 1; // default light if read fails
    var data_size: c.DWORD = @sizeOf(c.DWORD);
    const subkey = std.unicode.utf8ToUtf16LeStringLiteral(
        "Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
    );
    const value = std.unicode.utf8ToUtf16LeStringLiteral("AppsUseLightTheme");
    const HKEY_CURRENT_USER: usize = 0x80000001;
    const reg_get_value_w: RegGetValueW_usizeFn = @extern(
        RegGetValueW_usizeFn,
        .{ .name = "RegGetValueW" },
    );
    _ = reg_get_value_w(
        HKEY_CURRENT_USER,
        subkey,
        value,
        c.RRF_RT_REG_DWORD,
        null,
        &apps_use_light_theme,
        &data_size,
    );
    return apps_use_light_theme == 0;
}

// UI-thread cached copy of `osAppThemeIsDark()`. The custom titlebar / tabline
// renderer (drawTablineContent) reads this on every WM_PAINT to pick its
// palette, so we MUST NOT call osAppThemeIsDark() (a registry syscall) from
// the paint hot path. The cache is refreshed by applyOsTitlebarTheme() and
// handleThemeReread(), which run only at initial bring-up, on theme-change
// notifications, and from the registry watcher.
//
// Only the UI thread reads/writes this; no synchronisation needed.
pub var g_os_dark_theme_cached: bool = false;

// Apply the user's OS light/dark theme preference to the DWM titlebar and
// refresh the cached dark-mode flag in the same call. Called from WM_CREATE
// (initial frame) and from theme-change handlers. Works regardless of
// ext-tabline state: the custom tabline (when ext-tabline=titlebar) covers
// the caption area itself, but the system min/max/close buttons, resize
// border, and alt-tab / window-switch chrome still come from DWM and follow
// this bit. HRESULT is ignored — pre-19041 Windows 10 builds simply no-op.
pub fn applyOsTitlebarTheme(hwnd: c.HWND) void {
    g_os_dark_theme_cached = osAppThemeIsDark();
    var dark_mode: c.BOOL = if (g_os_dark_theme_cached) 1 else 0;
    _ = c.DwmSetWindowAttribute(
        hwnd,
        DWMWA_USE_IMMERSIVE_DARK_MODE,
        &dark_mode,
        @sizeOf(c.BOOL),
    );
}

// Windows 11 22000+ caption colours; older builds return E_INVALIDARG and
// keep the theme colours, so the HRESULT is discarded like the one above.
const DWMWA_CAPTION_COLOR: c.DWORD = 35;
const DWMWA_TEXT_COLOR: c.DWORD = 36;

/// Applies caption_reveal.captionColors to a captioned top-level window.
/// External windows draw no title band yet: where the layout asks for one,
/// their native caption takes the band's colours instead. UI thread only.
pub fn applyCaptionColors(hwnd: c.HWND, app: *const App, layout: config_mod.Config.TitlebarLayout) void {
    var colors = caption_reveal.captionColors(layout.titleBand(), app.colorscheme_bg, app.colorscheme_fg);
    _ = c.DwmSetWindowAttribute(hwnd, DWMWA_CAPTION_COLOR, &colors.caption, @sizeOf(c.COLORREF));
    _ = c.DwmSetWindowAttribute(hwnd, DWMWA_TEXT_COLOR, &colors.text, @sizeOf(c.COLORREF));
}

// Win11 22H2+ system backdrop. Setting an acrylic backdrop makes window
// transparency show a frosted blur of what's behind, and DWM draws a drop
// shadow for the window — both of which a plain per-pixel-alpha borderless
// window cannot get (the shadow trick, DwmExtendFrameIntoClientArea with a
// real backdrop, otherwise renders an opaque frame behind the client and
// defeats transparency). HRESULT is ignored: pre-22H2 builds no-op.
const DWMWA_SYSTEMBACKDROP_TYPE: c.DWORD = 38;
const DWMSBT_TRANSIENTWINDOW: c_int = 3; // acrylic

// Enable the acrylic backdrop + sheet-of-glass frame extension so the backdrop
// fills the whole client and the window gets its shadow back. Call when blur is
// enabled (config [window] blur = true). Idempotent.
pub fn applyWindowBackdrop(hwnd: c.HWND) void {
    var backdrop: c_int = DWMSBT_TRANSIENTWINDOW;
    _ = c.DwmSetWindowAttribute(
        hwnd,
        DWMWA_SYSTEMBACKDROP_TYPE,
        &backdrop,
        @sizeOf(c_int),
    );
    // Sheet of glass: extend the (now acrylic) frame across the entire client.
    const margins = c.MARGINS{ .cxLeftWidth = -1, .cxRightWidth = -1, .cyTopHeight = -1, .cyBottomHeight = -1 };
    _ = c.DwmExtendFrameIntoClientArea(hwnd, &margins);
}

/// Clears WS_SYSMENU, and with it the caption buttons DWM draws. Idempotent.
fn dropSystemMenu(hwnd: c.HWND) void {
    const style: c.DWORD = @bitCast(@as(i32, @truncate(c.GetWindowLongPtrW(hwnd, c.GWL_STYLE))));
    if (style & c.WS_SYSMENU == 0) return;
    _ = c.SetWindowLongPtrW(hwnd, c.GWL_STYLE, @as(c.LONG_PTR, @as(i32, @bitCast(style & ~@as(c.DWORD, c.WS_SYSMENU)))));
    _ = c.SetWindowPos(hwnd, null, 0, 0, 0, 0, c.SWP_FRAMECHANGED | c.SWP_NOMOVE | c.SWP_NOSIZE | c.SWP_NOZORDER | c.SWP_NOACTIVATE);
}

// WM_SETTINGCHANGE dispatch helper for any top-level window that wants its
// DWM titlebar to follow the OS app theme. Returns true if the message was
// the "ImmersiveColorSet" broadcast and the theme was re-applied.
//
// "ImmersiveColorSet" is a de-facto broadcast string the Windows shell
// sends when the user toggles light/dark mode. It is NOT in the public
// WM_SETTINGCHANGE documentation — the officially-supported live-tracking
// path is `Windows.UI.ViewManagement.UISettings.ColorValuesChanged` through
// WinRT. We listen for it here because every Win32 dark-mode app does
// (Windows Terminal, Chromium, VSCode), and pair it with WM_THEMECHANGED
// (a documented Win32 message) via handleThemeChanged() so theme tracking
// still works if a future Windows build stops broadcasting the string.
//
// Performs a NUL-terminated wide-string compare so shorter lParam values
// like "intl" / "Policy" / "Environment" do not read past their NUL into
// adjacent memory. Skips windows without WS_CAPTION (caption-less popups
// such as ext-cmdline / popupmenu / msg overlays) since DwmSetWindowAttribute
// has nothing to colour for them.
pub fn handleImmersiveColorSet(hwnd: c.HWND, lParam: c.LPARAM) bool {
    if (lParam == 0) return false;
    const param_ptr: [*:0]const u16 = @ptrFromInt(@as(usize, @bitCast(lParam)));
    const expected = [_:0]u16{ 'I', 'm', 'm', 'e', 'r', 's', 'i', 'v', 'e', 'C', 'o', 'l', 'o', 'r', 'S', 'e', 't' };
    var i: usize = 0;
    while (i < expected.len) : (i += 1) {
        const got = param_ptr[i];
        if (got == 0 or got != expected[i]) return false;
    }
    if (param_ptr[expected.len] != 0) return false;
    const style: c.LONG = c.GetWindowLongW(hwnd, c.GWL_STYLE);
    if ((@as(c.DWORD, @bitCast(style)) & c.WS_CAPTION) == 0) return false;
    applyOsTitlebarTheme(hwnd);
    // ext-tabline=titlebar paints its own custom titlebar inside the client
    // area whose palette is picked from g_os_dark_theme_cached at paint
    // time. Force a repaint so the tabline texture is regenerated with the
    // new palette even if the registry-watcher path is unavailable.
    _ = c.InvalidateRect(hwnd, null, 0);
    return true;
}

// =========================================================================
// OS theme live-tracking (RegNotifyChangeKeyValue worker)
// =========================================================================
//
// Microsoft's officially-supported channel for color-mode change events is
// `UISettings.ColorValuesChanged` (WinRT). Adopting it would pull in COM
// activation and a runtimeobject link, which is heavy for a one-bit query.
// Instead we watch the underlying registry key the OS updates whenever the
// user toggles light/dark mode (`HKCU\Software\Microsoft\Windows\
// CurrentVersion\Themes\Personalize`) with `RegNotifyChangeKeyValue` — a
// stable, documented Win32 API. A single worker thread arms the
// notification with an async event, waits on (change_event, stop_event)
// via WaitForMultipleObjects, and posts WM_APP_THEME_REREAD to the main
// HWND on change. The UI-thread handler then re-applies the theme to every
// caption-bearing top-level window.
//
// Synchronisation contract: the worker only touches its own kernel handles
// and posts a Win32 message; it never enters rendering or input code. The
// UI thread owns DwmSetWindowAttribute calls.

var g_theme_watch_thread: ?c.HANDLE = null;
var g_theme_watch_stop_event: ?c.HANDLE = null;
var g_theme_watch_main_hwnd: c.HWND = null;

// HKEY-using extern bindings re-typed to usize for the same reason
// osAppThemeIsDark() needs: HKEY's align(4) trips zig's comptime check
// when we'd otherwise pass a sentinel pointer literal.
const RegOpenKeyExW_usizeFn = *const fn (
    hkey: usize,
    lpSubKey: ?[*:0]const u16,
    ulOptions: c.DWORD,
    samDesired: c.REGSAM,
    phkResult: *c.HKEY,
) callconv(.winapi) c.LONG;

fn themeWatchThread(_: ?*anyopaque) callconv(.winapi) c.DWORD {
    const main_hwnd = g_theme_watch_main_hwnd;
    if (main_hwnd == null) return 1;

    const HKEY_CURRENT_USER: usize = 0x80000001;
    const reg_open: RegOpenKeyExW_usizeFn = @extern(
        RegOpenKeyExW_usizeFn,
        .{ .name = "RegOpenKeyExW" },
    );
    const subkey = std.unicode.utf8ToUtf16LeStringLiteral(
        "Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
    );
    var hkey: c.HKEY = undefined;
    if (reg_open(HKEY_CURRENT_USER, subkey, 0, c.KEY_NOTIFY, &hkey) != c.ERROR_SUCCESS) {
        return 1;
    }
    defer _ = c.RegCloseKey(hkey);

    const change_event = c.CreateEventW(null, 1, 0, null);
    if (change_event == null) return 1;
    defer _ = c.CloseHandle(change_event);

    while (true) {
        _ = c.ResetEvent(change_event);
        const r = c.RegNotifyChangeKeyValue(
            hkey,
            0, // bWatchSubtree = FALSE
            c.REG_NOTIFY_CHANGE_LAST_SET,
            change_event,
            1, // fAsynchronous = TRUE
        );
        if (r != c.ERROR_SUCCESS) break;

        const stop_event = g_theme_watch_stop_event orelse break;
        var handles = [_]c.HANDLE{ change_event.?, stop_event };
        const wait_r = c.WaitForMultipleObjects(2, &handles, 0, c.INFINITE);
        if (wait_r == c.WAIT_OBJECT_0) {
            // Registry changed — ask the UI thread to re-apply. Do not call
            // DwmSetWindowAttribute from this thread; PostMessageW is the
            // only synchronisation point.
            _ = c.PostMessageW(main_hwnd, WM_APP_THEME_REREAD, 0, 0);
            continue;
        }
        // Stop signalled (WAIT_OBJECT_0 + 1) or wait failed — exit.
        break;
    }
    return 0;
}

pub fn startThemeWatcher(main_hwnd: c.HWND) void {
    if (g_theme_watch_thread != null) return; // already running
    g_theme_watch_main_hwnd = main_hwnd;
    g_theme_watch_stop_event = c.CreateEventW(null, 1, 0, null);
    if (g_theme_watch_stop_event == null) return;
    var tid: c.DWORD = 0;
    g_theme_watch_thread = c.CreateThread(
        null,
        0,
        themeWatchThread,
        null,
        0,
        &tid,
    );
    if (g_theme_watch_thread == null) {
        _ = c.CloseHandle(g_theme_watch_stop_event.?);
        g_theme_watch_stop_event = null;
    }
}

pub fn stopThemeWatcher() void {
    if (g_theme_watch_stop_event) |ev| {
        _ = c.SetEvent(ev);
    }
    if (g_theme_watch_thread) |th| {
        // Bounded wait — the worker only blocks in WaitForMultipleObjects,
        // which is woken by SetEvent above. Only close the kernel handles
        // once we have confirmed the worker has exited; closing a handle
        // that another thread is still waiting on is documented as
        // undefined behaviour, so on timeout/error we intentionally leak
        // the thread and event handles (the process is shutting down and
        // the kernel will reclaim them at exit).
        const wait_r = c.WaitForSingleObject(th, 2000);
        if (wait_r == c.WAIT_OBJECT_0) {
            _ = c.CloseHandle(th);
            g_theme_watch_thread = null;
            if (g_theme_watch_stop_event) |ev| {
                _ = c.CloseHandle(ev);
                g_theme_watch_stop_event = null;
            }
        } else {
            if (applog.isEnabled()) applog.appLog(
                "[win] stopThemeWatcher: worker did not exit within 2s (wait_r=0x{x}); leaking handles\n",
                .{wait_r},
            );
        }
    } else {
        // Thread never started (worker creation failed) — safe to drop
        // the standalone event handle here.
        if (g_theme_watch_stop_event) |ev| {
            _ = c.CloseHandle(ev);
            g_theme_watch_stop_event = null;
        }
    }
}

fn enumApplyThemeProc(hwnd: c.HWND, _: c.LPARAM) callconv(.winapi) c.BOOL {
    const style: c.LONG = c.GetWindowLongW(hwnd, c.GWL_STYLE);
    if ((@as(c.DWORD, @bitCast(style)) & c.WS_CAPTION) != 0) {
        applyOsTitlebarTheme(hwnd);
        // The ext-tabline=titlebar mode replaces the system caption with a
        // GDI/D3D-drawn custom titlebar whose palette is picked at paint
        // time from currentTitlebarPalette(). DWM attributes alone don't
        // refresh that surface, so force a repaint to redraw the tabline
        // (and any other client-area UI) under the new theme.
        _ = c.InvalidateRect(hwnd, null, 0);
    }
    return 1;
}

// UI-thread handler for WM_APP_THEME_REREAD. Re-applies the OS-theme
// titlebar setting to every caption-bearing top-level window owned by the
// current (UI) thread — main window, all external windows, and any open
// dialogs are covered in one pass.
fn handleThemeReread() void {
    // Refresh the cache once up-front so even the no-window case (or a
    // future caller that bypasses EnumThreadWindows) leaves the UI-thread
    // dark-mode flag consistent with the OS state.
    g_os_dark_theme_cached = osAppThemeIsDark();
    _ = c.EnumThreadWindows(c.GetCurrentThreadId(), enumApplyThemeProc, 0);
}

// UI-thread handler for WM_APP_OPEN_FONT_PICKER (posted from onGuiFont when
// nvim sends `:set guifont=*`). Opens the modal ChooseFontW dialog and, on
// confirm, writes the chosen font back to nvim's `guifont` as "Family:hN".
// The concrete value returns through the normal option_set -> onGuiFont path
// which applies it (writing "*" would loop; we never write "*").
fn openFontPicker(hwnd: c.HWND, app: *App) void {
    var lf: c.LOGFONTW = std.mem.zeroes(c.LOGFONTW);
    lf.lfCharSet = c.DEFAULT_CHARSET;

    // Seed the dialog with the currently rendered font. Copy under app.mu;
    // never hold the lock across the modal dialog (it would stall rendering).
    var seed_pt: f32 = 14.0;
    {
        app.mu.lockUncancelable(core.clock.io());
        defer app.mu.unlock(core.clock.io());
        if (app.atlas) |*a| {
            a.mu.lockUncancelable(core.clock.io());
            defer a.mu.unlock(core.clock.io());
            seed_pt = a.base_point_size;
            // Seed the current weight/slant so re-opening the dialog reflects a
            // previously-picked Bold/Italic. FW_BOLD == 700, FW_NORMAL == 400.
            lf.lfWeight = if (a.base_bold) 700 else 400;
            lf.lfItalic = if (a.base_italic) 1 else 0;
            var i: usize = 0;
            while (i < 31 and i < a.font_name.len and a.font_name[i] != 0) : (i += 1) {
                lf.lfFaceName[i] = a.font_name[i];
            }
        }
    }

    const hdc = c.GetDC(hwnd);
    const dpi_y: i32 = if (hdc != null) c.GetDeviceCaps(hdc, c.LOGPIXELSY) else 96;
    if (hdc != null) _ = c.ReleaseDC(hwnd, hdc);
    const pt_int: i32 = @intFromFloat(@round(seed_pt));
    lf.lfHeight = -@divTrunc(pt_int * dpi_y, 72);

    var cf: c.CHOOSEFONTW = std.mem.zeroes(c.CHOOSEFONTW);
    cf.lStructSize = @sizeOf(c.CHOOSEFONTW);
    cf.hwndOwner = hwnd;
    cf.lpLogFont = &lf;
    cf.Flags = c.CF_SCREENFONTS | c.CF_FORCEFONTEXIST | c.CF_INITTOLOGFONTSTRUCT;

    if (c.ChooseFontW(&cf) == 0) return; // cancelled or error

    const pt: i32 = @max(1, @divTrunc(cf.iPointSize, 10));

    var face_len: usize = 0;
    while (face_len < lf.lfFaceName.len and lf.lfFaceName[face_len] != 0) : (face_len += 1) {}
    var name_buf: [256]u8 = undefined;
    const name_len = std.unicode.utf16LeToUtf8(&name_buf, lf.lfFaceName[0..face_len]) catch return;

    var val_buf: [320]u8 = undefined;
    const val = std.fmt.bufPrint(&val_buf, "{s}:h{d}", .{ name_buf[0..name_len], pt }) catch return;

    if (app.corep) |corep| {
        // Capture the picked weight/slant so onGuiFont applies it as the base
        // font (guifont carries only family+size). FW_SEMIBOLD == 600.
        app.picked_font_bold.store(lf.lfWeight >= 600, .release);
        app.picked_font_italic.store(lf.lfItalic != 0, .release);
        // Mark the resulting guifont broadcast as an explicit user choice so it
        // overrides config.toml [font] precedence in onGuiFont.
        app.font_picker_selection_pending.store(true, .release);
        const opt = "guifont";
        core.zonvie_core_set_option_value(corep, opt.ptr, opt.len, val.ptr, val.len);
    }
}

// Rewrite nvim's `guifont` to the font currently rendered, so it is never left
// as the literal "*". Without this a `:set guifont=*` that doesn't change the
// value (guifont already "*") sends no option_set, so the picker can never be
// re-triggered; a leftover "*" on a reused nvim would also re-pop or get stuck.
// Picking a font in the dialog overwrites this value.
fn resetGuifontToCurrent(app: *App) void {
    var name_buf: [256]u8 = undefined;
    var name_len: usize = 0;
    var pt: i32 = 14;
    var cur_bold = false;
    var cur_italic = false;
    {
        app.mu.lockUncancelable(core.clock.io());
        defer app.mu.unlock(core.clock.io());
        if (app.atlas) |*a| {
            a.mu.lockUncancelable(core.clock.io());
            defer a.mu.unlock(core.clock.io());
            pt = @intFromFloat(@round(a.base_point_size));
            cur_bold = a.base_bold;
            cur_italic = a.base_italic;
            var u16_len: usize = 0;
            while (u16_len < a.font_name.len and a.font_name[u16_len] != 0) : (u16_len += 1) {}
            name_len = std.unicode.utf16LeToUtf8(&name_buf, a.font_name[0..u16_len]) catch 0;
        }
    }
    if (name_len == 0) return;
    if (pt < 1) pt = 1;
    var val_buf: [320]u8 = undefined;
    const val = std.fmt.bufPrint(&val_buf, "{s}:h{d}", .{ name_buf[0..name_len], pt }) catch return;
    if (app.corep) |corep| {
        // guifont carries only family+size, so preserve the current base
        // weight/slant across this rewrite the same way a pick does: stash it
        // and mark the resulting broadcast as a picker selection. Otherwise the
        // round-trip would reset a previously-picked Bold/Italic to regular.
        app.picked_font_bold.store(cur_bold, .release);
        app.picked_font_italic.store(cur_italic, .release);
        app.font_picker_selection_pending.store(true, .release);
        const opt = "guifont";
        core.zonvie_core_set_option_value(corep, opt.ptr, opt.len, val.ptr, val.len);
    }
}

// WM_THEMECHANGED dispatch helper. WM_THEMECHANGED is a documented Win32
// message, but the documentation only covers theme enable/disable and
// classic-vs-themed transitions — it does NOT contract to fire on a pure
// light↔dark color-mode toggle. The officially-supported live-tracking
// channel for color-mode changes is `UISettings.ColorValuesChanged` via
// WinRT. Until/unless we adopt WinRT, color-mode tracking effectively
// depends on the de-facto "ImmersiveColorSet" broadcast handled in
// handleImmersiveColorSet(). This helper is best-effort: if the OS happens
// to send WM_THEMECHANGED on color-mode toggle (some shell builds do),
// we'll pick it up; otherwise we rely on the WM_SETTINGCHANGE path.
//
// Skips caption-less windows for the same reason as handleImmersiveColorSet().
/// The WM_SETTINGCHANGE / WM_THEMECHANGED handling every caption-bearing
/// window procedure shares; null for any other message. Only the color-mode
/// broadcast is consumed: other WM_SETTINGCHANGE flavours ("intl", "Policy",
/// ...) and every WM_THEMECHANGED reach DefWindowProcW so the OS's standard
/// handling still runs, the titlebar attribute re-applied best-effort first.
pub fn themeMessage(hwnd: c.HWND, msg: c.UINT, wParam: c.WPARAM, lParam: c.LPARAM) ?c.LRESULT {
    switch (msg) {
        c.WM_SETTINGCHANGE => if (handleImmersiveColorSet(hwnd, lParam)) return 0,
        c.WM_THEMECHANGED => _ = handleThemeChanged(hwnd),
        else => return null,
    }
    return c.DefWindowProcW(hwnd, msg, wParam, lParam);
}

pub fn handleThemeChanged(hwnd: c.HWND) bool {
    const style: c.LONG = c.GetWindowLongW(hwnd, c.GWL_STYLE);
    if ((@as(c.DWORD, @bitCast(style)) & c.WS_CAPTION) == 0) return false;
    applyOsTitlebarTheme(hwnd);
    // Force a repaint so the custom tabline texture is regenerated with the
    // refreshed palette (same reasoning as in handleImmersiveColorSet).
    _ = c.InvalidateRect(hwnd, null, 0);
    return true;
}

// Type aliases from app_mod (to minimize changes in WndProc)
const ExternalWindow = app_mod.ExternalWindow;
const RowVerts = app_mod.RowVerts;
const PendingExternalWindow = app_mod.PendingExternalWindow;
const PendingExternalVertices = app_mod.PendingExternalVertices;
const TablineState = app_mod.TablineState;
const TabEntry = app_mod.TabEntry;
const BufferEntry = app_mod.BufferEntry;
const MiniWindowId = app_mod.MiniWindowId;
const MiniWindowState = app_mod.MiniWindowState;
const MessageWindow = app_mod.MessageWindow;
const PendingMessageRequest = app_mod.PendingMessageRequest;
const DisplayMessage = app_mod.DisplayMessage;
const ScrollbarGeometry = app_mod.ScrollbarGeometry;

// Function aliases from app_mod
const getApp = app_mod.getApp;
const setApp = app_mod.setApp;

// WM_APP_* message constants
const WM_APP_CREATE_EXTERNAL_WINDOW = app_mod.WM_APP_CREATE_EXTERNAL_WINDOW;
const WM_APP_CURSOR_GRID_CHANGED = app_mod.WM_APP_CURSOR_GRID_CHANGED;
const WM_APP_CLOSE_EXTERNAL_WINDOW = app_mod.WM_APP_CLOSE_EXTERNAL_WINDOW;
const WM_APP_DEFERRED_INIT = app_mod.WM_APP_DEFERRED_INIT;
const WM_APP_SHOW_CONNECT_DIALOG = app_mod.WM_APP_SHOW_CONNECT_DIALOG;

const WM_APP_UPDATE_IME_POSITION = app_mod.WM_APP_UPDATE_IME_POSITION;
const WM_APP_MSG_SHOW = app_mod.WM_APP_MSG_SHOW;
const WM_APP_MINI_UPDATE = app_mod.WM_APP_MINI_UPDATE;
const WM_APP_CLIPBOARD_GET = app_mod.WM_APP_CLIPBOARD_GET;
const WM_APP_CLIPBOARD_SET = app_mod.WM_APP_CLIPBOARD_SET;
const WM_APP_SSH_AUTH_PROMPT = app_mod.WM_APP_SSH_AUTH_PROMPT;
const WM_APP_UPDATE_SCROLLBAR = app_mod.WM_APP_UPDATE_SCROLLBAR;
const WM_APP_TRAY = app_mod.WM_APP_TRAY;
const WM_APP_UPDATE_CURSOR_BLINK = app_mod.WM_APP_UPDATE_CURSOR_BLINK;
const WM_APP_IME_OFF = app_mod.WM_APP_IME_OFF;
const WM_APP_TABLINE_INVALIDATE = app_mod.WM_APP_TABLINE_INVALIDATE;
const WM_APP_QUIT_REQUESTED = app_mod.WM_APP_QUIT_REQUESTED;
const WM_APP_QUIT_TIMEOUT = app_mod.WM_APP_QUIT_TIMEOUT;
const WM_APP_RESIZE_POPUPMENU = app_mod.WM_APP_RESIZE_POPUPMENU;
const WM_APP_UPDATE_CMDLINE_COLORS = app_mod.WM_APP_UPDATE_CMDLINE_COLORS;
const WM_APP_SET_TITLE = app_mod.WM_APP_SET_TITLE;
const WM_APP_DEFERRED_WIN_POS = app_mod.WM_APP_DEFERRED_WIN_POS;
const WM_APP_SHOW_WINDOW = app_mod.WM_APP_SHOW_WINDOW;
const WM_APP_SWP_FRAMECHANGED = app_mod.WM_APP_SWP_FRAMECHANGED;
const WM_APP_POST_SHOW_INIT = app_mod.WM_APP_POST_SHOW_INIT;
const WM_APP_SNAP_MAIN_WINDOW = app_mod.WM_APP_SNAP_MAIN_WINDOW;
const WM_APP_THEME_REREAD = app_mod.WM_APP_THEME_REREAD;
const WM_APP_OPEN_FONT_PICKER = app_mod.WM_APP_OPEN_FONT_PICKER;

// System-menu command id for the "About zonvie" item. Must be < 0xF000 and
// is matched via (wParam & 0xFFF0) in WM_SYSCOMMAND (the OS reserves the low
// 4 bits), so keep it aligned to 16.
const IDM_ABOUT: usize = 0x0010;
// Hoisted to file scope so the comptime UTF-16 conversion is instantiated once
// here rather than inside WndProc (whose cumulative comptime branch budget is
// already near the default quota).
const about_title_w = std.unicode.utf8ToUtf16LeStringLiteral("About zonvie");

// Tray context-menu command ids (TrackPopupMenu TPM_RETURNCMD). Any non-zero
// values work; 0 is returned when the menu is dismissed without a selection.
const IDM_TRAY_OPEN: usize = 1;
const IDM_TRAY_QUIT: usize = 2;
const tray_open_w = std.unicode.utf8ToUtf16LeStringLiteral("Open Zonvie");
const tray_quit_w = std.unicode.utf8ToUtf16LeStringLiteral("Quit");

// Restore the main window from the notification area (close_to_tray). The tray
// icon itself stays registered — it is shared with balloon notifications and
// re-added at startup, so it is not removed here.
fn restoreFromTray(hwnd: c.HWND) void {
    _ = c.ShowWindow(hwnd, c.SW_SHOW);
    if (c.IsIconic(hwnd) != 0) _ = c.ShowWindow(hwnd, c.SW_RESTORE);
    _ = c.SetForegroundWindow(hwnd);
}

fn armMsgThrottleTimer(hwnd: c.HWND, app: *App) void {
    const corep = app.corep orelse {
        _ = c.KillTimer(hwnd, app_mod.TIMER_MSG_THROTTLE);
        return;
    };
    const timeout_ms = app_mod.zonvie_core_try_next_msg_timeout_ms(corep);
    if (timeout_ms == -2) {
        _ = c.SetTimer(hwnd, app_mod.TIMER_MSG_THROTTLE, app_mod.LOCK_RETRY_INTERVAL_MS, null);
    } else if (timeout_ms < 0) {
        _ = c.KillTimer(hwnd, app_mod.TIMER_MSG_THROTTLE);
    } else {
        const delay_ms: c.UINT = @intCast(@max(@as(i64, 1), timeout_ms));
        _ = c.SetTimer(hwnd, app_mod.TIMER_MSG_THROTTLE, delay_ms, null);
    }
}

pub fn postDeviceLostRecovery(hwnd: c.HWND, app: *App) void {
    if (app.device_lost_recovery_cancelled) return;
    if (app.device_lost_recover_posted) return;
    app.device_lost_recover_posted = true;
    if (c.PostMessageW(hwnd, app_mod.WM_APP_DEVICE_LOST_RECOVER, 0, @bitCast(app.window_wake_cookie)) == 0) {
        app.device_lost_recover_posted = false;
        scheduleDeviceLostRetry(hwnd, app);
    }
}

const ReliableWindowMessageContext = struct {
    hwnd: c.HWND,
    message: c.UINT,
    w_param: c.WPARAM,
    l_param: c.LPARAM,
    window_cookie: usize,
    owner_process_id: c.DWORD,
    owner_thread_id: c.DWORD,
    timer: c.HANDLE = null,
};

pub const WINDOW_WAKE_STATE_OFFSET: c_int = 0;

pub fn installWindowWakeCookie(hwnd: c.HWND, cookie: usize) bool {
    c.SetLastError(0);
    const previous = c.SetWindowLongPtrW(hwnd, WINDOW_WAKE_STATE_OFFSET, @bitCast(cookie << 1));
    return previous != 0 or c.GetLastError() == 0;
}

pub fn windowWakeCookie(hwnd: c.HWND) usize {
    return @as(usize, @bitCast(c.GetWindowLongPtrW(hwnd, WINDOW_WAKE_STATE_OFFSET))) >> 1;
}

fn reliableWindowTargetMatches(context: *const ReliableWindowMessageContext) bool {
    var process_id: c.DWORD = 0;
    const thread_id = c.GetWindowThreadProcessId(context.hwnd, &process_id);
    return thread_id == context.owner_thread_id and
        process_id == context.owner_process_id and
        process_id == c.GetCurrentProcessId() and
        windowWakeCookie(context.hwnd) == context.window_cookie;
}

fn recordReliableWindowDeliveryFailure(context: *const ReliableWindowMessageContext) void {
    switch (context.message) {
        app_mod.WM_APP_FLUSH_RETRY_FALLBACK => app_mod.g_flush_retry_delivery_failed.store(true, .release),
        app_mod.WM_APP_EXTERNAL_CREATE_RETRY_FALLBACK => app_mod.g_external_create_retry_delivery_failed.store(true, .release),
        app_mod.WM_APP_DEVICE_LOST_RETRY_FALLBACK => app_mod.g_device_lost_retry_delivery_failed.store(true, .release),
        app_mod.WM_APP_SIZE_REPLAY_FALLBACK => {
            // The main-loop service safely handles both cases. External HWNDs
            // use bit 0 as a durable size-replay marker; setting it on the main
            // HWND is harmless because only external windows are scanned.
            const wake_state: usize = @bitCast(c.GetWindowLongPtrW(context.hwnd, WINDOW_WAKE_STATE_OFFSET));
            _ = c.SetWindowLongPtrW(context.hwnd, WINDOW_WAKE_STATE_OFFSET, @bitCast(wake_state | 1));
            app_mod.g_main_size_replay_delivery_failed.store(true, .release);
            app_mod.g_external_size_replay_delivery_failed.store(true, .release);
        },
        else => {},
    }
    _ = c.InvalidateRect(context.hwnd, null, c.FALSE);
}

fn reliableWindowMessageTimerCallback(raw_context: ?*anyopaque, _: c.BOOLEAN) callconv(.winapi) void {
    const context: *ReliableWindowMessageContext = @ptrCast(@alignCast(raw_context orelse return));
    if (context.timer != null) {
        _ = c.DeleteTimerQueueTimer(null, context.timer, null);
    }

    // Never send a private WM_APP message to a recycled foreign HWND. Bound
    // the worker lifetime as well: after the synchronous attempts, one posted
    // message can remain queued while a hung UI thread recovers without
    // retaining this worker or heap context.
    const max_send_attempts = 4;
    for (0..max_send_attempts) |attempt| {
        if (!reliableWindowTargetMatches(context)) break;
        var send_result: c.DWORD_PTR = 0;
        if (c.SendMessageTimeoutW(
            context.hwnd,
            context.message,
            context.w_param,
            context.l_param,
            c.SMTO_ABORTIFHUNG | c.SMTO_BLOCK,
            125,
            &send_result,
        ) != 0) break;
        if (attempt + 1 < max_send_attempts) c.Sleep(125);
    } else {
        if (reliableWindowTargetMatches(context)) {
            var posted = false;
            for (0..4) |attempt| {
                if (!reliableWindowTargetMatches(context)) break;
                if (c.PostMessageW(context.hwnd, context.message, context.w_param, context.l_param) != 0) {
                    posted = true;
                    break;
                }
                if (attempt + 1 < 4) c.Sleep(125);
            }
            if (!posted and reliableWindowTargetMatches(context)) {
                recordReliableWindowDeliveryFailure(context);
            }
        }
    }
    std.heap.page_allocator.destroy(context);
}

/// SetTimer can fail under USER resource pressure. Use the process timer queue
/// as an independent delayed wake so retry backoff still works without
/// allocating or blocking on the UI/paint thread.
pub fn scheduleReliableWindowMessage(
    hwnd: c.HWND,
    message: c.UINT,
    w_param: c.WPARAM,
    l_param: c.LPARAM,
    delay_ms: u32,
) bool {
    const context = std.heap.page_allocator.create(ReliableWindowMessageContext) catch return false;
    var owner_process_id: c.DWORD = 0;
    const owner_thread_id = c.GetWindowThreadProcessId(hwnd, &owner_process_id);
    const window_cookie: usize = @bitCast(l_param);
    if (owner_thread_id == 0 or owner_process_id != c.GetCurrentProcessId() or windowWakeCookie(hwnd) != window_cookie) {
        std.heap.page_allocator.destroy(context);
        return false;
    }
    context.* = .{
        .hwnd = hwnd,
        .message = message,
        .w_param = w_param,
        .l_param = l_param,
        .window_cookie = window_cookie,
        .owner_process_id = owner_process_id,
        .owner_thread_id = owner_thread_id,
    };
    if (c.CreateTimerQueueTimer(
        &context.timer,
        null,
        reliableWindowMessageTimerCallback,
        context,
        delay_ms,
        0,
        c.WT_EXECUTEONLYONCE,
    ) == 0) {
        std.heap.page_allocator.destroy(context);
        return false;
    }
    return true;
}

/// Tell the core which shader inputs (iCellAge / iCellText) the [shaders]
/// chain reads; the core ORs in what the chains defined from Neovim read,
/// and fills an input those turn on by itself. It records no cell-age
/// stamps and sends no cell text until told, so a shader that reads the
/// inputs would silently get zeros. Every call into the core makes it
/// resend every row's cell text at its next flush, so it is made only when
/// the [shaders] chain's flags changed, or (`force`) after
/// loadCustomShaderPipelines on the MAIN renderer, whose [shaders] flags the
/// core must hold. Never on a switch.
fn syncShaderInputsEnabled(app: *App, force: bool) void {
    const corep = app.corep orelse return;
    var config_flags: u32 = 0;
    if (app.renderer) |*r| {
        if (r.default_chain.uses_edit_inputs) config_flags |= core.SHADER_INPUT_CELL_AGE;
        if (r.default_chain.uses_cell_text) config_flags |= core.SHADER_INPUT_CELL_TEXT;
    }
    if (!force and config_flags == app.shader_config_input_flags_sent) return;
    app.shader_config_input_flags_sent = config_flags;
    core.zonvie_core_set_shader_inputs_enabled(corep, @intCast(config_flags));
}

/// Run TIMER_CUSTOM_SHADER_ANIM exactly while the main renderer's installed
/// chain reads a time-varying uniform. External windows animate from the
/// same tick and install the same chain. SetTimer on a running id re-arms it.
fn updateShaderAnimTimer(hwnd: c.HWND, app: *App) void {
    const animate = (if (app.renderer) |*r| r.needsAnimation() else false) or app.ext_window_chains_animate;
    if (animate) {
        const tr = c.SetTimer(
            hwnd,
            app_mod.TIMER_CUSTOM_SHADER_ANIM,
            app_mod.CUSTOM_SHADER_ANIM_INTERVAL_MS,
            null,
        );
        if (applog.isEnabled()) applog.appLog("[win] TIMER_CUSTOM_SHADER_ANIM SetTimer hwnd={*} interval={d}ms -> {d}\n", .{ hwnd, app_mod.CUSTOM_SHADER_ANIM_INTERVAL_MS, tr });
    } else {
        _ = c.KillTimer(hwnd, app_mod.TIMER_CUSTOM_SHADER_ANIM);
        if (applog.isEnabled()) applog.appLog("[win] TIMER_CUSTOM_SHADER_ANIM not started (no animated shader)\n", .{});
    }
}

/// WM_APP_SHADER_CHAINS: compile the chains the core lists that are not
/// compiled yet, install the active one, and when the installed chain
/// changed bring every surface along. D3DCompile and shader creation can
/// pump messages, so this runs under the same operation guard as glow
/// prepare; a switch alone compiles nothing.
fn syncShaderChainsOnUiThread(hwnd: c.HWND, app: *App) void {
    // Cleared before the core's state is read: a change landing during
    // this sync posts another.
    app.shader_chains_posted.store(false, .release);
    if (d3dOperationBlocked(app)) {
        // Reached only through a nested message pump (device-loss recovery
        // included, while app.renderer is null); the operation that pumped
        // posts this again from finishActiveOperation.
        app.shader_sync_deferred = true;
        return;
    }
    // No renderer and nothing in flight: only before the first renderer
    // exists. WM_APP_DEFERRED_INIT's load + sync reads the core's state
    // after publishing it, so everything defined so far is picked up there.
    if (app.renderer == null) return;

    app.shader_sync_in_progress = true;
    defer {
        app.shader_sync_in_progress = false;
        _ = app.finishActiveOperation();
    }

    const changed = app.renderer.?.syncShaderChainsFromCore(app.corep, &app.config, &app.mu);
    syncShaderInputsEnabled(app, false);
    if (changed) applyShaderChainToSurfaces(hwnd, app);
    // Window chains: the paint reconciles the states against the list and
    // the chains just compiled; a changed list repaints the main surface.
    // A redefined chain (same list) is picked up there too, but only by a
    // paint, so one is asked for whenever a window chain exists.
    const names_changed = app_mod.syncWindowChainNames(app);
    if (names_changed or app.window_chain_name_count != 0) {
        if (!names_changed) app_mod.requestSurfaceFullPaint(app, &app.surf);
        _ = c.InvalidateRect(hwnd, null, c.FALSE);
    }
    syncExternalWindowChains(hwnd, app, names_changed or app.window_chain_name_count != 0);
}

/// The external windows' share of a WM_APP_SHADER_CHAINS: with `chains`
/// (a window chain is assigned somewhere, or one just went away) each
/// takes the named chains the main renderer compiled (or compiles its own,
/// on another device), which its own paint reconciles its states against,
/// and repaints whole; and the animation
/// timer follows whether one of their window chains animates. A window's
/// paint posts WM_APP_SHADER_CHAINS when that changed for it. Runs inside
/// syncShaderChainsOnUiThread's operation guard: the compile can pump
/// messages.
fn syncExternalWindowChains(hwnd: c.HWND, app: *App, chains: bool) void {
    if (!chains and !app.ext_window_chains_animate) return;
    var grids: std.ArrayListUnmanaged(i64) = .empty;
    defer grids.deinit(app.alloc);
    var renderers: std.ArrayListUnmanaged(*d3d11.Renderer) = .empty;
    defer renderers.deinit(app.alloc);
    var animate = false;
    if (pinLiveExternalWindows(app, &grids, &renderers)) {
        for (renderers.items, grids.items) |renderer, grid_id| {
            animate = animate or renderer.window_chains_need_animation;
            if (chains) {
                // No core-thread reader sees an external renderer's shader
                // state: no lock.
                const adopted = if (app.renderer) |*main_r| renderer.adoptNamedChainsFrom(main_r) else false;
                if (!adopted) _ = renderer.syncShaderChainsFromCore(app.corep, &app.config, null);
                app.mu.lockUncancelable(core.clock.io());
                const ext_win = app.external_windows.get(grid_id);
                app.mu.unlock(core.clock.io());
                // Pinned above, so the window outlives this use.
                if (ext_win) |ew| app_mod.requestSurfaceFullPaint(app, &ew.surf);
                _ = c.InvalidateRect(renderer.hwnd, null, c.FALSE);
            }
            external_windows.finishExternalWindowPaint(app, grid_id);
        }
    }
    setExtWindowChainsAnimate(hwnd, app, animate);
}

/// Record whether any external window's window chain animates, and make the
/// timer follow a change (updateShaderAnimTimer reads the flag).
fn setExtWindowChainsAnimate(hwnd: c.HWND, app: *App, animate: bool) void {
    if (animate == app.ext_window_chains_animate) return;
    app.ext_window_chains_animate = animate;
    updateShaderAnimTimer(hwnd, app);
}

/// After the main renderer installed another chain: each external window
/// installs the same one (COM references shared, no compile), the animation
/// timer follows it, and every surface repaints whole. The full repaint is
/// what carries the switch: a shader-less frame with nothing dirty presents
/// nothing, and a decorated surface's background colour and alpha depend on
/// whether a chain runs (resolveDecoratedBgColor), which only a paint
/// re-reads.
fn applyShaderChainToSurfaces(hwnd: c.HWND, app: *App) void {
    updateShaderAnimTimer(hwnd, app);

    var grids: std.ArrayListUnmanaged(i64) = .empty;
    defer grids.deinit(app.alloc);
    var renderers: std.ArrayListUnmanaged(*d3d11.Renderer) = .empty;
    defer renderers.deinit(app.alloc);
    if (pinLiveExternalWindows(app, &grids, &renderers)) {
        for (renderers.items, grids.items) |renderer, grid_id| {
            if (app.renderer) |*main_r| {
                // Refused across devices (or on OOM): that window holds its
                // own compiled chains, so it follows the core's selection
                // itself. Still under shader_sync_in_progress; it reports
                // only a generation still pending, which the main sync
                // above has already reported. No core-thread reader sees an
                // external renderer's shader state: no lock.
                if (!renderer.adoptShadersFrom(main_r)) {
                    _ = renderer.syncShaderChainsFromCore(app.corep, &app.config, null);
                }
            }
            app.mu.lockUncancelable(core.clock.io());
            const ext_win = app.external_windows.get(grid_id);
            app.mu.unlock(core.clock.io());
            // Pinned above, so the window outlives this use.
            if (ext_win) |ew| app_mod.requestSurfaceFullPaint(app, &ew.surf);
            _ = c.InvalidateRect(renderer.hwnd, null, c.FALSE);
            external_windows.finishExternalWindowPaint(app, grid_id);
        }
    }

    app_mod.requestSurfaceFullPaint(app, &app.surf);
    _ = c.InvalidateRect(hwnd, null, c.FALSE);
}

pub fn scheduleDeviceLostRetry(hwnd: c.HWND, app: *App) void {
    if (app.device_lost_recovery_cancelled) return;
    const delay_ms = render_helpers.deviceLostRetryDelayMs(app.device_lost_recover_attempts);
    app.device_lost_retry_needed = true;
    app.device_lost_retry_deadline_ms = c.GetTickCount64() + delay_ms;
    if (c.SetTimer(hwnd, app_mod.TIMER_DEVICE_LOST_RETRY, delay_ms, null) != 0) return;
    if (!scheduleReliableWindowMessage(
        hwnd,
        app_mod.WM_APP_DEVICE_LOST_RETRY_FALLBACK,
        0,
        @bitCast(app.window_wake_cookie),
        delay_ms,
    )) {
        // The main-loop deadline remains armed even when both USER timer
        // mechanisms are unavailable.
    }
}

fn releaseRemainingDeviceLostRecoveryPins(app: *App, start_index: usize) void {
    for (app.device_lost_recover_grids.items[start_index..]) |grid_id| {
        external_windows.finishExternalWindowPaint(app, grid_id);
    }
}

/// An external window whose rebuild failed keeps its old renderer. That
/// renderer is bound to the device this recovery replaced whether or not it
/// saw the loss itself -- a window that has not presented since never does --
/// so it is marked lost here. The mark is what the rest of recovery reads: it
/// lets the retry through the stale-retry guard, and sends the window's
/// paints to recovery instead of a paint retry that cannot succeed on a dead
/// device. Releases the recovery's paint pin, which is what kept `ext_win`
/// alive until now.
fn leaveExternalWindowLost(app: *App, ext_win: *ExternalWindow, grid_id: i64) void {
    app.mu.lockUncancelable(core.clock.io());
    ext_win.renderer.device_lost = true;
    app.mu.unlock(core.clock.io());
    external_windows.finishExternalWindowPaint(app, grid_id);
}

pub fn serviceDeferredUiRetries(hwnd: c.HWND, app: *App) void {
    if (app.deferred_ui_service_in_progress) return;
    app.deferred_ui_service_in_progress = true;
    defer {
        app.deferred_ui_service_in_progress = false;
        _ = app.finishActiveOperation();
    }

    const now_ms = c.GetTickCount64();
    if (app_mod.g_device_lost_retry_delivery_failed.swap(false, .acq_rel)) {
        app.device_lost_retry_needed = true;
    }
    if (app_mod.g_main_size_replay_delivery_failed.swap(false, .acq_rel)) {
        app.main_size_replay_needed = true;
    }
    if (app_mod.g_external_size_replay_delivery_failed.swap(false, .acq_rel)) {
        app.external_size_replay_needed = true;
    }
    external_windows.closePendingExternalWindowsOnUIThread(app);
    if (app.pending_destroy_after_active_operation) return;
    observeFlushRetrySuccess(hwnd, app);
    if (app.device_lost_retry_needed and
        app.device_lost_retry_deadline_ms != 0 and
        app.device_lost_retry_deadline_ms <= now_ms)
    {
        _ = c.KillTimer(hwnd, app_mod.TIMER_DEVICE_LOST_RETRY);
        app.device_lost_retry_needed = false;
        app.device_lost_retry_deadline_ms = 0;
        postDeviceLostRecovery(hwnd, app);
    }
    if (app.main_size_replay_needed and !app.device_lost_recovering) {
        app.main_size_replay_needed = false;
        replayMainSize(hwnd, app);
        if (app.pending_destroy_after_active_operation) return;
    }
    external_windows.serviceDeferredSizeReplays(app);
    if (app.pending_destroy_after_active_operation) return;
    external_windows.serviceDeferredRetries(app, now_ms);
    if (app.pending_destroy_after_active_operation) return;
    if (app.surf.paint_retry_deadline_ms != 0 and app.surf.paint_retry_deadline_ms <= now_ms) {
        app.surf.paint_retry_deadline_ms = 0;
        _ = app.surf.paint_retry.timerFired(app.surf.paint_retry.generation);
        _ = c.InvalidateRect(hwnd, null, c.FALSE);
    }
    if (app.flush_retry_deadline_ms != 0 and app.flush_retry_deadline_ms <= now_ms) {
        consumeFlushRetryWake(hwnd, app);
    }
    armFlushRetryWake(hwnd, app);
}

fn includeDeadline(deadline_ms: u64, now_ms: u64, timeout_ms: *c.DWORD) void {
    if (deadline_ms == 0) return;
    const remaining: c.DWORD = if (deadline_ms <= now_ms)
        0
    else
        @intCast(@min(deadline_ms - now_ms, @as(u64, std.math.maxInt(c.DWORD) - 1)));
    timeout_ms.* = @min(timeout_ms.*, remaining);
}

pub fn nextDeferredUiRetryTimeoutMs(app: *App) c.DWORD {
    const now_ms = c.GetTickCount64();
    var timeout_ms: c.DWORD = c.INFINITE;
    includeDeadline(app.device_lost_retry_deadline_ms, now_ms, &timeout_ms);
    includeDeadline(app.flush_retry_deadline_ms, now_ms, &timeout_ms);
    includeDeadline(app.surf.paint_retry_deadline_ms, now_ms, &timeout_ms);
    includeDeadline(app.external_create_retry_deadline_ms, now_ms, &timeout_ms);
    includeDeadline(external_windows.nextPaintRetryDeadlineMs(app), now_ms, &timeout_ms);
    return timeout_ms;
}

fn armFlushRetryWake(hwnd: c.HWND, app: *App) void {
    _ = app_mod.g_flush_retry_delivery_failed.swap(false, .acq_rel);
    observeFlushRetrySuccess(hwnd, app);
    const failure_epoch = app_mod.g_flush_retry_failure_epoch.load(.acquire);
    const success_epoch = app_mod.g_flush_retry_success_epoch.load(.acquire);
    if (!render_helpers.retryEpochNeedsArm(
        failure_epoch,
        success_epoch,
        app.flush_retry_consumed_failure_epoch,
    )) return;
    if (app.flush_retry_wake_armed) {
        // Multiple failures before the same retry coalesce. If a success had
        // intervened, observeFlushRetrySuccess() would have cancelled this
        // deadline and the newer epoch would be armed from the base delay.
        app.flush_retry_armed_failure_epoch = failure_epoch;
        return;
    }
    const delay_ms = app.flush_retry_delay_ms;
    app.flush_retry_deadline_ms = c.GetTickCount64() + delay_ms;
    app.flush_retry_wake_armed = true;
    app.flush_retry_armed_failure_epoch = failure_epoch;
    app.flush_retry_fallback_wake_issued = false;
    app.flush_retry_wake_generation +%= 1;
    const wake_generation = app.flush_retry_wake_generation;
    // The deadline above is only consumed by main()'s own message loop, which
    // stops running for the entire duration of any modal loop DefWindowProc
    // enters -- notably a resize/move border drag, where WM_SIZE drives the
    // aborts that armed this retry in the first place. Without an OS-level
    // wake the frame stays stale until the drag ends. WM_TIMER and a posted
    // fallback message are both dispatched by the modal loop, so arm one of
    // them; every sibling retry path (device-lost, paint, external-create,
    // size-replay) already does. Mirrors scheduleMainPaintRetry.
    if (c.SetTimer(hwnd, app_mod.TIMER_FLUSH_RETRY, delay_ms, null) != 0) return;
    if (scheduleReliableWindowMessage(
        hwnd,
        app_mod.WM_APP_FLUSH_RETRY_FALLBACK,
        wake_generation,
        @bitCast(app.window_wake_cookie),
        delay_ms,
    )) {
        app.flush_retry_fallback_wake_issued = true;
        return;
    }
    // Neither OS wake could be armed. The message-loop deadline remains as
    // the last resort; invalidate so at least one more loop turn is
    // guaranteed once the modal loop exits.
    _ = c.InvalidateRect(hwnd, null, c.FALSE);
}

/// True while an operation that owns the D3D context or pumps messages is on
/// this thread; a flush retry, glow prepare, shader-animation tick or WM_SIZE
/// must wait. For the flush retry: consumeFlushRetryWake takes grid_mu and
/// runs a complete onFlush, which publishes vertices through
/// app.mu-taking callbacks. Any operation that pumps messages (device-loss
/// recovery runs its rebuild unlocked precisely because DXGI/DComposition pump;
/// Present pumps too) can therefore dispatch a WM_TIMER or the fallback message
/// into the middle of its own critical section. Every sibling timer guards this
/// way -- TIMER_CUSTOM_SHADER_ANIM and TIMER_MAIN_SIZE_REPLAY -- and until the
/// OS wake was armed this path was only ever reached from main()'s own loop,
/// where nesting was impossible.
///
/// deferred_ui_service_in_progress is deliberately NOT included: the polled
/// deadline in serviceDeferredUiRetries runs with that flag set, and it is the
/// path that picks the retry back up after this returns true.
fn d3dOperationBlocked(app: *const App) bool {
    return app.paintReentrancyBlocked() or app.external_window_create_in_progress;
}

fn consumeFlushRetryWake(hwnd: c.HWND, app: *App) void {
    observeFlushRetrySuccess(hwnd, app);
    if (!app.flush_retry_wake_armed) {
        armFlushRetryWake(hwnd, app);
        return;
    }
    const failure_epoch = app.flush_retry_armed_failure_epoch;
    _ = c.KillTimer(hwnd, app_mod.TIMER_FLUSH_RETRY);
    app.flush_retry_wake_armed = false;
    app.flush_retry_fallback_wake_issued = false;
    app.flush_retry_deadline_ms = 0;
    app.flush_retry_armed_failure_epoch = 0;
    if (render_helpers.retryEpochWasCovered(
        failure_epoch,
        app_mod.g_flush_retry_success_epoch.load(.acquire),
    )) return;
    app.flush_retry_consumed_failure_epoch = @max(app.flush_retry_consumed_failure_epoch, failure_epoch);
    app.flush_retry_delay_ms = render_helpers.nextBackoffDelayMs(app.flush_retry_delay_ms, app_mod.FLUSH_RETRY_MAX_MS);
    if (app.corep) |corep| app_mod.zonvie_core_retry_flush(corep);
}

fn observeFlushRetrySuccess(hwnd: c.HWND, app: *App) void {
    const success_epoch = app_mod.g_flush_retry_success_epoch.load(.acquire);
    if (success_epoch <= app.flush_retry_observed_success_epoch) return;
    app.flush_retry_observed_success_epoch = success_epoch;
    app.flush_retry_delay_ms = app_mod.FLUSH_RETRY_INTERVAL_MS;

    if (app.flush_retry_wake_armed and
        render_helpers.retryEpochWasCovered(app.flush_retry_armed_failure_epoch, success_epoch))
    {
        _ = c.KillTimer(hwnd, app_mod.TIMER_FLUSH_RETRY);
        app.flush_retry_wake_armed = false;
        app.flush_retry_fallback_wake_issued = false;
        app.flush_retry_deadline_ms = 0;
        app.flush_retry_armed_failure_epoch = 0;
    }
}

/// Replay a WM_SIZE that was suppressed while another operation was active.
/// The real WM_SIZE handler refuses to resize on SIZE_MINIMIZED, because
/// GetClientRect on a minimized HWND returns 0x0 and the rows/cols derivation
/// clamps that to 1x1, which destroys split proportions in Neovim. A synthetic
/// replay always passes SIZE_RESTORED, so it has to make that check itself.
/// Keep the request pending rather than dropping it; restoring the window also
/// emits a real WM_SIZE, so this converges either way.
fn replayMainSize(hwnd: c.HWND, app: *App) void {
    if (c.IsIconic(hwnd) != 0) {
        app.main_size_replay_needed = true;
        return;
    }
    _ = c.SendMessageW(hwnd, c.WM_SIZE, 0, 0);
}

fn scheduleMainSizeReplay(hwnd: c.HWND, app: *App) void {
    if (c.SetTimer(hwnd, app_mod.TIMER_MAIN_SIZE_REPLAY, app_mod.DEVICE_LOST_RETRY_INTERVAL_MS, null) != 0) return;
    if (!scheduleReliableWindowMessage(
        hwnd,
        app_mod.WM_APP_SIZE_REPLAY_FALLBACK,
        0,
        @bitCast(app.window_wake_cookie),
        app_mod.DEVICE_LOST_RETRY_INTERVAL_MS,
    )) {
        app.main_size_replay_needed = true;
        _ = c.InvalidateRect(hwnd, null, c.FALSE);
    }
}

/// Both drivers' wake after a paint that produced no frame: device recovery
/// through the main window, or a paint retry on `hwnd`. The external driver
/// also lowers its aggregate retry deadline.
pub fn failSurfacePaintAndWake(
    app: *App,
    ws: *app_mod.WindowSurface,
    hwnd: c.HWND,
    wake_cookie: usize,
    device_lost: bool,
    recovery_hwnd: ?c.HWND,
    aggregate_deadline_ms: ?*u64,
) void {
    const ticket = app_mod.failSurfacePaint(app, ws, device_lost);
    if (device_lost) {
        if (recovery_hwnd) |target| postDeviceLostRecovery(target, app);
        return;
    }
    const t = ticket orelse return;
    ws.paint_retry_deadline_ms = c.GetTickCount64() + t.delay_ms;
    if (aggregate_deadline_ms) |agg| {
        if (agg.* == 0 or ws.paint_retry_deadline_ms < agg.*) agg.* = ws.paint_retry_deadline_ms;
    }
    if (!scheduleReliableWindowMessage(
        hwnd,
        app_mod.WM_APP_PAINT_RETRY_FALLBACK,
        t.generation,
        @bitCast(wake_cookie),
        t.delay_ms,
    )) _ = ws.paint_retry.timerArmFailed(t.generation);
}

fn recoverMainPaintFailure(hwnd: c.HWND, app: *App) void {
    var device_lost = false;
    if (app.renderer) |*renderer| device_lost = renderer.device_lost;
    failSurfacePaintAndWake(app, &app.surf, hwnd, app.window_wake_cookie, device_lost, hwnd, null);
}

/// Under app.mu, pin every external window not closing (paint_ref_count + 1)
/// and record its grid and renderer; release each with
/// finishExternalWindowPaint. False on OOM, with nothing pinned.
fn pinLiveExternalWindows(app: *App, grids: *std.ArrayListUnmanaged(i64), renderers: *std.ArrayListUnmanaged(*d3d11.Renderer)) bool {
    grids.clearRetainingCapacity();
    renderers.clearRetainingCapacity();
    app.mu.lockUncancelable(core.clock.io());
    defer app.mu.unlock(core.clock.io());
    const ext_capacity = app.external_windows.count();
    grids.ensureTotalCapacity(app.alloc, ext_capacity) catch return false;
    renderers.ensureTotalCapacity(app.alloc, ext_capacity) catch return false;
    var it = app.external_windows.iterator();
    while (it.next()) |entry| {
        const ext_win = entry.value_ptr.*;
        if (ext_win.is_pending_close) continue;
        ext_win.paint_ref_count += 1;
        grids.appendAssumeCapacity(entry.key_ptr.*);
        renderers.appendAssumeCapacity(&ext_win.renderer);
    }
    return true;
}

fn prepareGlowShadersOnUiThread(hwnd: c.HWND, app: *App) void {
    const corep = app.corep orelse {
        app.glow_prepare_posted.store(false, .release);
        return;
    };
    if (!core.zonvie_core_get_glow_enabled(corep)) {
        app.glow_prepare_posted.store(false, .release);
        return;
    }
    if (d3dOperationBlocked(app)) {
        // The normal request is queued before InvalidateRect, so this only
        // happens through a nested message pump. Let the next flush retry.
        app.glow_prepare_posted.store(false, .release);
        return;
    }

    app.glow_prepare_in_progress = true;
    defer {
        app.glow_prepare_in_progress = false;
        _ = app.finishActiveOperation();
    }

    var prepared_any = false;
    if (app.renderer) |*renderer| {
        _ = renderer.prepareBloomShaders();
        prepared_any = true;
        _ = c.InvalidateRect(hwnd, null, c.FALSE);
    }

    // Keep the warm-up snapshot independent from the 60 Hz shader-animation
    // scratch. Shader creation may pump messages, and a nested animation tick
    // must never be able to clear or repopulate this operation's ownership
    // records. This one-time path may allocate; WM_PAINT remains allocation-free.
    var external_grids: std.ArrayListUnmanaged(i64) = .empty;
    defer external_grids.deinit(app.alloc);
    var external_renderers: std.ArrayListUnmanaged(*d3d11.Renderer) = .empty;
    defer external_renderers.deinit(app.alloc);
    if (!pinLiveExternalWindows(app, &external_grids, &external_renderers)) {
        app.glow_prepare_posted.store(false, .release);
        return;
    }

    for (external_renderers.items, 0..) |renderer, i| {
        // The main renderer has just compiled these on the same device; take
        // them rather than compile them again per window. Falls back to a
        // compile when it could not.
        if (app.renderer) |*main_r| _ = renderer.adoptShadersFrom(main_r);
        _ = renderer.prepareBloomShaders();
        prepared_any = true;
        _ = c.InvalidateRect(renderer.hwnd, null, c.FALSE);
        external_windows.finishExternalWindowPaint(app, external_grids.items[i]);
    }

    if (!prepared_any) app.glow_prepare_posted.store(false, .release);
}

// Show the tray context menu ("Open Zonvie" / "Quit") at the cursor. "Quit"
// sets tray_quit_requested so the subsequent WM_CLOSE runs the real graceful-
// quit path instead of hiding back to the tray.
fn showTrayMenu(hwnd: c.HWND, app: *App) void {
    const menu = c.CreatePopupMenu() orelse return;
    defer _ = c.DestroyMenu(menu);
    _ = c.AppendMenuW(menu, c.MF_STRING, IDM_TRAY_OPEN, tray_open_w);
    _ = c.AppendMenuW(menu, c.MF_STRING, IDM_TRAY_QUIT, tray_quit_w);

    var pt: c.POINT = undefined;
    _ = c.GetCursorPos(&pt);
    // TrackPopupMenu needs a foreground window to dismiss correctly; the
    // trailing WM_NULL is the documented workaround so the menu closes when
    // the user clicks elsewhere.
    _ = c.SetForegroundWindow(hwnd);
    const cmd = c.TrackPopupMenu(
        menu,
        c.TPM_RETURNCMD | c.TPM_RIGHTBUTTON,
        @intCast(pt.x),
        @intCast(pt.y),
        0,
        hwnd,
        null,
    );
    _ = c.PostMessageW(hwnd, c.WM_NULL, 0, 0);
    switch (@as(usize, @intCast(cmd))) {
        IDM_TRAY_OPEN => restoreFromTray(hwnd),
        IDM_TRAY_QUIT => {
            app.tray_quit_requested = true;
            _ = c.PostMessageW(hwnd, c.WM_CLOSE, 0, 0);
        },
        else => {},
    }
}

// Timer and timing constants
const TIMER_MSG_AUTOHIDE = app_mod.TIMER_MSG_AUTOHIDE;
const TIMER_MINI_AUTOHIDE = app_mod.TIMER_MINI_AUTOHIDE;
const MSG_AUTOHIDE_TIMEOUT = app_mod.MSG_AUTOHIDE_TIMEOUT;
const TIMER_DEVCONTAINER_POLL = app_mod.TIMER_DEVCONTAINER_POLL;
const DEVCONTAINER_POLL_INTERVAL = app_mod.DEVCONTAINER_POLL_INTERVAL;
const TIMER_SCROLLBAR_AUTOHIDE = app_mod.TIMER_SCROLLBAR_AUTOHIDE;
const TIMER_SCROLLBAR_FADE = app_mod.TIMER_SCROLLBAR_FADE;
const TIMER_SCROLLBAR_REPEAT = app_mod.TIMER_SCROLLBAR_REPEAT;
const TIMER_CURSOR_BLINK = app_mod.TIMER_CURSOR_BLINK;
const TIMER_QUIT_TIMEOUT = app_mod.TIMER_QUIT_TIMEOUT;
const TIMER_REPOSITION_FLOATS = app_mod.TIMER_REPOSITION_FLOATS;
const TIMER_TRAY_INIT = app_mod.TIMER_TRAY_INIT;

/// Device-loss teardown detaches under app.mu and calls COM only after the
/// lock is dropped. A Release may synchronously dispatch a nested message,
/// which can close an external window: `grid_id` names the one `ws` belongs
/// to and is re-checked on every pass. False when it closed.
fn releaseSurfaceRecoveryBuffers(app: *App, ws: *app_mod.WindowSurface, grid_id: ?i64) bool {
    while (true) {
        app.mu.lockUncancelable(core.clock.io());
        if (grid_id) |gid| {
            const live = app.external_windows.get(gid);
            if (live == null or &live.?.surf != ws) {
                app.mu.unlock(core.clock.io());
                return false;
            }
        }
        const detached = ws.detachOneRecoveryVB();
        app.mu.unlock(core.clock.io());
        const d = detached orelse return true;
        _ = d.buffer.lpVtbl.*.Release.?(d.buffer);
        if (d.row_bytes != 0) {
            const retained = if (d.layer) &ws.paint.layer_row_vb_retained_bytes else &ws.paint.row_vb_retained_bytes;
            app.row_vb_budget.release(retained, d.row_bytes);
        }
    }
}

const TRAY_INIT_DELAY_MS = app_mod.TRAY_INIT_DELAY_MS;
const test_full_redraw_env = std.unicode.utf8ToUtf16LeStringLiteral("ZONVIE_TEST_FULL_REDRAW");
const test_device_loss_env = std.unicode.utf8ToUtf16LeStringLiteral("ZONVIE_TEST_DEVICE_LOSS");
const QUIT_TIMEOUT_MS = app_mod.QUIT_TIMEOUT_MS;
const SCROLLBAR_FADE_INTERVAL = app_mod.SCROLLBAR_FADE_INTERVAL;
const SCROLLBAR_REPEAT_DELAY = app_mod.SCROLLBAR_REPEAT_DELAY;
const SCROLLBAR_REPEAT_INTERVAL = app_mod.SCROLLBAR_REPEAT_INTERVAL;

// Win32 DPI API (Windows 10 v1607+)
pub extern "user32" fn GetDpiForWindow(hwnd: c.HWND) callconv(.winapi) c.UINT;

// Grid ID constants
const CMDLINE_GRID_ID = app_mod.CMDLINE_GRID_ID;
const POPUPMENU_GRID_ID = app_mod.POPUPMENU_GRID_ID;
const MESSAGE_GRID_ID = app_mod.MESSAGE_GRID_ID;
const MSG_HISTORY_GRID_ID = app_mod.MSG_HISTORY_GRID_ID;

// Styling constants
const CMDLINE_PADDING = app_mod.CMDLINE_PADDING;
const CMDLINE_ICON_SIZE = app_mod.CMDLINE_ICON_SIZE;
const CMDLINE_ICON_MARGIN_LEFT = app_mod.CMDLINE_ICON_MARGIN_LEFT;
const CMDLINE_ICON_MARGIN_RIGHT = app_mod.CMDLINE_ICON_MARGIN_RIGHT;
const CMDLINE_BORDER_WIDTH = app_mod.CMDLINE_BORDER_WIDTH;
const CMDLINE_CORNER_RADIUS = app_mod.CMDLINE_CORNER_RADIUS;
const MSG_PADDING = app_mod.MSG_PADDING;

// Layout helpers are in app_mod (getEffectiveContentWidth, updateLayoutToCore,
// updateRowsColsFromClientForce).
const getEffectiveContentWidth = app_mod.getEffectiveContentWidth;
const updateLayoutToCore = app_mod.updateLayoutToCore;
const updateRowsColsFromClientForce = app_mod.updateRowsColsFromClientForce;

fn applyMainDpiState(app: *App, new_dpi: u32) void {
    var atlas_ptr: ?*dwrite_d2d.Renderer = null;
    app.mu.lockUncancelable(core.clock.io());
    if (app.atlas) |*a| atlas_ptr = a;
    app.mu.unlock(core.clock.io());

    var metrics: ?struct { w_px: u32, h_px: u32 } = null;
    if (atlas_ptr) |a| {
        const old_dpi = a.dpiValue();
        a.updateDpi(new_dpi);
        const current_metrics = a.cellMetrics();
        metrics = .{ .w_px = current_metrics.w_px, .h_px = current_metrics.h_px };
        // updateDpi keeps the old DPI when its metrics fail.
        if (a.dpiValue() != old_dpi) {
            app.pending_core_glyph_invalidate.store(true, .release);
        }
    }

    app.mu.lockUncancelable(core.clock.io());
    app.dpi_scale = @as(f32, @floatFromInt(new_dpi)) / 96.0;
    if (metrics) |m| {
        if (app.cell_w_px != m.w_px or app.cell_h_px != m.h_px) {
            app.row_layout_gen +%= 1;
            app.shared_metrics_gen +%= 1;
        }
        app.cell_w_px = m.w_px;
        app.cell_h_px = m.h_px;
    }
    app.need_full_seed.store(true, .seq_cst);
    app.seed_pending = true;
    app.seed_clear_pending = true;
    app.row_valid_count = 0;
    if (app.row_valid.bit_length != 0) app.row_valid.unsetAll();
    app.back_tex_valid = false;
    app.last_cursor_rect_px = null;
    // Every surface draws from the one atlas, so a DPI change re-rasterizes at
    // the new cell size for external windows too — but only the main window's
    // pixel geometry was re-derived above, leaving each external HWND at its
    // old size with larger (or smaller) cells drawn into it until something
    // else resized it. The guifont and linespace paths already fan the new
    // metrics out to every surface; this one owed the same.
    if (metrics != null) {
        callbacks.queueExternalWindowResizes(app, app.hwnd, app.cell_w_px, app.rowHeightPx(), "applyMainDpiState");
    }
    app.mu.unlock(core.clock.io());
}

fn updateRowsColsFromClient(hwnd: c.HWND, app: *App) void {
    // Only use client-derived rows/cols as a bootstrap before core provides them.
    if (app.surf.surface.rows != 0 or app.surf.surface.cols != 0) {
        return;
    }
    updateRowsColsFromClientForce(hwnd, app);
}

fn setLogEnabledViaCore(app: *App, enabled: bool) void {
    // 1) core-side switch
    if (app.corep != null) {
        core.zonvie_core_set_log_enabled(app.corep, if (enabled) 1 else 0);
        // Re-apply perf_only/scroll_only on every enable toggle so a runtime
        // toggle of the log flag doesn't reset them to their core defaults (off).
        core.zonvie_core_set_log_perf_only(app.corep, if (app.config.log.perf_only) 1 else 0);
        core.zonvie_core_set_log_scroll_only(app.corep, if (app.config.log.scroll_only) 1 else 0);
        core.zonvie_core_set_log_verbose(app.corep, if (app.config.log.verbose) 1 else 0);
    }

    // 2) app-root switch (Windows side)
    applog.setFilters(app.config.log.perf_only, app.config.log.scroll_only, app.config.log.verbose);
    applog.setEnabled(enabled);
}

// =========================================================================
// Helper: build core.Callbacks struct (shared between WM_CREATE and DEFERRED_INIT)
// =========================================================================
fn makeCoreCbs() core.Callbacks {
    return .{
        // Declares the callbacks layout this frontend was built against; the
        // core refuses a mismatch. Set explicitly to document the contract,
        // even though the Zig struct already defaults to it.
        .abi_version = core.CALLBACKS_ABI_VERSION,
        .on_vertices_row = callbacks.onVerticesRow,
        // on_atlas_ensure_glyph / on_atlas_ensure_glyph_styled stay null on
        // purpose. They are the Phase 1 (frontend-managed atlas) entry points,
        // and the core skips them entirely whenever the three Phase 2
        // callbacks below are set - which this frontend always does. Same
        // arrangement as the macOS frontend.
        .on_log = callbacks.onLog,
        .on_guifont = callbacks.onGuiFont,
        .on_linespace = callbacks.onLineSpace,
        .on_exit = callbacks.onExit,
        .on_default_colors_set = callbacks.onDefaultColorsSet,
        .on_set_title = callbacks.onSetTitle,
        .on_restart = callbacks.onRestart,
        .on_connect = callbacks.onConnect,
        .on_external_window = external_windows.onExternalWindow,
        .on_external_window_close = external_windows.onExternalWindowClose,
        .on_cursor_grid_changed = external_windows.onCursorGridChanged,
        .on_cmdline_show = callbacks.onCmdlineShow,
        .on_cmdline_hide = callbacks.onCmdlineHide,
        .on_popupmenu_show = callbacks.onPopupmenuShow,
        .on_popupmenu_hide = callbacks.onPopupmenuHide,
        .on_msg_show = messages.onMsgShow,
        .on_msg_clear = messages.onMsgClear,
        .on_msg_showmode = messages.onMsgShowmode,
        .on_msg_showcmd = messages.onMsgShowcmd,
        .on_msg_ruler = messages.onMsgRuler,
        .on_tabline_update = tabline_mod.onTablineUpdate,
        .on_tabline_hide = tabline_mod.onTablineHide,
        .on_agent_status = tabline_mod.onAgentStatus,
        .on_clipboard_get = callbacks.onClipboardGet,
        .on_clipboard_set = callbacks.onClipboardSet,
        .on_ssh_auth_prompt = callbacks.onSSHAuthPrompt,
        .on_ime_off = callbacks.onIMEOff,
        .on_quit_requested = callbacks.onQuitRequested,
        .on_rasterize_glyph = callbacks.onRasterizeGlyph,
        .on_atlas_upload = callbacks.onAtlasUpload,
        .on_atlas_create = callbacks.onAtlasCreate,
        .on_win_move = external_windows.onWinMove,
        .on_win_exchange = external_windows.onWinExchange,
        .on_win_rotate = external_windows.onWinRotate,
        .on_win_resize_equal = external_windows.onWinResizeEqual,
        .on_win_move_cursor = external_windows.onWinMoveCursor,
        .on_shape_text_run = callbacks.onShapeTextRun,
        .on_rasterize_glyph_by_id = callbacks.onRasterizeGlyphById,
        .on_get_ascii_table = callbacks.onGetAsciiTable,
        .on_flush_begin = callbacks.onFlushBegin,
        .on_flush_end = callbacks.onFlushEnd,
        .on_main_grid_size = callbacks.onMainGridSize,
        .on_cell_age_stamps = callbacks.onCellAgeStamps,
        .on_cell_text_row = callbacks.onCellTextRow,
        .on_grid_row_scroll = callbacks.onGridRowScroll,
        .on_surface_layout = callbacks.onSurfaceLayout,
        .on_surface_cards = callbacks.onSurfaceCards,
        .on_grid_destroy = callbacks.onGridDestroy,
        .on_callback_error = callbacks.onCallbackError,
        .on_font_slot_load = callbacks.onFontSlotLoad,
        .on_font_slot_release = callbacks.onFontSlotRelease,
        .on_grid_font = callbacks.onGridFont,
        .on_shape_text_run_ex = callbacks.onShapeTextRunEx,
        .on_rasterize_glyph_ex = callbacks.onRasterizeGlyphEx,
        .on_rasterize_glyph_by_id_ex = callbacks.onRasterizeGlyphByIdEx,
        .on_shader_chains_changed = callbacks.onShaderChainsChanged,
    };
}

// =========================================================================
// Helper: D3D11 device creation on a separate thread
// =========================================================================
fn d3dInitThreadFn(app: *App) void {
    const result = d3d11.Renderer.createDeviceOnly() catch return;
    if (app.d3d_init_cancelled.load(.acquire)) {
        _ = result.ctx.lpVtbl.*.Release.?(result.ctx);
        _ = result.device.lpVtbl.*.Release.?(result.device);
        return;
    }
    app.d3d_device = result.device;
    app.d3d_ctx = result.ctx;
    if (applog.isEnabled()) applog.appLog("[win] d3d_init_thread: device ready\n", .{});
}

/// Out of the WndProc body, whose comptime string literals share one branch
/// quota.
fn showDevcontainerUpFailed(hwnd: c.HWND) void {
    _ = c.MessageBoxW(
        hwnd,
        std.unicode.utf8ToUtf16LeStringLiteral("devcontainer up failed. Check Docker and devcontainer.json."),
        std.unicode.utf8ToUtf16LeStringLiteral("Devcontainer Error"),
        c.MB_OK | c.MB_ICONERROR,
    );
}

/// A synchronous core start failure closes the window; say why first, as
/// macOS's handleCoreStartFailure alert does.
fn showCoreStartFailed(hwnd: c.HWND, rc: c_int) void {
    const reason: []const u8 = switch (rc) {
        -1 => "Invalid core handle.",
        -2 => "Could not spawn the RPC run-loop thread.",
        -3 => "Invalid or unsupported listen address. For --connect-nvim, use a named pipe path on Windows.",
        else => "Unknown error.",
    };
    var buf: [256]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "{s} (rc={d})", .{ reason, rc }) catch reason;
    var wbuf: [300]u16 = undefined;
    const wlen = std.unicode.utf8ToUtf16Le(wbuf[0 .. wbuf.len - 1], msg) catch 0;
    wbuf[wlen] = 0;
    _ = c.MessageBoxW(
        hwnd,
        wbuf[0..wlen :0],
        std.unicode.utf8ToUtf16LeStringLiteral("Zonvie failed to start"),
        c.MB_OK | c.MB_ICONERROR,
    );
}

// =========================================================================
// Helper: build native-mode nvim command string
// =========================================================================
fn writeSpawnArg(writer: *std.Io.Writer, arg: []const u8) void {
    // An argument no quote can carry keeps the old double quotes.
    const q = core.frontend_rules.spawnArgQuote(arg) orelse '"';
    if (q != 0) writer.writeByte(q) catch {};
    writer.writeAll(arg) catch {};
    if (q != 0) writer.writeByte(q) catch {};
}

/// The nvim path, one surrounding quote pair dropped: a config value written
/// `"C:\nvim\nvim.exe"` went to the tokenizer as is, which removed them.
fn nvimPathArg(app: *App) []const u8 {
    const p = app.cli_nvim_path orelse app.config.neovim.path;
    if (p.len >= 2 and (p[0] == '"' or p[0] == '\'') and p[p.len - 1] == p[0]) return p[1 .. p.len - 1];
    return p;
}

/// The nvim path alone, quoted for the core's tokenizer
/// (`C:\Program Files\Neovim\bin\nvim.exe`).
fn quotedNvimPath(app: *App, buf: []u8) []const u8 {
    var w = std.Io.Writer.fixed(buf);
    writeSpawnArg(&w, nvimPathArg(app));
    return buf[0..w.end];
}

/// The native spawn command, allocated (caller frees): a fixed buffer cut a
/// long file list off without a word.
fn buildNativeNvimCmd(app: *App) []u8 {
    var aw: std.Io.Writer.Allocating = .init(app.alloc);
    errdefer aw.deinit();
    writeSpawnArg(&aw.writer, nvimPathArg(app));
    for (app.nvim_extra_args.items) |arg| {
        aw.writer.writeByte(' ') catch {};
        writeSpawnArg(&aw.writer, arg);
    }
    return aw.toOwnedSlice() catch &.{};
}

// =========================================================================
// doEarlyCoreInit: called from WM_CREATE for native mode only
// Creates core, loads config, inits DWrite metrics, spawns nvim, and
// kicks off D3D11 device creation on a separate thread.
// =========================================================================
/// Read the user's config file into the core, then push every option the
/// frontend owns. Both core-creation paths -- the early init and the
/// WSL/SSH/devcontainer deferred init -- ran this identically.
///
/// Returns void rather than an error: the only fallible call here already
/// swallows its error, since a missing config file is the normal case.
fn loadConfigAndApplyCoreOptions(app: *App) void {
    if (config_mod.getConfigFilePath(app.alloc)) |config_path| {
        defer app.alloc.free(config_path);
        const config_path_z = app.alloc.dupeZ(u8, config_path) catch null;
        if (config_path_z) |cpath| {
            defer app.alloc.free(cpath);
            _ = core.zonvie_core_load_config(app.corep, cpath.ptr);
        }
    } else |_| {}

    setLogEnabledViaCore(app, app.config.log.enabled or applog.isForced());
    if (app.ext_cmdline_enabled) core.zonvie_core_set_ext_cmdline(app.corep, 1);
    if (app.config.popup.external) core.zonvie_core_set_ext_popupmenu(app.corep, 1);
    if (app.ext_messages_enabled) core.zonvie_core_set_ext_messages(app.corep, 1);
    if (app.ext_tabline_enabled) core.zonvie_core_set_ext_tabline(app.corep, 1);
    if (app.ext_windows_enabled) core.zonvie_core_set_ext_windows(app.corep, 1);
    core.zonvie_core_set_background_opacity(app.corep, app.config.window.opacity);
    core.zonvie_core_set_blur_enabled(app.corep, if (app.config.window.blur) 1 else 0);
    // Neither the horizontal bar nor a smooth sideways scroll has anything
    // to go on without the core's sideways view reports, which are installed
    // when the UI attaches: before start.
    core.zonvie_core_set_horizontal_scroll_report(
        app.corep,
        render_helpers.horizontalScrollReportLevel(app.config.scrollbar.isHorizontal(), app.config.scroll.animation),
    );
    // [performance] sizes: zonvie_core_load_config.
}

fn doEarlyCoreInit(hwnd: c.HWND, app: *App) !void {
    const log_enabled = applog.isEnabled();
    var t1: c.LARGE_INTEGER = undefined;
    var t2: c.LARGE_INTEGER = undefined;

    // 1. Create core with callbacks
    var cb = makeCoreCbs();
    if (log_enabled) _ = c.QueryPerformanceCounter(&t1);
    app.corep = core.zonvie_core_create(&cb, @sizeOf(core.Callbacks), app);
    if (log_enabled) {
        _ = c.QueryPerformanceCounter(&t2);
        const ms = @divTrunc((t2.QuadPart - t1.QuadPart) * 1000, app_mod.g_startup_freq.QuadPart);
        applog.appLog("[win] doEarlyCoreInit: core_create {d}ms\n", .{ms});
    }

    loadConfigAndApplyCoreOptions(app);

    // 4. DWrite metrics init (font metrics calculation) -> store in early_atlas.
    // Pass the raw config family string; initMetrics walks the
    // guifont-style candidate list and picks the first loadable font.
    const initial_pt: f32 = if (app.config.font.size > 0.0) app.config.font.size else 14.0;

    if (log_enabled) _ = c.QueryPerformanceCounter(&t1);
    var atlas_val = try dwrite_d2d.Renderer.initMetrics(
        app.alloc,
        hwnd,
        app.config.font.family,
        initial_pt,
        app.config.font.size_explicit,
    );
    if (log_enabled) {
        _ = c.QueryPerformanceCounter(&t2);
        const ms = @divTrunc((t2.QuadPart - t1.QuadPart) * 1000, app_mod.g_startup_freq.QuadPart);
        applog.appLog("[win] doEarlyCoreInit: initMetrics {d}ms\n", .{ms});
    }

    app.mu.lockUncancelable(core.clock.io());
    app.dpi_scale = @as(f32, @floatFromInt(atlas_val.dpi)) / 96.0;
    app.mu.unlock(core.clock.io());
    app.cell_w_px = atlas_val.cellW();
    app.cell_h_px = atlas_val.cellH();
    app.early_atlas = atlas_val;

    // 5. Compute rows/cols from actual cell metrics
    updateRowsColsFromClientForce(hwnd, app);

    // 6. Start session: connect mode if --connect-nvim/--remote-ui was set,
    //    otherwise spawn nvim (native mode). Capture the int return: a
    //    negative value means the core thread was NOT started (-1 invalid
    //    handle, -2 thread spawn failed, -3 invalid/unsupported listen
    //    address). on_exit will not fire in that case, so we must abort
    //    startup ourselves instead of leaving a zombie window with no
    //    backing nvim.
    const start_rc: i32 = if (app.connect_addr) |addr| blk: {
        if (log_enabled) applog.appLog("[win] doEarlyCoreInit: connect mode addr={s} rows={d} cols={d}\n", .{ addr, app.surf.surface.rows, app.surf.surface.cols });
        break :blk core.zonvie_core_start_connect(app.corep, addr.ptr, addr.len, app.surf.surface.rows, app.surf.surface.cols);
    } else blk: {
        const nvim_cmd_slice = buildNativeNvimCmd(app);
        defer app.alloc.free(nvim_cmd_slice);
        const nvim_path_z = app.alloc.dupeZ(u8, nvim_cmd_slice) catch null;
        defer if (nvim_path_z) |p| app.alloc.free(p);
        const nvim_path_ptr: ?[*:0]const u8 = if (nvim_path_z) |p| p.ptr else null;

        if (log_enabled) applog.appLog("[win] doEarlyCoreInit: spawning nvim rows={d} cols={d}\n", .{ app.surf.surface.rows, app.surf.surface.cols });
        break :blk core.zonvie_core_start(app.corep, nvim_path_ptr, app.surf.surface.rows, app.surf.surface.cols);
    };

    if (start_rc != 0) {
        if (log_enabled) applog.appLog("[win] doEarlyCoreInit: core start failed rc={d}; aborting startup\n", .{start_rc});
        showCoreStartFailed(hwnd, start_rc);
        // Mark the session as already exited so the WM_CLOSE handler
        // takes the fast path (no quit dialog, no waiting on the core).
        app.neovim_exited.store(true, .release);
        // Set the global exit code so wWinMain returns 1 to the shell
        // (mirrors macOS Darwin.exit(1)). main.zig pulls this value
        // out of g_exit_code after the message loop exits — the
        // wParam passed to PostQuitMessage is intentionally ignored.
        app_mod.g_exit_code.store(1, .seq_cst);
        _ = c.PostMessageW(hwnd, c.WM_CLOSE, 0, 0);
        return;
    }
    app.nvim_spawned = true;
    app.early_core_init_done = true;

    // 7. D3D11 device init on separate thread
    app.d3d_init_cancelled.store(false, .release);
    app.d3d_init_thread = std.Thread.spawn(.{}, d3dInitThreadFn, .{app}) catch null;

    // 8. Tabline titlebar mode: trigger SWP_FRAMECHANGED immediately
    if (customFrame(app)) {
        _ = c.SetWindowPos(hwnd, null, 0, 0, 0, 0, c.SWP_FRAMECHANGED | c.SWP_NOMOVE | c.SWP_NOSIZE);
        if (log_enabled) applog.appLog("[win] WM_CREATE: SWP_FRAMECHANGED applied (overlaps nvim spawn ~50ms)\n", .{});
    }

    if (log_enabled) applog.appLog("[win] WM_CREATE: early core init done, nvim spawn started rows={d} cols={d}\n", .{ app.surf.surface.rows, app.surf.surface.cols });
}

/// WM_PAINT for the main window. Phases, as in paintExternalWindow:
/// snapshot under app.mu (snapshotMainPaint), shared atlas sync, then the
/// draw (drawMainFrame), whose row path plans, draws, asks the present gate
/// and presents.
fn paintMainWindow(hwnd: c.HWND, app: *App, log_enabled: bool) void {
    app.surf.paint_retry_deadline_ms = 0;
    app.surf.paint_retry.paintStarted();
    // Reentrant relative to either: another WM_PAINT already
    // rendering on this thread (g.lockContext() below is a
    // non-recursive std.Io.Mutex), or the TIMER_CUSTOM_SHADER_ANIM
    // handler's presentShaderAnimationFrame() mid-Present on the
    // same D3D immediate context — either one's DXGI Present()
    // can pump the Win32 message queue and deliver this WM_PAINT
    // reentrantly on the same thread.
    if (app.paintReentrancyBlocked()) {
        app.consumeReentrantPaint(hwnd);
        return;
    }
    // Also completes closes whose PostMessageW failed because the
    // UI queue was full. Successful posts are harmlessly
    // idempotent if this paint reaches the pending state first.
    external_windows.closePendingExternalWindowsOnUIThread(app);
    app.wm_paint_in_progress = true;
    defer {
        app.wm_paint_in_progress = false;
        _ = app.finishActiveOperation();
    }

    var ps: c.PAINTSTRUCT = undefined;
    const begin_hdc = c.BeginPaint(hwnd, &ps);
    defer _ = c.EndPaint(hwnd, &ps);
    if (log_enabled) {
        applog.appLog(
            "[win] BeginPaint hdc={d} rcPaint=({d},{d},{d},{d}) erase={d} reinval_all={d}\n",
            .{
                @intFromBool(begin_hdc != null),
                ps.rcPaint.left,
                ps.rcPaint.top,
                ps.rcPaint.right,
                ps.rcPaint.bottom,
                @intFromBool(ps.fErase != 0),
                @intFromBool(app.wm_paint_reinvalidate_all),
            },
        );
    }

    // While minimized, GetClientRect returns the iconic size
    // (e.g. 160x28); letting drawEx → resize run would shrink
    // swapchain/back_tex to that size and discard their contents,
    // so the next restore would Present an empty surface as a
    // gray rectangle. BeginPaint/EndPaint above still consumes
    // the paint region so Windows stops re-issuing WM_PAINT.
    if (c.IsIconic(hwnd) != 0) {
        return;
    }

    // Log first paint with content timing (startup performance)
    if (!app.first_paint_logged and app.renderer != null) {
        if (log_enabled) {
            var first_paint_t: c.LARGE_INTEGER = undefined;
            _ = c.QueryPerformanceCounter(&first_paint_t);
            const first_paint_ms = @divTrunc((first_paint_t.QuadPart - app_mod.g_startup_t0.QuadPart) * 1000, app_mod.g_startup_freq.QuadPart);
            applog.appLog("[TIMING] First WM_PAINT (renderer ready): {d}ms from main()\n", .{first_paint_ms});
        }
        app.first_paint_logged = true;
    }

    if (app.renderer == null) {
        paintMainWithoutRenderer(app, &ps, log_enabled);
        return;
    }
    // Before the snapshot, so the frame draws the state at wake-up.
    if (app.renderer) |*r| r.waitForFrameLatency();

    var dirty: ?c.RECT =
        if (ps.rcPaint.right > ps.rcPaint.left and ps.rcPaint.bottom > ps.rcPaint.top)
            ps.rcPaint
        else
            null;

    const did_need_seed = consumeMainSeedRequest(hwnd, app);
    // Force full redraw request on this paint.
    if (did_need_seed) dirty = null;

    var timing: MainPaintTiming = .{};
    if (log_enabled) {
        timing.snapshot_start_ns = core.clock.nowNs();
    }

    const glow = app_mod.glowPaintSettings(app);

    // The atlas transaction must cover the TBS and atlas snapshots,
    // not only the eventual draw. Otherwise a reset can commit
    // between acquireForPaint() and a later admission check, leaving
    // this paint with old UVs and the newly uploaded atlas.
    if (!app.beginAtlasPaintOrRequestFull(&app.surf.tbs)) return;
    defer app.endAtlasPaint();

    // TBS acquire (rotation_mu short lock).
    // Captures committed_index, paint_full, and copies pending_dirty → paint_dirty_snapshot.
    // Under app.mu, which a flush commits its rows and their cell text
    // under: the set pinned here and the cell inputs copied for the draw
    // come from the same flush.
    app.mu.lockUncancelable(core.clock.io());
    const tbs_snapshot = app.surf.tbs.acquireForPaint(app.alloc);
    if (app.renderer) |*r| r.snapshotCellInputs();
    app.mu.unlock(core.clock.io());
    defer if (app_mod.releasePaintSnapshot(
        &app.surf.tbs,
        tbs_snapshot,
        &app.surf.paint_retry,
        app.atlas_reset_active.load(.seq_cst),
    )) {
        _ = c.InvalidateRect(hwnd, null, c.FALSE);
    };

    const snap = snapshotMainPaint(hwnd, app, &tbs_snapshot) orelse {
        recoverMainPaintFailure(hwnd, app);
        return;
    };

    // A set generated against metrics this paint no longer has is
    // refused before anything is drawn, as the external driver
    // refuses it: drawn first, its rows reached back_tex at the old
    // row height and only the present was refused. The present-time
    // check stays for a change landing during the draw. After
    // the atlas recreate in the snapshot, which this paint has already
    // consumed the request for (the texture follows the atlas's
    // size at every sync, so nothing is lost).
    if (snap.row_mode and snap.committed_metrics_gen != snap.shared_metrics_gen) {
        recoverMainPaintFailure(hwnd, app);
        return;
    }

    if (log_enabled) {
        timing.snapshot_end_ns = core.clock.nowNs();
    }

    if (log_enabled) {
        applog.appLog(
            "[win] WM_PAINT rcPaint=({d},{d})-({d},{d}) dirty={s} need_seed={d} row_mode={d} rows={d} row_verts_len={d}\n",
            .{
                ps.rcPaint.left,                       ps.rcPaint.top,                        ps.rcPaint.right,                     ps.rcPaint.bottom,
                if (dirty == null) "null" else "rect", @as(u32, @intFromBool(did_need_seed)), @as(u32, @intFromBool(snap.row_mode)), snap.rows,
                snap.row_verts_len,
            },
        );
        if (snap.row_mode and snap.rows_mismatch) {
            applog.appLog(
                "[win] WM_PAINT(row) WARN rows_mismatch rows={d} max_row_end={d} row_verts_len={d}\n",
                .{ snap.rows, snap.row_mode_max_row_end, snap.row_verts_len },
            );
        }
    }

    const atlas_uploaded = syncMainAtlas(hwnd, app, &snap, log_enabled) orelse return;
    if (log_enabled and atlas_uploaded) {
        applog.appLog("[win] atlas_uploads flushed (cursor={d})\n", .{app.atlas_upload_cursor});
    }
    if (log_enabled) {
        timing.atlas_end_ns = core.clock.nowNs();
    }

    var render_ok = false;
    if (snap.gpu) |g| {
        // Lock D3D context for thread-safe rendering
        g.lockContext();
        defer g.unlockContext();
        switch (drawMainFrame(hwnd, app, g, .{
            .snap = &snap,
            .tbs_snapshot = &tbs_snapshot,
            .dirty = dirty,
            .did_need_seed = did_need_seed,
            .glow = glow,
            .atlas_uploaded = atlas_uploaded,
            .timing = timing,
            .log_enabled = log_enabled,
        })) {
            // A frame that never reached the screen owes the next one the
            // whole split layout (planMainSplit).
            .abort => {
                app.split_painted_key = 0;
                return;
            },
            .failed => app.split_painted_key = 0,
            .rendered => render_ok = true,
        }
    }

    // A Present that failed with a device-removed code sets
    // `device_lost` on the renderer and still returns normally, so a
    // paint can report success on a device that is already gone. The
    // external driver tests this right after its own present; main
    // did not, and left recovery to whatever woke the next WM_PAINT.
    // With no external window and a cursor that does not blink,
    // nothing does until Neovim redraws, so the window sat frozen.
    if (render_ok) {
        if (app.renderer) |*r| {
            if (r.device_lost) render_ok = false;
        }
    }

    // Recover dirty state if rendering failed, so the next
    // WM_PAINT will retry a full redraw instead of showing stale content.
    if (!render_ok) {
        recoverMainPaintFailure(hwnd, app);
    } else {
        app.surf.completePaintRetry();
        // What a test waits on instead of sleeping for a frame.
        applog.appLog("[trace] event=frame_done surface=1\n", .{});
        if (app.test_full_redraw_armed) {
            app.test_full_redraw_armed = false;
            applog.appLog("[trace] event=full_frame_done surface=1\n", .{});
        }
    }

    // Update IME preedit overlay (separate popup window)
    input.updateImePreeditOverlay(hwnd, app);

    // Tabline is now rendered via D3D11 texture (see renderTablineToD3D call before gpu rendering)
}

const MainPaintTiming = struct {
    snapshot_start_ns: i128 = 0,
    snapshot_end_ns: i128 = 0,
    atlas_end_ns: i128 = 0,
};

/// What one main paint read under app.mu and from the TBS committed set.
/// Everything after snapshotMainPaint decides from these values.
const MainPaintSnapshot = struct {
    row_mode: bool,
    /// The generation the committed set's vertices were generated against.
    committed_metrics_gen: u64,
    /// committed.rows: content rows from the core.
    rows: u32,
    row_verts_len: u32,
    seed_pending: bool,
    seed_clear_pending: bool,
    back_tex_valid: bool,
    surface_paint_full: bool,
    row_valid_count: u32,
    row_layout_gen: u64,
    shared_metrics_gen: u64,
    row_mode_max_row_end: u32,
    row_h_px: u32,
    scrollbar_alphas: app_mod.ScrollbarAlphas,
    atlas: ?*dwrite_d2d.Renderer,
    gpu: ?*d3d11.Renderer,
    atlas_reset_consumed: bool,
    atlas_generation: u64,
    effective_rows: u32,
    rows_mismatch: bool,
    effective_row_valid_count: u32,
    /// The TBS paint_full this paint acquired.
    paint_full: bool,
};

/// Renderer not yet initialized (deferred init pending). Fill
/// the paint rect with the colorscheme bg if Neovim has
/// already pushed default_colors_set; otherwise fall back to
/// black to match the legacy behavior. Without the bg path,
/// the early frames of startup show a black flash even when
/// the colorscheme is light.
fn paintMainWithoutRenderer(app: *App, ps: *const c.PAINTSTRUCT, log_enabled: bool) void {
    const hdc = ps.hdc;
    app.mu.lockUncancelable(core.clock.io());
    const bg_rgb = app.colorscheme_bg;
    app.mu.unlock(core.clock.io());
    if (bg_rgb != 0xFFFFFFFF) {
        // Win32 COLORREF is 0x00BBGGRR — swap from our 0x00RRGGBB.
        const r: u32 = (bg_rgb >> 16) & 0xFF;
        const g: u32 = (bg_rgb >> 8) & 0xFF;
        const b: u32 = bg_rgb & 0xFF;
        const colorref: c.COLORREF = @intCast((b << 16) | (g << 8) | r);
        if (log_enabled) applog.appLog("[win] WM_PAINT: renderer not ready, filling bg=0x{x:0>6}", .{bg_rgb});
        const brush = c.CreateSolidBrush(colorref);
        if (brush != null) {
            _ = c.FillRect(hdc, &ps.rcPaint, brush);
            _ = c.DeleteObject(@ptrCast(brush));
        } else {
            const black_brush: c.HBRUSH = @ptrCast(@alignCast(c.GetStockObject(c.BLACK_BRUSH)));
            _ = c.FillRect(hdc, &ps.rcPaint, black_brush);
        }
    } else {
        if (log_enabled) applog.appLog("[win] WM_PAINT: renderer not ready, filling black (bg unset)", .{});
        const black_brush: c.HBRUSH = @ptrCast(@alignCast(c.GetStockObject(c.BLACK_BRUSH)));
        _ = c.FillRect(hdc, &ps.rcPaint, black_brush);
    }
}

/// Consumes need_full_seed ONCE per paint. When it was set, syncs rows/cols
/// to the client, publishes the layout to the core and asks for a whole
/// surface paint.
fn consumeMainSeedRequest(hwnd: c.HWND, app: *App) bool {
    const did_need_seed = app.need_full_seed.swap(false, .seq_cst);
    if (did_need_seed) {
        // Keep rows/cols synced to client size before we snapshot row-mode state.
        app.mu.lockUncancelable(core.clock.io());
        updateRowsColsFromClientForce(hwnd, app);
        app.mu.unlock(core.clock.io());

        // IMPORTANT: do not hold app.mu while calling into core.
        updateLayoutToCore(hwnd, app);

        // Ensure we get a paint covering the whole surface.
        _ = c.InvalidateRect(hwnd, null, c.FALSE);
        app_mod.requestMainFullPaint(app);
    }
    return did_need_seed;
}

/// The one app.mu section before the draw. Consumes the surface's
/// paint_full, an atlas reset and the queued paint rects. Null when the
/// dirty-row or paint-rect snapshot could not be taken.
fn snapshotMainPaint(hwnd: c.HWND, app: *App, tbs_snapshot: *const app_mod.PaintSnapshot) ?MainPaintSnapshot {
    const committed = &app.surf.tbs.sets[tbs_snapshot.committed_index];
    const committed_cursor = &app.surf.tbs.main_cursor_sets[tbs_snapshot.cursor_index];

    app.mu.lockUncancelable(core.clock.io());
    app.surf.has_committed_cursor = committed_cursor.verts.items.len > 0;
    if (app.surf.surface.rows == 0) {
        updateRowsColsFromClient(hwnd, app);
    }

    // Read vertex-related state from TBS committed set (refcount-protected, lock-free).
    const row_mode = committed.row_mode;
    // The generation this committed set's vertices were generated
    // against. `row_layout_gen` and `shared_metrics_gen` are bumped
    // together, but the only gate below compares `row_layout_gen`
    // to THIS paint's snapshot — i.e. the already-new value — so a
    // paint landing after a guifont/linespace/DPI change and before
    // the core's re-flush passed it and drew the old set against the
    // new row height. Rows and columns need not have changed, so the
    // rows_mismatch test does not catch it either. The external
    // driver has always refused such a set.
    const committed_metrics_gen = committed.metrics_gen;

    // The surface's own "repaint everything" request, consumed the
    // way the external driver consumes its copy. Every setter also
    // raised a seed flag or the TBS one, so this driver never read
    // it; a setter that raises only this one now reaches a paint.
    const surface_paint_full_snapshot = app.surf.surface.paint_full;
    app.surf.surface.paint_full = false;
    const row_valid_count_snapshot = app.row_valid_count;
    const row_mode_max_row_end_snapshot: u32 = app.row_mode_max_row_end;

    // IMPORTANT: do NOT copy renderer/atlas structs here.
    // Take pointers to the option payloads instead.
    var atlas_ptr: ?*dwrite_d2d.Renderer = null;
    var gpu_ptr: ?*d3d11.Renderer = null;
    if (app.atlas) |*a| atlas_ptr = a;
    if (app.renderer) |*g| gpu_ptr = g;
    // Pulled every paint, as the external driver does: a push from
    // default_colors_set missed a renderer created later (deferred
    // init, device-lost recovery), which then cleared black.
    if (gpu_ptr) |g| {
        if (app.colorscheme_bg != 0xFFFFFFFF) g.setDefaultBgColor(app.colorscheme_bg);
        // Fixed by config and the band height; a DPI change that moves the
        // band repaints every row anyway.
        g.separator_fade_px = sidebar_caption.separatorFadePx(app);
    }
    var atlas_reset_consumed = false;
    var atlas_generation: u64 = 0;

    // If the glyph atlas was reset, all cached row vertex UVs are stale.
    // Request a full re-seed so the core regenerates every row.
    // Guard with renderer mutex (recreateAtlasTexture sets the flag
    // under a.mu).
    if (atlas_ptr) |a| {
        const gen = app_mod.atlasPaintGeneration(a, true);
        atlas_generation = gen.generation;
        if (gen.reset) {
            // The texture itself is resized by syncSharedAtlas
            // after app.mu is released (D3D creation can pump
            // messages).
            atlas_reset_consumed = true;
            app.need_full_seed.store(true, .seq_cst);
            app_mod.requestMainFullPaintLocked(app);
            // The full atlas upload a reset owes is asked of the
            // generation the reset bumped.
        }
    }

    // Build dirty row keys from TBS paint_dirty_snapshot (captured by acquireForPaint).
    // The bitset iterator yields sorted, unique row indices — no dedup needed.
    const dirty_row_keys = &app.surf.paint.dirty_row_keys;
    dirty_row_keys.clearRetainingCapacity();
    var paint_snapshot_ok = true;

    if (row_mode) {
        paint_snapshot_ok = app.surf.tbs.snapshotDirtyRowKeys(app.alloc, dirty_row_keys);
    }

    // Use committed.rows (content rows from core) as the baseline,
    // not app.surf.surface.rows (global grid rows) which includes
    // tabline/statusline rows that never receive vertex data.
    var effective_rows: u32 = committed.rows;
    var rows_mismatch: bool = false;
    if (row_mode and row_mode_max_row_end_snapshot != 0 and row_mode_max_row_end_snapshot < effective_rows) {
        effective_rows = row_mode_max_row_end_snapshot;
        rows_mismatch = true;
    }
    const effective_row_valid_count: u32 =
        if (effective_rows < row_valid_count_snapshot) effective_rows else row_valid_count_snapshot;

    const paint_rects_snapshot = &app.wm_paint_rects_snapshot;
    paint_rects_snapshot.clearRetainingCapacity();
    paint_rects_snapshot.ensureTotalCapacity(app.alloc, app.paint_rects.items.len) catch {
        paint_snapshot_ok = false;
    };
    if (paint_snapshot_ok) {
        paint_rects_snapshot.appendSliceAssumeCapacity(app.paint_rects.items);
        app.paint_rects.clearRetainingCapacity();
    }

    const snap: MainPaintSnapshot = .{
        .row_mode = row_mode,
        .committed_metrics_gen = committed_metrics_gen,
        .rows = committed.rows,
        .row_verts_len = @intCast(committed.row_map.items.len),
        .seed_pending = app.seed_pending,
        .seed_clear_pending = app.seed_clear_pending,
        .back_tex_valid = app.back_tex_valid,
        .surface_paint_full = surface_paint_full_snapshot,
        .row_valid_count = row_valid_count_snapshot,
        .row_layout_gen = app.row_layout_gen,
        .shared_metrics_gen = app.shared_metrics_gen,
        .row_mode_max_row_end = row_mode_max_row_end_snapshot,
        .row_h_px = app.rowHeightPx(),
        .scrollbar_alphas = app.surf.barAlphas(),
        .atlas = atlas_ptr,
        .gpu = gpu_ptr,
        .atlas_reset_consumed = atlas_reset_consumed,
        .atlas_generation = atlas_generation,
        .effective_rows = effective_rows,
        .rows_mismatch = rows_mismatch,
        .effective_row_valid_count = effective_row_valid_count,
        .paint_full = tbs_snapshot.paint_full,
    };

    app.mu.unlock(core.clock.io());

    if (!paint_snapshot_ok) return null;
    return snap;
}

/// The shared atlas texture: resized, then the uploads it is owed,
/// whichever window's paint comes first. Null when the paint was abandoned.
fn syncMainAtlas(hwnd: c.HWND, app: *App, snap: *const MainPaintSnapshot, log_enabled: bool) ?bool {
    var atlas_uploaded = false;
    if (snap.atlas) |a| {
        if (snap.gpu) |g| {
            g.lockContext();
            defer g.unlockContext();
            const sync = app_mod.syncSharedAtlas(app, a, g, snap.atlas_generation, &app.surf.atlas_seen_upload_seq);
            if (!sync.ok) {
                // Do not draw against a texture missing pixels
                // committed UVs reference. A consumed reset stays
                // owed, for the re-seed it drives.
                if (snap.atlas_reset_consumed) {
                    a.mu.lockUncancelable(core.clock.io());
                    a.atlas_reset_pending = true;
                    a.mu.unlock(core.clock.io());
                }
                recoverMainPaintFailure(hwnd, app);
                if (log_enabled) applog.appLog("[win] atlas sync failed; requeued full paint\n", .{});
                return null;
            }
            atlas_uploaded = sync.uploaded;
        }
    }
    return atlas_uploaded;
}

const MainFrameInputs = struct {
    snap: *const MainPaintSnapshot,
    tbs_snapshot: *const app_mod.PaintSnapshot,
    dirty: ?c.RECT,
    did_need_seed: bool,
    glow: app_mod.GlowPaintSettings,
    atlas_uploaded: bool,
    timing: MainPaintTiming,
    log_enabled: bool,
};

const MainDrawOutcome = enum {
    /// The paint is abandoned; its failure path has already run.
    abort,
    /// Nothing reached the screen; the caller requeues.
    failed,
    rendered,
};

/// Where the main window's content sits this paint, in client pixels.
const MainContentGeom = struct {
    client: c.RECT,
    content_width: ?u32,
    content_x_offset: ?u32,
    content_y_offset: ?u32,
    sidebar_right_width: ?u32,
    sidebar_x_px: ?i32,
    /// The captionless sidebar's overlay band, 0 without one.
    caption_band_px: i32,
    tabbar_bg_color: ?[4]f32,
    content_x_offset_i32: i32,
    content_y_offset_i32: i32,
    content_right_i32: i32,
    /// Snapped to cell boundaries; under split islands the whole drawable
    /// height, which the core lays the cards out in.
    content_height: u32,
    /// The editor card the grid is drawn in (sidebar_caption.editorCard).
    island: ?d3d11.Renderer.Island,
    /// Split islands' cards on the island ground (sidebar_caption.splitIslands
    /// with cards committed), instead of the one editor card.
    split: ?d3d11.Renderer.SplitCards,
    /// What the row frame draws for `split` (drawMainFrame), and whether its
    /// layout differs from the last frame's (app.split_painted_key).
    split_draw: ?app_mod.SplitDraw = null,
    split_relayout: bool = false,
};

fn mainContentGeom(hwnd: c.HWND, app: *App, row_h_px: u32, split_state: *const app_mod.split_plan.State) MainContentGeom {
    // Calculate content width for the "column" scrollbar layout
    var client_for_content: c.RECT = undefined;
    _ = c.GetClientRect(hwnd, &client_for_content);
    const client_width_u32: u32 = @intCast(@max(1, client_for_content.right - client_for_content.left));
    const split_islands = sidebar_caption.splitIslands(app);
    const content_width: ?u32 = if (app.config.scrollbar.isColumn() or split_islands)
        getEffectiveContentWidth(app, client_width_u32)
    else
        null;

    // Where grid 1 starts: the rule the hit tests and the
    // cursor damage rect use. Both chrome sizes are non-zero,
    // so a zero offset means no tabbar / left sidebar.
    const origin = input.surfaceOriginPx(app, true);
    const content_y_offset: ?u32 = if (origin.y > 0) @intCast(origin.y) else null;
    const content_x_offset: ?u32 = if (origin.x > 0) @intCast(origin.x) else null;

    // Pixels the grid leaves at the right: a right sidebar's, or the room a
    // left sidebar gives up mid-slide.
    const right_inset = sidebar_caption.gridInsetsPx(app).right;
    const sidebar_right_width: ?u32 = if (right_inset > 0) @intCast(right_inset) else null;
    const sidebar_x_px: ?i32 = if (app.ext_tabline_enabled and app.tabline_style == .sidebar and sidebar_caption.coveredPx(app) > 0)
        tabline_mod.sidebarRectPx(app, hwnd).left
    else
        null;

    // Tabbar background color - fallback strip shown if the
    // tabline texture is not yet generated (initial frame or
    // update failure). Track the OS light/dark theme cache so
    // the fallback matches currentTitlebarPalette().bar_bg
    // (RGB(32,32,32) dark / RGB(240,240,240) light).
    // An editor card's top margin is ground, not a tab bar.
    const tabbar_bg_color: ?[4]f32 = if (content_y_offset != null and sidebar_caption.island(app) == null)
        (if (app.config.window.titlebar_style.paintsEditorBg() and app.colorscheme_bg != 0xFFFFFFFF)
            [4]f32{
                @as(f32, @floatFromInt((app.colorscheme_bg >> 16) & 0xFF)) / 255.0,
                @as(f32, @floatFromInt((app.colorscheme_bg >> 8) & 0xFF)) / 255.0,
                @as(f32, @floatFromInt(app.colorscheme_bg & 0xFF)) / 255.0,
                1.0,
            }
        else if (g_os_dark_theme_cached)
            [4]f32{ 32.0 / 255.0, 32.0 / 255.0, 32.0 / 255.0, 1.0 }
        else
            [4]f32{ 240.0 / 255.0, 240.0 / 255.0, 240.0 / 255.0, 1.0 })
    else
        null;

    return .{
        .client = client_for_content,
        .content_width = content_width,
        .content_x_offset = content_x_offset,
        .content_y_offset = content_y_offset,
        .sidebar_right_width = sidebar_right_width,
        .sidebar_x_px = sidebar_x_px,
        .caption_band_px = if (sidebar_caption.drawsBand(app)) sidebar_caption.bandPx(app) else 0,
        .tabbar_bg_color = tabbar_bg_color,
        .content_x_offset_i32 = if (content_x_offset) |off| @intCast(off) else 0,
        .content_y_offset_i32 = if (content_y_offset) |off| @intCast(off) else 0,
        .content_right_i32 = render_helpers.mainContentRightPx(
            content_width,
            client_width_u32,
            content_x_offset orelse 0,
            sidebar_right_width orelse 0,
        ),
        // Snap viewport height to cell boundaries to match core's NDC calculation.
        // The core computes NDC using grid_rows * cell_h (snapped to cell boundaries),
        // so the D3D11 viewport must use the same snapped height to prevent sub-pixel
        // misalignment between vertex positions and scissor rects (which causes stripes).
        .content_height = if (split_islands)
            @intCast(@max(1, client_for_content.bottom - client_for_content.top - sidebar_caption.gridInsetsPx(app).bottom - @as(i32, @intCast(content_y_offset orelse 0))))
        else
            app_mod.snappedContentHeight(
                @intCast(@max(1, client_for_content.bottom - client_for_content.top - sidebar_caption.gridInsetsPx(app).bottom)),
                row_h_px,
                content_y_offset orelse 0,
            ),
        .split = if (split_islands and split_state.active) .{
            .cards = split_state.slice(),
            .origin_px = .{ @intCast(content_x_offset orelse 0), @intCast(content_y_offset orelse 0) },
            .radius_px = @intCast(app.scalePx(sidebar_caption.ISLAND_RADIUS_PT)),
            .ground_rgb = tabline_mod.islandGroundRgb(app.colorscheme_bg),
        } else null,
        .island = if (sidebar_caption.editorCard(app)) |card| .{
            .left_px = card.left,
            .top_px = card.top,
            .right_px = client_for_content.right - card.right,
            .bottom_px = client_for_content.bottom - card.bottom,
            .radius_px = @intCast(app.scalePx(sidebar_caption.ISLAND_RADIUS_PT)),
            .ground_rgb = tabline_mod.islandGroundRgb(app.colorscheme_bg),
        } else null,
    };
}

/// Split islands' draw for this paint: grid 1's pieces and run-on strips
/// from the pinned rows (split_plan.prepareFrom, a few rows read), and
/// whether the layout moved since the last frame, which then redraws whole.
/// UI thread; reads only what this paint pinned. No allocation.
fn planMainSplit(app: *App, in: MainFrameInputs, geom: *MainContentGeom, cards: d3d11.Renderer.SplitCards) void {
    const committed = &app.surf.tbs.sets[in.tbs_snapshot.committed_index];
    const row_h: i32 = @intCast(@max(1, in.snap.row_h_px));
    const cell_w: i32 = @intCast(@max(1, app.cell_w_px));
    const st = app.splitOfSet(in.tbs_snapshot.committed_index);
    app_mod.split_plan.prepareFrom(&app.split_prepared, st, app_mod.RootRowVerts{
        .row_map = committed.row_map.items,
        .pool = &app.surf.tbs.pool,
    }, cell_w, row_h);
    const segs = st.segments();
    geom.split_draw = .{ .cards = cards, .prepared = &app.split_prepared, .segments = segs };
    const key = app_mod.splitLayoutKey(cards.cards, segs, cards.origin_px, @intCast(@max(0, geom.content_right_i32)), geom.content_height);
    geom.split_relayout = key != app.split_painted_key;
    app.split_painted_key = key;
}

/// Update tabline/sidebar texture (rendered via GDI offscreen -> D3D11 texture)
/// This avoids DWM composition issues by keeping GDI rendering offscreen
fn renderMainChromeTextures(app: *App, client: c.RECT) void {
    // A captionless window's overlay (buttons, drag bar) uses the tabline
    // strip, with or without a tabline.
    if (sidebar_caption.drawsBand(app)) {
        tabline_mod.renderTablineToD3D(app, @intCast(@max(1, client.right)), @intCast(sidebar_caption.bandPx(app)));
    }
    if (app.ext_tabline_enabled) {
        if (app.tabline_style == .titlebar) {
            const tabline_width: u32 = @intCast(@max(1, client.right));
            const tabline_height: u32 = @intCast(tabline_mod.titlebarBarPx(app));
            tabline_mod.renderTablineToD3D(app, tabline_width, tabline_height);
        } else if (app.tabline_style == .sidebar) {
            // Called unconditionally: unlike the tabline, the sidebar
            // has no tab_count gate, and it draws an empty strip rather
            // than releasing anything when there are no tabs.
            const sw: u32 = @intCast(app.scalePx(@as(c_int, @intCast(app.sidebar_width_px))));
            const sh: u32 = @intCast(@max(1, client.bottom));
            tabline_mod.renderSidebarToD3D(app, sw, sh);
        }
    }
}

/// The draw, under the D3D context lock.
fn drawMainFrame(hwnd: c.HWND, app: *App, g: *d3d11.Renderer, in: MainFrameInputs) MainDrawOutcome {
    // The resize the external driver does before drawing. A
    // WM_SIZE deferred while an external window was being
    // created left the swapchain at the old size; drawEx then
    // recreated back_tex mid-paint and kept only the dirty rows
    // of the new one while still reporting it valid.
    // A failed resize fails the paint, as on the external
    // driver: drawing on would retry it inside drawEx and
    // report a partial frame over a fresh back_tex valid.
    const resized_before_draw = app_mod.resizeSurfaceIfNeeded(g, false) catch |e| {
        if (applog.isEnabled()) applog.appLog("[win] WM_PAINT pre-draw resize failed: {any}\n", .{e});
        recoverMainPaintFailure(hwnd, app);
        return .abort;
    };

    var geom = mainContentGeom(hwnd, app, in.snap.row_h_px, app.splitOfSet(in.tbs_snapshot.committed_index));
    renderMainChromeTextures(app, geom.client);
    if (geom.split) |cards| planMainSplit(app, in, &geom, cards);

    // Edit-effect shader inputs, on the UI thread that draws with them.
    // The chain renders over the full backbuffer, so iGridOrigin is where
    // the grid sits inside it: past the in-client tab bar or sidebar.
    g.cell_age = &app.cell_age;
    g.cell_text = &app.cell_text;
    g.cell_w_px = app.cell_w_px;
    g.cell_h_px = app.rowHeightPx();
    g.cursor_blink_on = app.cursor_blink.visible;
    g.shader_core = app.corep;
    g.shader_grid_origin = .{
        @floatFromInt(geom.content_x_offset orelse 0),
        @floatFromInt(geom.content_y_offset orelse 0),
    };
    // Only the chain reads iLayers; a shader-less frame does no selection.
    if (g.custom_shader_pipelines.items.len != 0)
        app_mod.fillShaderLayers(g, in.tbs_snapshot.layers.slice(), g.shader_grid_origin, g.cell_w_px, g.cell_h_px);

    // Window shader chains: states for this layout, made before the frame
    // draws (textures are created here only for a new state or size). The
    // animation timer follows a change of whether one of them animates.
    const window_chains_animated = g.window_chains_need_animation;
    app_mod.reconcileSurfaceWindowChains(app, g, in.tbs_snapshot.layers.slice(), 1, &app.window_chain_unnamed_key);
    if (g.window_chains_need_animation != window_chains_animated) updateShaderAnimTimer(hwnd, app);

    if (!in.snap.row_mode) return drawMainFlatFrame(hwnd, app, g, in, geom);
    return drawMainRowFrame(hwnd, app, g, in, geom, resized_before_draw);
}

/// Before the first row commit: background and chrome only.
fn drawMainFlatFrame(hwnd: c.HWND, app: *App, g: *d3d11.Renderer, in: MainFrameInputs, geom: MainContentGeom) MainDrawOutcome {
    const log_enabled = in.log_enabled;
    var dirty = in.dirty;
    app.surf.dropRowVBs(app);

    // A mode transition can leave a row-mode scrollbar in
    // retained back_tex. Restore it and widen this flat
    // draw's damage so the clean strip is also presented.
    const restored_scrollbar_rects = g.restoreScrollbarUnderlays() catch |e| {
        if (log_enabled) applog.appLog("restoreScrollbarUnderlay failed: {any}\n", .{e});
        recoverMainPaintFailure(hwnd, app);
        return .abort;
    };
    for (restored_scrollbar_rects) |restored| {
        const restored_rect = restored orelse continue;
        dirty = if (dirty) |old| callbacks.unionRect(old, restored_rect) else restored_rect;
    }

    // Do NOT hold app.mu here: Present can pump
    // Win32 messages, and a re-entrant handler taking
    // app.mu would self-deadlock.
    g.drawEx(&.{}, &.{}, dirty, .{ .content_width = geom.content_width, .content_y_offset = geom.content_y_offset, .content_x_offset = geom.content_x_offset, .sidebar_right_width = geom.sidebar_right_width, .sidebar_x_px = geom.sidebar_x_px, .content_height = geom.content_height, .tabbar_bg_color = geom.tabbar_bg_color, .island = geom.island, .split = geom.split, .glow_enabled = in.glow.enabled, .glow_intensity = in.glow.intensity }) catch |e| {
        if (log_enabled) applog.appLog("gpu.draw failed: {any}\n", .{e});
        return .failed;
    };
    if (geom.caption_band_px > 0) {
        sidebar_caption.drawOverlay(g) catch |e| {
            if (log_enabled) applog.appLog("caption overlay failed: {any}\n", .{e});
            return .failed;
        };
        const band: c.RECT = .{ .left = 0, .top = 0, .right = geom.client.right, .bottom = geom.caption_band_px };
        if (dirty) |old| dirty = callbacks.unionRect(old, band);
    }
    var dirty_rects: [1]c.RECT = undefined;
    if (dirty) |r| dirty_rects[0] = r;
    g.presentFromBack(dirty_rects[0..@intFromBool(dirty != null)], dirty == null) catch |e| {
        if (log_enabled) applog.appLog("presentFromBack failed: {any}\n", .{e});
        return .failed;
    };
    // No row is committed yet, so a background-only
    // frame is the whole content: back_tex is valid if
    // drawEx kept a valid one (it clears on dirty ==
    // null or opacity < 1.0) or redrew all of it.
    const draw_preserved =
        in.snap.back_tex_valid and dirty != null and g.opacity >= 1.0;
    const rendered_complete =
        !in.snap.seed_pending and dirty == null;
    commitMainBackTexValid(app, draw_preserved or rendered_complete);
    return .rendered;
}

/// Assigned rather than or-ed, so a paint that wiped back_tex can also
/// take it from true to false.
fn commitMainBackTexValid(app: *App, valid: bool) void {
    app.mu.lockUncancelable(core.clock.io());
    app.back_tex_valid = valid;
    app.mu.unlock(core.clock.io());
}

const MainRowPlan = struct {
    policy: render_helpers.PaintPolicy,
    max_valid_row: u32,
};

/// Under split islands, a frame that redraws everything: the layout moved
/// (planMainSplit), or grid 1 scrolled, whose GPU copy (applyScrollShift)
/// would move the full-width lattice band across the cards and gaps.
fn mainSplitForcesFull(geom: MainContentGeom, in: MainFrameInputs) bool {
    if (geom.split_draw == null) return false;
    return geom.split_relayout or in.tbs_snapshot.scroll_rect != null;
}

/// Which rows this paint redraws. Fills app.surf.paint.rows_to_draw.
/// Null when the paint was abandoned.
fn planMainRows(hwnd: c.HWND, app: *App, g: *d3d11.Renderer, in: MainFrameInputs, resized_before_draw: bool, split_force_full: bool) ?MainRowPlan {
    const snap = in.snap;
    const log_enabled = in.log_enabled;
    const rows_to_draw = &app.surf.paint.rows_to_draw;
    const dirty_row_keys = &app.surf.paint.dirty_row_keys;
    const paint_rects_snapshot = &app.wm_paint_rects_snapshot;

    // Transparency mode (opacity<1.0) must force full rows too:
    // preserve_back=false clears back_tex entirely in drawEx, so if only
    // dirty rows are drawn the unchanged rows disappear.  Matches
    // drawNormalExtRowMode's force_full_rows logic for external windows.
    //
    // seed_pending alone no longer forces a full redraw: when
    // back_tex_valid_snapshot is true the previous frame is preserved on
    // back_tex, so incremental dirty/scroll updates suffice. Limiting the
    // seed_pending reason to !back_tex_valid_snapshot keeps the
    // fresh-from-scratch seed path (initial attach, real resize) doing
    // full redraws while restoring partial-redraw / DXGI scroll fast paths
    // when the seed has stuck for unrelated reasons (e.g. zero validity
    // bits propagated through swapAndShiftRows after WM_SIZE no-op).
    //
    // seed_clear_pending_snapshot is the tight coupling: whenever the
    // back_tex is going to be cleared this frame (preserve_back=false via
    // the seed_clear branch), every row must be redrawn. Not every
    // seed_clear_pending setter co-sets paint_full / need_full_seed (e.g.
    // the on_vertices_row dimension-change path in storeMainRootRowLocked), so
    // relying on those flags alone leaves a window where back_tex is
    // cleared but only dirty rows are drawn — non-dirty rows show the
    // clear color until Neovim re-sends grid_line.
    //
    // An empty ps.rcPaint is not a redraw-all request. Every
    // Zonvie HWND carries WS_EX_NOREDIRECTIONBITMAP, so the
    // paint DC has no visible region and BeginPaint clips
    // rcPaint to nothing on every paint. The app's own damage
    // (tbs.pending_dirty -> dirty_row_keys, plus
    // paint_full_snapshot) is what computeRowsToDraw reads.
    // A cursor that moved to another grid forces one too.
    // cursor_erase_rows carries the row the LAST paint
    // drew the cursor on, and that row belongs to whichever
    // grid held the cursor then; everything that places it
    // — the rows_to_draw insert, markLayerCursorRow — uses
    // the grid holding it now. Under ext_multigrid every
    // window is a layer, so a cursor leaving one would have
    // its old row repainted in the wrong window and the old
    // block would stay. A window switch is a user action and
    // already repaints most of the surface. Same reasoning,
    // and the same fix, as drawNormalExternalSurfaceRowMode.
    const cursor_grid_changed =
        in.tbs_snapshot.cursor_layer_grid_id != app.surf.paint.last_painted_cursor_grid;
    // Everything seed-shaped is this driver's own
    // "repaint everything" request; the terms both drivers
    // share live in render_helpers.paintPolicy.
    const paint_policy = render_helpers.paintPolicy(.{
        .force_full =
            resized_before_draw or
            in.did_need_seed or
            snap.paint_full or
            snap.surface_paint_full or
            snap.seed_clear_pending or
            (snap.seed_pending and !snap.back_tex_valid) or
            split_force_full,
        .cursor_grid_changed = cursor_grid_changed,
        .glow_enabled = in.glow.enabled,
        .opacity = g.opacity,
        .back_tex_valid = snap.back_tex_valid,
    });
    const force_full_rows = paint_policy.force_full_rows;

    if (log_enabled) {
        applog.appLog(
            "[win] force_full_rows={d} seed={d} nodirty={d} paintfull={d} seedclear={d} seedpend_notex={d} glow={d} opacity={d} resized={d} surfacefull={d} split={d} cursorgrid={d}\n",
            .{
                @intFromBool(force_full_rows),
                @intFromBool(in.did_need_seed),
                @intFromBool(in.dirty == null),
                @intFromBool(snap.paint_full),
                @intFromBool(snap.seed_clear_pending),
                @intFromBool(snap.seed_pending and !snap.back_tex_valid),
                @intFromBool(in.glow.enabled),
                @intFromBool(g.opacity < 1.0),
                @intFromBool(resized_before_draw),
                @intFromBool(snap.surface_paint_full),
                @intFromBool(split_force_full),
                @intFromBool(cursor_grid_changed),
            },
        );
    }

    const effective_rows = snap.effective_rows;
    const row_verts_len = snap.row_verts_len;
    const total_rows_for_enum: u32 = if (effective_rows != 0) effective_rows else row_verts_len;
    const max_valid_row: u32 = @min(row_verts_len, snap.rows);

    if (!app_mod.computeRowsToDraw(
        app.alloc,
        rows_to_draw,
        force_full_rows,
        dirty_row_keys.items,
        total_rows_for_enum,
        max_valid_row,
    )) {
        recoverMainPaintFailure(hwnd, app);
        return null;
    }

    // If atlas was uploaded but no content row will be drawn in this frame,
    // request a full repaint so newly uploaded glyphs become visible.
    if (render_helpers.atlasUploadOwesFullPaint(
        in.atlas_uploaded,
        app_mod.paintDrawsContentRows(rows_to_draw.items, in.tbs_snapshot.layer_damage),
    )) {
        app_mod.requestMainFullPaint(app);
        app.surf.tbs.requestFullPaint();
        _ = c.InvalidateRect(hwnd, null, c.FALSE);
    }

    if (log_enabled) {
        applog.appLog(
            "[win] WM_PAINT(row) force_full_rows={d} rows_to_draw={d} dirty_keys={d} row_verts_len={d}\n",
            .{
                @as(u32, @intFromBool(force_full_rows)),
                rows_to_draw.items.len,
                dirty_row_keys.items.len,
                row_verts_len,
            },
        );
        if (force_full_rows and effective_rows == 0) {
            applog.appLog(
                "[win] WM_PAINT(row) WARN rows_unknown skip_present rows_to_draw={d} row_verts_len={d}\n",
                .{ rows_to_draw.items.len, row_verts_len },
            );
        }
        if (force_full_rows and effective_rows != 0 and rows_to_draw.items.len != effective_rows) {
            applog.appLog(
                "[win] WM_PAINT(row) WARN partial_full_rows rows={d} rows_to_draw={d}\n",
                .{ effective_rows, rows_to_draw.items.len },
            );
        }
        if (!force_full_rows and rows_to_draw.items.len == 0 and (dirty_row_keys.items.len != 0 or paint_rects_snapshot.items.len != 0)) {
            applog.appLog(
                "[win] WM_PAINT(row) WARN empty_rows_to_draw rows={d} row_verts_len={d} dirty_keys={d} paint_rects={d}\n",
                .{ snap.rows, row_verts_len, dirty_row_keys.items.len, paint_rects_snapshot.items.len },
            );
        }
    }

    return .{ .policy = paint_policy, .max_valid_row = max_valid_row };
}

/// Where the committed cursor sits, from the same TBS transaction as the
/// rows.
const MainCursorPlan = struct {
    verts: []const core.Vertex,
    grid: i64,
    layer_origin_px: [2]i32,
    layer_origin: [2]f32,
    bounds: ?core.cursor_rect.Rect,
    /// Grid-local rows of the cursor's own grid: where the previous cursor
    /// was baked into back_tex, and where this one lands.
    erase_rows: [2]?u32,
};

fn planMainCursor(app: *App, in: MainFrameInputs, geom: MainContentGeom) MainCursorPlan {
    const tbs_snapshot = in.tbs_snapshot;
    const committed_cursor = &app.surf.tbs.main_cursor_sets[tbs_snapshot.cursor_index];
    const cursor_verts_snapshot: []const core.Vertex = committed_cursor.verts.items;
    if (in.log_enabled) applog.appLog("[win] WM_PAINT(row) cursor_verts.len={d}\n", .{cursor_verts_snapshot.len});

    // Core vertices are grid-local pixels. The root grid's
    // layer sits at the surface origin, but a cursor in
    // any other grid the surface draws as a layer needs
    // that layer's origin added before its position means
    // anything in screen space.
    // Keyed on the grid the snapshot says holds the cursor,
    // the same transaction as the vertices.
    var cursor_layer_origin_px = render_helpers.layerOriginPx(
        app_mod.SurfaceLayer,
        tbs_snapshot.layers.slice(),
        tbs_snapshot.cursor_layer_grid_id,
        1,
    );
    // Under split islands a cursor on grid 1 (the cmdline, a statusline)
    // moves with the piece that shows its cell.
    if (geom.split_draw != null and tbs_snapshot.cursor_layer_grid_id == 1) {
        const d = app_mod.split_plan.cursorShift(app.splitOfSet(tbs_snapshot.committed_index), cursor_verts_snapshot, @intCast(@max(1, app.cell_w_px)), @intCast(@max(1, in.snap.row_h_px)));
        cursor_layer_origin_px[0] += d[0];
        cursor_layer_origin_px[1] += d[1];
    }
    const cursor_layer_x_px: f32 = @floatFromInt(cursor_layer_origin_px[0]);
    const cursor_layer_y_px: f32 = @floatFromInt(cursor_layer_origin_px[1]);

    // Where the cursor's grid sits on the surface: its
    // layer's origin plus the content viewport's, the same
    // translation the row pass draws it with. One bounds
    // serves both the damage rectangle and the shader
    // uniform.
    const cursor_origin_x: f32 = @as(f32, @floatFromInt(geom.content_x_offset orelse 0)) + cursor_layer_x_px;
    const cursor_origin_y: f32 = @as(f32, @floatFromInt(geom.content_y_offset orelse 0)) + cursor_layer_y_px;
    const cursor_bounds = core.cursor_rect.bounds(
        core.Vertex,
        cursor_verts_snapshot,
        cursor_origin_x,
        cursor_origin_y,
    );

    // Feed cursor state into the custom shader uniforms
    // (Ghostty 1.1+ iCurrentCursor / iPreviousCursor /
    // iTimeCursorChange etc.). No-op when the rect + color
    // match the last call. Ghostty's cursor shaders read
    // the y component as the BOTTOM edge of the rect
    // (center is `y - h/2`, rect spans `y-h..y`).
    if (cursor_bounds) |cb| {
        if (app.renderer) |*r_sh| {
            r_sh.setCursorShaderState(
                .{ cb.left, cb.bottom, cb.width(), cb.height() },
                cursor_verts_snapshot[0].color,
            );
            const cell = app_mod.layerCellPx(tbs_snapshot.layers.slice(), tbs_snapshot.cursor_layer_grid_id, 0, 0);
            r_sh.shader_cursor_cell_px = .{ @intCast(cell[0]), @intCast(cell[1]) };
        }
    }

    return .{
        .verts = cursor_verts_snapshot,
        // Where the cursor's own layer sits, so the overlay is
        // placed with that layer's transform rather than the
        // root grid's.
        .grid = tbs_snapshot.cursor_layer_grid_id,
        .layer_origin_px = cursor_layer_origin_px,
        .layer_origin = .{ cursor_layer_x_px, cursor_layer_y_px },
        .bounds = cursor_bounds,
        // Repainting these rows from the cursor grid's vertices is what
        // removes the previous cursor, so the overlay's blink-off clear —
        // a full-content-width band it can only refill from one grid —
        // never has to run.
        .erase_rows = .{
            app.surf.paint.last_painted_cursor_row,
            committed_cursor.last_cursor_row,
        },
    };
}

/// With the back buffer about to be cleared, consumes seed_clear_pending
/// (unless a newer layout landed) and drops validity of rows past the
/// committed grid. Returns whether this paint is a seed clear.
fn applyMainSeedClear(app: *App, in: MainFrameInputs, committed_rows: u32) bool {
    // With TBS, committed set is read-only — only clear row_valid under app.mu.
    app.mu.lockUncancelable(core.clock.io());
    defer app.mu.unlock(core.clock.io());

    // Use the snapshot rather than a live re-read so seed_clear matches the
    // value force_full_rows was computed from. If an RPC callback
    // (e.g. on_vertices_row dimension change) sets app.seed_clear_pending
    // between the snapshot and this point, the new request is handled by
    // the next WM_PAINT — never in a frame where force_full_rows was false.
    const seed_clear = in.did_need_seed or in.snap.seed_clear_pending;
    if (seed_clear) {
        // Only consume the pending flag when no RPC dimension change has
        // landed since the snapshot. A bumped row_layout_gen means the new
        // committed set will need its own clear at the new dimensions;
        // leaving seed_clear_pending=true defers that to the next paint.
        if (app.row_layout_gen == in.snap.row_layout_gen) {
            app.seed_clear_pending = false;
        }
        // Only unset validity for rows beyond current grid
        var clear_idx: usize = committed_rows;
        while (clear_idx < app.row_valid.bit_length) : (clear_idx += 1) {
            if (app.row_valid.isSet(clear_idx)) {
                app.row_valid.unset(clear_idx);
                if (app.row_valid_count > 0) {
                    app.row_valid_count -= 1;
                }
            }
        }
    }
    return seed_clear;
}

/// The bottom gutter and the chrome bands, added only to a list that
/// already has content: an empty list still means "present everything",
/// which covers them anyway.
fn addMainGutterAndChromeBands(present: *app_mod.PresentRectBuilder, geom: MainContentGeom, client: c.RECT) void {
    // Add bottom gutter rect if client area extends beyond the grid area.
    // This ensures the gutter is properly cleared in all swapchain buffers
    // during partial present, preventing ghost artifacts from stale content.
    // The gutter starts at the snapped grid bottom (content_height, derived
    // from the client and row height, so never stale).
    if (present.list.items.len != 0) {
        const grid_bottom: i32 = geom.content_y_offset_i32 + @as(i32, @intCast(geom.content_height));
        if (grid_bottom > 0 and grid_bottom < client.bottom) {
            const gutter_rc: c.RECT = .{
                .left = 0,
                .top = grid_bottom,
                .right = client.right,
                .bottom = client.bottom,
            };
            present.add(gutter_rc);
        }
    }

    // The gutter and chrome bands widen only a list that
    // already has content, so they come after everything
    // that can make it non-empty, the layers included.
    // The chrome outside the content area — the tabline with
    // its close and new-tab buttons, the caption buttons, the
    // sidebar — is redrawn into back_tex on EVERY paint, from
    // hover state that produces no row damage and no paint
    // rect. Without its band here it reached the screen only on
    // a frame that happened to present in full: the moment
    // anything else put a rect in this list (a blinking cursor
    // is enough), the present went partial and the newly drawn
    // hover was left in back_tex.
    if (present.list.items.len != 0) {
        if (geom.caption_band_px > 0) {
            present.add(.{ .left = 0, .top = 0, .right = client.right, .bottom = geom.caption_band_px });
        }
        if (geom.content_y_offset_i32 > 0) {
            present.add(.{ .left = 0, .top = 0, .right = client.right, .bottom = geom.content_y_offset_i32 });
        }
        if (geom.content_x_offset_i32 > 0) {
            present.add(.{ .left = 0, .top = 0, .right = geom.content_x_offset_i32, .bottom = client.bottom });
        }
        if (geom.sidebar_right_width) |rw| {
            const right_strip_left: i32 =
                client.right - @as(i32, @intCast(rw));
            if (rw > 0 and right_strip_left > 0) {
                present.add(.{ .left = right_strip_left, .top = 0, .right = client.right, .bottom = client.bottom });
            }
        }
    }
}

/// DEBUG: the real present rects (rcPaint is NOT reliable in union cases).
fn logMainPresentRects(present_rects: []const c.RECT, rows_to_draw_len: usize, cursor_damage: []const ?c.RECT) void {
    applog.appLog(
        "[win] WM_PAINT(row) present_rects={d} (rows_to_draw={d})\n",
        .{ present_rects.len, rows_to_draw_len },
    );

    if (present_rects.len != 0) {
        var u: c.RECT = present_rects[0];
        var j: usize = 1;
        while (j < present_rects.len) : (j += 1) {
            u = callbacks.unionRect(u, present_rects[j]);
        }

        applog.appLog(
            "[win]   present_union=({d},{d})-({d},{d})\n",
            .{ u.left, u.top, u.right, u.bottom },
        );

        var k: usize = 0;
        while (k < present_rects.len) : (k += 1) {
            const r = present_rects[k];
            applog.appLog(
                "[win]   present[{d}]=({d},{d})-({d},{d})\n",
                .{ k, r.left, r.top, r.right, r.bottom },
            );
        }
    } else {
        applog.appLog("[win]   present_rects is EMPTY\n", .{});
    }

    for (cursor_damage) |rc| {
        const cr = rc orelse continue;
        applog.appLog(
            "[win]   cursor_rc=({d},{d})-({d},{d})\n",
            .{ cr.left, cr.top, cr.right, cr.bottom },
        );
    }
}

/// Row-mode: plan, draw, gate, present.
fn drawMainRowFrame(
    hwnd: c.HWND,
    app: *App,
    g: *d3d11.Renderer,
    in: MainFrameInputs,
    geom: MainContentGeom,
    resized_before_draw: bool,
) MainDrawOutcome {
    const snap = in.snap;
    const tbs_snapshot = in.tbs_snapshot;
    const log_enabled = in.log_enabled;
    const committed = &app.surf.tbs.sets[tbs_snapshot.committed_index];
    const committed_cursor = &app.surf.tbs.main_cursor_sets[tbs_snapshot.cursor_index];
    const rows_to_draw = &app.surf.paint.rows_to_draw;
    const paint_rects_snapshot = &app.wm_paint_rects_snapshot;
    const effective_rows = snap.effective_rows;
    const row_verts_len = snap.row_verts_len;

    var t_row_start_ns: i128 = 0;
    var t_present_start_ns: i128 = 0;
    if (log_enabled) {
        t_row_start_ns = core.clock.nowNs();
    }

    // --- Plan ---
    const plan = planMainRows(hwnd, app, g, in, resized_before_draw, mainSplitForcesFull(geom, in)) orelse return .abort;
    const force_full_rows = plan.policy.force_full_rows;
    const max_valid_row = plan.max_valid_row;

    // --- Build present dirty from actual drawn row_rc + cursor_rc (don't use rcPaint) ---
    const cursor = planMainCursor(app, in, geom);
    var client: c.RECT = undefined;
    _ = c.GetClientRect(hwnd, &client);

    // cell_h + linespace, as the external driver reads it.
    const row_h_px: i32 = @intCast(snap.row_h_px);

    if (!render_helpers.insertCursorEraseRows(
        app.alloc,
        rows_to_draw,
        cursor.erase_rows,
        max_valid_row,
        cursor.grid == 1,
    )) {
        recoverMainPaintFailure(hwnd, app);
        return .abort;
    }

    // Reserve every rect this paint can add: one span per
    // row the pass may end up redrawing, the copied paint
    // damage, one per layer, and twelve singletons — restored
    // and captured for each of the two scrollbars, rcPaint,
    // gutter, three cursor rects, three chrome strips.
    var present = app_mod.PresentRectBuilder.begin(
        &app.surf.paint.present_rects,
        app.alloc,
        render_helpers.presentRectCapacity(
            max_valid_row,
            effective_rows,
            tbs_snapshot.layers.len,
            paint_rects_snapshot.items.len + 12,
        ),
    );
    const present_rects = present.list;

    // The scrollbar is alpha-blended into retained back_tex.
    // Restore only its narrow saved underlay before applying
    // this frame's row/cursor updates; the returned strip is
    // real back_tex damage and must reach every swapchain
    // buffer through the per-buffer damage queue.
    const restored_scrollbar_rects = g.restoreScrollbarUnderlays() catch |e| {
        if (log_enabled) applog.appLog("restoreScrollbarUnderlay failed: {any}\n", .{e});
        recoverMainPaintFailure(hwnd, app);
        return .abort;
    };
    for (restored_scrollbar_rects) |restored| present.addOpt(restored);

    // Build full-width present_rects initially.
    // Add content_y_offset for ext_tabline (present_rects are in screen coords)
    const present_y_offset: i32 = geom.content_y_offset_i32;
    if (geom.split_draw) |sd| {
        // Split islands: each row only where its pieces paint it, not the
        // full width across the cards and gaps.
        const cell_w_px: i32 = @intCast(@max(1, app.cell_w_px));
        var at: [split_plan.max_segments]split_plan.Rect = undefined;
        for (rows_to_draw.items) |row| {
            const k = split_plan.rootRowRects(sd.prepared.pieceSlice(), row, row + 1, row_h_px, &at);
            for (at[0..k]) |r| present.addOpt(render_helpers.splitSpanPresentRect(
                c.RECT,
                r.x,
                r.y,
                r.right(),
                r.bottom(),
                geom.content_x_offset_i32,
                present_y_offset,
                cell_w_px,
                row_h_px,
                client.right,
                client.bottom,
            ));
        }
        if (rows_to_draw.items.len == 0) present.addOpt(in.dirty);
    } else if (rows_to_draw.items.len != 0) {
        present.addRowSpans(rows_to_draw.items, present_y_offset, client.right, row_h_px);
    } else {
        present.addOpt(in.dirty);
    }

    // Always include explicit paint rects (cursor damage) in present set.
    for (paint_rects_snapshot.items) |r| present.add(r);
    // Shared with the external driver.
    var cursor_damage = render_helpers.cursorDamageRects(
        c.RECT,
        cursor.erase_rows,
        cursor.bounds,
        geom.content_x_offset_i32,
        geom.content_y_offset_i32,
        geom.content_right_i32,
        cursor.layer_origin_px[1],
        app_mod.layerCellPx(tbs_snapshot.layers.slice(), cursor.grid, 0, row_h_px)[1],
        client.right,
        client.bottom,
    );
    // Split islands: a window's cursor rows are that window's columns (its
    // scissor is layer-bounded); the content-wide bands would reach across
    // the other cards.
    if (geom.split_draw != null and cursor.grid != 1) {
        for (tbs_snapshot.layers.slice()) |l| {
            if (l.grid_id != cursor.grid) continue;
            const cell_w_px = app_mod.layerCellPx(tbs_snapshot.layers.slice(), cursor.grid, @intCast(@max(1, app.cell_w_px)), row_h_px)[0];
            const left = geom.content_x_offset_i32 + l.x_px - cell_w_px;
            const right = geom.content_x_offset_i32 + l.x_px + @as(i32, @intCast(l.cols)) * cell_w_px + cell_w_px;
            for (cursor_damage[0..2]) |*slot| {
                const rc = slot.* orelse continue;
                const clipped: c.RECT = .{ .left = @max(rc.left, left), .top = rc.top, .right = @min(rc.right, right), .bottom = rc.bottom };
                slot.* = if (clipped.right > clipped.left) clipped else null;
            }
            break;
        }
    }
    for (cursor_damage) |rc| present.addOpt(rc);

    // row-setup drawEx is the ONLY drawEx in row-mode WM_PAINT.
    // When did_need_seed is true, we must NOT preserve old back buffer contents,
    // so integrate "seed-clear" behavior here (no extra drawEx).
    const seed_clear = applyMainSeedClear(app, in, committed.rows);

    // Gate preservation on back_tex_valid (mirror of macOS hasPresentedOnce
    // plus explicit invalidation on font/linespace/DPI changes) rather than
    // on !seed_pending. seed_pending alone gets stuck in a dead state when
    // a scroll arrives before Neovim finishes re-sending grid_line for all
    // rows: swapAndShiftRows propagates zero validity bits through every
    // shifted slot, row_valid_count never reaches total_rows, and the old
    // gating cleared back_tex on every frame.
    // Transparency mode (opacity<1.0) must still force clear: premultiplied
    // alpha blending accumulates on retained back_tex, producing faint ghost
    // text on rows that are drawn over without an intervening clear (matches
    // external window logic in drawNormalExtRowMode).
    // From the shared policy: it also refuses on paint_full and on a
    // cursor that changed grid, both cases where force_full_rows is
    // true and every row redraws anyway.
    const preserve_back = plan.policy.preserve_back;
    if (log_enabled) applog.appLog(
        "[win] WM_PAINT(row) setup preserve_back={d} did_need_seed={d} seed_pending={d} seed_clear={d}\n",
        .{
            @as(u32, @intFromBool(preserve_back)),
            @as(u32, @intFromBool(in.did_need_seed)),
            @as(u32, @intFromBool(snap.seed_pending)),
            @as(u32, @intFromBool(seed_clear)),
        },
    );

    const row_draw_params = app_mod.RowModeDrawParams{
        .content_height = geom.content_height,
        .row_h_px = row_h_px,
        .x_offset = geom.content_x_offset_i32,
        .y_offset = geom.content_y_offset_i32,
        .content_right = geom.content_right_i32,
        .preserve_back = preserve_back,
        // Per-row scissor when we're either past seed mode or
        // preserving a valid back_tex (incremental updates on top of
        // a previously-painted frame). Only the fresh-from-scratch
        // seed path (back_tex_valid=false) keeps the full-area scissor.
        .use_row_scissor = !snap.seed_pending or snap.back_tex_valid,
        .root_rows_may_be_empty = tbs_snapshot.layers.len > 1,
        .content_width = geom.content_width,
        .content_y_offset = geom.content_y_offset,
        .content_x_offset = geom.content_x_offset,
        .sidebar_right_width = geom.sidebar_right_width,
        .sidebar_x_px = geom.sidebar_x_px,
        .tabbar_bg_color = geom.tabbar_bg_color,
        .island = geom.island,
        .split = geom.split_draw,
        // The root layer drives the pixel space core
        // vertices arrive in. It sits at the surface origin
        // today; an anchored float will carry its own
        // offset once the core emits multi-layer layouts.
        .layer_origin_x_px = if (tbs_snapshot.layers.root()) |l| @floatFromInt(l.x_px) else 0,
        .layer_origin_y_px = if (tbs_snapshot.layers.root()) |l| @floatFromInt(l.y_px) else 0,
    };

    // --- Draw ---
    // Shared with the external driver: row VBs, the scroll
    // pixel shift, the layer plan and its present rects, then
    // the row frame.
    const pass = app_mod.drawSurfaceRowPass(g, app, .of(&app.surf), .{
        .snapshot = tbs_snapshot.*,
        .rows_to_draw = rows_to_draw,
        .row_vb_len = committed.row_map.items.len,
        .total_rows = effective_rows,
        .preserve_back = preserve_back,
        .cell_w_px = @intCast(@max(1, app.cell_w_px)),
        .layer_present = .{
            .present = &present,
            .right = client.right,
            .bottom = client.bottom,
            .cursor_grid = cursor.grid,
            .cursor_rows = cursor.erase_rows,
        },
        .ease = app_mod.LayerEaseInput.of(app),
        .frame = .{
            .root_grid_id = 1,
            .layers = &.{},
            .row_map = committed.row_map.items,
            .rows_to_draw = &.{},
            .cursor_verts = cursor.verts,
            .cursor_row = committed_cursor.last_cursor_row,
            .cursor_grid = cursor.grid,
            .cursor_erase_rows = cursor.erase_rows,
            .cursor_layer_origin = cursor.layer_origin,
            .blink_visible = app.cursor_blink.visible and !g.shaderDrawsCursorNow(),
            .force_full_rows = force_full_rows,
            .glow = if (in.glow.enabled) app_mod.RowFrameGlow{
                .intensity = in.glow.intensity,
                .radius_scale = in.glow.radius_scale,
                .cursor_visible = app.cursor_blink.visible and !g.shaderDrawsCursorNow(),
            } else null,
            .draw_params = row_draw_params,
            .log_enabled = log_enabled,
        },
    }) catch {
        recoverMainPaintFailure(hwnd, app);
        return .abort;
    };
    if (geom.caption_band_px > 0) {
        sidebar_caption.drawOverlay(g) catch {
            recoverMainPaintFailure(hwnd, app);
            return .abort;
        };
        // Drawn after the window stage: into the frame copy as well.
        if (g.window_chain_count != 0) g.syncWindowCompositeRect(.{ .left = 0, .top = 0, .right = client.right, .bottom = @intCast(geom.caption_band_px) });
    }
    addMainGutterAndChromeBands(&present, geom, client);

    // The client rect can be a resize ahead of the buffer.
    present.finish(g.width, g.height);

    if (applog.isEnabled()) logMainPresentRects(present_rects.items, rows_to_draw.items.len, &cursor_damage);

    const row_frame = pass.frame;
    if (row_frame.row_vb_budget_exceeded) {
        app_mod.failRowVbBudget(app, &app.surf.tbs, tbs_snapshot.layers.slice());
        return .abort;
    }

    if (log_enabled) applog.appLog(
        "[win] WM_PAINT(row) seed_state rows={d} row_valid={d} rows_to_draw={d} row_verts_len={d} committed_rows={d} committed_cols={d} row_map_len={d}\n",
        .{ snap.rows, snap.row_valid_count, rows_to_draw.items.len, row_verts_len, committed.rows, committed.cols, committed.row_map.items.len },
    );

    const row_draw_result = row_frame.rows;
    const drawn_rows = row_draw_result.metrics.drawn_rows;
    const skipped_empty = row_draw_result.metrics.skipped_empty;
    const failed_rows = row_draw_result.metrics.failed_rows;
    const first_empty_row = row_draw_result.metrics.first_empty_row;
    const log_vb_upload_rows = row_draw_result.metrics.vb_upload_rows;
    const log_vb_upload_rows_bytes = row_draw_result.metrics.vb_upload_rows_bytes;
    const log_vb_upload_ns = row_draw_result.metrics.vb_upload_ns;
    const log_draw_vb_ns = row_draw_result.metrics.draw_vb_ns;

    if (log_enabled) {
        applog.appLog(
            "[win] WM_PAINT(row-vb) drawn_rows={d} skipped_empty={d} rows_to_draw={d}\n",
            .{ drawn_rows, skipped_empty, rows_to_draw.items.len },
        );
        if (first_empty_row) |erow| {
            applog.appLog(
                "[win] WM_PAINT(row-vb) WARN empty_row={d} rows={d} row_verts_len={d}\n",
                .{ erow, snap.rows, row_verts_len },
            );
        }
    }

    if (log_enabled and force_full_rows and skipped_empty != 0) {
        applog.appLog(
            "[win] WM_PAINT(row) WARN skip_present missing_rows={d} rows={d} row_verts_len={d}\n",
            .{ skipped_empty, snap.rows, row_verts_len },
        );
    }

    if (log_enabled) {
        var log_present_rects_area_px: u64 = 0;

        // --- log: present_rects area (sum of rect areas) ---
        if (present_rects.items.len != 0) {
            var pi: usize = 0;
            while (pi < present_rects.items.len) : (pi += 1) {
                const r = present_rects.items[pi];
                const w_i32: i32 = r.right - r.left;
                const h_i32: i32 = r.bottom - r.top;
                if (w_i32 > 0 and h_i32 > 0) {
                    log_present_rects_area_px +=
                        @as(u64, @intCast(w_i32)) * @as(u64, @intCast(h_i32));
                }
            }
        }

        applog.appLog(
            "[win] WM_PAINT(row-frame) drawn_rows={d} rows_to_draw={d} present_rects={d} present_area_px={d} vb_upload_rows={d} vb_upload_rows_bytes={d} vb_upload_cursor={d} vb_upload_cursor_bytes={d}\n",
            .{
                drawn_rows,
                rows_to_draw.items.len,
                present_rects.items.len,
                log_present_rects_area_px,
                log_vb_upload_rows,
                log_vb_upload_rows_bytes,
                @as(u32, if (cursor.verts.len != 0) 1 else 0),
                @as(u64, cursor.verts.len * @sizeOf(core.Vertex)),
            },
        );
    }

    if (log_enabled) {
        t_present_start_ns = core.clock.nowNs();
    }

    // --- Present gate ---
    var layout_ok: bool = true;
    var metrics_ok: bool = true;
    app.mu.lockUncancelable(core.clock.io());
    layout_ok = app.row_layout_gen == snap.row_layout_gen;
    metrics_ok = snap.row_mode and snap.committed_metrics_gen == app.shared_metrics_gen;
    app.mu.unlock(core.clock.io());

    // Shared with the external driver (render_helpers.presentGate);
    // the seed and chrome terms are this surface's own.
    // A paint against a newer layout or metrics, or with
    // rows that never reached back_tex, is refused and the
    // common recovery path requeues a full redraw.
    var present_in = render_helpers.mainPresentGateInputs(.{
        .layout_ok = layout_ok,
        .metrics_ok = !snap.row_mode or metrics_ok,
        .frame_incomplete = row_frame.incomplete(),
        .force_full_rows = force_full_rows,
        .preserve_back = preserve_back,
        .rows = effective_rows,
        .rows_to_draw = rows_to_draw.items.len,
        .skipped_empty = skipped_empty,
        .custom_shader = g.custom_shader_pipelines.items.len != 0,
        .present_rects = present_rects.items.len,
        .present_rects_overflowed = present.full,
        .seed = .{
            .pending = snap.seed_pending,
            .clear = seed_clear,
            .back_tex_valid = snap.back_tex_valid,
            .rows_mismatch = snap.rows_mismatch,
            .row_valid_count = snap.effective_row_valid_count,
        },
    });
    const allow_present = render_helpers.presentGate(present_in).verdict == .present;

    if (log_enabled) applog.appLog(
        "[win] allow_present={} seed_pending={} preserve_back={} back_tex_valid={} rows_mismatch={} effective_rows={d} row_valid={d} skipped_empty={d} failed_rows={d} empty_rows={d} rows_to_draw={d} force_full_rows={} layers={d}\n",
        .{
            allow_present,
            snap.seed_pending,
            preserve_back,
            snap.back_tex_valid,
            snap.rows_mismatch,
            effective_rows,
            snap.effective_row_valid_count,
            skipped_empty,
            failed_rows,
            row_draw_result.metrics.empty_rows,
            rows_to_draw.items.len,
            force_full_rows,
            tbs_snapshot.layers.len,
        },
    );

    // A smooth scroll still moving needs the next frame; the vblank-paced
    // present keeps this loop at the display rate.
    if (pass.ease_moving) _ = c.InvalidateRect(hwnd, null, c.FALSE);

    // --- Present ---
    var render_ok = false;
    if (allow_present) {
        render_ok = presentMainRowFrame(hwnd, app, g, &present, &present_in, snap, client, log_enabled);
    } else if (log_enabled) {
        var resize_age_ms: i64 = -1;
        const last_resize_ns = app.last_resize_ns;
        if (last_resize_ns != 0) {
            const now_ns = core.clock.nowNs();
            const diff_ns = now_ns - last_resize_ns;
            if (diff_ns > 0) {
                resize_age_ms = @intCast(@divTrunc(diff_ns, 1_000_000));
            } else {
                resize_age_ms = 0;
            }
        }
        applog.appLog(
            "[win] WM_PAINT(row) skip_present seed_pending={d} rows={d} rows_cur={d} row_valid={d} rows_to_draw={d} skipped_empty={d} row_verts_len={d} force_full_rows={d} layout_gen={d} layout_ok={d} rows_mismatch={d} resize_age_ms={d}\n",
            .{
                @as(u32, @intFromBool(snap.seed_pending)),
                effective_rows,
                snap.rows,
                snap.effective_row_valid_count,
                rows_to_draw.items.len,
                skipped_empty,
                row_verts_len,
                @as(u32, @intFromBool(force_full_rows)),
                snap.row_layout_gen,
                @as(u32, @intFromBool(layout_ok)),
                @as(u32, @intFromBool(snap.rows_mismatch)),
                resize_age_ms,
            },
        );
    }

    if (log_enabled) {
        const timing = in.timing;
        const t_done_ns: i128 = core.clock.nowNs();
        const snapshot_us: u64 = @intCast(@divTrunc(@max(0, timing.snapshot_end_ns - timing.snapshot_start_ns), 1000));
        const atlas_us: u64 = @intCast(@divTrunc(@max(0, timing.atlas_end_ns - timing.snapshot_end_ns), 1000));
        const row_us: u64 = @intCast(@divTrunc(@max(0, t_present_start_ns - t_row_start_ns), 1000));
        const present_us: u64 = @intCast(@divTrunc(@max(0, t_done_ns - t_present_start_ns), 1000));
        const total_us: u64 = row_us + present_us;
        const vb_upload_us: u64 = @intCast(@divTrunc(@max(0, log_vb_upload_ns), 1000));
        const draw_vb_us: u64 = @intCast(@divTrunc(@max(0, log_draw_vb_ns), 1000));
        applog.appLog(
            "[perf] row_mode_ui snapshot_us={d} atlas_us={d} rows={d} vb_upload_us={d} draw_vb_us={d} row_us={d} present_us={d} total_us={d}\n",
            .{ snapshot_us, atlas_us, rows_to_draw.items.len, vb_upload_us, draw_vb_us, row_us, present_us, total_us },
        );
    }

    return if (render_ok) .rendered else .failed;
}

/// A frame the gate allowed: the scrollbar overlay, the present, then
/// back_tex validity and seed completion. Returns whether it presented.
fn presentMainRowFrame(
    hwnd: c.HWND,
    app: *App,
    g: *d3d11.Renderer,
    present: *app_mod.PresentRectBuilder,
    present_in: *render_helpers.PresentGateInputs,
    snap: *const MainPaintSnapshot,
    client: c.RECT,
    log_enabled: bool,
) bool {
    const present_rects = present.list;
    var render_ok = false;
    // Save only each bar's track before drawing the
    // alpha-blended overlay. The next fade/update paint
    // restores these clean copies instead of clearing and
    // regenerating the entire row set.
    const captured_scrollbar_rects = scrollbar.drawOverlay(
        app,
        g,
        scrollbar.mainBars(hwnd, app),
        snap.scrollbar_alphas,
        client.right,
        client.bottom,
        &app.surf.paint.scrollbar_vb,
        &app.surf.paint.scrollbar_vb_bytes,
    ) catch |e| {
        if (log_enabled) applog.appLog("scrollbar overlay failed: {any}\n", .{e});
        return false;
    };
    // An empty list already presents it.
    if (present_rects.items.len != 0) {
        for (captured_scrollbar_rects) |captured| present.addOpt(captured);
    }

    // When seed_clear is true, the back buffer was just cleared.
    // We must do a full present to sync the cleared state to all swapchain buffers,
    // otherwise areas not covered by partial present rects may show stale content.
    // seed_pending alone no longer forces a full present: when
    // back_tex_valid_snapshot is true the swapchain has already been
    // synced to a complete frame, and partial present rects keep
    // DXGI from copying unchanged regions every paint.
    // A custom shader writes the complete current
    // swapchain buffer from inside the present
    // (drawCustomShaderPass), while the other
    // rotating buffers record only this frame's
    // partial damage. Mark them all full so
    // disabling the shader cannot expose stale
    // shader pixels outside the dirty rectangles.
    // Re-asked: the scrollbar overlay above can have
    // overflowed the rect list since the gate ran.
    present_in.present_rects_overflowed = present.full;
    const present_gate = render_helpers.presentGate(present_in.*);
    // Split islands: narrow column rects made Present1 dearer than a whole
    // copy and present once they cover much of the client (measured), so
    // such a frame goes whole. Non-split keeps its rects.
    const force_full_present = present_gate.full or
        (sidebar_caption.splitIslands(app) and
            render_helpers.damageWarrantsFullPresent(c.RECT, present_rects.items, client.right, client.bottom));
    const present_rects_slice: []const c.RECT =
        if (force_full_present) &[_]c.RECT{} else present_rects.items;

    // NOTE: an empty rect list here is read by the
    // renderer as whole-surface damage, so this
    // paint costs a full CopyResource + Present1.
    // Skipping it instead is WRONG: main's damage
    // bookkeeping covers grid rows and the cursor
    // only, while the tabline, its close/new-tab
    // buttons and the caption buttons are redrawn
    // into back_tex from hover state that produces
    // no rect at all. Skipping left every one of
    // those hovers invisible.

    if (g.presentFromBack(present_rects_slice, force_full_present)) {
        render_ok = true;
        // Two paths to a valid back_tex:
        //
        //   1. preserve_back was true AND back_tex_valid_snapshot was
        //      true. The previous paint left back_tex in a valid state
        //      and this paint only overlaid dirty rows on top of it —
        //      back_tex is still valid even if this paint didn't render
        //      every row.
        //
        //   2. We just rendered a complete frame regardless of prior
        //      state. "Complete" here is render-side completeness
        //      (skipped_empty == 0 and rows_to_draw covers every row),
        //      not Neovim-side validation (row_valid_count). The
        //      distinction matters for minimize/restore, where
        //      row_valid is unsetAll'd by WM_SIZE but row_verts still
        //      holds full pre-minimize data — a seed_clear paint
        //      redraws every row from that data and back_tex becomes
        //      complete even with row_valid_count == 0.
        //
        // Both conditions fail (preserve_back=false AND incomplete
        // render) → back_tex_valid falls to false. This is the
        // critical case for the on_vertices_row dimension-change path:
        // seed_clear bypasses the row_valid completeness check at
        // allow_present and presents anyway, so a stale snapshot value
        // must not survive a paint that wiped back_tex.
        commitMainBackTexValid(app, present_gate.back_tex_valid);
        // last_painted_cursor_row is tracked by drawCursorOverlay.
    } else |e| {
        if (log_enabled) applog.appLog("presentFromBack failed: {any}\n", .{e});
    }

    completeMainSeedIfValid(hwnd, app, snap, log_enabled);
    return render_ok;
}

/// Once every row of a pending seed is valid, ends the seed and asks for
/// one clearing full repaint.
fn completeMainSeedIfValid(hwnd: c.HWND, app: *App, snap: *const MainPaintSnapshot, log_enabled: bool) void {
    const effective_rows = snap.effective_rows;
    if (snap.seed_pending and effective_rows != 0 and snap.effective_row_valid_count == effective_rows) {
        app.mu.lockUncancelable(core.clock.io());
        app.seed_pending = false;
        app_mod.requestMainFullPaintLocked(app);
        app.seed_clear_pending = true;
        app.mu.unlock(core.clock.io());
        // Also set TBS pending_paint_full for next paint cycle.
        app.surf.tbs.requestFullPaint();
        if (log_enabled) applog.appLog(
            "[win] WM_PAINT(row) seed_complete rows={d} row_valid={d} -> request repaint\n",
            .{ effective_rows, snap.effective_row_valid_count },
        );
        _ = c.InvalidateRect(hwnd, null, c.FALSE);
    }
}

pub export fn WndProc(
    hwnd: c.HWND,
    msg: c.UINT,
    wParam: c.WPARAM,
    lParam: c.LPARAM,
) callconv(.winapi) c.LRESULT {
    switch (msg) {
        c.WM_NCCREATE => {
            if (applog.isEnabled()) applog.appLog("WM_NCCREATE hwnd={*} wParam={d} lParam=0x{x}", .{ hwnd, wParam, @as(usize, @bitCast(lParam)) });

            const cs: *c.CREATESTRUCTW = @ptrFromInt(@as(usize, @bitCast(lParam)));
            if (applog.isEnabled()) applog.appLog("  CREATESTRUCTW ptr={*} lpCreateParams={*}", .{ cs, cs.lpCreateParams });

            const lp = cs.lpCreateParams orelse {
                if (applog.isEnabled()) applog.appLog("  lpCreateParams is null -> fail", .{});
                return 0;
            };
            if (applog.isEnabled()) applog.appLog("  lpCreateParams={*}", .{lp});

            const app: *App = @ptrCast(@alignCast(lp));
            if (applog.isEnabled()) applog.appLog("  app ptr={*} align={d}", .{ app, @alignOf(App) });

            app.owned_by_hwnd = true;
            setApp(hwnd, app);
            if (applog.isEnabled()) applog.appLog("  GWLP_USERDATA set", .{});
            return 1;
        },

        // DWM custom titlebar: extend client area into titlebar
        c.WM_NCCALCSIZE => {
            if (getApp(hwnd)) |app| {
                if (customFrame(app) and wParam != 0) {
                    // When wParam is TRUE, return 0 to use entire window as client area.
                    // This removes the standard titlebar/frame.
                    if (c.IsZoomed(hwnd) != 0) {
                        // When maximized, Windows extends the window beyond the visible
                        // screen by the frame thickness (invisible resize borders).
                        // Inset the proposed rect to match the actual visible area.
                        const params: *c.NCCALCSIZE_PARAMS = @ptrFromInt(@as(usize, @bitCast(lParam)));
                        const frame_x = c.GetSystemMetrics(c.SM_CXFRAME) + c.GetSystemMetrics(c.SM_CXPADDEDBORDER);
                        const frame_y = c.GetSystemMetrics(c.SM_CYFRAME) + c.GetSystemMetrics(c.SM_CXPADDEDBORDER);
                        params.rgrc[0].left += frame_x;
                        params.rgrc[0].top += frame_y;
                        params.rgrc[0].right -= frame_x;
                        params.rgrc[0].bottom -= frame_y;
                        if (applog.isEnabled()) applog.appLog("[win] WM_NCCALCSIZE: maximized, inset by frame=({d},{d})\n", .{ frame_x, frame_y });
                    } else {
                        if (applog.isEnabled()) applog.appLog("[win] WM_NCCALCSIZE: extending client area into titlebar\n", .{});
                    }
                    return 0;
                }
            }
            return c.DefWindowProcW(hwnd, msg, wParam, lParam);
        },

        // DWM custom titlebar: hit testing for resize borders and caption dragging
        c.WM_NCHITTEST => {
            if (getApp(hwnd)) |app| {
                if (customFrame(app)) {
                    // Get cursor position in screen coordinates
                    const x = @as(i16, @truncate(lParam & 0xFFFF));
                    const y = @as(i16, @truncate((lParam >> 16) & 0xFFFF));

                    // Get window rect in screen coordinates
                    var window_rect: c.RECT = undefined;
                    _ = c.GetWindowRect(hwnd, &window_rect);

                    // Frame/border sizes for resize detection
                    const frame_x = c.GetSystemMetrics(c.SM_CXFRAME) + c.GetSystemMetrics(c.SM_CXPADDEDBORDER);
                    const frame_y = c.GetSystemMetrics(c.SM_CYFRAME) + c.GetSystemMetrics(c.SM_CXPADDEDBORDER);

                    // Check if cursor is in the scrollbar area (right edge, below tabbar).
                    // If so, don't treat it as a resize border - let it be handled as HTCLIENT.
                    // But keep rightmost 2 pixels for resize detection.
                    // Only check scrollbar area if scrollbar is enabled.
                    const tabbar_height_i16: i16 = @intCast(sidebar_caption.bandPx(app));
                    const resize_edge_width: i32 = 2; // Keep this many pixels at right edge for resize
                    const in_scrollbar_area = if (app.config.scrollbar.enabled) blk: {
                        const scrollbar_area_left = window_rect.right - @as(i32, @intFromFloat(app_mod.scrollbarReservedWidth(app.dpi_scale)));
                        const scrollbar_area_right = window_rect.right - resize_edge_width; // Leave edge for resize
                        const scrollbar_area_top = window_rect.top + tabbar_height_i16 + @as(i32, @intFromFloat(app_mod.scrollbarMargin(app.dpi_scale)));
                        const scrollbar_area_bottom = window_rect.bottom - @as(i32, @intFromFloat(app_mod.scrollbarMargin(app.dpi_scale))) - resize_edge_width;
                        break :blk x >= scrollbar_area_left and x < scrollbar_area_right and
                            y >= scrollbar_area_top and y <= scrollbar_area_bottom;
                    } else false;

                    // Check resize borders first
                    const on_left = x < window_rect.left + frame_x;
                    // Exclude scrollbar area from right-edge resize detection
                    const on_right = x >= window_rect.right - frame_x and !in_scrollbar_area;
                    const on_top = y < window_rect.top + frame_y;
                    // The horizontal bar's track lies along the bottom
                    // border: on it the press is the bar's, as the vertical
                    // bar's strip is exempt on the right. The 2 px at the
                    // window's edge stay the border's.
                    const in_hscrollbar_track = y >= window_rect.bottom - frame_y and y < window_rect.bottom - resize_edge_width and blk: {
                        var bar_pt: c.POINT = .{ .x = x, .y = y };
                        _ = c.ScreenToClient(hwnd, &bar_pt);
                        break :blk scrollbar.pointOnHorizontalTrack(scrollbar.mainBars(hwnd, app), bar_pt.x, bar_pt.y);
                    };
                    const on_bottom = y >= window_rect.bottom - frame_y and !in_scrollbar_area and !in_hscrollbar_track;

                    if (on_top) {
                        if (on_left) return c.HTTOPLEFT;
                        if (on_right) return c.HTTOPRIGHT;
                        return c.HTTOP;
                    }
                    if (on_bottom) {
                        if (on_left) return c.HTBOTTOMLEFT;
                        if (on_right) return c.HTBOTTOMRIGHT;
                        return c.HTBOTTOM;
                    }
                    if (on_left) return c.HTLEFT;
                    if (on_right) return c.HTRIGHT;

                    // Check if in tabbar area (custom caption)
                    // In client coordinates, as the paint and the other hit
                    // tests use: a maximized window's client area is inset
                    // from its window rect (WM_NCCALCSIZE).
                    // The titlebar tabs' grown bar, or the 32px drawn band.
                    const tabbar_height = sidebar_caption.bandPx(app);
                    var client_pt: c.POINT = .{ .x = x, .y = y };
                    _ = c.ScreenToClient(hwnd, &client_pt);
                    if (client_pt.y < tabbar_height and sidebar_caption.drawsBand(app)) {
                        return sidebar_caption.bandHitTest(app, hwnd, client_pt.x, client_pt.y);
                    }
                    if (client_pt.y < tabbar_height) {
                        // In tabbar area - check if clicking on interactive elements or empty space
                        var client_rect: c.RECT = undefined;
                        _ = c.GetClientRect(hwnd, &client_rect);

                        // Window buttons, tabs and the + button take the click;
                        // the empty rest of the bar drags the window.
                        app.mu.lockUncancelable(core.clock.io());
                        const tab_count = app.tabline_state.tab_count;
                        app.mu.unlock(core.clock.io());
                        return switch (tabline_mod.tablineHitTest(app, client_rect.right, tab_count, client_pt.x, client_pt.y)) {
                            .none => c.HTCAPTION,
                            else => c.HTCLIENT,
                        };
                    }

                    // Below tabbar - normal client area
                    return c.HTCLIENT;
                }
            }
            return c.DefWindowProcW(hwnd, msg, wParam, lParam);
        },

        // Custom-titlebar mode: right-click on the empty caption area (the
        // tabbar space not occupied by tabs/buttons, which WM_NCHITTEST maps
        // to HTCAPTION) pops the window's system menu — including the
        // "About zonvie" item appended in WM_CREATE. Without this, the custom
        // titlebar has no standard frame for the OS to attach that menu to.
        c.WM_NCRBUTTONUP => {
            if (getApp(hwnd)) |app| {
                if (customFrame(app) and wParam == c.HTCAPTION) {
                    if (c.GetSystemMenu(hwnd, 0)) |sysmenu| {
                        // lParam holds screen coordinates for non-client clicks.
                        const sx = @as(i16, @truncate(lParam & 0xFFFF));
                        const sy = @as(i16, @truncate((lParam >> 16) & 0xFFFF));
                        const cmd = c.TrackPopupMenu(
                            sysmenu,
                            c.TPM_RETURNCMD | c.TPM_RIGHTBUTTON,
                            @as(c_int, sx),
                            @as(c_int, sy),
                            0,
                            hwnd,
                            null,
                        );
                        if (cmd != 0) {
                            // Route through WM_SYSCOMMAND so both IDM_ABOUT and
                            // the standard verbs (Move/Size/Close/...) are handled.
                            _ = c.PostMessageW(hwnd, c.WM_SYSCOMMAND, @as(c.WPARAM, @intCast(cmd)), 0);
                        }
                    }
                    return 0;
                }
            }
            return c.DefWindowProcW(hwnd, msg, wParam, lParam);
        },

        c.WM_SYSCOMMAND => {
            // The OS reserves the low 4 bits of the command id, so mask them.
            if ((wParam & 0xFFF0) == IDM_ABOUT) {
                const ver = std.mem.span(app_mod.zonvie_version());
                var buf: [256]u8 = undefined;
                const text = std.fmt.bufPrint(&buf, "zonvie\n\nVersion {s}", .{ver}) catch "zonvie";
                // 257 elements: convert into the first 256 so wlen <= 256,
                // leaving wbuf[wlen] in range for the NUL terminator even when
                // a long tag fills `text` to its full 256 bytes.
                var wbuf: [257]u16 = undefined;
                const wlen = std.unicode.utf8ToUtf16Le(wbuf[0 .. wbuf.len - 1], text) catch 0;
                wbuf[wlen] = 0;
                _ = c.MessageBoxW(hwnd, &wbuf, about_title_w, c.MB_OK | c.MB_ICONINFORMATION);
                return 0;
            }
            return c.DefWindowProcW(hwnd, msg, wParam, lParam);
        },

        c.WM_CREATE => {
            // Debug builds no longer force logging on by default.
            // Use --log <path> or [log] config to enable.

            if (applog.isEnabled()) applog.appLog("WM_CREATE: begin (deferred init)", .{});
            if (getApp(hwnd)) |app| {
                app.hwnd = hwnd;
                app.ui_thread_id = c.GetCurrentThreadId();
                app.taskbar_created_msg = c.RegisterWindowMessageW(std.unicode.utf8ToUtf16LeStringLiteral("TaskbarCreated"));

                // Set DPI scale early so that any scalePx() calls before
                // WM_APP_DEFERRED_INIT (e.g. WM_NCHITTEST, initial layout)
                // use the correct value.
                const initial_dpi = GetDpiForWindow(hwnd);
                if (initial_dpi > 0) {
                    app.mu.lockUncancelable(core.clock.io());
                    app.dpi_scale = @as(f32, @floatFromInt(initial_dpi)) / 96.0;
                    app.mu.unlock(core.clock.io());
                    if (applog.isEnabled()) applog.appLog("[win] WM_CREATE: initial dpi={d} scale={d:.2}\n", .{ initial_dpi, app.dpi_scale });
                }

                // Accept file drops via drag & drop. The OLE target is what
                // makes the drag cursor reflect what the drop will do; it
                // turns the legacy path off when it succeeds and leaves it on
                // when it does not, so drops keep working either way.
                c.DragAcceptFiles(hwnd, 1);
                _ = c.OleInitialize(null);
                app.surf.drop_target = drop_target.register(app, hwnd, false);

                // Add "About zonvie" to the window's system menu (title-bar
                // right-click / Alt+Space). Handled in WM_SYSCOMMAND below.
                if (c.GetSystemMenu(hwnd, 0)) |sysmenu| {
                    _ = c.AppendMenuW(sysmenu, c.MF_SEPARATOR, 0, null);
                    _ = c.AppendMenuW(sysmenu, c.MF_STRING, IDM_ABOUT, about_title_w);
                }

                // Apply the OS app-theme preference to the DWM titlebar so the
                // very first frame matches the user's light/dark choice.
                // Re-applied on WM_SETTINGCHANGE / ImmersiveColorSet and
                // WM_APP_THEME_REREAD (RegNotifyChangeKeyValue worker).
                applyOsTitlebarTheme(hwnd);
                // Start the registry-watcher worker so light/dark toggles
                // taken while Zonvie is running are picked up live.
                startThemeWatcher(hwnd);

                if (app.connect_dialog) {
                    // `--connect-dialog`: the connection mode is unknown until the
                    // user chooses it, so defer everything. Show the dialog once
                    // the window exists (WM_APP_SHOW_CONNECT_DIALOG); its Connect
                    // handler populates ssh_*/devcontainer_*/ext_* and posts
                    // WM_APP_DEFERRED_INIT, which then takes the full-init path.
                    _ = c.PostMessageW(hwnd, WM_APP_SHOW_CONNECT_DIALOG, 0, 0);
                    if (applog.isEnabled()) applog.appLog("WM_CREATE: end (--connect-dialog: deferring start until dialog resolves)", .{});
                } else {
                    // Native mode: perform early core init (before deferred init)
                    // WSL/SSH/devcontainer modes use the traditional WM_APP_DEFERRED_INIT path
                    const is_remote = app.wsl_mode or app.ssh_mode or app.devcontainer_mode;
                    if (!is_remote) {
                        doEarlyCoreInit(hwnd, app) catch |e| {
                            if (applog.isEnabled()) applog.appLog("[win] WM_CREATE: doEarlyCoreInit failed: {any}\n", .{e});
                        };
                    }

                    // Post deferred init message - renderer initialization happens after window is shown
                    _ = c.PostMessageW(hwnd, WM_APP_DEFERRED_INIT, 0, 0);

                    if (applog.isEnabled()) applog.appLog("WM_CREATE: end (posted deferred init)", .{});
                }
            }
            return 0;
        },
        c.WM_PAINT => {
            const log_enabled = applog.isEnabled();
            if (log_enabled) applog.appLog("WM_PAINT tid={d}", .{c.GetCurrentThreadId()});

            if (getApp(hwnd)) |app| paintMainWindow(hwnd, app, log_enabled);

            return 0;
        },

        c.WM_SETTINGCHANGE, c.WM_THEMECHANGED => return themeMessage(hwnd, msg, wParam, lParam).?,
        WM_APP_THEME_REREAD => {
            // Posted by the registry-watcher worker thread when
            // AppsUseLightTheme changes. Re-apply to every caption-bearing
            // top-level window on this thread in one pass.
            handleThemeReread();
            return 0;
        },

        WM_APP_OPEN_FONT_PICKER => {
            // Posted from onGuiFont on `:set guifont=*`. Always clear the "*"
            // by writing the current font back (so guifont is never left as
            // "*"); open the dialog only if the first frame was already shown
            // (wParam == 1), i.e. this is an interactive request, not nvim's
            // initial attach broadcast.
            if (getApp(hwnd)) |app| {
                resetGuifontToCurrent(app);
                if (wParam == 1) {
                    openFontPicker(hwnd, app);
                }
            }
            return 0;
        },

        app_mod.WM_APP_PREPARE_GLOW => {
            if (getApp(hwnd)) |app| prepareGlowShadersOnUiThread(hwnd, app);
            return 0;
        },

        app_mod.WM_APP_SHADER_CHAINS => {
            if (getApp(hwnd)) |app| syncShaderChainsOnUiThread(hwnd, app);
            return 0;
        },

        // Per-Monitor DPI change (e.g. moving window between monitors)
        0x02E0 => { // WM_DPICHANGED
            if (getApp(hwnd)) |app| {
                const incoming_dpi: u32 = @as(u32, @intCast(wParam & 0xFFFF)); // LOWORD
                const suggested: *const c.RECT = @ptrFromInt(@as(usize, @bitCast(lParam)));
                const incoming_rect = suggested.*;

                // SetWindowPos and downstream layout work may pump messages.
                // Coalesce a nested DPI transition into the outer lifetime
                // pin instead of letting an inner defer clear the same bool.
                if (app.main_dpi_change_in_progress) {
                    app.pending_main_dpi = incoming_dpi;
                    app.pending_main_dpi_rect = incoming_rect;
                    app.main_dpi_replay_needed = true;
                    return 0;
                }
                app.main_dpi_change_in_progress = true;
                defer {
                    app.main_dpi_change_in_progress = false;
                    _ = app.finishActiveOperation();
                }
                // Device/D2D/renderer creation in WM_APP_DEVICE_LOST_RECOVER
                // can pump messages and reenter this handler on the same UI
                // thread while that handler still holds app.mu/atlas.mu for
                // parts of its own work — this handler normally acquires both
                // atlas.mu and app.mu. Apply only the suggested HWND rect in
                // that case; recovery replays the resulting DPI and metrics
                // before publishing its new renderer generation.
                if (app.device_lost_recovering) {
                    var target_rect = incoming_rect;
                    while (true) {
                        _ = c.SetWindowPos(
                            hwnd,
                            null,
                            target_rect.left,
                            target_rect.top,
                            target_rect.right - target_rect.left,
                            target_rect.bottom - target_rect.top,
                            c.SWP_NOZORDER | c.SWP_NOACTIVATE,
                        );
                        if (!app.main_dpi_replay_needed) break;
                        target_rect = app.pending_main_dpi_rect;
                        app.main_dpi_replay_needed = false;
                    }
                    return 0;
                }
                var new_dpi = incoming_dpi;
                var target_rect = incoming_rect;
                while (true) {
                    if (applog.isEnabled()) applog.appLog("[win] WM_DPICHANGED: new_dpi={d}\n", .{new_dpi});
                    applyMainDpiState(app, new_dpi);

                    // Resize window to the suggested rect from WM_DPICHANGED.
                    // Nested WM_SIZE is replayed because the DPI pin is live.
                    _ = c.SetWindowPos(
                        hwnd,
                        null,
                        target_rect.left,
                        target_rect.top,
                        target_rect.right - target_rect.left,
                        target_rect.bottom - target_rect.top,
                        c.SWP_NOZORDER | c.SWP_NOACTIVATE,
                    );

                    // SetWindowPos normally triggers WM_SIZE, but that nested
                    // handler is deliberately deferred while this pin is live.
                    updateLayoutToCore(hwnd, app);

                    if (!app.main_dpi_replay_needed) break;
                    new_dpi = app.pending_main_dpi;
                    target_rect = app.pending_main_dpi_rect;
                    app.main_dpi_replay_needed = false;
                }
            }
            return 0;
        },

        c.WM_SIZE => {
            // SIZE_MINIMIZED: skip resize to avoid sending tiny rows/cols to Neovim,
            // which would destroy split window proportions.
            const SIZE_MINIMIZED = 1;
            if (wParam == SIZE_MINIMIZED) return 0;

            if (getApp(hwnd)) |app| {
                // Boxes anchored to the bottom-right follow a resize from the
                // right or bottom edge, which sends no WM_MOVE.
                app_mod.scheduleFloatReposition(app);
                // Device/D2D/swapchain creation in WM_APP_DEVICE_LOST_RECOVER
                // can pump messages and reenter WM_SIZE on this same UI
                // thread while that handler still holds app.mu — blocking
                // here would self-deadlock. Replay the complete WM_SIZE path
                // after recovery: rebuilding the swapchain from GetClientRect
                // fixes GPU size, but does not resend rows/cols to Neovim.
                if (d3dOperationBlocked(app)) {
                    app.main_size_replay_needed = true;
                    if (app.device_lost_recovering) scheduleMainSizeReplay(hwnd, app);
                    return 0;
                }
                app.main_resize_in_progress = true;
                defer {
                    app.main_resize_in_progress = false;
                    _ = app.finishActiveOperation();
                }
                _ = c.KillTimer(hwnd, app_mod.TIMER_MAIN_SIZE_REPLAY);
                app.main_size_replay_needed = false;
                // 1) GPU state transition must not race with WM_PAINT (which holds app.mu).
                app.mu.lockUncancelable(core.clock.io());
                app.last_resize_ns = core.clock.nowNs();
                app.need_full_seed.store(true, .seq_cst);
                app.seed_pending = true;
                app.seed_clear_pending = true;
                app.row_valid_count = 0;
                if (app.row_valid.bit_length != 0) {
                    app.row_valid.unsetAll();
                }
                app.last_cursor_rect_px = null;
                // Always keep rows/cols in sync with current client size on resize.
                updateRowsColsFromClientForce(hwnd, app);

                // Track the desired terminal content size that
                // WM_APP_SNAP_MAIN_WINDOW snaps (mirrors macOS's
                // desiredTermPx). Skip when this WM_SIZE is the echo of our
                // own snap's SetWindowPos (content matches
                // last_snapped_content_*_px) so it does not overwrite the
                // desired size with the already-shrunk result.
                {
                    const dcontent = app_mod.contentSizePx(hwnd, app);
                    if (dcontent.w != app.last_snapped_content_w_px or
                        dcontent.h != app.last_snapped_content_h_px)
                    {
                        app.desired_content_w_px = dcontent.w;
                        app.desired_content_h_px = dcontent.h;
                    }
                }
                app.mu.unlock(core.clock.io());

                var rc: c.RECT = undefined;
                _ = c.GetClientRect(hwnd, &rc);

                if (applog.isEnabled()) {
                    applog.appLog(
                        "[win] WM_SIZE wParam={d} client=({d},{d})-({d},{d}) need_full_seed=1 atlas={s} gpu={s} resize_ns={d}\n",
                        .{
                            @as(u32, @intCast(wParam)),
                            rc.left,
                            rc.top,
                            rc.right,
                            rc.bottom,
                            if (app.atlas != null) "Y" else "N",
                            if (app.renderer != null) "Y" else "N",
                            app.last_resize_ns,
                        },
                    );
                }

                // 2) core layout update must be outside lock (can re-enter via callbacks).
                // Snapshot window_shown once (atomic) to avoid the TOCTOU race
                // where the RPC thread's onFlushEnd flips it between our two reads.
                const shown = app.window_shown.load(.acquire);
                if (shown) {
                    updateLayoutToCore(hwnd, app);
                }

                // Unblock RPC thread once layout is known (before window is shown).
                // Guard: app.atlas must be set (done in WM_APP_DEFERRED_INIT) before
                // unblocking. WM_SIZE fires synchronously during CreateWindowExW right
                // after WM_CREATE, at which point early_atlas exists but app.atlas is
                // still null. If we unblock here, onGuiFont fires with a null atlas and
                // the configured font is silently dropped. WM_APP_DEFERRED_INIT sets
                // app.atlas first and then calls notify_layout_ready; this WM_SIZE path
                // only matters for subsequent WM_SIZE events that arrive with updated
                // dimensions before the window is shown.
                if (app.early_core_init_done and app.nvim_spawned and !shown and app.atlas != null) {
                    if (app.corep) |corep| {
                        if (app.surf.surface.rows > 0 and app.surf.surface.cols > 0) {
                            core.zonvie_core_notify_layout_ready(corep, app.surf.surface.rows, app.surf.surface.cols);
                        }
                    }
                }

                // 3) Resize tabline child window if present
                if (app.tabline_state.hwnd) |tabline_hwnd| {
                    // HWND_TOP: some environments have Z-order issues with SWP_NOZORDER.
                    _ = c.SetWindowPos(
                        tabline_hwnd,
                        c.HWND_TOP,
                        0,
                        0,
                        rc.right,
                        app.scalePx(TablineState.TAB_BAR_HEIGHT),
                        0, // No SWP_NOZORDER - explicitly set Z-order
                    );
                }

                // 4) Trigger D3D11 resize
                // IMPORTANT: Do NOT hold app.mu during g.resize().
                // DXGI ResizeBuffers (FLIP model) can pump Win32 messages internally.
                // If a pending WM_PAINT is dispatched re-entrantly, it tries app.mu.lock()
                // on the same thread -> self-deadlock (SRWLOCK is non-reentrant).
                {
                    var gpu_ptr: ?*d3d11.Renderer = null;
                    app.mu.lockUncancelable(core.clock.io());
                    if (app.renderer) |*g| gpu_ptr = g;
                    app.mu.unlock(core.clock.io());

                    if (gpu_ptr) |g| {
                        g.resize() catch {};
                        // renderer.resize() short-circuits when client size is unchanged
                        // (e.g. minimize/restore), leaving has_presented_once true; only
                        // an actual dimension change resets it. Mirror that decision into
                        // back_tex_valid so preserve_back keeps the buffer across no-op
                        // resizes but forces a clear when the swapchain was rebuilt.
                        if (!g.has_presented_once) {
                            app.mu.lockUncancelable(core.clock.io());
                            app.back_tex_valid = false;
                            app.mu.unlock(core.clock.io());
                        }
                    }
                }
                app_mod.requestMainFullPaint(app);

                // 5) repaint
                _ = c.InvalidateRect(hwnd, null, 0);
            }
            return 0;
        },

        c.WM_MOVE => {
            if (getApp(hwnd)) |app| app_mod.scheduleFloatReposition(app);
            return 0;
        },

        WM_APP_CREATE_EXTERNAL_WINDOW => {
            if (applog.isEnabled()) applog.appLog("[win] WM_APP_CREATE_EXTERNAL_WINDOW received\n", .{});
            if (getApp(hwnd)) |app| {
                if (app.main_resize_in_progress or app.main_dpi_change_in_progress) {
                    // ResizeBuffers may have pumped this create message. Keep
                    // the retained request and let the UI-loop deadline driver
                    // retry after the swapchain transition finishes.
                    app.external_create_retry_needed = true;
                    return 0;
                }
                // Update external window colors (border/icon) before creating windows
                // This ensures colors are available for popupmenu even if cmdline wasn't shown
                external_windows.updateExternalWindowColors(app);

                // Find the single pending request whose seq matches the one
                // posted in lParam. Each onExternalWindow enqueue posts
                // one message tagged with the request's seq, so messages
                // bind 1:1 to specific requests — even if the request was
                // later coalesced (same grid_id, fields replaced, seq kept)
                // or removed (e.g., dropped from a previous session by
                // onExternalWindowClose), the lookup remains unambiguous.
                //
                // Skip if the matching entry's grid_id is currently held
                // by an is_pending_close entry in external_windows (close
                // received but deferred because paint was in progress).
                // Creating now would put() over the old entry while paint
                // still references it, leaking the old HWND. Leave the
                // request in the queue; closeExternalWindowOnUIThread re-
                // posts WM_APP_CREATE with the same seq after the destroy
                // completes, and the next pass will find the slot free.
                const msg_seq: u64 = @bitCast(lParam);
                app.mu.lockUncancelable(core.clock.io());
                if (app.external_window_create_in_progress) {
                    // HWND/D3D creation can pump another create message. Keep
                    // all requests queued and let the outer handler wake them
                    // after it has published or cancelled its own window.
                    app.mu.unlock(core.clock.io());
                    return 0;
                }
                var create_idx: ?usize = null;
                var update_existing = false;
                for (app.pending_external_windows.items, 0..) |item, i| {
                    if (item.seq != msg_seq) continue;
                    if (item.create_in_progress) {
                        app.mu.unlock(core.clock.io());
                        return 0;
                    }
                    const blocked = if (app.external_windows.get(item.grid_id)) |e| blk: {
                        update_existing = !e.is_pending_close;
                        break :blk e.is_pending_close;
                    } else false;
                    if (blocked) {
                        // Matching entry exists but is blocked — leave
                        // it; the deferred close will re-post a wake.
                        app.mu.unlock(core.clock.io());
                        return 0;
                    }
                    create_idx = i;
                    break;
                }
                if (create_idx == null) {
                    // No matching pending entry. Either the request was
                    // removed by onExternalWindowClose (old session) or
                    // consumed after a successful earlier same-seq wake.
                    // Either way, this is a no-op.
                    app.mu.unlock(core.clock.io());
                    return 0;
                }
                // Keep the request in its retained-capacity queue slot until
                // HWND, D3D renderer, heap box, and map publication all
                // succeed. Fallible UI-thread creation can then retry without
                // asking the already-known core grid to emit another callback.
                app.pending_external_windows.items[create_idx.?].create_in_progress = true;
                const req = app.pending_external_windows.items[create_idx.?];
                app.external_window_create_in_progress = true;
                app.mu.unlock(core.clock.io());

                const create_result: external_windows.ExternalWindowCreateResult = if (update_existing)
                    (if (external_windows.updateExternalWindowGeometryOnUIThread(app, req)) .obsolete else .retry)
                else
                    external_windows.createExternalWindowOnUIThread(app, req);

                app.mu.lockUncancelable(core.clock.io());
                var delay_retry = false;
                var close_published_window = false;
                for (app.pending_external_windows.items, 0..) |item, i| {
                    if (item.seq != msg_seq) continue;
                    if (item.cancel_requested) {
                        close_published_window = create_result == .published;
                        _ = app.pending_external_windows.orderedRemove(i);
                        break;
                    }
                    switch (create_result) {
                        .published => {
                            if (item.update_revision != req.update_revision) {
                                // An updater that was already waiting on app.mu
                                // can run immediately after map publication.
                                // Preserve its latest request; the next pass
                                // updates this HWND in place without discarding
                                // the surface vertices just published with it.
                                app.pending_external_windows.items[i].create_in_progress = false;
                            } else {
                                _ = app.pending_external_windows.orderedRemove(i);
                            }
                        },
                        .obsolete => {
                            if (item.update_revision != req.update_revision) {
                                app.pending_external_windows.items[i].create_in_progress = false;
                            } else {
                                _ = app.pending_external_windows.orderedRemove(i);
                            }
                        },
                        .retry => {
                            app.pending_external_windows.items[i].create_in_progress = false;
                            delay_retry = true;
                        },
                    }
                    break;
                }
                app.mu.unlock(core.clock.io());

                if (close_published_window) {
                    external_windows.closeExternalWindowOnUIThread(app, req.grid_id);
                }

                app.mu.lockUncancelable(core.clock.io());
                app.external_window_create_in_progress = false;
                const destroy_pending = app.pending_destroy_after_active_operation;
                const wake_pending = !destroy_pending and app.pending_external_windows.items.len != 0;
                app.mu.unlock(core.clock.io());

                if (wake_pending) {
                    if (delay_retry) {
                        external_windows.retryPendingExternalWindowCreates(app);
                    } else {
                        external_windows.wakePendingExternalWindowCreates(app);
                    }
                }
                external_windows.resetExternalCreateRetryIfIdle(app);
                _ = app.finishActiveOperation();
            }
            return 0;
        },

        WM_APP_CURSOR_GRID_CHANGED => {
            if (applog.isEnabled()) applog.appLog("[win] WM_APP_CURSOR_GRID_CHANGED received grid_id={d}\n", .{wParam});
            if (getApp(hwnd)) |app| {
                const grid_id: i64 = @bitCast(wParam);

                // app.last_cursor_grid is already updated synchronously by
                // onCursorGridChanged (the core callback), which also drops
                // the core's repeats for the same grid, so we only fetch
                // ext_hwnd here.
                // The flush routing's answer, staged layout included: the core
                // fires this mid-flush, before the layout that places a newly
                // opened float commits, and a committed-only scan found no host,
                // brought the MAIN window in front of the external one the cursor
                // had just entered. macOS reads its staged map for the same case.
                app.mu.lockUncancelable(core.clock.io());
                const ext_hwnd = if (callbacks.externalWindowShowingGridLocked(app, grid_id)) |shown| shown.win.hwnd else null;
                app.mu.unlock(core.clock.io());

                if (ext_hwnd) |eh| {
                    // Cursor moved to external grid - activate that window
                    _ = c.SetForegroundWindow(eh);
                    if (applog.isEnabled()) applog.appLog("[win] activated external window for grid_id={d}\n", .{grid_id});
                } else if (grid_id == CMDLINE_GRID_ID or grid_id == POPUPMENU_GRID_ID or grid_id == MESSAGE_GRID_ID or grid_id == MSG_HISTORY_GRID_ID) {
                    // Cursor moved onto a synthetic decorated grid (cmdline /
                    // popupmenu / message) whose host window has not been
                    // created yet: its WM_APP_CREATE_EXTERNAL_WINDOW is still
                    // behind us in the UI queue and the window (WS_EX_TOPMOST,
                    // shown with SW_SHOWNA) surfaces itself on creation.
                    // Activating the main window here would yank it in front of
                    // a focused float while the cmdline is shown.
                    if (applog.isEnabled()) applog.appLog("[win] special grid {d} not yet registered; skip main activation\n", .{grid_id});
                } else {
                    // Cursor moved to global grid - activate main window
                    _ = c.SetForegroundWindow(hwnd);
                    // Only invalidate if no paint is already pending from on_vertices_row.
                    // When dirty_rows, paint_full, or paint_rects is set, the pending WM_PAINT
                    // will handle cursor rendering as part of the normal draw.
                    app.mu.lockUncancelable(core.clock.io());
                    const has_pending = app.paint_rects.items.len > 0;
                    app.mu.unlock(core.clock.io());
                    if (!has_pending) {
                        _ = c.InvalidateRect(hwnd, null, c.FALSE);
                    }
                    if (applog.isEnabled()) applog.appLog("[win] activated main window (cursor on grid_id={d}) pending={}\n", .{ grid_id, has_pending });
                }
            }
            return 0;
        },

        WM_APP_CLOSE_EXTERNAL_WINDOW => {
            const grid_id: i64 = @bitCast(wParam);
            if (applog.isEnabled()) applog.appLog("[win] WM_APP_CLOSE_EXTERNAL_WINDOW received grid_id={d}\n", .{grid_id});
            if (getApp(hwnd)) |app| {
                external_windows.closeExternalWindowOnUIThread(app, grid_id);
            }
            return 0;
        },

        WM_APP_MSG_SHOW => {
            if (applog.isEnabled()) applog.appLog("[win] WM_APP_MSG_SHOW received\n", .{});
            if (getApp(hwnd)) |app| {
                // Process all pending messages
                app.mu.lockUncancelable(core.clock.io());
                var pending = app.pending_messages;
                app.pending_messages = .empty;
                app.mu.unlock(core.clock.io());
                defer pending.deinit(app.alloc);

                // Process each pending message individually based on its view_type
                for (pending.items) |req| {
                    if (req.clear) {
                        // The split view stays until the user closes it, as
                        // noice.nvim's long_message_to_split.
                        messages.clearMessagesOnUIThread(app, hwnd);
                        continue;
                    }
                    const kind_str = req.kind[0..req.kind_len];

                    // Build DisplayMessage for this request
                    var dm = DisplayMessage{};
                    @memcpy(dm.text[0..req.text_len], req.text[0..req.text_len]);
                    dm.text_len = req.text_len;
                    @memcpy(dm.kind[0..req.kind_len], req.kind[0..req.kind_len]);
                    dm.kind_len = req.kind_len;
                    dm.hl_id = req.hl_id;
                    dm.view_type = req.view_type;

                    // Process based on view_type (each message is routed individually)
                    switch (req.view_type) {
                        .mini => {
                            // Show in mini window
                            const text = dm.text[0..dm.text_len];
                            messages.updateMiniText(app, .custom, text);
                            messages.updateMiniWindows(app);

                            // Set auto-hide timer based on timeout (use separate timer for mini)
                            _ = c.KillTimer(hwnd, TIMER_MINI_AUTOHIDE);
                            const timeout_ms = messageTimerMilliseconds(req.timeout_ms);
                            if (timeout_ms > 0) {
                                _ = c.SetTimer(hwnd, TIMER_MINI_AUTOHIDE, timeout_ms, null);
                            }
                        },
                        .confirm => {
                            if (messages.isConfirmKind(kind_str)) {
                                // Kept out of the toast stack: the dialog shows
                                // only its own text, and a resend
                                // (confirm_dirty) does not add a second copy.
                                messages.showMessageWindowOnUIThread(app, dm, true);
                            } else {
                                // Any other kind a route sends here stacks as
                                // it always did, so two in one batch both show.
                                if (req.replace_last != 0) {
                                    app.display_messages.clearRetainingCapacity();
                                }
                                var append_failed = false;
                                app.display_messages.append(app.alloc, dm) catch {
                                    append_failed = true;
                                };
                                messages.showMessageWindowOnUIThread(app, dm, append_failed);
                            }
                            // Confirm dialogs don't auto-hide (only kill message window timer, not mini)
                            _ = c.KillTimer(hwnd, TIMER_MSG_AUTOHIDE);
                        },
                        .ext_float => if (req.status) |status| {
                            // showmode/showcmd/ruler are state, not a log: each
                            // channel keeps its latest text and joins the toast
                            // below the stack without timing out.
                            app.status_messages[@intFromEnum(status)] = if (dm.text_len == 0) null else dm;
                            messages.refreshToast(app);
                        } else {
                            // Floating window: the display stack. The rule is
                            // the core's, shared with macOS; replace_last
                            // replaces only the last message, as the UI spec
                            // says, where this cleared the whole stack.
                            var evict: usize = 0;
                            const stack_len = app.display_messages.items.len;
                            const action = app_mod.zonvie_core_msg_stack_plan(
                                stack_len,
                                @intCast(req.replace_last),
                                @intCast(req.append),
                                &evict,
                            );
                            var append_failed = false;
                            switch (action) {
                                app_mod.ZONVIE_MSG_STACK_REPLACE_LAST => app.display_messages.items[stack_len - 1] = dm,
                                app_mod.ZONVIE_MSG_STACK_APPEND_TO_LAST => {
                                    var last = &app.display_messages.items[stack_len - 1];
                                    const append_len = @min(req.text_len, last.text.len - last.text_len);
                                    @memcpy(last.text[last.text_len..][0..append_len], req.text[0..append_len]);
                                    last.text_len += append_len;
                                },
                                else => app.display_messages.append(app.alloc, dm) catch {
                                    append_failed = true;
                                },
                            }
                            // The eviction counted the push; a push that failed
                            // made no room to take back.
                            const drop = if (append_failed) 0 else evict;
                            for (0..@min(drop, app.display_messages.items.len)) |_| {
                                _ = app.display_messages.orderedRemove(0);
                            }
                            // Re-laying the window would turn a blocking
                            // dialog into a toast and auto-hide it.
                            if (!messages.messageWindowIsConfirm(app)) {
                                messages.showMessageWindowOnUIThread(app, dm, append_failed);
                                _ = c.KillTimer(hwnd, TIMER_MSG_AUTOHIDE);
                                const timeout_ms = messageTimerMilliseconds(req.timeout_ms);
                                if (timeout_ms > 0) {
                                    _ = c.SetTimer(hwnd, TIMER_MSG_AUTOHIDE, timeout_ms, null);
                                }
                            }
                        },
                        .notification => {
                            if (app.ensureTray(hwnd)) app.tray_icon.?.showBalloon("Neovim", dm.text[0..dm.text_len]);
                        },
                        // The core draws split itself; its statuses arrive as mini.
                        .split, .none => {},
                    }
                }
            }
            return 0;
        },

        WM_APP_MINI_UPDATE => {
            const mini_id: MiniWindowId = @enumFromInt(@as(u2, @truncate(wParam)));
            if (applog.isEnabled()) applog.appLog("[win] WM_APP_MINI_UPDATE received: {s}\n", .{@tagName(mini_id)});
            if (getApp(hwnd)) |app| {
                messages.updateMiniWindows(app);
            }
            return 0;
        },

        WM_APP_RESIZE_POPUPMENU => {
            const grid_id: i64 = @bitCast(wParam);
            if (applog.isEnabled()) applog.appLog("[win] WM_APP_RESIZE_POPUPMENU received grid_id={d}\n", .{grid_id});
            if (getApp(hwnd)) |app| {
                messages.resizeExternalWindowDeferred(app, grid_id);
            }
            return 0;
        },

        WM_APP_CLIPBOARD_GET => {
            if (applog.isEnabled()) applog.appLog("[win] WM_APP_CLIPBOARD_GET received\n", .{});
            if (getApp(hwnd)) |app| {
                dialogs.handleClipboardGetOnUIThread(app, @truncate(wParam));
            }
            return 0;
        },

        WM_APP_CLIPBOARD_SET => {
            if (applog.isEnabled()) applog.appLog("[win] WM_APP_CLIPBOARD_SET received\n", .{});
            if (getApp(hwnd)) |app| {
                dialogs.handleClipboardSetOnUIThread(app, @truncate(wParam));
            }
            return 0;
        },

        WM_APP_SSH_AUTH_PROMPT => {
            if (applog.isEnabled()) applog.appLog("[win] WM_APP_SSH_AUTH_PROMPT received\n", .{});
            if (getApp(hwnd)) |app| {
                dialogs.handleSSHAuthPromptOnUIThread(app);
            }
            return 0;
        },

        WM_APP_UPDATE_CURSOR_BLINK => {
            if (getApp(hwnd)) |app| {
                input.updateCursorBlinking(hwnd, app);
            }
            return 0;
        },

        WM_APP_IME_OFF => {
            input.setIMEOff(hwnd);
            return 0;
        },

        WM_APP_TRAY => {
            // Notification-area icon interaction (close_to_tray). With the
            // default tray version (no NIM_SETVERSION), lParam's low word holds
            // the mouse message. Left click / double-click restores the window;
            // right click opens the Open/Quit context menu.
            if (getApp(hwnd)) |app| {
                const event = @as(u32, @as(u16, @truncate(@as(usize, @bitCast(lParam)))));
                switch (event) {
                    c.WM_LBUTTONUP, c.WM_LBUTTONDBLCLK => restoreFromTray(hwnd),
                    c.WM_RBUTTONUP => showTrayMenu(hwnd, app),
                    else => {},
                }
            }
            return 0;
        },

        WM_APP_QUIT_REQUESTED => {
            const has_unsaved: c_int = @intCast(wParam);
            if (applog.isEnabled()) applog.appLog("[win] WM_APP_QUIT_REQUESTED: has_unsaved={d}\n", .{has_unsaved});

            // Ignore delayed response if timeout already fired and user chose to wait
            if (getApp(hwnd)) |app| {
                if (app.quit_timeout_fired) {
                    if (applog.isEnabled()) applog.appLog("[win] WM_APP_QUIT_REQUESTED: ignoring - timeout already fired\n", .{});
                    return 0;
                }
            }

            // Cancel timeout timer - Neovim responded in time
            _ = c.KillTimer(hwnd, TIMER_QUIT_TIMEOUT);
            if (getApp(hwnd)) |app| {
                app.quit_pending = false;
            }

            if (has_unsaved != 0) {
                // Show confirmation dialog
                // Note: MessageBox doesn't support custom button text.
                // Using MB_OKCANCEL so "Cancel" matches macOS. "OK" means "Discard and Quit".
                const dialog_msg = std.unicode.utf8ToUtf16LeStringLiteral("You have unsaved changes. Do you want to discard them and quit?");
                const dialog_title = std.unicode.utf8ToUtf16LeStringLiteral("Unsaved Changes");
                const result = c.MessageBoxW(
                    hwnd,
                    dialog_msg,
                    dialog_title,
                    c.MB_OKCANCEL | c.MB_ICONWARNING | c.MB_DEFBUTTON2,
                );

                if (result == c.IDOK) {
                    // User confirmed - force quit
                    if (getApp(hwnd)) |app| {
                        if (app.corep) |corep| {
                            core.zonvie_core_quit_confirmed(corep, 1);
                        }
                    }
                }
                // Cancel - do nothing
            } else {
                // No unsaved buffers - proceed with :qa
                if (getApp(hwnd)) |app| {
                    if (app.corep) |corep| {
                        core.zonvie_core_quit_confirmed(corep, 0);
                    }
                }
            }
            return 0;
        },

        WM_APP_QUIT_TIMEOUT => {
            // Neovim not responding - show force quit dialog
            // Note: quit_timeout_fired was already set in WM_TIMER before posting this message
            if (applog.isEnabled()) applog.appLog("[win] WM_APP_QUIT_TIMEOUT: showing not responding dialog\n", .{});

            const dialog_msg = std.unicode.utf8ToUtf16LeStringLiteral("Neovim is not responding. Do you want to force quit?");
            const dialog_title = std.unicode.utf8ToUtf16LeStringLiteral("Neovim Not Responding");
            const result = c.MessageBoxW(
                hwnd,
                dialog_msg,
                dialog_title,
                c.MB_OKCANCEL | c.MB_ICONERROR | c.MB_DEFBUTTON1,
            );

            if (result == c.IDOK) {
                // Force quit - terminate the app
                if (applog.isEnabled()) applog.appLog("[win] WM_APP_QUIT_TIMEOUT: user chose Force Quit\n", .{});
                _ = c.DestroyWindow(hwnd);
            }
            // Cancel/Wait - do nothing, user can try again later
            return 0;
        },

        WM_APP_TABLINE_INVALIDATE => {
            if (getApp(hwnd)) |app| {
                tabline_mod.syncTitlebarLines(hwnd, app);
                // Start/stop the agent spinner animation timer to match whether
                // any tab is currently working (idle/none need no animation).
                const working = blk: {
                    if (!app.config.tabline.agent_indicator) break :blk false;
                    app.mu.lockUncancelable(core.clock.io());
                    defer app.mu.unlock(core.clock.io());
                    break :blk app.tabline_state.anyAgentWorking();
                };
                if (working and !app.tabline_state.spinner_timer_active) {
                    _ = c.SetTimer(hwnd, app_mod.TIMER_AGENT_SPINNER, app_mod.AGENT_SPINNER_INTERVAL_MS, null);
                    app.tabline_state.spinner_timer_active = true;
                } else if (!working and app.tabline_state.spinner_timer_active) {
                    _ = c.KillTimer(hwnd, app_mod.TIMER_AGENT_SPINNER);
                    app.tabline_state.spinner_timer_active = false;
                }
                // Drain queued agent completions into a per-tab OS notification.
                // Always notify (window-level focus suppression doesn't fit
                // running the agent inside zonvie's own terminal). Keep the queue
                // if the tray isn't ready yet (startup race).
                const n_completed = blk: {
                    app.mu.lockUncancelable(core.clock.io());
                    defer app.mu.unlock(core.clock.io());
                    break :blk app.tabline_state.agent_completed_count;
                };
                if (n_completed > 0) {
                    if (app.tray_icon) |*tray| {
                        var msg_buf: [320]u8 = undefined;
                        var bmsg: []const u8 = "AI agent finished";
                        {
                            app.mu.lockUncancelable(core.clock.io());
                            defer app.mu.unlock(core.clock.io());
                            if (app.tabline_state.agent_completed_count == 1) {
                                const tlen = app.tabline_state.agent_completed_title_lens[0];
                                const summary = if (tlen > 0)
                                    app.tabline_state.agent_completed_titles[0][0..tlen]
                                else
                                    app.tabline_state.tabName(app.tabline_state.agent_completed[0]);
                                const waiting = app.tabline_state.agent_completed_waiting[0];
                                const label = if (waiting) "Needs input" else "Finished";
                                const fallback = if (waiting) "AI agent needs input" else "AI agent finished";
                                if (!waiting and std.mem.startsWith(u8, summary, "Failed: ")) {
                                    bmsg = std.fmt.bufPrint(&msg_buf, "{s}", .{summary}) catch fallback;
                                } else if (summary.len > 0) {
                                    bmsg = std.fmt.bufPrint(&msg_buf, "{s}: {s}", .{ label, summary }) catch fallback;
                                } else {
                                    bmsg = fallback;
                                }
                            } else {
                                // Multiple completions drained together: some may be
                                // "waiting for input" rather than finished. Count them
                                // so the message doesn't falsely claim work is done.
                                const total = app.tabline_state.agent_completed_count;
                                var waiting_n: usize = 0;
                                var wi: usize = 0;
                                while (wi < total) : (wi += 1) {
                                    if (app.tabline_state.agent_completed_waiting[wi]) waiting_n += 1;
                                }
                                if (waiting_n == total) {
                                    bmsg = std.fmt.bufPrint(&msg_buf, "{d} AI agents need input", .{total}) catch "AI agents need input";
                                } else if (waiting_n > 0) {
                                    bmsg = std.fmt.bufPrint(&msg_buf, "{d} finished, {d} need input", .{ total - waiting_n, waiting_n }) catch "AI agents finished";
                                } else {
                                    bmsg = std.fmt.bufPrint(&msg_buf, "{d} AI agents finished", .{total}) catch "AI agents finished";
                                }
                            }
                            app.tabline_state.agent_completed_count = 0;
                        }
                        tray.showBalloon("Zonvie", bmsg);
                    }
                    // else: tray not ready — keep the queue for a later drain.
                }
                // Tabline is rendered as D3D11 texture via renderTablineToD3D
                // Invalidate main window to trigger WM_PAINT which calls renderTablineToD3D
                _ = c.InvalidateRect(hwnd, null, 0);
                // Force immediate repaint so tabline updates without waiting for next message
                _ = c.UpdateWindow(hwnd);
            }
            return 0;
        },

        WM_APP_UPDATE_CMDLINE_COLORS => {
            // Update cmdline border/icon colors from core highlights.
            // Called from UI thread (via PostMessage from onCmdlineShow) to avoid
            // deadlock when calling zonvie_core_get_hl_by_name from callback context.
            if (getApp(hwnd)) |app| {
                external_windows.updateExternalWindowColors(app);
                // Posted after every colorscheme change: the unified caption
                // follows it. The table decides the colours; a removed caption
                // only skips two DWM calls that would set the theme default.
                if (!customFrame(app)) applyCaptionColors(hwnd, app, sidebar_caption.layout(app));
                external_windows.applyCaptionColorsToAll(app);
            }
            return 0;
        },

        WM_APP_SET_TITLE => {
            // Deferred SetWindowTextW from onSetTitle callback.
            // SetWindowTextW from the core thread would be an implicit cross-thread
            // SendMessage(WM_SETTEXT), blocking with grid_mu held → deadlock.
            if (getApp(hwnd)) |app| {
                var local_buf: [512]u16 = undefined;
                app.mu.lockUncancelable(core.clock.io());
                const len = app.pending_title_len;
                if (len > 0) {
                    @memcpy(local_buf[0..len], app.pending_title[0..len]);
                }
                app.mu.unlock(core.clock.io());
                if (len > 0) {
                    local_buf[len] = 0; // null terminate
                    _ = c.SetWindowTextW(hwnd, &local_buf);
                    // The title band draws the title itself.
                    if (sidebar_caption.titleBand(app)) sidebar_caption.repaint(hwnd, app);
                }
            }
            return 0;
        },

        WM_APP_SNAP_MAIN_WINDOW => {
            // Snap the main window's terminal content area (the client rect
            // minus sidebar, titlebar tabs and a "column" scrollbar) down to
            // a multiple of the current cell size in both axes. Posted from the RPC thread by
            // onGuiFont/onLineSpace after cell metrics change. The actual
            // SetWindowPos must run on the UI thread because it triggers a
            // synchronous WM_SIZE → updateLayoutToCore → grid_mu, which
            // would deadlock if invoked from the RPC thread (which already
            // holds grid_mu via handleRedraw).
            //
            // Snaps app.desired_content_*_px (set from genuine WM_SIZE, see
            // there), not the live content: chaining a snap onto the previous
            // snap's already-shrunk result only ever shrinks and never grows
            // back, since snap(snap(x, c1), c2) <= snap(x, c2). Mirrors
            // macOS's snapMainWindowContentToCell / desiredTermPx.
            //
            // No-op when the window already holds the snapped size, so this
            // does not interfere with steady-state user resizes.
            if (getApp(hwnd)) |app| {
                // Do not resize a maximized window: SetWindowPos here would
                // shrink it while Windows still reports it as zoomed.
                if (c.IsZoomed(hwnd) != 0) return 0;
                // Split islands: the drawable is no multiple of the cell
                // (margins, paddings and gaps lie in it), and the core runs
                // the edge cards on over what the grid leaves, so no strip
                // is left uncovered and there is nothing to snap to.
                if (sidebar_caption.splitIslands(app)) return 0;

                var window_rc: c.RECT = undefined;
                if (c.GetWindowRect(hwnd, &window_rc) == 0) return 0;

                app.mu.lockUncancelable(core.clock.io());
                const cell_w: u32 = app.cell_w_px;
                const cell_h: u32 = app.rowHeightPx();
                app.mu.unlock(core.clock.io());
                if (cell_w == 0 or cell_h == 0) return 0;

                // The terminal area, not the whole client: sidebar, titlebar
                // tabs and a "column" scrollbar keep their size, as in
                // WM_APP_RESIZE_TO_GRID.
                const content = app_mod.contentSizePx(hwnd, app);
                const snap = render_helpers.snapMainWindowOuterSize(
                    @intCast(window_rc.right - window_rc.left),
                    @intCast(window_rc.bottom - window_rc.top),
                    content.w,
                    content.h,
                    app.desired_content_w_px,
                    app.desired_content_h_px,
                    cell_w,
                    cell_h,
                ) orelse return 0;

                // Record before SetWindowPos so the WM_SIZE echo it triggers
                // is recognized there and does not overwrite
                // desired_content_*_px with this already-snapped result.
                app.last_snapped_content_w_px = snap.snapped_content_w;
                app.last_snapped_content_h_px = snap.snapped_content_h;

                if (applog.isEnabled()) applog.appLog(
                    "[win] WM_APP_SNAP_MAIN_WINDOW: content=({d},{d}) desired=({d},{d}) snapped=({d},{d}) cell=({d},{d}) outer=({d},{d})\n",
                    .{ content.w, content.h, app.desired_content_w_px, app.desired_content_h_px, snap.snapped_content_w, snap.snapped_content_h, cell_w, cell_h, snap.outer_w, snap.outer_h },
                );
                _ = c.SetWindowPos(
                    hwnd,
                    null,
                    0,
                    0,
                    snap.outer_w,
                    snap.outer_h,
                    c.SWP_NOZORDER | c.SWP_NOMOVE | c.SWP_NOACTIVATE,
                );
            }
            return 0;
        },

        app_mod.WM_APP_RESIZE_TO_GRID => {
            // Neovim resized the global grid itself (`:set columns=` /
            // `:set lines=`). Contract: the window becomes the one whose
            // drawable is exactly what that grid needs, so the layout update
            // the resize sends fits the same rows x cols and a repeat of the
            // command changes nothing. The drawable is the cells on the
            // lattice, and under split islands the core's size for the grid
            // from the drawable now (drawableForGridPx: margins, paddings
            // and gaps included, and an axis whose count did not change
            // keeps its pixels); the client is that drawable plus the chrome
            // (clientFromDrawablePx), and the frame keeps its size.
            // wParam = rows, lParam = cols.
            if (getApp(hwnd)) |app| {
                const rows: u32 = @intCast(wParam);
                const cols: u32 = @intCast(lParam);
                if (rows == 0 or cols == 0) return 0;

                var window_rc: c.RECT = undefined;
                if (c.GetWindowRect(hwnd, &window_rc) == 0) return 0;
                var client_rc: c.RECT = undefined;
                if (c.GetClientRect(hwnd, &client_rc) == 0) return 0;

                const chrome = app_mod.mainChromePx(app);
                const current = render_helpers.drawableFromClientPx(.{
                    .w = @intCast(@max(1, client_rc.right - client_rc.left)),
                    .h = @intCast(@max(1, client_rc.bottom - client_rc.top)),
                }, chrome);
                app.mu.lockUncancelable(core.clock.io());
                const cell_w: u32 = app.cell_w_px;
                const cell_h: u32 = app.rowHeightPx();
                const want = render_helpers.drawableForGridPx(app_mod.newestSplitMapLocked(app), current, rows, cols, cell_w, cell_h);
                app.mu.unlock(core.clock.io());
                if (cell_w == 0 or cell_h == 0) return 0;

                const client = render_helpers.clientFromDrawablePx(want, chrome);
                const dw: i32 = @as(i32, @intCast(client.w)) - (client_rc.right - client_rc.left);
                const dh: i32 = @as(i32, @intCast(client.h)) - (client_rc.bottom - client_rc.top);
                if (dw == 0 and dh == 0) return 0;

                const new_outer_w: c_int = (window_rc.right - window_rc.left) + dw;
                const new_outer_h: c_int = (window_rc.bottom - window_rc.top) + dh;
                if (new_outer_w <= 0 or new_outer_h <= 0) return 0;

                if (applog.isEnabled()) applog.appLog(
                    "[win] WM_APP_RESIZE_TO_GRID: rows={d} cols={d} drawable=({d},{d}) client=({d},{d}) delta=({d},{d}) outer=({d},{d})\n",
                    .{ rows, cols, want.w, want.h, client.w, client.h, dw, dh, new_outer_w, new_outer_h },
                );
                _ = c.SetWindowPos(
                    hwnd,
                    null,
                    0,
                    0,
                    new_outer_w,
                    new_outer_h,
                    c.SWP_NOZORDER | c.SWP_NOMOVE | c.SWP_NOACTIVATE,
                );
            }
            return 0;
        },

        WM_APP_DEFERRED_WIN_POS => {
            // Deferred SetWindowPos from onWinResizeEqual/onWinRotate callbacks.
            // SetWindowPos from the core thread sends WM_SIZE to the UI thread,
            // which calls updateLayoutToCore → grid_mu.lock() → deadlock.
            if (getApp(hwnd)) |app| {
                var local_ops: [App.MAX_DEFERRED_WIN_OPS]App.DeferredWinOp = undefined;
                var count: usize = 0;
                app.mu.lockUncancelable(core.clock.io());
                count = @min(app.deferred_win_ops_count, App.MAX_DEFERRED_WIN_OPS);
                if (count > 0) {
                    @memcpy(local_ops[0..count], app.deferred_win_ops[0..count]);
                    app.deferred_win_ops_count = 0;
                }
                app.mu.unlock(core.clock.io());
                for (local_ops[0..count]) |op| {
                    _ = c.SetWindowPos(op.hwnd, null, op.x, op.y, op.w, op.h, op.flags);
                }
            }
            return 0;
        },

        c.WM_TIMER => {
            if (wParam == app_mod.TIMER_SIDEBAR_SLIDE or wParam == app_mod.TIMER_DRAG_BAR_REVEAL) {
                if (getApp(hwnd)) |app| {
                    _ = sidebar_caption.onTimer(hwnd, app, wParam);
                } else {
                    _ = c.KillTimer(hwnd, wParam);
                }
            } else if (wParam == TIMER_MSG_AUTOHIDE) {
                if (applog.isEnabled()) applog.appLog("[win] WM_TIMER: message window auto-hide\n", .{});
                // The stack expires; the statuses stay.
                _ = c.KillTimer(hwnd, TIMER_MSG_AUTOHIDE);
                if (getApp(hwnd)) |app| {
                    app.display_messages.clearRetainingCapacity();
                    messages.refreshToast(app);
                }
            } else if (wParam == TIMER_MINI_AUTOHIDE) {
                if (applog.isEnabled()) applog.appLog("[win] WM_TIMER: mini window auto-hide\n", .{});
                // Kill the timer and hide mini window (showmode slot)
                _ = c.KillTimer(hwnd, TIMER_MINI_AUTOHIDE);
                if (getApp(hwnd)) |app| {
                    messages.updateMiniText(app, .custom, "");
                    messages.updateMiniWindows(app);
                }
            } else if (scrollbar.isBarTimer(wParam)) {
                if (getApp(hwnd)) |app| {
                    _ = scrollbar.onTimer(app, scrollbar.mainBars(hwnd, app), wParam);
                } else {
                    _ = c.KillTimer(hwnd, wParam);
                }
            } else if (wParam == TIMER_CURSOR_BLINK) {
                if (applog.isEnabled()) applog.appLog("[win] WM_TIMER: cursor blink\n", .{});
                if (getApp(hwnd)) |app| {
                    input.handleCursorBlinkTimer(hwnd, app);
                }
            } else if (wParam == app_mod.TIMER_CURSOR_BLINK_RETRY) {
                // One-shot retry after a grid_mu-busy cursor-blink read.
                _ = c.KillTimer(hwnd, app_mod.TIMER_CURSOR_BLINK_RETRY);
                if (getApp(hwnd)) |app| {
                    input.updateCursorBlinking(hwnd, app);
                }
            } else if (wParam == app_mod.TIMER_SCROLLBAR_RETRY) {
                // One-shot retry after a scrollbar update only saw a stale
                // cached viewport under grid_mu contention.
                _ = c.KillTimer(hwnd, app_mod.TIMER_SCROLLBAR_RETRY);
                if (getApp(hwnd)) |app| {
                    scrollbar.updateScrollbar(hwnd, app);
                }
            } else if (wParam == app_mod.TIMER_HSCROLLBAR_REREAD) {
                // Armed by WM_APP_UPDATE_SCROLLBAR only, so this update does
                // not arm it again.
                _ = c.KillTimer(hwnd, app_mod.TIMER_HSCROLLBAR_REREAD);
                if (getApp(hwnd)) |app| {
                    scrollbar.updateScrollbar(hwnd, app);
                }
            } else if (wParam == app_mod.TIMER_LAYOUT_RETRY) {
                // One-shot retry after a layout update found grid_mu busy;
                // it re-arms itself while the lock stays busy.
                _ = c.KillTimer(hwnd, app_mod.TIMER_LAYOUT_RETRY);
                if (getApp(hwnd)) |app| {
                    updateLayoutToCore(hwnd, app);
                }
            } else if (wParam == app_mod.TIMER_DEVICE_LOST_RETRY) {
                // One-shot retry after a failed device-loss recovery (device
                // creation transiently fails while the driver is resetting).
                _ = c.KillTimer(hwnd, app_mod.TIMER_DEVICE_LOST_RETRY);
                if (getApp(hwnd)) |app| {
                    app.device_lost_retry_needed = false;
                    app.device_lost_retry_deadline_ms = 0;
                    postDeviceLostRecovery(hwnd, app);
                }
            } else if (wParam == app_mod.TIMER_MAIN_SIZE_REPLAY) {
                if (getApp(hwnd)) |app| {
                    if (app.device_lost_recovering) {
                        scheduleMainSizeReplay(hwnd, app);
                    } else {
                        _ = c.KillTimer(hwnd, app_mod.TIMER_MAIN_SIZE_REPLAY);
                        replayMainSize(hwnd, app);
                    }
                } else {
                    _ = c.KillTimer(hwnd, app_mod.TIMER_MAIN_SIZE_REPLAY);
                }
            } else if (wParam == app_mod.TIMER_FLUSH_RETRY) {
                // One-shot retry after an aborted flush (backpressure or
                // frontend OOM). No-op core-side if nothing is pending.
                if (getApp(hwnd)) |app| {
                    // Do NOT kill the timer before the guard. SetTimer is
                    // periodic, so leaving it running is what makes a deferral
                    // recover: the next tick retries until it lands outside a
                    // pumping operation. Killing it here would drop the only
                    // OS wake while flush_retry_wake_armed stays true, so
                    // armFlushRetryWake would early-return forever and the
                    // retry would wait on serviceDeferredUiRetries -- which
                    // runs from main()'s loop, the very loop that is not
                    // turning inside a modal drag. consumeFlushRetryWake kills
                    // the timer itself once it actually services the retry.
                    if (!d3dOperationBlocked(app)) {
                        consumeFlushRetryWake(hwnd, app);
                    }
                } else {
                    _ = c.KillTimer(hwnd, app_mod.TIMER_FLUSH_RETRY);
                }
            } else if (wParam == app_mod.TIMER_MSG_THROTTLE) {
                _ = c.KillTimer(hwnd, app_mod.TIMER_MSG_THROTTLE);
                if (getApp(hwnd)) |app| {
                    if (app.corep) |corep| app_mod.zonvie_core_tick_msg_throttle(corep);
                    armMsgThrottleTimer(hwnd, app);
                }
            } else if (wParam == app_mod.TIMER_AGENT_SPINNER) {
                // Advance the AI-agent spinner frame and repaint only the tabline.
                // Invalidating the whole window would re-present the entire grid at
                // the spinner rate (~8 Hz) even when the content is static; bound
                // the dirty region to the tabline strip instead (matches the hover
                // redraw path).
                if (getApp(hwnd)) |app| {
                    app.tabline_state.spinner_frame +%= 1;
                    const band = tabline_mod.tablineBandRect(app, hwnd);
                    _ = c.InvalidateRect(hwnd, &band, 0);
                }
            } else if (wParam == app_mod.TIMER_CUSTOM_SHADER_ANIM) {
                // Continuous-redraw tick for animated custom shaders.
                // Runs a minimal shader-only present on the UI thread
                // (no row VB draws, no overlays). Using InvalidateRect +
                // full WM_PAINT here stalls input at 60 Hz because each
                // tick re-runs the full row-mode paint path.
                if (getApp(hwnd)) |app| {
                    // Guard against same-thread re-entrancy: a nested
                    // message pump inside DXGI's Present (below) can
                    // dispatch another TIMER_CUSTOM_SHADER_ANIM tick before
                    // this call returns. A re-entrant tick skips the
                    // entire animation-frame tick, not just the main
                    // renderer's present.
                    //
                    // Also skip while another D3D lifecycle operation is
                    // active on this thread. This timer calls
                    // presentShaderAnimationFrame() directly, without
                    // acquiring ctx_mu or checking resourcesReady() the way
                    // WM_PAINT's render path does. Reentry risks interleaving
                    // immediate-context state or using a renderer while it is
                    // being prepared, replaced, or published. The next tick
                    // (~16ms later) retries.
                    if (d3dOperationBlocked(app)) {
                        if (applog.isEnabled()) applog.appLog("[win] presentShaderAnimationFrame: re-entrant/busy call skipped\n", .{});
                    } else {
                        app.in_present_shader_animation_frame = true;
                        defer {
                            app.in_present_shader_animation_frame = false;
                            _ = app.finishActiveOperation();
                        }
                        // Iterating external_windows under app.mu while
                        // calling Present on each renderer would self-
                        // deadlock if DXGI's Present pumps a message whose
                        // handler also locks app.mu (close, resize,
                        // repaint, etc.). Snapshot the renderers under
                        // the lock and bump paint_ref_count so concurrent
                        // close handlers wait, then drop the lock for the
                        // actual presents. finishExternalWindowPaint
                        // releases the ref + drives any deferred close.
                        // On OOM nothing is pinned and the lists stay empty.
                        _ = pinLiveExternalWindows(app, &app.shader_anim_external_grids, &app.shader_anim_external_renderers);

                        var anim_dev_lost = false;
                        var ext_chains_animate = false;
                        var i: usize = 0;
                        while (i < app.shader_anim_external_renderers.items.len) : (i += 1) {
                            const renderer = app.shader_anim_external_renderers.items[i];
                            ext_chains_animate = ext_chains_animate or renderer.window_chains_need_animation;
                            // A minimized external window sits near
                            // (-32000,-32000): syncing it would re-anchor the
                            // main renderer's cursor there, and nothing shows
                            // the frame (paintExternalWindow returns too).
                            if (c.IsIconic(renderer.hwnd) != 0) continue;
                            if (renderer.window_chains_need_animation) {
                                // As for the main surface below.
                                _ = c.InvalidateRect(renderer.hwnd, null, c.FALSE);
                                continue;
                            }
                            external_windows.syncExternalShaderFrame(app, renderer.hwnd, renderer, null);
                            renderer.presentShaderAnimationFrame();
                            anim_dev_lost = anim_dev_lost or renderer.device_lost;
                        }
                        var j: usize = 0;
                        while (j < app.shader_anim_external_grids.items.len) : (j += 1) {
                            external_windows.finishExternalWindowPaint(app, app.shader_anim_external_grids.items[j]);
                        }
                        // A pending close can release a renderer in the finish
                        // call above. Never dereference the stored pointers
                        // afterwards; retain only their allocation capacity.
                        app.shader_anim_external_grids.clearRetainingCapacity();
                        app.shader_anim_external_renderers.clearRetainingCapacity();
                        // A window closed while its chain animated.
                        setExtWindowChainsAnimate(hwnd, app, ext_chains_animate);

                        // After the externals: their sync re-anchors the main
                        // renderer's shader cursor when a window moved, and the
                        // main frame drew one tick behind it.
                        // Not while minimized: nothing shows the frame, and
                        // WM_PAINT returns early for an iconic window too. The
                        // visible external windows above keep animating.
                        if (c.IsIconic(hwnd) == 0) {
                            if (app.renderer) |*r| {
                                if (r.window_chains_need_animation) {
                                    // A window chain runs on the layer's
                                    // rows, which only a row frame draws,
                                    // so this tick asks for one instead of
                                    // re-running the surface chain on the
                                    // last frame. Not a full one: with no
                                    // damage the frame redraws no row into
                                    // back_tex, and its window stage still
                                    // draws each chained layer, runs the
                                    // chains and presents.
                                    _ = c.InvalidateRect(hwnd, null, c.FALSE);
                                } else {
                                    // A blink toggle repaints without a flush.
                                    r.cursor_blink_on = app.cursor_blink.visible;
                                    r.presentShaderAnimationFrame();
                                }
                            }
                        }
                        if (app.renderer) |*r| anim_dev_lost = anim_dev_lost or r.device_lost;

                        // presentShaderAnimationFrame() sets device_lost on a
                        // failed Present but, unlike the WM_PAINT path, this
                        // timer has no repaint to notice it — without this,
                        // the animation ticker keeps firing Present on a torn-
                        // down device until an unrelated Neovim redraw
                        // happens to arrive. Route into the same deduplicated
                        // recovery handler WM_PAINT uses.
                        if (anim_dev_lost) postDeviceLostRecovery(hwnd, app);
                    }
                }
            } else if (wParam == TIMER_DEVCONTAINER_POLL) {
                // Poll for devcontainer up completion
                if (dialogs.g_devcontainer_up_done.load(.seq_cst)) {
                    if (applog.isEnabled()) applog.appLog("[win] WM_TIMER: devcontainer up completed\n", .{});
                    _ = c.KillTimer(hwnd, TIMER_DEVCONTAINER_POLL);

                    if (getApp(hwnd)) |app| {
                        if (dialogs.g_devcontainer_up_success.load(.seq_cst)) {
                            // Success: update label and start nvim with devcontainer exec
                            dialogs.updateDevcontainerProgressLabel(std.unicode.utf8ToUtf16LeStringLiteral("Connecting..."));

                            // Build devcontainer exec command
                            var nvim_cmd_buf: [4096]u8 = undefined;
                            var nvim_cmd_slice: []const u8 = undefined;

                            if (app.devcontainer_workspace) |workspace| {
                                nvim_cmd_slice = core.frontend_rules.devcontainerExecCmd(&nvim_cmd_buf, workspace, app.devcontainer_config);
                                if (applog.isEnabled()) applog.appLog("[win] devcontainer exec command: {s}\n", .{nvim_cmd_slice});

                                // Start nvim
                                const nvim_path_z = app.alloc.dupeZ(u8, nvim_cmd_slice) catch null;
                                defer if (nvim_path_z) |p| app.alloc.free(p);
                                const nvim_path_ptr: ?[*:0]const u8 = if (nvim_path_z) |p| p.ptr else null;
                                if (applog.isEnabled()) applog.appLog("[win] starting neovim via devcontainer exec\n", .{});
                                const start_ok = core.zonvie_core_start(app.corep, nvim_path_ptr, 24, 80);
                                if (applog.isEnabled()) applog.appLog("[win] zonvie_core_start -> {d}\n", .{start_ok});
                                if (start_ok != 0) {
                                    // No run loop exists to report an exit: close
                                    // with code 1, as the deferred path does.
                                    dialogs.hideDevcontainerProgressDialog();
                                    showCoreStartFailed(hwnd, start_ok);
                                    app.devcontainer_up_pending = false;
                                    app.neovim_exited.store(true, .release);
                                    app_mod.g_exit_code.store(1, .seq_cst);
                                    _ = c.PostMessageW(hwnd, c.WM_CLOSE, 0, 0);
                                    return 0;
                                }

                                // Renderer is already initialized at this point; notify with correct rows/cols.
                                core.zonvie_core_notify_layout_ready(app.corep, app.surf.surface.rows, app.surf.surface.cols);

                                app.devcontainer_up_pending = false;
                                app.devcontainer_nvim_started = true;
                            }

                            // Hide progress dialog
                            dialogs.hideDevcontainerProgressDialog();
                        } else {
                            // Failure: hide dialog and show error
                            dialogs.hideDevcontainerProgressDialog();
                            app.devcontainer_up_pending = false;
                            if (applog.isEnabled()) applog.appLog("[win] devcontainer up failed\n", .{});
                            // Nothing will start: say so and close, as macOS
                            // does, rather than leave an empty window.
                            showDevcontainerUpFailed(hwnd);
                            app.neovim_exited.store(true, .release);
                            app_mod.g_exit_code.store(1, .seq_cst);
                            _ = c.PostMessageW(hwnd, c.WM_CLOSE, 0, 0);
                        }
                    }
                }
            } else if (wParam == TIMER_REPOSITION_FLOATS) {
                _ = c.KillTimer(hwnd, TIMER_REPOSITION_FLOATS);
                if (getApp(hwnd)) |app| {
                    messages.updateExtFloatPositions(app);
                    messages.updateMiniWindows(app);
                }
            } else if (wParam == TIMER_TRAY_INIT) {
                _ = c.KillTimer(hwnd, TIMER_TRAY_INIT);
                if (getApp(hwnd)) |app| {
                    _ = app.ensureTray(hwnd);
                    if (applog.isEnabled()) applog.appLog("[win] TIMER_TRAY_INIT: tray icon initialized\n", .{});
                }
            } else if (wParam == TIMER_QUIT_TIMEOUT) {
                // Neovim not responding to quit request - show force quit dialog
                if (applog.isEnabled()) applog.appLog("[win] WM_TIMER: quit timeout - Neovim not responding\n", .{});
                _ = c.KillTimer(hwnd, TIMER_QUIT_TIMEOUT);
                if (getApp(hwnd)) |app| {
                    app.quit_pending = false;
                    // Set flag immediately to ignore any delayed WM_APP_QUIT_REQUESTED
                    // that may arrive before WM_APP_QUIT_TIMEOUT is processed
                    app.quit_timeout_fired = true;
                }
                // Post message to handle dialog on main thread
                _ = c.PostMessageW(hwnd, WM_APP_QUIT_TIMEOUT, 0, 0);
            }
            return 0;
        },

        app_mod.WM_APP_FLUSH_RETRY_ARM => {
            // Posted from the core thread (onFlushBegin / failFlush) after a
            // flush abort. SetTimer must run on this (UI) thread — that's
            // why the core thread couldn't arm it directly. Re-arming with
            // the same timer ID just resets the deadline if another abort
            // arrives before this fires (no double-fire, no extra state).
            if (getApp(hwnd)) |app| armFlushRetryWake(hwnd, app);
            return 0;
        },

        app_mod.WM_APP_FLUSH_RETRY_FALLBACK => {
            if (getApp(hwnd)) |app| {
                // Reject a stale delivery: the timer-queue worker cannot be
                // cancelled, so a fallback armed for an already-serviced retry
                // would consume a newer one early and double-advance the
                // backoff. Same guard shape as WM_APP_PAINT_RETRY_FALLBACK.
                if (@as(usize, @bitCast(lParam)) == app.window_wake_cookie and
                    @as(u32, @intCast(wParam & 0xFFFF_FFFF)) == app.flush_retry_wake_generation)
                {
                    if (d3dOperationBlocked(app)) {
                        // Unlike TIMER_FLUSH_RETRY this delivery is one-shot,
                        // so deferring it would destroy the only wake. Release
                        // the armed state so the next armFlushRetryWake issues
                        // a fresh one instead of coalescing onto a wake that
                        // will never arrive, and keep the elapsed deadline so
                        // serviceDeferredUiRetries can still pick it up first.
                        app.flush_retry_wake_armed = false;
                        app.flush_retry_fallback_wake_issued = false;
                        armFlushRetryWake(hwnd, app);
                    } else {
                        consumeFlushRetryWake(hwnd, app);
                    }
                }
            }
            return 0;
        },

        app_mod.WM_APP_EXTERNAL_CREATE_RETRY_FALLBACK => {
            if (getApp(hwnd)) |app| {
                if (@as(usize, @bitCast(lParam)) == app.window_wake_cookie) {
                    external_windows.consumeExternalCreateRetryWake(app, @intCast(wParam));
                }
            }
            return 0;
        },

        app_mod.WM_APP_TEST_FULL_REDRAW => {
            var env_buf: [2]u16 = undefined;
            if (c.GetEnvironmentVariableW(test_full_redraw_env, &env_buf, env_buf.len) == 0) return 0;
            if (getApp(hwnd)) |app| {
                app.test_full_redraw_armed = true;
                app_mod.requestSurfaceFullPaint(app, &app.surf);
                app_mod.requestMainFullPaint(app);
                _ = c.InvalidateRect(hwnd, null, c.FALSE);
            }
            return 0;
        },

        app_mod.WM_APP_TEST_DEVICE_LOST => {
            var env_buf: [2]u16 = undefined;
            if (c.GetEnvironmentVariableW(test_device_loss_env, &env_buf, env_buf.len) == 0) return 0;
            if (getApp(hwnd)) |app| {
                if (app.renderer) |*r| r.device_lost = true;
                postDeviceLostRecovery(hwnd, app);
            }
            return 0;
        },

        app_mod.WM_APP_MSG_HOVER => {
            if (getApp(hwnd)) |app| {
                if (app.corep) |corep| {
                    app_mod.zonvie_core_set_msg_hover(corep, @intCast(lParam), @intCast(wParam));
                    // Pausing or resuming moved the earliest deadline, so the
                    // timer armed for the old one has to be re-armed.
                    armMsgThrottleTimer(hwnd, app);
                }
            }
            return 0;
        },

        app_mod.WM_APP_MSG_DISMISS => {
            if (getApp(hwnd)) |app| {
                if (app.corep) |corep| {
                    app_mod.zonvie_core_dismiss_msg_show(corep);
                    armMsgThrottleTimer(hwnd, app);
                }
            }
            return 0;
        },

        app_mod.WM_APP_MSG_THROTTLE_ARM => {
            if (getApp(hwnd)) |app| {
                app.msg_throttle_arm_posted.store(false, .release);
                armMsgThrottleTimer(hwnd, app);
            }
            return 0;
        },

        app_mod.WM_APP_PAINT_RETRY_FALLBACK => {
            if (getApp(hwnd)) |app| {
                if (@as(usize, @bitCast(lParam)) == app.window_wake_cookie and
                    app.surf.paint_retry.timerFired(@intCast(wParam)))
                {
                    app.surf.paint_retry_deadline_ms = 0;
                    _ = c.InvalidateRect(hwnd, null, c.FALSE);
                }
            }
            return 0;
        },

        app_mod.WM_APP_DEVICE_LOST_RETRY_FALLBACK => {
            if (getApp(hwnd)) |app| {
                if (@as(usize, @bitCast(lParam)) == app.window_wake_cookie) {
                    app.device_lost_retry_needed = false;
                    app.device_lost_retry_deadline_ms = 0;
                    postDeviceLostRecovery(hwnd, app);
                }
            }
            return 0;
        },

        app_mod.WM_APP_SIZE_REPLAY_FALLBACK => {
            if (getApp(hwnd)) |app| {
                if (@as(usize, @bitCast(lParam)) == app.window_wake_cookie) {
                    replayMainSize(hwnd, app);
                }
            }
            return 0;
        },

        app_mod.WM_APP_DEVICE_LOST_RECOVER => {
            // D3D11 device lost (TDR / driver reset / driver update). Rebuild
            // the device-bound world: shared device, D2D interop, main
            // renderer, per-external-window renderers and every GPU vertex
            // buffer. CPU-side state (vertices, CPU atlas pixels, glyph maps)
            // survives, so recovery is a re-upload, not a re-rasterization.
            if (getApp(hwnd)) |app| {
                if (lParam != 0 and @as(usize, @bitCast(lParam)) != app.window_wake_cookie) return 0;
                if (app.device_lost_recovering) {
                    // Reentrant recovery: message-pumping device/D2D/renderer
                    // creation further down this same handler reentered the
                    // message loop and dispatched another
                    // WM_APP_DEVICE_LOST_RECOVER. Proceeding would let the
                    // inner call's freshly-created device/context/renderer be
                    // overwritten by the outer call finishing afterward with
                    // an OLDER generation, or vice versa — reject re-entry
                    // outright. The already-running outer call will complete
                    // (or re-arm TIMER_DEVICE_LOST_RETRY on failure) on its own.
                    // Clear the dedup flag so a FUTURE (genuinely new)
                    // device-loss detection can post again — the outer call
                    // already cleared it for ITS OWN dispatch, but this
                    // rejected reentrant one was never given a chance to.
                    // Leaving it stuck true would permanently disable
                    // device-lost recovery after the first reentrant hit.
                    app.device_lost_recover_posted = false;
                    if (applog.isEnabled()) applog.appLog("[win] device-lost recovery: reentrant call rejected\n", .{});
                    return 0;
                }
                // device_lost_recovering was rejected above.
                if (d3dOperationBlocked(app)) {
                    // An outer paint, shader-animation Present, glow warm-up
                    // or external-window creation is currently using the renderer/device state
                    // this recovery is about to tear down and release. If a
                    // queued WM_APP_DEVICE_LOST_RECOVER is dispatched through
                    // that operation's message-pump reentrancy, proceeding now
                    // would free objects the outer operation resumes using —
                    // a use-after-Release, not just a lock/deadlock hazard.
                    // Defer: clear the dedup flag and re-arm a retry: once
                    // the outer paint/present finishes, the next attempt
                    // runs with nothing else in flight.
                    app.device_lost_recover_posted = false;
                    if (applog.isEnabled()) applog.appLog("[win] device-lost recovery: render operation in progress, deferring\n", .{});
                    scheduleDeviceLostRetry(hwnd, app);
                    return 0;
                }

                // A retry timer can outlive the recovery generation that
                // armed it. If another path already rebuilt every renderer,
                // do not tear that healthy generation down again.
                var any_device_lost = false;
                app.mu.lockUncancelable(core.clock.io());
                if (app.renderer) |*r| {
                    any_device_lost = r.device_lost;
                } else {
                    any_device_lost = true;
                }
                if (!any_device_lost) {
                    var lost_it = app.external_windows.valueIterator();
                    while (lost_it.next()) |ew_ptr| {
                        if (ew_ptr.*.renderer.device_lost) {
                            any_device_lost = true;
                            break;
                        }
                    }
                }
                app.mu.unlock(core.clock.io());
                if (!any_device_lost) {
                    app.device_lost_recover_posted = false;
                    app.device_lost_recover_attempts = 0;
                    app.device_lost_recovery_warning_shown = false;
                    app.device_lost_retry_needed = false;
                    app.device_lost_retry_deadline_ms = 0;
                    _ = c.KillTimer(hwnd, app_mod.TIMER_DEVICE_LOST_RETRY);
                    if (applog.isEnabled()) applog.appLog("[win] device-lost recovery: stale retry ignored\n", .{});
                    return 0;
                }

                _ = c.KillTimer(hwnd, app_mod.TIMER_DEVICE_LOST_RETRY);
                app.device_lost_retry_needed = false;
                app.device_lost_retry_deadline_ms = 0;
                app.device_lost_recovering = true;
                defer {
                    app.device_lost_recovering = false;
                    _ = app.finishActiveOperation();
                }
                app.device_lost_recover_posted = false;
                app.device_lost_recover_attempts +|= 1;
                if (render_helpers.shouldWarnDeviceLostRecovery(
                    app.device_lost_recover_attempts,
                    app.device_lost_recovery_warning_shown,
                )) {
                    app.device_lost_recovery_warning_shown = true;
                    // A modal dialog would suspend the recovery loop until
                    // dismissed. Use the existing non-blocking tray channel so
                    // the next rebuild attempt starts immediately.
                    if (app.ensureTray(hwnd)) {
                        app.tray_icon.?.showBalloon(
                            "Zonvie",
                            "GPU recovery is taking longer than expected. Zonvie will keep retrying; restart the app if the problem persists.",
                        );
                    }
                }
                if (applog.isEnabled()) applog.appLog("[win] device-lost recovery attempt {d}\n", .{app.device_lost_recover_attempts});

                // Steps 1-2 detach shared objects under a SHORT app.mu hold,
                // then perform every Release()/deinit() after unlocking.
                // Step 3 (fresh device + D2D
                // rebind + renderer) runs UNLOCKED — CreateDevice/DXGI/
                // DirectComposition calls there CAN pump messages, which can
                // reenter WM_PAINT/WM_SIZE/close handlers on this same UI
                // thread; holding app.mu across that window would
                // self-deadlock the first time one of those reentrant
                // handlers tried to acquire it (device_lost_recovering only
                // guards WM_PAINT/WM_SIZE specifically, not every possible
                // reentrant path — e.g. close/create/timer/DPI-change
                // handlers). D2D field mutations (initD2DDeviceContext /
                // releaseD2DDeviceObjects) are self-protected via the
                // atlas's own self.mu now (see their doc comments), so
                // running them unlocked here is still safe relative to
                // core-thread atlas callbacks even without app.mu held.
                // The shared D3D device/context and the main renderer are
                // detached (swapped to null) under app.mu, but their actual
                // teardown (Release()/deinit()) runs AFTER unlocking — a TDR/
                // device-removal is exactly the scenario where COM teardown
                // has been known to synchronously pump the message queue,
                // and holding app.mu across that risks the same reentrant
                // deadlock CreateDevice/CreateBitmap did before this file's
                // other lock-scope fixes. releaseD2DDeviceObjects() already
                // applies the same pattern internally (its own self.mu).
                var old_main_renderer: ?d3d11.Renderer = null;
                var old_d3d_ctx: ?*c.ID3D11DeviceContext = null;
                var old_d3d_device: ?*c.ID3D11Device = null;
                {
                    app.mu.lockUncancelable(core.clock.io());
                    defer app.mu.unlock(core.clock.io());

                    // Detach singleton objects only. Surface buffers are
                    // detached one at a time below so no COM Release runs
                    // under app.mu.
                    old_main_renderer = app.renderer;
                    app.renderer = null;

                    old_d3d_ctx = app.d3d_ctx;
                    app.d3d_ctx = null;
                    old_d3d_device = app.d3d_device;
                    app.d3d_device = null;
                }
                _ = releaseSurfaceRecoveryBuffers(app, &app.surf, null);
                // releaseD2DDeviceObjects drops its own mutex before COM;
                // call it with no outer app.mu held as well.
                if (app.atlas) |*a| a.releaseD2DDeviceObjects();
                // The shader clock and cursor belong to the app, not to this
                // device generation: a fresh renderer restarted iTime at 0 in
                // every window and drew its next cursor trail from (0,0).
                // Kept on the App until a recovery publishes: a first attempt
                // that fails (common right after a TDR) has already released
                // the old renderer, and the retry had nothing to copy from.
                if (old_main_renderer) |r| app.device_lost_shader_carry = .{
                    .start_qpc = r.custom_shader_start_qpc,
                    .last_qpc = r.custom_shader_last_qpc,
                    .cur = r.shader_cursor_current,
                    .prev = r.shader_cursor_previous,
                    .cur_color = r.shader_cursor_current_color,
                    .prev_color = r.shader_cursor_previous_color,
                    .change_time = r.shader_cursor_change_time,
                };
                const carried_shader = app.device_lost_shader_carry;
                if (old_main_renderer) |*r| r.deinit();
                if (old_d3d_ctx) |ctx| _ = ctx.lpVtbl.*.Release.?(ctx);
                if (old_d3d_device) |dev| _ = dev.lpVtbl.*.Release.?(dev);
                if (app.device_lost_recovery_cancelled) return 0;

                // 3. Fresh device + D2D rebind + renderer (same order as
                // WM_APP_DEFERRED_INIT phase 2) — unlocked, see above.
                var new_d3d_device: ?*c.ID3D11Device = null;
                var new_d3d_ctx: ?*c.ID3D11DeviceContext = null;
                if (d3d11.Renderer.createDeviceOnly() catch null) |result| {
                    new_d3d_device = result.device;
                    new_d3d_ctx = result.ctx;
                }
                if (new_d3d_device) |d3d_dev| {
                    if (app.atlas) |*a| {
                        a.initD2DDeviceContext(d3d_dev) catch {
                            a.initRenderTarget() catch {};
                        };
                    }
                } else if (app.atlas) |*a| {
                    a.initRenderTarget() catch {};
                }

                // WM_DPICHANGED can be delivered reentrantly by the COM/DXGI
                // calls above. Its recovery guard applies the suggested rect
                // without touching shared locks; replay the resulting DPI and
                // metrics now, before the new renderer generation is built.
                applyMainDpiState(app, GetDpiForWindow(hwnd));

                // Device/context are NOT published yet — see below. Publishing
                // them here, separately from the renderer, would let a
                // reader observe "new device, no/old renderer" — a real
                // generation mismatch, not just a theoretical one, since a
                // later renderer-init failure leaves that combination
                // visible until the next retry. Everything publishes
                // together, atomically, only once ALL of device/context/
                // renderer are known-good (or not at all, on failure).
                var recovered_gpu: ?d3d11.Renderer = blk: {
                    if (new_d3d_device != null and new_d3d_ctx != null) {
                        break :blk d3d11.Renderer.initWithDevice(app.alloc, hwnd, app.config.window.opacity, app.config.window.blur, new_d3d_device.?, new_d3d_ctx.?, true, null) catch null;
                    }
                    break :blk d3d11.Renderer.init(app.alloc, hwnd, app.config.window.opacity, app.config.window.blur) catch null;
                };
                if (recovered_gpu) |*r| {
                    // Complete the generation before publication: shader
                    // pipelines, current client size, and current atlas size
                    // must all belong to the same renderer generation.
                    r.loadCustomShaderPipelines(&app.config, app.corep, true);
                    // Every chain the core lists is compiled again for the
                    // new device, and the active one installed. Unpublished,
                    // so no other thread can read it: no lock.
                    _ = r.syncShaderChainsFromCore(app.corep, &app.config, null);
                    // The new renderer holds no window-chain state; the
                    // first paint's reconcileWindowChains makes every one
                    // again from the names, which are read afresh here.
                    _ = app_mod.syncWindowChainNames(app);
                    if (carried_shader) |s| {
                        r.custom_shader_start_qpc = s.start_qpc;
                        r.custom_shader_last_qpc = s.last_qpc;
                        r.shader_cursor_current = s.cur;
                        r.shader_cursor_previous = s.prev;
                        r.shader_cursor_current_color = s.cur_color;
                        r.shader_cursor_previous_color = s.prev_color;
                        r.shader_cursor_change_time = s.change_time;
                    }
                    if (app.corep) |corep| {
                        if (core.zonvie_core_get_glow_enabled(corep)) {
                            _ = r.prepareBloomShaders();
                        }
                    }
                    r.resize() catch {
                        r.deinit();
                        recovered_gpu = null;
                    };
                    if (recovered_gpu != null) {
                        if (app.atlas) |*a| {
                            a.mu.lockUncancelable(core.clock.io());
                            const atlas_w = a.atlas_w;
                            const atlas_h = a.atlas_h;
                            a.mu.unlock(core.clock.io());
                            r.recreateAtlasTextureIfNeeded(atlas_w, atlas_h) catch {
                                r.deinit();
                                recovered_gpu = null;
                            };
                        }
                    }
                }
                if (recovered_gpu == null) {
                    // Device creation transiently fails while the driver is
                    // still mid-reset (the common case right after a TDR).
                    // Nothing was published, so release the orphaned
                    // device/context/D2D-interop we just built instead of
                    // leaking them — the next retry rebuilds from scratch.
                    // WM_PAINT cannot re-post recovery here: its condition
                    // reads renderer.device_lost, and app.renderer is still
                    // null. Schedule the retry explicitly instead.
                    if (app.atlas) |*a| a.releaseD2DDeviceObjects();
                    if (new_d3d_ctx) |ctx| _ = ctx.lpVtbl.*.Release.?(ctx);
                    if (new_d3d_device) |dev| _ = dev.lpVtbl.*.Release.?(dev);
                    if (applog.isEnabled()) applog.appLog("[win] device-lost recovery: renderer re-init failed\n", .{});
                    scheduleDeviceLostRetry(hwnd, app);
                    _ = c.InvalidateRect(hwnd, null, c.FALSE);
                    return 0;
                }
                // Resize once more immediately before publication. A nested
                // WM_SIZE during renderer/atlas creation only updated the
                // actual HWND while recovery was active.
                recovered_gpu.?.resize() catch {
                    recovered_gpu.?.deinit();
                    if (app.atlas) |*a| a.releaseD2DDeviceObjects();
                    if (new_d3d_ctx) |ctx| _ = ctx.lpVtbl.*.Release.?(ctx);
                    if (new_d3d_device) |dev| _ = dev.lpVtbl.*.Release.?(dev);
                    scheduleDeviceLostRetry(hwnd, app);
                    return 0;
                };
                if (app.device_lost_recovery_cancelled) {
                    recovered_gpu.?.deinit();
                    if (app.atlas) |*a| a.releaseD2DDeviceObjects();
                    if (new_d3d_ctx) |ctx| _ = ctx.lpVtbl.*.Release.?(ctx);
                    if (new_d3d_device) |dev| _ = dev.lpVtbl.*.Release.?(dev);
                    return 0;
                }
                // The Renderer.init fallback made its own device: publish it,
                // as startup does, or external windows can never re-open.
                if (new_d3d_device == null) {
                    if (recovered_gpu.?.device) |dev| {
                        if (recovered_gpu.?.ctx) |ctx| {
                            _ = dev.lpVtbl.*.AddRef.?(dev);
                            _ = ctx.lpVtbl.*.AddRef.?(ctx);
                            new_d3d_device = dev;
                            new_d3d_ctx = ctx;
                        }
                    }
                }
                app.mu.lockUncancelable(core.clock.io());
                app.d3d_device = new_d3d_device;
                app.d3d_ctx = new_d3d_ctx;
                app.renderer = recovered_gpu.?;
                app.device_lost_shader_carry = null;
                app.mu.unlock(core.clock.io());
                syncShaderInputsEnabled(app, true);
                // A named chain that no longer compiles leaves the [shaders]
                // chain installed; the ticker follows what is installed.
                updateShaderAnimTimer(hwnd, app);

                // 4. Full reseed: GPU atlas + all rows + tabline texture.
                app.atlas_upload.forceFull();
                app_mod.requestSurfaceFullPaint(app, &app.surf);

                // 5. External windows share the App device rebuilt above.
                // Snapshot grid_ids and pin each via paint_ref_count under
                // app.mu first — mirroring presentShaderAnimationFrame's
                // pattern above. d3d11.Renderer.init below runs unlocked
                // (device creation is slow) and can pump window messages via
                // DXGI/DComposition, which can reenter this UI thread's
                // message loop and process a queued WM_APP_CLOSE_EXTERNAL_WINDOW
                // for the SAME grid_id mid-iteration.
                // closeExternalWindowOnUIThread only destroys immediately
                // when paint_ref_count == 0 (else it defers via
                // is_pending_close); without pinning the ref here first, that
                // reentrant close would free ext_win while this loop still
                // holds a pointer to it — a use-after-free. Iterating the
                // raw HashMapUnmanaged iterator across that same unlocked
                // window is also unsafe if a close mutates the map
                // concurrently, so the iteration itself only ever runs while
                // app.mu is held, over a bounded snapshot of grid_ids.
                var any_ext_failed = false;
                app.device_lost_recover_grids.clearRetainingCapacity();
                app.mu.lockUncancelable(core.clock.io());
                {
                    var it = app.external_windows.iterator();
                    while (it.next()) |entry| {
                        const ew = entry.value_ptr.*;
                        if (ew.is_pending_close) continue;
                        ew.paint_ref_count += 1;
                        app.device_lost_recover_grids.append(app.alloc, entry.key_ptr.*) catch {
                            // OOM collecting the snapshot: this window's ref
                            // was never pinned (append failed before it could
                            // be recorded), so leave it unrecovered rather
                            // than risk a pin/iteration mismatch. any_ext_failed
                            // below arms a retry that picks it up later.
                            ew.paint_ref_count -= 1;
                            any_ext_failed = true;
                            continue;
                        };
                    }
                }
                app.mu.unlock(core.clock.io());

                var ri: usize = 0;
                while (ri < app.device_lost_recover_grids.items.len) : (ri += 1) {
                    if (app.device_lost_recovery_cancelled) {
                        releaseRemainingDeviceLostRecoveryPins(app, ri);
                        return 0;
                    }
                    const grid_id = app.device_lost_recover_grids.items[ri];
                    app.mu.lockUncancelable(core.clock.io());
                    const ext_win_opt = app.external_windows.get(grid_id);
                    app.mu.unlock(core.clock.io());
                    const ext_win = ext_win_opt orelse {
                        external_windows.finishExternalWindowPaint(app, grid_id);
                        continue;
                    };
                    // Build the fresh renderer FIRST, outside app.mu (device
                    // creation is slow and touches no shared state). On
                    // failure the OLD renderer stays fully intact: it remains
                    // device_lost (paint skips via resourcesReady) and the
                    // window-close path can still deinit it exactly once —
                    // deinit leaves the struct undefined, so replacing it
                    // only on success is what prevents a later double-deinit
                    // on garbage COM pointers.
                    var new_renderer = external_windows.newExternalRenderer(app, ext_win.hwnd, grid_id) orelse {
                        if (applog.isEnabled()) applog.appLog("[win] device-lost recovery: external renderer re-init failed (window stays lost)\n", .{});
                        any_ext_failed = true;
                        leaveExternalWindowLost(app, ext_win, grid_id);
                        continue;
                    };
                    new_renderer.resize() catch {
                        new_renderer.deinit();
                        any_ext_failed = true;
                        leaveExternalWindowLost(app, ext_win, grid_id);
                        continue;
                    };
                    // Replay any WM_SIZE delivered while the unlocked device
                    // creation calls pumped the message queue. The atlas is
                    // the main renderer's, borrowed at its first paint.
                    new_renderer.resize() catch {
                        new_renderer.deinit();
                        any_ext_failed = true;
                        leaveExternalWindowLost(app, ext_win, grid_id);
                        continue;
                    };
                    if (app.device_lost_recovery_cancelled) {
                        new_renderer.deinit();
                        releaseRemainingDeviceLostRecoveryPins(app, ri);
                        return 0;
                    }
                    const ext_dpi = GetDpiForWindow(ext_win.hwnd);
                    if (!releaseSurfaceRecoveryBuffers(app, &ext_win.surf, grid_id)) {
                        new_renderer.deinit();
                        external_windows.finishExternalWindowPaint(app, grid_id);
                        continue;
                    }
                    // Teardown + swap under app.mu: the core thread mutates
                    // surface.row_verts / row_vbs (including their .vb GPU
                    // pointers — onGridRowScroll's swapAndShiftRows permutes
                    // them) under app.mu; releasing them unlocked races those
                    // writers into use-after-Release or double-Release.
                    app.mu.lockUncancelable(core.clock.io());
                    // Re-validate map identity after the unlocked device
                    // creation above: the paint_ref_count pin guarantees
                    // ext_win's memory wasn't freed, but not that grid_id
                    // still names this exact window (defense in depth —
                    // is_pending_close blocking grid_id reuse should already
                    // prevent this in practice).
                    const still_same = app.external_windows.get(grid_id) == ext_win;
                    if (!still_same) {
                        app.mu.unlock(core.clock.io());
                        new_renderer.deinit();
                        external_windows.finishExternalWindowPaint(app, grid_id);
                        continue;
                    }
                    var old_renderer = ext_win.renderer;
                    ext_win.renderer = new_renderer;
                    // Force full content reseed on the fresh device.
                    ext_win.dpi_scale = @as(f32, @floatFromInt(ext_dpi)) / 96.0;
                    ext_win.surf.surface.paint_full = true;
                    app.mu.unlock(core.clock.io());
                    // The old renderer's COM objects are solely owned by this
                    // local copy now; releasing them needs no lock.
                    old_renderer.deinit();
                    _ = c.InvalidateRect(ext_win.hwnd, null, c.FALSE);
                    external_windows.finishExternalWindowPaint(app, grid_id);
                }

                if (any_ext_failed) {
                    // One or more external windows failed to get a fresh
                    // renderer (transient — driver still mid-reset) or were
                    // dropped from the snapshot under OOM. Re-running the
                    // whole handler is the same recovery mechanism already
                    // used when the MAIN renderer's own re-init fails above;
                    // reusing it here also catches these stragglers instead
                    // of leaving them permanently unrecovered.
                    if (applog.isEnabled()) applog.appLog("[win] device-lost recovery: one or more external windows still unrecovered\n", .{});
                    scheduleDeviceLostRetry(hwnd, app);
                } else {
                    app.device_lost_recover_attempts = 0;
                    app.device_lost_recovery_warning_shown = false;
                    app.device_lost_retry_needed = false;
                    app.device_lost_retry_deadline_ms = 0;
                    _ = c.KillTimer(hwnd, app_mod.TIMER_DEVICE_LOST_RETRY);
                }

                _ = c.InvalidateRect(hwnd, null, c.FALSE);
                if (applog.isEnabled()) applog.appLog("[win] device-lost recovery complete\n", .{});
            }
            return 0;
        },

        WM_APP_SHOW_CONNECT_DIALOG => {
            // `--connect-dialog`: present the startup connection chooser now that
            // the window exists. On Connect it populates the app's mode/ext
            // fields and posts WM_APP_DEFERRED_INIT; on Cancel it quits.
            if (getApp(hwnd)) |app| {
                dialogs.showConnectionDialog(app, hwnd);
            }
            return 0;
        },
        WM_APP_DEFERRED_INIT => {
            if (applog.isEnabled()) applog.appLog("[win] WM_APP_DEFERRED_INIT: begin", .{});

            // Timing measurement for startup diagnostics
            const deferred_log_enabled = applog.isEnabled();
            var freq: c.LARGE_INTEGER = undefined;
            var t0: c.LARGE_INTEGER = undefined;
            var t1: c.LARGE_INTEGER = undefined;
            var t2: c.LARGE_INTEGER = undefined;
            if (deferred_log_enabled) {
                _ = c.QueryPerformanceFrequency(&freq);
                _ = c.QueryPerformanceCounter(&t0);
            }

            if (getApp(hwnd)) |app| {
                var atlas: dwrite_d2d.Renderer = undefined;
                var owns_local_atlas = false;
                defer if (owns_local_atlas) atlas.deinit();

                if (app.early_core_init_done) {
                    // Native mode: core, config, nvim already initialized in doEarlyCoreInit.
                    // Reuse early_atlas for renderer setup.
                    if (deferred_log_enabled) applog.appLog("[win] DEFERRED_INIT: early_core_init path\n", .{});
                    atlas = app.early_atlas orelse return 0;
                    app.early_atlas = null;
                    owns_local_atlas = true;
                } else {
                    // WSL/SSH/devcontainer mode: full initialization path
                    if (deferred_log_enabled) applog.appLog("[win] DEFERRED_INIT: full init path\n", .{});

                    var cb = makeCoreCbs();
                    if (deferred_log_enabled) _ = c.QueryPerformanceCounter(&t1);
                    app.corep = core.zonvie_core_create(&cb, @sizeOf(core.Callbacks), app);
                    if (deferred_log_enabled) {
                        _ = c.QueryPerformanceCounter(&t2);
                        const core_create_ms = @divTrunc((t2.QuadPart - t1.QuadPart) * 1000, freq.QuadPart);
                        applog.appLog("  [TIMING] zonvie_core_create: {d}ms", .{core_create_ms});
                    }

                    loadConfigAndApplyCoreOptions(app);

                    // DWrite metrics init: walk the guifont-style candidate
                    // list from config and pick the first loadable font.
                    const initial_pt: f32 = if (app.config.font.size > 0.0) app.config.font.size else 14.0;

                    if (deferred_log_enabled) _ = c.QueryPerformanceCounter(&t1);
                    atlas = dwrite_d2d.Renderer.initMetrics(
                        app.alloc,
                        hwnd,
                        app.config.font.family,
                        initial_pt,
                        app.config.font.size_explicit,
                    ) catch |e| {
                        if (deferred_log_enabled) applog.appLog("dwrite_d2d.Renderer.initMetrics failed: {any}\n", .{e});
                        return 0;
                    };
                    owns_local_atlas = true;
                    if (deferred_log_enabled) {
                        _ = c.QueryPerformanceCounter(&t2);
                        const dwrite_metrics_ms = @divTrunc((t2.QuadPart - t1.QuadPart) * 1000, freq.QuadPart);
                        applog.appLog("  [TIMING] dwrite_d2d.Renderer.initMetrics: {d}ms", .{dwrite_metrics_ms});
                    }

                    app.mu.lockUncancelable(core.clock.io());
                    app.dpi_scale = @as(f32, @floatFromInt(atlas.dpi)) / 96.0;
                    app.mu.unlock(core.clock.io());
                    app.cell_w_px = atlas.cellW();
                    app.cell_h_px = atlas.cellH();
                    updateRowsColsFromClientForce(hwnd, app);

                    // Build nvim command and start nvim
                    var nvim_cmd_buf: [1024]u8 = undefined;
                    var nvim_cmd_slice: []const u8 = undefined;
                    var native_cmd: []u8 = &.{};
                    defer app.alloc.free(native_cmd);

                    if (app.wsl_mode) {
                        var w = std.Io.Writer.fixed(&nvim_cmd_buf);
                        const writer = &w;
                        writer.writeAll("wsl.exe") catch {};
                        if (app.wsl_distro) |distro| {
                            writer.print(" -d {s}", .{distro}) catch {};
                        }
                        writer.writeAll(" --shell-type login -- nvim --embed") catch {};
                        nvim_cmd_slice = nvim_cmd_buf[0..w.end];
                    } else if (app.ssh_mode) {
                        if (app.ssh_host) |host| {
                            var w = std.Io.Writer.fixed(&nvim_cmd_buf);
                            const writer = &w;
                            writer.writeAll("ssh-askpass ") catch {};
                            writer.writeAll("C:\\Windows\\System32\\OpenSSH\\ssh.exe") catch {};
                            if (app.ssh_port) |port| {
                                writer.print(" -p {d}", .{port}) catch {};
                            }
                            if (app.ssh_identity) |identity| {
                                writer.print(" -i \"{s}\"", .{identity}) catch {};
                                writer.writeAll(" -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no") catch {};
                            }
                            writer.writeAll(" -o StrictHostKeyChecking=accept-new") catch {};
                            const remote_nvim = app.cli_nvim_path orelse "nvim";
                            writer.print(" {s} \"'{s}'\" --headless --embed", .{ host, remote_nvim }) catch {};
                            nvim_cmd_slice = nvim_cmd_buf[0..w.end];

                            if (app.ssh_password) |pwd| {
                                var pwd_utf16: [256]u16 = undefined;
                                defer std.crypto.secureZero(u16, &pwd_utf16);
                                // N UTF-8 bytes never need more than N UTF-16 units.
                                const pwd_idx = if (pwd.len < pwd_utf16.len)
                                    std.unicode.utf8ToUtf16Le(pwd_utf16[0 .. pwd_utf16.len - 1], pwd) catch 0
                                else
                                    0;
                                pwd_utf16[pwd_idx] = 0;
                                _ = c.SetEnvironmentVariableW(std.unicode.utf8ToUtf16LeStringLiteral("ZONVIE_SSH_PASSWORD"), &pwd_utf16);
                            }
                            _ = c.SetEnvironmentVariableW(std.unicode.utf8ToUtf16LeStringLiteral("ZONVIE_ASKPASS_MODE"), std.unicode.utf8ToUtf16LeStringLiteral("1"));
                            var exe_path: [c.MAX_PATH + 1]u16 = undefined;
                            const exe_len = c.GetModuleFileNameW(null, &exe_path, c.MAX_PATH + 1);
                            if (exe_len > 0 and exe_len < c.MAX_PATH) {
                                exe_path[exe_len] = 0;
                                _ = c.SetEnvironmentVariableW(std.unicode.utf8ToUtf16LeStringLiteral("SSH_ASKPASS"), &exe_path);
                            }
                            _ = c.SetEnvironmentVariableW(std.unicode.utf8ToUtf16LeStringLiteral("SSH_ASKPASS_REQUIRE"), std.unicode.utf8ToUtf16LeStringLiteral("force"));
                            _ = c.SetEnvironmentVariableW(std.unicode.utf8ToUtf16LeStringLiteral("DISPLAY"), std.unicode.utf8ToUtf16LeStringLiteral("dummy:0"));
                        } else {
                            nvim_cmd_slice = quotedNvimPath(app, &nvim_cmd_buf);
                        }
                    } else if (app.devcontainer_mode) devcontainer_block: {
                        if (app.devcontainer_workspace) |workspace| {
                            if (app.devcontainer_rebuild) {
                                dialogs.showDevcontainerProgressDialog(hwnd, std.unicode.utf8ToUtf16LeStringLiteral("Building devcontainer..."));
                                dialogs.g_devcontainer_up_done.store(false, .seq_cst);
                                dialogs.g_devcontainer_up_success.store(false, .seq_cst);
                                const thread = std.Thread.spawn(.{}, dialogs.runDevcontainerUpThread, .{ workspace, app.devcontainer_config, app.alloc }) catch |e| {
                                    if (deferred_log_enabled) applog.appLog("[win] failed to spawn devcontainer up thread: {any}\n", .{e});
                                    dialogs.hideDevcontainerProgressDialog();
                                    nvim_cmd_slice = quotedNvimPath(app, &nvim_cmd_buf);
                                    break :devcontainer_block;
                                };
                                thread.detach();
                                app.devcontainer_up_pending = true;
                                _ = c.SetTimer(hwnd, TIMER_DEVCONTAINER_POLL, DEVCONTAINER_POLL_INTERVAL, null);
                                break :devcontainer_block;
                            } else {
                                dialogs.showDevcontainerProgressDialog(hwnd, std.unicode.utf8ToUtf16LeStringLiteral("Connecting..."));
                                nvim_cmd_slice = core.frontend_rules.devcontainerExecCmd(&nvim_cmd_buf, workspace, app.devcontainer_config);
                            }
                        } else {
                            nvim_cmd_slice = quotedNvimPath(app, &nvim_cmd_buf);
                        }
                    } else {
                        // Local (also a --dialog Local choice): the file and
                        // `--` arguments go with it, as on the early path.
                        native_cmd = buildNativeNvimCmd(app);
                        nvim_cmd_slice = native_cmd;
                    }

                    // Start nvim
                    if (!app.devcontainer_up_pending) {
                        const nvim_path_z = app.alloc.dupeZ(u8, nvim_cmd_slice) catch null;
                        defer if (nvim_path_z) |p| app.alloc.free(p);
                        const nvim_path_ptr: ?[*:0]const u8 = if (nvim_path_z) |p| p.ptr else null;
                        const start_rc = core.zonvie_core_start(app.corep, nvim_path_ptr, app.surf.surface.rows, app.surf.surface.cols);
                        if (start_rc != 0) {
                            if (applog.isEnabled()) applog.appLog("[win] devcontainer-up: core start failed rc={d}; aborting\n", .{start_rc});
                            showCoreStartFailed(hwnd, start_rc);
                            app.neovim_exited.store(true, .release);
                            app_mod.g_exit_code.store(1, .seq_cst);
                            _ = c.PostMessageW(hwnd, c.WM_CLOSE, 0, 0);
                            return 0;
                        }
                        app.nvim_spawned = true;
                        if (app.devcontainer_mode and !app.devcontainer_rebuild) {
                            dialogs.hideDevcontainerProgressDialog();
                        }
                    }

                    // Create D3D11 device (inline, not threaded for remote modes)
                    const d3d_result = d3d11.Renderer.createDeviceOnly() catch null;
                    if (d3d_result) |result| {
                        app.d3d_device = result.device;
                        app.d3d_ctx = result.ctx;
                    }

                    // DWM custom titlebar: post SWP_FRAMECHANGED (fallback path only)
                    if (!app.early_core_init_done and customFrame(app)) {
                        _ = c.PostMessageW(hwnd, app_mod.WM_APP_SWP_FRAMECHANGED, 0, 0);
                        if (deferred_log_enabled) applog.appLog("[win] deferred_init: SWP_FRAMECHANGED posted (fallback path)\n", .{});
                    }
                }

                // ============================================================
                // PHASE 2: Initialize renderers
                // ============================================================

                // Assign atlas BEFORE renderer creation so callbacks can use it
                app.mu.lockUncancelable(core.clock.io());
                app.atlas = atlas;
                owns_local_atlas = false;
                app.mu.unlock(core.clock.io());

                // Notify layout ready BEFORE renderer setup (atlas is ready, unblock RPC thread)
                core.zonvie_core_notify_layout_ready(app.corep, app.surf.surface.rows, app.surf.surface.cols);
                if (deferred_log_enabled) applog.appLog("[win] notified layout ready: rows={d} cols={d}\n", .{ app.surf.surface.rows, app.surf.surface.cols });

                // Complete DWrite/D2D: create D2D device context from D3D11 device.
                if (deferred_log_enabled) _ = c.QueryPerformanceCounter(&t1);

                // Join D3D11 init thread if it was spawned (native mode)
                if (app.d3d_init_thread) |thr| {
                    thr.join();
                    app.d3d_init_thread = null;
                    if (deferred_log_enabled) applog.appLog("[win] d3d_init_thread joined\n", .{});
                }

                // If no D3D device after thread join, create inline
                if (app.d3d_device == null) {
                    const d3d_inline = d3d11.Renderer.createDeviceOnly() catch null;
                    if (d3d_inline) |result| {
                        app.d3d_device = result.device;
                        app.d3d_ctx = result.ctx;
                    }
                }

                if (app.d3d_device) |d3d_dev| {
                    if (app.atlas) |*a| {
                        a.initD2DDeviceContext(d3d_dev) catch |e| {
                            if (deferred_log_enabled) applog.appLog("dwrite_d2d initD2DDeviceContext failed: {any}, trying legacy\n", .{e});
                            a.initRenderTarget() catch {};
                        };
                    }
                } else {
                    if (app.atlas) |*a| {
                        a.initRenderTarget() catch {};
                    }
                }
                // Check we have at least one render path
                if (app.atlas) |*a| {
                    if (a.d2d_device_ctx == null and a.rt == null) {
                        if (deferred_log_enabled) applog.appLog("dwrite_d2d: no D2D render path available; quitting\n", .{});
                        // The atlas is already published and a core callback
                        // may be using its inline optional payload outside
                        // app.mu. Keep ownership in App: WM_CLOSE teardown
                        // joins the core thread before deinit() destroys it.
                        app.neovim_exited.store(true, .release);
                        app_mod.g_exit_code.store(1, .seq_cst);
                        _ = c.PostMessageW(hwnd, c.WM_CLOSE, 0, 0);
                        return 0;
                    }
                }
                if (deferred_log_enabled) {
                    _ = c.QueryPerformanceCounter(&t2);
                    const rt_ms = @divTrunc((t2.QuadPart - t1.QuadPart) * 1000, freq.QuadPart);
                    applog.appLog("  [TIMING] D2D context init: {d}ms", .{rt_ms});
                }

                // D3D11 GPU renderer

                if (deferred_log_enabled) _ = c.QueryPerformanceCounter(&t1);
                const gpu = blk: {
                    if (app.d3d_device != null and app.d3d_ctx != null) {
                        break :blk d3d11.Renderer.initWithDevice(app.alloc, hwnd, app.config.window.opacity, app.config.window.blur, app.d3d_device.?, app.d3d_ctx.?, true, null) catch |e| {
                            if (deferred_log_enabled) applog.appLog("d3d11.Renderer.initWithDevice failed: {any}\n", .{e});
                            return 0;
                        };
                    }
                    break :blk d3d11.Renderer.init(app.alloc, hwnd, app.config.window.opacity, app.config.window.blur) catch |e| {
                        if (deferred_log_enabled) applog.appLog("d3d11.Renderer.init failed: {any}\n", .{e});
                        return 0;
                    };
                };
                // External windows only open on the App device, so publish
                // the fallback renderer's own device rather than leave them
                // retrying forever. App.deinit releases this reference.
                if (app.d3d_device == null) {
                    if (gpu.device) |dev| {
                        if (gpu.ctx) |ctx| {
                            _ = dev.lpVtbl.*.AddRef.?(dev);
                            _ = ctx.lpVtbl.*.AddRef.?(ctx);
                            app.d3d_device = dev;
                            app.d3d_ctx = ctx;
                        }
                    }
                }
                if (deferred_log_enabled) {
                    _ = c.QueryPerformanceCounter(&t2);
                    const d3d_ms = @divTrunc((t2.QuadPart - t1.QuadPart) * 1000, freq.QuadPart);
                    applog.appLog("  [TIMING] d3d11.Renderer.init: {d}ms", .{d3d_ms});
                }

                app.mu.lockUncancelable(core.clock.io());
                app.renderer = gpu;
                app.mu.unlock(core.clock.io());

                if (deferred_log_enabled) applog.appLog("  renderer created ok", .{});

                // Load user-supplied custom post-process shaders. Disabled
                // by default; fails soft and logs on broken config. Must
                // run after the renderer is installed into `app.renderer`
                // because compilation + pixel-shader creation need the
                // live D3D11 device.
                if (app.renderer) |*r| {
                    // Under the shader-sync guard: the renderer is already
                    // published, and a WM_APP_SHADER_CHAINS or paint
                    // dispatched by a compile's message pump must not
                    // install a half-built [shaders] chain. The sync also
                    // compiles what init.lua defined, so it reaches the first
                    // frame, and installs the active chain.
                    app.shader_sync_in_progress = true;
                    r.loadCustomShaderPipelines(&app.config, app.corep, true);
                    _ = r.syncShaderChainsFromCore(app.corep, &app.config, &app.mu);
                    app.shader_sync_in_progress = false;
                    if (app.finishActiveOperation()) return 0;
                    syncShaderInputsEnabled(app, true);
                    // Continuous-redraw ticker: runs ~60Hz while the
                    // installed chain is animated (see applyShaderChainToSurfaces).
                    updateShaderAnimTimer(hwnd, app);
                }

                // Show window if pending (renderer now ready)
                if (app.pending_show_window) {
                    app.pending_show_window = false;
                    _ = c.ShowWindow(hwnd, c.SW_SHOW);
                    _ = c.PostMessageW(hwnd, app_mod.WM_APP_POST_SHOW_INIT, 0, 0);
                    if (deferred_log_enabled) {
                        var t_show: c.LARGE_INTEGER = undefined;
                        _ = c.QueryPerformanceCounter(&t_show);
                        const show_ms = @divTrunc((t_show.QuadPart - app_mod.g_startup_t0.QuadPart) * 1000, app_mod.g_startup_freq.QuadPart);
                        applog.appLog("[TIMING] ShowWindow (deferred, renderer ready): {d}ms from main()\n", .{show_ms});
                    }
                }

                // Update rows/cols + layout (non-titlebar mode)
                if (!(app.ext_tabline_enabled and app.tabline_style == .titlebar)) {
                    updateRowsColsFromClientForce(hwnd, app);
                    updateLayoutToCore(hwnd, app);
                }

                if (deferred_log_enabled) {
                    _ = c.QueryPerformanceCounter(&t2);
                    const total_ms = @divTrunc((t2.QuadPart - t0.QuadPart) * 1000, freq.QuadPart);
                    applog.appLog("[win] WM_APP_DEFERRED_INIT: end (total {d}ms)", .{total_ms});
                }

                // A glow request posted by the core may have been consumed
                // reentrantly while the renderer was still null. Reclaim the
                // coalesced slot now so warm-up is queued before this paint.
                if (app.corep) |corep| {
                    if (core.zonvie_core_get_glow_enabled(corep) and
                        app.glow_prepare_posted.cmpxchgStrong(false, true, .release, .monotonic) == null)
                    {
                        if (c.PostMessageW(hwnd, app_mod.WM_APP_PREPARE_GLOW, 0, 0) == 0) {
                            app.glow_prepare_posted.store(false, .release);
                        }
                    }
                }

                // Force a repaint now that renderer is ready
                _ = c.InvalidateRect(hwnd, null, 0);
            }
            return 0;
        },

        WM_APP_SHOW_WINDOW => {
            if (getApp(hwnd)) |app| {
                if (app.renderer == null) {
                    app.pending_show_window = true;
                    return 0;
                }
            }
            _ = c.ShowWindow(hwnd, c.SW_SHOW);
            _ = c.PostMessageW(hwnd, app_mod.WM_APP_POST_SHOW_INIT, 0, 0);
            if (applog.isEnabled()) {
                var t_show: c.LARGE_INTEGER = undefined;
                _ = c.QueryPerformanceCounter(&t_show);
                const elapsed_ms = @divTrunc((t_show.QuadPart - app_mod.g_startup_t0.QuadPart) * 1000, app_mod.g_startup_freq.QuadPart);
                applog.appLog("[TIMING] ShowWindow (first flush): {d}ms from main()\n", .{elapsed_ms});
            }
            return 0;
        },

        WM_APP_POST_SHOW_INIT => {
            // Deferred tray icon initialization (after window is shown)
            _ = c.SetTimer(hwnd, TIMER_TRAY_INIT, TRAY_INIT_DELAY_MS, null);
            return 0;
        },

        WM_APP_SWP_FRAMECHANGED => {
            var rc: c.RECT = undefined;
            _ = c.GetWindowRect(hwnd, &rc);
            _ = c.SetWindowPos(
                hwnd,
                null,
                rc.left,
                rc.top,
                rc.right - rc.left,
                rc.bottom - rc.top,
                c.SWP_FRAMECHANGED | c.SWP_NOMOVE | c.SWP_NOSIZE,
            );
            if (applog.isEnabled()) applog.appLog("[win] WM_APP_SWP_FRAMECHANGED: applied\n", .{});
            return 0;
        },

        c.WM_KEYDOWN, c.WM_SYSKEYDOWN => {
            if (getApp(hwnd)) |app| {
                if (input.handleKeyDownMessage(app, wParam, lParam)) return 0;
            }
        },

        c.WM_CHAR, c.WM_SYSCHAR => {
            if (getApp(hwnd)) |app| {
                input.handleCharMessage(app, wParam);
                return 0;
            }
        },

        // --- IME message handling ---
        c.WM_IME_STARTCOMPOSITION, c.WM_IME_ENDCOMPOSITION, c.WM_IME_CHAR => {
            if (input.imeEdgeMessage(getApp(hwnd), hwnd, msg, wParam, false)) |r| return r;
        },

        c.WM_IME_COMPOSITION => {
            if (applog.isEnabled()) applog.appLog("[IME] WM_IME_COMPOSITION lParam=0x{x}\n", .{@as(u32, @intCast(lParam & 0xFFFFFFFF))});
            if (getApp(hwnd)) |app| {
                // Even on .alloc_failed: DefWindowProc turns a GCS_RESULTSTR
                // carried in the same message into WM_IME_CHAR.
                _ = input.handleImeComposition(app, hwnd, lParam);
            }
            // Let DefWindowProc handle for default IME processing
            return c.DefWindowProcW(hwnd, msg, wParam, lParam);
        },


        c.WM_MOUSEWHEEL => {
            if (getApp(hwnd)) |app| {
                input.handleMouseWheel(hwnd, wParam, lParam, app, 1, false);
                return 0;
            }
        },

        c.WM_MOUSEHWHEEL => {
            if (getApp(hwnd)) |app| {
                input.handleMouseWheel(hwnd, wParam, lParam, app, 1, true);
                return 0;
            }
        },

        // WM_VSCROLL not used (custom D3D11 scrollbar)

        WM_APP_UPDATE_SCROLLBAR => {
            if (getApp(hwnd)) |app| {
                // Clear pending flag BEFORE processing (allows new PostMessage during updateScrollbar)
                app.scrollbar_update_pending.store(false, .release);
                scrollbar.updateScrollbar(hwnd, app);
                if (app.config.scrollbar.isHorizontal()) {
                    _ = c.SetTimer(hwnd, app_mod.TIMER_HSCROLLBAR_REREAD, core.hscroll_reread_ms, null);
                }
                return 0;
            }
        },

        // Mouse button events
        c.WM_LBUTTONDOWN, c.WM_RBUTTONDOWN, c.WM_MBUTTONDOWN, c.WM_XBUTTONDOWN => {
            if (getApp(hwnd)) |app| {
                // Extract position from lParam
                const pos = input.mousePosFromLParam(lParam);
                const x = pos.x;
                const y = pos.y;

                // Mid editor drag the press is the editor's, as on macOS: the
                // chrome's own ReleaseCapture would cancel the held button's claim.
                if (app.press_claim.held_mask == 0) {
                    if (sidebar_caption.onMouseDown(hwnd, app, msg, @as(c_int, x), @as(c_int, y))) {
                        return input.mouseButtonResult(msg);
                    }
                    // Check tabline/sidebar area first (when ext_tabline enabled).
                    // X buttons too: they had a handler of their own that skipped
                    // the chrome and the scrollbar and reached Neovim at a clamped
                    // cell under the tab bar.
                    if (app.ext_tabline_enabled) {
                        if (app.tabline_style == .titlebar) {
                            // Every button, as the sidebar does: a right press on
                            // a tab reached Neovim as a click on row 0.
                            if (y < tabline_mod.titlebarBarPx(app)) {
                                if (msg == c.WM_LBUTTONDOWN) {
                                    tabline_mod.handleTablineMouseDown(app, hwnd, @as(c_int, x), @as(c_int, y));
                                }
                                return input.mouseButtonResult(msg);
                            }
                        } else if (app.tabline_style == .sidebar) {
                            if (tabline_mod.pointInSidebar(app, hwnd, @as(c_int, x))) {
                                // Left button: handle sidebar interaction
                                // Right/middle button: consume event to prevent Neovim input
                                if (msg == c.WM_LBUTTONDOWN) {
                                    if (tabline_mod.sidebarResizeEdgeHit(app, hwnd, @as(c_int, x), @as(c_int, y))) {
                                        tabline_mod.beginSidebarResize(app, hwnd, @as(c_int, x));
                                    } else {
                                        tabline_mod.handleSidebarMouseDown(app, hwnd, @as(c_int, x), @as(c_int, y));
                                    }
                                }
                                return input.mouseButtonResult(msg);
                            }
                        }
                    }

                    // Check scrollbar hit first (left button only). The
                    // horizontal bar's strip is under the grid, not in it:
                    // no button's press there names a cell.
                    const bars = scrollbar.mainBars(hwnd, app);
                    if (msg == c.WM_LBUTTONDOWN) {
                        if (scrollbar.mouseDown(app, bars, @as(i32, x), @as(i32, y))) {
                            return 0; // Handled by scrollbar
                        }
                    } else if (scrollbar.pointInStrip(bars, @as(i32, x), @as(i32, y))) {
                        return input.mouseButtonResult(msg);
                    }
                }

                // A float composited into this window is one of its layers,
                // not a window of its own, so the press has to say which grid
                // it landed on: Neovim trusts the id it is given and resolves
                // grid 1 through the frame tree, which holds splits only. This
                // is the follow-up deferred when the external path was fixed --
                // and that fix measured the cost on 0.12.2, a middle press
                // over a float pasting destructively into the buffer behind it.
                const target = input.resolveMainWindowTarget(app, @as(i32, x), @as(i32, y));
                input.pressEditorButton(app, hwnd, msg, wParam, target);
                return input.mouseButtonResult(msg);
            }
        },

        c.WM_LBUTTONUP, c.WM_RBUTTONUP, c.WM_MBUTTONUP, c.WM_XBUTTONUP => {
            if (getApp(hwnd)) |app| {
                const rel = input.takeButtonRelease(app, msg, wParam);
                // A press the editor received is released to it, wherever the
                // pointer is now: the chrome branches below kept the release
                // (and, for right and middle, the capture) from a drag that
                // ended over the tab bar or sidebar.
                const press_reached_editor = rel.press_grid != 0;

                // Extract position from lParam (needed for tabline check)
                const pos_x_up = input.mousePosFromLParam(lParam);
                const x_up = pos_x_up.x;
                const y_up = pos_x_up.y;

                // The scrollbar first: its press never reached the editor, so a
                // knob dragged up past the tab bar or across a sidebar was
                // released into the chrome branches below, which returned
                // before ending the drag -- capture stayed, and every later
                // move scrolled the buffer.
                if (msg == c.WM_LBUTTONUP and app.surf.barPressHeld()) {
                    scrollbar.mouseUp(app, scrollbar.mainBars(hwnd, app));
                    return 0;
                }

                if (msg == c.WM_LBUTTONUP and !press_reached_editor and
                    sidebar_caption.onMouseUp(hwnd, app, @as(c_int, x_up), @as(c_int, y_up))) return 0;

                // Check tabline/sidebar drag end or area click
                if (app.ext_tabline_enabled and !press_reached_editor) {
                    if (app.tabline_style == .titlebar) {
                        if (app.tabline_state.dragging_tab != null or y_up < tabline_mod.titlebarBarPx(app)) {
                            if (msg == c.WM_LBUTTONUP) {
                                tabline_mod.handleTablineMouseUp(app, hwnd, @as(c_int, x_up), @as(c_int, y_up));
                            }
                            return input.mouseButtonResult(msg);
                        }
                    } else if (app.tabline_style == .sidebar) {
                        if (msg == c.WM_LBUTTONUP and app.tabline_state.sidebar_resize_grab_px != null) {
                            tabline_mod.endSidebarResize(app);
                            return 0;
                        }
                        if (msg == c.WM_LBUTTONUP and (app.tabline_state.dragging_tab != null or
                            app.tabline_state.close_button_pressed != null or
                            app.tabline_state.new_tab_button_pressed))
                        {
                            tabline_mod.handleSidebarMouseUp(app, hwnd, @as(c_int, x_up), @as(c_int, y_up));
                            return 0;
                        }
                        // Check if event is in sidebar area — consume all buttons
                        if (tabline_mod.pointInSidebar(app, hwnd, @as(c_int, x_up))) {
                            if (msg == c.WM_LBUTTONUP) {
                                tabline_mod.handleSidebarMouseUp(app, hwnd, @as(c_int, x_up), @as(c_int, y_up));
                            }
                            return input.mouseButtonResult(msg);
                        }
                    }
                }

                // Release mouse capture
                if (!rel.left_drag_continues) _ = c.ReleaseCapture();

                // Pinned to the grid the press chose, at that layer's CURRENT
                // origin: re-resolving here would move the release into another
                // window the moment the pointer left the float, and Neovim
                // would place the selection's end there. A press the chrome
                // swallowed gets no release.
                const up_target = input.rebaseMainWindowTarget(app, rel.press_grid, @as(i32, x_up), @as(i32, y_up));
                input.releaseEditorButton(app, msg, wParam, rel, up_target);
                // A divider drag has ended: the shape is again that of what
                // the pointer rests on, without waiting for it to move.
                if (input.releaseRefreshesCursor(app.split_divider_shown, rel.left_drag_continues)) input.refreshCursor(hwnd);
                return input.mouseButtonResult(msg);
            }
        },

        c.WM_NCMOUSEMOVE => {
            // Handle non-client mouse move (e.g., in HTCAPTION area of tabline)
            // Into the NC area (empty tabline region): the tabs are left.
            if (getApp(hwnd)) |app| {
                tabline_mod.clearTablineHover(app, hwnd);
                sidebar_caption.onNcMouseMove(hwnd, app);
                updateMainCaptionReveal(hwnd, app, .nonclient);
            }
            return c.DefWindowProcW(hwnd, msg, wParam, lParam);
        },

        c.WM_NCMOUSELEAVE => {
            if (getApp(hwnd)) |app| {
                sidebar_caption.onLeave(hwnd, app);
                updateMainCaptionReveal(hwnd, app, null);
            }
            return c.DefWindowProcW(hwnd, msg, wParam, lParam);
        },

        c.WM_SETCURSOR => {
            if (getApp(hwnd)) |app| {
                const hit_test: u16 = @truncate(@as(usize, @bitCast(lParam)));
                if (hit_test == c.HTCLIENT) {
                    // WM_SETCURSOR fires before WM_MOUSEMOVE, so the URL test
                    // runs here.
                    const p = input.cursorClientPos(hwnd);
                    if (tabline_mod.sidebarResizeEdgeHit(app, hwnd, p.x, p.y)) {
                        _ = input.showSplitDividerCursor(app, .none);
                        tabline_mod.setSidebarResizeCursor();
                        return 1;
                    }
                    // What a press here would address, in the press's order
                    // (WM_LBUTTONDOWN): the chrome, a caption button, the
                    // scrollbar, then the editor. The shape follows: under
                    // split islands the resize cursor where the editor's
                    // press would drag a divider, else the URL hand, else
                    // the class's arrow.
                    const hover: ?input.MainHover = if (input.pointInMainChrome(app, hwnd, p.x, p.y))
                        null
                    else
                        input.resolveMainWindowHover(app, p.x, p.y);
                    var divider: core.split_islands.Divider = if (hover) |h| h.divider else .none;
                    // Asked only over a divider, where the answer matters.
                    if (divider != .none and mainUiTakesPress(hwnd, app, p.x, p.y)) divider = .none;
                    if (input.showSplitDividerCursor(app, divider)) return 1;
                    if (input.showUrlCursor(app, if (hover) |h| h.target else null)) return 1;
                    return c.DefWindowProcW(hwnd, msg, wParam, lParam);
                }
                // Off the client area no divider is under the pointer.
                _ = input.showSplitDividerCursor(app, .none);
            }
            return c.DefWindowProcW(hwnd, msg, wParam, lParam);
        },

        c.WM_MOUSEMOVE => {
            if (getApp(hwnd)) |app| {
                // Extract position from lParam
                const pos = input.mousePosFromLParam(lParam);
                const x = pos.x;
                const y = pos.y;
                updateMainCaptionReveal(hwnd, app, .client);

                // Handle tabline/sidebar drag or hover (when ext_tabline enabled).
                // An editor or scrollbar-knob drag keeps going over the chrome,
                // as its release does (press_reached_editor, and the scrollbar
                // release ahead of the chrome branches): the chrome neither
                // consumes the move nor lights a hover under it.
                const editor_drag = sidebar_caption.editorDrag(app);
                // A sidebar width drag owns the pointer until its release,
                // over the caption buttons too.
                if (app.tabline_state.sidebar_resize_grab_px != null) {
                    tabline_mod.updateSidebarResize(app, hwnd, @as(c_int, x));
                    return 0;
                }
                if (!editor_drag and sidebar_caption.onMouseMove(hwnd, app, @as(c_int, x), @as(c_int, y))) {
                    tabline_mod.clearTablineHover(app, hwnd);
                    return 0;
                }
                if (app.ext_tabline_enabled) {
                    if (app.tabline_style == .titlebar) {
                        if (app.tabline_state.dragging_tab != null or (!editor_drag and y < tabline_mod.titlebarBarPx(app))) {
                            tabline_mod.handleTablineMouseMoveInChild(app, hwnd, @as(c_int, x), @as(c_int, y));
                            if (app.tabline_state.dragging_tab != null) return 0;
                        } else {
                            tabline_mod.clearTablineHover(app, hwnd);
                        }
                    } else if (app.tabline_style == .sidebar) {
                        const in_sb3 = tabline_mod.pointInSidebar(app, hwnd, @as(c_int, x));

                        // A pressed close/new-tab button keeps getting moves
                        // wherever the pointer goes: its "left the button,
                        // cancel" check lives there, and the release fires
                        // the button unconditionally. Gated on the sidebar,
                        // a press dragged into the editor still ran tabnew.
                        const sidebar_button_pressed = app.tabline_state.close_button_pressed != null or
                            app.tabline_state.new_tab_button_pressed;
                        if (app.tabline_state.dragging_tab != null or sidebar_button_pressed or (!editor_drag and in_sb3)) {
                            tabline_mod.handleSidebarMouseMove(app, hwnd, @as(c_int, x), @as(c_int, y));
                            // The right sidebar borders the scrollbar track.
                            scrollbar.leave(app, scrollbar.mainBars(hwnd, app));
                            // Consume event: sidebar area is UI, not Neovim editor input
                            return 0;
                        } else {
                            tabline_mod.clearTablineHover(app, hwnd);
                        }
                    }
                }

                // Handle scrollbar dragging
                if (app.surf.barDragging()) {
                    _ = scrollbar.mouseMove(app, scrollbar.mainBars(hwnd, app), @as(i32, x), @as(i32, y));
                    return 0;
                }

                if (scrollbar.hover(app, scrollbar.mainBars(hwnd, app), @as(i32, x), @as(i32, y))) {
                    // A pointer leaving through the right edge sends no
                    // further WM_MOUSEMOVE: ask for WM_MOUSELEAVE, as the
                    // external window does, or the bar stays up.
                    input.trackMouseLeave(hwnd);
                }

                // Only send drag events if a button is held
                const button = input.heldMouseButtonName(app.press_claim.owner) orelse {
                    // No button: a 'mousemoveevent' move on the cell a press
                    // would name, unless the chrome, a caption button or the
                    // scrollbar would take that press. Not while a scrollbar
                    // or tab drag holds the capture.
                    if (input.wantsMouseMove(app, wParam) and
                        c.GetCapture() != hwnd and
                        !input.pointInMainChrome(app, hwnd, @as(i32, x), @as(i32, y)) and
                        !mainUiTakesPress(hwnd, app, @as(i32, x), @as(i32, y)))
                    {
                        input.sendMouseMove(app, input.resolveMainWindowTarget(app, @as(i32, x), @as(i32, y)), wParam);
                    }
                    return c.DefWindowProcW(hwnd, msg, wParam, lParam);
                };

                const drag_target = input.rebaseMainWindowTarget(app, app.mouse_press_grid_id, @as(i32, x), @as(i32, y));
                input.sendMouseButton(app, drag_target.grid_id, button, .drag, drag_target.x, drag_target.y, wParam);

                return 0;
            }
        },

        c.WM_DROPFILES => {
            const hDrop: c.HDROP = @ptrFromInt(@as(usize, wParam));
            defer c.DragFinish(hDrop);
            if (getApp(hwnd)) |app| handleDroppedFiles(app, hDrop, false);
            return 0;
        },

        c.WM_COPYDATA => {
            // Single-instance file open: a second `zonvie <file>` process found
            // this running instance and forwarded its paths (see main.zig). The
            // server escapes them (zonvie_core_drop_paths), as for a drop; an
            // empty payload means "just bring me to the front".
            const cds: *const c.COPYDATASTRUCT = @ptrFromInt(@as(usize, @bitCast(lParam)));
            if (cds.dwData != ZONVIE_COPYDATA_MAGIC) {
                return c.DefWindowProcW(hwnd, msg, wParam, lParam);
            }
            if (getApp(hwnd)) |app| {
                // Bring the window to the front, also un-hiding it if the
                // instance was hidden to the tray (close_to_tray) or minimized.
                if (app.hwnd) |main_hwnd| {
                    restoreFromTray(main_hwnd);
                }
                if (cds.cbData > 1 and cds.lpData != null) {
                    if (app.corep) |corep| {
                        const bytes: [*]const u8 = @ptrCast(cds.lpData.?);
                        forwardedDropPaths(app, corep, bytes[0..cds.cbData]);
                    }
                }
            }
            return c.TRUE;
        },

        c.WM_CLOSE => {
            // Intercept window close to check for unsaved buffers
            if (getApp(hwnd)) |app| {
                // If Neovim already exited (e.g., from :qa!), proceed with normal close
                if (app.neovim_exited.load(.acquire)) {
                    if (applog.isEnabled()) applog.appLog("[win] WM_CLOSE: neovim already exited, proceeding with close\n", .{});
                    return c.DefWindowProcW(hwnd, msg, wParam, lParam);
                }
                // Close-to-tray ([server] close_to_tray): hide the window to the
                // notification area instead of quitting; Neovim keeps running and
                // the tray icon restores it. The tray menu's "Quit" sets
                // tray_quit_requested to skip this and fall through to the real
                // graceful quit below. Consume the flag (read once, then reset) so
                // a cancelled graceful quit does not permanently disable
                // close-to-tray for the rest of the session.
                const tray_quit = app.tray_quit_requested;
                app.tray_quit_requested = false;
                if (app.config.server.close_to_tray and !tray_quit) {
                    // Ensure the tray icon is registered BEFORE hiding. It is
                    // normally created ~50ms after first show (TIMER_TRAY_INIT); if
                    // the user closes before that fires, create it here. If it
                    // cannot be added, do NOT hide — fall through to a normal quit
                    // so the process is never left behind an invisible window with
                    // no way back.
                    if (app.ensureTray(hwnd)) {
                        _ = c.ShowWindow(hwnd, c.SW_HIDE);
                        if (applog.isEnabled()) applog.appLog("[win] WM_CLOSE: hidden to tray (close_to_tray)\n", .{});
                        return 0;
                    }
                    if (applog.isEnabled()) applog.appLog("[win] WM_CLOSE: tray icon unavailable, proceeding with quit\n", .{});
                }
                // `devcontainer up` still running: the core was never started,
                // so no nvim can answer a quit. Cancel the pending start (only
                // the poll timer can start it) and close, as macOS does.
                if (app.devcontainer_up_pending) {
                    if (applog.isEnabled()) applog.appLog("[win] WM_CLOSE: cancelling pending devcontainer start\n", .{});
                    _ = c.KillTimer(hwnd, TIMER_DEVCONTAINER_POLL);
                    dialogs.hideDevcontainerProgressDialog();
                    app.devcontainer_up_pending = false;
                    return c.DefWindowProcW(hwnd, msg, wParam, lParam);
                }
                // If already waiting for quit, don't send another request
                if (app.quit_pending) {
                    if (applog.isEnabled()) applog.appLog("[win] WM_CLOSE: quit already pending, ignoring\n", .{});
                    return 0;
                }
                if (app.corep) |corep| {
                    if (applog.isEnabled()) applog.appLog("[win] WM_CLOSE: requesting quit via core (timeout={}ms)\n", .{QUIT_TIMEOUT_MS});
                    app.quit_pending = true;
                    app.quit_timeout_fired = false; // Reset for new quit request
                    // Start timeout timer
                    _ = c.SetTimer(hwnd, TIMER_QUIT_TIMEOUT, QUIT_TIMEOUT_MS, null);
                    core.zonvie_core_request_quit(corep);
                    return 0; // Don't close yet - wait for quit confirmation
                }
            }
            // If no core, allow normal close
            return c.DefWindowProcW(hwnd, msg, wParam, lParam);
        },

        c.WM_NCDESTROY => {
            if (getApp(hwnd)) |app| {
                // End the recovery lifecycle before removing HWND ownership.
                // Queued messages are rejected by the wake cookie, while the
                // durable deadline and USER timer are cancelled explicitly.
                app.device_lost_recovery_cancelled = true;
                app.device_lost_recover_posted = false;
                app.device_lost_retry_needed = false;
                app.device_lost_retry_deadline_ms = 0;
                _ = c.KillTimer(hwnd, app_mod.TIMER_DEVICE_LOST_RETRY);

                // Clear userdata first (prevent access by subsequent messages/re-entry)
                _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);

                // If owned_by_hwnd, this is the only destroy point
                if (app.owned_by_hwnd) {
                    if (app.hasActiveOperation()) {
                        // The outer paint/Present/recovery/create frame still
                        // owns App and renderer pointers. Defer destruction
                        // until that last active operation returns.
                        app.pending_destroy_after_active_operation = true;
                        return c.DefWindowProcW(hwnd, msg, wParam, lParam);
                    }
                    app.owned_by_hwnd = false; // Safety

                    // Safely clean up renderer/core/etc (deinit is robust even with partial init)
                    app.deinit();

                    const alloc = app.alloc;
                    alloc.destroy(app);
                }
            }
            return c.DefWindowProcW(hwnd, msg, wParam, lParam);
        },

        c.WM_DESTROY => {
            // Stop the theme-watcher worker before the HWND goes away so the
            // last PostMessageW target is still valid up to this point.
            stopThemeWatcher();
            // Remove tray icon before quitting
            if (getApp(hwnd)) |app| {
                if (app.tray_icon) |*tray| {
                    tray.remove();
                }
                // Revoke before the HWND dies; OLE holds a reference until then.
                if (app.surf.drop_target) |target| {
                    drop_target.revoke(hwnd, @ptrCast(@alignCast(target)));
                    app.surf.drop_target = null;
                }
            }
            // Nvy style: PostQuitMessage(0). The actual exit code is
            // pulled from app_mod.g_exit_code by wWinMain after the
            // message loop exits, so the wParam here is irrelevant.
            if (applog.isEnabled()) applog.appLog("[win] WM_DESTROY: calling PostQuitMessage(0)\n", .{});
            c.PostQuitMessage(0);
            return 0;
        },

        // When the acrylic backdrop is in use, force DWM to keep treating the
        // window as active so the backdrop stays blurred after focus is lost
        // (Win11 renders inactive backdrops without the blur). Gated on blur
        // alone so it matches the backdrop application and the external windows.
        c.WM_NCACTIVATE => return input.ncActivate(getApp(hwnd), hwnd, msg, wParam, lParam),

        // Restore the drop shadow / backdrop on activation. Modes:
        //   - blur on  -> acrylic system backdrop (sheet-of-glass frame); DWM
        //     draws the shadow and the frosted blur shows through translucent
        //     content. Applied in every tabline mode so it matches the core's
        //     blur flag and the external windows (the backdrop works on a
        //     standard-framed window too, as the external floats demonstrate).
        //   - opaque + custom titlebar -> the classic 1px frame-extend shadow
        //     trick to restore the shadow the borderless custom frame loses.
        //   - translucent, no blur -> no frame extend: a real frame backdrop
        //     would defeat per-pixel alpha and make the window opaque, so this
        //     mode renders transparent without a shadow.
        c.WM_ACTIVATE => {
            if (getApp(hwnd)) |app| {
                if (app.config.window.blur) {
                    applyWindowBackdrop(hwnd);
                    // The sheet of glass carries DWM's own caption buttons,
                    // which show through translucent chrome beside the ones
                    // the window draws; without a system menu DWM draws none.
                    if (customFrame(app)) dropSystemMenu(hwnd);
                } else if (customFrame(app) and app.config.window.opacity >= 1.0) {
                    const margins = c.MARGINS{ .cxLeftWidth = 0, .cxRightWidth = 0, .cyTopHeight = 0, .cyBottomHeight = 1 };
                    _ = c.DwmExtendFrameIntoClientArea(hwnd, &margins);
                }
            }
            return c.DefWindowProcW(hwnd, msg, wParam, lParam);
        },

        c.WM_ACTIVATEAPP => {
            // Notify Neovim of focus change (triggers FocusGained/FocusLost autocmds)
            if (getApp(hwnd)) |app| {
                const is_activating = wParam != 0;
                if (app.corep) |corep| {
                    core.zonvie_core_set_focus(corep, is_activating);
                }
                if (!is_activating) {
                    // The blink timer stops with the app, as on macOS.
                    input.pauseCursorBlinking(hwnd, app);
                    // App is being deactivated - hide mini and message windows
                    inline for ([_]MiniWindowId{ .showmode, .showcmd, .ruler, .custom }) |id| {
                        const idx = @intFromEnum(id);
                        if (app.mini_windows[idx].hwnd) |mini_hwnd| {
                            _ = c.ShowWindow(mini_hwnd, c.SW_HIDE);
                        }
                    }
                    if (app.message_window) |msg_win| {
                        _ = c.ShowWindow(msg_win.hwnd, c.SW_HIDE);
                    }
                    // Hide special external windows (cmdline, popupmenu, msg_show, msg_history)
                    app.mu.lockUncancelable(core.clock.io());
                    defer app.mu.unlock(core.clock.io());
                    var ext_it = app.external_windows.iterator();
                    while (ext_it.next()) |entry| {
                        const grid_id = entry.key_ptr.*;
                        if (grid_id == CMDLINE_GRID_ID) {
                            // The cmdline stays visible so a file can be
                            // dragged onto it from Explorer, which necessarily
                            // deactivates this app. Drop WS_EX_TOPMOST instead
                            // so it does not hover above whatever the user
                            // switched to (mirrors the macOS .floating ->
                            // .normal demotion in setCmdlineWindowActive).
                            setExternalWindowTopmost(entry.value_ptr.*.hwnd, false);
                            continue;
                        }
                        // Only hide special windows
                        if (grid_id == POPUPMENU_GRID_ID or grid_id == MESSAGE_GRID_ID or grid_id == MSG_HISTORY_GRID_ID) {
                            _ = c.ShowWindow(entry.value_ptr.*.hwnd, c.SW_HIDE);
                        }
                    }
                } else {
                    // Re-arm through the gate; a stopped timer restarts there.
                    _ = c.PostMessageW(hwnd, WM_APP_UPDATE_CURSOR_BLINK, 0, 0);
                    // App is being activated - disable IME if configured
                    if (app.config.input.ime_disable_on_activate) {
                        input.setIMEOff(hwnd);
                    }
                    // Undo the deactivation hide: these exist only while they
                    // have content, and nothing else re-shows a live one.
                    inline for ([_]MiniWindowId{ .showmode, .showcmd, .ruler, .custom }) |id| {
                        if (app.mini_windows[@intFromEnum(id)].hwnd) |mini_hwnd| {
                            _ = c.ShowWindow(mini_hwnd, 8); // SW_SHOWNA
                        }
                    }
                    if (app.message_window) |msg_win| {
                        _ = c.ShowWindow(msg_win.hwnd, 8); // SW_SHOWNA
                    }
                    // App is being activated - show special external windows
                    app.mu.lockUncancelable(core.clock.io());
                    defer app.mu.unlock(core.clock.io());
                    var ext_it = app.external_windows.iterator();
                    while (ext_it.next()) |entry| {
                        const grid_id = entry.key_ptr.*;
                        if (grid_id == CMDLINE_GRID_ID) {
                            // Never hidden on deactivate, so only the topmost
                            // demotion has to be undone.
                            setExternalWindowTopmost(entry.value_ptr.*.hwnd, true);
                            continue;
                        }
                        if (grid_id == POPUPMENU_GRID_ID or grid_id == MESSAGE_GRID_ID or grid_id == MSG_HISTORY_GRID_ID) {
                            _ = c.ShowWindow(entry.value_ptr.*.hwnd, 8); // SW_SHOWNA
                        }
                    }
                }
            }
            return 0;
        },

        c.WM_MOUSELEAVE => {
            // Mouse left the client area - clear tab bar and sidebar hover
            // states. The tab bar's was cleared only by a later move inside
            // the window, so leaving fast (or onto a window over it) left the
            // tab and its close button lit.
            if (getApp(hwnd)) |app| {
                scrollbar.leave(app, scrollbar.mainBars(hwnd, app));
                tabline_mod.clearTablineHover(app, hwnd);
                sidebar_caption.onLeave(hwnd, app);
                updateMainCaptionReveal(hwnd, app, null);
            }
            return 0;
        },

        c.WM_CAPTURECHANGED => {
            // Mouse capture lost - cancel any tabline/sidebar drag or button press
            if (getApp(hwnd)) |app| {
                // WM_LBUTTONUP never arrives once capture is stolen, and it is
                // the only place the editor drag ends: a held button left set
                // here turns every later hover into a drag. ExternalWndProc has
                // cleared both for the same reason.
                input.cancelMouseButtons(app);
                // The scrollbar's drag and track-repeat end the same way.
                scrollbar.cancelPointer(scrollbar.mainBars(hwnd, app));
                if (app.ext_tabline_enabled) tabline_mod.cancelTablinePointer(app, hwnd);
            }
            return 0;
        },

        else => {
            // Explorer restarted and dropped every tray icon: re-add ours.
            if (getApp(hwnd)) |app| {
                if (msg == app.taskbar_created_msg and app.taskbar_created_msg != 0) {
                    // Re-adds an icon Explorer dropped; also covers a first
                    // NIM_ADD that failed because Explorer was not up yet
                    // (tray_icon exists with added=false, or not yet created).
                    if (app.tray_icon) |*tray| {
                        _ = tray.readd();
                    } else {
                        _ = app.ensureTray(hwnd);
                    }
                    return 0;
                }
            }
        },
    }
    return c.DefWindowProcW(hwnd, msg, wParam, lParam);
}
