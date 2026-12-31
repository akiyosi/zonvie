const std = @import("std");
const app_mod = @import("../app.zig");
const App = app_mod.App;
const c = app_mod.c;
const applog = app_mod.applog;
const d3d11 = app_mod.d3d11;
const dwrite_d2d = app_mod.dwrite_d2d;
const scrollbar = @import("scrollbar.zig");
const input = @import("../input.zig");
const messages = @import("messages.zig");
const dialogs = @import("dialogs.zig");
const drop_target = @import("drop_target.zig");
const window_mod = @import("../window.zig");
const caption_reveal = @import("caption_reveal.zig");
const sidebar_caption = @import("sidebar_caption.zig");
const tabline_mod = @import("tabbar.zig");
const render_pipeline_helpers = @import("../render_pipeline_helpers.zig");
const callbacks = @import("../callbacks.zig");
const core = @import("zonvie_core");

extern "user32" fn AdjustWindowRectExForDpi(rect: *c.RECT, style: c.DWORD, menu: c.BOOL, ex_style: c.DWORD, dpi: c.UINT) callconv(.winapi) c.BOOL;

pub const ExternalSurfaceKind = enum {
    normal,
    cmdline,
    popupmenu,
    msg_show,
    msg_history,
};

fn externalWakeState(hwnd: c.HWND) usize {
    return @bitCast(c.GetWindowLongPtrW(hwnd, window_mod.WINDOW_WAKE_STATE_OFFSET));
}

fn externalWakeCookie(hwnd: c.HWND) usize {
    return window_mod.windowWakeCookie(hwnd);
}

pub fn classifyExternalSurface(grid_id: i64) ExternalSurfaceKind {
    return switch (grid_id) {
        app_mod.CMDLINE_GRID_ID => .cmdline,
        app_mod.POPUPMENU_GRID_ID => .popupmenu,
        app_mod.MESSAGE_GRID_ID => .msg_show,
        app_mod.MSG_HISTORY_GRID_ID => .msg_history,
        else => .normal,
    };
}

/// Report pointer enter/exit on a message surface so the core holds the view's
/// auto-hide countdown while the user reads it or reaches for the copy button.
/// Only transitions are posted, so an ordinary mouse move over the surface
/// costs nothing.
fn setMsgHover(app: *App, ext_win: *app_mod.ExternalWindow, grid_id: i64, hovered: bool) void {
    switch (classifyExternalSurface(grid_id)) {
        .msg_show, .msg_history => {},
        else => return,
    }
    if (ext_win.msg_hover == hovered) return;
    const hwnd = app.hwnd orelse return;
    const wparam: c.WPARAM = if (hovered) 1 else 0;
    if (c.PostMessageW(hwnd, app_mod.WM_APP_MSG_HOVER, wparam, @intCast(grid_id)) == 0) return;
    ext_win.msg_hover = hovered;
}

/// Client-pixel padding an external surface adds around its grid: the
/// cmdline's icon strip and padding, a message surface's padding, the
/// copy-content button's trailing reservation, and a normal window's
/// "column" scrollbar strip and editor card (normalCardPx).
///
/// Every site that sizes an external window must go through this. The two
/// resize paths in callbacks.zig used to re-derive the first two terms and
/// omit the third, so a guifont or linespace change while a cmdline or
/// message window was open sent it back one copy-button width too narrow.
pub const ExternalSurfaceInsets = struct { w: c_int, h: c_int };

/// The cmdline's padding and icon strip (margins included) in client pixels,
/// DPI-scaled like its copy button and the message padding.
fn cmdlinePaddingPx(app: *const App) c_int {
    return app.scalePx(@as(c_int, app_mod.CMDLINE_PADDING));
}

fn cmdlineIconStripPx(app: *const App) c_int {
    return app.scalePx(@as(c_int, app_mod.CMDLINE_ICON_MARGIN_LEFT + app_mod.CMDLINE_ICON_SIZE + app_mod.CMDLINE_ICON_MARGIN_RIGHT));
}

pub fn externalSurfaceInsetsPx(app: *App, grid_id: i64, dpi_scale: f32) ExternalSurfaceInsets {
    const kind = classifyExternalSurface(grid_id);
    const is_cmdline = kind == .cmdline;
    const is_msg = kind == .msg_show or kind == .msg_history;

    const cmdline_icon_w: c_int = if (is_cmdline) cmdlineIconStripPx(app) else 0;
    const cmdline_padding: c_int = if (is_cmdline) cmdlinePaddingPx(app) * 2 else 0;
    const msg_padding: c_int = if (is_msg) app.scalePx(@as(c_int, app_mod.MSG_PADDING)) * 2 else 0;
    // WM_SIZE reads a normal window's columns back through
    // effectiveContentWidthAt, which takes the "column" scrollbar strip off;
    // sizing without it lost columns under the strip and shrank the grid on
    // the next user resize.
    const scrollbar_strip: c_int = if (kind == .normal and app.config.scrollbar.isColumn())
        @intFromFloat(app_mod.scrollbarReservedWidth(dpi_scale))
    else
        0;

    const card = if (normalCardPx(app, kind)) |l| l.grid else core.frontend_rules.EdgeInsetsPx{};

    return .{
        .w = cmdline_icon_w + cmdline_padding + msg_padding + scrollbar_strip + copyButtonReservedPx(app, kind) + closeBadgeReservePx(app, kind) + card.left + card.right,
        .h = cmdline_padding + msg_padding + card.top + card.bottom + hstripPx(app, kind, dpi_scale),
    };
}

/// Height of the strip the horizontal scrollbar stands in under an external
/// surface's grid, at the window's own DPI scale: a normal window's only
/// (app_mod.hscrollbarStripPx), 0 on every decorated surface. Sizing,
/// WM_SIZE, the paint and the bars all read this.
pub fn hstripPx(app: *const App, kind: ExternalSurfaceKind, dpi_scale: f32) c_int {
    if (kind != .normal) return 0;
    return @intCast(app_mod.hscrollbarStripPx(app.config.scrollbar, dpi_scale));
}

/// The rows a normal external window's client height holds: what is left of
/// it past the editor card's insets (`card`, null without one) and the
/// horizontal scrollbar's strip, in whole cells. The inverse of the sizing
/// rule (externalSurfaceInsetsPx): a window sized for `rows` gives `rows`.
pub fn normalRowsForClientPx(client_h_px: u32, card: ?core.frontend_rules.CardLayoutPx, hstrip_px: u32, cell_h_px: u32) u32 {
    const card_px: u32 = if (card) |l| @intCast(l.grid.top + l.grid.bottom) else 0;
    return (client_h_px -| card_px -| hstrip_px) / @max(1, cell_h_px);
}

test "normalRowsForClientPx: the strip and the card come off before the rows are counted" {
    const rules = core.frontend_rules;
    try std.testing.expectEqual(@as(u32, 30), normalRowsForClientPx(660, null, 0, 22));
    // A 16 px strip costs the row it cuts into.
    try std.testing.expectEqual(@as(u32, 29), normalRowsForClientPx(660, null, 16, 22));
    // A window sized for 30 rows and the strip gives 30 rows back.
    try std.testing.expectEqual(@as(u32, 30), normalRowsForClientPx(660 + 16, null, 16, 22));
    // In a card whose bottom padding the strip replaced (margin 6, padding 6).
    const card = render_pipeline_helpers.externalCardLayoutPx(true, false, true, 1.0).?;
    try std.testing.expectEqual(rules.EdgeInsetsPx{ .left = 12, .top = 12, .right = 12, .bottom = 6 }, card.grid);
    try std.testing.expectEqual(@as(u32, 30), normalRowsForClientPx(660 + 18 + 16, card, 16, 22));
    try std.testing.expectEqual(@as(u32, 29), normalRowsForClientPx(660 + 18 + 15, card, 16, 22));
    // A client shorter than its chrome holds no row.
    try std.testing.expectEqual(@as(u32, 0), normalRowsForClientPx(10, card, 16, 22));
}

/// The editor card a normal external surface draws its grid in
/// (render_pipeline_helpers.externalCardLayoutPx), null on a decorated
/// surface or a layout without one. DPI-scaled at app.dpi_scale like the
/// decorated surfaces' padding, so every site that sizes, paints or hit-tests
/// the surface reads the same insets. Sizing, WM_SIZE, the paint, the
/// scrollbar and input all go through this.
pub fn normalCardPx(app: *const App, kind: ExternalSurfaceKind) ?core.frontend_rules.CardLayoutPx {
    if (kind != .normal) return null;
    return render_pipeline_helpers.externalCardLayoutPx(caption_reveal.externalLayout(app).island(), app.config.scrollbar.isColumn(), app.config.scrollbar.isHorizontal(), app.dpi_scale);
}

/// Leading width the msg_show close badge reserves, in client pixels. Zero on
/// every other surface.
fn closeBadgeReservePx(app: *const App, kind: ExternalSurfaceKind) c_int {
    if (kind != .msg_show) return 0;
    return @intFromFloat(core.frontend_rules.msgCloseBadgeReservePx(app.dpi_scale));
}

/// The msg_show close badge's box in client pixels, or null on another
/// surface or a client too small for it (frontend_rules.msgCloseBadgeRect).
fn closeBadgeRectPx(app: *const App, kind: ExternalSurfaceKind, client_w: c_int, client_h: c_int) ?c.RECT {
    if (kind != .msg_show) return null;
    const r = core.frontend_rules.msgCloseBadgeRect(@floatFromInt(client_w), @floatFromInt(client_h), app.dpi_scale) orelse return null;
    return .{ .left = @intFromFloat(r.left), .top = @intFromFloat(r.top), .right = @intFromFloat(r.right), .bottom = @intFromFloat(r.bottom) };
}

/// True when (x, y) in client coordinates falls on the msg_show close badge.
fn hitTestCloseBadge(hwnd: c.HWND, app: *App, grid_id: i64, x: i32, y: i32) bool {
    var client: c.RECT = undefined;
    if (c.GetClientRect(hwnd, &client) == 0) return false;
    const rect = closeBadgeRectPx(app, classifyExternalSurface(grid_id), client.right, client.bottom) orelse return false;
    return x >= rect.left and x < rect.right and y >= rect.top and y < rect.bottom;
}

/// Client-pixel origin of a decorated external surface's content inside its own
/// window: past the cmdline's icon strip and padding, or a message surface's
/// padding, or a normal surface's editor card (normalCardPx). A popupmenu, and
/// a normal surface without a card, draw at their client origin.
///
/// The companion of externalSurfaceInsetsPx, and it has the same rule: every
/// site that places core content for a decorated surface goes through this.
/// The cursor-shader forwarding path did not exist when the draw branches were
/// written and re-derived nothing at all, so it translated the cmdline's cursor
/// by the client origin alone -- leaving cursor shaders burning one padding
/// above and one icon strip left of the cursor they were tracking.
pub const DecoratedContentOrigin = struct { x: f32, y: f32 };

pub fn decoratedContentOriginPx(app: *App, kind: ExternalSurfaceKind) DecoratedContentOrigin {
    return switch (kind) {
        .cmdline => .{
            .x = @floatFromInt(cmdlinePaddingPx(app) + cmdlineIconStripPx(app)),
            .y = @floatFromInt(cmdlinePaddingPx(app)),
        },
        .msg_show, .msg_history => blk: {
            const pad: f32 = @floatFromInt(app.scalePx(@as(c_int, app_mod.MSG_PADDING)));
            break :blk .{ .x = pad + @as(f32, @floatFromInt(closeBadgeReservePx(app, kind))), .y = pad };
        },
        .normal => if (normalCardPx(app, kind)) |l|
            .{ .x = @floatFromInt(l.grid.left), .y = @floatFromInt(l.grid.top) }
        else
            .{ .x = 0, .y = 0 },
        .popupmenu => .{ .x = 0, .y = 0 },
    };
}

/// The cmdline's margin from the work-area edge, DPI-scaled like its chrome.
pub fn cmdlineScreenMarginPx(app: *const App) c_int {
    return app.scalePx(@as(c_int, app_mod.CMDLINE_SCREEN_MARGIN));
}

/// The cmdline may not grow past the work area of the monitor it is on
/// (`work`) less `margin_px`. Other surfaces are returned unchanged.
pub fn clampCmdlineWidthToWorkArea(grid_id: i64, client_w: c_int, work: c.RECT, margin_px: c_int) c_int {
    if (classifyExternalSurface(grid_id) != .cmdline) return client_w;
    return @min(client_w, work.right - work.left - margin_px);
}

fn monitorWorkAreaAtPoint(pt: c.POINT) c.RECT {
    var mi: c.MONITORINFO = std.mem.zeroes(c.MONITORINFO);
    mi.cbSize = @sizeOf(c.MONITORINFO);
    const monitor = c.MonitorFromPoint(pt, c.MONITOR_DEFAULTTONEAREST);
    if (monitor != null and c.GetMonitorInfoW(monitor, &mi) != 0) return mi.rcWork;
    return app_mod.monitorWorkArea(null);
}

/// The message window while it shows a blocking dialog, which a new cmdline
/// opens below (macOS: promptWindow?.isVisible). A toast does not count.
/// UI thread: the only writer of message_window.
fn visibleConfirmDialogHwnd(app: *App) ?c.HWND {
    if (app.message_window) |*mw| {
        if (messages.isConfirmKind(mw.kind[0..mw.kind_len]) and c.IsWindowVisible(mw.hwnd) != 0) return mw.hwnd;
    }
    return null;
}

/// The work area a new cmdline opens on: the dialog's monitor, else its saved
/// origin's, else the main window's -- where the placement below puts it.
fn newCmdlineWorkArea(app: *App) c.RECT {
    if (visibleConfirmDialogHwnd(app)) |dialog| return app_mod.monitorWorkArea(dialog);
    app.mu.lockUncancelable(core.clock.io());
    const saved_x = app.cmdline_saved_x;
    const saved_y = app.cmdline_saved_y;
    app.mu.unlock(core.clock.io());
    if (saved_x != null and saved_y != null) return monitorWorkAreaAtPoint(.{ .x = saved_x.?, .y = saved_y.? });
    return app_mod.monitorWorkArea(app.hwnd);
}

/// Map a decorated surface's content rect to the scale and offset that take a
/// core vertex from grid-local pixels to this window's clip space. The cmdline
/// and message paths differ only in where the content starts.
///
/// A decorated surface mixes core content and frontend chrome in one vertex
/// array and one draw, so the content is transformed on the CPU here and the
/// whole array is submitted under the identity layer transform.
const ContentNdcTransform = struct { scale_x: f32, scale_y: f32, offset_x: f32, offset_y: f32 };

fn decoratedContentNdcTransform(content_left: f32, content_top: f32, window_w: f32, window_h: f32) ContentNdcTransform {
    return .{
        .scale_x = 2.0 / window_w,
        .scale_y = -2.0 / window_h,
        .offset_x = content_left / window_w * 2.0 - 1.0,
        .offset_y = 1.0 - content_top / window_h * 2.0,
    };
}

/// Find the external window a message was delivered to. Caller must already
/// hold app.mu -- this deliberately does not take it, because several window
/// procedure arms keep the lock past the lookup to read further App state.
///
/// The arms of ExternalWndProc and paintExternalWindow walked the map inline
/// with the same predicate. Two sites still do not use this: the
/// pending-close sweep keys on is_pending_close and paint_ref_count instead
/// of hwnd, and collectWindowInfos enumerates rather than looks up.
const ExtWindowHit = struct { grid_id: i64, win: *app_mod.ExternalWindow };

fn findExternalWindowByHwndLocked(app: *App, hwnd: c.HWND) ?ExtWindowHit {
    var it = app.external_windows.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.*.hwnd == hwnd) {
            return .{ .grid_id = entry.key_ptr.*, .win = entry.value_ptr.* };
        }
    }
    return null;
}

/// findExternalWindowByHwndLocked under app.mu, for a WndProc arm that needs
/// nothing else under it. The pointer outlives the lock: an HWND's entry is
/// added and removed only on the UI thread.
fn findExternalWindowByHwnd(app: *App, hwnd: c.HWND) ?ExtWindowHit {
    app.mu.lockUncancelable(core.clock.io());
    defer app.mu.unlock(core.clock.io());
    return findExternalWindowByHwndLocked(app, hwnd);
}

/// Append the four edge rects that frame a decorated surface, in NDC. The
/// cmdline and the popupmenu drew this identically; the border width is the
/// same constant for both.
///
/// Returns the vertex index past the last one written.
fn appendDecoratedBorderVerts(
    verts: []app_mod.Vertex,
    start_idx: usize,
    window_w: f32,
    window_h: f32,
    border_color: [4]f32,
    grid_id: i64,
) usize {
    const w_ndc: f32 = @as(f32, @floatFromInt(app_mod.CMDLINE_BORDER_WIDTH)) / (window_w / 2.0);
    const h_ndc: f32 = @as(f32, @floatFromInt(app_mod.CMDLINE_BORDER_WIDTH)) / (window_h / 2.0);
    const tex: [2]f32 = .{ -1.0, -1.0 };
    var idx = start_idx;
    // top, bottom, left, right
    idx = app_mod.addRectVerts(verts, idx, -1.0, 1.0, 2.0, h_ndc, border_color, tex, grid_id);
    idx = app_mod.addRectVerts(verts, idx, -1.0, -1.0 + h_ndc, 2.0, h_ndc, border_color, tex, grid_id);
    idx = app_mod.addRectVerts(verts, idx, -1.0, 1.0 - h_ndc, w_ndc, 2.0 - 2.0 * h_ndc, border_color, tex, grid_id);
    idx = app_mod.addRectVerts(verts, idx, 1.0 - w_ndc, 1.0 - h_ndc, w_ndc, 2.0 - 2.0 * h_ndc, border_color, tex, grid_id);
    return idx;
}

/// The background colour a decorated surface should paint, taken from the
/// first background quad the core sent. Both decorated draw paths -- the
/// cmdline and the message surfaces -- resolved it this way.
///
/// A frame with no background quad at all reuses the last one seen for this
/// grid; without that a transient all-glyph frame would flash the wrong
/// colour. A frame that has one refreshes the cache.
///
/// `orig` is what the core sent, which the caller needs to recognise which
/// vertices to make transparent; `adjusted` is what it should paint.
const DecoratedBgColor = struct { orig: [3]f32, adjusted: [3]f32 };

fn resolveDecoratedBgColor(app: *App, grid_id: i64, verts: []const app_mod.Vertex) DecoratedBgColor {
    var orig: [3]f32 = .{ 0.0, 0.0, 0.0 };
    var found = false;
    for (verts) |v| {
        if (v.texCoord[0] < 0) {
            orig = .{ v.color[0], v.color[1], v.color[2] };
            found = true;
            break;
        }
    }

    var shader_active = false;
    app.mu.lockUncancelable(core.clock.io());
    if (app.external_windows.get(grid_id)) |ew| {
        if (found) {
            ew.cached_bg_color = orig;
        } else if (ew.cached_bg_color) |cached| {
            orig = cached;
        }
        shader_active = ew.renderer.custom_shader_pipelines.items.len != 0;
    }
    app.mu.unlock(core.clock.io());

    // Under a custom shader the raw bg, as on macOS: the lightened one reads
    // as foreground to a luminance-keyed shader and hides its effect.
    if (shader_active) return .{ .orig = orig, .adjusted = orig };
    return .{ .orig = orig, .adjusted = app_mod.adjustBrightnessForCmdline(orig[0], orig[1], orig[2]) };
}

/// Whether the decorated surface of `kind` shows a copy-content button.
fn copyButtonEnabled(app: *App, kind: ExternalSurfaceKind) bool {
    return switch (kind) {
        .cmdline => app.config.cmdline.copy_button,
        .msg_show, .msg_history => app.config.messages.copy_button,
        .popupmenu, .normal => false,
    };
}

/// Width the copy-content button reserves on the trailing edge, in client
/// pixels. Zero when the surface has no button.
fn copyButtonReservedPx(app: *App, kind: ExternalSurfaceKind) c_int {
    if (!copyButtonEnabled(app, kind)) return 0;
    return app.scalePx(@as(c_int, app_mod.COPY_BUTTON_MARGIN_LEFT +
        app_mod.COPY_BUTTON_SIZE + app_mod.COPY_BUTTON_MARGIN_RIGHT));
}

/// Copy-button box in client pixels, or null when the surface has no button.
/// The cmdline is a single row so its button is centred vertically; the
/// multi-row message surfaces pin it near the top instead.
fn copyButtonRectPx(app: *App, kind: ExternalSurfaceKind, client_w: c_int, client_h: c_int) ?c.RECT {
    if (!copyButtonEnabled(app, kind)) return null;
    const size = app.scalePx(@as(c_int, app_mod.COPY_BUTTON_SIZE));
    const margin_right = app.scalePx(@as(c_int, app_mod.COPY_BUTTON_MARGIN_RIGHT));
    if (client_w <= size + margin_right or client_h < size) return null;

    const left = client_w - size - margin_right;
    const centred_top = @divTrunc(client_h - size, 2);
    const top = if (kind == .cmdline) centred_top else @min(margin_right, centred_top);
    return .{ .left = left, .top = top, .right = left + size, .bottom = top + size };
}

/// True when (x, y) in client coordinates falls on the copy-content button.
fn hitTestCopyButton(hwnd: c.HWND, app: *App, grid_id: i64, x: i32, y: i32) bool {
    var client: c.RECT = undefined;
    if (c.GetClientRect(hwnd, &client) == 0) return false;
    const rect = copyButtonRectPx(
        app,
        classifyExternalSurface(grid_id),
        client.right,
        client.bottom,
    ) orelse return false;
    return x >= rect.left and x < rect.right and y >= rect.top and y < rect.bottom;
}

const CopyTextResult = enum { copied, lock_busy, failed };

/// Copy a decorated surface's rendered text to the clipboard. `.copied` only
/// when text actually reached the clipboard, so the caller can show the
/// post-copy acknowledgement only for a copy that happened.
///
/// The text comes straight from the core's grid, so what lands on the
/// clipboard is exactly what the surface displays. The core holds its grid
/// lock for the whole of handleRedraw, so the read is a try-lock; a busy lock
/// reports `.lock_busy` for the caller to retry rather than stall the UI thread.
fn copyExternalSurfaceText(hwnd: c.HWND, app: *App, grid_id: i64) CopyTextResult {
    // Sized for a cmdline / notification; a longer :messages history falls
    // back to a heap buffer of the exact size the core reports.
    var stack_buf: [4096]u8 = undefined;
    const needed = core.zonvie_core_try_get_grid_text(app.corep, grid_id, &stack_buf, stack_buf.len);
    if (needed < 0) return .lock_busy;
    if (needed == 0) return .failed;

    const len: usize = @intCast(needed);
    if (len <= stack_buf.len) {
        return if (dialogs.setClipboardTextUtf8(hwnd, stack_buf[0..len])) .copied else .failed;
    }

    const heap_buf = app.alloc.alloc(u8, len) catch {
        if (applog.isEnabled()) applog.appLog("[win] copy_button: allocation failed len={d}\n", .{len});
        return .failed;
    };
    defer app.alloc.free(heap_buf);
    const second = core.zonvie_core_try_get_grid_text(app.corep, grid_id, heap_buf.ptr, heap_buf.len);
    if (second < 0) return .lock_busy;
    if (second == 0) return .failed;
    const ok = dialogs.setClipboardTextUtf8(hwnd, heap_buf[0..@min(len, @as(usize, @intCast(second)))]);
    return if (ok) .copied else .failed;
}

/// One copy-button read. A busy grid lock re-arms TIMER_COPY_BUTTON_RETRY
/// until the click's attempts run out (the macOS rule); the checkmark shows
/// only for a copy that happened.
fn runCopyAttempt(hwnd: c.HWND, app: *App, ext_win: *app_mod.ExternalWindow, grid_id: i64) void {
    switch (copyExternalSurfaceText(hwnd, app, grid_id)) {
        .copied => {
            ext_win.copy_attempts_left = 0;
            // Brief acknowledgement so the click has visible feedback even
            // though the surface itself does not change. A repeat click
            // re-arms the same timer id, which simply extends the checkmark.
            ext_win.copy_button_copied = true;
            _ = c.SetTimer(hwnd, app_mod.TIMER_COPY_BUTTON_REVERT, app_mod.COPY_BUTTON_REVERT_MS, null);
            _ = c.InvalidateRect(hwnd, null, c.FALSE);
        },
        .lock_busy => {
            if (render_pipeline_helpers.copyTextRetryAfterBusy(&ext_win.copy_attempts_left)) {
                _ = c.SetTimer(hwnd, app_mod.TIMER_COPY_BUTTON_RETRY, render_pipeline_helpers.copy_text_retry_interval_ms, null);
            } else if (applog.isEnabled()) {
                applog.appLog("[win] copy_button: gave up, grid lock unavailable grid_id={d}\n", .{grid_id});
            }
        },
        .failed => ext_win.copy_attempts_left = 0,
    }
}

/// Append the copy-content icon (or, just after a copy, the acknowledgement
/// checkmark) at the surface's trailing edge. Returns the
/// new vertex index, unchanged when the surface has no button. Reserve
/// app_mod.COPY_ICON_VERTS in the scratch buffer before calling.
fn appendCopyIconVerts(
    app: *App,
    kind: ExternalSurfaceKind,
    grid_id: i64,
    verts: []app_mod.Vertex,
    idx: usize,
    window_w: f32,
    window_h: f32,
    color: [4]f32,
    hovered: bool,
    copied: bool,
) usize {
    const rect = copyButtonRectPx(
        app,
        kind,
        @intFromFloat(window_w),
        @intFromFloat(window_h),
    ) orelse return idx;

    const half_w = window_w / 2.0;
    const half_h = window_h / 2.0;
    const x_ndc: f32 = @as(f32, @floatFromInt(rect.left)) / half_w - 1.0;
    const y_ndc: f32 = 1.0 - @as(f32, @floatFromInt(rect.top)) / half_h;
    const w_ndc: f32 = @as(f32, @floatFromInt(rect.right - rect.left)) / half_w;
    const h_ndc: f32 = @as(f32, @floatFromInt(rect.bottom - rect.top)) / half_h;

    var next = idx;
    if (hovered) {
        // Wash behind the icon, keyed off the icon colour so it stays visible
        // on both dark and light colorschemes (mirrors CopyContentButton's
        // hoverBackgroundColor on macOS).
        const wash: [4]f32 = .{ color[0], color[1], color[2], 0.22 };
        next = app_mod.addRoundFillVerts(verts, next, x_ndc, y_ndc, w_ndc, h_ndc, wash, grid_id);
    }
    return app_mod.addCopyIconVerts(verts, next, x_ndc, y_ndc, w_ndc, h_ndc, color, grid_id, copied);
}

/// Append the msg_show close badge in `look` (nothing while hidden or on
/// another surface). Returns the new vertex index. Reserve
/// app_mod.CLOSE_BADGE_VERTS in the scratch buffer before calling.
fn appendCloseBadgeVerts(
    app: *App,
    kind: ExternalSurfaceKind,
    grid_id: i64,
    verts: []app_mod.Vertex,
    idx: usize,
    window_w: f32,
    window_h: f32,
    tint: [4]f32,
    look: core.frontend_rules.MsgCloseBadgeLook,
) usize {
    if (look == .hidden) return idx;
    const rect = closeBadgeRectPx(app, kind, @intFromFloat(window_w), @intFromFloat(window_h)) orelse return idx;
    const paint = core.frontend_rules.msgCloseBadgePaint(look, app.dpi_scale);
    const half_w = window_w / 2.0;
    const half_h = window_h / 2.0;
    return app_mod.addCloseBadgeVerts(
        verts,
        idx,
        @as(f32, @floatFromInt(rect.left)) / half_w - 1.0,
        1.0 - @as(f32, @floatFromInt(rect.top)) / half_h,
        @as(f32, @floatFromInt(rect.right - rect.left)) / half_w,
        @as(f32, @floatFromInt(rect.bottom - rect.top)) / half_h,
        tint,
        paint.fill_alpha,
        grid_id,
    );
}

/// Copy core content into `dst` at `start` through `ndc`. A bg quad within
/// 0.005 of `match_bg` turns transparent so the window's own bg rect (blur, a
/// shader) shows through; cursor quads are exempt, and `hide_cursor` hides
/// them. Returns the index after the copy.
fn appendDecoratedContent(
    dst: []app_mod.Vertex,
    start: usize,
    verts: []const app_mod.Vertex,
    ndc: ContentNdcTransform,
    match_bg: ?[3]f32,
    hide_cursor: bool,
) usize {
    const tolerance: f32 = 0.005;
    for (verts, start..) |v, i| {
        const d = &dst[i];
        d.* = v;
        d.position[0] = v.position[0] * ndc.scale_x + ndc.offset_x;
        d.position[1] = v.position[1] * ndc.scale_y + ndc.offset_y;
        if ((v.deco_flags & core.DECO_CURSOR) != 0) {
            if (hide_cursor) d.color[3] = 0.0;
            continue;
        }
        const bg = match_bg orelse continue;
        if (v.texCoord[0] < 0 and
            @abs(v.color[0] - bg[0]) < tolerance and
            @abs(v.color[1] - bg[1]) < tolerance and
            @abs(v.color[2] - bg[2]) < tolerance)
        {
            d.color[3] = 0.0;
        }
    }
    return start + verts.len;
}

