// windows_window.zig — read-only OS window observation via EnumWindows.
//
// Windows counterpart of macos_window.zig with the same API surface.
// Unlike CGWindowList, Win32 exposes window CLASS NAMES, so counting is
// filtered to Zonvie's own top-level classes ("ZonvieWin" main window,
// "ZonvieExternalWin" external grids — see windows/main.zig and
// windows/ui/external_windows.zig). This structurally excludes noise like
// the IME preedit overlay, drag previews, and dialogs. Strictly read-only.

const std = @import("std");
const W = std.os.windows;

// std.os.windows trimmed these in 0.16 (BOOL became a non-integer enum, and
// RECT/WPARAM were removed); declare the plain Win32 shapes locally so the
// extern signatures and callback returns keep their original integer semantics.
const BOOL = i32;
const WPARAM = usize;
const RECT = extern struct { left: i32, top: i32, right: i32, bottom: i32 };

extern "user32" fn EnumWindows(
    cb: *const fn (W.HWND, W.LPARAM) callconv(.winapi) BOOL,
    lparam: W.LPARAM,
) callconv(.winapi) BOOL;
extern "user32" fn GetWindowThreadProcessId(hwnd: W.HWND, pid: ?*W.DWORD) callconv(.winapi) W.DWORD;
extern "user32" fn IsWindowVisible(hwnd: W.HWND) callconv(.winapi) BOOL;
extern "user32" fn GetClassNameW(hwnd: W.HWND, out: [*]u16, max: i32) callconv(.winapi) i32;
extern "user32" fn GetWindowRect(hwnd: W.HWND, rect: *RECT) callconv(.winapi) BOOL;
extern "user32" fn PostMessageW(hwnd: W.HWND, msg: W.UINT, wParam: WPARAM, lParam: W.LPARAM) callconv(.winapi) BOOL;
extern "user32" fn SetForegroundWindow(hwnd: W.HWND) callconv(.winapi) BOOL;
extern "user32" fn SetWindowPos(hwnd: W.HWND, after: ?W.HWND, x: i32, y: i32, cx: i32, cy: i32, flags: W.UINT) callconv(.winapi) BOOL;
extern "user32" fn GetClientRect(hwnd: W.HWND, rect: *RECT) callconv(.winapi) BOOL;
extern "user32" fn ClientToScreen(hwnd: W.HWND, pt: *POINT) callconv(.winapi) BOOL;

const POINT = extern struct { x: i32, y: i32 };

const SWP_NOSIZE: W.UINT = 0x0001;
const SWP_NOZORDER: W.UINT = 0x0004;
const SWP_NOACTIVATE: W.UINT = 0x0010;

