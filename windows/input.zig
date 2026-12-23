const std = @import("std");
const app_mod = @import("app.zig");
const App = app_mod.App;
const c = app_mod.c;
const applog = app_mod.applog;
const core = @import("zonvie_core");
const dwrite_d2d = app_mod.dwrite_d2d;
const render_helpers = @import("render_pipeline_helpers.zig");
const callbacks = @import("callbacks.zig");
const external_windows = @import("ui/external_windows.zig");
const sidebar_caption = @import("ui/sidebar_caption.zig");

/// The external window that shows the cursor's grid, and where that grid
/// sits inside it: zero for the window's own root, the layer's origin for a
/// float it hosts. Null when the main window shows the grid. The IME
/// candidate and the preedit overlay both place against this; they looked the
/// grid up by exact id, so a hosted float fell through to main-window
/// coordinates. Caller holds `app.mu`.
const ImeExternalSurface = struct { hwnd: c.HWND, root_grid_id: i64, x_px: c.LONG, y_px: c.LONG };

/// Where core content starts inside a decorated external surface: the
/// cmdline's icon strip and padding, a message window's padding, a normal
/// window's editor card. The IME wrote
/// the cmdline's out by hand, twice, and gave a message window none.
fn imeDecoratedOrigin(app: *App, surface: ?ImeExternalSurface) [2]c.LONG {
    const s = surface orelse return .{ 0, 0 };
    const o = external_windows.decoratedContentOriginPx(app, external_windows.classifyExternalSurface(s.root_grid_id));
    return .{ @intFromFloat(o.x), @intFromFloat(o.y) };
}

fn imeExternalSurfaceLocked(app: *App, grid_id: i64) ?ImeExternalSurface {
    const shown = callbacks.externalWindowShowingGridLocked(app, grid_id) orelse return null;
    const hwnd = shown.win.hwnd orelse return null;
    const origin = render_helpers.layerOriginPx(
        app_mod.SurfaceLayer,
        shown.win.surf.tbs.committed_layers.slice(),
        grid_id,
        shown.root_grid_id,
    );
    return .{ .hwnd = hwnd, .root_grid_id = shown.root_grid_id, .x_px = origin[0], .y_px = origin[1] };
}

// =========================================================================
// Keyboard constants and input helpers
// =========================================================================

pub const MOD_CTRL = core.MOD_CTRL;
pub const MOD_ALT = core.MOD_ALT;
pub const MOD_SHIFT = core.MOD_SHIFT;
pub const MOD_SUPER = core.MOD_SUPER;
// Windows has no "Command", leave it unused.

/// Non-blocking cursor position query with cache fallback (mirrors macOS's
/// getCursorPositionNonBlocking). The IME candidate-window paths used to
/// block on the core's grid lock on every WM_IME_STARTCOMPOSITION and every
/// WM_PAINT during composition. Returns the grid_id and fills out_row/
/// out_col on success (fresh or cached, at most one flush stale); -1 with
/// out_row/out_col = -1 if there is no cursor position available at all
/// (never queried successfully and no cache entry yet) -- callers must not
/// use the coordinates without a >= 0 check. Shared by the IME paths here
/// and the scrollbar update path (ui/scrollbar.zig).
/// out_stale, if non-null, is set to true when the result was served from
/// the cache (lock busy) rather than freshly read -- the IME call sites
/// below pass null since a stale IME position self-heals within a frame;
/// the scrollbar call site needs this to decide whether to retry instead of
/// silently dropping a one-shot scrollbar-update message.
pub fn getCursorPositionNonBlocking(app: *App, corep: *app_mod.zonvie_core, out_row: *i32, out_col: *i32, out_stale: ?*bool) i64 {
    const result = app_mod.zonvie_core_try_get_cursor_position(corep, out_row, out_col);
    if (result != -2) {
        app.cursor_pos_cache = .{ .grid_id = result, .row = out_row.*, .col = out_col.* };
        if (out_stale) |s| s.* = false;
        return result;
    }
    // Lock busy -- serve the cached value.
    out_row.* = app.cursor_pos_cache.row;
    out_col.* = app.cursor_pos_cache.col;
    if (out_stale) |s| s.* = true;
    return app.cursor_pos_cache.grid_id;
}

pub fn keyIsDown(vk: c_int) bool {
    // GetKeyState returns SHORT. High-order bit set => key down.
    return c.GetKeyState(vk) < 0;
}

pub fn queryMods() u32 {
    var m: u32 = 0;
    if (keyIsDown(c.VK_CONTROL)) m |= MOD_CTRL;
    if (keyIsDown(c.VK_MENU)) m |= MOD_ALT; // Alt
    if (keyIsDown(c.VK_SHIFT)) m |= MOD_SHIFT;
    return m;
}

pub const KEYCODE_WINVK_FLAG: u32 = 0x10000;

pub fn sendKeyEventToCore(
    app: *App,
    keycode: u32,
    mods: u32,
    chars_utf8: ?[]const u8,
    ign_utf8: ?[]const u8,
) void {
    if (app.corep == null) return;

    const cptr: ?[*]const u8 = if (chars_utf8) |s| s.ptr else null;
    const clen: i32 = if (chars_utf8) |s| @intCast(s.len) else 0;

    const iptr: ?[*]const u8 = if (ign_utf8) |s| s.ptr else null;
    const ilen: i32 = if (ign_utf8) |s| @intCast(s.len) else 0;

    app_mod.zonvie_core_send_key_event(app.corep, keycode, mods, cptr, clen, iptr, ilen);
}

/// The `:` <-> `;` swap (config input.swap_colon_semicolon) for one typed
/// character. Paste arrives through the clipboard path and is unaffected.
pub fn swapColonSemicolon(ch: u16, enabled: bool) u16 {
    if (!enabled) return ch;
    return switch (ch) {
        0x3A => 0x3B,
        0x3B => 0x3A,
        else => ch,
    };
}

test "AltGr composing a printable character is text, other Ctrl+Alt combos are keys" {
    try std.testing.expect(isAltGrText(MOD_CTRL | MOD_ALT, "@", false));
    try std.testing.expect(isAltGrText(MOD_CTRL | MOD_ALT | MOD_SHIFT, "{", false));
    // Nothing composed (US layout Ctrl+Alt+q) or a control character: a key.
    try std.testing.expect(!isAltGrText(MOD_CTRL | MOD_ALT, null, false));
    try std.testing.expect(!isAltGrText(MOD_CTRL | MOD_ALT, "\x11", false));
    // Ctrl or Alt alone is never AltGr.
    try std.testing.expect(!isAltGrText(MOD_CTRL, "q", false));
    try std.testing.expect(!isAltGrText(MOD_ALT, "q", false));
}

test "an AltGr dead key is left to WM_DEADCHAR, not sent as <C-M-x>" {
    try std.testing.expect(isAltGrText(MOD_CTRL | MOD_ALT, null, true));
    // Alt alone with a dead key is still a key.
    try std.testing.expect(!isAltGrText(MOD_ALT, null, true));
}

test "colon and semicolon swap only when enabled" {
    try std.testing.expectEqual(@as(u16, ';'), swapColonSemicolon(':', true));
    try std.testing.expectEqual(@as(u16, ':'), swapColonSemicolon(';', true));
    try std.testing.expectEqual(@as(u16, 'a'), swapColonSemicolon('a', true));
    try std.testing.expectEqual(@as(u16, ':'), swapColonSemicolon(':', false));
}

/// WM_KEYDOWN / WM_SYSKEYDOWN for any surface, main or external. True when
/// the key was consumed; false leaves it to WM_CHAR (plain text, Shift-only,
/// IME). The two WndProcs carried copies of this body.
pub fn handleKeyDownMessage(app: *App, wParam: c.WPARAM, lParam: c.LPARAM) bool {
    const vk: u32 = @intCast(wParam);
    const mods = queryMods();
    // Passed as 0x10000|VK so the core can tell a Windows keycode apart.
    const keycode: u32 = KEYCODE_WINVK_FLAG | vk;
    const scancode: u32 = @intCast((@as(u32, @intCast(lParam)) >> 16) & 0xFF);

    app.mu.lockUncancelable(core.clock.io());
    const ime_composing = app.ime_composing;
    app.mu.unlock(core.clock.io());

    // Special keys always go through send_key_event, except Enter and
    // Backspace while IME composes: the committed text comes via WM_IME_CHAR
    // and the key via WM_CHAR after WM_IME_ENDCOMPOSITION, so sending it here
    // too would input it twice.
    if (isSpecialVk(vk)) {
        if (!(ime_composing and (vk == c.VK_RETURN or vk == c.VK_BACK))) {
            sendKeyEventToCore(app, keycode, mods, null, null);
        }
        return true;
    }

    if (isAltNumpadDigit(mods, vk)) return false;

    // Ctrl/Alt combos go through send_key_event with the characters the core
    // needs to decide <C-x> and the like.
    if ((mods & (MOD_CTRL | MOD_ALT)) != 0) {
        var tmp_chars: [16]u16 = undefined;
        var tmp_ign: [16]u16 = undefined;
        var out_chars: [8]u8 = undefined;
        var out_ign: [8]u8 = undefined;
        const pair = toUnicodePairUtf8(vk, scancode, &tmp_chars, &tmp_ign, &out_chars, &out_ign);
        // AltGr arrives as Left Ctrl + Right Alt, and Windows composes text
        // for Ctrl+Alt the same way. A key that composes a printable
        // character under it (German AltGr+Q is `@`) is typed text, left to
        // WM_CHAR; it used to be sent as <C-M-q>, and `@ { [ ] } \ | ~` could
        // not be typed on those layouts.
        if (isAltGrText(mods, pair.chars, pair.dead)) return false;
        sendKeyEventToCore(app, keycode, mods, pair.chars, pair.ign);
        return true;
    }
    return false;
}

/// Alt+numpad digits type an Alt code: the system delivers the character as
/// WM_CHAR when Alt is released, so the digits are not <M-0>..<M-9>.
fn isAltNumpadDigit(mods: u32, vk: u32) bool {
    return mods == MOD_ALT and vk >= c.VK_NUMPAD0 and vk <= c.VK_NUMPAD9;
}

test "isAltNumpadDigit leaves Alt codes to the system" {
    try std.testing.expect(isAltNumpadDigit(MOD_ALT, c.VK_NUMPAD0));
    try std.testing.expect(isAltNumpadDigit(MOD_ALT, c.VK_NUMPAD9));
    try std.testing.expect(!isAltNumpadDigit(MOD_ALT | MOD_CTRL, c.VK_NUMPAD1));
    try std.testing.expect(!isAltNumpadDigit(0, c.VK_NUMPAD1));
    try std.testing.expect(!isAltNumpadDigit(MOD_ALT, '1'));
}

/// Ctrl and Alt both held (AltGr) and the key composed a printable character,
/// or is a dead key (Czech AltGr+2, a caron) whose accent WM_DEADCHAR/WM_CHAR
/// composes with the next key.
fn isAltGrText(mods: u32, chars: ?[]const u8, dead: bool) bool {
    if ((mods & MOD_CTRL) == 0 or (mods & MOD_ALT) == 0) return false;
    if (dead) return true;
    const text = chars orelse return false;
    return text.len != 0 and text[0] >= 0x20 and text[0] != 0x7F;
}

/// The modifiers a WM_CHAR is sent with, or null when WM_KEYDOWN already sent
/// the combo: with Ctrl or Alt down WM_CHAR is usually a control character.
/// AltGr text (Ctrl+Alt, printable; see isAltGrText) is sent without Ctrl and
/// Alt, which composed it: with them the core built `<C-M-@>` from AltGr+Q.
fn charMessageMods(mods: u32, ch: usize) ?u32 {
    if ((mods & (MOD_CTRL | MOD_ALT)) == 0) return mods;
    const both = (mods & MOD_CTRL) != 0 and (mods & MOD_ALT) != 0;
    if (!both or ch < 0x20 or ch == 0x7F) return null;
    return mods & ~@as(u32, MOD_CTRL | MOD_ALT);
}

test "AltGr text reaches the core without the Ctrl and Alt that composed it" {
    try std.testing.expectEqual(@as(?u32, 0), charMessageMods(MOD_CTRL | MOD_ALT, '@'));
    try std.testing.expectEqual(@as(?u32, MOD_SHIFT), charMessageMods(MOD_CTRL | MOD_ALT | MOD_SHIFT, '{'));
    try std.testing.expectEqual(@as(?u32, MOD_SHIFT), charMessageMods(MOD_SHIFT, 'A'));
    // Ctrl or Alt alone, or a control character: WM_KEYDOWN sent it.
    try std.testing.expectEqual(@as(?u32, null), charMessageMods(MOD_CTRL, 'q'));
    try std.testing.expectEqual(@as(?u32, null), charMessageMods(MOD_ALT, 'q'));
    try std.testing.expectEqual(@as(?u32, null), charMessageMods(MOD_CTRL | MOD_ALT, 0x11));
}