/// Returns false when the surface, its window or the cell metrics have no
/// size and nothing was drawn: the caller must not present the stale back
/// buffer.
fn drawDecoratedExternalSurface(
    kind: ExternalSurfaceKind,
    g: *d3d11.Renderer,
    app: *App,
    grid_id: i64,
    verts: []const app_mod.Vertex,
    vert_count: usize,
    cmdline_firstc: u8,
    scratch: *std.ArrayListUnmanaged(app_mod.Vertex),
    glow: app_mod.GlowPaintSettings,
) !bool {
    const content = verts[0..vert_count];
    const window_w: f32 = @floatFromInt(g.width);
    const window_h: f32 = @floatFromInt(g.height);
    // Set by a surface whose fill carries all its alpha (see DrawOpts).
    var clear_transparent = false;
    const total: usize = switch (kind) {
        .cmdline, .msg_show, .msg_history => blk: {
            app.mu.lockUncancelable(core.clock.io());
            const ext_win_relookup = app.external_windows.get(grid_id);
            const content_rows = if (ext_win_relookup) |ew| ew.surf.surface.rows else 0;
            const content_cols = if (ext_win_relookup) |ew| ew.surf.surface.cols else 0;
            const copy_hover = if (ext_win_relookup) |ew| ew.copy_button_hover else false;
            const copy_copied = if (ext_win_relookup) |ew| ew.copy_button_copied else false;
            const badge_look: core.frontend_rules.MsgCloseBadgeLook = if (ext_win_relookup) |ew| ew.msg_chrome.look() else .hidden;
            const cell_w = app.cell_w_px;
            const cell_h = app.rowHeightPx();
            const hide_cursor_for_ime = kind == .cmdline and app.ime_composing;
            const border_color: [4]f32 = .{ app.cmdline_border_color[0], app.cmdline_border_color[1], app.cmdline_border_color[2], 1.0 };
            const icon_color: [4]f32 = .{ app.cmdline_icon_color[0], app.cmdline_icon_color[1], app.cmdline_icon_color[2], 1.0 };
            app.mu.unlock(core.clock.io());

            if (content_rows == 0 or content_cols == 0) return false;
            if (!(window_w > 0 and window_h > 0 and cell_w > 0 and cell_h > 0)) return false;

            const content_origin = decoratedContentOriginPx(app, kind);
            const ndc = decoratedContentNdcTransform(content_origin.x, content_origin.y, window_w, window_h);

            const extra_verts: usize = if (kind == .cmdline) 6 + 24 + 20 + app_mod.COPY_ICON_VERTS else 6 + app_mod.COPY_ICON_VERTS + app_mod.CLOSE_BADGE_VERTS;
            scratch.clearRetainingCapacity();
            try scratch.resize(app.alloc, vert_count + extra_verts);
            const out = scratch.items;

            const bg = resolveDecoratedBgColor(app, grid_id, content);
            var idx = app_mod.addRectVerts(out, 0, -1.0, 1.0, 2.0, 2.0, .{ bg.adjusted[0], bg.adjusted[1], bg.adjusted[2], app.config.window.opacity }, .{ -1.0, -1.0 }, grid_id);
            idx = appendDecoratedContent(out, idx, content, ndc, bg.orig, hide_cursor_for_ime);

            if (kind == .cmdline) {
                idx = appendDecoratedBorderVerts(out, idx, window_w, window_h, border_color, grid_id);
                const icon_x_px: f32 = @floatFromInt(cmdlinePaddingPx(app) + app.scalePx(@as(c_int, app_mod.CMDLINE_ICON_MARGIN_LEFT)));
                const icon_size_px: f32 = @floatFromInt(app.scalePx(@as(c_int, app_mod.CMDLINE_ICON_SIZE)));
                const icon_y_px: f32 = (window_h - icon_size_px) / 2.0;
                const icon_x_ndc: f32 = icon_x_px / (window_w / 2.0) - 1.0;
                const icon_y_ndc: f32 = 1.0 - icon_y_px / (window_h / 2.0);
                const icon_w_ndc: f32 = icon_size_px / (window_w / 2.0);
                const icon_h_ndc: f32 = icon_size_px / (window_h / 2.0);
                if (cmdline_firstc == '/' or cmdline_firstc == '?') {
                    idx = app_mod.addSearchIconVerts(out, idx, icon_x_ndc, icon_y_ndc, icon_w_ndc, icon_h_ndc, icon_color, grid_id);
                } else {
                    idx = app_mod.addChevronIconVerts(out, idx, icon_x_ndc, icon_y_ndc, icon_w_ndc, icon_h_ndc, icon_color, grid_id);
                }
            }
            idx = appendCopyIconVerts(app, kind, grid_id, out, idx, window_w, window_h, icon_color, copy_hover, copy_copied);
            break :blk appendCloseBadgeVerts(app, kind, grid_id, out, idx, window_w, window_h, icon_color, badge_look);
        },
        .popupmenu => blk: {
            if (!(window_w > 0 and window_h > 0)) return false;

            scratch.clearRetainingCapacity();
            try scratch.resize(app.alloc, vert_count + 6 + 24);
            const out = scratch.items;

            app.mu.lockUncancelable(core.clock.io());
            const border_color: [4]f32 = .{ app.cmdline_border_color[0], app.cmdline_border_color[1], app.cmdline_border_color[2], 1.0 };
            // The Pmenu bg from on_popupmenu_show, not the first bg quad: that
            // can be the PmenuSel row.
            const pmenu_rgb: u32 = if (app.popupmenu_bg_rgb != 0xFFFFFFFF) app.popupmenu_bg_rgb else app.cached_pmenu_bg;
            const pmenu_alpha: f32 = app.popupmenu_bg_alpha;
            clear_transparent = pmenu_alpha < 1.0;
            const shader_active = if (app.external_windows.get(grid_id)) |ew| ew.renderer.custom_shader_pipelines.items.len != 0 else false;
            app.mu.unlock(core.clock.io());

            // As the cmdline and macOS's popupmenu: one bg rect at the window
            // opacity (lightened, or raw under a shader) and the Pmenu cells
            // made transparent, so blur and shaders show through them. Other
            // cells (PmenuSel, the scrollbar) stay opaque, unless 'pumblend'
            // is set: the rect then takes its alpha as well, and the core
            // sends those cells at that alpha, so what is behind the window
            // shows through the whole menu.
            var pmenu_orig: ?[3]f32 = null;
            var idx: usize = 0;
            if (pmenu_rgb != 0xFFFFFFFF) {
                const orig: [3]f32 = .{
                    @as(f32, @floatFromInt((pmenu_rgb >> 16) & 0xFF)) / 255.0,
                    @as(f32, @floatFromInt((pmenu_rgb >> 8) & 0xFF)) / 255.0,
                    @as(f32, @floatFromInt(pmenu_rgb & 0xFF)) / 255.0,
                };
                pmenu_orig = orig;
                const adjusted = if (shader_active) orig else app_mod.adjustBrightnessForCmdline(orig[0], orig[1], orig[2]);
                idx = app_mod.addRectVerts(out, 0, -1.0, 1.0, 2.0, 2.0, .{ adjusted[0], adjusted[1], adjusted[2], app.config.window.opacity * pmenu_alpha }, .{ -1.0, -1.0 }, grid_id);
            }

            // The popupmenu has no insets: its content starts at the window's
            // top-left.
            idx = appendDecoratedContent(out, idx, content, decoratedContentNdcTransform(0, 0, window_w, window_h), pmenu_orig, false);
            break :blk appendDecoratedBorderVerts(out, idx, window_w, window_h, border_color, grid_id);
        },
        .normal => unreachable,
    };
    const drawn = scratch.items[0..total];
    try g.drawEx(drawn, &[_]app_mod.Vertex{}, null, .{ .clear_transparent = clear_transparent });
    if (glow.enabled) {
        g.drawBloomFromVerts(drawn, &[_]app_mod.Vertex{}, glow.intensity, 0, 0, g.width, g.height);
    }
    return true;
}

fn drawNormalExternalSurface(
    g: *d3d11.Renderer,
    app: *App,
    ext_win: *app_mod.ExternalWindow,
    tbs_committed: *const app_mod.VertexSet,
    tbs_cursor: *const app_mod.CursorSet,
    grid_id: i64,
    cursor_blink_visible: bool,
    scrollbar_alphas: app_mod.ScrollbarAlphas,
    dirty_row_keys: []u32,
    force_full: bool,
    glow: app_mod.GlowPaintSettings,
    tbs_snap: app_mod.PaintSnapshot,
    row_h_px_snapshot: u32,
) !ExternalPresentFacts {
    ext_win.surf.paint.present_rects.clearRetainingCapacity();
    // The pre-commit path redraws every row; the row path narrows this.
    ext_win.paint_drew_content_rows = true;

    // Both paths share the same retained back_tex. Restore a prior
    // scrollbar before either path mutates or clears it.
    const restored_scrollbar_rects = try g.restoreScrollbarUnderlays();

    // Row-mode path: use per-row VB rendering with scissor (same as main window).
    if (tbs_committed.row_mode) {
        return try drawNormalExternalSurfaceRowMode(
            g,
            app,
            ext_win,
            tbs_committed,
            tbs_cursor,
            grid_id,
            cursor_blink_visible,
            scrollbar_alphas,
            dirty_row_keys,
            force_full,
            glow,
            tbs_snap,
            row_h_px_snapshot,
            restored_scrollbar_rects,
        );
    }

    // Before the first row commit: background and chrome only.
    ext_win.surf.dropRowVBs(app);
    const card = normalCardPaint(app, g.width, g.height);
    try g.drawEx(&.{}, &.{}, null, .{ .island = if (card) |k| k.island else null, .glow_enabled = glow.enabled, .glow_intensity = glow.intensity });
    _ = try drawCaptionOverlay(g, app, ext_win, grid_id);
    _ = try scrollbar.drawOverlay(app, g, scrollbar.externalBars(app, ext_win, grid_id), scrollbar_alphas, @intCast(g.width), @intCast(g.height), &ext_win.surf.paint.scrollbar_vb, &ext_win.surf.paint.scrollbar_vb_bytes);
    // drawEx redraws/clears the complete retained back texture.
    return .{ .force_full_rows = true };
}

/// A normal surface's editor card (normalCardPx) as its paint takes it, for a
/// `width_px` x `height_px` client: drawEx's card, drawn on full clears only
/// as the main window's, and the grid's insets.
const NormalCardPaint = struct { island: d3d11.Renderer.Island, grid: core.frontend_rules.EdgeInsetsPx };

fn normalCardPaint(app: *App, width_px: u32, height_px: u32) ?NormalCardPaint {
    const l = normalCardPx(app, .normal) orelse return null;
    return .{ .grid = l.grid, .island = .{
        .left_px = l.card.left,
        .top_px = l.card.top,
        .right_px = @as(i32, @intCast(width_px)) - l.card.right,
        .bottom_px = @as(i32, @intCast(height_px)) - l.card.bottom,
        .radius_px = @intCast(app.scalePx(sidebar_caption.ISLAND_RADIUS_PT)),
        .ground_rgb = tabline_mod.islandGroundRgb(app.colorscheme_bg),
    } };
}

/// What a normal external paint's draw leaves for the present decision
/// (render_pipeline_helpers.presentGate, the main driver's gate).
const ExternalPresentFacts = struct {
    force_full_rows: bool,
    present_rects_overflowed: bool = false,
    custom_shader: bool = false,
};

/// Row-mode VB rendering for normal external windows.
/// Uses TBS committed set + drawRowModeSetupAndRowsFromSlots for lock-free rendering.
/// Then handles cursor overlay, scrollbar overlay, and bloom post-process.
fn drawNormalExternalSurfaceRowMode(
    g: *d3d11.Renderer,
    app: *App,
    ext_win: *app_mod.ExternalWindow,
    tbs_committed: *const app_mod.VertexSet,
    tbs_cursor: *const app_mod.CursorSet,
    grid_id: i64,
    cursor_blink_visible: bool,
    scrollbar_alphas: app_mod.ScrollbarAlphas,
    dirty_row_keys: []u32,
    force_full: bool,
    glow: app_mod.GlowPaintSettings,
    tbs_snap: app_mod.PaintSnapshot,
    row_h_px_snapshot: u32,
    /// By scrollbar.Axis (Renderer.restoreScrollbarUnderlays).
    restored_scrollbar_rects: [2]?c.RECT,
) !ExternalPresentFacts {
    const log_enabled = applog.isEnabled();
    // A root grid in its own font is laid out in that font's rows.
    const fallback_row_h: u32 = if (tbs_snap.layers.root()) |l| @intCast(l.rowHeightPx(@intCast(row_h_px_snapshot))) else row_h_px_snapshot;
    const row_h_px: i32 = @intCast(fallback_row_h);
    // Reserve the scrollbar strip in "column" layout, as the main window's
    // paint does; without it the rightmost column was drawn under the track.
    const effective_w = app_mod.effectiveContentWidthAt(app, g.width, ext_win.dpi_scale);
    // In an editor card the grid sits past its margin and padding, as the
    // main window's does; without one every inset is 0.
    const card = normalCardPaint(app, g.width, g.height);
    const grid_insets: core.frontend_rules.EdgeInsetsPx = if (card) |k| k.grid else .{};
    const x_offset_px: i32 = grid_insets.left;
    const y_offset_px: i32 = grid_insets.top;
    const content_right: i32 = render_pipeline_helpers.mainContentRightPx(effective_w, g.width, @intCast(x_offset_px), @intCast(grid_insets.right));

    // back_tex is persistent, so we only need to redraw dirty rows. Present
    // queues the resulting damage for every FLIP_SEQUENTIAL buffer; each
    // rotating buffer catches up from back_tex when it next becomes current.
    // Transparency mode (opacity < 1.0) must also force full rows:
    // premultiplied alpha blending accumulates alpha on redrawn rows
    // unless back_tex is cleared first, which requires force_full to
    // set preserve_back=false → should_clear=true in drawEx.
    // Layers do NOT force full rows: they carry their own per-layer redraw
    // plan (planLayerFrame / drawSurfaceLayers), the same one the main window
    // runs, and forcing every row here skipped the root's pixel-copy scroll
    // and the plan's own partial redraw for the sake of a float sitting on the
    // surface.
    const has_layers = tbs_snap.layers.len > 1;
    // The cursor moving to another grid does force one, though. The row left
    // over from the last paint is that grid's own row, and the only origin
    // this frame knows is the one the cursor is on NOW: a cursor leaving a
    // float at surface row 11 would have row 1 repainted instead, and the old
    // block would sit in the float until something else happened to redraw it.
    // A window switch is a user action, and the frames around one are already
    // repainting most of the surface, so buying correctness with a full paint
    // costs little. Placing each remembered row with its own grid would be the
    // narrower fix; it needs the surface coordinates of a grid that may no
    // longer be placed, which is more machinery than the case is worth.
    const cursor_grid_changed = tbs_snap.cursor_layer_grid_id != ext_win.surf.paint.last_painted_cursor_grid;
    const paint_policy = render_pipeline_helpers.paintPolicy(.{
        .force_full = force_full,
        .cursor_grid_changed = cursor_grid_changed,
        .glow_enabled = glow.enabled,
        .opacity = g.opacity,
        .back_tex_valid = ext_win.back_tex_valid,
    });
    const force_full_rows = paint_policy.force_full_rows;

    // Build sorted, deduplicated rows_to_draw list in per-window scratch.
    const rows_to_draw = &ext_win.surf.paint.rows_to_draw;

    const ext_rows = tbs_committed.rows;
    if (!app_mod.computeRowsToDraw(
        app.alloc,
        rows_to_draw,
        force_full_rows,
        dirty_row_keys,
        ext_rows,
        ext_rows, // max_valid_row = total rows (no row_verts_len / rows mismatch on ext)
    )) return error.OutOfMemory;

    const cursor_row_before = ext_win.surf.paint.last_painted_cursor_row;

    // The rows the cursor overlay would otherwise erase: where the previous
    // cursor was baked into back_tex, and where this one lands. Repainting
    // them from their own grid's vertices is what removes the previous cursor,
    // so the overlay's blink-off clear — a full-content-width band that would
    // wipe the layers drawn over this row — never has to run. Same two rows
    // the main window collects (window.zig's cursor_erase_rows).
    const cursor_erase_rows: [2]?u32 = .{
        cursor_row_before,
        tbs_cursor.last_cursor_row,
    };
    const cursor_on_root = tbs_snap.cursor_layer_grid_id == grid_id;
    // Where the cursor's own grid sits inside this surface. Its rows are that
    // grid's local rows, so everything that turns one into a surface rectangle
    // — the overlay draw and the present damage alike — has to add this.
    const cursor_layer_origin_px = render_pipeline_helpers.layerOriginPx(
        app_mod.SurfaceLayer,
        tbs_snap.layers.slice(),
        tbs_snap.cursor_layer_grid_id,
        grid_id,
    );
    const cursor_layer_x_px: i32 = cursor_layer_origin_px[0];
    const cursor_layer_y_px: i32 = cursor_layer_origin_px[1];
    // Unconditionally, as the main driver does for `cursor_grid == 1`. Claiming
    // both rows from their own grid's vertices is what removes the previous
    // cursor, including an in-place shape change that leaves the row otherwise
    // unchanged. This used to be claimed only when layers were present, and the
    // no-layer case was covered by the overlay's erase branch instead — a
    // full-content-width clear that the layer case already had to forbid.
    //
    // Whether content rows were drawn is read before the erase rows join them,
    // as the main driver reads it: a frame that only redraws the cursor's two
    // rows leaves the rest sampling the atlas as it was before the upload.
    ext_win.paint_drew_content_rows = app_mod.paintDrawsContentRows(rows_to_draw.items, tbs_snap.layer_damage);
    // macOS's line for a frame that keeps every content row. Here the cursor's
    // two rows are still repainted from their vertices, below.
    if (rows_to_draw.items.len == 0 and !force_full_rows and applog.isVerbose()) {
        applog.appLog("[render_trace] side=windows event=retained_content_reuse surface={d} root_row_draws=0\n", .{grid_id});
    }
    if (!render_pipeline_helpers.insertCursorEraseRows(
        app.alloc,
        rows_to_draw,
        cursor_erase_rows,
        ext_rows,
        cursor_on_root,
    )) return error.OutOfMemory;

    const has_cursor = tbs_cursor.verts.items.len > 0;
    const has_scrollbar_work = scrollbar_alphas.any() or
        restored_scrollbar_rects[0] != null or
        restored_scrollbar_rects[1] != null or
        g.hasScrollbarUnderlay();
    // A layer's own rows can be the only thing that changed: the host was
    // invalidated for exactly that, and grid 1 holds no cells under
    // ext_multigrid, so rows_to_draw is empty and the layer would never draw.
    const any_layer_dirty = has_layers and tbs_snap.layer_damage.len != 0;
    // A committed scroll is work too: acquireForPaint has already consumed
    // it, so returning here would lose the back_tex and row-VB shift for good.
    const has_scroll_work = tbs_snap.scroll_rect != null or tbs_snap.vb_shift != 0;
    // The root eases without layers too, and only the row pass ticks it.
    const has_ease_work = ext_win.surf.paint.easeMoving();
    // An animated window chain draws a new frame from rows that did not
    // change: the animation tick invalidates for exactly that.
    const has_chain_work = g.window_chains_need_animation;
    if (rows_to_draw.items.len == 0 and !force_full_rows and !has_cursor and
        !has_scrollbar_work and !any_layer_dirty and !has_scroll_work and !has_ease_work and !has_chain_work)
    {
        if (log_enabled) applog.appLog("[win] drawNormalExtRowMode: no dirty rows and no cursor, skip grid_id={d}\n", .{grid_id});
        ext_win.surf.paint.present_rects.clearRetainingCapacity();
        return .{ .force_full_rows = false };
    }

    // A root grid in its own font draws its bottom margin with its last row.
    const root_extent_h_px: u32 = if (tbs_snap.layers.root()) |l| @min(l.font_extent_h_px, g.height) else 0;
    const draw_params = app_mod.RowModeDrawParams{
        // The grid ends above the horizontal scrollbar's strip.
        .content_height = @max(app_mod.snappedContentHeight(g.height -| @as(u32, @intCast(grid_insets.bottom + hstripPx(app, .normal, ext_win.dpi_scale))), fallback_row_h, @intCast(y_offset_px)), root_extent_h_px),
        .root_extent_h_px = root_extent_h_px,
        .row_h_px = row_h_px,
        .layer_row_h_px = @intCast(row_h_px_snapshot),
        .x_offset = x_offset_px,
        .y_offset = y_offset_px,
        .content_right = content_right,
        .content_width = if (card != null) effective_w else null,
        .content_x_offset = if (card != null) @intCast(x_offset_px) else null,
        .content_y_offset = if (card != null) @intCast(y_offset_px) else null,
        .sidebar_right_width = if (card != null) @intCast(grid_insets.right) else null,
        .island = if (card) |k| k.island else null,
        .preserve_back = paint_policy.preserve_back,
        .root_rows_may_be_empty = has_layers,
        // The root layer drives the pixel space core vertices arrive in.
        .layer_origin_x_px = if (tbs_snap.layers.root()) |l| @floatFromInt(l.x_px) else 0,
        .layer_origin_y_px = if (tbs_snap.layers.root()) |l| @floatFromInt(l.y_px) else 0,
    };

    // Damage for this frame: every row span plus one rectangle per layer. The
    // layer rectangles are appended by the row pass under the lock its plan
    // runs in, the spans after the draws. The pass can grow the redraw set
    // (scroll ghosts, rows a layer was dragged onto), never past the row count.
    var present = app_mod.PresentRectBuilder.begin(
        &ext_win.surf.paint.present_rects,
        app.alloc,
        // The singletons include a restored and a captured rect for each of
        // the two scrollbars.
        render_pipeline_helpers.presentRectCapacity(ext_rows, ext_rows, tbs_snap.layers.len, 8),
    );

    // Window shader chains, as the main driver reconciles them before its
    // frame; here the root grid is a window too. The uniforms a first state
    // reads were synced before it existed, and the animation timer is the
    // main window's: one more paint, and a WM_APP_SHADER_CHAINS, follow.
    {
        const had_chains = g.window_chain_count != 0;
        const animated = g.window_chains_need_animation;
        app_mod.reconcileSurfaceWindowChains(app, g, tbs_snap.layers.slice(), grid_id, &ext_win.window_chain_unnamed_key);
        if (!had_chains and g.window_chain_count != 0) {
            app_mod.requestSurfaceFullPaint(app, &ext_win.surf);
            _ = c.InvalidateRect(g.hwnd, null, c.FALSE);
        }
        if (g.window_chains_need_animation != animated) if (app.hwnd) |main_hwnd| {
            if (app.shader_chains_posted.cmpxchgStrong(false, true, .release, .monotonic) == null and
                c.PostMessageW(main_hwnd, app_mod.WM_APP_SHADER_CHAINS, 0, 0) == 0)
            {
                app.shader_chains_posted.store(false, .release);
            }
        };
    }

    // Shared with the main window. An external window's back_tex is always
    // valid, so preserving it is exactly "not a full redraw".
    const pass = try app_mod.drawSurfaceRowPass(g, app, .of(&ext_win.surf), .{
        .snapshot = tbs_snap,
        .rows_to_draw = rows_to_draw,
        .row_vb_len = @intCast(tbs_committed.rows),
        .total_rows = ext_rows,
        .preserve_back = paint_policy.preserve_back,
        .cell_w_px = @intCast(@max(1, app.cell_w_px)),
        .layer_present = .{
            .present = &present,
            .right = @intCast(g.width),
            .bottom = y_offset_px + @as(i32, @intCast(draw_params.content_height)),
            .cursor_grid = tbs_snap.cursor_layer_grid_id,
            .cursor_rows = cursor_erase_rows,
        },
        .ease = app_mod.LayerEaseInput.of(app),
        .frame = .{
            .root_grid_id = grid_id,
            .layers = &.{},
            .row_map = tbs_committed.row_map.items,
            .rows_to_draw = &.{},
            .cursor_verts = tbs_cursor.verts.items,
            .cursor_row = tbs_cursor.last_cursor_row,
            .cursor_grid = tbs_snap.cursor_layer_grid_id,
            .cursor_erase_rows = cursor_erase_rows,
            .cursor_layer_origin = .{ @floatFromInt(cursor_layer_x_px), @floatFromInt(cursor_layer_y_px) },
            .blink_visible = cursor_blink_visible,
            .force_full_rows = force_full_rows,
            .glow = if (glow.enabled) app_mod.RowFrameGlow{
                .intensity = glow.intensity,
                .radius_scale = glow.radius_scale,
                .cursor_visible = cursor_blink_visible,
            } else null,
            .draw_params = draw_params,
            .log_enabled = log_enabled,
        },
    });
    const row_frame = pass.frame;
    const scroll_damage = pass.scroll_damage;

    if (log_enabled) {
        applog.appLog(
            "[win] drawNormalExtRowMode: grid_id={d} drawn={d} skipped={d} failed={d} rows_to_draw={d}\n",
            .{ grid_id, row_frame.rows.metrics.drawn_rows, row_frame.rows.metrics.skipped_empty, row_frame.rows.metrics.failed_rows, rows_to_draw.items.len },
        );
    }
    if (row_frame.row_vb_budget_exceeded) return error.RowVBPhysicalBudgetExceeded;
    // This frame is incomplete: fail the paint the same way a root row does,
    // rather than present missing or mismatched rows and let the consumed
    // redraw plan make them permanent.
    if (row_frame.incomplete()) return error.RowVBRenderFailed;

    // Build the exact retained-back damage before drawing the overlays below.
    // The renderer carries this damage independently for every rotating flip
    // buffer, so a buffer not current this frame catches up when it rotates in.
    // The row-run spans the main driver builds too (rowSpanRects), written
    // into the rows + 6 slots reserved before the layer plan above, which
    // publishes each drawn layer's rectangle into the same list.
    present.addRowSpans(rows_to_draw.items, y_offset_px, @intCast(g.width), row_h_px);
    if (root_extent_h_px > 0 and ext_rows > 0 and std.mem.indexOfScalar(u32, rows_to_draw.items, ext_rows - 1) != null) {
        const band = app_mod.rootRowBandPx(ext_rows - 1, ext_rows, row_h_px, root_extent_h_px);
        present.add(.{ .left = 0, .top = y_offset_px + band[0], .right = @intCast(g.width), .bottom = y_offset_px + band[1] });
    }
    present.addOpt(scroll_damage);
    for (restored_scrollbar_rects) |restored| present.addOpt(restored);
    // An animated chain changed the frame copy with no row redrawn: without
    // this the present gate sees no damage and keeps the old frame.
    if (has_chain_work) present.add(.{ .left = 0, .top = 0, .right = @intCast(g.width), .bottom = @intCast(g.height) });

    // Cursor shape/blink changes can clear/redraw a row even when no content
    // row was dirty. Shared with the main driver.
    const cursor_damage = render_pipeline_helpers.cursorDamageRects(
        c.RECT,
        cursor_erase_rows,
        core.cursor_rect.bounds(
            app_mod.Vertex,
            tbs_cursor.verts.items,
            @floatFromInt(x_offset_px + cursor_layer_x_px),
            @floatFromInt(y_offset_px + cursor_layer_y_px),
        ),
        x_offset_px,
        y_offset_px,
        content_right,
        cursor_layer_y_px,
        app_mod.layerCellPx(tbs_snap.layers.slice(), tbs_snap.cursor_layer_grid_id, 0, row_h_px)[1],
        @intCast(g.width),
        @intCast(g.height),
    );
    for (cursor_damage) |rc| present.addOpt(rc);

    // Scrollbar overlay. Capture the clean, fully-composited strip after
    // bloom so restoring it on the next fade tick does not punch a no-glow
    // seam through the right edge.
    // Before the scrollbar, whose underlay capture then holds the buttons.
    {
        const caption_rect = try drawCaptionOverlay(g, app, ext_win, grid_id);
        // Drawn after the window stage: into the frame copy as well.
        if (caption_rect) |rc| if (g.window_chain_count != 0) g.syncWindowCompositeRect(rc);
        present.addOpt(caption_rect);
    }
    for (try scrollbar.drawOverlay(app, g, scrollbar.externalBars(app, ext_win, grid_id), scrollbar_alphas, @intCast(g.width), @intCast(g.height), &ext_win.surf.paint.scrollbar_vb, &ext_win.surf.paint.scrollbar_vb_bytes)) |captured| present.addOpt(captured);

    // The producers above can name rows past the surface -- a stale
    // `cursor_row_before` after a shrink, a scroll rect, a restored scrollbar
    // rect.
    present.finish(g.width, g.height);

    // A custom shader writes the complete current swapchain buffer, so the
    // gate marks all rotating buffers full and disabling the shader cannot
    // expose stale shader pixels outside this frame's terminal dirty
    // rectangles. A rect that could not be added presents in full too.
    return .{
        .force_full_rows = force_full_rows,
        .present_rects_overflowed = present.full,
        .custom_shader = g.custom_shader_pipelines.items.len != 0,
    };
}