/// Move the app's main window to a fixed screen position (no resize). This
/// pins the absolute pixel origin so ClearType subpixel rendering is
/// identical run-to-run — without it, the OS places the window at varying
/// positions and the subpixel phase shifts make every glyph edge differ,
/// the dominant cross-run visual-flake source on Windows.
pub fn pinWindow(pid: i32, x: i32, y: i32) void {
    const hwnd = mainWindowHandleForPid(pid) orelse return;
    _ = SetWindowPos(hwnd, null, x, y, 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
}

/// WM_APP_TEST_FULL_REDRAW in windows/app.zig.
const wm_app_test_full_redraw: W.UINT = 0x8000 + 43;

/// Ask an app launched with ZONVIE_TEST_FULL_REDRAW=1 to repaint its main
/// window whole on the next paint.
pub fn forceFullRedraw(pid: i32) void {
    const hwnd = mainWindowHandleForPid(pid) orelse return;
    _ = PostMessageW(hwnd, wm_app_test_full_redraw, 0, 0);
}

/// WM_APP_TEST_DEVICE_LOST in windows/app.zig.
const wm_app_test_device_lost: W.UINT = 0x8000 + 46;

/// Ask an app launched with ZONVIE_TEST_DEVICE_LOSS=1 to treat its D3D11
/// device as lost and recover: every renderer is rebuilt on a new device.
pub fn simulateDeviceLoss(pid: i32) void {
    const hwnd = mainWindowHandleForPid(pid) orelse return;
    _ = PostMessageW(hwnd, wm_app_test_device_lost, 0, 0);
}

const main_class = std.unicode.utf8ToUtf16LeStringLiteral("ZonvieWin");
const external_class = std.unicode.utf8ToUtf16LeStringLiteral("ZonvieExternalWin");

fn classOf(hwnd: W.HWND, buf: *[64]u16) []const u16 {
    const n = GetClassNameW(hwnd, buf, buf.len);
    if (n <= 0) return buf[0..0];
    return buf[0..@intCast(n)];
}

fn isZonvieClass(name: []const u16) bool {
    return std.mem.eql(u16, name, main_class) or std.mem.eql(u16, name, external_class);
}

const CountCtx = struct { pid: W.DWORD, count: u32 };

fn countCb(hwnd: W.HWND, lparam: W.LPARAM) callconv(.winapi) BOOL {
    const ctx: *CountCtx = @ptrFromInt(@as(usize, @bitCast(lparam)));
    var wpid: W.DWORD = 0;
    _ = GetWindowThreadProcessId(hwnd, &wpid);
    if (wpid != ctx.pid) return 1;
    if (IsWindowVisible(hwnd) == 0) return 1;
    var buf: [64]u16 = undefined;
    if (!isZonvieClass(classOf(hwnd, &buf))) return 1;
    ctx.count += 1;
    return 1;
}

/// Count visible top-level Zonvie windows (main + external grids) owned by
/// `pid`. Scenarios assert RELATIVE count changes.
pub fn windowCountForPid(pid: i32) u32 {
    var ctx = CountCtx{ .pid = @intCast(pid), .count = 0 };
    _ = EnumWindows(countCb, @bitCast(@intFromPtr(&ctx)));
    return ctx.count;
}

pub const Bounds = struct { x: f64, y: f64, w: f64, h: f64 };

const BoundsCtx = struct { pid: W.DWORD, found: ?Bounds = null };

fn boundsCb(hwnd: W.HWND, lparam: W.LPARAM) callconv(.winapi) BOOL {
    const ctx: *BoundsCtx = @ptrFromInt(@as(usize, @bitCast(lparam)));
    var wpid: W.DWORD = 0;
    _ = GetWindowThreadProcessId(hwnd, &wpid);
    if (wpid != ctx.pid) return 1;
    if (IsWindowVisible(hwnd) == 0) return 1;
    var buf: [64]u16 = undefined;
    if (!std.mem.eql(u16, classOf(hwnd, &buf), main_class)) return 1;
    var r: RECT = undefined;
    if (GetWindowRect(hwnd, &r) == 0) return 1;
    ctx.found = .{
        .x = @floatFromInt(r.left),
        .y = @floatFromInt(r.top),
        .w = @floatFromInt(r.right - r.left),
        .h = @floatFromInt(r.bottom - r.top),
    };
    return 0; // stop enumeration
}

/// Bounds of the app's MAIN window (class "ZonvieWin"), or null.
pub fn mainWindowBoundsForPid(pid: i32) ?Bounds {
    var ctx = BoundsCtx{ .pid = @intCast(pid) };
    _ = EnumWindows(boundsCb, @bitCast(@intFromPtr(&ctx)));
    return ctx.found;
}

/// A window and its bounds. `number` is the HWND value: USER handles are
/// 32-bit significant on 64-bit Windows, so it round-trips through
/// `handleOf`.
pub const MainWindow = struct { number: u32, bounds: Bounds };

pub fn handleOf(number: u32) W.HWND {
    return @ptrFromInt(@as(usize, number));
}

fn windowOf(hwnd: W.HWND) ?MainWindow {
    var r: RECT = undefined;
    if (GetWindowRect(hwnd, &r) == 0) return null;
    return .{
        .number = @truncate(@intFromPtr(hwnd)),
        .bounds = .{
            .x = @floatFromInt(r.left),
            .y = @floatFromInt(r.top),
            .w = @floatFromInt(r.right - r.left),
            .h = @floatFromInt(r.bottom - r.top),
        },
    };
}

const ListCtx = struct { pid: W.DWORD, out: []MainWindow, len: usize = 0 };

fn listCb(hwnd: W.HWND, lparam: W.LPARAM) callconv(.winapi) BOOL {
    const ctx: *ListCtx = @ptrFromInt(@as(usize, @bitCast(lparam)));
    if (ctx.len == ctx.out.len) return 0;
    var wpid: W.DWORD = 0;
    _ = GetWindowThreadProcessId(hwnd, &wpid);
    if (wpid != ctx.pid) return 1;
    if (IsWindowVisible(hwnd) == 0) return 1;
    var buf: [64]u16 = undefined;
    if (!isZonvieClass(classOf(hwnd, &buf))) return 1;
    ctx.out[ctx.len] = windowOf(hwnd) orelse return 1;
    ctx.len += 1;
    return 1;
}

/// Fill `out` with the app's visible Zonvie windows (main, external grids,
/// cmdline and message popups), front to back: EnumWindows walks top-level
/// windows in z-order.
pub fn windowsForPid(pid: i32, out: []MainWindow) usize {
    var ctx = ListCtx{ .pid = @intCast(pid), .out = out };
    _ = EnumWindows(listCb, @bitCast(@intFromPtr(&ctx)));
    return ctx.len;
}

pub fn mainWindowForPid(pid: i32) ?MainWindow {
    return windowOf(mainWindowHandleForPid(pid) orelse return null);
}

const HandleCtx = struct { pid: W.DWORD, found: ?W.HWND = null };

fn handleCb(hwnd: W.HWND, lparam: W.LPARAM) callconv(.winapi) BOOL {
    const ctx: *HandleCtx = @ptrFromInt(@as(usize, @bitCast(lparam)));
    var wpid: W.DWORD = 0;
    _ = GetWindowThreadProcessId(hwnd, &wpid);
    if (wpid != ctx.pid) return 1;
    if (IsWindowVisible(hwnd) == 0) return 1;
    var buf: [64]u16 = undefined;
    if (!std.mem.eql(u16, classOf(hwnd, &buf), main_class)) return 1;
    ctx.found = hwnd;
    return 0; // stop enumeration
}

/// HWND of the app's MAIN window (class "ZonvieWin"), or null.
pub fn mainWindowHandleForPid(pid: i32) ?W.HWND {
    var ctx = HandleCtx{ .pid = @intCast(pid) };
    _ = EnumWindows(handleCb, @bitCast(@intFromPtr(&ctx)));
    return ctx.found;
}

const ExternalCtx = struct {
    pid: W.DWORD,
    min_side: i32,
    found: ?W.HWND = null,
};

fn externalCb(hwnd: W.HWND, lparam: W.LPARAM) callconv(.winapi) BOOL {
    const ctx: *ExternalCtx = @ptrFromInt(@as(usize, @bitCast(lparam)));
    var wpid: W.DWORD = 0;
    _ = GetWindowThreadProcessId(hwnd, &wpid);
    if (wpid != ctx.pid) return 1;
    if (IsWindowVisible(hwnd) == 0) return 1;
    var buf: [64]u16 = undefined;
    if (!std.mem.eql(u16, classOf(hwnd, &buf), external_class)) return 1;
    var r: RECT = std.mem.zeroes(RECT);
    if (GetWindowRect(hwnd, &r) == 0) return 1;
    // The cmdline and message surfaces are external windows too; a size floor
    // keeps those thin strips from being mistaken for an editor window.
    if (r.right - r.left < ctx.min_side or r.bottom - r.top < ctx.min_side) return 1;
    ctx.found = hwnd;
    return 0; // stop enumeration
}

/// HWND of a visible external grid window (class "ZonvieExternalWin") at
/// least `min_side` pixels on both axes, or null.
pub fn externalWindowHandleForPid(pid: i32, min_side: i32) ?W.HWND {
    var ctx = ExternalCtx{ .pid = @intCast(pid), .min_side = min_side };
    _ = EnumWindows(externalCb, @bitCast(@intFromPtr(&ctx)));
    return ctx.found;
}

/// Centre of `hwnd`'s CLIENT area in screen pixels — where a synthesized
/// mouse message has to be addressed, since the frame and any title bar are
/// not part of the grid.
pub fn clientCenterScreen(hwnd: W.HWND) ?struct { x: i32, y: i32 } {
    var r: RECT = std.mem.zeroes(RECT);
    if (GetClientRect(hwnd, &r) == 0) return null;
    var pt = POINT{ .x = @divTrunc(r.right - r.left, 2), .y = @divTrunc(r.bottom - r.top, 2) };
    if (ClientToScreen(hwnd, &pt) == 0) return null;
    return .{ .x = pt.x, .y = pt.y };
}

const WM_MOUSEWHEEL: W.UINT = 0x020A;
const WHEEL_DELTA: i32 = 120;

/// Synthesize `notches` physical wheel notches at screen point (x_px, y_px).
/// Positive notches scroll up, negative scroll down (Win32 convention).
/// Posts WM_MOUSEWHEEL to the main window so the frontend's real wheel
/// handler runs — this exercises the input path the GUI normally drives.
pub fn sendWheel(pid: i32, notches: i32, x_px: i32, y_px: i32) bool {
    const hwnd = mainWindowHandleForPid(pid) orelse return false;
    return sendWheelToWindow(hwnd, notches, x_px, y_px);
}

/// The same notch, addressed to one window. Posting straight to the HWND is
/// how a scroll on a window that is not frontmost is exercised: the message
/// reaches the window proc without depending on z-order.
pub fn sendWheelToWindow(hwnd: W.HWND, notches: i32, x_px: i32, y_px: i32) bool {
    _ = SetForegroundWindow(hwnd);
    const delta: i32 = notches * WHEEL_DELTA;
    // wParam: high word = wheel delta (signed), low word = key state (0).
    const wparam: WPARAM = @as(u32, @bitCast(delta)) << 16;
    // lParam: low word = x, high word = y (screen coordinates).
    const lo: u32 = @as(u32, @bitCast(x_px)) & 0xFFFF;
    const hi: u32 = @as(u32, @bitCast(y_px)) & 0xFFFF;
    const lparam: W.LPARAM = @bitCast(@as(usize, (hi << 16) | lo));
    return PostMessageW(hwnd, WM_MOUSEWHEEL, wparam, lparam) != 0;
}

const DumpCtx = struct { pid: W.DWORD };

fn dumpCb(hwnd: W.HWND, lparam: W.LPARAM) callconv(.winapi) BOOL {
    const ctx: *DumpCtx = @ptrFromInt(@as(usize, @bitCast(lparam)));
    var wpid: W.DWORD = 0;
    _ = GetWindowThreadProcessId(hwnd, &wpid);
    if (wpid != ctx.pid) return 1;
    if (IsWindowVisible(hwnd) == 0) return 1;
    var buf: [64]u16 = undefined;
    const name16 = classOf(hwnd, &buf);
    var name8: [64]u8 = undefined;
    const n8 = std.unicode.utf16LeToUtf8(&name8, name16) catch 0;
    var r: RECT = std.mem.zeroes(RECT);
    _ = GetWindowRect(hwnd, &r);
    std.debug.print(
        "[gui]   window: class={s} x={d} y={d} w={d} h={d}\n",
        .{ name8[0..n8], r.left, r.top, r.right - r.left, r.bottom - r.top },
    );
    return 1;
}

/// Debug helper: print class and bounds of every visible top-level window
/// owned by `pid`. Used by waitWindowCount on failure.
pub fn dumpWindowsForPid(pid: i32) void {
    var ctx = DumpCtx{ .pid = @intCast(pid) };
    _ = EnumWindows(dumpCb, @bitCast(@intFromPtr(&ctx)));
}

const LOGFONTW = extern struct {
    lfHeight: i32 = 0,
    lfWidth: i32 = 0,
    lfEscapement: i32 = 0,
    lfOrientation: i32 = 0,
    lfWeight: i32 = 0,
    lfItalic: u8 = 0,
    lfUnderline: u8 = 0,
    lfStrikeOut: u8 = 0,
    lfCharSet: u8 = 1, // DEFAULT_CHARSET: every charset
    lfOutPrecision: u8 = 0,
    lfClipPrecision: u8 = 0,
    lfQuality: u8 = 0,
    lfPitchAndFamily: u8 = 0,
    lfFaceName: [32]u16 = [_]u16{0} ** 32,
};
extern "user32" fn GetDC(hwnd: ?W.HWND) callconv(.winapi) ?*anyopaque;
extern "user32" fn ReleaseDC(hwnd: ?W.HWND, hdc: *anyopaque) callconv(.winapi) i32;
extern "gdi32" fn EnumFontFamiliesExW(
    hdc: *anyopaque,
    lf: *LOGFONTW,
    cb: *const fn (?*const anyopaque, ?*const anyopaque, W.DWORD, W.LPARAM) callconv(.winapi) i32,
    lparam: W.LPARAM,
    flags: W.DWORD,
) callconv(.winapi) i32;

fn fontFoundCb(_: ?*const anyopaque, _: ?*const anyopaque, _: W.DWORD, lparam: W.LPARAM) callconv(.winapi) i32 {
    const found: *bool = @ptrFromInt(@as(usize, @bitCast(lparam)));
    found.* = true;
    return 0;
}

/// Whether a font family named exactly `family` is installed.
pub fn fontInstalled(family: []const u8) bool {
    var lf = LOGFONTW{};
    const n = std.unicode.utf8ToUtf16Le(lf.lfFaceName[0 .. lf.lfFaceName.len - 1], family) catch return false;
    lf.lfFaceName[n] = 0;
    const hdc = GetDC(null) orelse return false;
    defer _ = ReleaseDC(null, hdc);
    var found = false;
    _ = EnumFontFamiliesExW(hdc, &lf, fontFoundCb, @bitCast(@intFromPtr(&found)), 0);
    return found;
}