/// WM_CHAR / WM_SYSCHAR for any surface, main or external. The two WndProcs
/// carried copies of this body and one had lost the colon/semicolon swap.
pub fn handleCharMessage(app: *App, wParam: c.WPARAM) void {
    const mods = charMessageMods(queryMods(), wParam) orelse return;

    const ch0 = swapColonSemicolon(@as(u16, @intCast(wParam)), app.config.input.swap_colon_semicolon);

    // Enter, Backspace, Tab and Escape are sent by WM_KEYDOWN as special keys.
    if (ch0 == 0x08 or ch0 == 0x09 or ch0 == 0x0D or ch0 == 0x1B) {
        app.pending_high_surrogate_char = 0;
        return;
    }

    // Non-BMP characters (e.g. emoji) arrive as two WM_CHARs: high surrogate
    // first, then low. Buffer the high one and combine it with the next.
    var out: [8]u8 = undefined;
    var s: ?[]const u8 = null;
    if (ch0 >= 0xD800 and ch0 <= 0xDBFF) {
        app.pending_high_surrogate_char = ch0;
        return;
    } else if (ch0 >= 0xDC00 and ch0 <= 0xDFFF) {
        const hi = app.pending_high_surrogate_char;
        app.pending_high_surrogate_char = 0;
        if (hi == 0) return; // stray low surrogate
        s = utf16UnitsToUtf8(&out, hi, ch0);
    } else {
        app.pending_high_surrogate_char = 0;
        s = utf16UnitsToUtf8(&out, ch0, null);
    }

    const text = s orelse return;
    // keycode=0 means "text input" (the core takes the chars path).
    sendKeyEventToCore(app, 0, mods, text, text);
}

/// Convert a UTF-16 (1 or 2 units) sequence to UTF-8 in a small stack buffer.
pub fn utf16UnitsToUtf8(tmp: *[8]u8, unit0: u16, unit1_opt: ?u16) ?[]const u8 {
    // Handle surrogate pair if present.
    if (unit0 >= 0xD800 and unit0 <= 0xDBFF) {
        const unit1 = unit1_opt orelse return null;
        if (unit1 < 0xDC00 or unit1 > 0xDFFF) return null;

        const hi: u32 = @as(u32, unit0) - 0xD800;
        const lo: u32 = @as(u32, unit1) - 0xDC00;
        const cp: u32 = 0x10000 + ((hi << 10) | lo);

        const n = std.unicode.utf8Encode(@as(u21, @intCast(cp)), tmp) catch return null;
        return tmp[0..n];
    }

    // Single unit (non-surrogate)
    if (unit0 >= 0xDC00 and unit0 <= 0xDFFF) return null;

    const n = std.unicode.utf8Encode(@as(u21, @intCast(unit0)), tmp) catch return null;
    return tmp[0..n];
}

/// Best-effort: use ToUnicodeEx to get chars and charsIgnoringModifiers for a VK.
/// - chars: using current keyboard state
/// - ign:   using state with Ctrl/Alt/Shift cleared (base letter for <C-x> etc)
/// - dead:  the key is a dead key under the current state
pub fn toUnicodePairUtf8(
    vk: u32,
    scancode: u32,
    tmp_chars: *[16]u16,
    tmp_ign: *[16]u16,
    out_chars_utf8: *[8]u8,
    out_ign_utf8: *[8]u8,
) struct { chars: ?[]const u8, ign: ?[]const u8, dead: bool } {
    var state: [256]u8 = undefined;
    _ = c.GetKeyboardState(&state);

    // Flag bit 2 (Windows 10 1607+) leaves the kernel's dead-key buffer
    // alone: these are lookups, and consuming a pending accent here broke
    // the composition TranslateMessage had set up.
    const no_state_change: c.UINT = 0x4;

    // Current chars
    const hkl = c.GetKeyboardLayout(0);
    const n1 = c.ToUnicodeEx(
        @intCast(vk),
        @intCast(scancode),
        &state,
        @ptrCast(tmp_chars.ptr),
        @intCast(tmp_chars.len),
        no_state_change,
        hkl,
    );

    var chars: ?[]const u8 = null;
    if (n1 == 1) {
        chars = utf16UnitsToUtf8(out_chars_utf8, tmp_chars[0], null);
    } else if (n1 == 2) {
        chars = utf16UnitsToUtf8(out_chars_utf8, tmp_chars[0], tmp_chars[1]);
    } else {
        // n1==0: no character; n1<0: dead key (ignore here)
        chars = null;
    }

    // Ignoring modifiers: clear Ctrl/Alt/Shift
    var ign_state = state;
    ign_state[c.VK_CONTROL] = 0;
    ign_state[c.VK_MENU] = 0;
    ign_state[c.VK_SHIFT] = 0;

    const n2 = c.ToUnicodeEx(
        @intCast(vk),
        @intCast(scancode),
        &ign_state,
        @ptrCast(tmp_ign.ptr),
        @intCast(tmp_ign.len),
        no_state_change,
        hkl,
    );

    var ign: ?[]const u8 = null;
    if (n2 == 1) {
        ign = utf16UnitsToUtf8(out_ign_utf8, tmp_ign[0], null);
    } else if (n2 == 2) {
        ign = utf16UnitsToUtf8(out_ign_utf8, tmp_ign[0], tmp_ign[1]);
    } else {
        ign = null;
    }

    return .{ .chars = chars, .ign = ign, .dead = n1 < 0 };
}

/// A key the core names (<Left>, <CR>, <F1>, ...): sent to the core as a key
/// rather than left to WM_CHAR. The core's table, shared with macOS.
pub fn isSpecialVk(vk: u32) bool {
    return core.zonvie_core_key_is_special(KEYCODE_WINVK_FLAG | vk);
}

// =========================================================================
// Mouse Input
// =========================================================================

/// Build a NUL-terminated mouse modifier string ('S'/'C'/'A'/'D') from a
/// mouse message's wParam MK_* flags plus GetKeyState for Alt/Win.
/// The returned buffer is zero-padded, so &result casts to [*:0]const u8.
/// Client-pixel (x, y) to a grid cell. The main window's content is offset by
/// its chrome -- a left sidebar tabline shifts X, a titlebar tabline shifts Y
/// -- and external windows carry neither, which is what is_main_window
/// selects.
///
/// That guard is the whole reason this is one function. The five copies in
/// window.zig's mouse arms omitted it and were correct only because they sit
/// inside the main window's procedure; the copy here needed it because
/// handleMouseWheel runs for both window kinds. Sharing the version without
/// the guard would have made every external-window wheel event land on the
/// wrong cell.
///
/// cell_w and row_h are parameters rather than reads of app: every caller
/// already has them in hand from the same locked read as the other metrics.
pub const CellPos = struct { row: i32, col: i32 };

/// The cell a layer-local pixel names in `grid_id`, by the core's rule, with
/// the grid's size from the committed layers and the sub-row ease this frame
/// drew it with. `gf` null = the global font, `cell_w` x `row_h`. Call
/// outside app.mu (UI thread: the ease is UI-thread state).
pub fn gridCellAt(app: *App, grid_id: i64, gf: ?app_mod.GridFontPx, x: i32, y: i32, cell_w: u32, row_h: u32, rule: CellRule) CellPos {
    // Grid 1 under split islands is off its lattice: the map names its cell.
    if (grid_id == 1 and sidebar_caption.splitIslands(app)) {
        app.mu.lockUncancelable(core.clock.io());
        defer app.mu.unlock(core.clock.io());
        if (splitMapFor(app, grid_id)) |m| return rootCellAt(m, x, y, cell_w, row_h, rule);
    }
    const grids: []const app_mod.GridInfo = if (app.corep) |cp| app.getVisibleGridsCached(cp) else &.{};
    var margin_top: i32 = 0;
    var margin_bottom: i32 = 0;
    for (grids) |g| {
        if (g.grid_id != grid_id) continue;
        margin_top = g.margin_top;
        margin_bottom = g.margin_bottom;
        break;
    }
    app.mu.lockUncancelable(core.clock.io());
    const size = committedGridSizeLocked(app, grid_id);
    const ease_px = drawnEaseOffsetPxLocked(app, grid_id);
    app.mu.unlock(core.clock.io());
    const rows: i32 = if (size) |s| @intCast(s.rows) else 0;
    const cols: i32 = if (size) |s| @intCast(s.cols) else 0;
    const cw: u32 = if (gf) |f| f.cell_w_px else cell_w;
    const ch: u32 = if (gf) |f| f.cell_h_px else row_h;
    // A grid on the global font fills its layer exactly.
    const ext_w: u32 = if (gf) |f| f.extent_w_px else cw * @as(u32, @intCast(cols));
    const ext_h: u32 = if (gf) |f| f.extent_h_px else ch * @as(u32, @intCast(rows));
    var row: i32 = 0;
    var col: i32 = 0;
    core.zonvie_core_pointer_cell_in_grid(@floatFromInt(x), @floatFromInt(y), ease_px, cw, ch, ext_w, ext_h, rows, cols, margin_top, margin_bottom, &row, &col);
    return .{ .row = row, .col = col };
}

/// The offset the last paint drew `grid_id`'s scrolling band at: a layer's
/// GridEase on whichever surface draws it, or an external root's own.
/// `app.mu` held, UI thread.
fn drawnEaseOffsetPxLocked(app: *App, grid_id: i64) f32 {
    if (app.surf.paint.layerState(grid_id)) |s| return if (s.ease.easing) s.ease.offset_px else 0;
    var it = app.external_windows.valueIterator();
    while (it.next()) |ext| {
        if (ext.*.surf.paint.layerState(grid_id)) |s| return if (s.ease.easing) s.ease.offset_px else 0;
    }
    if (app.external_windows.get(grid_id)) |w| {
        return if (w.surf.paint.root_ease.easing) w.surf.paint.root_ease.offset_px else 0;
    }
    return 0;
}

/// The rows/cols of `grid_id` in the committed layer lists the hit test reads
/// (main surface, then external windows), else an external window's own
/// surface size. `app.mu` held.
fn committedGridSizeLocked(app: *App, grid_id: i64) ?struct { rows: u32, cols: u32 } {
    for (app.surf.tbs.committed_layers.slice()) |l| {
        if (l.grid_id == grid_id) return .{ .rows = l.rows, .cols = l.cols };
    }
    var it = app.external_windows.valueIterator();
    while (it.next()) |ext| {
        for (ext.*.surf.tbs.committed_layers.slice()) |l| {
            if (l.grid_id == grid_id) return .{ .rows = l.rows, .cols = l.cols };
        }
    }
    if (app.external_windows.get(grid_id)) |w| return .{ .rows = w.surf.surface.rows, .cols = w.surf.surface.cols };
    return null;
}

/// Offset from a window's client origin to its SURFACE origin -- the root
/// grid's cell (0,0): past the main window's chrome, or a normal external
/// window's editor card (external_windows.normalCardPx). `is_main_window`
/// false means a normal external surface; a decorated one places its content
/// through external_windows.decoratedContentOriginPx instead.
///
/// A hit test has to reach surface space
/// BEFORE comparing against `zonvie_layer.x_px`, which is surface-local
/// (include/zonvie_core.h), and must not then pay the offset a second time on
/// the way to the core.
pub fn surfaceOriginPx(app: *App, is_main_window: bool) render_helpers.SurfaceOrigin {
    if (!is_main_window) {
        const card = external_windows.normalCardPx(app, .normal) orelse return .{};
        return .{ .x = card.grid.left, .y = card.grid.top };
    }
    // Inside an editor card the grid starts past its margin and padding,
    // whichever side the sidebar is on.
    if (is_main_window and sidebar_caption.editorCard(app) != null) {
        const insets = sidebar_caption.gridInsetsPx(app);
        return .{ .x = insets.left, .y = insets.top };
    }
    return render_helpers.surfaceOriginPx(.{
        .is_main_window = is_main_window,
        .ext_tabline_enabled = app.ext_tabline_enabled,
        .style_is_sidebar = app.tabline_style == .sidebar,
        .style_is_titlebar = app.tabline_style == .titlebar,
        .sidebar_on_right = app.sidebar_position_right,
        .sidebar_width_px = sidebar_caption.gridInsetsPx(app).left,
        .tab_bar_height_px = @as(i32, sidebar_caption.bandPx(app)),
        .title_band = sidebar_caption.titleBand(app),
    });
}

/// Whether a MAIN-window client point is on the chrome -- a titlebar tabline or
/// a sidebar -- rather than the grid. The origin rule is `surfaceOriginPx`'s; a
/// sidebar on the right takes no leading columns, so it is tested at the edge.
pub fn pointInMainChrome(app: *App, hwnd: c.HWND, px: i32, py: i32) bool {
    if (!app.ext_tabline_enabled) return false;
    const origin = surfaceOriginPx(app, true);
    if (px < origin.x or py < origin.y) return true;
    const card = sidebar_caption.editorCard(app) != null;
    if (card or (app.tabline_style == .sidebar and app.sidebar_position_right)) {
        var client: c.RECT = undefined;
        if (c.GetClientRect(hwnd, &client) == 0) return false;
        const insets = sidebar_caption.gridInsetsPx(app);
        if (card and py >= client.bottom - insets.bottom) return true;
        return px >= client.right - insets.right;
    }
    return false;
}

/// Resolve a MAIN-window client point to the grid the pointer is actually over,
/// the way ExternalWndProc resolves its own. Takes app.mu,
/// which is what the committed layer list is protected by.
pub fn resolveMainWindowTarget(app: *App, x: i32, y: i32) MouseTarget {
    return resolveSurfaceTarget(app, &app.surf.tbs, 1, true, x, y);
}