pub fn onExternalWindow(ctx: ?*anyopaque, grid_id: i64, win: i64, rows: u32, cols: u32, start_row: i32, start_col: i32) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (applog.isEnabled()) applog.appLog("[win] on_external_window: grid_id={d} win={d} rows={d} cols={d} pos=({d},{d})\n", .{ grid_id, win, rows, cols, start_row, start_col });

    app.mu.lockUncancelable(core.clock.io());
    defer app.mu.unlock(core.clock.io());

    // Check if already exists. If the existing entry is is_pending_close
    // (queued for destruction by an earlier on_external_window_close —
    // typically from resetSessionState clearing channel-bound state at a
    // :restart / :connect boundary), we must NOT short-circuit: the new
    // session can legitimately reuse the same grid_id, and rejecting it
    // here would leave the new server's window unattached. The pending
    // close message is already in the UI thread queue ahead of the
    // create message we are about to post, so FIFO ordering guarantees
    // the old window is destroyed before the new one is created.
    if (app.external_windows.get(grid_id)) |existing| {
        if (!existing.is_pending_close) {
            // Core emits this callback again when rows/cols or anchor position
            // change. Queue it through the same revisioned lifecycle path so
            // the UI thread updates the existing HWND transactionally.
            if (applog.isEnabled()) applog.appLog("[win] external window geometry changed for grid_id={d}\n", .{grid_id});
        } else {
            if (applog.isEnabled()) applog.appLog("[win] external window for grid_id={d} is pending close; queueing new request behind it\n", .{grid_id});
        }
    }

    // Coalesce: if the queue already has a request for this grid_id (UI
    // thread hasn't dequeued it yet, or all pending entries for this
    // grid_id are blocked by an is_pending_close existing window),
    // replace its mutable fields in place but PRESERVE the existing
    // entry's seq. The original WM_APP_CREATE_EXTERNAL_WINDOW message
    // already in the UI queue carries that seq in lParam, and the
    // handler will match exactly the entry whose seq matches. If creation is
    // already using an older snapshot, update_revision retains the replaced
    // data for a following in-place geometry pass.
    //
    // Without coalesce, multiple enqueues for the same grid_id would
    // each spawn a createExternalWindowOnUIThread; the second put()
    // would overwrite the first window's HWND in external_windows —
    // leaking the first and confusing the close handler.
    for (app.pending_external_windows.items, 0..) |item, i| {
        if (item.grid_id == grid_id) {
            // An in-progress request cancelled by a preceding close belongs to
            // the old lifecycle generation. Keep it only until its creator
            // unwinds; a reopened same grid gets a fresh seq/queue entry.
            if (item.cancel_requested) continue;
            app.pending_external_windows.items[i] = .{
                .grid_id = grid_id,
                .win = win,
                .rows = rows,
                .cols = cols,
                .start_row = start_row,
                .start_col = start_col,
                .seq = item.seq, // preserve so existing in-flight message still matches
                .session_generation = app.external_session_generation.load(.acquire),
                .create_in_progress = item.create_in_progress,
                .update_revision = item.update_revision +% 1,
            };
            if (applog.isEnabled()) applog.appLog("[win] coalesced pending external window request for grid_id={d} (seq={d})\n", .{ grid_id, item.seq });
            return;
        }
    }

    // No existing pending entry: take a fresh seq, append, post.
    const seq = app.pending_external_seq_counter;
    app.pending_external_seq_counter += 1;

    app.pending_external_windows.append(app.alloc, .{
        .grid_id = grid_id,
        .win = win,
        .rows = rows,
        .cols = cols,
        .start_row = start_row,
        .start_col = start_col,
        .seq = seq,
        .session_generation = app.external_session_generation.load(.acquire),
    }) catch |e| {
        if (applog.isEnabled()) applog.appLog("[win] failed to queue external window request: {any}\n", .{e});
        if (app.corep) |corep| core.zonvie_core_abort_flush(corep);
        return;
    };
    if (app.hwnd) |main_hwnd| {
        if (c.PostMessageW(main_hwnd, app_mod.WM_APP_CREATE_EXTERNAL_WINDOW, 0, @bitCast(seq)) == 0) {
            // This callback runs on the core thread, which cannot arm a timer
            // owned by the UI thread. Remove the unwakeable entry and abort the
            // flush so the normal core retry invokes this callback again.
            if (applog.isEnabled()) applog.appLog("[win] onExternalWindow: PostMessageW failed for grid_id={d} seq={d}, dropping queued request\n", .{ grid_id, seq });
            var k: usize = 0;
            while (k < app.pending_external_windows.items.len) {
                if (app.pending_external_windows.items[k].seq == seq) {
                    _ = app.pending_external_windows.orderedRemove(k);
                    break;
                }
                k += 1;
            }
            // The lifecycle callback has no return value. Abort the enclosing
            // core flush so it does not publish this grid as known; the normal
            // flush retry will invoke onExternalWindow again.
            if (app.corep) |corep| core.zonvie_core_abort_flush(corep);
        }
    } else {
        _ = app.pending_external_windows.pop();
        if (app.corep) |corep| core.zonvie_core_abort_flush(corep);
    }
}

/// Post wakes for every queued create that is not already executing. This is
/// called only from the UI thread. PostMessageW does not dispatch synchronously,
/// so it is safe to keep app.mu while walking the allocation-free pending list.
pub fn wakePendingExternalWindowCreates(app: *App) void {
    const main_hwnd = app.hwnd orelse return;
    var post_failed = false;

    app.mu.lockUncancelable(core.clock.io());
    if (app.external_window_create_in_progress) {
        app.mu.unlock(core.clock.io());
        return;
    }
    for (app.pending_external_windows.items) |item| {
        if (item.create_in_progress) continue;
        if (c.PostMessageW(main_hwnd, app_mod.WM_APP_CREATE_EXTERNAL_WINDOW, 0, @bitCast(item.seq)) == 0) {
            post_failed = true;
            break;
        }
    }
    app.mu.unlock(core.clock.io());

    if (post_failed) {
        retryPendingExternalWindowCreates(app);
    }
}

/// UI-thread-only fallback after a fallible create step retained its request.
pub fn retryPendingExternalWindowCreates(app: *App) void {
    const main_hwnd = app.hwnd orelse return;
    if (app.external_create_retry_armed) return;

    const delay_ms = app.external_create_retry_delay_ms;
    app.external_create_retry_delay_ms = render_pipeline_helpers.nextBackoffDelayMs(delay_ms, app_mod.EXTERNAL_CREATE_RETRY_MAX_MS);
    app.external_create_retry_generation +%= 1;
    if (app.external_create_retry_generation == 0) app.external_create_retry_generation = 1;
    const generation = app.external_create_retry_generation;
    app.external_create_retry_deadline_ms = c.GetTickCount64() + delay_ms;
    app.external_create_retry_armed = true;
    app.external_create_retry_needed = false;

    if (window_mod.scheduleReliableWindowMessage(
        main_hwnd,
        app_mod.WM_APP_EXTERNAL_CREATE_RETRY_FALLBACK,
        generation,
        @bitCast(app.window_wake_cookie),
        delay_ms,
    )) {
        app.external_create_retry_fallback_wake_issued = false;
        return;
    }

    // The main message loop waits on this deadline directly, so retry
    // liveness does not depend on allocating either kind of Win32 timer.
    app.external_create_retry_fallback_wake_issued = true;
}

pub fn consumeExternalCreateRetryWake(app: *App, generation: u32) void {
    if (!app.external_create_retry_armed or app.external_create_retry_generation != generation) return;
    app.external_create_retry_armed = false;
    app.external_create_retry_deadline_ms = 0;
    wakePendingExternalWindowCreates(app);
}

pub fn serviceDeferredRetries(app: *App, now_ms: u64) void {
    _ = app_mod.g_external_create_retry_delivery_failed.swap(false, .acq_rel);
    if (app.external_create_retry_armed and
        app.external_create_retry_deadline_ms != 0 and
        app.external_create_retry_deadline_ms <= now_ms)
    {
        consumeExternalCreateRetryWake(app, app.external_create_retry_generation);
    }
    servicePaintRetryDeadlines(app, now_ms);
    if (!app.external_create_retry_needed or app.external_create_retry_armed) return;
    app.external_create_retry_needed = false;
    retryPendingExternalWindowCreates(app);
}

fn servicePaintRetryDeadlines(app: *App, now_ms: u64) void {
    if (app.external_paint_retry_deadline_ms == 0 or app.external_paint_retry_deadline_ms > now_ms) return;

    var next_deadline_ms: u64 = 0;
    app.mu.lockUncancelable(core.clock.io());
    var it = app.external_windows.valueIterator();
    while (it.next()) |ext_win_ptr| {
        const ext_win = ext_win_ptr.*;
        if (ext_win.surf.paint_retry_deadline_ms != 0 and ext_win.surf.paint_retry_deadline_ms <= now_ms) {
            ext_win.surf.paint_retry_deadline_ms = 0;
            _ = ext_win.surf.paint_retry.timerFired(ext_win.surf.paint_retry.generation);
            _ = c.InvalidateRect(ext_win.hwnd, null, c.FALSE);
        } else if (ext_win.surf.paint_retry_deadline_ms != 0 and
            (next_deadline_ms == 0 or ext_win.surf.paint_retry_deadline_ms < next_deadline_ms))
        {
            next_deadline_ms = ext_win.surf.paint_retry_deadline_ms;
        }
    }
    app.mu.unlock(core.clock.io());
    app.external_paint_retry_deadline_ms = next_deadline_ms;
}

pub fn nextPaintRetryDeadlineMs(app: *App) u64 {
    return app.external_paint_retry_deadline_ms;
}

pub fn resetExternalCreateRetryIfIdle(app: *App) void {
    app.mu.lockUncancelable(core.clock.io());
    const idle = app.pending_external_windows.items.len == 0;
    app.mu.unlock(core.clock.io());
    if (!idle) return;
    app.external_create_retry_delay_ms = app_mod.EXTERNAL_CREATE_RETRY_INTERVAL_MS;
    app.external_create_retry_generation +%= 1;
    if (app.external_create_retry_generation == 0) app.external_create_retry_generation = 1;
    app.external_create_retry_armed = false;
    app.external_create_retry_needed = false;
    app.external_create_retry_fallback_wake_issued = false;
    app.external_create_retry_deadline_ms = 0;
}

pub const ExternalWindowCreateResult = enum {
    published,
    obsolete,
    retry,
};

/// Apply a pre-window vertex capture into a newly-created external surface.
/// Caller holds app.mu. Every fallible reservation happens before dimensions
/// and vertex contents are published; on failure the pending capture remains
/// intact and a later WM_PAINT retries this function.
fn applyPendingExternalVerticesLocked(app: *App, grid_id: i64, ext_win: *app_mod.ExternalWindow) bool {
    var pending_idx: ?usize = null;
    for (app.pending_external_verts.items, 0..) |pv, i| {
        if (pv.grid_id == grid_id) {
            pending_idx = i;
            break;
        }
    }
    const idx = pending_idx orelse return true;

    const pv = &app.pending_external_verts.items[idx];
    const row_count = pv.surface.row_verts.items.len;

    // A window published during an active core flush joins that transaction.
    // Seed its write set so later row callbacks and onFlushEnd publish one
    // complete frame; outside a flush, initialize the committed set directly.
    const cs = if (ext_win.surf.tbs.is_in_flush)
        ext_win.surf.tbs.writeSet()
    else
        &ext_win.surf.tbs.sets[ext_win.surf.tbs.committed_index];
    if (ext_win.surf.tbs.is_in_flush) {
        if (!ext_win.surf.tbs.prepareRowSyncTracking(app.alloc, row_count)) return false;
        ext_win.surf.tbs.requireFullRowSync();
    }
    if (row_count != 0 and !cs.ensureRowStorage(app.alloc, @intCast(row_count - 1))) return false;
    for (pv.surface.row_verts.items, 0..) |src_row, row_idx| {
        const mapping = &cs.row_map.items[row_idx];
        if (mapping.slot == app_mod.SLOT_NONE) {
            const new_idx = ext_win.surf.tbs.pool.acquireSlot(app.alloc) orelse return false;
            mapping.slot = new_idx;
            ext_win.surf.tbs.pool.retain(new_idx);
        }
        const slot = ext_win.surf.tbs.pool.slotPtr(mapping.slot);
        slot.verts.ensureTotalCapacity(app.alloc, src_row.verts.items.len) catch return false;
    }
    if (!ext_win.surf.tbs.reserveMainCursorCapacity(app.alloc, pv.surface.cursor_verts.items.len)) return false;

    // All allocations succeeded. Publish the complete surface atomically
    // while app.mu still excludes core vertex callbacks.
    ext_win.surf.surface.rows = pv.surface.rows;
    ext_win.surf.surface.cols = pv.surface.cols;
    // Joined the open flush above: onFlushEnd owes this window the
    // invalidate. Outside a flush the caller invalidates it.
    if (ext_win.surf.tbs.is_in_flush) ext_win.surf.flush_needs_invalidate = true;

    cs.row_mode = true;
    cs.rows = pv.surface.rows;
    cs.cols = pv.surface.cols;
    cs.metrics_gen = pv.metrics_gen;
    for (pv.surface.row_verts.items, 0..) |src_row, row_idx| {
        const slot = ext_win.surf.tbs.pool.slotPtr(cs.row_map.items[row_idx].slot);
        slot.verts.clearRetainingCapacity();
        slot.verts.appendSliceAssumeCapacity(src_row.verts.items);
        slot.origin_row = src_row.origin_row;
        slot.ver = src_row.gen;
    }
    var extra = row_count;
    while (extra < cs.row_map.items.len) : (extra += 1) {
        const mapping = &cs.row_map.items[extra];
        if (mapping.slot != app_mod.SLOT_NONE) {
            ext_win.surf.tbs.pool.release(app.alloc, mapping.slot);
            mapping.slot = app_mod.SLOT_NONE;
        }
    }
    if (!ext_win.surf.tbs.storeMainCursor(
        app.alloc,
        pv.surface.cursor_verts.items,
        pv.surface.last_cursor_row,
    )) return false;
    // The seed's cursor is this root's, as the cursor callback would have
    // staged it. The TBS starts with grid 1 as owner, which made a root
    // scroll keep a stale cursor and a later empty cursor look foreign.
    if (pv.surface.cursor_verts.items.len != 0) ext_win.surf.tbs.stageCursorLayerGrid(grid_id);
    ext_win.surf.tbs.markFlushPaintFull();
    if (!ext_win.surf.tbs.is_in_flush) ext_win.surf.tbs.commitFlush(app.alloc);

    var applied = app.pending_external_verts.swapRemove(idx);
    applied.deinit(app.alloc);
    return true;
}

/// Apply a changed lifecycle callback to an already-published HWND without
/// replacing its renderer/surface contents. Must be called on the UI thread.
/// Top-right placement for the message floats. Resolves the Win32 state and
/// defers the arithmetic to core.frontend_rules.msgFloatTopRight.
///
/// Must be called with `app.mu` NOT held; messages.msgTargetRect takes it.
pub fn msgFloatTopRight(app: *App, is_msg_history: bool, window_w: c_int) core.frontend_rules.Point {
    const target_rect = messages.msgTargetRect(app, app.config.messages.msg_pos.ext_float);
    app.mu.lockUncancelable(core.clock.io());
    // msg_show stacks below msg_history when both are up; msg_history itself
    // always sits at the top.
    const history_hwnd: ?c.HWND = if (is_msg_history) null else blk: {
        if (app.external_windows.get(app_mod.MSG_HISTORY_GRID_ID)) |hw| break :blk hw.hwnd;
        break :blk null;
    };
    app.mu.unlock(core.clock.io());

    var history_bottom: ?i32 = null;
    if (history_hwnd) |hwnd| {
        var history_rect: c.RECT = undefined;
        if (c.GetWindowRect(hwnd, &history_rect) != 0) history_bottom = history_rect.bottom;
    }

    return msgFloatOrigin(app, target_rect, window_w, history_bottom);
}

/// Inset of the message floats from the target rect's right and top edges,
/// before DPI scaling.
const msg_float_margin_px: i32 = 10;
/// Gap between msg_history and the msg_show float stacked below it, before
/// DPI scaling.
const msg_float_history_gap_px: i32 = 4;

/// core.frontend_rules.msgFloatTopRight at this monitor's scale. `app.mu` held
/// or not: it reads only the DPI scale.
pub fn msgFloatOrigin(app: *App, target_rect: c.RECT, window_w: c_int, history_bottom: ?i32) core.frontend_rules.Point {
    return core.frontend_rules.msgFloatTopRight(.{
        .left = target_rect.left,
        .top = target_rect.top,
        .right = target_rect.right,
        .bottom = target_rect.bottom,
    }, window_w, history_bottom, app.scalePx(msg_float_margin_px), app.scalePx(msg_float_history_gap_px));
}

/// A `w` x `h` window centred horizontally on `work`, its top `1/y_divisor`
/// of the free height down: the cmdline and popupmenu fallbacks.
pub fn centredOnWorkArea(work: c.RECT, w: c_int, h: c_int, y_divisor: c_int) core.frontend_rules.Point {
    return .{
        .x = work.left + @divTrunc(work.right - work.left - w, 2),
        .y = work.top + @divTrunc(work.bottom - work.top - h, y_divisor),
    };
}

/// Whether placement may move msg_show back to its top-right slot: false once
/// the user dragged it, until it closes (frontend_rules.MsgShowChrome).
/// Takes `app.mu`: callers must not hold it.
pub fn msgShowFollowsAnchor(app: *App) bool {
    app.mu.lockUncancelable(core.clock.io());
    defer app.mu.unlock(core.clock.io());
    const ew = app.external_windows.get(app_mod.MESSAGE_GRID_ID) orelse return true;
    return ew.msg_chrome.followsAnchor();
}

/// Keep msg_show below msg_history after msg_history is created or changes
/// size, as macOS's linkedMsgShowFrame does. `app.mu` NOT held.
pub fn restackMsgShowBelowHistory(app: *App) void {
    app.mu.lockUncancelable(core.clock.io());
    const history_hwnd: ?c.HWND = if (app.external_windows.get(app_mod.MSG_HISTORY_GRID_ID)) |w| w.hwnd else null;
    const show_hwnd: ?c.HWND = if (app.external_windows.get(app_mod.MESSAGE_GRID_ID)) |w| w.hwnd else null;
    app.mu.unlock(core.clock.io());
    const hh = history_hwnd orelse return;
    const sh = show_hwnd orelse return;
    if (!msgShowFollowsAnchor(app)) return;
    var history_rect: c.RECT = undefined;
    var show_rect: c.RECT = undefined;
    if (c.GetWindowRect(hh, &history_rect) == 0 or c.GetWindowRect(sh, &show_rect) == 0) return;
    const target_rect = messages.msgTargetRect(app, app.config.messages.msg_pos.ext_float);
    const pos = msgFloatOrigin(app, target_rect, show_rect.right - show_rect.left, history_rect.bottom);
    _ = c.SetWindowPos(sh, null, pos.x, pos.y, 0, 0, c.SWP_NOSIZE | c.SWP_NOZORDER | c.SWP_NOACTIVATE);
    if (applog.isEnabled()) applog.appLog("[win] repositioned msg_show below msg_history: ({d},{d})\n", .{ pos.x, pos.y });
}

/// The cell an external window's grid is framed and sized in: its own font's,
/// else the global one. `cell_h` is the row height, linespace included, as
/// the core's vertices are laid out. `app.mu` held.
const FramingCellPx = struct { cell_w: u32, cell_h: u32 };

fn framingCellPxLocked(app: *App, grid_id: i64) FramingCellPx {
    if (app.gridCellPx(grid_id)) |gf| return .{ .cell_w = gf.cell_w_px, .cell_h = gf.cell_h_px };
    return .{ .cell_w = app.cell_w_px, .cell_h = app.rowHeightPx() };
}

pub const ContentPx = struct { w: c_int, h: c_int };

/// A regular external window's client content, insets excluded. A grid in
/// its own font fills the core's extent, its frame; the rest is `rows x cols`
/// cells. `app.mu` held.
pub fn externalContentPxLocked(app: *App, grid_id: i64, rows: u32, cols: u32) ContentPx {
    // on_grid_font: a font grid's extent is its frame (zonvie_core.h).
    if (app.gridCellPx(grid_id)) |gf| return .{ .w = @intCast(gf.extent_w_px), .h = @intCast(gf.extent_h_px) };
    return .{ .w = @intCast(cols * app.cell_w_px), .h = @intCast(rows * app.rowHeightPx()) };
}

pub fn updateExternalWindowGeometryOnUIThread(app: *App, req: app_mod.PendingExternalWindow) bool {
    const is_cmdline = req.grid_id == app_mod.CMDLINE_GRID_ID;
    const is_popupmenu = req.grid_id == app_mod.POPUPMENU_GRID_ID;
    const is_msg_show = req.grid_id == app_mod.MESSAGE_GRID_ID;
    const is_msg_history = req.grid_id == app_mod.MSG_HISTORY_GRID_ID;
    const is_special_window = is_cmdline or is_popupmenu or is_msg_show or is_msg_history;
    var content_w: c_int = 0;
    var content_h: c_int = 0;

    var current_hwnd: ?c.HWND = null;
    const surface_dpi_scale: f32 = blk: {
        app.mu.lockUncancelable(core.clock.io());
        defer app.mu.unlock(core.clock.io());
        const content = externalContentPxLocked(app, req.grid_id, req.rows, req.cols);
        content_w = content.w;
        content_h = content.h;
        const w = app.external_windows.get(req.grid_id) orelse break :blk app.dpi_scale;
        current_hwnd = w.hwnd;
        break :blk w.dpi_scale;
    };
    const insets = externalSurfaceInsetsPx(app, req.grid_id, surface_dpi_scale);
    var client_w: c_int = content_w + insets.w;
    const client_h: c_int = content_h + insets.h;
    // The monitor the cmdline is on, which keeps it there as it grows (below).
    if (is_cmdline) client_w = clampCmdlineWidthToWorkArea(req.grid_id, client_w, app_mod.monitorWorkArea(current_hwnd orelse app.hwnd), cmdlineScreenMarginPx(app));

    app.mu.lockUncancelable(core.clock.io());
    const target_hwnd = if (app.external_windows.get(req.grid_id)) |ext_win| blk: {
        if (ext_win.is_pending_close) break :blk null;
        ext_win.win_id = req.win;
        ext_win.suppress_resize_callback = true;
        break :blk ext_win.hwnd;
    } else null;
    app.mu.unlock(core.clock.io());
    const hwnd = target_hwnd orelse return false;
    const outer = outerSizePx(externalWindowStyles(app, is_special_window), client_w, client_h, window_mod.GetDpiForWindow(hwnd));
    const window_w = outer.w;
    const window_h = outer.h;

    var x: c_int = 0;
    var y: c_int = 0;
    var flags: c.UINT = c.SWP_NOZORDER | c.SWP_NOACTIVATE;
    if (!is_special_window) {
        // A regular external window stays where the user put it; its win_pos
        // only placed it on creation (macOS ignores it on reuse too).
        flags |= c.SWP_NOMOVE;
    } else if (req.start_row >= 0 and req.start_col >= 0) {
        if (anchoredOrigin(app, req, window_w, window_h, is_popupmenu)) |pos| {
            x = pos.x;
            y = pos.y;
        } else flags |= c.SWP_NOMOVE;
    } else if (is_msg_show and !msgShowFollowsAnchor(app)) {
        // Dragged by the user: resize in place, top-left kept.
        flags |= c.SWP_NOMOVE;
    } else if (is_msg_show or is_msg_history) {
        const pos = msgFloatTopRight(app, is_msg_history, window_w);
        x = pos.x;
        y = pos.y;
        if (applog.isEnabled()) applog.appLog("[win] msg float re-anchored top-right: ({d},{d}) w={d}\n", .{ x, y, window_w });
    } else if (is_popupmenu) {
        // Completion items change while the menu is up; it was placed only
        // when created, so it grew down over the cmdline or kept its column.
        if (cmdlinePopupmenuOrigin(app, req.start_col, window_w, window_h)) |pos| {
            x = pos.x;
            y = pos.y;
        } else flags |= c.SWP_NOMOVE;
    } else if (is_cmdline) {
        // A cmdline growing as you type keeps its centre and its monitor
        // (the core's rule, shared with macOS) instead of growing rightward
        // from its top-left, past the monitor edge.
        var old: c.RECT = undefined;
        if (c.GetWindowRect(hwnd, &old) != 0) {
            const work = app_mod.monitorWorkArea(hwnd);
            const o = core.frontend_rules.cmdlineOrigin(
                .{ .left = old.left, .top = old.top, .right = old.right, .bottom = old.bottom },
                window_w,
                window_h,
                .{ .left = work.left, .top = work.top, .right = work.right, .bottom = work.bottom },
            );
            x = o.x;
            y = o.y;
        } else flags |= c.SWP_NOMOVE;
    } else {
        flags |= c.SWP_NOMOVE;
    }
    // A superseded answer is not framed: the window is at a newer user size
    // that is out, and its answer frames it (as macOS applyExternalGridConfig).
    if (!is_special_window and app_mod.zonvie_core_external_resize_outstanding(app.corep, req.grid_id, req.rows, req.cols) != 0)
        flags |= c.SWP_NOSIZE;

    var old_rect: c.RECT = undefined;
    const had_old_rect = is_cmdline and c.GetWindowRect(hwnd, &old_rect) != 0;
    const updated = c.SetWindowPos(hwnd, null, x, y, window_w, window_h, flags) != 0;
    app.mu.lockUncancelable(core.clock.io());
    if (app.external_windows.get(req.grid_id)) |ext_win| {
        if (ext_win.hwnd == hwnd) ext_win.suppress_resize_callback = false;
    }
    const pum_hwnd: ?c.HWND = if (app.external_windows.get(app_mod.POPUPMENU_GRID_ID)) |pw| pw.hwnd else null;
    app.mu.unlock(core.clock.io());
    // The completion menu is placed against the cmdline, which now moves as it
    // grows: carry it along by the same distance.
    if (updated and had_old_rect and (flags & c.SWP_NOMOVE) == 0) {
        if (pum_hwnd) |ph| {
            var pum_rect: c.RECT = undefined;
            if (c.GetWindowRect(ph, &pum_rect) != 0) {
                // With the edge it sits on: the cmdline keeps its centre, so
                // its top and bottom move apart as it grows.
                const dx = x - old_rect.left;
                const dy = if (pum_rect.top >= old_rect.bottom)
                    (y + window_h) - old_rect.bottom
                else
                    y - old_rect.top;
                if (dx != 0 or dy != 0) {
                    _ = c.SetWindowPos(ph, null, pum_rect.left + dx, pum_rect.top + dy, 0, 0, c.SWP_NOSIZE | c.SWP_NOZORDER | c.SWP_NOACTIVATE);
                }
            }
        }
    }
    if (updated and is_msg_history) restackMsgShowBelowHistory(app);
    if (updated) _ = c.InvalidateRect(hwnd, null, c.FALSE);
    return updated;
}

/// Screen origin of a window placed at its win_pos cell (`req.start_row/col`,
/// both >= 0): the cell on the anchor external window, else on the main
/// surface; a popupmenu then flips and shifts by the core's rule. Shared by
/// creation and the geometry update. Null when the anchor cannot be mapped to
/// the screen. `app.mu` not held.
fn anchoredOrigin(app: *App, req: app_mod.PendingExternalWindow, window_w: c_int, window_h: c_int, is_popupmenu: bool) ?c.POINT {
    app.mu.lockUncancelable(core.clock.io());
    const anchor_hwnd: ?c.HWND = if (req.win > 0) blk: {
        if (app.external_windows.get(req.win)) |anchor| break :blk anchor.hwnd;
        break :blk null;
    } else null;
    // Cells start at the main surface's origin (past a titlebar tabline or a
    // left sidebar), or an anchor external window's (past its editor card).
    const surface_origin = input.surfaceOriginPx(app, anchor_hwnd == null);
    const cell_w: c_int = @intCast(app.cell_w_px);
    const cell_h: c_int = @intCast(app.rowHeightPx());
    // The anchor is a global (grid 1) cell of the main surface, drawn where
    // the surface draws that cell: off the lattice under split islands. An
    // external window's cells are on its lattice. A completion popup's anchor
    // may be in a float, which is on no cell of the split map: the core
    // gives its pixel (zonvie_core_popupmenu_anchor_px) under split islands.
    var cell_px: [2]i32 = if (anchor_hwnd == null)
        input.mainSurfaceCellPxLocked(app, 1, req.start_row, req.start_col, app.cell_w_px, app.rowHeightPx())
    else
        .{ req.start_col * cell_w, req.start_row * cell_h };
    if (is_popupmenu and anchor_hwnd == null) {
        _ = core.zonvie_core_popupmenu_anchor_px(app.corep, &cell_px[0], &cell_px[1]);
    }
    const main_hwnd = app.hwnd;
    app.mu.unlock(core.clock.io());

    const origin_hwnd: c.HWND = anchor_hwnd orelse (main_hwnd orelse return null);
    var client_origin: c.POINT = .{ .x = 0, .y = 0 };
    if (c.ClientToScreen(origin_hwnd, &client_origin) == 0) return null;
    const x = client_origin.x + surface_origin.x + cell_px[0];
    const y = client_origin.y + surface_origin.y + cell_px[1];
    if (!is_popupmenu) return .{ .x = x, .y = y };
    return .{
        .x = popupmenuPositionX(x, window_w, origin_hwnd),
        .y = popupmenuPositionY(y, cell_h, window_h, origin_hwnd),
    };
}

/// Where the cmdline completion popupmenu goes: its column under the
/// cmdline's text, above the cmdline or below it by the core's rule (shared
/// with macOS). Null without a cmdline window. `app.mu` not held.
fn cmdlinePopupmenuOrigin(app: *App, start_col: i32, window_w: c_int, window_h: c_int) ?c.POINT {
    app.mu.lockUncancelable(core.clock.io());
    const cmdline_win = app.external_windows.get(app_mod.CMDLINE_GRID_ID);
    const cell_w = app.cell_w_px;
    app.mu.unlock(core.clock.io());
    const cw = cmdline_win orelse return null;
    var cmdline_rect: c.RECT = undefined;
    if (c.GetWindowRect(cw.hwnd, &cmdline_rect) == 0) return null;
    const cmdline_content_x: c_int = cmdlinePaddingPx(app) + cmdlineIconStripPx(app);
    // The popupmenu draws at its client origin (decoratedContentOriginPx), so
    // its column lines up with no inset to subtract.
    const x = popupmenuPositionX(cmdline_rect.left + cmdline_content_x +
        @as(c_int, @intCast(@max(0, start_col))) * @as(c_int, @intCast(cell_w)), window_w, cw.hwnd);
    const screen_top = app_mod.monitorWorkArea(cw.hwnd).top;
    const y = app_mod.zonvie_core_cmdline_popupmenu_top(cmdline_rect.top, cmdline_rect.bottom, window_h, 4, screen_top);
    return .{ .x = x, .y = y };
}

/// Actually create external window (must be called on UI thread).
pub fn createExternalWindowOnUIThread(app: *App, req: app_mod.PendingExternalWindow) ExternalWindowCreateResult {
    if (applog.isEnabled()) applog.appLog("[win] createExternalWindowOnUIThread: grid_id={d} rows={d} cols={d}\n", .{ req.grid_id, req.rows, req.cols });

    // Ensure external window class is registered
    if (!ensureExternalWindowClassRegistered()) {
        if (applog.isEnabled()) applog.appLog("[win] external window class registration failed\n", .{});
        return .retry;
    }

    app.mu.lockUncancelable(core.clock.io());
    const content = externalContentPxLocked(app, req.grid_id, req.rows, req.cols);
    app.mu.unlock(core.clock.io());
    const content_w: c_int = content.w;
    const content_h: c_int = content.h;

    // Check if this is a special window (cmdline, popupmenu, msg_show, msg_history)
    const is_cmdline = (req.grid_id == app_mod.CMDLINE_GRID_ID);
    const is_popupmenu = (req.grid_id == app_mod.POPUPMENU_GRID_ID);
    const is_msg_show = (req.grid_id == app_mod.MESSAGE_GRID_ID);
    const is_msg_history = (req.grid_id == app_mod.MSG_HISTORY_GRID_ID);

    const insets = externalSurfaceInsetsPx(app, req.grid_id, app.dpi_scale);
    var client_w: c_int = content_w + insets.w;
    const client_h: c_int = content_h + insets.h;
    if (is_cmdline) client_w = clampCmdlineWidthToWorkArea(req.grid_id, client_w, newCmdlineWorkArea(app), cmdlineScreenMarginPx(app));

    // Window style: borderless popup for cmdline, popupmenu, and msg_history, normal for others
    // Note: WS_VISIBLE is NOT included - we use ShowWindow(SW_SHOWNA) to show without activating
    const is_special_window = is_cmdline or is_popupmenu or is_msg_show or is_msg_history;
    const styles = externalWindowStyles(app, is_special_window);
    const dwStyle = styles.style;
    const dwExStyle = styles.ex_style;

    // At the main window's DPI, as the insets; re-sized below if it lands elsewhere.
    const main_dpi: c.UINT = @intFromFloat(@round(app.dpi_scale * 96.0));
    const outer = outerSizePx(styles, client_w, client_h, main_dpi);
    const window_w: c_int = outer.w;
    const window_h: c_int = outer.h;

    if (applog.isEnabled()) applog.appLog("[win] external window: content=({d},{d}) client=({d},{d}) window=({d},{d}) is_cmdline={}\n", .{ content_w, content_h, client_w, client_h, window_w, window_h, is_cmdline });

    // Calculate window position
    var pos_x: c_int = c.CW_USEDEFAULT;
    var pos_y: c_int = c.CW_USEDEFAULT;

    // A tab drag's drop point, else the origin this grid's window closed at
    // (regular external windows only). The rule is the core's; a drop point
    // puts the window's top edge at the point, centred on it.
    if (!is_special_window) {
        const now_ms: i64 = @intCast(@divTrunc(core.clock.nowNs(), std.time.ns_per_ms));
        if (app.external_placement.take(req.grid_id, req.session_generation, now_ms)) |p| {
            pos_x = @intFromFloat(p.x);
            pos_y = @intFromFloat(p.y);
            if (p.kind == .pending) pos_x -= @divTrunc(window_w, 2);
            if (applog.isEnabled()) applog.appLog("[win] external window grid_id={d} positioned from {s}: ({d},{d})\n", .{ req.grid_id, @tagName(p.kind), pos_x, pos_y });
        }
    }

    if (pos_x != c.CW_USEDEFAULT) {
        // Position already set from pending position, skip other positioning logic
    } else if (req.start_row >= 0 and req.start_col >= 0) {
        if (anchoredOrigin(app, req, window_w, window_h, is_popupmenu)) |pos| {
            pos_x = pos.x;
            pos_y = pos.y;
            if (applog.isEnabled()) applog.appLog("[win] external window position from win_pos: ({d},{d}) anchor_win={d} cell=({d},{d})\n", .{ pos_x, pos_y, req.win, req.start_col, req.start_row });
        }
    } else if (is_cmdline) {
        // Below a visible confirm dialog. Any toast in message_window (a
        // status, a config error) pulled it to the top-right corner.
        if (visibleConfirmDialogHwnd(app)) |dialog_hwnd| {
            var msg_rect: c.RECT = undefined;
            if (c.GetWindowRect(dialog_hwnd, &msg_rect) != 0) {
                // Position directly below message window, centered horizontally
                const msg_width = msg_rect.right - msg_rect.left;
                // 4px gap below the message window, kept on its monitor's
                // work area (a tall dialog would push it under the taskbar).
                const work = app_mod.monitorWorkArea(dialog_hwnd);
                app_mod.zonvie_core_clamp_window_origin(msg_rect.left + @divTrunc(msg_width - window_w, 2), msg_rect.bottom + 4, window_w, window_h, work.left, work.top, work.right, work.bottom, &pos_x, &pos_y);
                if (applog.isEnabled()) applog.appLog("[win] cmdline window below message: ({d},{d})\n", .{ pos_x, pos_y });
            } else {
                // Fallback: center on the main window's monitor
                const pos = centredOnWorkArea(app_mod.monitorWorkArea(app.hwnd), window_w, window_h, 3);
                pos_x = pos.x;
                pos_y = pos.y;
                if (applog.isEnabled()) applog.appLog("[win] cmdline window position (fallback): ({d},{d})\n", .{ pos_x, pos_y });
            }
        } else {
            // No message window: use saved position if available, otherwise center on screen
            app.mu.lockUncancelable(core.clock.io());
            const saved_x = app.cmdline_saved_x;
            const saved_y = app.cmdline_saved_y;
            app.mu.unlock(core.clock.io());

            if (saved_x != null and saved_y != null) {
                // Use saved position, kept inside the work area of the
                // monitor it is on. SM_CXSCREEN/SM_CYSCREEN are the primary
                // monitor: a cmdline dragged to another monitor was pulled
                // back to it, and one left of it (negative x) to x=0.
                const work = monitorWorkAreaAtPoint(.{ .x = saved_x.?, .y = saved_y.? });
                // The core's rule, shared with macOS.
                app_mod.zonvie_core_clamp_window_origin(saved_x.?, saved_y.?, window_w, window_h, work.left, work.top, work.right, work.bottom, &pos_x, &pos_y);
                if (applog.isEnabled()) applog.appLog("[win] cmdline window using saved position: ({d},{d})\n", .{ pos_x, pos_y });
            } else {
                // Default: center on the main window's monitor, slightly
                // above center (1/3 from top)
                const pos = centredOnWorkArea(app_mod.monitorWorkArea(app.hwnd), window_w, window_h, 3);
                pos_x = pos.x;
                pos_y = pos.y;
                if (applog.isEnabled()) applog.appLog("[win] cmdline window position (default): ({d},{d})\n", .{ pos_x, pos_y });
            }
        }
    } else if (is_popupmenu and req.start_row == -1) {
        if (cmdlinePopupmenuOrigin(app, req.start_col, window_w, window_h)) |pos| {
            pos_x = pos.x;
            pos_y = pos.y;
            if (applog.isEnabled()) applog.appLog("[win] popupmenu above cmdline: ({d},{d})\n", .{ pos_x, pos_y });
        } else {
            // Fallback: center on the main window's monitor
            const pos = centredOnWorkArea(app_mod.monitorWorkArea(app.hwnd), window_w, window_h, 2);
            pos_x = pos.x;
            pos_y = pos.y;
            if (applog.isEnabled()) applog.appLog("[win] popupmenu fallback center: ({d},{d})\n", .{ pos_x, pos_y });
        }
    } else if (is_msg_history or is_msg_show) {
        // Message floats: top-right, msg_show stacked below msg_history.
        // Shared with the geometry-update path so the two cannot drift apart.
        const pos = msgFloatTopRight(app, is_msg_history, window_w);
        pos_x = pos.x;
        pos_y = pos.y;
        if (applog.isEnabled()) applog.appLog("[win] msg float at top-right: ({d},{d}) history={any}\n", .{ pos_x, pos_y, is_msg_history });
    }

    // Create window using external window class
    var title_utf8: [64]u8 = undefined;
    const title_str = std.fmt.bufPrint(&title_utf8, "Window {d}", .{req.win}) catch "Window";
    var title_wide: [65]u16 = undefined; // +1 for null terminator
    const title_len = std.unicode.utf8ToUtf16Le(&title_wide, title_str) catch 0;
    title_wide[title_len] = 0; // null terminate

    const parked = takeParkedExternalWindow(app, req.grid_id);
    const hwnd = if (parked) |p| reused: {
        const move_flags: c.UINT = if (pos_x == c.CW_USEDEFAULT) c.SWP_NOMOVE else 0;
        _ = c.SetWindowPos(p.hwnd, null, pos_x, pos_y, window_w, window_h, move_flags | c.SWP_NOZORDER | c.SWP_NOACTIVATE);
        break :reused p.hwnd;
    } else c.CreateWindowExW(
        dwExStyle,
        external_window_class_name.ptr,
        @ptrCast(title_wide[0..title_len :0].ptr),
        dwStyle, // No WS_VISIBLE - show with SW_SHOWNA to avoid activation
        pos_x,
        pos_y,
        window_w,
        window_h,
        null,
        null,
        c.GetModuleHandleW(null),
        null,
    );

    if (hwnd != null and !is_special_window) {
        // Mirror the main HWND's OS-theme titlebar handling. WS_POPUP
        // children (cmdline/popupmenu/msg_show/msg_history) have no caption
        // so we skip them.
        window_mod.applyOsTitlebarTheme(hwnd);
        window_mod.applyCaptionColors(hwnd, app, caption_reveal.externalLayout(app));
    }

    if (hwnd == null) {
        if (applog.isEnabled()) applog.appLog("[win] CreateWindowExW failed for external grid\n", .{});
        return .retry;
    }

    // A drop on the cmdline inserts the path as text; on a buffer window it
    // opens the file, as on the main window (and on macOS). The other
    // decorated surfaces have nothing to drop into.
    if (is_cmdline or !is_special_window) {
        c.DragAcceptFiles(hwnd, 1);
    }

    // Apply the same acrylic backdrop as the main window so external float
    // windows and ext-cmdline/popupmenu/msg overlays get the frosted blur +
    // shadow (the backdrop is per-HWND on Windows).
    if (app.config.window.blur) {
        window_mod.applyWindowBackdrop(hwnd);
    }

    // The insets and frame above were sized at the main window's DPI, before
    // this window existed. One created on a monitor of another density gets no
    // WM_DPICHANGED for it, so its "column" scrollbar strip stayed the wrong
    // width (covering the last column or leaving a gap) and its frame the
    // wrong height.
    {
        const own_dpi = window_mod.GetDpiForWindow(hwnd);
        const own_scale = @as(f32, @floatFromInt(own_dpi)) / 96.0;
        if (own_scale != app.dpi_scale) {
            const own = externalSurfaceInsetsPx(app, req.grid_id, own_scale);
            const own_outer = outerSizePx(styles, client_w - insets.w + own.w, client_h, own_dpi);
            if (own_outer.w != window_w or own_outer.h != window_h) {
                _ = c.SetWindowPos(hwnd, null, 0, 0, own_outer.w, own_outer.h, c.SWP_NOMOVE | c.SWP_NOZORDER | c.SWP_NOACTIVATE);
            }
        }
    }

    // A reused window's swapchain still holds its last showing's frame:
    // cloaked until the first new one presents (uncloakAfterPresent).
    if (parked != null) setCloaked(hwnd, true);
    // Show window without activating (SW_SHOWNA = 8)
    _ = c.ShowWindow(hwnd, 8);

    const renderer = if (parked) |p| reused: {
        var r = p.renderer;
        r.resize() catch {
            r.deinit();
            _ = c.DestroyWindow(hwnd);
            return .retry;
        };
        break :reused r;
    } else newExternalRenderer(app, hwnd, req.grid_id) orelse {
        _ = c.DestroyWindow(hwnd);
        return .retry;
    };

    // Collect SetWindowPos info while holding the lock, then call SetWindowPos after releasing
    // to avoid deadlock (SetWindowPos sends WM_SIZE synchronously, and WM_SIZE handler locks app.mu)
    const DeferredSetWindowPos = struct {
        hwnd: c.HWND,
        hwnd_insert_after: c.HWND, // non-optional; use null for "no change" with SWP_NOZORDER
        x: c_int,
        y: c_int,
        flags: c.UINT,
    };
    var deferred_setpos_cmdline: ?DeferredSetWindowPos = null;

    app.mu.lockUncancelable(core.clock.io());

    // Revalidate the lifecycle entry immediately before publication. Core
    // callbacks can update or close it while CreateWindowExW/D3D initialization
    // runs without app.mu. Keeping this lock through the map put makes the
    // validation and publication one transaction.
    var request_found = false;
    var request_cancelled = app.pending_destroy_after_active_operation;
    var request_superseded = false;
    for (app.pending_external_windows.items) |item| {
        if (item.seq != req.seq) continue;
        request_found = true;
        request_cancelled = request_cancelled or item.cancel_requested;
        request_superseded = item.update_revision != req.update_revision;
        break;
    }
    if (!request_found or request_cancelled or request_superseded) {
        app.mu.unlock(core.clock.io());
        var tmp_renderer = renderer;
        tmp_renderer.deinit();
        _ = c.DestroyWindow(hwnd);
        return if (request_superseded) .retry else .obsolete;
    }

    // Defense-in-depth: refuse to overwrite a live external_windows entry
    // (i.e., one that is NOT is_pending_close). The main caller flow
    // already coalesces same-grid_id requests in pending_external_windows
    // and the WM_APP_CREATE_EXTERNAL_WINDOW handler skips items blocked
    // by an is_pending_close entry, so reaching this branch implies a
    // bug elsewhere — but if we did put() over a live entry, the old
    // HWND would leak and the close handler would later destroy whichever
    // entry is currently in the map (the new one). Tear down our just-
    // created HWND/renderer instead.
    if (app.external_windows.get(req.grid_id)) |existing| {
        if (!existing.is_pending_close) {
            app.mu.unlock(core.clock.io());
            if (applog.isEnabled()) applog.appLog("[win] createExternalWindowOnUIThread: live entry for grid_id={d} would be overwritten; aborting (probable upstream coalesce miss)\n", .{req.grid_id});
            var tmp_renderer = renderer;
            tmp_renderer.deinit();
            _ = c.DestroyWindow(hwnd);
            return .obsolete;
        }
        // is_pending_close: should have been filtered by the
        // WM_APP_CREATE_EXTERNAL_WINDOW blocked-skip path. Reaching
        // here means we got dequeued before close ran — also a bug.
        // Same teardown response.
        app.mu.unlock(core.clock.io());
        if (applog.isEnabled()) applog.appLog("[win] createExternalWindowOnUIThread: pending-close entry for grid_id={d} still in map; aborting (close not yet completed)\n", .{req.grid_id});
        var tmp_renderer = renderer;
        tmp_renderer.deinit();
        _ = c.DestroyWindow(hwnd);
        return .retry;
    }

    // Store external window. Heap-allocate the ExternalWindow so its address
    // never moves when external_windows (AutoHashMapUnmanaged(i64,
    // *ExternalWindow)) rehashes -- rehashing only relocates the stored
    // pointer, never the pointee. See W-H2 in the fix-plan doc.
    const ext_window_ptr = app.alloc.create(app_mod.ExternalWindow) catch |e| {
        if (applog.isEnabled()) applog.appLog("[win] failed to allocate external window: {any}\n", .{e});
        app.mu.unlock(core.clock.io());
        var tmp_renderer = renderer;
        tmp_renderer.deinit();
        _ = c.DestroyWindow(hwnd);
        return .retry;
    };
    ext_window_ptr.* = app_mod.ExternalWindow{
        .session_generation = req.session_generation,
        .hwnd = hwnd.?,
        .window_wake_cookie = app_mod.nextWindowWakeCookie(),
        .win_id = req.win,
        .renderer = renderer,
        .surf = .{
            .surface = .{ .rows = req.rows, .cols = req.cols },
            .tbs = .{ .root_grid_id = req.grid_id },
        },
        // WM_DPICHANGED only reports a later move; the scrollbar strip and
        // resize insets read this from the first resize on.
        .dpi_scale = @as(f32, @floatFromInt(window_mod.GetDpiForWindow(hwnd.?))) / 96.0,
        .uncloak_on_present = parked != null,
    };
    if (!window_mod.installWindowWakeCookie(hwnd.?, ext_window_ptr.window_wake_cookie)) {
        app.mu.unlock(core.clock.io());
        ext_window_ptr.surf.tbs.deinit(app.alloc);
        app.alloc.destroy(ext_window_ptr);
        var tmp_renderer = renderer;
        tmp_renderer.deinit();
        _ = c.DestroyWindow(hwnd);
        return .retry;
    }

    // If onFlushBegin already ran, this HWND was absent from its surface scan.
    // Open a write bracket before publishing the map entry; pending seed rows
    // and all later callbacks then land in the same set committed by
    // onFlushEnd. A new TBS always has free sets, so failure here is allocation
    // pressure and the retained lifecycle request must retry.
    if (app.core_flush_active.load(.acquire) and !ext_window_ptr.surf.tbs.beginFlush(app.alloc)) {
        app.mu.unlock(core.clock.io());
        ext_window_ptr.surf.tbs.deinit(app.alloc);
        app.alloc.destroy(ext_window_ptr);
        var tmp_renderer = renderer;
        tmp_renderer.deinit();
        _ = c.DestroyWindow(hwnd);
        return .retry;
    }

    app.external_windows.put(app.alloc, req.grid_id, ext_window_ptr) catch |e| {
        if (applog.isEnabled()) applog.appLog("[win] failed to store external window: {any}\n", .{e});
        app.mu.unlock(core.clock.io());
        ext_window_ptr.surf.tbs.deinit(app.alloc);
        app.alloc.destroy(ext_window_ptr);
        var tmp_renderer = renderer;
        tmp_renderer.deinit();
        _ = c.DestroyWindow(hwnd);
        return .retry;
    };

    // Only a window the cursor enters, as on macOS: a popupmenu or message
    // window gets no cursor report to correct it, so recording it named a
    // grid the cursor never moved to (the blink gate and msg_pos asked it).
    const cursor_may_enter = !is_special_window or is_cmdline;
    if (cursor_may_enter) app.last_cursor_grid = req.grid_id;

    // Set App pointer as user data for WndProc access
    app_mod.setApp(hwnd.?, app);
    if (parked != null) _ = c.SetTimer(hwnd, app_mod.TIMER_EXTERNAL_UNCLOAK, app_mod.EXTERNAL_UNCLOAK_TIMEOUT_MS, null);

    if (app.external_windows.get(req.grid_id)) |ext_win| {
        if (!applyPendingExternalVerticesLocked(app, req.grid_id, ext_win) and applog.isEnabled()) {
            applog.appLog("[win] pending external vertex apply OOM; retaining transaction grid_id={d}\n", .{req.grid_id});
        }
        _ = c.InvalidateRect(ext_win.hwnd, null, 0);
    }

    if (applog.isEnabled()) applog.appLog("[win] created external window hwnd={*} for grid_id={d}\n", .{ hwnd, req.grid_id });
    // The same line macOS logs, so the GUI driver finds the grid on both.
    if (!is_special_window and applog.isEnabled()) applog.appLog("[external_window] open gridId={d} win={d} rows={d} cols={d}\n", .{ req.grid_id, req.win, req.rows, req.cols });

    // For cmdline window: if there's a confirm/prompt dialog visible, put message BELOW cmdline
    // This is needed because confirm dialog is shown before cmdline window is created
    if (is_cmdline) {
        if (app.message_window) |*msg_win| {
            if (messages.isConfirmKind(msg_win.kind[0..msg_win.kind_len])) {
                // Defer SetWindowPos to after lock release
                deferred_setpos_cmdline = .{
                    .hwnd = msg_win.hwnd,
                    .hwnd_insert_after = hwnd, // cmdline hwnd
                    .x = 0,
                    .y = 0,
                    .flags = c.SWP_NOMOVE | c.SWP_NOSIZE | c.SWP_NOACTIVATE,
                };
            }
        }
    }

    app.mu.unlock(core.clock.io());

    // Layout and rows may have arrived before this HWND was registered; only
    // this window's surface lost them. Never acquire the core lock while
    // holding app.mu (callbacks take the locks in the opposite direction).
    core.zonvie_core_force_resend_surface(app.corep, req.grid_id);
    if (app.corep) |corep| app_mod.zonvie_core_retry_flush(corep);

    // Register the OLE drop target outside the lock: RegisterDragDrop is a COM
    // call and must not run with app.mu held. Registration is what makes the
    // drag cursor show what a drop here does (the cmdline inserts a path, an
    // editor window opens the file); the DragAcceptFiles above stays as the
    // fallback if it fails.
    if (is_cmdline or !is_special_window) {
        ext_window_ptr.surf.drop_target = drop_target.register(app, hwnd, is_cmdline);
    }

    // WM_NCCALCSIZE could not see the App during CreateWindowExW, so the
    // caption is given to the client now; the outer size already assumed it.
    if (styles.captionless) {
        _ = c.SetWindowPos(hwnd, null, 0, 0, 0, 0, c.SWP_FRAMECHANGED | c.SWP_NOMOVE | c.SWP_NOSIZE | c.SWP_NOZORDER | c.SWP_NOACTIVATE);
    }

    // Now call SetWindowPos outside the lock to avoid deadlock
    if (is_msg_history) restackMsgShowBelowHistory(app);
    if (deferred_setpos_cmdline) |sp| {
        _ = c.SetWindowPos(sp.hwnd, sp.hwnd_insert_after, sp.x, sp.y, 0, 0, sp.flags);
        if (applog.isEnabled()) applog.appLog("[win] put message window below cmdline (cmdline created)\n", .{});
    }

    // A message float routinely appears right under a stationary pointer, and
    // no WM_MOUSEMOVE follows one that never moves. Seed the hover state from
    // the cursor's actual position, after the deferred repositioning above has
    // settled the window's final rect.
    var window_rect: c.RECT = undefined;
    var cursor: c.POINT = undefined;
    if (c.GetWindowRect(hwnd, &window_rect) != 0 and c.GetCursorPos(&cursor) != 0) {
        if (c.PtInRect(&window_rect, cursor) != 0) {
            setMsgHover(app, ext_window_ptr, req.grid_id, true);
        }
    }

    // Activate a window the cursor enters. A popupmenu or message window is
    // shown SW_SHOWNA; taking the foreground took it from the window the
    // cursor is in, with no cursor report to give it back.
    if (cursor_may_enter) _ = c.SetForegroundWindow(hwnd);
    return .published;
}

pub fn onExternalWindowClose(ctx: ?*anyopaque, grid_id: i64) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (applog.isEnabled()) applog.appLog("[win] on_external_window_close: grid_id={d}\n", .{grid_id});

    // Mark the window as pending close (don't remove from HashMap yet to avoid use-after-free)
    // The actual removal and cleanup will happen on the UI thread in closeExternalWindowOnUIThread.
    //
    // Drop any idle pending_external_windows entries for this grid_id. They
    // belong to the OLD session. An entry actively owned by the UI create
    // handler cannot be removed without losing its cancellation state; mark it
    // instead, and the handler will tear down a window published after close.
    // The seq tag on each entry is unique so the old WM_APP_CREATE
    // message — which carries the removed entry's seq in lParam —
    // will find no match and be a no-op when the UI thread processes it.
    app.mu.lockUncancelable(core.clock.io());
    const main_hwnd = app.hwnd;
    if (app.external_windows.get(grid_id)) |ext_win| {
        ext_win.is_pending_close = true;
        app.external_close_drain_needed = true;
    }
    var i: usize = 0;
    var removed: usize = 0;
    var cancelled: usize = 0;
    while (i < app.pending_external_windows.items.len) {
        if (app.pending_external_windows.items[i].grid_id == grid_id) {
            if (app.pending_external_windows.items[i].create_in_progress) {
                // The UI thread owns a snapshot of this entry. Preserve its
                // storage until that create unwinds, but make publication
                // self-cancelling even if close ran before the map put.
                app.pending_external_windows.items[i].cancel_requested = true;
                cancelled += 1;
                i += 1;
            } else {
                _ = app.pending_external_windows.orderedRemove(i);
                removed += 1;
            }
        } else {
            i += 1;
        }
    }
    // Drop any pending_external_verts entry for this grid_id too, for the
    // same reason as pending_external_windows above: it belongs to the OLD
    // session/window and must not seed a NEW window that later reuses this
    // grid_id (e.g. after :restart or a reconnect — nvim hands out grid_ids
    // from a fresh, low-numbered space that can collide with a stale entry
    // left behind here). See resetSessionState (src/core/nvim_core.zig),
    // which fires this callback for every known external grid on reset.
    var j: usize = 0;
    var verts_removed: usize = 0;
    while (j < app.pending_external_verts.items.len) {
        if (app.pending_external_verts.items[j].grid_id == grid_id) {
            var removed_pv = app.pending_external_verts.orderedRemove(j);
            removed_pv.deinit(app.alloc);
            verts_removed += 1;
        } else {
            j += 1;
        }
    }
    app.mu.unlock(core.clock.io());
    if (removed > 0 and applog.isEnabled()) {
        applog.appLog("[win] on_external_window_close: dropped {d} stale pending request(s) for grid_id={d}\n", .{ removed, grid_id });
    }
    if (cancelled > 0 and applog.isEnabled()) {
        applog.appLog("[win] on_external_window_close: cancelled {d} in-progress request(s) for grid_id={d}\n", .{ cancelled, grid_id });
    }
    if (verts_removed > 0 and applog.isEnabled()) {
        applog.appLog("[win] on_external_window_close: dropped {d} stale pending_external_verts entr(y/ies) for grid_id={d}\n", .{ verts_removed, grid_id });
    }

    // Post message to UI thread to do the actual close
    // (DestroyWindow must be called from the thread that created the window)
    if (main_hwnd) |hwnd| {
        if (c.PostMessageW(hwnd, app_mod.WM_APP_CLOSE_EXTERNAL_WINDOW, @bitCast(grid_id), 0) == 0) {
            // Queue exhaustion means the message loop already has work. Its
            // deferred-service pass consumes external_close_drain_needed even
            // when the main HWND is hidden and no WM_PAINT is generated.
            _ = c.InvalidateRect(hwnd, null, c.FALSE);
        }
    }
}

pub fn closePendingExternalWindowsOnUIThread(app: *App) void {
    while (true) {
        var grid_id: ?i64 = null;
        app.mu.lockUncancelable(core.clock.io());
        if (!app.external_close_drain_needed) {
            app.mu.unlock(core.clock.io());
            return;
        }
        var it = app.external_windows.iterator();
        while (it.next()) |entry| {
            const ew = entry.value_ptr.*;
            if (ew.is_pending_close and ew.paint_ref_count == 0) {
                grid_id = entry.key_ptr.*;
                break;
            }
        }
        if (grid_id == null) app.external_close_drain_needed = false;
        app.mu.unlock(core.clock.io());

        const id = grid_id orelse return;
        closeExternalWindowOnUIThread(app, id);
    }
}