/// resolveMainWindowTarget for any surface: `tbs` and `root_grid_id` name the
/// surface, and `is_main_window` picks its origin (surfaceOriginPx).
pub fn resolveSurfaceTarget(app: *App, tbs: *app_mod.TripleBufferedSurface, root_grid_id: i64, is_main_window: bool, x: i32, y: i32) MouseTarget {
    const grids: []const app_mod.GridInfo = if (app.corep) |cp| app.getVisibleGridsCached(cp) else &.{};
    app.mu.lockUncancelable(core.clock.io());
    defer app.mu.unlock(core.clock.io());
    const origin = surfaceOriginPx(app, is_main_window);
    return resolveMouseTarget(
        tbs.committed_layers.slice(),
        grids,
        root_grid_id,
        x - origin.x,
        y - origin.y,
        app.cell_w_px,
        app.rowHeightPx(),
        if (is_main_window) splitStateFor(app, root_grid_id) else null,
    );
}

/// The drag/release counterpart: pin to the grid the press chose rather than
/// hit-testing again, so a selection dragged out of a float does not retarget
/// the moment the pointer leaves it.
pub fn rebaseMainWindowTarget(app: *App, grid_id: i64, x: i32, y: i32) MouseTarget {
    return rebaseSurfaceTarget(app, &app.surf.tbs, 1, true, grid_id, x, y);
}

pub fn rebaseSurfaceTarget(app: *App, tbs: *app_mod.TripleBufferedSurface, root_grid_id: i64, is_main_window: bool, grid_id: i64, x: i32, y: i32) MouseTarget {
    app.mu.lockUncancelable(core.clock.io());
    defer app.mu.unlock(core.clock.io());
    const origin = surfaceOriginPx(app, is_main_window);
    const split = if (is_main_window) splitStateFor(app, root_grid_id) else null;
    return rebaseInCard(tbs.committed_layers.slice(), split, .drag, root_grid_id, grid_id, x - origin.x, y - origin.y);
}

/// `allow_negative` keeps a position above or left of the grid as a negative
/// cell instead of clamping it to 0. A drag needs that: Neovim scrolls the
/// window while the pointer is held past its edge, and row 0 reads as "at the
/// first line", which stops the scroll. Everything else clamps, because a
/// press cannot land outside the grid it was captured in.
fn cellAt(content_x: i32, content_y: i32, cell_w: u32, row_h: u32, allow_negative: bool) CellPos {
    return .{
        .col = axisCell(content_x, cell_w, allow_negative),
        .row = axisCell(content_y, row_h, allow_negative),
    };
}

fn axisCell(px: i32, size_px: u32, allow_negative: bool) i32 {
    if (size_px == 0) return 0;
    const size: i32 = @intCast(size_px);
    // Floor, not trunc: -1px is the row above, not row 0.
    return if (allow_negative) @divFloor(px, size) else @divTrunc(@max(0, px), size);
}

/// Clear the shared IME composition state. `end` additionally lowers
/// ime_composing and ime_extmark_active; WM_IME_STARTCOMPOSITION raises
/// ime_composing instead.
pub fn resetImeComposition(app: *App, end: bool) void {
    app.mu.lockUncancelable(core.clock.io());
    app.ime_composing = !end;
    app.ime_composition_str.clearRetainingCapacity();
    app.ime_composition_utf8.clearRetainingCapacity();
    app.ime_clause_info.clearRetainingCapacity();
    app.ime_cursor_pos = 0;
    app.ime_target_start = 0;
    app.ime_target_end = 0;
    if (end) app.ime_extmark_active = false;
    app.mu.unlock(core.clock.io());
}

/// Whether the shared WM_IME_COMPOSITION body ran to completion. Both window
/// procedures pass the message on to DefWindowProc either way, so a
/// GCS_RESULTSTR it carries is still committed after an allocation failure.
pub const ImeCompositionOutcome = enum { done, alloc_failed };

/// The whole WM_IME_COMPOSITION body: read the composition string, clause
/// info, cursor position and target clause out of the input context, then
/// publish the preedit through the core's inline-extmark path or the overlay.
///
/// Everything here sits inside the ImmGetContext guard. The external-window
/// copy this replaces ran its preedit half OUTSIDE that guard, so a
/// composition message arriving with no input context would republish
/// whatever stale text App still held and flip ime_extmark_active on it. Both
/// windows now behave as the main window did.
pub fn handleImeComposition(app: *App, hwnd: c.HWND, lParam: c.LPARAM) ImeCompositionOutcome {
    const himc = c.ImmGetContext(hwnd);
    if (himc == null) return .done;
    defer _ = c.ImmReleaseContext(hwnd, himc);

    // Get composition string
    if ((lParam & c.GCS_COMPSTR) != 0) {
        const byte_len = c.ImmGetCompositionStringW(himc, c.GCS_COMPSTR, null, 0);
        if (byte_len > 0) {
            const char_len: usize = @intCast(@divTrunc(byte_len, 2));
            app.mu.lockUncancelable(core.clock.io());
            app.ime_composition_str.resize(app.alloc, char_len) catch {
                app.mu.unlock(core.clock.io());
                return .alloc_failed;
            };
            _ = c.ImmGetCompositionStringW(himc, c.GCS_COMPSTR, app.ime_composition_str.items.ptr, @intCast(byte_len));
            // Convert to UTF-8 for display
            updateImeCompositionUtf8(app);
            if (applog.isEnabled()) applog.appLog("[IME] composition_str len={d}\n", .{app.ime_composition_str.items.len});
            app.mu.unlock(core.clock.io());
        } else {
            app.mu.lockUncancelable(core.clock.io());
            app.ime_composition_str.clearRetainingCapacity();
            app.ime_composition_utf8.clearRetainingCapacity();
            app.mu.unlock(core.clock.io());
        }
    }

    // Get clause info (for underline segments)
    if ((lParam & c.GCS_COMPCLAUSE) != 0) {
        const clause_byte_len = c.ImmGetCompositionStringW(himc, c.GCS_COMPCLAUSE, null, 0);
        if (clause_byte_len > 0) {
            const clause_count: usize = @intCast(@divTrunc(clause_byte_len, 4));
            app.mu.lockUncancelable(core.clock.io());
            app.ime_clause_info.resize(app.alloc, clause_count) catch {
                app.mu.unlock(core.clock.io());
                return .alloc_failed;
            };
            _ = c.ImmGetCompositionStringW(himc, c.GCS_COMPCLAUSE, app.ime_clause_info.items.ptr, @intCast(clause_byte_len));
            app.mu.unlock(core.clock.io());
        }
    }

    // Get cursor position in composition
    if ((lParam & c.GCS_CURSORPOS) != 0) {
        const cursor_pos = c.ImmGetCompositionStringW(himc, c.GCS_CURSORPOS, null, 0);
        app.mu.lockUncancelable(core.clock.io());
        app.ime_cursor_pos = @intCast(@max(0, cursor_pos));
        app.mu.unlock(core.clock.io());
    }

    // Get the target clause (the one being converted). Always read COMPATTR,
    // not just when the flag is set.
    {
        const attr_len = c.ImmGetCompositionStringW(himc, c.GCS_COMPATTR, null, 0);
        if (applog.isEnabled()) applog.appLog("[IME] GCS_COMPATTR attr_len={d} lparam_has_flag={d}\n", .{
            attr_len,
            @intFromBool((lParam & c.GCS_COMPATTR) != 0),
        });
        if (attr_len > 0) {
            var attr_buf: [256]u8 = undefined;
            const len: usize = @intCast(@min(@as(usize, @intCast(@max(0, attr_len))), 256));
            _ = c.ImmGetCompositionStringW(himc, c.GCS_COMPATTR, &attr_buf, @intCast(len));

            if (applog.isEnabled()) {
                applog.appLog("[IME] COMPATTR len={d} attrs=", .{len});
                for (0..len) |idx| {
                    applog.appLog("{x} ", .{attr_buf[idx]});
                }
                applog.appLog("\n", .{});
            }

            // ATTR_INPUT = 0x00, ATTR_TARGET_CONVERTED = 0x01,
            // ATTR_CONVERTED = 0x02, ATTR_TARGET_NOTCONVERTED = 0x03
            app.mu.lockUncancelable(core.clock.io());
            app.ime_target_start = 0;
            app.ime_target_end = 0;
            var found_start = false;
            var i: u32 = 0;
            while (i < len) : (i += 1) {
                const attr = attr_buf[i];
                if (attr == 0x01 or attr == 0x03) {
                    if (!found_start) {
                        app.ime_target_start = i;
                        found_start = true;
                    }
                    app.ime_target_end = i + 1;
                }
            }
            if (applog.isEnabled()) applog.appLog("[IME] target_start={d} target_end={d}\n", .{ app.ime_target_start, app.ime_target_end });
            app.mu.unlock(core.clock.io());
        }
    }

    // Display preedit: prefer the core's inline-extmark mode when it accepts
    // it (extmark mode + insert/replace); otherwise fall back to the overlay.
    var handled = false;
    if (app.corep) |corep| {
        app.mu.lockUncancelable(core.clock.io());
        // ime_composition_utf8 is mutated only on this (UI) thread, and the
        // core call below runs synchronously on it, so the backing buffer
        // stays valid after unlock -- pass the full string directly.
        const utf8_ptr = app.ime_composition_utf8.items.ptr;
        const utf8_len = app.ime_composition_utf8.items.len;
        // Map the target clause (UTF-16 unit indices) to UTF-8 byte offsets.
        const units = app.ime_composition_str.items;
        var ts: usize = 0;
        var te: usize = 0;
        if (app.ime_target_start < app.ime_target_end) {
            ts = utf16PrefixUtf8Len(units, app.ime_target_start);
            te = utf16PrefixUtf8Len(units, app.ime_target_end);
        }
        app.mu.unlock(core.clock.io());
        if (utf8_len == 0) {
            app_mod.zonvie_core_clear_preedit(corep);
            handled = true; // nothing to display
        } else {
            handled = app_mod.zonvie_core_set_preedit(corep, utf8_ptr, utf8_len, ts, te) != 0;
        }
    }
    app.mu.lockUncancelable(core.clock.io());
    app.ime_extmark_active = handled;
    app.mu.unlock(core.clock.io());
    if (handled) {
        hideImePreeditOverlay(app);
    } else {
        // Must run WITHOUT app.mu held: updateImePreeditOverlay acquires it.
        updateImePreeditOverlay(hwnd, app);
    }
    return .done;
}

/// The WM_IME_CHAR body. Non-BMP commits arrive as two consecutive messages
/// (high then low surrogate), so a lone high surrogate is buffered.
pub fn handleImeChar(app: *App, ch: u16) void {
    var out: [8]u8 = undefined;
    var s: ?[]const u8 = null;
    if (ch >= 0xD800 and ch <= 0xDBFF) {
        app.pending_high_surrogate_ime = ch;
        return;
    } else if (ch >= 0xDC00 and ch <= 0xDFFF) {
        const hi = app.pending_high_surrogate_ime;
        app.pending_high_surrogate_ime = 0;
        if (hi == 0) return;
        s = utf16UnitsToUtf8(&out, hi, ch);
    } else {
        app.pending_high_surrogate_ime = 0;
        s = utf16UnitsToUtf8(&out, ch, null);
    }
    const text = s orelse return;
    sendKeyEventToCore(app, 0, 0, text, text);
}

pub fn buildMouseModifiers(wParam: c.WPARAM) [5]u8 {
    var mods: u32 = 0;
    if ((wParam & c.MK_SHIFT) != 0) mods |= MOD_SHIFT;
    if ((wParam & c.MK_CONTROL) != 0) mods |= MOD_CTRL;
    if (keyIsDown(c.VK_MENU)) mods |= MOD_ALT;
    if (keyIsDown(c.VK_LWIN) or keyIsDown(c.VK_RWIN)) mods |= MOD_SUPER;
    var mod_buf: [5]u8 = undefined;
    _ = core.frontend_rules.mouseModifierString(&mod_buf, mods);
    return mod_buf;
}

/// Client-area mouse position out of an lParam. The two halves are SIGNED:
/// a drag that leaves the window reports negative coordinates, and reading
/// them as unsigned turns a few pixels above the top edge into ~65500.
pub fn mousePosFromLParam(lParam: c.LPARAM) struct { x: i32, y: i32 } {
    const packed_bits: usize = @bitCast(lParam);
    const x: i16 = @bitCast(@as(u16, @truncate(packed_bits)));
    const y: i16 = @bitCast(@as(u16, @truncate(packed_bits >> 16)));
    return .{ .x = @intCast(x), .y = @intCast(y) };
}

/// The name Neovim knows a held button by, from the code stored in
/// `App.press_claim.owner`. Null for "no button held", which is what tells a
/// move it is not a drag.
pub fn heldMouseButtonName(held: u8) ?[*:0]const u8 {
    return switch (held) {
        1 => "left",
        2 => "right",
        3 => "middle",
        4 => "x1",
        5 => "x2",
        else => null,
    };
}

/// Shared press/release/drag delivery for the main window and external
/// windows. Both resolve the cell the same way handleMouseWheel does: the
/// content offsets (titlebar tabline, left sidebar) belong to the main window
/// only, and an external window passes its own grid_id with window-local
/// coordinates, so the caller never has to know which convention it is in.
/// Which grid a surface-local point belongs to, and the point rebased into it.
pub const MouseTarget = struct { grid_id: i64, x: i32, y: i32 };

pub fn loadSystemCursor(id: usize) c.HCURSOR {
    // A USER handle is an opaque table entry, not a real pointer, so it need
    // not satisfy HCURSOR's 4-byte alignment; returning HCURSOR from the raw
    // signature avoids an @alignCast that trips the Debug alignment check.
    const RawLoadCursorFn = *const fn (?*anyopaque, usize) callconv(.winapi) c.HCURSOR;
    const load_fn: RawLoadCursorFn = @ptrCast(&c.LoadCursorW);
    return load_fn(null, id);
}

/// The composition edges and the committed character, for both window
/// procedures. `invalidate_on_edge` repaints `hwnd` when composition starts
/// and ends: an external cmdline hides its cursor while composing, and the
/// main window must not pay a full repaint for it. Null for any other message.
pub fn imeEdgeMessage(app_opt: ?*App, hwnd: c.HWND, msg: c.UINT, wParam: c.WPARAM, invalidate_on_edge: bool) ?c.LRESULT {
    switch (msg) {
        c.WM_IME_STARTCOMPOSITION => {
            if (applog.isEnabled()) applog.appLog("[IME] WM_IME_STARTCOMPOSITION hwnd={*}\n", .{hwnd});
            if (app_opt) |app| {
                resetImeComposition(app, false);
                // Position the IME candidate window at the cursor.
                positionImeCandidateWindow(hwnd, app);
                if (invalidate_on_edge) _ = c.InvalidateRect(hwnd, null, 0);
            }
            return 0;
        },
        c.WM_IME_ENDCOMPOSITION => {
            if (applog.isEnabled()) applog.appLog("[IME] WM_IME_ENDCOMPOSITION hwnd={*}\n", .{hwnd});
            if (app_opt) |app| {
                resetImeComposition(app, true);
                // Clear any inline preedit extmark and hide the overlay.
                if (app.corep) |corep| app_mod.zonvie_core_clear_preedit(corep);
                hideImePreeditOverlay(app);
                if (invalidate_on_edge) _ = c.InvalidateRect(hwnd, null, 0);
            }
            return 0;
        },
        c.WM_IME_CHAR => {
            // IME committed character - send to Neovim.
            const app = app_opt orelse return null;
            handleImeChar(app, @intCast(wParam));
            return 0;
        },
        else => return null,
    }
}

/// Ask for WM_MOUSELEAVE on `hwnd`; every window proc tracked it with the
/// same literal.
pub fn trackMouseLeave(hwnd: c.HWND) void {
    var tme: c.TRACKMOUSEEVENT = .{
        .cbSize = @sizeOf(c.TRACKMOUSEEVENT),
        .dwFlags = c.TME_LEAVE,
        .hwndTrack = hwnd,
        .dwHoverTime = 0,
    };
    _ = c.TrackMouseEvent(&tme);
}

/// Keep the caption drawn active under blur (DWM repaints an inactive frame
/// over the backdrop). Both window procedures answer WM_NCACTIVATE with it.
pub fn ncActivate(app: ?*App, hwnd: c.HWND, msg: c.UINT, wParam: c.WPARAM, lParam: c.LPARAM) c.LRESULT {
    if (app) |a| {
        if (a.config.window.blur) return c.DefWindowProcW(hwnd, msg, 1, lParam);
    }
    return c.DefWindowProcW(hwnd, msg, wParam, lParam);
}

/// The pointer's position in `hwnd`'s client space.
pub fn cursorClientPos(hwnd: c.HWND) struct { x: i32, y: i32 } {
    var pt: c.POINT = undefined;
    _ = c.GetCursorPos(&pt);
    _ = c.ScreenToClient(hwnd, &pt);
    return .{ .x = pt.x, .y = pt.y };
}

/// Show the hand when the cell a click at `target` would name holds a URL;
/// true when it did (the caller returns TRUE from WM_SETCURSOR). Both window
/// procedures ask it: only the main window had it. `null` is a point no click
/// reaches the editor from. A busy core answers from the last cell asked.
pub fn showUrlCursor(app: *App, target: ?MouseTarget) bool {
    const t = target orelse {
        app.cursor_is_hand = false;
        return false;
    };
    if (app.corep) |corep| {
        app.mu.lockUncancelable(core.clock.io());
        const gf = app.gridCellPx(t.grid_id);
        const cell_w = app.cell_w_px;
        const row_h = app.rowHeightPx();
        app.mu.unlock(core.clock.io());
        const cell = gridCellAt(app, t.grid_id, gf, t.x, t.y, cell_w, row_h, .hit);
        const col = cell.col;
        const row = cell.row;
        const result = core.zonvie_core_try_cell_has_url(corep, t.grid_id, row, col);
        if (result >= 0) {
            app.cursor_is_hand = (result == 1);
            app.url_cache_grid = t.grid_id;
            app.url_cache_row = row;
            app.url_cache_col = col;
        } else if (app.url_cache_grid != t.grid_id or app.url_cache_row != row or app.url_cache_col != col) {
            // Lock unavailable: the cached answer holds only for the same cell.
            app.cursor_is_hand = false;
        }
    }
    if (!app.cursor_is_hand) return false;
    _ = c.SetCursor(loadSystemCursor(32649)); // IDC_HAND
    return true;
}

/// The system cursor for a split islands divider (IDC_SIZEWE, IDC_SIZENS);
/// null for none, which leaves the pointer to the URL hand and the window
/// class's arrow. Pure.
pub fn dividerCursorId(divider: core.split_islands.Divider) ?usize {
    return switch (divider) {
        .none => null,
        .cols => 32644, // IDC_SIZEWE
        .rows => 32645, // IDC_SIZENS
    };
}

test "dividerCursorId: a separator column sizes west-east, a row north-south" {
    try std.testing.expectEqual(@as(?usize, null), dividerCursorId(.none));
    try std.testing.expectEqual(@as(?usize, 32644), dividerCursorId(.cols));
    try std.testing.expectEqual(@as(?usize, 32645), dividerCursorId(.rows));
}

/// What a press at a main-window point would address, for the pointer's
/// shape: the press's own target, and the divider its drag would move.
pub const MainHover = struct {
    target: MouseTarget,
    divider: core.split_islands.Divider,
};

/// The divider a press that resolved to `target` begins a drag of, by the
/// core's rule (include/zonvie_core.h, zonvie_split_drag_divider): the drag
/// pressEditorButton begins for a grid 1 target under split islands, none
/// for any other grid and on the lattice (`split` null). Pure.
pub fn splitDividerAt(split: ?*const app_mod.split_plan.State, target: MouseTarget) core.split_islands.Divider {
    const st = split orelse return .none;
    if (target.grid_id != 1) return .none;
    var drag: core.split_islands.Drag = .{};
    core.zonvie_split_map_drag_begin(&st.map, target.x, target.y, &drag);
    return core.split_islands.dragDivider(drag);
}

/// resolveMainWindowTarget for a resting pointer, with the divider under it,
/// from one read of the committed layers and split state: the same lock a
/// URL hover already took, and nothing more off split islands.
pub fn resolveMainWindowHover(app: *App, x: i32, y: i32) MainHover {
    const grids: []const app_mod.GridInfo = if (app.corep) |cp| app.getVisibleGridsCached(cp) else &.{};
    app.mu.lockUncancelable(core.clock.io());
    defer app.mu.unlock(core.clock.io());
    const origin = surfaceOriginPx(app, true);
    const split = splitStateFor(app, 1);
    const target = resolveMouseTarget(app.surf.tbs.committed_layers.slice(), grids, 1, x - origin.x, y - origin.y, app.cell_w_px, app.rowHeightPx(), split);
    return .{ .target = target, .divider = splitDividerAt(split, target) };
}

/// The divider the editor drag in progress moves: its press's, until the
/// release, wherever the pointer has gone. None with no press held on grid 1.
pub fn heldSplitDivider(app: *const App) core.split_islands.Divider {
    if (app.press_claim.owner == 0 or app.mouse_press_grid_id != 1) return .none;
    return core.split_islands.dragDivider(app.mouse_press_split_drag);
}

/// Show the resize cursor for `divider`; true when it did (the caller
/// returns TRUE from WM_SETCURSOR). `.none` sets nothing: the pointer is the
/// URL hand's or the class cursor's, as without split islands. Logs the
/// divider when it changes, so a run without a display can be checked.
pub fn showSplitDividerCursor(app: *App, divider: core.split_islands.Divider) bool {
    if (app.split_divider_shown != divider) {
        app.split_divider_shown = divider;
        if (applog.isEnabled()) applog.appLog("[cursor] split divider: {s}\n", .{@tagName(divider)});
    }
    const id = dividerCursorId(divider) orelse return false;
    _ = c.SetCursor(loadSystemCursor(id));
    return true;
}

/// Whether a button release must ask for the cursor again: the release ends
/// the claim (capture is let go) while a resize cursor is the one shown.
/// Keyed on the shown class, not on the press's drag, so a resize cursor
/// left from any source is recomputed at release; a release with the arrow
/// or hand shown needs nothing (set cursor only on class change). Pure.
pub fn releaseRefreshesCursor(shown: core.split_islands.Divider, left_drag_continues: bool) bool {
    return !left_drag_continues and shown != .none;
}

test "releaseRefreshesCursor: only a claim-ending release with a resize cursor shown" {
    try std.testing.expect(releaseRefreshesCursor(.cols, false));
    try std.testing.expect(releaseRefreshesCursor(.rows, false));
    try std.testing.expect(!releaseRefreshesCursor(.cols, true));
    try std.testing.expect(!releaseRefreshesCursor(.none, false));
    try std.testing.expect(!releaseRefreshesCursor(.none, true));
}

/// Ask the window under the pointer for its cursor again, as a pointer move
/// would: after a divider drag's release no WM_SETCURSOR comes until the
/// pointer moves, and the resize cursor would stay over whatever it rests on.
pub fn refreshCursor(hwnd: c.HWND) void {
    var pt: c.POINT = undefined;
    if (c.GetCursorPos(&pt) == 0 or c.WindowFromPoint(pt) != hwnd) {
        if (applog.isEnabled()) applog.appLog("[cursor] refresh skipped: pointer not over the window\n", .{});
        return;
    }
    const at: c.LPARAM = @bitCast(@as(usize, @as(u16, @bitCast(@as(i16, @truncate(pt.x))))) | (@as(usize, @as(u16, @bitCast(@as(i16, @truncate(pt.y))))) << 16));
    const hit: usize = @bitCast(c.SendMessageW(hwnd, c.WM_NCHITTEST, 0, at));
    _ = c.SendMessageW(hwnd, c.WM_SETCURSOR, @intFromPtr(hwnd), @bitCast((hit & 0xffff) | (@as(usize, c.WM_MOUSEMOVE) << 16)));
}

/// The button a mouse message names, and its held-button code (the one
/// heldMouseButtonName reads back): 1 left, 2 right, 3 middle, 4/5 X1/X2.
pub fn mouseButton(msg: c.UINT, wParam: c.WPARAM) struct { name: [*:0]const u8, code: u8 } {
    return switch (msg) {
        c.WM_RBUTTONDOWN, c.WM_RBUTTONUP => .{ .name = "right", .code = 2 },
        c.WM_MBUTTONDOWN, c.WM_MBUTTONUP => .{ .name = "middle", .code = 3 },
        // HIWORD(wParam) is XBUTTON1 (1) or XBUTTON2 (2).
        c.WM_XBUTTONDOWN, c.WM_XBUTTONUP => if (@as(u16, @truncate(wParam >> 16)) == 1)
            .{ .name = "x1", .code = 4 }
        else
            .{ .name = "x2", .code = 5 },
        else => .{ .name = "left", .code = 1 },
    };
}

/// What a button message returns: WM_XBUTTON* want TRUE.
pub fn mouseButtonResult(msg: c.UINT) c.LRESULT {
    return if (msg == c.WM_XBUTTONDOWN or msg == c.WM_XBUTTONUP) 1 else 0;
}

/// A press the editor takes, at `target`, for either window procedure.
/// Another button pressed mid left-drag leaves the drag -- its held state,
/// press grid and capture -- to the left button: taking over the held state
/// lost the left release once this button was let go. Capture so a drag that
/// leaves the window keeps arriving; not again mid-drag, since whether
/// re-capturing notifies WM_CAPTURECHANGED is not worth depending on.
/// Capture held with no editor button down belongs to a scrollbar or tab
/// drag: another button then stays out of the editor, as it would its release.
pub fn pressEditorButton(app: *App, hwnd: c.HWND, msg: c.UINT, wParam: c.WPARAM, target: MouseTarget) void {
    if (uiOwnsCapture(app.press_claim.owner, msg, c.GetCapture() == hwnd)) return;
    const b = mouseButton(msg, wParam);
    if (app.press_claim.press(b.code)) {
        app.mouse_press_grid_id = target.grid_id;
        app.mouse_press_split_drag = .{};
        if (target.grid_id == 1) {
            app.mu.lockUncancelable(core.clock.io());
            defer app.mu.unlock(core.clock.io());
            if (splitMapFor(app, 1)) |m| core.zonvie_split_map_drag_begin(m, target.x, target.y, &app.mouse_press_split_drag);
        }
        // The drag this press began decides the shape until its release:
        // capture stops WM_SETCURSOR, so it is set here once.
        const divider = heldSplitDivider(app);
        if (divider != .none) _ = showSplitDividerCursor(app, divider);
    }
    if (c.GetCapture() != hwnd) _ = c.SetCapture(hwnd);
    sendMouseButton(app, target.grid_id, b.name, .press, target.x, target.y, wParam);
}

pub const ButtonRelease = struct {
    /// The grid the press chose; 0 when the press never reached the editor
    /// (chrome, scrollbar, copy button), which then gets no release either.
    press_grid: i64,
    /// Another button is still held (frontend_rules.PressClaim): the claim
    /// and its capture go on. Also true for a non-left release the editor
    /// never saw: any capture is a scrollbar or tab drag's, and releasing it
    /// would cancel that drag.
    left_drag_continues: bool,
};