/// Actually close external window (must be called on UI thread)
/// Removes from HashMap and destroys the window
/// The window styles of an external window, for creation and for the
/// AdjustWindowRectEx of every later resize, which must agree. A special
/// window (cmdline, popupmenu, msg_show, msg_history) is a borderless topmost
/// tool window: an ownerless popup without WS_EX_TOOLWINDOW gets a taskbar
/// button and an Alt-Tab entry, so typing `:` flashed one up. Always
/// WS_EX_NOREDIRECTIONBITMAP: all rendering goes via DXGI + DirectComposition.
fn externalWindowStyles(app: *const App, is_special_window: bool) WindowStyles {
    const special_ex: c.DWORD = @intCast(c.WS_EX_TOPMOST | c.WS_EX_TOOLWINDOW);
    return .{
        .style = if (is_special_window) c.WS_POPUP else c.WS_OVERLAPPEDWINDOW,
        .ex_style = (if (is_special_window) special_ex else @as(c.DWORD, 0)) |
            @as(c.DWORD, @intCast(c.WS_EX_NOREDIRECTIONBITMAP)),
        .captionless = !is_special_window and caption_reveal.externalLayout(app).captionless(),
    };
}

/// `captionless`: WM_NCCALCSIZE gives the caption to the client (see
/// captionlessFrame), keeping the side and bottom frame.
const WindowStyles = struct { style: c.DWORD, ex_style: c.DWORD, captionless: bool };
pub const OuterSizePx = struct { w: c_int, h: c_int };

/// The window size whose client area is `client_w` x `client_h` at `dpi`.
/// Not AdjustWindowRectEx: it measures the frame at the system DPI, short for
/// a captioned window on a monitor of another density. Captionless, the
/// client starts at the window top, so only the bottom frame is added.
fn outerSizePx(styles: WindowStyles, client_w: c_int, client_h: c_int, dpi: c.UINT) OuterSizePx {
    var r: c.RECT = .{ .left = 0, .top = 0, .right = client_w, .bottom = client_h };
    _ = AdjustWindowRectExForDpi(&r, styles.style, 0, styles.ex_style, dpi);
    return .{ .w = r.right - r.left, .h = if (styles.captionless) r.bottom else r.bottom - r.top };
}

/// The styles `hwnd` has now. GetWindowLongW, not the Ptr variant: that
/// sign-extends WS_POPUP's bit 31 and @bitCast would not fit.
fn currentWindowStyles(app: *const App, hwnd: c.HWND) WindowStyles {
    const style: c.DWORD = @bitCast(c.GetWindowLongW(hwnd, c.GWL_STYLE));
    return .{
        .style = style,
        .ex_style = @bitCast(c.GetWindowLongW(hwnd, c.GWL_EXSTYLE)),
        .captionless = captionlessFrame(app, style),
    };
}

/// outerSizePx with `hwnd`'s current styles and DPI.
pub fn windowOuterSizePx(app: *const App, hwnd: c.HWND, client_w: c_int, client_h: c_int) OuterSizePx {
    return outerSizePx(currentWindowStyles(app, hwnd), client_w, client_h, window_mod.GetDpiForWindow(hwnd));
}

/// A normal (captioned) external window under `titlebar_style =
/// "hidden"`: no native caption, its own buttons on hover. Decided from
/// the style alone so WM_NCCALCSIZE can answer before the window is mapped
/// to its grid.
fn captionlessFrame(app: *const App, style: c.DWORD) bool {
    return caption_reveal.externalLayout(app).captionless() and (style & c.WS_CAPTION) == c.WS_CAPTION;
}

const DWMWA_CLOAK: c.DWORD = 13;

/// Cloaked, the window stays shown to Win32 (so it still gets WM_PAINT) but
/// DWM composites nothing for it. HRESULT ignored: pre-Windows 8 no-op.
fn setCloaked(hwnd: c.HWND, cloaked: bool) void {
    var v: c.BOOL = if (cloaked) c.TRUE else c.FALSE;
    _ = c.DwmSetWindowAttribute(hwnd, DWMWA_CLOAK, &v, @sizeOf(c.BOOL));
}

/// Show a reused window's first new frame: its swapchain still holds the last
/// frame it presented before it was hidden.
pub fn uncloakAfterPresent(ext_win: *app_mod.ExternalWindow) void {
    if (!ext_win.uncloak_on_present) return;
    ext_win.uncloak_on_present = false;
    _ = c.KillTimer(ext_win.hwnd, app_mod.TIMER_EXTERNAL_UNCLOAK);
    setCloaked(ext_win.hwnd, false);
}

/// Keep a closing decorated window's HWND and renderer for its grid's next
/// open, releasing the rest. False when there is no free slot; the caller
/// then destroys it as before.
fn parkExternalWindow(app: *App, grid_id: i64, ext_win: *app_mod.ExternalWindow) bool {
    if (classifyExternalSurface(grid_id) == .normal or ext_win.renderer.device_lost) return false;
    const slot = for (&app.parked_external_windows) |*s| {
        if (s.* == null) break s;
    } else return false;
    _ = c.SetWindowLongPtrW(ext_win.hwnd, c.GWLP_USERDATA, 0);
    _ = c.KillTimer(ext_win.hwnd, app_mod.TIMER_EXTERNAL_UNCLOAK);
    _ = c.ShowWindow(ext_win.hwnd, c.SW_HIDE);
    setCloaked(ext_win.hwnd, false);
    ext_win.deinitKeepingWindow(app.alloc, &app.row_vb_budget);
    slot.* = .{ .grid_id = grid_id, .hwnd = ext_win.hwnd, .renderer = ext_win.renderer };
    return true;
}

/// The parked window for `grid_id`, removed from its slot. One left on a
/// device since replaced is destroyed instead: its renderer cannot draw.
fn takeParkedExternalWindow(app: *App, grid_id: i64) ?app_mod.ParkedExternalWindow {
    for (&app.parked_external_windows) |*s| {
        const p = s.* orelse continue;
        if (p.grid_id != grid_id) continue;
        s.* = null;
        var parked = p;
        if (parked.renderer.device_lost or parked.renderer.device != app.d3d_device) {
            _ = c.DestroyWindow(parked.hwnd);
            parked.renderer.deinit();
            return null;
        }
        // Inputs derived from the last showing's grid, which is gone.
        parked.renderer.cell_age_cache = .{};
        parked.renderer.cell_text_cache = .{};
        parked.renderer.feedback_primed = false;
        // The active chain may have switched while it was parked.
        if (app.renderer) |*main_r| _ = parked.renderer.adoptShadersFrom(main_r);
        return parked;
    }
    return null;
}

pub fn closeExternalWindowOnUIThread(app: *App, grid_id: i64) void {
    if (applog.isEnabled()) applog.appLog("[win] closeExternalWindowOnUIThread: grid_id={d}\n", .{grid_id});

    // Check if paint is in progress - if so, defer the close
    // DXGI operations can pump messages, so close could be triggered during paint
    app.mu.lockUncancelable(core.clock.io());
    if (app.external_windows.get(grid_id)) |ew| {
        if (ew.paint_ref_count > 0) {
            // Paint is in progress - just mark as pending and let paint trigger close when done
            ew.is_pending_close = true;
            if (applog.isEnabled()) applog.appLog("[win] closeExternalWindowOnUIThread: paint in progress (ref={d}), deferring close\n", .{ew.paint_ref_count});
            app.mu.unlock(core.clock.io());
            return;
        }
    }

    // Save window position before removing (for tab switch restoration), for
    // the session that created the window only. The old server's windows
    // close after a restart or connect, and saving them then handed their
    // positions to the new server's windows that reuse the ids.
    if (app.external_windows.get(grid_id)) |ew| {
        const current_generation = app.external_session_generation.load(.acquire);
        if (ew.hwnd) |hwnd| {
            var rect: c.RECT = undefined;
            if (c.GetWindowRect(hwnd, &rect) != 0) {
                app.external_placement.save(grid_id, @floatFromInt(rect.left), @floatFromInt(rect.top), ew.session_generation, current_generation);
                if (applog.isEnabled()) applog.appLog("[win] saved position for grid_id={d}: ({d},{d})\n", .{ grid_id, rect.left, rect.top });
            }
        }
    }

    // Remove from external_windows HashMap and get the entry
    const entry = app.external_windows.fetchRemove(grid_id);
    // A later window reusing this grid id must start unedited.
    app.cell_age.drop(grid_id);
    app.cell_text.drop(grid_id);
    // Evict the scrollbar viewport cache entry for this grid; nothing else
    // removes it once the grid is gone (a dead grid_id is never re-queried),
    // so long sessions would otherwise accumulate one stale entry per
    // closed external window.
    _ = app.viewport_cache.remove(grid_id);
    app.mu.unlock(core.clock.io());

    if (entry) |e| {
        const ext_win = e.value; // *ExternalWindow (the heap box), not a value copy

        // Check if IME overlay was parented to this external window
        // If so, destroy it and reset the handle so main window can create a new one
        app.mu.lockUncancelable(core.clock.io());
        if (app.ime_overlay_hwnd) |overlay| {
            const parent = c.GetParent(overlay);
            if (parent == ext_win.hwnd) {
                _ = c.DestroyWindow(overlay);
                app.ime_overlay_hwnd = null;
                if (applog.isEnabled()) applog.appLog("[win] destroyed IME overlay parented to external window\n", .{});
            }
        }
        app.mu.unlock(core.clock.io());

        // Revoke before deinit's DestroyWindow: OLE holds a reference to the
        // target for as long as the window is registered.
        if (ext_win.surf.drop_target) |target| {
            drop_target.revoke(ext_win.hwnd, @ptrCast(@alignCast(target)));
            ext_win.surf.drop_target = null;
        }

        // deinit detaches the window from the App before destroying it, so
        // the WM_CAPTURECHANGED DestroyWindow sends cannot end a press this
        // window holds; left set, every later hover elsewhere is a drag.
        if (c.GetCapture() == ext_win.hwnd) {
            input.cancelMouseButtons(app);
            app.mu.lockUncancelable(core.clock.io());
            scrollbar.cancelPointer(scrollbar.externalBars(app, ext_win, grid_id));
            app.mu.unlock(core.clock.io());
        }

        // deinit handles DestroyWindow and resource cleanup
        if (!parkExternalWindow(app, grid_id, ext_win)) ext_win.deinit(app.alloc, &app.row_vb_budget);
        if (applog.isEnabled()) applog.appLog("[win] destroyed external window hwnd={*}\n", .{ext_win.hwnd});
        app.alloc.destroy(ext_win); // free the heap box itself; deinit() only frees its owned sub-resources

        // msg_show was stacked below msg_history: with the history entry
        // gone, the shared re-layout puts it back at the top.
        if (grid_id == app_mod.MSG_HISTORY_GRID_ID) messages.updateExtFloatPositions(app);
    }

    // Note: We intentionally do NOT remove pending_external_verts here because
    // the pending verts might belong to a new window with the same grid_id that
    // was created after the close event was queued but before this handler ran.
    // (onExternalWindowClose DOES remove them, and that is safe: it runs on the
    // core thread, and verts for a re-created same-grid_id window are enqueued
    // on that same thread strictly AFTER the close callback — an ordering this
    // UI-thread handler, which runs behind a posted message, cannot rely on.)
    //
    // Likewise we do NOT remove pending_external_windows entries by grid_id.
    // The new session can legitimately enqueue a same-grid_id create after
    // we posted WM_APP_CLOSE_EXTERNAL_WINDOW, and we cannot tell those
    // apart from old-session entries by grid_id alone.
    //
    // Wake any pending creates that were blocked by our is_pending_close
    // entry. The WM_APP_CREATE_EXTERNAL_WINDOW handler skips queue items
    // whose grid_id is held by an is_pending_close entry (to avoid
    // racing with paint that still holds a pointer into ext_win); now
    // that we have removed the old entry from external_windows, those
    // items are safe to retry. Wake the pending queue through the shared
    // helper so a queue-full PostMessageW failure gets a timer fallback.
    if (entry != null) {
        if (applog.isEnabled()) applog.appLog("[win] closeExternalWindowOnUIThread: waking pending creates after grid_id={d} close\n", .{grid_id});
        wakePendingExternalWindowCreates(app);
    }
}

pub fn onCursorGridChanged(ctx: ?*anyopaque, grid_id: i64) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (applog.isEnabled()) applog.appLog("[win] on_cursor_grid_changed: grid_id={d}\n", .{grid_id});

    // last_cursor_grid is written here, not when WM_APP_CURSOR_GRID_CHANGED
    // runs, so cursorBlinkAllowed sees the new grid while that is queued.
    app.mu.lockUncancelable(core.clock.io());
    // Compared with what the core last reported, not with last_cursor_grid,
    // which window creation also writes for a window the cursor may not have
    // entered.
    const repeated = app.core_reported_cursor_grid == grid_id;
    app.core_reported_cursor_grid = grid_id;
    app.last_cursor_grid = grid_id;
    app.mu.unlock(core.clock.io());

    // The core repeats the callback for the same grid while that grid's
    // window is not created yet and after an aborted flush; each repeat used
    // to bring the main window to the front again. The window, once created,
    // takes the foreground itself (cursor_may_enter).
    if (repeated) return;

    // Post message to UI thread to handle window activation
    if (app.hwnd) |main_hwnd| {
        _ = c.PostMessageW(main_hwnd, app_mod.WM_APP_CURSOR_GRID_CHANGED, @bitCast(grid_id), 0);
    }
}

// External window class name
pub const external_window_class_name: [:0]const u16 = std.unicode.utf8ToUtf16LeStringLiteral("ZonvieExternalWin");
pub var external_window_class_registered: bool = false;

/// Register the external window class (call once before creating external windows)
pub fn ensureExternalWindowClassRegistered() bool {
    if (external_window_class_registered) return true;

    var wc: c.WNDCLASSEXW = std.mem.zeroes(c.WNDCLASSEXW);
    wc.cbSize = @sizeOf(c.WNDCLASSEXW);
    wc.style = c.CS_HREDRAW | c.CS_VREDRAW;
    wc.lpfnWndProc = ExternalWndProc;
    wc.hInstance = c.GetModuleHandleW(null);
    wc.hCursor = c.LoadCursorW(null, @ptrFromInt(32512)); // IDC_ARROW
    wc.hbrBackground = null;
    wc.cbWndExtra = @sizeOf(isize);
    wc.lpszClassName = @ptrCast(external_window_class_name.ptr);

    if (c.RegisterClassExW(&wc) == 0) {
        if (applog.isEnabled()) applog.appLog("[win] Failed to register external window class\n", .{});
        return false;
    }

    external_window_class_registered = true;
    if (applog.isEnabled()) applog.appLog("[win] Registered external window class\n", .{});
    return true;
}

// --- Captionless normal window (`titlebar_style = "hidden"`) ---
// The grid reaches the window top. The window buttons are drawn over its
// top-right corner while the pointer is in the band, and resting in the band
// for a while reveals a bar that drags the window (as on the main window).

fn captionlessGrid(app: *const App, grid_id: i64) bool {
    return caption_reveal.externalLayout(app).captionless() and classifyExternalSurface(grid_id) == .normal;
}

const CaptionMetrics = struct { band_px: c_int, btn_w: c_int };

fn captionMetrics(ext_win: *const app_mod.ExternalWindow) CaptionMetrics {
    const s = ext_win.dpi_scale;
    return .{
        .band_px = @intFromFloat(@round(@as(f32, @floatFromInt(app_mod.TablineState.TAB_BAR_HEIGHT)) * s)),
        .btn_w = @intFromFloat(@round(@as(f32, @floatFromInt(app_mod.TablineState.WINDOW_BTN_WIDTH)) * s)),
    };
}

/// The caption's pixels change: the overlay is drawn over retained rows, so
/// what it leaves behind is only erased by redrawing every row.
fn repaintCaption(hwnd: c.HWND, app: *App, ext_win: *app_mod.ExternalWindow) void {
    app.mu.lockUncancelable(core.clock.io());
    ext_win.back_tex_valid = false;
    app.mu.unlock(core.clock.io());
    _ = c.InvalidateRect(hwnd, null, c.FALSE);
}

/// WM_NCCALCSIZE: the caption becomes client area; the side and bottom
/// frame stay native (they resize the window). Maximized, the window
/// overhangs the monitor by its frame, so the top is inset by it.
fn captionlessCalcSize(hwnd: c.HWND, msg: c.UINT, wParam: c.WPARAM, lParam: c.LPARAM) c.LRESULT {
    const params: *c.NCCALCSIZE_PARAMS = @ptrFromInt(@as(usize, @bitCast(lParam)));
    const top = params.rgrc[0].top;
    const result = c.DefWindowProcW(hwnd, msg, wParam, lParam);
    const frame_y = c.GetSystemMetrics(c.SM_CYFRAME) + c.GetSystemMetrics(c.SM_CXPADDEDBORDER);
    params.rgrc[0].top = if (c.IsZoomed(hwnd) != 0) top + frame_y else top;
    return result;
}

/// WM_NCHITTEST: the native frame first; then the top edge resizes, the
/// buttons are client (drawn and pressed here), a revealed drag bar is
/// caption and the rest is the grid's.
fn captionlessHitTest(hwnd: c.HWND, app: *App, msg: c.UINT, wParam: c.WPARAM, lParam: c.LPARAM) c.LRESULT {
    const native = c.DefWindowProcW(hwnd, msg, wParam, lParam);
    if (native != c.HTCLIENT) return native;
    const ext_win = (findExternalWindowByHwnd(app, hwnd) orelse return native).win;
    const lp: usize = @bitCast(lParam);
    var pt: c.POINT = .{
        .x = @as(i16, @bitCast(@as(u16, @truncate(lp)))),
        .y = @as(i16, @bitCast(@as(u16, @truncate(lp >> 16)))),
    };
    _ = c.ScreenToClient(hwnd, &pt);
    const frame_y = c.GetSystemMetrics(c.SM_CYFRAME) + c.GetSystemMetrics(c.SM_CXPADDEDBORDER);
    if (c.IsZoomed(hwnd) == 0 and pt.y < frame_y) return c.HTTOP;
    var client: c.RECT = undefined;
    _ = c.GetClientRect(hwnd, &client);
    const m = captionMetrics(ext_win);
    if (ext_win.caption.drag_bar.revealed and caption_reveal.buttonAt(m.btn_w, m.band_px, client.right, pt.x, pt.y) != null) return c.HTCLIENT;
    if (ext_win.caption.drag_bar.revealed and caption_reveal.inBand(m.band_px, client.right, pt.x, pt.y)) return c.HTCAPTION;
    return c.HTCLIENT;
}

/// Recompute reveal, hover and the drag-bar timer from the cursor, and
/// repaint on a change. `source` is the mouse message's kind, null for a
/// leave notice.
fn updateCaptionPointer(hwnd: c.HWND, app: *App, ext_win: *app_mod.ExternalWindow, source: ?caption_reveal.Source) void {
    const m = captionMetrics(ext_win);
    const cap = &ext_win.caption;
    var changed = caption_reveal.update(hwnd, &cap.revealed, m.band_px, source);
    var client: c.RECT = undefined;
    _ = c.GetClientRect(hwnd, &client);
    const p = input.cursorClientPos(hwnd);
    const btn = if (cap.drag_bar.revealed) caption_reveal.buttonAt(m.btn_w, m.band_px, client.right, p.x, p.y) else null;
    if (btn != cap.hovered_btn) {
        cap.hovered_btn = btn;
        changed = true;
    }
    const step = cap.drag_bar.onPointer(cap.revealed, btn != null, dragBarAllowed(app, ext_win), c.GetTickCount64());
    if (caption_reveal.applyDragBar(hwnd, &cap.drag_bar, step)) changed = true;
    if (changed) repaintCaption(hwnd, app, ext_win);
}

/// TIMER_DRAG_BAR_REVEAL: the pointer rested in the band; reveal the bar if
/// it is still there.
fn onCaptionDragBarTimer(hwnd: c.HWND, app: *App, ext_win: *app_mod.ExternalWindow) void {
    const cap = &ext_win.caption;
    const in_band = caption_reveal.pointerInBand(hwnd, captionMetrics(ext_win).band_px);
    const step = cap.drag_bar.onTimer(in_band, dragBarAllowed(app, ext_win), c.GetTickCount64());
    if (caption_reveal.applyDragBar(hwnd, &cap.drag_bar, step)) repaintCaption(hwnd, app, ext_win);
}

/// The one gate for both DragBar inputs: an editor selection drag or this
/// window's scrollbar-knob drag keeps the bar down.
fn dragBarAllowed(app: *const App, ext_win: *const app_mod.ExternalWindow) bool {
    return !sidebar_caption.editorPressHeld(app) and !ext_win.surf.barDragging();
}

/// A left press on a window button. True when it was one.
fn captionMouseDown(hwnd: c.HWND, app: *App, ext_win: *app_mod.ExternalWindow, x: c_int, y: c_int) bool {
    // The buttons show with the drag bar; a hidden one takes no click.
    if (!ext_win.caption.drag_bar.revealed) return false;
    var client: c.RECT = undefined;
    _ = c.GetClientRect(hwnd, &client);
    const m = captionMetrics(ext_win);
    const btn = caption_reveal.buttonAt(m.btn_w, m.band_px, client.right, x, y) orelse return false;
    ext_win.caption.pressed_btn = btn;
    _ = c.SetCapture(hwnd);
    repaintCaption(hwnd, app, ext_win);
    return true;
}

/// The release of a pressed window button. True when one was pressed; it
/// acts only when released over the same button.
fn captionMouseUp(hwnd: c.HWND, app: *App, ext_win: *app_mod.ExternalWindow, x: c_int, y: c_int) bool {
    const pressed = ext_win.caption.pressed_btn orelse return false;
    ext_win.caption.pressed_btn = null;
    _ = c.ReleaseCapture();
    repaintCaption(hwnd, app, ext_win);
    var client: c.RECT = undefined;
    _ = c.GetClientRect(hwnd, &client);
    const m = captionMetrics(ext_win);
    if (caption_reveal.buttonAt(m.btn_w, m.band_px, client.right, x, y) != pressed) return true;
    switch (pressed) {
        0 => _ = c.ShowWindow(hwnd, c.SW_MINIMIZE),
        1 => _ = c.ShowWindow(hwnd, if (c.IsZoomed(hwnd) != 0) c.SW_RESTORE else c.SW_MAXIMIZE),
        else => _ = c.PostMessageW(hwnd, c.WM_CLOSE, 0, 0),
    }
    return true;
}

/// Vertices captionVerts appends at most: drag bar, hover wash, minimize
/// bar, maximize outline (4 bars), close cross (CLOSE_BADGE_VERTS).
const CAPTION_MAX_VERTS: usize = 6 + 6 + 6 + 24 + app_mod.CLOSE_BADGE_VERTS;

fn colorrefRgba(cr: c.COLORREF) [4]f32 {
    return .{
        @as(f32, @floatFromInt(cr & 0xFF)) / 255.0,
        @as(f32, @floatFromInt((cr >> 8) & 0xFF)) / 255.0,
        @as(f32, @floatFromInt((cr >> 16) & 0xFF)) / 255.0,
        1.0,
    };
}

/// The caption overlay of a `width_px` x `height_px` window in clip space:
/// the drag bar when revealed, and the buttons while shown, the hovered (or
/// pressed) one washed. Returns the count written to `out`.
fn captionVerts(
    out: *[CAPTION_MAX_VERTS]app_mod.Vertex,
    cap: caption_reveal.ExternalCaption,
    m: CaptionMetrics,
    icon_px: c_int,
    pal: tabline_mod.TitlebarPalette,
    width_px: f32,
    height_px: f32,
    grid_id: i64,
) usize {
    const Ndc = struct {
        w: f32,
        h: f32,
        fn x(self: @This(), px: f32) f32 {
            return px / (self.w / 2.0) - 1.0;
        }
        fn y(self: @This(), px: f32) f32 {
            return 1.0 - px / (self.h / 2.0);
        }
        fn dx(self: @This(), px: f32) f32 {
            return px / (self.w / 2.0);
        }
        fn dy(self: @This(), px: f32) f32 {
            return px / (self.h / 2.0);
        }
    };
    const n: Ndc = .{ .w = width_px, .h = height_px };
    const solid: [2]f32 = .{ -1.0, -1.0 };
    const band: f32 = @floatFromInt(m.band_px);
    const btn_w: f32 = @floatFromInt(m.btn_w);
    const group_left = width_px - btn_w * 3;
    var idx: usize = 0;

    if (cap.drag_bar.revealed) {
        idx = app_mod.addRectVerts(out, idx, n.x(0), n.y(0), n.dx(@max(0, group_left)), n.dy(band), colorrefRgba(pal.wbtn_hover_bg), solid, grid_id);
    }
    if (!caption_reveal.buttonsShown(true, cap.drag_bar.revealed, cap.pressed_btn != null)) return idx;

    const lit = cap.pressed_btn orelse cap.hovered_btn;
    if (lit) |b| {
        const wash = if (b == 2) pal.wbtn_close_hover_bg else pal.wbtn_hover_bg;
        const left = group_left + btn_w * @as(f32, @floatFromInt(b));
        idx = app_mod.addRectVerts(out, idx, n.x(left), n.y(0), n.dx(btn_w), n.dy(band), colorrefRgba(wash), solid, grid_id);
    }

    const icon: f32 = @floatFromInt(icon_px);
    const stroke: f32 = @max(1.0, @round(icon / 10.0));
    const top = @round((band - icon) / 2.0);
    const color = colorrefRgba(pal.wbtn_icon);
    // Minimize: a bar across the icon box's middle.
    const min_left = group_left + @round((btn_w - icon) / 2.0);
    idx = app_mod.addRectVerts(out, idx, n.x(min_left), n.y(top + @round(icon / 2.0)), n.dx(icon), n.dy(stroke), color, solid, grid_id);
    // Maximize: the box's outline.
    const max_left = group_left + btn_w + @round((btn_w - icon) / 2.0);
    idx = app_mod.addRectVerts(out, idx, n.x(max_left), n.y(top), n.dx(icon), n.dy(stroke), color, solid, grid_id);
    idx = app_mod.addRectVerts(out, idx, n.x(max_left), n.y(top + icon - stroke), n.dx(icon), n.dy(stroke), color, solid, grid_id);
    idx = app_mod.addRectVerts(out, idx, n.x(max_left), n.y(top), n.dx(stroke), n.dy(icon), color, solid, grid_id);
    idx = app_mod.addRectVerts(out, idx, n.x(max_left + icon - stroke), n.y(top), n.dx(stroke), n.dy(icon), color, solid, grid_id);
    // Close: a cross, white on the red wash when lit.
    const close_left = group_left + btn_w * 2 + @round((btn_w - icon) / 2.0);
    const close_color = if (lit == 2) colorrefRgba(pal.wbtn_close_hover_icon) else color;
    return app_mod.addCloseBadgeVerts(out, idx, n.x(close_left), n.y(top), n.dx(icon), n.dy(icon), close_color, 0.0, grid_id);
}

/// Draw the caption overlay over the rows of a captionless normal window
/// and return the band it covers, for the present damage.
fn drawCaptionOverlay(g: *d3d11.Renderer, app: *App, ext_win: *app_mod.ExternalWindow, grid_id: i64) !?c.RECT {
    if (!caption_reveal.externalLayout(app).captionless()) return null;
    const cap = ext_win.caption;
    if (!cap.drag_bar.revealed and !caption_reveal.buttonsShown(true, cap.drag_bar.revealed, cap.pressed_btn != null)) return null;
    if (g.width == 0 or g.height == 0) return null;
    const m = captionMetrics(ext_win);
    var verts: [CAPTION_MAX_VERTS]app_mod.Vertex = undefined;
    const icon_px: c_int = @intFromFloat(@round(10.0 * ext_win.dpi_scale));
    const n = captionVerts(&verts, cap, m, icon_px, tabline_mod.currentTitlebarPalette(app), @floatFromInt(g.width), @floatFromInt(g.height), grid_id);
    try app_mod.drawScrollbarOverlay(g, &ext_win.surf.paint.caption_vb, &ext_win.surf.paint.caption_vb_bytes, verts[0..n]);
    return .{ .left = 0, .top = 0, .right = @intCast(g.width), .bottom = @min(m.band_px, @as(c_int, @intCast(g.height))) };
}