/// A non-left press while this window holds capture and no editor button is
/// down: the capture is a scrollbar or tab drag's.
pub fn uiOwnsCapture(mouse_button_held: u8, msg: c.UINT, window_has_capture: bool) bool {
    return mouse_button_held == 0 and msg != c.WM_LBUTTONDOWN and window_has_capture;
}

/// Read and clear the press state before anything can return early: a
/// branch that returned first left a button held, and every later
/// WM_MOUSEMOVE then dragged with no button down.
pub fn takeButtonRelease(app: *App, msg: c.UINT, wParam: c.WPARAM) ButtonRelease {
    const r = app.press_claim.release(mouseButton(msg, wParam).code);
    const rel: ButtonRelease = .{
        .press_grid = if (r.send) app.mouse_press_grid_id else 0,
        // An unsent release keeps the capture while an editor press still holds it.
        .left_drag_continues = if (r.send) !r.ends else (!r.ends or msg != c.WM_LBUTTONUP),
    };
    if (r.ends) app.mouse_press_grid_id = 0;
    return rel;
}

/// Release to the editor at `target` -- pinned by the caller to the grid the
/// press chose -- if the press reached it.
pub fn releaseEditorButton(app: *App, msg: c.UINT, wParam: c.WPARAM, rel: ButtonRelease, target: MouseTarget) void {
    if (rel.press_grid == 0) return;
    sendMouseButton(app, target.grid_id, mouseButton(msg, wParam).name, .release, target.x, target.y, wParam);
}

/// Capture was taken away: no button-up will arrive, and it is the only
/// place the held state ends.
pub fn cancelMouseButtons(app: *App) void {
    app.press_claim = .{};
    app.mouse_press_grid_id = 0;
}

/// Resolve a surface-local pixel against the layers that surface composites,
/// back to front, so a click on a float reaches the float.
///
/// Neovim does no z-order test of its own once the UI names a grid: for a
/// grid > 1 it looks the window up by handle and CLAMPS the position into it
/// (nvim mouse.c, mouse_find_grid_win). Only grid 0 is hit-tested by the
/// compositor. So a surface that composites layers has to answer the question
/// itself or every click lands in the window behind the one under the pointer.
///
/// Which grid is chosen is the core's rule (`zonvie_core_resolve_pointer_grid`),
/// the one the wheel path and macOS use: it skips a grid that refuses the
/// mouse — Neovim rejects an event addressed to it without re-resolving —
/// and takes the front-most by the order the core sorts layers in. This used
/// to be a pixel loop here where the last layer in list order won, a third
/// rule beside the wheel's and macOS's. The pixel rebase into the chosen
/// layer stays local: `layers` is what this surface drew, and a grid the
/// cached snapshot names but the drawn list does not falls back to the root.
/// Caller holds app.mu, which is what the layer list is protected by;
/// `grids` is the non-blocking cached snapshot.
pub fn resolveMouseTarget(
    layers: []const app_mod.SurfaceLayer,
    grids: []const app_mod.GridInfo,
    root_grid_id: i64,
    x: i32,
    y: i32,
    cell_w: u32,
    row_h: u32,
    /// Split islands' cards and map of the main surface (splitStateFor),
    /// whose cells are off grid 1's lattice; null on the lattice.
    split: ?*const app_mod.split_plan.State,
) MouseTarget {
    const target = MouseTarget{ .grid_id = root_grid_id, .x = x, .y = y };
    if (cell_w == 0 or row_h == 0 or layers.len <= 1 or grids.len == 0) return target;
    // The pixel's cell (rootCellAt's) and, under split islands, each float
    // by the rect it is drawn in: a float over a gap is off the map's cells.
    var hit: app_mod.zonvie_pointer_hit = undefined;
    if (core.zonvie_core_resolve_pointer_px(
        grids.ptr,
        grids.len,
        root_grid_id,
        if (split) |st| &st.map else null,
        x,
        y,
        cell_w,
        row_h,
        0, // a click
        &hit,
    ) == 0) return target;
    return rebaseInCard(layers, split, .owned, root_grid_id, hit.grid_id, x, y);
}

/// rebaseToGrid for a pointer event on a surface that may be laid out as
/// split islands (`split`, null on the lattice). A split window's card is
/// wider than its layer: the pixel the window's cell is read at is the
/// core's (zonvie_split_map_window_pointer_px), by `rule`:
///   - `.owned` (a press, a wheel event, a hover the core's hit test gave to
///     `grid_id`): a pixel of the layer, so the cell lies inside the grid;
///   - `.drag` (a drag in the grid a press chose, and its release): on the
///     card's padding or stretched slack the layer's edge pixel, so a drag
///     resting where it was pressed does not scroll the window; past the
///     card the pixel itself, so the rows and columns run on.
/// Any other grid (a float, a grid on the lattice) and the root keep their
/// own pixel, as rebaseToGrid. Pure.
pub fn rebaseInCard(
    layers: []const app_mod.SurfaceLayer,
    split: ?*const app_mod.split_plan.State,
    rule: core.split_islands.PointerRule,
    root_grid_id: i64,
    grid_id: i64,
    x: i32,
    y: i32,
) MouseTarget {
    var at_x = x;
    var at_y = y;
    if (split) |st| _ = core.zonvie_split_map_window_pointer_px(&st.map, &st.cards, st.len, grid_id, @intFromEnum(rule), x, y, &at_x, &at_y);
    const t = rebaseToGrid(layers, root_grid_id, grid_id, at_x, at_y);
    // A layer that has gone leaves the root its own pixel.
    return if (t.grid_id == grid_id) t else .{ .grid_id = t.grid_id, .x = x, .y = y };
}

/// Which of the core's two pixel -> grid 1 cell rules under split islands a
/// pointer event reads (include/zonvie_core.h). On the lattice they are one.
pub const CellRule = union(enum) {
    /// A press, a wheel event, a hover: the cell that owns the pixel
    /// (zonvie_split_map_hit_cell_at). A card's pixels are its window's.
    hit,
    /// A drag in progress and its release, with the drag its press began
    /// (App.mouse_press_split_drag): zonvie_split_map_drag_cell_at. A
    /// pressed separator or statusline moves a cell per cell the pointer has
    /// travelled; any other cell, and every cell of an all-zero drag, is the
    /// pixel's position (zonvie_split_map_cell_at).
    position: core.split_islands.Drag,
};

/// The root grid cell at surface px (x, y): on its lattice, or under split
/// islands the cell the core's map gives by `rule`. By either rule the gap
/// between two cards is the separator or statusline cell that parts them,
/// so a press and drag there resize the windows as on the lattice. Pure.
pub fn rootCellAt(split_map: ?*const core.SplitMap, x: i32, y: i32, cell_w: u32, row_h: u32, rule: CellRule) CellPos {
    if (split_map) |m| {
        var row: i32 = 0;
        var col: i32 = 0;
        switch (rule) {
            .hit => core.zonvie_split_map_hit_cell_at(m, x, y, &row, &col),
            .position => |drag| core.zonvie_split_map_drag_cell_at(m, &drag, x, y, &row, &col),
        }
        return .{ .row = row, .col = col };
    }
    std.debug.assert(cell_w > 0 and row_h > 0);
    return .{ .row = @divFloor(y, @as(i32, @intCast(row_h))), .col = @divFloor(x, @as(i32, @intCast(cell_w))) };
}

/// The main surface's split map while split islands are drawn, else null:
/// the one published with the committed set, which the next paint draws.
/// Caller holds `app.mu` for as long as it reads the map.
pub fn splitMapFor(app: *const App, root_grid_id: i64) ?*const core.SplitMap {
    return if (splitStateFor(app, root_grid_id)) |st| &st.map else null;
}

/// splitMapFor with the cards the map was published with. Caller holds
/// `app.mu` for as long as it reads the state.
pub fn splitStateFor(app: *const App, root_grid_id: i64) ?*const app_mod.split_plan.State {
    if (root_grid_id != 1) return null;
    const st = app.splitOfSet(app.surf.tbs.committed_index);
    if (!st.active or !sidebar_caption.splitIslands(app)) return null;
    return st;
}

/// Where cell (`row`, `col`) of `grid_id` is drawn on the main surface, in
/// surface px (add surfaceOriginPx for client px): the one cell -> pixel rule
/// for everything placed against a main-surface cell (the IME caret, an
/// external popup's anchor). render_helpers.surfaceCellPx with the map the
/// next paint draws and the grid's committed layer: under split islands the
/// core's place for a grid 1 cell or a split window's, else plain cells of
/// `cell_w` x `row_h` from the grid's layer. A grid in its own font is laid
/// out in its font's cells, which the caller passes. `app.mu` held.
pub fn mainSurfaceCellPxLocked(app: *const App, grid_id: i64, row: i32, col: i32, cell_w: u32, row_h: u32) [2]i32 {
    return render_helpers.surfaceCellPx(
        if (app.gridCellPx(grid_id) == null) splitMapFor(app, 1) else null,
        grid_id,
        row,
        col,
        render_helpers.layerOriginPx(app_mod.SurfaceLayer, app.surf.tbs.committed_layers.slice(), grid_id, 1),
        @intCast(cell_w),
        @intCast(row_h),
    );
}

/// Rebase a surface-local point into the layer a press already chose, for the
/// drag and release that follow it. The layer's CURRENT origin is used, so a
/// float that moves mid-drag keeps receiving the right cells. A layer that has
/// gone falls back to the surface's own grid.
pub fn rebaseToGrid(
    layers: []const app_mod.SurfaceLayer,
    root_grid_id: i64,
    grid_id: i64,
    x: i32,
    y: i32,
) MouseTarget {
    if (grid_id == root_grid_id or grid_id == 0 or layers.len <= 1) {
        return .{ .grid_id = root_grid_id, .x = x, .y = y };
    }
    for (layers[1..]) |layer| {
        if (layer.grid_id != grid_id) continue;
        return .{ .grid_id = grid_id, .x = x - layer.x_px, .y = y - layer.y_px };
    }
    return .{ .grid_id = root_grid_id, .x = x, .y = y };
}

pub const MouseAction = enum {
    press,
    release,
    drag,

    fn name(self: MouseAction) [*:0]const u8 {
        return switch (self) {
            .press => "press",
            .release => "release",
            .drag => "drag",
        };
    }
};

/// `x`/`y` are SURFACE-local pixels -- layer-local when a hit test chose a
/// float, otherwise the surface origin already subtracted. The window handle is
/// no longer a parameter: it existed only to re-derive the chrome offset here,
/// which now happens once in the caller, before the layer rects are tested.
pub fn sendMouseButton(
    app: *App,
    grid_id: i64,
    button: [*:0]const u8,
    action: MouseAction,
    x: i32,
    y: i32,
    wParam: c.WPARAM,
) void {
    app.mu.lockUncancelable(core.clock.io());
    const gf = app.gridCellPx(grid_id);
    const cell_w = app.cell_w_px;
    const row_h = app.rowHeightPx();
    app.mu.unlock(core.clock.io());

    const drag = action == .drag;
    // A press names the cell that owns the pixel, as the hit test that chose
    // `grid_id` did; the drag and release after it report positions.
    const cell = gridCellAt(app, grid_id, gf, x, y, cell_w, row_h, if (action == .press) .hit else .{ .position = app.mouse_press_split_drag });
    const mod_buf = buildMouseModifiers(wParam);

    core.zonvie_core_send_mouse_input(
        app.corep,
        button,
        action.name(),
        @as([*:0]const u8, @ptrCast(&mod_buf)),
        grid_id,
        if (drag) cell.row else @max(0, cell.row),
        if (drag) cell.col else @max(0, cell.col),
    );
}

/// Whether a WM_MOUSEMOVE that is no drag of the editor's may be a
/// 'mousemoveevent' move: the option is on and no button is down, whoever took
/// its press. Asked before the target is resolved, which takes locks.
pub fn wantsMouseMove(app: *App, wParam: c.WPARAM) bool {
    // A button can be down with neither a claim nor the capture: the tab strip
    // gives the capture up once the pointer leaves the button it pressed.
    const buttons = c.MK_LBUTTON | c.MK_RBUTTON | c.MK_MBUTTON | c.MK_XBUTTON1 | c.MK_XBUTTON2;
    if ((wParam & buttons) != 0) return false;
    return core.zonvie_core_wants_mouse_move(app.corep) != 0;
}

/// A WM_MOUSEMOVE that is no drag of the editor's, at `target` (resolved as for a press),
/// for 'mousemoveevent'. The cell is the one a press there names; the core
/// sends only while the option is on and only when the cell changes.
/// Pre: wantsMouseMove.
pub fn sendMouseMove(app: *App, target: MouseTarget, wParam: c.WPARAM) void {
    app.mu.lockUncancelable(core.clock.io());
    const gf = app.gridCellPx(target.grid_id);
    const cell_w = app.cell_w_px;
    const row_h = app.rowHeightPx();
    app.mu.unlock(core.clock.io());

    const cell = gridCellAt(app, target.grid_id, gf, target.x, target.y, cell_w, row_h, .hit);
    const mod_buf = buildMouseModifiers(wParam);
    core.zonvie_core_send_mouse_move(
        app.corep,
        @as([*:0]const u8, @ptrCast(&mod_buf)),
        target.grid_id,
        @max(0, cell.row),
        @max(0, cell.col),
    );
}