pub export fn ExternalWndProc(
    hwnd: c.HWND,
    msg: c.UINT,
    wParam: c.WPARAM,
    lParam: c.LPARAM,
) callconv(.winapi) c.LRESULT {
    switch (msg) {
        // Keep the acrylic backdrop blurred when the window is inactive by
        // forcing DWM to treat it as active (matches the main window).
        c.WM_NCACTIVATE => return input.ncActivate(app_mod.getApp(hwnd), hwnd, msg, wParam, lParam),
        0x02E0 => { // WM_DPICHANGED
            if (app_mod.getApp(hwnd)) |app| {
                // Device/D2D/renderer creation in WM_APP_DEVICE_LOST_RECOVER
                // can pump messages and reenter this handler on the same UI
                // thread while that handler still holds app.mu/atlas.mu for
                // parts of its own work — proceeding here could self-deadlock
                // the same way main window's WM_PAINT/WM_SIZE/WM_DPICHANGED
                // would without their guard. Apply only the suggested HWND
                // rect; recovery replays this window's current DPI and client
                // size before publishing the new renderer.
                if (app.device_lost_recovering) {
                    const suggested: *const c.RECT = @ptrFromInt(@as(usize, @bitCast(lParam)));
                    _ = c.SetWindowPos(
                        hwnd,
                        null,
                        suggested.left,
                        suggested.top,
                        suggested.right - suggested.left,
                        suggested.bottom - suggested.top,
                        c.SWP_NOZORDER | c.SWP_NOACTIVATE,
                    );
                    return 0;
                }
                const new_dpi: u32 = @as(u32, @intCast(wParam & 0xFFFF)); // LOWORD
                const new_scale = @as(f32, @floatFromInt(new_dpi)) / 96.0;
                if (applog.isEnabled()) applog.appLog("[win] ExternalWndProc WM_DPICHANGED hwnd={*} new_dpi={d}\n", .{ hwnd, new_dpi });

                // Update ONLY this window's own scrollbar-geometry DPI. Do
                // NOT call atlas.updateDpi()/invalidate_glyph_cache here:
                // app.atlas is a single instance shared by the main window
                // and every external window (see MED-5 in the fix-plan doc)
                // -- rescaling it here based on one external window's
                // monitor would corrupt every other window's glyph
                // rendering on their next repaint.
                app.mu.lockUncancelable(core.clock.io());
                if (findExternalWindowByHwndLocked(app, hwnd)) |hit| hit.win.dpi_scale = new_scale;
                app.mu.unlock(core.clock.io());

                // WM_GETDPISCALEDSIZE (below) handed Windows the size to scale
                // to, so the suggested rect already keeps the grid area.
                const suggested: *const c.RECT = @ptrFromInt(@as(usize, @bitCast(lParam)));
                _ = c.SetWindowPos(
                    hwnd,
                    null,
                    suggested.left,
                    suggested.top,
                    suggested.right - suggested.left,
                    suggested.bottom - suggested.top,
                    c.SWP_NOZORDER | c.SWP_NOACTIVATE,
                );
            }
            return 0;
        },
        0x02E4 => { // WM_GETDPISCALEDSIZE
            // The size Windows would pick scales the whole window by the DPI
            // ratio, but cells keep the main window's size (the shared
            // atlas), so it made WM_SIZE ask Neovim for more rows and columns.
            // Keep the grid area and re-derive only the chrome, as creation
            // does. Answering here, rather than resizing in WM_DPICHANGED,
            // lets Windows build the suggested rect around this size, so the
            // window does not land mostly on the monitor it left and bounce.
            const app = app_mod.getApp(hwnd) orelse return 0;
            const new_dpi: u32 = @as(u32, @intCast(wParam & 0xFFFF));
            const new_scale = @as(f32, @floatFromInt(new_dpi)) / 96.0;
            const hit = findExternalWindowByHwnd(app, hwnd);
            const grid_id: ?i64 = if (hit) |h| h.grid_id else null;
            const old_scale: f32 = if (hit) |h| h.win.dpi_scale else app.dpi_scale;
            const gid = grid_id orelse return 0;
            var client: c.RECT = undefined;
            if (c.GetClientRect(hwnd, &client) == 0) return 0;
            const old_in = externalSurfaceInsetsPx(app, gid, old_scale);
            const new_in = externalSurfaceInsetsPx(app, gid, new_scale);
            const outer = outerSizePx(currentWindowStyles(app, hwnd), client.right - old_in.w + new_in.w, client.bottom - old_in.h + new_in.h, new_dpi);
            const size: *c.SIZE = @ptrFromInt(@as(usize, @bitCast(lParam)));
            size.cx = outer.w;
            size.cy = outer.h;
            return 1;
        },
        c.WM_PAINT => {
            if (applog.isEnabled()) applog.appLog("[win] ExternalWndProc WM_PAINT hwnd={*}\n", .{hwnd});
            if (app_mod.getApp(hwnd)) |app| {
                app.mu.lockUncancelable(core.clock.io());
                if (findExternalWindowByHwndLocked(app, hwnd)) |hit| {
                    hit.win.surf.paint_retry_deadline_ms = 0;
                    hit.win.surf.paint_retry.paintStarted();
                }
                app.mu.unlock(core.clock.io());
                if (app.paintReentrancyBlocked()) {
                    app.consumeReentrantPaint(hwnd);
                    return 0;
                }
                app.wm_paint_in_progress = true;
                defer {
                    app.wm_paint_in_progress = false;
                    _ = app.finishActiveOperation();
                }
                // Check if this is the message window
                if (app.message_window) |msg_win| {
                    if (msg_win.hwnd == hwnd) {
                        if (applog.isEnabled()) applog.appLog("[win] ExternalWndProc calling paintMessageWindow\n", .{});
                        messages.paintMessageWindow(hwnd, app);
                        return 0;
                    }
                }
                // Check if this is a mini window
                inline for ([_]app_mod.MiniWindowId{ .showmode, .showcmd, .ruler, .custom }) |id| {
                    const idx = @intFromEnum(id);
                    if (app.mini_windows[idx].hwnd) |mini_hwnd| {
                        if (mini_hwnd == hwnd) {
                            if (applog.isEnabled()) applog.appLog("[win] ExternalWndProc calling paintMiniWindow for {s}\n", .{@tagName(id)});
                            messages.paintMiniWindow(hwnd, app);
                            return 0;
                        }
                    }
                }
                if (applog.isEnabled()) applog.appLog("[win] ExternalWndProc calling paintExternalWindow\n", .{});
                paintExternalWindow(hwnd, app);
            } else {
                if (applog.isEnabled()) applog.appLog("[win] ExternalWndProc getApp returned null\n", .{});
                // Must call BeginPaint/EndPaint even if we don't draw
                var ps: c.PAINTSTRUCT = undefined;
                _ = c.BeginPaint(hwnd, &ps);
                _ = c.EndPaint(hwnd, &ps);
            }
            return 0;
        },
        c.WM_CLOSE => {
            // Closing an external window closes the Neovim window it shows,
            // as on macOS; the HWND is torn down when Neovim confirms through
            // on_external_window_close. Hiding it instead left the Neovim
            // window alive, still receiving rows, with nothing to bring it
            // back. Decorated windows (cmdline, popupmenu, messages) and a
            // grid with no Neovim window keep the old hide.
            if (app_mod.getApp(hwnd)) |app| {
                const grid_id: ?i64 = if (findExternalWindowByHwnd(app, hwnd)) |hit| hit.grid_id else null;
                if (grid_id) |gid| {
                    if (gid >= 0) {
                        if (app.corep) |corep| {
                            if (app_mod.zonvie_core_request_win_close(corep, gid) != 0) return 0;
                        }
                    }
                }
            }
            _ = c.ShowWindow(hwnd, c.SW_HIDE);
            return 0;
        },
        c.WM_SETTINGCHANGE, c.WM_THEMECHANGED => return window_mod.themeMessage(hwnd, msg, wParam, lParam).?,
        c.WM_DESTROY => {
            // Clear userdata
            _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
            return 0;
        },
        // Forward keyboard input to core (same as main window)
        c.WM_KEYDOWN, c.WM_SYSKEYDOWN => {
            if (app_mod.getApp(hwnd)) |app| {
                if (input.handleKeyDownMessage(app, wParam, lParam)) return 0;
            }
        },
        c.WM_CHAR, c.WM_SYSCHAR => {
            if (app_mod.getApp(hwnd)) |app| {
                input.handleCharMessage(app, wParam);
                return 0;
            }
        },
        c.WM_SIZE => {
            // SIZE_MINIMIZED: an iconic window keeps reporting a non-zero
            // client rect, so deriving rows/cols from it and asking Neovim to
            // resize would hand it a one-row split and destroy the layout. A
            // normal external window carries a minimize box, so this is
            // reachable. The main window's handler has always returned here.
            // IsIconic too: the size replays (timer, fallback message,
            // deferred service) send a synthetic WM_SIZE with wParam 0, and
            // one landing while the window is minimized is the same request.
            // The main window's replayMainSize has that check; these had not.
            const SIZE_MINIMIZED = 1;
            if (wParam == SIZE_MINIMIZED or c.IsIconic(hwnd) != 0) return 0;

            if (app_mod.getApp(hwnd)) |app| {
                // Boxes anchored to this window follow it (msg_pos window/grid).
                app_mod.scheduleFloatReposition(app);
                // See WM_DPICHANGED's identical guard above — device-lost
                // recovery can reenter this handler on the same UI thread
                // while still holding app.mu/atlas.mu for parts of its own
                // work.
                if (app.device_lost_recovering) {
                    scheduleExternalSizeReplay(hwnd, app);
                    return 0;
                }
                // Get new client area size
                var rc: c.RECT = undefined;
                _ = c.GetClientRect(hwnd, &rc);
                const client_w: u32 = @intCast(rc.right - rc.left);
                const client_h: u32 = @intCast(rc.bottom - rc.top);

                if (client_w == 0 or client_h == 0) {
                    return 0;
                }

                app.mu.lockUncancelable(core.clock.io());

                // Find grid_id and ext_window for this hwnd
                var grid_id: ?i64 = null;
                var suppress = false;
                var surface_dpi_scale: f32 = app.dpi_scale;
                var grid_rows: u32 = 0;
                var grid_cols: u32 = 0;
                if (findExternalWindowByHwndLocked(app, hwnd)) |hit| {
                    grid_id = hit.grid_id;
                    suppress = hit.win.suppress_resize_callback;
                    surface_dpi_scale = hit.win.dpi_scale;
                    grid_rows = hit.win.surf.surface.rows;
                    grid_cols = hit.win.surf.surface.cols;
                }

                // A grid in its own font counts its rows and columns in that font.
                const cell = framingCellPxLocked(app, grid_id orelse 0);
                const cell_w = cell.cell_w;
                const cell_h = cell.cell_h;
                const corep = app.corep;
                // Same reservation the paint applies, and the same one the main
                // window's grid-size derivation has always applied: in "always"
                // mode the scrollbar owns a strip that is not text.
                const content_w = app_mod.effectiveContentWidthAt(app, client_w, surface_dpi_scale);
                // An editor card's margin and padding are not text either.
                const card = if (grid_id) |gid| normalCardPx(app, classifyExternalSurface(gid)) else null;

                app.mu.unlock(core.clock.io());

                // Skip tryResizeGrid when window is being resized programmatically
                // (from Neovim grid_resize). Only report back on user-initiated resizes.
                if (suppress) return 0;

                if (grid_id) |gid| {
                    // Cmdline, popupmenu and message surfaces are sized by
                    // zonvie, not Neovim, which has no such grid to resize.
                    if (classifyExternalSurface(gid) != .normal) return 0;
                    if (cell_w > 0 and cell_h > 0) {
                        const grid_w: u32 = if (card) |l| content_w -| @as(u32, @intCast(l.grid.left + l.grid.right)) else content_w;
                        const new_cols: u32 = grid_w / cell_w;
                        // The horizontal scrollbar's strip is not text either.
                        const new_rows: u32 = normalRowsForClientPx(client_h, card, @intCast(hstripPx(app, .normal, surface_dpi_scale)), cell_h);

                        if (new_rows > 0 and new_cols > 0) {
                            // A WM_SIZE at the grid's own size (DPI change,
                            // restore, frame change) asks Neovim for nothing
                            // -- unless another size is out, which Neovim
                            // would end at instead (as macOS windowDidResize).
                            if (new_rows == grid_rows and new_cols == grid_cols and
                                app_mod.zonvie_core_external_resize_outstanding(corep, gid, new_rows, new_cols) == 0) return 0;
                            if (applog.isEnabled()) applog.appLog("[win] external WM_SIZE grid_id={d} client=({d},{d}) cell=({d},{d}) -> rows={d} cols={d}\n", .{
                                gid, client_w, client_h, cell_w, cell_h, new_rows, new_cols,
                            });
                            // The core keeps one request out per window and
                            // sends the newest size on each answer.
                            app_mod.zonvie_core_try_resize_grid(corep, gid, new_rows, new_cols);
                        }
                    }
                }
            }
            return 0;
        },
        c.WM_MOUSEWHEEL, c.WM_MOUSEHWHEEL => {
            if (app_mod.getApp(hwnd)) |app| {
                const horizontal = msg == c.WM_MOUSEHWHEEL;
                const hit = findExternalWindowByHwnd(app, hwnd);

                if (hit) |h| {
                    // The scroll-mode bar shows from updateScrollbar when the
                    // viewport moves, as on the main window.
                    input.handleMouseWheel(hwnd, wParam, lParam, app, h.grid_id, horizontal);
                }
                return 0;
            }
        },

        // --- Scrollbar and grid mouse handling for external windows ---
        c.WM_LBUTTONDOWN, c.WM_RBUTTONDOWN, c.WM_MBUTTONDOWN, c.WM_XBUTTONDOWN => {
            if (app_mod.getApp(hwnd)) |app| {
                const pos = input.mousePosFromLParam(lParam);
                const x = pos.x;
                const y = pos.y;

                const hit = findExternalWindowByHwnd(app, hwnd);
                const grid_id: ?i64 = if (hit) |h| h.grid_id else null;
                const ext_window: ?*app_mod.ExternalWindow = if (hit) |h| h.win else null;

                if (grid_id != null and ext_window != null) {
                    // The window's own chrome claims the press first, so the
                    // copy button's release is not interpreted as a scrollbar
                    // or grid interaction. Left button only: the others have
                    // no chrome meaning and go straight to the editor. Mid
                    // editor drag the press is the editor's too (see the main
                    // window's press handler).
                    if (msg == c.WM_LBUTTONDOWN and app.press_claim.held_mask == 0) {
                        if (captionlessGrid(app, grid_id.?) and captionMouseDown(hwnd, app, ext_window.?, x, y)) return 0;
                        ext_window.?.copy_button_pressed = hitTestCopyButton(hwnd, app, grid_id.?, x, y);
                        if (ext_window.?.copy_button_pressed) return 0;
                        ext_window.?.close_badge_pressed = hitTestCloseBadge(hwnd, app, grid_id.?, x, y);
                        if (ext_window.?.close_badge_pressed) return 0;
                        if (scrollbar.mouseDown(app, scrollbar.externalBars(app, ext_window.?, grid_id.?), x, y)) {
                            return 0;
                        }
                        // Anywhere else on msg_show drags the window. The OS
                        // move loop rather than HTCAPTION from WM_NCHITTEST:
                        // that would turn every mouse message into its NC
                        // variant and lose the hover the badge and the
                        // auto-hide pause both read.
                        // WM_MOVING pins the window once it actually moves.
                        if (classifyExternalSurface(grid_id.?) == .msg_show) {
                            _ = c.ReleaseCapture();
                            _ = c.SendMessageW(hwnd, c.WM_NCLBUTTONDOWN, c.HTCAPTION, 0);
                            return 0;
                        }
                    }

                    // Only a real window grid is an editor target. The cmdline,
                    // popupmenu and message surfaces carry sentinel grid ids
                    // the core forwards to Neovim unchanged, which resolves
                    // them against the screen instead: a click on a message
                    // moved the cursor in the buffer behind it, and a middle
                    // click pasted there. The core refuses such a button for
                    // every frontend (pointer_target.buttonReachesNeovim);
                    // returning here also keeps the press from capturing.
                    if (classifyExternalSurface(grid_id.?) != .normal) return 0;

                    // The horizontal scrollbar's strip is under the grid, not
                    // in it: no button's press there names a cell (the left
                    // button's went to scrollbar.mouseDown above).
                    if (app.press_claim.held_mask == 0 and
                        scrollbar.pointInStrip(scrollbar.externalBars(app, ext_window.?, grid_id.?), x, y))
                    {
                        return input.mouseButtonResult(msg);
                    }

                    // A float anchored inside this window is one of its layers,
                    // not a window of its own, so the press has to say which
                    // grid it landed on -- Neovim trusts the id it is given.
                    const target = input.resolveSurfaceTarget(app, &ext_window.?.surf.tbs, grid_id.?, false, x, y);
                    input.pressEditorButton(app, hwnd, msg, wParam, target);
                    return input.mouseButtonResult(msg);
                }
            }
        },

        c.WM_SETCURSOR => {
            const hit_test: u16 = @truncate(@as(usize, @bitCast(lParam)));
            if (hit_test == c.HTCLIENT) {
                if (app_mod.getApp(hwnd)) |app| {
                    const p = input.cursorClientPos(hwnd);
                    const hit = findExternalWindowByHwnd(app, hwnd);
                    // Only a real window grid is an editor target (see the
                    // button handler); its layers resolve as a click would.
                    const target: ?input.MouseTarget = if (hit) |h|
                        (if (classifyExternalSurface(h.grid_id) == .normal)
                            input.resolveSurfaceTarget(app, &h.win.surf.tbs, h.grid_id, false, p.x, p.y)
                        else
                            null)
                    else
                        null;
                    if (input.showUrlCursor(app, target)) return 1;
                }
            }
            return c.DefWindowProcW(hwnd, msg, wParam, lParam);
        },

        c.WM_CAPTURECHANGED => {
            // WM_LBUTTONUP never arrives once capture is stolen, and that is the
            // only place the scrollbar track repeat is killed — without this it
            // keeps issuing page scrolls indefinitely.
            if (app_mod.getApp(hwnd)) |app| {
                // Same reason the editor drag must end: a held button left set
                // here turns every later hover into a drag.
                input.cancelMouseButtons(app);
                app.mu.lockUncancelable(core.clock.io());
                if (findExternalWindowByHwndLocked(app, hwnd)) |hit| scrollbar.cancelPointer(scrollbar.externalBars(app, hit.win, hit.grid_id));
                app.mu.unlock(core.clock.io());
            }
            return 0;
        },

        c.WM_LBUTTONUP, c.WM_RBUTTONUP, c.WM_MBUTTONUP, c.WM_XBUTTONUP => {
            if (app_mod.getApp(hwnd)) |app| {
                const pos = input.mousePosFromLParam(lParam);
                const x = pos.x;
                const y = pos.y;

                const rel = input.takeButtonRelease(app, msg, wParam);

                const hit = findExternalWindowByHwnd(app, hwnd);
                const grid_id: ?i64 = if (hit) |h| h.grid_id else null;
                const ext_window: ?*app_mod.ExternalWindow = if (hit) |h| h.win else null;

                // ReleaseCapture posts WM_CAPTURECHANGED to this window
                // synchronously, and that handler drops scrollbar_dragging and
                // the pending line with it. Release only after the scrollbar
                // has committed its final position below, or a drag ends where
                // it started.
                defer if (!rel.left_drag_continues) {
                    _ = c.ReleaseCapture();
                };

                if (grid_id != null and ext_window != null) {
                    // Mirrors the press gate: a sentinel-grid surface never
                    // sent a press, so it must not send a release either.
                    const editor_target = classifyExternalSurface(grid_id.?) == .normal;
                    // The press chose the grid; the release must not re-choose
                    // it, or letting go outside the float ends the selection in
                    // the window behind it.
                    const up_target = input.rebaseSurfaceTarget(app, &ext_window.?.surf.tbs, grid_id.?, false, rel.press_grid, x, y);
                    if (msg != c.WM_LBUTTONUP) {
                        if (editor_target) input.releaseEditorButton(app, msg, wParam, rel, up_target);
                        return input.mouseButtonResult(msg);
                    }
                    // The scrollbar first, as on the main window: a knob drag
                    // ending over the copy button must end the drag.
                    if (ext_window.?.surf.barPressHeld()) {
                        scrollbar.mouseUp(app, scrollbar.externalBars(app, ext_window.?, grid_id.?));
                        return 0;
                    }
                    if (captionMouseUp(hwnd, app, ext_window.?, x, y)) return 0;
                    const badge_pressed = ext_window.?.close_badge_pressed;
                    ext_window.?.close_badge_pressed = false;
                    if (badge_pressed) {
                        if (!hitTestCloseBadge(hwnd, app, grid_id.?, x, y)) return 0;
                        if (app.hwnd) |main_hwnd| _ = c.PostMessageW(main_hwnd, app_mod.WM_APP_MSG_DISMISS, 0, 0);
                        return 0;
                    }
                    const copy_pressed = ext_window.?.copy_button_pressed;
                    ext_window.?.copy_button_pressed = false;
                    if (copy_pressed) {
                        if (!hitTestCopyButton(hwnd, app, grid_id.?, x, y)) return 0;
                        // A new click restarts the retry budget.
                        _ = c.KillTimer(hwnd, app_mod.TIMER_COPY_BUTTON_RETRY);
                        ext_window.?.copy_attempts_left = render_pipeline_helpers.copy_text_max_attempts;
                        runCopyAttempt(hwnd, app, ext_window.?, grid_id.?);
                        return 0;
                    }
                    if (editor_target) {
                        input.releaseEditorButton(app, msg, wParam, rel, up_target);
                    }
                    return 0;
                }
            }
        },

        c.WM_MOUSEMOVE => {
            if (app_mod.getApp(hwnd)) |app| {
                const pos = input.mousePosFromLParam(lParam);
                const x = pos.x;
                const y = pos.y;

                const hit = findExternalWindowByHwnd(app, hwnd);
                const grid_id: ?i64 = if (hit) |h| h.grid_id else null;
                const ext_window: ?*app_mod.ExternalWindow = if (hit) |h| h.win else null;

                if (grid_id != null and ext_window != null) {
                    const ext_win = ext_window.?;

                    // Handle scrollbar dragging
                    if (ext_win.surf.barDragging()) {
                        _ = scrollbar.mouseMove(app, scrollbar.externalBars(app, ext_win, grid_id.?), x, y);
                        return 0;
                    }

                    if (captionlessGrid(app, grid_id.?)) {
                        updateCaptionPointer(hwnd, app, ext_win, .client);
                        // A held window button keeps the moves; they are not the editor's drag.
                        if (ext_win.caption.pressed_btn != null) return 0;
                    }

                    // Copy-button hover: repaint only on a state change so an
                    // ordinary mouse move over the surface costs nothing.
                    const copy_hover = hitTestCopyButton(hwnd, app, grid_id.?, x, y);
                    if (copy_hover != ext_win.copy_button_hover) {
                        ext_win.copy_button_hover = copy_hover;
                        _ = c.InvalidateRect(hwnd, null, c.FALSE);
                    }
                    if (classifyExternalSurface(grid_id.?) == .msg_show and
                        ext_win.msg_chrome.pointer(true, hitTestCloseBadge(hwnd, app, grid_id.?, x, y)))
                    {
                        _ = c.InvalidateRect(hwnd, null, c.FALSE);
                    }

                    // The pointer is somewhere on the surface, copy button
                    // included — the message must not vanish under it.
                    setMsgHover(app, ext_win, grid_id.?, true);

                    // WM_MOUSELEAVE is tracked below on every move.
                    _ = scrollbar.hover(app, scrollbar.externalBars(app, ext_win, grid_id.?), x, y);

                    // Track mouse for WM_MOUSELEAVE
                    input.trackMouseLeave(hwnd);

                    // A held button makes this a drag. The scrollbar drag
                    // returned above, so anything reaching here belongs to the
                    // editor's own selection -- on a real window grid only,
                    // for the reason the press gate states.
                    if (classifyExternalSurface(grid_id.?) == .normal) {
                        if (input.heldMouseButtonName(app.press_claim.owner)) |button| {
                            const drag_target = input.rebaseSurfaceTarget(app, &ext_win.surf.tbs, grid_id.?, false, app.mouse_press_grid_id, x, y);
                            input.sendMouseButton(app, drag_target.grid_id, button, .drag, drag_target.x, drag_target.y, wParam);
                        } else if (input.wantsMouseMove(app, wParam) and
                            c.GetCapture() != hwnd and !copy_hover and
                            !(captionlessGrid(app, grid_id.?) and ext_win.caption.hovered_btn != null))
                        {
                            // No button: a 'mousemoveevent' move on the cell a
                            // press would name, unless a window button or the
                            // scrollbar would take that press.
                            var client: c.RECT = undefined;
                            _ = c.GetClientRect(hwnd, &client);
                            if (!scrollbar.takesPointerAt(app, scrollbar.externalBars(app, ext_win, grid_id.?), client.right, client.bottom, x, y)) {
                                input.sendMouseMove(app, input.resolveSurfaceTarget(app, &ext_win.surf.tbs, grid_id.?, false, x, y), wParam);
                            }
                        }
                    }
                }
            }
        },

        c.WM_DROPFILES => {
            // A drop on the cmdline is always a path insertion, whatever mode
            // the editor reports; a buffer window takes the main window's rule.
            const hDrop: c.HDROP = @ptrFromInt(@as(usize, wParam));
            defer c.DragFinish(hDrop);
            if (app_mod.getApp(hwnd)) |app| {
                const is_cmdline = if (findExternalWindowByHwnd(app, hwnd)) |hit| hit.grid_id == app_mod.CMDLINE_GRID_ID else false;
                window_mod.handleDroppedFiles(app, hDrop, is_cmdline);
            }
            return 0;
        },

        c.WM_MOUSELEAVE => {
            if (app_mod.getApp(hwnd)) |app| {
                const hit = findExternalWindowByHwnd(app, hwnd);
                const grid_id: ?i64 = if (hit) |h| h.grid_id else null;
                const ext_window: ?*app_mod.ExternalWindow = if (hit) |h| h.win else null;

                if (ext_window) |ext_win| {
                    setMsgHover(app, ext_win, grid_id.?, false);
                    if (ext_win.copy_button_hover) {
                        ext_win.copy_button_hover = false;
                        _ = c.InvalidateRect(hwnd, null, c.FALSE);
                    }
                    if (ext_win.msg_chrome.pointer(false, false)) {
                        _ = c.InvalidateRect(hwnd, null, c.FALSE);
                    }
                    scrollbar.leave(app, scrollbar.externalBars(app, ext_win, grid_id.?));
                    if (captionlessGrid(app, grid_id.?)) updateCaptionPointer(hwnd, app, ext_win, null);
                }
            }
        },

        // A revealed drag bar is caption: over it the pointer sends the
        // non-client messages, and leaving the window from it only the
        // non-client leave.
        c.WM_NCMOUSEMOVE, c.WM_NCMOUSELEAVE => {
            if (app_mod.getApp(hwnd)) |app| {
                if (findExternalWindowByHwnd(app, hwnd)) |h| {
                    if (captionlessGrid(app, h.grid_id)) updateCaptionPointer(hwnd, app, h.win, if (msg == c.WM_NCMOUSEMOVE) .nonclient else null);
                }
            }
            return c.DefWindowProcW(hwnd, msg, wParam, lParam);
        },

        c.WM_NCCALCSIZE => {
            if (wParam != 0) {
                if (app_mod.getApp(hwnd)) |app| {
                    if (captionlessFrame(app, @bitCast(c.GetWindowLongW(hwnd, c.GWL_STYLE)))) return captionlessCalcSize(hwnd, msg, wParam, lParam);
                }
            }
            return c.DefWindowProcW(hwnd, msg, wParam, lParam);
        },

        app_mod.WM_APP_PAINT_RETRY_FALLBACK => {
            if (app_mod.getApp(hwnd)) |app| {
                const cookie = externalWakeCookie(hwnd);
                if (cookie == 0 or cookie != @as(usize, @bitCast(lParam))) return 0;
                if (app.device_lost_recovering) {
                    // Recovery will invalidate every successfully rebuilt
                    // surface. Keep this generation armed until that paint
                    // succeeds instead of touching recovery-held state here.
                    return 0;
                }
                var should_invalidate = false;
                app.mu.lockUncancelable(core.clock.io());
                if (findExternalWindowByHwndLocked(app, hwnd)) |hit| {
                    if (hit.win.window_wake_cookie == @as(usize, @bitCast(lParam))) {
                        should_invalidate = hit.win.surf.paint_retry.timerFired(@intCast(wParam));
                        if (should_invalidate) hit.win.surf.paint_retry_deadline_ms = 0;
                    }
                }
                app.mu.unlock(core.clock.io());
                if (should_invalidate) _ = c.InvalidateRect(hwnd, null, 0);
            }
            return 0;
        },

        app_mod.WM_APP_SIZE_REPLAY_FALLBACK => {
            const cookie = externalWakeCookie(hwnd);
            if (cookie != 0 and cookie == @as(usize, @bitCast(lParam))) {
                _ = c.SendMessageW(hwnd, c.WM_SIZE, 0, 0);
            }
            return 0;
        },

        c.WM_TIMER => {
            if (app_mod.getApp(hwnd)) |app| {
                // See WM_DPICHANGED's identical guard above.
                const timer_id = wParam;
                if (timer_id == app_mod.TIMER_EXTERNAL_SIZE_REPLAY) {
                    if (app.device_lost_recovering) {
                        scheduleExternalSizeReplay(hwnd, app);
                    } else {
                        _ = c.KillTimer(hwnd, app_mod.TIMER_EXTERNAL_SIZE_REPLAY);
                        _ = c.SendMessageW(hwnd, c.WM_SIZE, 0, 0);
                    }
                    return 0;
                }
                if (app.device_lost_recovering) {
                    // A copy retried after recovery would land seconds after
                    // the click; drop it (the next click starts over).
                    if (timer_id == app_mod.TIMER_COPY_BUTTON_RETRY) _ = c.KillTimer(hwnd, app_mod.TIMER_COPY_BUTTON_RETRY);
                    return 0;
                }

                const hit = findExternalWindowByHwnd(app, hwnd);
                const grid_id: ?i64 = if (hit) |h| h.grid_id else null;
                const ext_window: ?*app_mod.ExternalWindow = if (hit) |h| h.win else null;

                if (ext_window) |ext_win| {
                    if (timer_id == app_mod.TIMER_EXTERNAL_UNCLOAK) {
                        uncloakAfterPresent(ext_win);
                        return 0;
                    }
                    if (timer_id == app_mod.TIMER_DRAG_BAR_REVEAL) {
                        onCaptionDragBarTimer(hwnd, app, ext_win);
                        return 0;
                    }
                    if (scrollbar.onTimer(app, scrollbar.externalBars(app, ext_win, grid_id.?), timer_id)) {
                        return 0;
                    } else if (timer_id == app_mod.TIMER_COPY_BUTTON_REVERT) {
                        _ = c.KillTimer(hwnd, app_mod.TIMER_COPY_BUTTON_REVERT);
                        if (ext_win.copy_button_copied) {
                            ext_win.copy_button_copied = false;
                            _ = c.InvalidateRect(hwnd, null, c.FALSE);
                        }
                        return 0;
                    } else if (timer_id == app_mod.TIMER_COPY_BUTTON_RETRY) {
                        _ = c.KillTimer(hwnd, app_mod.TIMER_COPY_BUTTON_RETRY);
                        if (ext_win.copy_attempts_left > 0) runCopyAttempt(hwnd, app, ext_win, grid_id.?);
                        return 0;
                    }
                }
            }
        },

        // --- IME message handling for external windows ---
        c.WM_IME_STARTCOMPOSITION, c.WM_IME_ENDCOMPOSITION, c.WM_IME_CHAR => {
            // The redraw hides the cursor during composition and shows it after.
            if (input.imeEdgeMessage(app_mod.getApp(hwnd), hwnd, msg, wParam, true)) |r| return r;
        },

        c.WM_IME_COMPOSITION => {
            if (applog.isEnabled()) applog.appLog("[IME][ext] WM_IME_COMPOSITION lParam=0x{x}\n", .{@as(u32, @intCast(lParam & 0xFFFFFFFF))});
            if (app_mod.getApp(hwnd)) |app| {
                if (input.handleImeComposition(app, hwnd, lParam) == .alloc_failed) return c.DefWindowProcW(hwnd, msg, wParam, lParam);
            }
            // Let DefWindowProc handle for default IME processing
            return c.DefWindowProcW(hwnd, msg, wParam, lParam);
        },


        c.WM_SETFOCUS => {
            // Post message to update IME position asynchronously
            // This avoids deadlock when WM_SETFOCUS is triggered while app.mu is held
            // (e.g., during closeExternalWindowOnUIThread destroying a window)
            _ = c.PostMessageW(hwnd, app_mod.WM_APP_UPDATE_IME_POSITION, 0, 0);
        },

        app_mod.WM_APP_UPDATE_IME_POSITION => {
            if (app_mod.getApp(hwnd)) |app| {
                input.positionImeCandidateWindow(hwnd, app);
            }
        },

        // Enable drag-to-move for cmdline window (entire window acts as title bar)
        c.WM_NCHITTEST => {
            if (app_mod.getApp(hwnd)) |app| {
                if (captionlessFrame(app, @bitCast(c.GetWindowLongW(hwnd, c.GWL_STYLE)))) return captionlessHitTest(hwnd, app, msg, wParam, lParam);
                app.mu.lockUncancelable(core.clock.io());
                const is_cmdline_window = if (app.external_windows.get(app_mod.CMDLINE_GRID_ID)) |cw|
                    cw.hwnd == hwnd
                else
                    false;
                app.mu.unlock(core.clock.io());

                if (is_cmdline_window) {
                    // HTCAPTION over the whole window would make every mouse
                    // message arrive as its WM_NC* variant, so the copy button
                    // would receive neither hover (WM_MOUSEMOVE) nor clicks
                    // (WM_LBUTTON*) and a press on it would start a window
                    // drag. Carve the button out as client area.
                    // lParam is in SCREEN coordinates for WM_NCHITTEST, and
                    // the coordinates are signed (multi-monitor).
                    const lp: usize = @bitCast(lParam);
                    var pt: c.POINT = .{
                        .x = @as(i16, @bitCast(@as(u16, @truncate(lp)))),
                        .y = @as(i16, @bitCast(@as(u16, @truncate(lp >> 16)))),
                    };
                    if (c.ScreenToClient(hwnd, &pt) != 0 and
                        hitTestCopyButton(hwnd, app, app_mod.CMDLINE_GRID_ID, pt.x, pt.y))
                    {
                        return c.HTCLIENT;
                    }
                    // Return HTCAPTION to make the rest of the window draggable
                    return c.HTCAPTION;
                }
            }
            // For other windows, use default behavior
            return c.DefWindowProcW(hwnd, msg, wParam, lParam);
        },

        // Sent only while the user moves a window (the move loop the msg_show
        // press starts), never for SetWindowPos: the first one pins msg_show,
        // so a re-layout during the drag cannot pull it back, and a press that
        // moves nothing never pins it.
        c.WM_MOVING => {
            if (app_mod.getApp(hwnd)) |app| {
                if (findExternalWindowByHwnd(app, hwnd)) |h| {
                    if (h.grid_id == app_mod.MESSAGE_GRID_ID) h.win.msg_chrome.dragEnded(true);
                }
            }
            return c.DefWindowProcW(hwnd, msg, wParam, lParam);
        },

        // Save cmdline window position when moved
        c.WM_MOVE => {
            if (app_mod.getApp(hwnd)) |app| {
                // Boxes anchored to this window follow it (msg_pos window/grid).
                app_mod.scheduleFloatReposition(app);
                app.mu.lockUncancelable(core.clock.io());
                defer app.mu.unlock(core.clock.io());

                // Check if this is the cmdline window
                if (app.external_windows.get(app_mod.CMDLINE_GRID_ID)) |cw| {
                    // Only a user's drag: the geometry update re-centres a
                    // growing cmdline under suppress_resize_callback, and
                    // saving that reopened the next one off to the left.
                    if (cw.hwnd == hwnd and !cw.suppress_resize_callback) {
                        // Get new window position
                        var rect: c.RECT = undefined;
                        if (c.GetWindowRect(hwnd, &rect) != 0) {
                            app.cmdline_saved_x = rect.left;
                            app.cmdline_saved_y = rect.top;
                            if (applog.isEnabled()) applog.appLog("[win] cmdline position saved: ({d},{d})\n", .{ rect.left, rect.top });
                        }
                    }
                }
            }
            return 0;
        },

        else => {},
    }
    return c.DefWindowProcW(hwnd, msg, wParam, lParam);
}

/// Set the clear color for an external window from cached highlight group bg colors.
/// Uses values pre-resolved in updateExternalWindowColors (UI thread, safe context).
/// Does NOT call core APIs that acquire grid_mu — safe for WM_PAINT context.
/// A normal window clears with the default background whether or not it was
/// born a float: under blur the core drops a surface root's default-background
/// runs while it hosts a layer, and the clear is what shows under them. A
/// float-origin window used to clear with NormalFloat, which painted its
/// Normal cells (`winhighlight=NormalFloat:Normal`) in the wrong colour; its
/// NormalFloat cells arrive as explicit quads anyway. Same rule as macOS.
fn setExternalWindowClearColor(g: *d3d11.Renderer, app: *App, kind: ExternalSurfaceKind) void {
    app.mu.lockUncancelable(core.clock.io());
    const cached_bg: u32 = switch (kind) {
        .normal => 0xFFFFFFFF,
        .cmdline, .msg_show, .msg_history => app.cached_msg_area_bg,
        .popupmenu => app.cached_pmenu_bg,
    };
    const fallback_bg = app.colorscheme_bg;
    app.mu.unlock(core.clock.io());

    const bg_rgb = if (cached_bg != 0xFFFFFFFF) cached_bg else fallback_bg;
    if (bg_rgb != 0xFFFFFFFF) {
        g.setDefaultBgColor(bg_rgb);
    }
}

pub fn finishExternalWindowPaint(app: *App, grid_id: i64) void {
    app.mu.lockUncancelable(core.clock.io());
    var should_post_close = false;
    if (app.external_windows.get(grid_id)) |ew| {
        if (ew.paint_ref_count > 0) {
            ew.paint_ref_count -= 1;
            if (applog.isEnabled()) applog.appLog("[win] finishExternalWindowPaint: paint_ref_count-- -> {d}\n", .{ew.paint_ref_count});
        }
        // If paint finished and close was pending, schedule the close via PostMessage.
        // We must NOT call closeExternalWindowOnUIThread directly here because
        // this function is called from defer in paintExternalWindow, and EndPaint
        // hasn't been called yet. DestroyWindow before EndPaint causes undefined behavior.
        if (ew.paint_ref_count == 0 and ew.is_pending_close) {
            if (applog.isEnabled()) applog.appLog("[win] finishExternalWindowPaint: scheduling deferred close for grid_id={d}\n", .{grid_id});
            should_post_close = true;
            app.external_close_drain_needed = true;
        }
    }
    app.mu.unlock(core.clock.io());

    // Post the close message after unlocking, so it's processed after WM_PAINT completes
    if (should_post_close) {
        if (app.hwnd) |hwnd| {
            const post_result = c.PostMessageW(hwnd, app_mod.WM_APP_CLOSE_EXTERNAL_WINDOW, @bitCast(grid_id), 0);
            if (post_result == 0) {
                // PostMessageW failed. This can happen if the message queue is full or
                // the window is being destroyed. We cannot call closeExternalWindowOnUIThread
                // directly here because that would destroy the window before EndPaint completes.
                // is_pending_close plus external_close_drain_needed are
                // durable; the next message-loop service pass drains it even
                // if the main window is hidden and never paints.
                _ = c.InvalidateRect(hwnd, null, c.FALSE);
                if (applog.isEnabled()) applog.appLog("[win] finishExternalWindowPaint: PostMessageW failed for grid_id={d}, waking main close drain\n", .{grid_id});
            }
        } else {
            // Main window is gone (shutdown scenario). We cannot PostMessage, and calling
            // closeExternalWindowOnUIThread directly would destroy the window before EndPaint.
            // Leave is_pending_close=true; the window will be cleaned up at process exit.
            if (applog.isEnabled()) applog.appLog("[win] finishExternalWindowPaint: main hwnd is null, deferring close for grid_id={d} to shutdown\n", .{grid_id});
        }
    }
}

fn scheduleExternalSizeReplay(hwnd: c.HWND, app: *App) void {
    const cookie = externalWakeCookie(hwnd);
    if (cookie == 0) return;

    if (c.SetTimer(hwnd, app_mod.TIMER_EXTERNAL_SIZE_REPLAY, app_mod.DEVICE_LOST_RETRY_INTERVAL_MS, null) != 0) return;
    if (!window_mod.scheduleReliableWindowMessage(
        hwnd,
        app_mod.WM_APP_SIZE_REPLAY_FALLBACK,
        0,
        @bitCast(cookie),
        app_mod.DEVICE_LOST_RETRY_INTERVAL_MS,
    )) {
        if (c.PostMessageW(hwnd, app_mod.WM_APP_SIZE_REPLAY_FALLBACK, 0, @bitCast(cookie)) == 0) {
            const wake_state = externalWakeState(hwnd);
            _ = c.SetWindowLongPtrW(hwnd, window_mod.WINDOW_WAKE_STATE_OFFSET, @bitCast(wake_state | 1));
            app.external_size_replay_needed = true;
            if (app.hwnd) |main_hwnd| _ = c.InvalidateRect(main_hwnd, null, c.FALSE);
        }
    }
}

pub fn serviceDeferredSizeReplays(app: *App) void {
    if (!app.external_size_replay_needed or app.device_lost_recovering) return;
    app.external_size_replay_needed = false;
    while (true) {
        var replay_hwnd: ?c.HWND = null;
        app.mu.lockUncancelable(core.clock.io());
        var it = app.external_windows.valueIterator();
        while (it.next()) |ext_win_ptr| {
            const hwnd = ext_win_ptr.*.hwnd;
            const wake_state = externalWakeState(hwnd);
            if ((wake_state & 1) != 0) {
                _ = c.SetWindowLongPtrW(hwnd, window_mod.WINDOW_WAKE_STATE_OFFSET, @bitCast(wake_state & ~@as(usize, 1)));
                replay_hwnd = hwnd;
                break;
            }
        }
        app.mu.unlock(core.clock.io());
        const target = replay_hwnd orelse break;
        _ = c.SendMessageW(target, c.WM_SIZE, 0, 0);
    }
}

/// An external window's renderer, at creation and at device-loss rebuild. It
/// shares the App device, so until that is published there is none, and
/// it loads the main window's custom post-process shaders so overlays get the
/// same effect through their own back_tex.
pub fn newExternalRenderer(app: *App, hwnd: c.HWND, grid_id: i64) ?d3d11.Renderer {
    const device = app.d3d_device orelse return null;
    const device_ctx = app.d3d_ctx orelse return null;
    // One composition device serves every HWND on this D3D device; a window
    // only needs its own target and visual on it.
    const shared_dcomp = if (app.renderer) |*main_r|
        (if (main_r.device == device) main_r.dcomp_device else null)
    else
        null;
    var renderer = d3d11.Renderer.initWithDevice(
        app.alloc,
        hwnd,
        app.config.window.opacity,
        app.config.window.blur,
        device,
        device_ctx,
        false,
        shared_dcomp,
    ) catch |e| {
        if (applog.isEnabled()) applog.appLog("[win] d3d11.Renderer.initWithDevice failed for external window: {any}\n", .{e});
        return null;
    };
    // The main renderer already compiled the chains on this device and
    // installed the active one (named or [shaders]); take that. Compiling
    // again kept a cmdline that opens on every `:` blank for the whole
    // compile. Only a renderer on another device, or none yet, compiles its
    // own: the [shaders] chain with the range the main renderer declared,
    // then the core's chains and its active selection.
    const adopted = if (app.renderer) |*main_r| renderer.adoptShadersFrom(main_r) else false;
    if (!adopted) {
        renderer.loadCustomShaderPipelines(&app.config, app.corep, false);
        _ = renderer.syncShaderChainsFromCore(app.corep, &app.config, null);
    }
    // The core stamps an external window under its own grid id.
    renderer.cell_age = &app.cell_age;
    renderer.cell_age_grid = grid_id;
    renderer.cell_text = &app.cell_text;
    if (app.corep) |corep| {
        if (core.zonvie_core_get_glow_enabled(corep)) _ = renderer.prepareBloomShaders();
    }
    return renderer;
}

fn requeueExternalFullPaint(app: *App, grid_id: i64, hwnd: c.HWND) void {
    var device_lost = false;
    var main_hwnd: ?c.HWND = null;
    app.mu.lockUncancelable(core.clock.io());
    const ext_win = app.external_windows.get(grid_id);
    // The retry timer, or device recovery, is what wakes the failing
    // window -- as it is for the main window.
    if (ext_win) |ew| {
        ew.back_tex_valid = false;
        device_lost = ew.renderer.device_lost;
        main_hwnd = app.hwnd;
    }
    app.mu.unlock(core.clock.io());
    const ew = ext_win orelse return;
    window_mod.failSurfacePaintAndWake(app, &ew.surf, hwnd, ew.window_wake_cookie, device_lost, main_hwnd, &app.external_paint_retry_deadline_ms);
}

/// Abandon a paint that has taken its reference but not yet installed the
/// `finishExternalWindowPaint` defer. `app.mu` is still held at that point and
/// the reference has to be released under it, which the deferred release
/// cannot do (it takes `app.mu` itself). Nothing else the deferred release
/// does applies here: a close cannot have become pending while this thread
/// held `app.mu`. Unlocks `app.mu`.
fn abandonExternalPaintBeforeDeferLocked(app: *App, ext_win: *app_mod.ExternalWindow, grid_id: i64, hwnd: c.HWND) void {
    ext_win.paint_ref_count -= 1;
    app.mu.unlock(core.clock.io());
    requeueExternalFullPaint(app, grid_id, hwnd);
}

/// Update cached border/icon colors for external windows (cmdline, popupmenu).
/// Must be called from UI thread (not from core callbacks) to avoid deadlock.
/// Colors are derived from core highlights: Search (border) and Comment (icon).
pub fn updateExternalWindowColors(app: *App) void {
    var border_r: f32 = 1.0;
    var border_g: f32 = 1.0;
    var border_b: f32 = 0.0;
    var icon_r: f32 = 0.5;
    var icon_g: f32 = 0.5;
    var icon_b: f32 = 0.5;

    // Resolve highlight group bg colors for external window clear color cache.
    // Read during WM_PAINT (setExternalWindowClearColor) where grid_mu is unsafe.
    var msg_area_bg: u32 = 0xFFFFFFFF;
    var pmenu_bg: u32 = 0xFFFFFFFF;

    // Every highlight group in one grid_mu acquisition instead of a lock
    // round-trip per group.
    if (app.corep) |corep| {
        const names = [_]?[*:0]const u8{ "Search", "Comment", "MsgArea", "Pmenu" };
        var fg: [names.len]u32 = undefined;
        var bg: [names.len]u32 = undefined;
        var found: [names.len]i32 = undefined;
        _ = app_mod.zonvie_core_get_hl_by_names_batch(corep, &names, &fg, &bg, &found, names.len);

        if (found[0] != 0) {
            border_r = @as(f32, @floatFromInt((bg[0] >> 16) & 0xFF)) / 255.0;
            border_g = @as(f32, @floatFromInt((bg[0] >> 8) & 0xFF)) / 255.0;
            border_b = @as(f32, @floatFromInt(bg[0] & 0xFF)) / 255.0;
        }
        if (found[1] != 0) {
            icon_r = @as(f32, @floatFromInt((fg[1] >> 16) & 0xFF)) / 255.0;
            icon_g = @as(f32, @floatFromInt((fg[1] >> 8) & 0xFF)) / 255.0;
            icon_b = @as(f32, @floatFromInt(fg[1] & 0xFF)) / 255.0;
        }
        if (found[2] != 0) msg_area_bg = bg[2];
        if (found[3] != 0) pmenu_bg = bg[3];
    }

    app.mu.lockUncancelable(core.clock.io());
    app.cmdline_border_color = .{ border_r, border_g, border_b };
    app.cmdline_icon_color = .{ icon_r, icon_g, icon_b };
    app.cached_msg_area_bg = msg_area_bg;
    app.cached_pmenu_bg = pmenu_bg;
    app.mu.unlock(core.clock.io());
}

/// Re-applies `titlebar_style` caption colours to every regular external
/// window. UI thread only: the HWNDs collected under `app.mu` stay valid
/// because only this thread destroys them, and DWM is called unlocked since
/// it may repaint the frame synchronously through our window procedure.
pub fn applyCaptionColorsToAll(app: *App) void {
    var hwnds: std.ArrayList(c.HWND) = .empty;
    defer hwnds.deinit(app.alloc);
    app.mu.lockUncancelable(core.clock.io());
    // Reserved up front so the collection cannot drop windows halfway.
    hwnds.ensureTotalCapacity(app.alloc, app.external_windows.count()) catch {
        app.mu.unlock(core.clock.io());
        if (applog.isEnabled()) applog.appLog("[win] caption colours: allocation failed, external windows not updated\n", .{});
        return;
    };
    var it = app.external_windows.iterator();
    while (it.next()) |entry| {
        if (classifyExternalSurface(entry.key_ptr.*) != .normal) continue;
        hwnds.appendAssumeCapacity(entry.value_ptr.*.hwnd);
    }
    app.mu.unlock(core.clock.io());
    for (hwnds.items) |hwnd| window_mod.applyCaptionColors(hwnd, app, caption_reveal.externalLayout(app));
}

/// Paint an external window (simpler rendering path than main window)
pub const ShaderCursorForward = struct {
    verts: []const app_mod.Vertex,
    /// Where the grid's cells start inside a decorated surface (the
    /// cmdline's past its icon strip and padding).
    content_origin: DecoratedContentOrigin,
    /// A cursor on a grid this surface draws as a LAYER is in that layer's
    /// pixels, and the layer sits at its own origin inside the surface.
    layer_origin: [2]i32,
    /// The cursor grid's own cell when it has a font; 0 = the surface's.
    cell_px: [2]u32 = .{ 0, 0 },
};

/// Put this external renderer's custom shaders in the main window's shader
/// universe: its screen size, this window's offset in it, its time origin and
/// its cursor uniforms. Without it each window got its own compressed shader
/// space (a star field squeezed into the cmdline bar) and saw no cursor.
/// Called from paint, which also forwards a cursor this surface draws into
/// the main renderer first, and from the shader animation tick, which
/// presents without a paint and used to keep the offset and cursor of the
/// window's last paint.
pub fn syncExternalShaderFrame(app: *App, hwnd: c.HWND, g_sh: *d3d11.Renderer, cursor: ?ShaderCursorForward) void {
    if (g_sh.custom_shader_pipelines.items.len == 0 and g_sh.window_chain_count == 0) return;
    var screen_w: u32 = g_sh.width;
    var screen_h: u32 = g_sh.height;
    var off_x: f32 = 0;
    var off_y: f32 = 0;
    if (app.hwnd) |main_hwnd| {
        if (app.renderer) |*main_r| {
            if (main_r.width != 0 and main_r.height != 0) {
                screen_w = main_r.width;
                screen_h = main_r.height;
            }
        }
        // Client origins on both sides: GetWindowRect includes the frame and
        // title bar of a WS_OVERLAPPEDWINDOW, which pushed the offset into
        // the decoration strip. Shader pixels live in client coords.
        var main_client_origin: c.POINT = .{ .x = 0, .y = 0 };
        var ext_client_origin: c.POINT = .{ .x = 0, .y = 0 };
        if (c.IsIconic(main_hwnd) != 0) {
            // A minimized main window sits near (-32000,-32000): keep the
            // offset of its last visible frame instead of jumping the
            // universe, and the forwarded cursor, there and back.
            off_x = g_sh.shader_window_offset_x;
            off_y = g_sh.shader_window_offset_y;
        } else if (c.ClientToScreen(main_hwnd, &main_client_origin) != 0 and c.ClientToScreen(hwnd, &ext_client_origin) != 0) {
            off_x = @floatFromInt(ext_client_origin.x - main_client_origin.x);
            off_y = @floatFromInt(ext_client_origin.y - main_client_origin.y);
        }
        // Either window moved. When the main renderer still holds the cursor
        // this window forwarded, move it with the window rather than let the
        // next forward rotate it into a trail from the old spot.
        const dx = off_x - g_sh.shader_window_offset_x;
        const dy = off_y - g_sh.shader_window_offset_y;
        if (dx != 0 or dy != 0) {
            if (g_sh.shader_cursor_forwarded) |fwd| {
                if (app.renderer) |*mr| {
                    if (std.mem.eql(f32, &fwd, &mr.shader_cursor_current)) mr.reanchorCursorShader(dx, dy);
                }
                g_sh.shader_cursor_forwarded = .{ fwd[0] + dx, fwd[1] + dy, fwd[2], fwd[3] };
            }
        }
        if (cursor) |cur| if (cur.verts.len != 0) {
            if (app.renderer) |*main_r2| {
                // The cursor's own box, from the core's cursor_rect as the
                // main driver takes it: a bar or underline stays one.
                // Ghostty's cursor shaders treat iCurrentCursor.y as the
                // BOTTOM edge of the cursor rect.
                if (core.cursor_rect.bounds(
                    core.Vertex,
                    cur.verts,
                    off_x + cur.content_origin.x + @as(f32, @floatFromInt(cur.layer_origin[0])),
                    off_y + cur.content_origin.y + @as(f32, @floatFromInt(cur.layer_origin[1])),
                )) |cb| {
                    const rect: [4]f32 = .{ cb.left, cb.bottom, cb.width(), cb.height() };
                    main_r2.setCursorShaderState(rect, cur.verts[0].color);
                    main_r2.shader_cursor_cell_px = cur.cell_px;
                    g_sh.shader_cursor_forwarded = rect;
                }
            }
        };
        if (app.renderer) |*main_r3| {
            // Mirror cursor uniforms + iTime origin from main, or
            // iTime - iTimeCursorChange is nonsense in this renderer.
            if (main_r3.custom_shader_start_qpc != 0) {
                g_sh.custom_shader_start_qpc = main_r3.custom_shader_start_qpc;
            }
            g_sh.shader_cursor_current = main_r3.shader_cursor_current;
            g_sh.shader_cursor_previous = main_r3.shader_cursor_previous;
            g_sh.shader_cursor_current_color = main_r3.shader_cursor_current_color;
            g_sh.shader_cursor_previous_color = main_r3.shader_cursor_previous_color;
            g_sh.shader_cursor_change_time = main_r3.shader_cursor_change_time;
            g_sh.shader_cursor_cell_px = main_r3.shader_cursor_cell_px;
        }
    }
    g_sh.shader_screen_w = screen_w;
    g_sh.shader_screen_h = screen_h;
    g_sh.shader_window_offset_x = off_x;
    g_sh.shader_window_offset_y = off_y;
    // iCellAge cell (0,0) is where the grid's cells start, past a decorated
    // surface's icon strip and padding.
    const content = decoratedContentOriginPx(app, classifyExternalSurface(g_sh.cell_age_grid));
    g_sh.shader_grid_origin = .{ off_x + content.x, off_y + content.y };
    g_sh.cursor_blink_on = app.cursor_blink.visible;
    g_sh.shader_core = app.corep;
}