/// Shared WM_MOUSEWHEEL / WM_MOUSEHWHEEL handler for the main window and
/// external windows. `grid_id` is the surface this hwnd draws — 1 for the main
/// window — which the core resolves the target against; only a target in its
/// own font needs the surface's layer list, to count the cell as a click does.
pub fn handleMouseWheel(
    hwnd: c.HWND,
    wParam: c.WPARAM,
    lParam: c.LPARAM,
    app: *App,
    grid_id: i64,
    horizontal: bool,
) void {
    // Extract scroll delta from high word of wParam
    const delta: i16 = @bitCast(@as(u16, @truncate(wParam >> 16)));
    if (delta == 0) return;

    // Get mouse position (in screen coordinates)
    const x_screen: i16 = @bitCast(@as(u16, @truncate(@as(usize, @bitCast(lParam)))));
    const y_screen: i16 = @bitCast(@as(u16, @truncate(@as(usize, @bitCast(lParam)) >> 16)));

    // Convert to client coordinates
    var pt: c.POINT = .{ .x = x_screen, .y = y_screen };
    _ = c.ScreenToClient(hwnd, &pt);

    // Get cell dimensions
    app.mu.lockUncancelable(core.clock.io());
    const cell_w = app.cell_w_px;
    const row_h = app.rowHeightPx();
    const corep = app.corep;
    app.mu.unlock(core.clock.io());

    // Calculate cell position (include linespace in row height).
    // Mirror the click handler's content-offset rules (window.zig WM_LBUTTONDOWN):
    // the surface origin (surfaceOriginPx) is taken off first.
    const is_main_window = if (app.hwnd) |main_hwnd| hwnd == main_hwnd else false;
    // surfaceOriginPx's non-main origin is a normal surface's card; a
    // decorated surface's sentinel grid has no card and keeps client pixels.
    const origin: render_helpers.SurfaceOrigin = if (is_main_window or external_windows.classifyExternalSurface(grid_id) == .normal)
        surfaceOriginPx(app, is_main_window)
    else
        .{};
    const px: i32 = @intCast(pt.x);
    const py: i32 = @intCast(pt.y);
    // Clicks there are the chrome's; a wheel clamped its negative cell to 0
    // and scrolled whatever window sat at row 0 or column 0.
    if (is_main_window and pointInMainChrome(app, hwnd, px, py)) return;
    // The surface cell under the pointer, as a click names it
    // (resolveMouseTarget): under split islands the map's, so the wheel
    // scrolls the window whose card the pointer is over and not the one the
    // plain lattice would put there.
    // The map is copied out of the lock for the resolve below, which tests
    // each float by its drawn rect (zonvie_core_resolve_pointer_px).
    var split_map: core.SplitMap = undefined;
    var have_split_map = false;
    const cell = blk: {
        if (is_main_window and sidebar_caption.splitIslands(app)) {
            app.mu.lockUncancelable(core.clock.io());
            defer app.mu.unlock(core.clock.io());
            if (splitMapFor(app, grid_id)) |m| {
                split_map = m.*;
                have_split_map = true;
                break :blk rootCellAt(m, px - origin.x, py - origin.y, cell_w, row_h, .hit);
            }
        }
        break :blk cellAt(px - origin.x, py - origin.y, cell_w, row_h, false);
    };
    const col = cell.col;
    const row = cell.row;

    // Resolve the scroll target on the main window: hit-test visible grids so
    // a wheel event over a composited grid (float/split) targets that grid
    // with grid-local coordinates, matching the URL-hover hit-test and macOS
    // resolveScrollTarget. Uses the non-blocking cached query, so no lock
    // contention is added to the input path.
    var target_grid_id: i64 = grid_id;
    var target_row: i32 = row;
    var target_col: i32 = col;
    {
        // The rule is the core's, for both surfaces and both frontends. It
        // used to be a loop here and another in macOS's MetalTerminalView, and
        // between them they held different parts of it: this one applied
        // neither the mouse flag nor the scrollability rule on the main
        // window, and that one hit-tested floats an external surface hosts.
        const grids: []const app_mod.GridInfo = if (corep) |cp| app.getVisibleGridsCached(cp) else &.{};
        var hit: app_mod.zonvie_pointer_hit = undefined;
        // Vertical wheel only: a float showing all its lines lets it
        // through. "Can scroll" is a line-count test, so a sideways wheel
        // over a nowrap float must still reach the float (as on macOS).
        const require_scrollable: c_int = if (horizontal) 0 else 1;
        const found = grids.len > 0 and (if (have_split_map)
            core.zonvie_core_resolve_pointer_px(grids.ptr, grids.len, grid_id, &split_map, px - origin.x, py - origin.y, cell_w, row_h, require_scrollable, &hit)
        else
            app_mod.zonvie_core_resolve_pointer_grid(grids.ptr, grids.len, grid_id, row, col, require_scrollable, &hit)) != 0;
        if (found) {
            target_grid_id = hit.grid_id;
            target_row = hit.row;
            target_col = hit.col;
        }
    }
    // The grid's own cell, as a click computes it (sendMouseButton): the
    // resolver answers in the surface's global cells, not the grid's font.
    {
        app.mu.lockUncancelable(core.clock.io());
        const layers: []const app_mod.SurfaceLayer = if (is_main_window)
            app.surf.tbs.committed_layers.slice()
        else if (app.external_windows.get(grid_id)) |w| w.surf.tbs.committed_layers.slice() else &.{};
        const split = if (is_main_window) splitStateFor(app, grid_id) else null;
        const t = rebaseInCard(layers, split, .owned, grid_id, target_grid_id, px - origin.x, py - origin.y);
        const gf = app.gridCellPx(t.grid_id);
        app.mu.unlock(core.clock.io());
        if (gf != null and t.grid_id == target_grid_id) {
            const local = gridCellAt(app, t.grid_id, gf, t.x, t.y, cell_w, row_h, .hit);
            target_row = @max(0, local.row);
            target_col = @max(0, local.col);
        }
    }

    // Build modifier string from wParam flags and GetKeyState
    const mod_buf = buildMouseModifiers(wParam);

    // Determine scroll direction
    // Vertical: positive delta = scroll up (wheel away from user)
    // Horizontal: positive delta = scroll right (wheel tilt right)
    const direction: [*:0]const u8 = if (horizontal)
        (if (delta > 0) "right" else "left")
    else
        (if (delta > 0) "up" else "down");

    // One scroll event per wheel message, with no WHEEL_DELTA accumulation: a
    // high-resolution touchpad moves the view on every delta it reports rather
    // than staying still until a full notch has built up. 'mousescroll' decides
    // how many lines each event travels, so a device that reports finely now
    // scrolls proportionally faster.
    app_mod.zonvie_core_send_mouse_scroll(corep, target_grid_id, target_row, target_col, direction, @as([*:0]const u8, @ptrCast(&mod_buf)));

    // A throttled msg float scroll is a core deadline (nextMsgTimeoutNs) with
    // no flush to re-arm the message timer after it.
    if (target_grid_id == app_mod.MESSAGE_GRID_ID) {
        callbacks.postCoalesced(app, &app.msg_throttle_arm_posted, app_mod.WM_APP_MSG_THROTTLE_ARM);
    }
}

// =========================================================================
// IME Helper Functions
// =========================================================================

/// Convert UTF-16 composition string to UTF-8.
/// Must be called with app.mu locked.
/// Decode the UTF-16 code unit at units[i], combining a surrogate pair when
/// present. Returns the codepoint and the number of units consumed (1 or 2).
fn decodeUtf16At(units: []const u16, i: usize) struct { cp: u21, consumed: usize } {
    const hi = units[i];
    if (hi >= 0xD800 and hi <= 0xDBFF and i + 1 < units.len) {
        const lo = units[i + 1];
        if (lo >= 0xDC00 and lo <= 0xDFFF) {
            const cp = 0x10000 + ((@as(u21, hi) - 0xD800) << 10) + (@as(u21, lo) - 0xDC00);
            return .{ .cp = cp, .consumed = 2 };
        }
    }
    return .{ .cp = @as(u21, hi), .consumed = 1 };
}

pub fn updateImeCompositionUtf8(app: *App) void {
    app.ime_composition_utf8.clearRetainingCapacity();

    const units = app.ime_composition_str.items;
    var i: usize = 0;
    while (i < units.len) {
        const d = decodeUtf16At(units, i);
        i += d.consumed;
        // Skip a lone surrogate that could not be combined.
        if (d.cp >= 0xD800 and d.cp <= 0xDFFF) continue;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(d.cp, &buf) catch continue;
        app.ime_composition_utf8.appendSlice(app.alloc, buf[0..n]) catch continue;
    }
}

/// UTF-8 byte length of the first `unit_count` UTF-16 code units of `units`,
/// decoding surrogate pairs. Used to map an IME clause boundary (a UTF-16 unit
/// index) to a byte offset into the UTF-8 composition string, matching
/// updateImeCompositionUtf8's encoding.
pub fn utf16PrefixUtf8Len(units: []const u16, unit_count: usize) usize {
    const end = @min(unit_count, units.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < end) {
        const d = decodeUtf16At(units, i);
        i += d.consumed;
        if (d.cp >= 0xD800 and d.cp <= 0xDFFF) continue;
        var buf: [4]u8 = undefined;
        n += std.unicode.utf8Encode(d.cp, &buf) catch 0;
    }
    return n;
}

/// The cursor cell as client points of `coord_hwnd`: the window that shows
/// the cursor's grid. On an external host that is its client area, the grid's
/// layer origin plus the decorated content origin; in the main window the
/// grid's layer origin plus the surface origin (below a titlebar tab bar,
/// right of a left sidebar). `pt_below` is one cell down, for the candidate
/// list. The candidate window and the preedit overlay both place against
/// this. Null when no cursor position is known yet (a cold cache under lock
/// contention yields (-1,-1)).
/// `font_id` is the cursor grid's own font, 0 for the global one.
const ImeCursorPoint = struct { coord_hwnd: c.HWND, pt_cursor: c.POINT, pt_below: c.POINT, font_id: u32 };

fn imeCursorClientPoint(app: *App, corep: *app_mod.zonvie_core, main_hwnd: c.HWND, global_cell_w: u32, global_cell_h: u32, global_row_h_px: u32) ?ImeCursorPoint {
    var row: i32 = 0;
    var col: i32 = 0;
    const grid_id = getCursorPositionNonBlocking(app, corep, &row, &col, null);
    if (row < 0 or col < 0) return null;

    // The cursor's cell as the pointer measures it (gridCellAt): the grid's
    // own font, and the ease the last paint drew its rows with.
    var cell_w = global_cell_w;
    var cell_h = global_cell_h;
    var row_h_px = global_row_h_px;
    var font_id: u32 = 0;
    var ease_px: i32 = 0;
    // The cell's place on its surface: an external surface's layers are on
    // the lattice; the main surface's by its own rule.
    var cell_px: [2]i32 = .{ 0, 0 };
    const ext_surface = blk: {
        app.mu.lockUncancelable(core.clock.io());
        defer app.mu.unlock(core.clock.io());
        if (app.gridCellPx(grid_id)) |gf| {
            cell_w = gf.cell_w_px;
            cell_h = gf.cell_h_px;
            row_h_px = gf.cell_h_px;
            font_id = gf.font_id;
        }
        ease_px = @intFromFloat(@round(drawnEaseOffsetPxLocked(app, grid_id)));
        const es = imeExternalSurfaceLocked(app, grid_id);
        cell_px = if (es == null)
            mainSurfaceCellPxLocked(app, grid_id, row, col, cell_w, row_h_px)
        else
            .{ col * @as(i32, @intCast(cell_w)), row * @as(i32, @intCast(row_h_px)) };
        break :blk es;
    };
    const decorated = imeDecoratedOrigin(app, ext_surface);
    var coord_hwnd: c.HWND = main_hwnd;
    var origin_x: c.LONG = decorated[0];
    var origin_y: c.LONG = decorated[1];
    if (ext_surface) |es| {
        coord_hwnd = es.hwnd;
        origin_x += es.x_px;
        origin_y += es.y_px;
    } else {
        const origin = surfaceOriginPx(app, true);
        origin_x += origin.x;
        origin_y += origin.y;
    }
    const x = origin_x + cell_px[0];
    const y = origin_y + cell_px[1] + ease_px;
    return .{
        .coord_hwnd = coord_hwnd,
        .pt_cursor = .{ .x = x, .y = y },
        .pt_below = .{ .x = x, .y = y + @as(c.LONG, @intCast(cell_h)) },
        .font_id = font_id,
    };
}

/// Position IME candidate window at cursor location.
pub fn positionImeCandidateWindow(hwnd: c.HWND, app: *App) void {
    const himc = c.ImmGetContext(hwnd);
    if (himc == null) return;
    defer _ = c.ImmReleaseContext(hwnd, himc);

    app.mu.lockUncancelable(core.clock.io());
    const corep = app.corep;
    const cell_w = app.cell_w_px;
    const cell_h = app.cell_h_px;
    const row_h_px = app.rowHeightPx();
    const main_hwnd = app.hwnd;
    app.mu.unlock(core.clock.io());

    const cp = imeCursorClientPoint(app, corep orelse return, main_hwnd orelse hwnd, cell_w, cell_h, row_h_px) orelse return;
    var pt_cursor = cp.pt_cursor;
    var pt_below = cp.pt_below;
    // Into the client area of the window the IME is attached to, which is
    // another window when the cursor's grid is shown elsewhere; placed in
    // the external host's coordinates the candidate list sat behind it.
    if (cp.coord_hwnd != hwnd) {
        _ = c.ClientToScreen(cp.coord_hwnd, &pt_cursor);
        _ = c.ClientToScreen(cp.coord_hwnd, &pt_below);
        _ = c.ScreenToClient(hwnd, &pt_cursor);
        _ = c.ScreenToClient(hwnd, &pt_below);
    }

    var cf: c.COMPOSITIONFORM = undefined;
    cf.dwStyle = c.CFS_POINT;
    cf.ptCurrentPos = pt_cursor;
    _ = c.ImmSetCompositionWindow(himc, &cf);

    var candidate_form: c.CANDIDATEFORM = undefined;
    candidate_form.dwIndex = 0;
    candidate_form.dwStyle = c.CFS_CANDIDATEPOS;
    candidate_form.ptCurrentPos = pt_below;
    _ = c.ImmSetCandidateWindow(himc, &candidate_form);
}