pub fn paintExternalWindow(hwnd: c.HWND, app: *App) void {
    if (applog.isEnabled()) applog.appLog("[win] paintExternalWindow start hwnd={*}\n", .{hwnd});
    var ps: c.PAINTSTRUCT = undefined;
    _ = c.BeginPaint(hwnd, &ps);
    defer _ = c.EndPaint(hwnd, &ps);

    // While minimized, GetClientRect returns the iconic size, and the deferred
    // resize below derives `size_mismatch` from exactly that — so the swapchain
    // and back_tex would be rebuilt at icon size and their contents discarded,
    // leaving the next restore to present an empty surface. A normal external
    // window is WS_OVERLAPPEDWINDOW and carries a minimize box, and it is
    // invalidated from onFlushEnd and finishActiveOperation regardless of
    // iconic state. The main window has always returned here; BeginPaint above
    // has already consumed the paint region, so Windows stops re-issuing it.
    // The SIZE_MINIMIZED guard in WM_SIZE protects the grid resize; this one
    // protects the surface.
    if (c.IsIconic(hwnd) != 0) return;

    const glow = app_mod.glowPaintSettings(app);
    const glow_radius_scale = glow.radius_scale;

    app.mu.lockUncancelable(core.clock.io());

    // Find the external window for this hwnd (also get grid_id)
    var ext_win_ptr: ?*app_mod.ExternalWindow = null;
    var found_grid_id: i64 = 0;
    if (findExternalWindowByHwndLocked(app, hwnd)) |hit| {
        ext_win_ptr = hit.win;
        found_grid_id = hit.grid_id;
    }

    const ext_win = ext_win_ptr orelse {
        app.mu.unlock(core.clock.io());
        if (applog.isEnabled()) applog.appLog("[win] paintExternalWindow: no external window for hwnd={*}\n", .{hwnd});
        return;
    };

    const grid_id = found_grid_id;
    const surface_kind = classifyExternalSurface(grid_id);

    if (applog.isEnabled()) applog.appLog(
        "[win] paintExternalWindow found ext_win grid_id={d} kind={s}\n",
        .{ grid_id, @tagName(surface_kind) },
    );

    // Skip painting if window is pending close (renderer may be freed soon)
    if (ext_win.is_pending_close) {
        app.mu.unlock(core.clock.io());
        if (applog.isEnabled()) applog.appLog("[win] paintExternalWindow: is_pending_close=true, skipping\n", .{});
        return;
    }

    if (!applyPendingExternalVerticesLocked(app, grid_id, ext_win)) {
        app.mu.unlock(core.clock.io());
        requeueExternalFullPaint(app, grid_id, hwnd);
        if (applog.isEnabled()) applog.appLog("[win] paintExternalWindow: pending vertex transaction still OOM, retrying\n", .{});
        return;
    }

    // Cover the committed-set and atlas-generation snapshots as well as the
    // draw. A reset that commits in the gap between those snapshots and a
    // late admission check would pair old vertex UVs with the new atlas.
    if (!app.beginAtlasPaintOrRequestFull(&ext_win.surf.tbs)) {
        app.mu.unlock(core.clock.io());
        return;
    }
    defer app.endAtlasPaint();

    // Increment paint reference count to prevent ext_win from being freed during paint.
    // DXGI operations (resize, present) can pump Win32 messages, which could trigger close.
    // This ensures ext_win remains valid until paint completes.
    ext_win.paint_ref_count += 1;
    if (applog.isEnabled()) applog.appLog("[win] paintExternalWindow: paint_ref_count++ -> {d}\n", .{ext_win.paint_ref_count});

    // TBS: acquire committed set for painting (lock-free vertex reads).
    const tbs_snapshot = ext_win.surf.tbs.acquireForPaint(app.alloc);
    defer if (app_mod.releasePaintSnapshot(
        &ext_win.surf.tbs,
        tbs_snapshot,
        &ext_win.surf.paint_retry,
        app.atlas_reset_active.load(.seq_cst),
    )) {
        _ = c.InvalidateRect(hwnd, null, 0);
    };
    const tbs_committed = &ext_win.surf.tbs.sets[tbs_snapshot.committed_index];
    const tbs_cursor = &ext_win.surf.tbs.main_cursor_sets[tbs_snapshot.cursor_index];
    // For the blink timer, on every kind, before any early-out: a toggle
    // must not invalidate a surface whose pixels it cannot change.
    ext_win.surf.has_committed_cursor = tbs_cursor.verts.items.len > 0;
    // Shared font/cell/linespace metrics are protected by app.mu. Pair the
    // snapshot with the generation stored alongside the committed row
    // vertices so an old vertex set is never drawn using new scissor/row
    // geometry.
    const shared_metrics_gen_snapshot = app.shared_metrics_gen;
    const row_h_px_snapshot = app.rowHeightPx();
    // This surface's counterpart of the main driver's row_layout_gen: a
    // layout landing mid-paint refuses the present.
    const layout_rows_snapshot = ext_win.surf.surface.rows;
    const layout_cols_snapshot = ext_win.surf.surface.cols;

    // Get renderer and atlas
    const g: *d3d11.Renderer = &ext_win.renderer;
    var atlas_ptr: ?*dwrite_d2d.Renderer = null;
    if (app.atlas) |*a| atlas_ptr = a;

    // iCellSize, which also sizes this window's cell-age grid; the core
    // stamps it under this window's grid id, in that grid's own cells.
    const age_cell = framingCellPxLocked(app, g.cell_age_grid);
    g.cell_w_px = age_cell.cell_w;
    g.cell_h_px = age_cell.cell_h;
    // A cursor on this surface is forwarded into the main renderer's shader
    // cursor state (see syncExternalShaderFrame).
    syncExternalShaderFrame(app, hwnd, g, .{
        .verts = tbs_cursor.verts.items,
        .content_origin = decoratedContentOriginPx(app, surface_kind),
        .layer_origin = render_pipeline_helpers.layerOriginPx(
            app_mod.SurfaceLayer,
            tbs_snapshot.layers.slice(),
            tbs_snapshot.cursor_layer_grid_id,
            grid_id,
        ),
        .cell_px = blk: {
            const cell = app_mod.layerCellPx(tbs_snapshot.layers.slice(), tbs_snapshot.cursor_layer_grid_id, 0, 0);
            break :blk .{ @intCast(cell[0]), @intCast(cell[1]) };
        },
    });
    // Only the chain reads iLayers; a shader-less frame does no selection.
    if (g.custom_shader_pipelines.items.len != 0)
        app_mod.fillShaderLayers(g, tbs_snapshot.layers.slice(), g.shader_grid_origin, app.cell_w_px, app.rowHeightPx());

    // Determine rendering mode from TBS committed set.
    const tbs_row_mode = tbs_committed.row_mode;
    const is_row_mode_normal = tbs_row_mode and surface_kind == .normal;

    // Snapshot vertex data. Normal surfaces draw the TBS committed set in
    // place; decorated surfaces draw it flattened.
    var vert_count: usize = 0;
    if (surface_kind != .normal) {
        if (!app_mod.snapshotSetRows(
            app.alloc,
            &ext_win.paint_scratch,
            &ext_win.paint_row_ranges,
            tbs_committed,
            &ext_win.surf.tbs.pool,
        )) {
            abandonExternalPaintBeforeDeferLocked(app, ext_win, grid_id, hwnd);
            if (applog.isEnabled()) applog.appLog("[win] paintExternalWindow: failed to grow scratch buffer\n", .{});
            return;
        }
        // Append cursor vertices so decorated surfaces (cmdline) can render the
        // cursor, on the cursor overlay's blink rule.
        const cursor_items = render_pipeline_helpers.cursorVertsForFrame(
            app_mod.Vertex,
            tbs_cursor.verts.items,
            app.cursor_blink.visible and !g.shaderDrawsCursorNow(),
        );
        if (cursor_items.len > 0) {
            ext_win.paint_scratch.ensureUnusedCapacity(app.alloc, cursor_items.len) catch {
                abandonExternalPaintBeforeDeferLocked(app, ext_win, grid_id, hwnd);
                return;
            };
            ext_win.paint_scratch.appendSliceAssumeCapacity(cursor_items);
        }
        vert_count = ext_win.paint_scratch.items.len;
    }

    const cursor_blink_visible = app.cursor_blink.visible and !g.shaderDrawsCursorNow();

    // Dirty state snapshot from TBS (row-mode normal windows only).
    const dirty_row_keys = &ext_win.surf.paint.dirty_row_keys;
    dirty_row_keys.clearRetainingCapacity();
    var dirty_snapshot_ok = true;
    if (is_row_mode_normal) {
        dirty_snapshot_ok = ext_win.surf.tbs.snapshotDirtyRowKeys(app.alloc, dirty_row_keys);
    }
    if (!dirty_snapshot_ok) {
        abandonExternalPaintBeforeDeferLocked(app, ext_win, grid_id, hwnd);
        return;
    }
    var ext_paint_full = tbs_snapshot.paint_full or ext_win.surf.surface.paint_full;
    ext_win.surf.surface.paint_full = false;
    // A device-lost recovery swaps in a fresh renderer and flags paint_full.
    if (ext_paint_full) ext_win.back_tex_valid = false;
    // No previous frame to keep: only a full repaint can present.
    if (!ext_win.back_tex_valid) ext_paint_full = true;

    // Check if renderer resize is needed (deferred from onVerticesRow to avoid deadlock)
    const needs_resize = ext_win.needs_renderer_resize;
    if (needs_resize) {
        ext_win.needs_renderer_resize = false;
    }

    // Get cmdline firstc for icon rendering
    const cmdline_firstc = app.cmdline_firstc;

    // Copy scrollbar_alpha for later use (scrollbar rendering in normal external windows)
    // This avoids use-after-free if the window is closed while we're painting
    const scrollbar_alphas = ext_win.surf.barAlphas();

    const current_atlas_reset_generation: u64 = if (atlas_ptr) |a| app_mod.atlasPaintGeneration(a, false).generation else 0;

    // Scroll state is now bundled in tbs_snap (atomically consistent with committed set).

    // Before the unlock: the cell inputs must come from the flush whose
    // rows this paint pinned.
    g.snapshotCellInputs();

    app.mu.unlock(core.clock.io());

    // Ensure paint_ref_count is decremented when we exit (handles all return paths)
    defer finishExternalWindowPaint(app, grid_id);

    // Vertices generated against metrics this paint no longer has are
    // refused before any are drawn: every kind of window draws the committed
    // TBS set. The main driver refuses the same way.
    if (tbs_committed.metrics_gen != shared_metrics_gen_snapshot) {
        requeueExternalFullPaint(app, grid_id, hwnd);
        return;
    }

    // Use the per-window scratch buffer (safe: each window has its own)
    const verts = ext_win.paint_scratch.items;

    {
        g.lockContext();
        defer g.unlockContext();
        // The blur reads the radius from the renderer. Set once for every
        // kind of paint: only the row pass used to, so a decorated or flat
        // surface kept whatever radius an earlier paint left.
        g.glow_radius_scale = glow_radius_scale;

        // Perform deferred renderer resize (outside app.mu lock to avoid deadlock)
        // WARNING: D3D/DXGI operations can pump Win32 messages internally.
        // This means WM_APP_CLOSE_EXTERNAL_WINDOW could be processed during resize,
        // freeing ext_win and invalidating our `g` pointer. We must re-validate after resize.
        //
        // Also catches a client-area size mismatch (e.g. WM_SIZE from user
        // drag-resize) that was not captured by needs_renderer_resize.
        const resized = app_mod.resizeSurfaceIfNeeded(g, needs_resize) catch |e| {
            if (applog.isEnabled()) applog.appLog("[win] paintExternalWindow deferred resize failed: {any}\n", .{e});
            requeueExternalFullPaint(app, grid_id, hwnd);
            return;
        };
        if (resized) {
            // back_tex was recreated — force full repaint so all rows are redrawn.
            ext_paint_full = true;
            ext_win.back_tex_valid = false;

            // After resize, DXGI may have pumped messages. Check if ext_win was closed.
            app.mu.lockUncancelable(core.clock.io());
            const still_valid = app.external_windows.contains(grid_id);
            app.mu.unlock(core.clock.io());
            if (!still_valid) {
                if (applog.isEnabled()) applog.appLog("[win] paintExternalWindow: ext_win was closed during resize, aborting\n", .{});
                return;
            }
        }

        if (applog.isEnabled()) applog.appLog("[win] paintExternalWindow drawing vert_count={d}\n", .{vert_count});

        // The shared atlas texture (the main renderer's), brought up to
        // date and borrowed. Refused -- a failed upload, or a renderer still
        // on a device recovery has replaced -- it is not drawn against.
        var ext_atlas_uploaded = false;
        if (atlas_ptr) |a| {
            const sync = app_mod.syncSharedAtlas(app, a, g, current_atlas_reset_generation, &ext_win.surf.atlas_seen_upload_seq);
            if (!sync.ok) {
                if (applog.isEnabled()) applog.appLog("[win] paintExternalWindow: shared atlas sync failed\n", .{});
                requeueExternalFullPaint(app, grid_id, hwnd);
                return;
            }
            ext_atlas_uploaded = sync.uploaded;
        }

        // Set clear color from cached highlight group bg colors (no grid_mu acquisition).
        setExternalWindowClearColor(g, app, surface_kind);

        if (surface_kind != .normal) {
            // Decorated surfaces never consume row VBs. Release buffers left
            // by an earlier normal row-mode incarnation of this window.
            ext_win.surf.dropRowVBs(app);

            const drawn = drawDecoratedExternalSurface(surface_kind, g, app, grid_id, verts, vert_count, cmdline_firstc, &ext_win.decorated_scratch, glow) catch |e| {
                if (applog.isEnabled()) applog.appLog("[win] paintExternalWindow decorated draw failed: {any}\n", .{e});
                requeueExternalFullPaint(app, grid_id, hwnd);
                return;
            };
            if (!drawn) {
                if (applog.isEnabled()) applog.appLog("[win] paintExternalWindow: skipping present for zero-dimension grid_id={d}\n", .{grid_id});
                ext_win.surf.completePaintRetry();
                return;
            }
            // The same gate the row drivers answer. A decorated draw clears
            // and repaints the whole surface and keeps no damage list, so
            // it is a forced-full frame with no rects: the gate presents it
            // to every swapchain buffer.
            var decorated_metrics_ok = true;
            {
                app.mu.lockUncancelable(core.clock.io());
                defer app.mu.unlock(core.clock.io());
                decorated_metrics_ok = app.shared_metrics_gen == shared_metrics_gen_snapshot;
            }
            const decorated_gate = render_pipeline_helpers.presentGate(
                render_pipeline_helpers.decoratedPresentGateInputs(
                    decorated_metrics_ok,
                    g.custom_shader_pipelines.items.len != 0,
                ),
            );
            if (decorated_gate.verdict == .refuse) {
                requeueExternalFullPaint(app, grid_id, hwnd);
                return;
            }
            std.debug.assert(decorated_gate.verdict == .present and decorated_gate.full);
            if (applog.isEnabled()) applog.appLog("[win] paintExternalWindow draw succeeded, presenting\n", .{});
            g.presentFromBack(&.{}, decorated_gate.full) catch |e| {
                if (applog.isEnabled()) applog.appLog("[win] paintExternalWindow present failed: {any}\n", .{e});
                requeueExternalFullPaint(app, grid_id, hwnd);
                return;
            };
            if (g.device_lost) {
                requeueExternalFullPaint(app, grid_id, hwnd);
                return;
            }
            if (applog.isEnabled()) applog.appLog("[win] paintExternalWindow present succeeded\n", .{});
            uncloakAfterPresent(ext_win);
            if (applog.isEnabled()) applog.appLog("[trace] event=frame_done surface={d}\n", .{grid_id});
            ext_win.surf.completePaintRetry();
            return;
        }

        const present_facts = drawNormalExternalSurface(
            g,
            app,
            ext_win,
            tbs_committed,
            tbs_cursor,
            grid_id,
            cursor_blink_visible,
            scrollbar_alphas,
            dirty_row_keys.items,
            ext_paint_full,
            glow,
            tbs_snapshot,
            row_h_px_snapshot,
        ) catch |e| {
            if (applog.isEnabled()) applog.appLog("[win] paintExternalWindow normal draw failed: {any}\n", .{e});
            if (e == error.RowVBPhysicalBudgetExceeded) {
                ext_win.back_tex_valid = false;
                app_mod.failRowVbBudget(app, &ext_win.surf.tbs, tbs_snapshot.layers.slice());
                return;
            }
            requeueExternalFullPaint(app, grid_id, hwnd);
            return;
        };

        var metrics_still_current = true;
        var layout_still_current = true;
        {
            app.mu.lockUncancelable(core.clock.io());
            defer app.mu.unlock(core.clock.io());
            if (is_row_mode_normal) metrics_still_current = app.shared_metrics_gen == shared_metrics_gen_snapshot;
            layout_still_current = ext_win.surf.surface.rows == layout_rows_snapshot and
                ext_win.surf.surface.cols == layout_cols_snapshot;
        }

        // Asked for, not failed: this frame still presents what it drew, as
        // the main driver's does.
        if (render_pipeline_helpers.atlasUploadOwesFullPaint(ext_atlas_uploaded, ext_win.paint_drew_content_rows)) {
            if (applog.isEnabled()) applog.appLog("[win] paintExternalWindow: atlas uploaded with no root row drawn, repainting\n", .{});
            app_mod.requestSurfaceFullPaint(app, &ext_win.surf);
            _ = c.InvalidateRect(hwnd, null, 0);
        }
        // The main driver's gate, with no seed; an incomplete frame was
        // refused above, by the draw's error.
        const present_gate = render_pipeline_helpers.presentGate(render_pipeline_helpers.externalPresentGateInputs(
            layout_still_current,
            metrics_still_current,
            ext_win.back_tex_valid,
            present_facts.force_full_rows,
            present_facts.present_rects_overflowed,
            present_facts.custom_shader,
            ext_win.surf.paint.present_rects.items.len,
        ));
        // A smooth scroll still moving needs the next frame; the vblank-paced
        // present keeps this loop at the display rate.
        if (ext_win.surf.paint.easeMoving()) _ = c.InvalidateRect(hwnd, null, 0);
        if (present_gate.verdict == .refuse) {
            requeueExternalFullPaint(app, grid_id, hwnd);
            return;
        }
        if (present_gate.verdict == .skip) {
            if (applog.isEnabled()) applog.appLog("[win] paintExternalWindow: no retained-back damage, skipping present\n", .{});
            ext_win.surf.completePaintRetry();
            return;
        }

        g.presentFromBack(ext_win.surf.paint.present_rects.items, present_gate.full) catch |e| {
            if (applog.isEnabled()) applog.appLog("[win] paintExternalWindow partial present failed: {any}\n", .{e});
            requeueExternalFullPaint(app, grid_id, hwnd);
            return;
        };
        if (g.device_lost) {
            requeueExternalFullPaint(app, grid_id, hwnd);
            return;
        }
        // What a test waits on instead of sleeping for a frame.
        if (applog.isEnabled()) applog.appLog("[trace] event=frame_done surface={d}\n", .{grid_id});
        ext_win.back_tex_valid = present_gate.back_tex_valid;
        ext_win.surf.completePaintRetry();
    }
}

// --- ext_windows layout operation callbacks ---

const WindowInfo = struct {
    grid_id: i64,
    win_id: i64,
    rect: c.RECT,
    hwnd: c.HWND,
};

const MAX_WIN_INFOS = 32;

/// Collect layout info for all visible windows. Caller must hold app.mu.
/// `include_main`: all ext_windows operations pass true. Parameter retained for future use.
/// Entries are OS windows keyed by surface id: the main window is 1 whatever
/// grids it holds, an external window its own root grid. The main window used
/// to be grid 2, which is only its grid until that window is externalized --
/// then two entries shared the id. Same keys as macOS `allWindowLayoutInfos`.
/// Called from the core thread; GetWindowRect/SetWindowPos are thread-safe Win32 APIs,
/// and app.mu serializes access against concurrent window operations.
fn collectWindowInfos(app: *App, include_main: bool) struct { infos: [MAX_WIN_INFOS]WindowInfo, count: usize } {
    var result: [MAX_WIN_INFOS]WindowInfo = undefined;
    var count: usize = 0;

    // Main window (surface 1)
    if (include_main) {
        if (app.hwnd) |main_hwnd| {
            var rect: c.RECT = std.mem.zeroes(c.RECT);
            _ = c.GetWindowRect(main_hwnd, &rect);
            // Do NOT call zonvie_core_get_win_id here — this function may run
            // during redraw callbacks where grid_mu is already held, and
            // zonvie_core_get_win_id would re-acquire grid_mu causing deadlock.
            // Callers that need win_id must resolve it separately.
            const main_win_id: i64 = 0;
            result[count] = .{ .grid_id = 1, .win_id = main_win_id, .rect = rect, .hwnd = main_hwnd };
            count += 1;
        }
    }

    // External windows (skip special, pending-close, and hidden windows)
    var it = app.external_windows.iterator();
    while (it.next()) |entry| {
        if (count >= MAX_WIN_INFOS) {
            if (applog.isEnabled()) applog.appLog("[win] collectWindowInfos: MAX_WIN_INFOS ({d}) reached, some windows omitted\n", .{MAX_WIN_INFOS});
            break;
        }
        const grid_id = entry.key_ptr.*;
        if (grid_id < 0) continue; // Skip special windows (cmdline, popupmenu, etc.)
        const ext = entry.value_ptr.*;
        if (ext.is_pending_close) continue;
        // Skip hidden and minimized windows. IsWindowVisible is still true for
        // an iconic one, whose rect is the off-screen minimized position; macOS
        // leaves those out through `isVisible`.
        if (c.IsWindowVisible(ext.hwnd) == 0 or c.IsIconic(ext.hwnd) != 0) continue;
        var rect: c.RECT = std.mem.zeroes(c.RECT);
        _ = c.GetWindowRect(ext.hwnd, &rect);
        result[count] = .{ .grid_id = grid_id, .win_id = ext.win_id, .rect = rect, .hwnd = ext.hwnd };
        count += 1;
    }

    return .{ .infos = result, .count = count };
}

/// The surface id of the OS window showing `grid_id`: the external window
/// that is the grid or hosts it, otherwise the main window (1). The window
/// ops were handed raw grid ids, so a split of the main window other than
/// grid 2, or a float an external window hosts, found no window to start
/// from. Caller must hold app.mu.
fn showingSurfaceIdLocked(app: *App, grid_id: i64) i64 {
    const shown = callbacks.externalWindowShowingGridLocked(app, grid_id) orelse return 1;
    return shown.root_grid_id;
}

/// Calculate popupmenu Y position, preferring below the anchor cell and
/// flipping above when the popup would run past the bottom of the window the
/// anchor is in — the core's rule (zonvie_core_popupmenu_top), shared with
/// macOS. It used to flip only at the monitor work area, so near the bottom
/// of a window that was not at the bottom of the screen the popup hung below
/// the window here and flipped up on macOS.
/// Popupmenu X: the anchor column (the Windows popupmenu draws at its client
/// origin, so no text inset), shifted left to stay inside the work area of the
/// monitor holding the reference window -- the core's rule, shared with macOS.
fn popupmenuPositionX(anchor_left: c_int, popup_w: c_int, ref_hwnd: c.HWND) c_int {
    const work = app_mod.monitorWorkArea(ref_hwnd);
    return app_mod.zonvie_core_popupmenu_left(anchor_left, popup_w, 0, work.left, work.right);
}

fn popupmenuPositionY(anchor_top: c_int, cell_h: c_int, popup_h: c_int, ref_hwnd: c.HWND) c_int {
    // The reference window's client bottom, in screen coordinates.
    var ref_bottom: c_int = std.math.maxInt(c_int);
    var client: c.RECT = undefined;
    if (c.GetClientRect(ref_hwnd, &client) != 0) {
        var pt: c.POINT = .{ .x = 0, .y = client.bottom };
        if (c.ClientToScreen(ref_hwnd, &pt) != 0) ref_bottom = pt.y;
    }
    // The usable screen top for the monitor holding the reference window.
    const screen_top = app_mod.monitorWorkArea(ref_hwnd).top;
    return app_mod.zonvie_core_popupmenu_top(anchor_top, cell_h, popup_h, ref_bottom, screen_top);
}

const win_layout = core.win_layout;

/// Rows closer than this in centre height are one row in reading order: the
/// band macOS uses (20pt), scaled.
fn layoutRowBandPx(app: *App) f64 {
    return @floatFromInt(app.scalePx(20));
}

/// `infos` as frames for the core's window-layout plan, each id its index.
/// Win32 rects are already top-left, y down.
fn layoutFrames(infos: []const WindowInfo, out: *[MAX_WIN_INFOS]win_layout.Frame) []win_layout.Frame {
    for (infos, 0..) |info, i| {
        out[i] = .{
            .id = @intCast(i),
            .x = @floatFromInt(info.rect.left),
            .y = @floatFromInt(info.rect.top),
            .w = @floatFromInt(info.rect.right - info.rect.left),
            .h = @floatFromInt(info.rect.bottom - info.rect.top),
        };
    }
    return out[0..infos.len];
}

fn infoIndex(infos: []const WindowInfo, surface_id: i64) ?usize {
    for (infos, 0..) |info, i| if (info.grid_id == surface_id) return i;
    return null;
}

fn roundPx(v: f64) c_int {
    return @intFromFloat(@round(v));
}

fn frameMoved(rect: c.RECT, frame: win_layout.Frame) bool {
    return rect.left != roundPx(frame.x) or rect.top != roundPx(frame.y) or
        rect.right - rect.left != roundPx(frame.w) or rect.bottom - rect.top != roundPx(frame.h);
}

/// Queue every window the plan moved or resized, after any ops a previous call
/// queued whose WM_APP_DEFERRED_WIN_POS the UI thread has not drained -- a reset
/// count would drop them. Returns how many were appended: 0 when nothing
/// changed, or when they would not all fit (none is queued then, so no window
/// moves without the one it swaps with). Caller holds app.mu and posts
/// WM_APP_DEFERRED_WIN_POS after unlocking: SetWindowPos on a window another
/// thread owns sends WM_SIZE to the UI thread, which takes grid_mu, and these
/// callbacks run with grid_mu held.
fn queuePlannedFrames(app: *App, infos: []const WindowInfo, frames: []const win_layout.Frame) usize {
    const base = app.deferred_win_ops_count;
    var changed: usize = 0;
    for (infos, frames) |info, frame| {
        if (frameMoved(info.rect, frame)) changed += 1;
    }
    if (changed == 0) return 0;
    if (base > App.MAX_DEFERRED_WIN_OPS or changed > App.MAX_DEFERRED_WIN_OPS - base) {
        if (applog.isEnabled()) applog.appLog("[win] window layout: deferred_win_ops full, dropping\n", .{});
        return 0;
    }
    var i = base;
    for (infos, frames) |info, frame| {
        if (!frameMoved(info.rect, frame)) continue;
        app.deferred_win_ops[i] = .{
            .hwnd = info.hwnd,
            .x = roundPx(frame.x),
            .y = roundPx(frame.y),
            .w = roundPx(frame.w),
            .h = roundPx(frame.h),
            .flags = c.SWP_NOZORDER | c.SWP_NOACTIVATE,
        };
        i += 1;
    }
    app.deferred_win_ops_count = i;
    return changed;
}

/// Plan `op` over every visible window with the core's window-layout rule and
/// queue what moved. `source_grid` names the window the event came from, by
/// grid; it is mapped to the OS window showing that grid. Shared by every
/// window-layout callback, which each carried its own copy of the geometry.
fn planAndQueueWindowLayout(app: *App, op: win_layout.Op, arg: i32, count: i32, source_grid: ?i64, name: []const u8) void {
    if (applog.isEnabled()) applog.appLog("[win] {s}: arg={d} count={d}\n", .{ name, arg, count });
    app.mu.lockUncancelable(core.clock.io());
    const coll = collectWindowInfos(app, true);
    const hwnd = app.hwnd;
    const infos = coll.infos[0..coll.count];
    var frame_buf: [MAX_WIN_INFOS]win_layout.Frame = undefined;
    const frames = layoutFrames(infos, &frame_buf);
    const source_index: ?usize = if (source_grid) |g| infoIndex(infos, showingSurfaceIdLocked(app, g)) else 0;
    var queued: usize = 0;
    if (source_index) |si| {
        if (win_layout.plan(op, arg, count, @intCast(si), layoutRowBandPx(app), frames)) {
            queued = queuePlannedFrames(app, infos, frames);
        }
    }
    app.mu.unlock(core.clock.io());
    if (queued == 0) return;

    const posted = if (hwnd) |h| c.PostMessageW(h, app_mod.WM_APP_DEFERRED_WIN_POS, 0, 0) != 0 else false;
    if (!posted) {
        if (applog.isEnabled()) applog.appLog("[win] {s}: PostMessageW failed\n", .{name});
        // Remove only what this call appended. If a drain already consumed
        // it, there is nothing to remove.
        app.mu.lockUncancelable(core.clock.io());
        if (app.deferred_win_ops_count >= queued) app.deferred_win_ops_count -= queued;
        app.mu.unlock(core.clock.io());
    }
}

pub fn onWinMove(ctx: ?*anyopaque, grid_id: i64, win: i64, flags: i32) callconv(.c) void {
    _ = win;
    const app: *App = @ptrCast(@alignCast(ctx.?));
    planAndQueueWindowLayout(app, .move, flags, 1, grid_id, "on_win_move");
}

pub fn onWinExchange(ctx: ?*anyopaque, grid_id: i64, win: i64, count: i32) callconv(.c) void {
    _ = win;
    const app: *App = @ptrCast(@alignCast(ctx.?));
    planAndQueueWindowLayout(app, .exchange, 0, count, grid_id, "on_win_exchange");
}

pub fn onWinRotate(ctx: ?*anyopaque, grid_id: i64, win: i64, direction: i32, count: i32) callconv(.c) void {
    _ = grid_id;
    _ = win;
    const app: *App = @ptrCast(@alignCast(ctx.?));
    planAndQueueWindowLayout(app, .rotate, direction, count, null, "on_win_rotate");
}

/// Make all windows equal size (including main window), top-left corners kept.
pub fn onWinResizeEqual(ctx: ?*anyopaque) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    planAndQueueWindowLayout(app, .resize_equal, 0, 0, null, "on_win_resize_equal");
}

pub fn onWinMoveCursor(ctx: ?*anyopaque, direction: i32, count: i32) callconv(.c) i64 {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (applog.isEnabled()) applog.appLog("[win] on_win_move_cursor: direction={d} count={d}\n", .{ direction, count });

    app.mu.lockUncancelable(core.clock.io());
    const corep = app.corep;
    app.mu.unlock(core.clock.io());
    const cp = corep orelse return 0;

    // Outside app.mu: these take grid_mu, which the core takes before app.mu.
    // The cursor's grid is the core's; app.last_cursor_grid also records
    // special windows the cursor never enters.
    const cursor_grid = app_mod.zonvie_core_get_cursor_position(cp, null, null);
    var grids: [64]app_mod.GridInfo = undefined;
    const grid_count = app_mod.zonvie_core_get_visible_grids(cp, &grids, grids.len);
    const main_target_grid = render_pipeline_helpers.mainMoveTargetGrid(app_mod.GridInfo, grids[0..grid_count]);

    app.mu.lockUncancelable(core.clock.io());
    const current_id = showingSurfaceIdLocked(app, cursor_grid);
    const coll = collectWindowInfos(app, true);
    app.mu.unlock(core.clock.io());

    const infos = coll.infos[0..coll.count];
    var frame_buf: [MAX_WIN_INFOS]win_layout.Frame = undefined;
    const frames = layoutFrames(infos, &frame_buf);
    const current_index = infoIndex(infos, current_id) orelse return 0;
    const target_index = win_layout.findInDirection(frames, @intCast(current_index), @enumFromInt(direction), count) orelse return 0;
    const target = infos[target_index];
    // collectWindowInfos leaves the main window's win_id 0: it may run with
    // grid_mu held. Resolved here, where it is not.
    const win_id = if (target.grid_id == 1) app_mod.zonvie_core_get_win_id(cp, main_target_grid) else target.win_id;
    if (applog.isEnabled()) applog.appLog("[win] on_win_move_cursor: -> win_id={d}\n", .{win_id});
    return win_id;
}