/// Disable IME input (switch to direct input mode).
pub fn setIMEOff(hwnd: c.HWND) void {
    const himc = c.ImmGetContext(hwnd);
    if (himc != null) {
        const result = c.ImmSetOpenStatus(himc, c.FALSE);
        _ = c.ImmReleaseContext(hwnd, himc);
        if (applog.isEnabled()) applog.appLog("[IME] setIMEOff: result={d}\n", .{result});
    } else {
        if (applog.isEnabled()) applog.appLog("[IME] setIMEOff: cannot get HIMC\n", .{});
    }
}

/// Wide string constant for "STATIC" window class
const ime_overlay_class: [:0]const u16 = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");

/// HWND_TOPMOST is ((HWND)-1); translate-c's cast of -1 to HWND ([*c]HWND__,
/// align 4) trips Zig's pointer alignment check. Win32 USER handles are opaque
/// values, never dereferenced, so redeclare SetWindowPos with an align-agnostic
/// insert-after pointer (same approach as LoadIconW in main.zig).
const HWND_TOPMOST: *const anyopaque = @ptrFromInt(std.math.maxInt(usize));
extern "user32" fn SetWindowPos(hWnd: c.HWND, hWndInsertAfter: ?*const anyopaque, X: c_int, Y: c_int, cx: c_int, cy: c_int, uFlags: c.UINT) callconv(.winapi) c.BOOL;

/// Create or update the IME preedit overlay window using layered window.
pub fn updateImePreeditOverlay(hwnd: c.HWND, app: *App) void {
    app.mu.lockUncancelable(core.clock.io());
    const composing = app.ime_composing;
    const comp_len = app.ime_composition_str.items.len;
    const extmark_active = app.ime_extmark_active;
    app.mu.unlock(core.clock.io());

    const log_active = applog.isEnabled();
    if (log_active) applog.appLog("[IME] updateImePreeditOverlay composing={d} comp_len={d} extmark={d}\n", .{ @intFromBool(composing), comp_len, @intFromBool(extmark_active) });

    // Hide overlay if not composing, or if the preedit is rendered inline by the
    // core via an extmark (the overlay would otherwise double the preedit).
    if (!composing or comp_len == 0 or extmark_active) {
        if (app.ime_overlay_hwnd) |overlay| {
            _ = c.ShowWindow(overlay, c.SW_HIDE);
        }
        return;
    }

    // Get cursor position and cell metrics
    // Avoid nested mutex acquisition by reading atlas ptr under app.mu, then accessing atlas separately
    var font_name_buf: [64]u16 = [_]u16{0} ** 64;
    var atlas_cell_h: u32 = 0;
    var font_em_size: f32 = 14.0;
    var atlas_ptr: ?*dwrite_d2d.Renderer = null;

    app.mu.lockUncancelable(core.clock.io());
    const corep = app.corep;
    const cell_w = app.cell_w_px;
    const cell_h = app.cell_h_px;
    const row_h_px = app.rowHeightPx();
    const comp_str = app.ime_composition_str.items;
    const target_start = app.ime_target_start;
    const target_end = app.ime_target_end;
    atlas_ptr = if (app.atlas) |*a| a else null;
    atlas_cell_h = cell_h;
    const main_hwnd = app.hwnd;
    app.mu.unlock(core.clock.io());

    if (corep == null) {
        if (log_active) applog.appLog("[IME] corep is null\n", .{});
        return;
    }

    // Validate cell dimensions
    if (cell_w == 0 or cell_h == 0) {
        if (log_active) applog.appLog("[IME] cell dimensions are 0\n", .{});
        return;
    }

    // No cursor position yet: keep the overlay's previous position rather
    // than drawing off-window.
    const cp = imeCursorClientPoint(app, corep.?, main_hwnd orelse hwnd, cell_w, cell_h, row_h_px) orelse return;

    // The face the cells under the composition are drawn in. Read without
    // app.mu held to avoid nested locking.
    if (atlas_ptr) |atlas| {
        atlas.mu.lockUncancelable(core.clock.io());
        defer atlas.mu.unlock(core.clock.io());
        const face = atlas.overlayFaceLocked(cp.font_id);
        font_name_buf = face.font_name;
        atlas_cell_h = face.cell_h_px;
        font_em_size = face.em_size;
    }

    // Create a memory DC and font first to measure actual text width
    const screen_dc = c.GetDC(null);
    if (screen_dc == null) return;
    defer _ = c.ReleaseDC(null, screen_dc);

    const mem_dc = c.CreateCompatibleDC(screen_dc);
    if (mem_dc == null) return;
    defer _ = c.DeleteDC(mem_dc);

    // Create GDI font matching the DWrite font
    // Use font_em_size for accurate sizing (negative for character height)
    // Set width to 0 to let Windows determine proper proportions
    const font_height: i32 = -@as(i32, @intFromFloat(font_em_size));

    const hfont = c.CreateFontW(
        font_height,
        0, // width: 0 lets Windows determine proper width based on height
        0, // escapement
        0, // orientation
        c.FW_NORMAL,
        0, // italic
        0, // underline
        0, // strikeout
        c.DEFAULT_CHARSET,
        c.OUT_TT_PRECIS, // TrueType precision for better matching
        c.CLIP_DEFAULT_PRECIS,
        c.CLEARTYPE_QUALITY,
        c.FIXED_PITCH | c.FF_MODERN, // Fixed pitch for monospace
        @ptrCast(&font_name_buf),
    );
    defer {
        if (hfont != null) _ = c.DeleteObject(hfont);
    }

    // Select font into DC to measure text
    const old_font = if (hfont != null) c.SelectObject(mem_dc, hfont) else null;
    defer {
        if (old_font != null) _ = c.SelectObject(mem_dc, old_font);
    }

    // Measure actual text width using GetTextExtentPoint32W
    var text_size: c.SIZE = undefined;
    if (c.GetTextExtentPoint32W(mem_dc, comp_str.ptr, @intCast(comp_str.len), &text_size) == 0) {
        return;
    }

    const overlay_width: i32 = text_size.cx + 4; // Add small padding
    const overlay_height: i32 = @intCast(atlas_cell_h);

    var pt = cp.pt_cursor;
    _ = c.ClientToScreen(cp.coord_hwnd, &pt);

    if (log_active) applog.appLog("[IME] overlay pos=({d},{d}) size=({d},{d}) text_w={d} cell=({d},{d}) row_h={d}\n", .{ pt.x, pt.y, overlay_width, overlay_height, text_size.cx, cell_w, cell_h, row_h_px });

    // Create overlay window if it doesn't exist (use layered window)
    if (app.ime_overlay_hwnd == null) {
        const new_overlay = c.CreateWindowExW(
            c.WS_EX_TOOLWINDOW | c.WS_EX_TOPMOST | c.WS_EX_NOACTIVATE | c.WS_EX_LAYERED,
            ime_overlay_class.ptr,
            null,
            c.WS_POPUP,
            pt.x,
            pt.y,
            overlay_width,
            overlay_height,
            hwnd,
            null,
            c.GetModuleHandleW(null),
            null,
        );
        if (new_overlay == null) {
            if (log_active) applog.appLog("[IME] CreateWindowExW failed\n", .{});
            return;
        }
        app.ime_overlay_hwnd = new_overlay;
        if (log_active) applog.appLog("[IME] created overlay window\n", .{});
    }

    const overlay = app.ime_overlay_hwnd orelse return;

    // Create 32-bit ARGB bitmap for layered window
    var bmi: c.BITMAPINFO = undefined;
    bmi.bmiHeader.biSize = @sizeOf(c.BITMAPINFOHEADER);
    bmi.bmiHeader.biWidth = overlay_width;
    bmi.bmiHeader.biHeight = -overlay_height; // top-down
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    bmi.bmiHeader.biCompression = c.BI_RGB;
    bmi.bmiHeader.biSizeImage = 0;
    bmi.bmiHeader.biXPelsPerMeter = 0;
    bmi.bmiHeader.biYPelsPerMeter = 0;
    bmi.bmiHeader.biClrUsed = 0;
    bmi.bmiHeader.biClrImportant = 0;

    var bits: ?*anyopaque = null;
    const bitmap = c.CreateDIBSection(mem_dc, &bmi, c.DIB_RGB_COLORS, &bits, null, 0);
    if (bitmap == null) return;
    defer _ = c.DeleteObject(bitmap);

    const old_bitmap = c.SelectObject(mem_dc, bitmap);
    defer _ = c.SelectObject(mem_dc, old_bitmap);

    // Fill with opaque white background (BGRA format)
    if (bits) |ptr| {
        const pixel_count: usize = @intCast(@as(i32, overlay_width) * overlay_height);
        const pixels: [*]u32 = @ptrCast(@alignCast(ptr));
        for (0..pixel_count) |i| {
            pixels[i] = 0xFFFFFFFF; // ARGB: fully opaque white
        }
    }

    // Re-select font after bitmap selection
    _ = c.SelectObject(mem_dc, hfont);

    // Draw text to memory DC
    _ = c.SetBkMode(mem_dc, c.TRANSPARENT);
    _ = c.SetTextColor(mem_dc, 0x00000000); // Black text (BGR)

    // Draw the entire composition string
    _ = c.TextOutW(mem_dc, 0, 0, comp_str.ptr, @intCast(comp_str.len));

    if (log_active) applog.appLog("[IME] overlay draw: target_start={d} target_end={d} comp_len={d}\n", .{ target_start, target_end, comp_str.len });

    // Draw underline for target clause using pen (same as main window approach)
    if (target_start < comp_str.len and target_end <= comp_str.len and target_start < target_end) {
        const pen_target = c.CreatePen(c.PS_SOLID, 2, 0x00000000);
        defer _ = c.DeleteObject(pen_target);

        // Calculate underline positions using GetTextExtentPoint32W
        var target_start_x: i32 = 0;
        var target_end_x: i32 = 0;

        if (target_start > 0) {
            var size_before: c.SIZE = undefined;
            if (c.GetTextExtentPoint32W(mem_dc, comp_str.ptr, @intCast(target_start), &size_before) != 0) {
                target_start_x = size_before.cx;
            }
        }

        var size_to_end: c.SIZE = undefined;
        if (c.GetTextExtentPoint32W(mem_dc, comp_str.ptr, @intCast(target_end), &size_to_end) != 0) {
            target_end_x = size_to_end.cx;
        }

        if (log_active) applog.appLog("[IME] underline: start_x={d} end_x={d}\n", .{ target_start_x, target_end_x });

        if (target_end_x > target_start_x) {
            const old_pen = c.SelectObject(mem_dc, pen_target);
            const underline_y = overlay_height - 2;
            _ = c.MoveToEx(mem_dc, target_start_x, underline_y, null);
            _ = c.LineTo(mem_dc, target_end_x, underline_y);
            _ = c.SelectObject(mem_dc, old_pen);
        }
    }

    // Update the layered window.
    // AlphaFormat = 0 (not AC_SRC_ALPHA): ignore per-pixel alpha channel.
    // GDI text rendering destroys alpha on 32-bit DIBs, but with AlphaFormat=0
    // only SourceConstantAlpha (255 = fully opaque) is used, so that's harmless.
    var blend: c.BLENDFUNCTION = .{
        .BlendOp = c.AC_SRC_OVER,
        .BlendFlags = 0,
        .SourceConstantAlpha = 255,
        .AlphaFormat = 0,
    };

    var src_pt: c.POINT = .{ .x = 0, .y = 0 };
    var wnd_size: c.SIZE = .{ .cx = overlay_width, .cy = overlay_height };

    // Re-assert the top of the topmost band on every show: external windows
    // (e.g. ext-cmdline) are also WS_EX_TOPMOST and may have been created or
    // brought to foreground after this overlay was created, which would leave
    // the overlay hidden behind them if SWP_NOZORDER were used.
    _ = SetWindowPos(
        overlay,
        HWND_TOPMOST,
        pt.x,
        pt.y,
        overlay_width,
        overlay_height,
        c.SWP_NOACTIVATE | c.SWP_SHOWWINDOW,
    );

    _ = c.UpdateLayeredWindow(
        overlay,
        screen_dc,
        &pt,
        &wnd_size,
        mem_dc,
        &src_pt,
        0,
        &blend,
        c.ULW_ALPHA,
    );

    if (log_active) applog.appLog("[IME] overlay updated\n", .{});
}

/// Hide IME preedit overlay.
pub fn hideImePreeditOverlay(app: *App) void {
    if (app.ime_overlay_hwnd) |overlay| {
        _ = c.ShowWindow(overlay, c.SW_HIDE);
    }
}

// =========================================================================
// Cursor blink functions
// =========================================================================

// The cadence is the core's (frontend_rules.Blink, shared with macOS); this
// file keeps the timer, the gate and the repaints.

fn armBlinkTimer(hwnd: c.HWND, app: *App, delay_ms: u32) void {
    if (delay_ms == 0) return;
    app.cursor_blink_timer = c.SetTimer(hwnd, app_mod.TIMER_CURSOR_BLINK, delay_ms, null);
}

fn killBlinkTimer(hwnd: c.HWND, app: *App) void {
    if (app.cursor_blink_timer != 0) {
        _ = c.KillTimer(hwnd, app_mod.TIMER_CURSOR_BLINK);
        app.cursor_blink_timer = 0;
    }
}

/// Repaint the main window's cursor, when it holds one: the same question the
/// external windows ask. With no rect nothing is invalidated; a whole-window
/// invalidate would present the full frame.
fn invalidateMainCursor(hwnd: c.HWND, app: *App) void {
    app.mu.lockUncancelable(core.clock.io());
    const cursor_rect = if (app.surf.has_committed_cursor) app.last_cursor_rect_px else null;
    app.mu.unlock(core.clock.io());
    if (cursor_rect) |rect| _ = c.InvalidateRect(hwnd, &rect, c.FALSE);
}

pub fn startCursorBlinking(hwnd: c.HWND, app: *App, wait_ms: u32, on_ms: u32, off_ms: u32) void {
    killBlinkTimer(hwnd, app);
    const was_visible = app.cursor_blink.visible;
    const delay_ms = app.cursor_blink.start(wait_ms, on_ms, off_ms);
    if (applog.isEnabled()) applog.appLog("[blink] start wait={d} on={d} off={d} first_tick_ms={d}\n", .{ wait_ms, on_ms, off_ms, delay_ms });
    armBlinkTimer(hwnd, app, delay_ms);
    if (!was_visible) {
        updateExternalWindowsBlinkState(app);
        invalidateMainCursor(hwnd, app);
    }
}

/// Handle cursor blink timer event
pub fn handleCursorBlinkTimer(hwnd: c.HWND, app: *App) void {
    _ = c.KillTimer(hwnd, app_mod.TIMER_CURSOR_BLINK);
    app.cursor_blink_timer = 0;
    // Minimized or covered since the last tick: stop here, within one
    // interval, rather than hooking every way a window can stop showing.
    if (!cursorBlinkAllowed(app)) {
        pauseCursorBlinking(hwnd, app);
        return;
    }
    const was_visible = app.cursor_blink.visible;
    const delay_ms = app.cursor_blink.tick();
    if (app.cursor_blink.visible != was_visible) {
        if (applog.isEnabled()) applog.appLog("[blink] toggled to {}\n", .{app.cursor_blink.visible});
        updateExternalWindowsBlinkState(app);
        invalidateMainCursor(hwnd, app);
    }
    armBlinkTimer(hwnd, app, delay_ms);
}

/// Whether the blink timer may run: this process is in front and the window
/// showing the cursor is visible and not minimized -- macOS's
/// `cursorBlinkAllowed`. The timer used to run regardless, repainting a
/// window in the background or in the taskbar twice a second.
fn cursorBlinkAllowed(app: *App) bool {
    const foreground = c.GetForegroundWindow() orelse return false;
    var foreground_pid: c.DWORD = 0;
    _ = c.GetWindowThreadProcessId(foreground, &foreground_pid);
    if (foreground_pid != c.GetCurrentProcessId()) return false;
    app.mu.lockUncancelable(core.clock.io());
    const holder: ?c.HWND = if (callbacks.externalWindowShowingGridLocked(app, app.last_cursor_grid)) |shown|
        shown.win.hwnd
    else
        app.hwnd;
    app.mu.unlock(core.clock.io());
    const h = holder orelse return false;
    return c.IsWindowVisible(h) != 0 and c.IsIconic(h) == 0;
}

/// Stop the timer and leave the cursor drawn. Stopping in the off phase left
/// the main window's cursor hidden until something else repainted it.
pub fn pauseCursorBlinking(hwnd: c.HWND, app: *App) void {
    const was_off = !app.cursor_blink.visible;
    stopCursorBlinking(hwnd, app);
    if (was_off) invalidateMainCursor(hwnd, app);
}

/// Stop cursor blinking
pub fn stopCursorBlinking(hwnd: c.HWND, app: *App) void {
    killBlinkTimer(hwnd, app);
    app.cursor_blink.stop();
    // Update external windows blink state (cursor visible)
    updateExternalWindowsBlinkState(app);
}

/// Update cursor blinking based on current cursor settings from core
pub fn updateCursorBlinking(hwnd: c.HWND, app: *App) void {
    // Pre-seed with the last-known values: try_get_cursor_blink leaves its
    // out params untouched on lock contention, so a busy lock here
    // naturally reads back as "unchanged since last time" below.
    var wait_ms: u32 = app.cursor_blink.wait_ms;
    var on_ms: u32 = app.cursor_blink.on_ms;
    var off_ms: u32 = app.cursor_blink.off_ms;

    if (app.corep) |core_ptr| {
        if (!app_mod.zonvie_core_try_get_cursor_blink(core_ptr, &wait_ms, &on_ms, &off_ms)) {
            // Lock busy. WM_APP_UPDATE_CURSOR_BLINK is one-shot and posted
            // while the core thread still holds grid_mu, so contention here
            // is structurally common; acting on the stale pre-seeded values
            // would silently drop the new blink settings. Retry shortly
            // (mirrors macOS's 16ms timer re-arm). Deliberately not re-posted if
            // SetTimer fails: the message would re-enter this handler with no
            // delay while the condition that failed SetTimer persists, spinning
            // the message loop ahead of WM_PAINT.
            _ = c.SetTimer(hwnd, app_mod.TIMER_CURSOR_BLINK_RETRY, app_mod.LOCK_RETRY_INTERVAL_MS, null);
            return;
        }
    }

    if (applog.isEnabled()) applog.appLog("[blink] updateCursorBlinking: wait={d} on={d} off={d} (current: wait={d} on={d} off={d})\n", .{ wait_ms, on_ms, off_ms, app.cursor_blink.wait_ms, app.cursor_blink.on_ms, app.cursor_blink.off_ms });

    const settings_changed = !app.cursor_blink.sameSettings(wait_ms, on_ms, off_ms);

    // Check if timer is currently stopped
    const timer_stopped = app.cursor_blink_timer == 0;

    if (applog.isEnabled()) applog.appLog("[blink] settings_changed={}, on_ms>0={}, off_ms>0={}, timer_stopped={}\n", .{ settings_changed, on_ms > 0, off_ms > 0, timer_stopped });

    if (core.frontend_rules.Blink.blinks(on_ms, off_ms)) {
        // Blink should be enabled -- where it can be seen. Gated here as well
        // as in the tick: a stopped timer reads as "restart" below, and every
        // cursor callback lands here.
        if (!cursorBlinkAllowed(app)) {
            if (!timer_stopped) pauseCursorBlinking(hwnd, app);
            return;
        }
        if (settings_changed or timer_stopped) {
            // Start/restart if settings changed OR timer was stopped (e.g., after mode change to non-blinking mode)
            if (applog.isEnabled()) applog.appLog("[blink] calling startCursorBlinking\n", .{});
            startCursorBlinking(hwnd, app, wait_ms, on_ms, off_ms);
        }
    } else {
        // Blink should be disabled; start() records the settings and leaves
        // the cursor shown with no timer.
        if (settings_changed) startCursorBlinking(hwnd, app, wait_ms, on_ms, off_ms);
    }
}

/// Repaint the external windows that hold a cursor after a blink phase change
pub fn updateExternalWindowsBlinkState(app: *App) void {
    var it = app.external_windows.iterator();
    while (it.next()) |entry| {
        const ext_win = entry.value_ptr.*;
        // Paint reads app.cursor_blink.visible directly. Only the surface that actually holds a cursor repaints. A toggle
        // changes no pixel on the others, and the whole-window invalidate cost
        // each of them a no-op WM_PAINT — app.mu, a layer scan and a snapshot
        // acquire/release — twice a second, scaling with the window count.
        if (!ext_win.surf.has_committed_cursor) continue;
        if (ext_win.hwnd) |ext_hwnd| {
            _ = c.InvalidateRect(ext_hwnd, null, c.FALSE);
        }
    }
}

test "rebaseInCard: a card's padding is its window's edge cell for a press and a resting drag; past the card a drag runs on" {
    // Two windows side by side at 100 %: cell 11 x 22, margin 6, padding 6,
    // gap 8. Grid 2: card x 6..479, grid x 12..473. Grid 3: card x 488..,
    // grid x 494..; both grids y 12..231, a statusline row in each card.
    const si = core.split_islands;
    const splits = [_]si.SplitRect{
        .{ .grid_id = 2, .row = 0, .col = 0, .rows = 10, .cols = 42, .has_status = true },
        .{ .grid_id = 3, .row = 0, .col = 43, .rows = 10, .cols = 42, .has_status = true },
    };
    const l = try si.layout(&splits, 12, 85, .{ .cell_w_px = 11, .cell_h_px = 22, .margin_px = 6, .padding_px = 6, .gap_px = 8 }, .{});
    const map = si.toMap(&l, &splits, 12, 85);
    var cards: [2]core.Card = undefined;
    var layers: [3]app_mod.SurfaceLayer = undefined;
    layers[0] = .{ .grid_id = 1, .anchor_grid = 0, .x_px = 0, .y_px = 0, .rows = 12, .cols = 85, .z = 0, .follows_scroll = false };
    for (l.cards(), splits, 0..) |card, s, i| {
        cards[i] = .{ .grid_id = card.grid_id, .x_px = card.x_px, .y_px = card.y_px, .w_px = card.w_px, .h_px = card.h_px };
        layers[i + 1] = .{ .grid_id = card.grid_id, .anchor_grid = 1, .x_px = card.grid_x_px, .y_px = card.grid_y_px, .rows = s.rows, .cols = s.cols, .z = @intCast(i + 1), .follows_scroll = false };
    }
    var st: app_mod.split_plan.State = .{};
    st.set(&cards, &map);
    try std.testing.expectEqual(@as(i32, 494), layers[2].x_px);
    const cellOf = struct {
        // The window-local cell sendMouseButton reads at the target.
        fn f(t: MouseTarget) [3]i64 {
            var row: i32 = 0;
            var col: i32 = 0;
            core.zonvie_core_pointer_cell_in_grid(@floatFromInt(t.x), @floatFromInt(t.y), 0, 11, 22, 42 * 11, 10 * 22, 10, 42, 0, 0, &row, &col);
            return .{ t.grid_id, row, col };
        }
    }.f;
    const y: i32 = 12 + 3 * 22 + 4; // row 3
    for ([_]core.split_islands.PointerRule{ .owned, .drag }) |rule| {
        // Grid 3's left padding (488..493), top padding (6..11) and right
        // padding: its first column, first row, last column.
        try std.testing.expectEqual([3]i64{ 3, 3, 0 }, cellOf(rebaseInCard(&layers, &st, rule, 1, 3, 488, y)));
        try std.testing.expectEqual([3]i64{ 3, 3, 0 }, cellOf(rebaseInCard(&layers, &st, rule, 1, 3, 493, y)));
        try std.testing.expectEqual([3]i64{ 3, 0, 5 }, cellOf(rebaseInCard(&layers, &st, rule, 1, 3, 494 + 5 * 11, 6)));
        try std.testing.expectEqual([3]i64{ 3, 3, 41 }, cellOf(rebaseInCard(&layers, &st, rule, 1, 3, 494 + 42 * 11 + 5, y)));
        // In the grid the pixel is the layer's own.
        try std.testing.expectEqual(MouseTarget{ .grid_id = 3, .x = 7, .y = y - 12 }, rebaseInCard(&layers, &st, rule, 1, 3, 501, y));
        // The root keeps its pixel, as does a grid whose layer has gone.
        try std.testing.expectEqual(MouseTarget{ .grid_id = 1, .x = 490, .y = 8 }, rebaseInCard(&layers, &st, rule, 1, 1, 490, 8));
        try std.testing.expectEqual(MouseTarget{ .grid_id = 1, .x = 490, .y = 8 }, rebaseInCard(layers[0..2], &st, rule, 1, 3, 490, 8));
    }
    // A drag past the card: the gap (480..487) and the margin above run on,
    // so Neovim scrolls the window; the statusline row is the row past it.
    try std.testing.expectEqual([3]i64{ 3, 3, -1 }, cellOf(rebaseInCard(&layers, &st, .drag, 1, 3, 487, y)));
    try std.testing.expectEqual([3]i64{ 3, -1, 5 }, cellOf(rebaseInCard(&layers, &st, .drag, 1, 3, 494 + 5 * 11, 5)));
    try std.testing.expectEqual([3]i64{ 3, 10, 5 }, cellOf(rebaseInCard(&layers, &st, .drag, 1, 3, 494 + 5 * 11, 12 + 10 * 22)));
    // On the lattice (no split state) nothing is moved.
    try std.testing.expectEqual(MouseTarget{ .grid_id = 3, .x = -6, .y = -6 }, rebaseInCard(&layers, null, .drag, 1, 3, 488, 6));
    try std.testing.expectEqual(MouseTarget{ .grid_id = 3, .x = -6, .y = -6 }, rebaseInCard(&layers, null, .owned, 1, 3, 488, 6));
}
