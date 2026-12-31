const std = @import("std");
const core = @import("zonvie_core");
const app_mod = @import("../app.zig");
const App = app_mod.App;
const c = app_mod.c;
const applog = app_mod.applog;
const input = @import("../input.zig");
const helpers = @import("../render_pipeline_helpers.zig");
const sidebar_caption = @import("sidebar_caption.zig");
const external_windows = @import("external_windows.zig");

pub const Axis = helpers.ScrollbarAxis;
pub const ScrollbarHit = helpers.ScrollbarHit;

pub const ViewportRead = enum { fresh, cached, none };

/// Non-blocking viewport query with cache fallback (mirrors macOS's
/// getViewportNonBlocking / ZonvieCore.swift's cachedViewports). Every
/// scrollbar call site here used to block on the core's grid lock every
/// WM_PAINT/flush/mouse-move; this lets the UI thread never wait on the
/// core thread's handleRedraw. Fills out_vp and returns .fresh on tryLock
/// success, .cached when the lock was busy and a previously cached value
/// (at most one flush stale) was served, .none when there is no viewport
/// info available at all (grid genuinely has none, and no prior cached
/// value exists for it). Callers that were triggered by a one-shot message
/// must treat .cached as "the triggering change may not be visible yet"
/// and schedule a retry rather than dropping the update.
fn getViewportNonBlocking(app: *App, grid_id: i64, out_vp: *app_mod.ViewportInfo) ViewportRead {
    const corep = app.corep orelse return .none;
    const result = app_mod.zonvie_core_try_get_viewport(corep, grid_id, out_vp);
    if (result == 1) {
        app.viewport_cache.put(app.alloc, grid_id, out_vp.*) catch {};
        return .fresh;
    }
    if (result == 0) {
        // Grid genuinely has no viewport info -- drop any stale cache entry.
        _ = app.viewport_cache.remove(grid_id);
        return .none;
    }
    // result == -1: core's grid lock was busy -- serve the cached value.
    if (app.viewport_cache.get(grid_id)) |cached| {
        out_vp.* = cached;
        return .cached;
    }
    return .none;
}

/// What a bar shows of its grid: the three numbers the core's rules for the
/// bar's axis take (app_mod.ScrollbarState), and how fresh they are.
const View = struct {
    read: ViewportRead,
    nums: [3]i64 = .{ 0, 0, 0 },
};

/// The view `sf`'s bar shows of `grid_id`, without waiting on the core.
///
/// The vertical bar's is the grid's viewport (getViewportNonBlocking); .none
/// means the grid has none, and the bar has no track.
///
/// The horizontal bar's is the grid's sideways view. A grid without one
/// scrolls nothing sideways: that is a fresh answer of all zeros (not
/// scrollable), so the bar keeps its track. While the grid lock is busy the
/// last view read for the same grid is served as .cached (zeros if there is
/// none), and the caller retries as for the vertical bar.
fn readView(app: *App, sf: Surface, grid_id: i64) View {
    switch (sf.axis) {
        .vertical => {
            var vp: app_mod.ViewportInfo = undefined;
            const read = getViewportNonBlocking(app, grid_id, &vp);
            if (read == .none) return .{ .read = .none };
            return .{ .read = read, .nums = .{ vp.topline, vp.botline, vp.line_count } };
        },
        .horizontal => {
            const corep = app.corep orelse return .{ .read = .none };
            const st = sf.state;
            var info: app_mod.HorizontalViewInfo = undefined;
            const result = app_mod.zonvie_core_try_get_horizontal_view(corep, grid_id, &info);
            if (result == 1) {
                st.held_view = .{ info.leftcol, info.text_cols, info.content_cols };
                st.held_view_grid = grid_id;
                return .{ .read = .fresh, .nums = st.held_view };
            }
            if (result == 0) {
                st.held_view_grid = 0;
                return .{ .read = .fresh };
            }
            return .{ .read = .cached, .nums = if (st.held_view_grid == grid_id) st.held_view else .{ 0, 0, 0 } };
        },
    }
}

/// The core's knob rule for a view of `axis` (zonvie_core_scrollbar_metrics,
/// zonvie_core_hscrollbar_metrics).
fn viewMetrics(axis: Axis, nums: [3]i64) app_mod.zonvie_scrollbar_metrics {
    var metrics: app_mod.zonvie_scrollbar_metrics = undefined;
    switch (axis) {
        .vertical => app_mod.zonvie_core_scrollbar_metrics(nums[0], nums[1], nums[2], &metrics),
        .horizontal => app_mod.zonvie_core_hscrollbar_metrics(nums[0], nums[1], nums[2], &metrics),
    }
    return metrics;
}

test "viewMetrics: each axis reads its own rule" {
    // 100 lines, 25 shown from the top.
    const v = viewMetrics(.vertical, .{ 0, 25, 100 });
    try std.testing.expect(v.is_scrollable != 0);
    try std.testing.expectEqual(@as(f64, 0.25), v.knob_proportion);
    // 80 text columns of a 200 column line, from column 120: the right end.
    const h = viewMetrics(.horizontal, .{ 120, 80, 200 });
    try std.testing.expect(h.is_scrollable != 0);
    try std.testing.expectEqual(@as(f64, 1.0), h.scroll_position);
    // A grid with no sideways view: nothing scrolls.
    try std.testing.expect(viewMetrics(.horizontal, .{ 0, 0, 0 }).is_scrollable == 0);
    // The longest line fits and the view is at column 0.
    try std.testing.expect(viewMetrics(.horizontal, .{ 0, 80, 40 }).is_scrollable == 0);
}

/// One bar of one surface: the window it is drawn in, its state, the root
/// grid whose knob it shows, and the chrome around its lane. The vertical and
/// the horizontal bar, on the main window and on every external window, all
/// go through the same functions below with their own Surface.
pub const Surface = struct {
    hwnd: c.HWND,
    state: *app_mod.ScrollbarState,
    root_grid: i64,
    dpi_scale: f32,
    axis: Axis = .vertical,
    /// Horizontal bar: space left of the track (a left sidebar, an editor
    /// card's margin and padding).
    left_inset_px: f32 = 0,
    /// Vertical bar: space above the track (a titlebar tabline, an editor
    /// card's margin and padding).
    top_offset_px: f32,
    /// Space right of the track: a right sidebar or an editor card's margin,
    /// and for the horizontal bar a "column" vertical bar's strip.
    right_inset_px: f32 = 0,
    /// Space below the track: an editor card's margin, and for the vertical
    /// bar the horizontal bar's strip.
    bottom_inset_px: i32 = 0,
    /// Horizontal bar: the width right of its track that is its strip's all
    /// the same, the corner under a "column" vertical bar's strip.
    corner_px: f32 = 0,
    /// External windows inset the knob 1px inside its track and the main
    /// window does not; the two look different, and making them agree is a
    /// visual decision, not a side effect of sharing code.
    knob_inset_px: f32,

    fn lane(self: Surface) helpers.ScrollbarLanePx {
        return .{
            .left = self.left_inset_px,
            .top = self.top_offset_px,
            .right = self.right_inset_px,
            .bottom = @floatFromInt(self.bottom_inset_px),
        };
    }

    fn chrome(self: Surface) helpers.ScrollbarChromePx {
        return app_mod.scrollbarChromePx(self.dpi_scale);
    }

    fn track(self: Surface, client_width: i32, client_height: i32) helpers.ScrollbarTrackPx {
        return helpers.scrollbarTrackPx(self.axis, client_width, client_height, self.lane(), self.chrome());
    }
};

/// A surface's bars: the vertical one, and the horizontal one when
/// [scrollbar] horizontal is on and the surface is a window's grid. Pointer
/// and timer events go to both through the functions below.
pub const Bars = struct {
    vertical: Surface,
    horizontal: ?Surface = null,

    fn each(self: Bars) [2]?Surface {
        return .{ self.vertical, self.horizontal };
    }

    fn of(self: Bars, axis: Axis) ?Surface {
        return if (axis == .vertical) self.vertical else self.horizontal;
    }
};

pub fn mainBars(hwnd: c.HWND, app: *App) Bars {
    return .{ .vertical = mainSurface(hwnd, app), .horizontal = mainHorizontalSurface(hwnd, app) };
}

fn mainSurface(hwnd: c.HWND, app: *App) Surface {
    // Only titlebar mode occupies vertical space above the terminal; sidebar
    // mode shifts content horizontally and must keep the track at the top.
    // A right sidebar is drawn over the client's right edge, so the track
    // sits left of it (the sidebar would otherwise take its input).
    const right_sidebar = app.ext_tabline_enabled and app.tabline_style == .sidebar and app.sidebar_position_right;
    const sidebar_right_px: f32 = if (right_sidebar) @floatFromInt(sidebar_caption.coveredPx(app)) else 0;
    // In an editor card the track runs inside the card, along its right
    // edge and level with the grid's top and bottom, clear of the rounded
    // corners. A "column" one's strip is where the right padding would be.
    // The grid's bottom is above the horizontal bar's strip.
    if (sidebar_caption.editorCard(app)) |card| {
        const grid = sidebar_caption.gridInsetsPx(app);
        return .{
            .hwnd = hwnd,
            .state = &app.surf.scrollbar,
            .root_grid = 1,
            .dpi_scale = app.dpi_scale,
            .top_offset_px = @floatFromInt(grid.top),
            .right_inset_px = @floatFromInt(card.right),
            .bottom_inset_px = grid.bottom,
            .knob_inset_px = 0,
        };
    }
    return .{
        .hwnd = hwnd,
        .state = &app.surf.scrollbar,
        .root_grid = 1,
        .dpi_scale = app.dpi_scale,
        .top_offset_px = @floatFromInt(input.surfaceOriginPx(app, true).y),
        .right_inset_px = sidebar_right_px,
        .bottom_inset_px = sidebar_caption.hstripPx(app),
        .knob_inset_px = 0,
    };
}

/// The main window's horizontal bar: under the grid and as wide as it, from
/// the grid's left edge to its right edge, which is left of a "column"
/// vertical bar's strip. In an editor card it stands inside the card, where
/// the bottom padding would be.
fn mainHorizontalSurface(hwnd: c.HWND, app: *App) ?Surface {
    if (!app.config.scrollbar.isHorizontal()) return null;
    const grid = sidebar_caption.gridInsetsPx(app);
    const column_px: f32 = @floatFromInt(sidebar_caption.columnPx(app));
    return .{
        .hwnd = hwnd,
        .state = &app.surf.hscrollbar,
        .root_grid = 1,
        .dpi_scale = app.dpi_scale,
        .axis = .horizontal,
        .left_inset_px = @floatFromInt(grid.left),
        .top_offset_px = 0,
        .right_inset_px = @as(f32, @floatFromInt(grid.right)) + column_px,
        .bottom_inset_px = if (sidebar_caption.editorCard(app)) |card| card.bottom else 0,
        .corner_px = column_px,
        .knob_inset_px = 0,
    };
}

pub fn externalBars(app: *const App, ext_win: *app_mod.ExternalWindow, grid_id: i64) Bars {
    return .{ .vertical = externalSurface(app, ext_win, grid_id), .horizontal = externalHorizontalSurface(app, ext_win, grid_id) };
}

/// dpi_scale is the window's own monitor DPI, which may differ from
/// app.dpi_scale on a mixed-DPI setup; no tabline sits above its content.
/// In an editor card the track sits as in the main window's card. It ends
/// above the horizontal bar's strip.
fn externalSurface(app: *const App, ext_win: *app_mod.ExternalWindow, grid_id: i64) Surface {
    const kind = external_windows.classifyExternalSurface(grid_id);
    const hstrip_px = external_windows.hstripPx(app, kind, ext_win.dpi_scale);
    if (external_windows.normalCardPx(app, kind)) |l| return .{
        .hwnd = ext_win.hwnd,
        .state = &ext_win.surf.scrollbar,
        .root_grid = grid_id,
        .dpi_scale = ext_win.dpi_scale,
        .top_offset_px = @floatFromInt(l.grid.top),
        .right_inset_px = @floatFromInt(l.card.right),
        .bottom_inset_px = l.grid.bottom + hstrip_px,
        .knob_inset_px = 0,
    };
    return .{
        .hwnd = ext_win.hwnd,
        .state = &ext_win.surf.scrollbar,
        .root_grid = grid_id,
        .dpi_scale = ext_win.dpi_scale,
        .top_offset_px = 0,
        .bottom_inset_px = hstrip_px,
        .knob_inset_px = 1,
    };
}

/// A normal external window's horizontal bar, placed as the main window's;
/// a decorated surface (cmdline, popupmenu, messages) has none.
fn externalHorizontalSurface(app: *const App, ext_win: *app_mod.ExternalWindow, grid_id: i64) ?Surface {
    const kind = external_windows.classifyExternalSurface(grid_id);
    if (external_windows.hstripPx(app, kind, ext_win.dpi_scale) == 0) return null;
    const column_px: f32 = if (app.config.scrollbar.isColumn()) app_mod.scrollbarReservedWidth(ext_win.dpi_scale) else 0;
    const card = external_windows.normalCardPx(app, kind);
    return .{
        .hwnd = ext_win.hwnd,
        .state = &ext_win.surf.hscrollbar,
        .root_grid = grid_id,
        .dpi_scale = ext_win.dpi_scale,
        .axis = .horizontal,
        .left_inset_px = if (card) |l| @floatFromInt(l.grid.left) else 0,
        .top_offset_px = 0,
        .right_inset_px = (if (card) |l| @as(f32, @floatFromInt(l.grid.right)) else 0) + column_px,
        .bottom_inset_px = if (card) |l| l.card.bottom else 0,
        .corner_px = column_px,
        .knob_inset_px = if (card != null) 0 else 1,
    };
}

/// Pixel damage covered by the track. This deliberately does not query the
/// core viewport: it is also needed once fade-out reaches zero, when only the
/// previously saved overlay must be restored.
fn trackRect(sf: Surface, client_width: i32, client_height: i32) ?c.RECT {
    return helpers.scrollbarTrackDamageRect(c.RECT, sf.track(client_width, client_height), client_width, client_height);
}

fn invalidateTrack(sf: Surface) void {
    var client: c.RECT = undefined;
    _ = c.GetClientRect(sf.hwnd, &client);
    if (trackRect(sf, client.right - client.left, client.bottom - client.top)) |rect| {
        _ = c.InvalidateRect(sf.hwnd, &rect, c.FALSE);
    } else {
        _ = c.InvalidateRect(sf.hwnd, null, c.FALSE);
    }
}

/// Track and knob of one bar for the view its grid shows now. The knob's
/// fractions are the core's (viewMetrics); the track and the minimum knob
/// length are this frontend's chrome (helpers.scrollbarGeometry).
fn geometry(app: *App, sf: Surface, client_width: i32, client_height: i32) app_mod.ScrollbarGeometry {
    const view = readView(app, sf, scrollbarGrid(app, sf));
    if (view.read == .none) return app_mod.ScrollbarGeometry.none;
    const metrics = viewMetrics(sf.axis, view.nums);
    return helpers.scrollbarGeometry(
        sf.axis,
        sf.track(client_width, client_height),
        metrics.is_scrollable != 0,
        metrics.knob_proportion,
        metrics.scroll_position,
        sf.chrome().min_knob_px,
    );
}

/// The track and knob quads at `alpha` (a paint passes the alpha it
/// snapshotted under its lock).
fn vertices(app: *App, sf: Surface, alpha: f32, client_width: i32, client_height: i32, out_verts: *[12]app_mod.Vertex) usize {
    if (!app.config.scrollbar.enabled) return 0;
    if (alpha <= 0.001) return 0;

    const geom = geometry(app, sf, client_width, client_height);
    if (!geom.is_scrollable and !app.config.scrollbar.isAlways()) return 0;

    return scrollbarVerticesFrom(
        geom,
        app.config.scrollbar.opacity,
        app.config.scrollbar.isAlways(),
        alpha,
        client_width,
        client_height,
        sf.knob_inset_px,
        out_verts,
    );
}

/// The grid this surface's scrollbar should show. The core answers it — the
/// cursor's grid when this surface composites it, the surface's own root
/// otherwise — because both frontends were asking for -1 on the main window
/// and following a scroll in a window they do not draw.
///
/// Keeps the grid it last answered while the core's grid lock is held (as
/// macOS does): the main root, grid 1, has no viewport of its own.
fn scrollbarGrid(app: *App, sf: Surface) i64 {
    const fallback = if (sf.state.last_grid != 0) sf.state.last_grid else sf.root_grid;
    const corep = app.corep orelse return fallback;
    var grid: i64 = sf.root_grid;
    if (app_mod.zonvie_core_try_scrollbar_grid(corep, sf.root_grid, &grid) == 0) return fallback;
    sf.state.last_grid = grid;
    return grid;
}

fn quad(out: *[6]app_mod.Vertex, rect_px: [4]f32, color: [4]f32, client_w: f32, client_h: f32) void {
    // Client px to NDC (-1..1), Y flipped.
    const l = (rect_px[0] / client_w) * 2.0 - 1.0;
    const t = 1.0 - (rect_px[1] / client_h) * 2.0;
    const r = (rect_px[2] / client_w) * 2.0 - 1.0;
    const b = 1.0 - (rect_px[3] / client_h) * 2.0;
    const corners = [6][2]f32{ .{ l, t }, .{ r, t }, .{ l, b }, .{ r, t }, .{ r, b }, .{ l, b } };
    for (out, corners) |*v, position| {
        v.* = .{ .position = position, .texCoord = .{ -1.0, 0 }, .color = color, .grid_id = 1, .deco_flags = 0, .deco_phase = 0 };
    }
}

/// Emit the track and knob quads for a scrollbar whose geometry is already
/// resolved. Returns 6 (the track alone) or 12.
///
/// `knob_inset_px` is a parameter, not a unified constant: external windows
/// inset the knob 1px inside its track and the main window does not, so the
/// two look different. Making them agree changes what the main window draws
/// and is a decision for the user, not a side effect of sharing code.
fn scrollbarVerticesFrom(
    geom: app_mod.ScrollbarGeometry,
    cfg_opacity: f32,
    is_always_mode: bool,
    scrollbar_alpha: f32,
    client_width: i32,
    client_height: i32,
    knob_inset_px: f32,
    out_verts: *[12]app_mod.Vertex,
) usize {
    const cw: f32 = @floatFromInt(client_width);
    const ch: f32 = @floatFromInt(client_height);

    const alpha = scrollbar_alpha * cfg_opacity;
    const track_alpha: f32 = if (is_always_mode) 1.0 else alpha * 0.5;
    const track_color = [4]f32{ 0.2, 0.2, 0.2, track_alpha };
    const knob_color = [4]f32{ 0.7, 0.7, 0.7, alpha };

    quad(out_verts[0..6], .{ geom.track_left, geom.track_top, geom.track_right, geom.track_bottom }, track_color, cw, ch);

    // Nothing to scroll ("always" mode keeps the bar): the track alone, no
    // knob, as a native scrollbar draws it.
    if (!geom.is_scrollable) return 6;

    quad(out_verts[6..12], geom.knobRectPx(knob_inset_px), knob_color, cw, ch);
    return 12;
}

test "scrollbarVerticesFrom: a track quad, and a knob quad only when something scrolls" {
    const chrome: helpers.ScrollbarChromePx = .{ .thickness_px = 12, .margin_px = 2, .min_knob_px = 20 };
    const track = helpers.scrollbarTrackPx(.horizontal, 800, 600, .{}, chrome);
    var verts: [12]app_mod.Vertex = undefined;

    // Always mode with nothing to scroll: the opaque track alone.
    const still = helpers.scrollbarGeometry(.horizontal, track, false, 1.0, 0.0, 20);
    try std.testing.expectEqual(@as(usize, 6), scrollbarVerticesFrom(still, 0.7, true, 1.0, 800, 600, 0, &verts));
    try std.testing.expectEqual(@as(f32, 1.0), verts[0].color[3]);
    // Track x 2 .. 798 of 800, y 586 .. 598 of 600, in NDC.
    try std.testing.expectApproxEqAbs(@as(f32, -0.995), verts[0].position[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 - 586.0 / 300.0), verts[0].position[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.995), verts[4].position[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 - 598.0 / 300.0), verts[4].position[1], 1e-6);

    // Scrollable: the knob over x 2 .. 201, inset 1 px across the track.
    const geom = helpers.scrollbarGeometry(.horizontal, track, true, 0.25, 0.0, 20);
    try std.testing.expectEqual(@as(usize, 12), scrollbarVerticesFrom(geom, 0.5, false, 1.0, 800, 600, 1, &verts));
    try std.testing.expectEqual(@as(f32, 0.25), verts[0].color[3]);
    try std.testing.expectEqual(@as(f32, 0.5), verts[6].color[3]);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0 / 400.0 - 1.0), verts[6].position[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 - 587.0 / 300.0), verts[6].position[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 201.0 / 400.0 - 1.0), verts[10].position[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 - 597.0 / 300.0), verts[10].position[1], 1e-6);
}

/// Draw the surface's bars over the clean pixels under them, saving those
/// first so the next fade step restores them instead of repainting rows.
/// Returns, by Axis, the rect each save captured (the present has to include
/// it), null for a bar that was not drawn.
pub fn drawOverlay(
    app: *App,
    g: *app_mod.d3d11.Renderer,
    bars: Bars,
    alphas: app_mod.ScrollbarAlphas,
    client_width: i32,
    client_height: i32,
    vb: *?*c.ID3D11Buffer,
    vb_bytes: *usize,
) ![2]?c.RECT {
    var captured: [2]?c.RECT = .{ null, null };
    if (!app.config.scrollbar.enabled or !alphas.any()) return captured;
    var verts: [24]app_mod.Vertex = undefined;
    var n: usize = 0;
    for (bars.each()) |maybe| {
        const sf = maybe orelse continue;
        const k = vertices(app, sf, alphas.of(sf.axis), client_width, client_height, verts[n..][0..12]);
        if (k == 0) continue;
        const rect = trackRect(sf, client_width, client_height) orelse continue;
        // Captured here, drawn after the loop: every bar's underlay is saved
        // before any bar is drawn.
        captured[@intFromEnum(sf.axis)] = (try g.captureScrollbarUnderlay(sf.axis, rect)) orelse continue;
        n += k;
    }
    if (n != 0) try app_mod.drawScrollbarOverlayOverUnderlay(g, vb, vb_bytes, verts[0..n]);
    return captured;
}

/// The part of the bar a press or a 'mousemoveevent' move at the point would
/// land on; .none while a hover/scroll bar is hidden.
fn hitTest(app: *App, sf: Surface, client_width: i32, client_height: i32, mouse_x: i32, mouse_y: i32) ScrollbarHit {
    if (!takesPointer(app, sf)) return .none;
    return helpers.scrollbarHit(geometry(app, sf, client_width, client_height), app.config.scrollbar.isAlways(), mouse_x, mouse_y);
}

fn takesPointer(app: *App, sf: Surface) bool {
    return app.config.scrollbar.enabled and app_mod.scrollbarTakesPointer(app.config.scrollbar.isAlways(), sf.state.alpha);
}

/// Whether the point is in the horizontal bar's strip, which names no cell
/// whether or not the bar is drawn (helpers.hscrollbarStripContains).
fn stripContains(bars: Bars, client_width: i32, client_height: i32, mouse_x: i32, mouse_y: i32) bool {
    const sf = bars.horizontal orelse return false;
    return helpers.hscrollbarStripContains(client_width, client_height, sf.lane(), sf.corner_px, sf.chrome(), mouse_x, mouse_y);
}

/// stripContains in the surface's current client area: a press of any button
/// there is not the editor's.
pub fn pointInStrip(bars: Bars, mouse_x: i32, mouse_y: i32) bool {
    if (bars.horizontal == null) return false;
    var client: c.RECT = undefined;
    _ = c.GetClientRect(bars.vertical.hwnd, &client);
    return stripContains(bars, client.right, client.bottom, mouse_x, mouse_y);
}

/// Whether the bars take a press or a 'mousemoveevent' move at the point
/// instead of the grid: a drawn bar's track, or anywhere in the horizontal
/// bar's strip.
pub fn takesPointerAt(app: *App, bars: Bars, client_width: i32, client_height: i32, mouse_x: i32, mouse_y: i32) bool {
    for (bars.each()) |maybe| {
        const sf = maybe orelse continue;
        if (hitTest(app, sf, client_width, client_height, mouse_x, mouse_y) != .none) return true;
    }
    return stripContains(bars, client_width, client_height, mouse_x, mouse_y);
}

/// Whether a client point is on the horizontal bar's track, drawn or not,
/// for WM_NCHITTEST: the window's bottom resize border must not take the
/// bar's presses there, as its right border leaves the vertical bar's strip
/// alone. The track's own bottom margin stays the border's. No core query.
pub fn pointOnHorizontalTrack(bars: Bars, mouse_x: i32, mouse_y: i32) bool {
    const sf = bars.horizontal orelse return false;
    var client: c.RECT = undefined;
    _ = c.GetClientRect(sf.hwnd, &client);
    const rect = trackRect(sf, client.right, client.bottom) orelse return false;
    return mouse_x >= rect.left and mouse_x < rect.right and mouse_y >= rect.top and mouse_y < rect.bottom;
}

const TimerKind = enum { autohide, fade, repeat, drag_flush };
const BarTimer = struct { axis: Axis, kind: TimerKind };

/// The id of a bar's timer on its window: both bars of a surface share the
/// window, so each has its own.
fn timerId(axis: Axis, kind: TimerKind) c.UINT_PTR {
    return switch (axis) {
        .vertical => switch (kind) {
            .autohide => app_mod.TIMER_SCROLLBAR_AUTOHIDE,
            .fade => app_mod.TIMER_SCROLLBAR_FADE,
            .repeat => app_mod.TIMER_SCROLLBAR_REPEAT,
            .drag_flush => app_mod.TIMER_SCROLLBAR_DRAG_FLUSH,
        },
        .horizontal => switch (kind) {
            .autohide => app_mod.TIMER_HSCROLLBAR_AUTOHIDE,
            .fade => app_mod.TIMER_HSCROLLBAR_FADE,
            .repeat => app_mod.TIMER_HSCROLLBAR_REPEAT,
            .drag_flush => app_mod.TIMER_HSCROLLBAR_DRAG_FLUSH,
        },
    };
}

/// timerId's inverse; null for a timer that is no bar's.
fn barTimer(timer_id: usize) ?BarTimer {
    for ([_]Axis{ .vertical, .horizontal }) |axis| {
        for ([_]TimerKind{ .autohide, .fade, .repeat, .drag_flush }) |kind| {
            if (timerId(axis, kind) == timer_id) return .{ .axis = axis, .kind = kind };
        }
    }
    return null;
}

pub fn isBarTimer(timer_id: usize) bool {
    return barTimer(timer_id) != null;
}

test "barTimer: every bar timer names one bar, and no other timer is a bar's" {
    var seen: [64]bool = @splat(false);
    for ([_]Axis{ .vertical, .horizontal }) |axis| {
        for ([_]TimerKind{ .autohide, .fade, .repeat, .drag_flush }) |kind| {
            const id = timerId(axis, kind);
            try std.testing.expect(!seen[id]);
            seen[id] = true;
            try std.testing.expectEqual(BarTimer{ .axis = axis, .kind = kind }, barTimer(id).?);
        }
    }
    try std.testing.expect(!isBarTimer(app_mod.TIMER_SCROLLBAR_RETRY));
    try std.testing.expect(!isBarTimer(app_mod.TIMER_CURSOR_BLINK));
    try std.testing.expect(!isBarTimer(app_mod.TIMER_LAYOUT_RETRY));
    try std.testing.expect(!isBarTimer(0));
}

/// Page the grid this bar shows (-1 = up / left, 1 = down / right), so a
/// float the surface hosts pages too; grid -1 would be the cursor's window.
fn pageScroll(app: *App, sf: Surface, direction: i8) void {
    const corep = app.corep orelse return;
    const grid = scrollbarGrid(app, sf);
    switch (sf.axis) {
        .vertical => app_mod.zonvie_core_page_scroll(corep, grid, direction > 0),
        .horizontal => {
            const view = readView(app, sf, grid);
            if (view.read == .none) return;
            const leftcol = app_mod.zonvie_core_hscrollbar_page_leftcol(direction > 0, view.nums[0], view.nums[1], view.nums[2]);
            app_mod.zonvie_core_scroll_to_leftcol(corep, grid, leftcol);
        },
    }
}

/// Send the bar's pending drag target to the core.
fn sendPending(app: *App, sf: Surface, grid: i64) void {
    const corep = app.corep orelse return;
    const st = sf.state;
    switch (sf.axis) {
        .vertical => app_mod.zonvie_core_scroll_to_line(corep, grid, st.pending_target, st.pending_use_bottom),
        .horizontal => app_mod.zonvie_core_scroll_to_leftcol(corep, grid, st.pending_target),
    }
}

fn surfaceMouseDown(app: *App, sf: Surface, mouse_x: i32, mouse_y: i32) bool {
    var client: c.RECT = undefined;
    _ = c.GetClientRect(sf.hwnd, &client);

    const geom = geometry(app, sf, client.right, client.bottom);
    const hit: ScrollbarHit = if (takesPointer(app, sf)) helpers.scrollbarHit(geom, app.config.scrollbar.isAlways(), mouse_x, mouse_y) else .none;
    if (applog.isEnabled()) applog.appLog("[scrollbar] mouseDown {s} grid={d} x={d} y={d} hit={s}\n", .{ @tagName(sf.axis), sf.root_grid, mouse_x, mouse_y, @tagName(hit) });

    if (app.corep == null) return false;
    const st = sf.state;

    switch (hit) {
        .knob => {
            st.dragging = true;
            st.drag_grab_px = sf.axis.along(@floatFromInt(mouse_x), @floatFromInt(mouse_y)) - geom.knob_start;
            _ = c.SetCapture(sf.hwnd);
            show(app, sf);
            return true;
        },
        .track_before, .track_after => {
            const dir: i8 = if (hit == .track_before) -1 else 1;
            // Page once now, then repeat while held. Armed after SetCapture:
            // it synchronously delivers WM_CAPTURECHANGED to whichever window
            // held capture, and that handler clears the repeat state.
            pageScroll(app, sf, dir);
            _ = c.SetCapture(sf.hwnd);
            st.repeat_dir = dir;
            st.repeat_timer = c.SetTimer(sf.hwnd, timerId(sf.axis, .repeat), app_mod.SCROLLBAR_REPEAT_DELAY, null);
            show(app, sf);
            return true;
        },
        .none => return false,
    }
}

/// A left press at the point. True when it is the bars': a knob grabbed, a
/// track paged, or a press in the horizontal bar's strip, which is swallowed
/// where no bar is drawn. The editor must not get a press this returns true
/// for.
pub fn mouseDown(app: *App, bars: Bars, mouse_x: i32, mouse_y: i32) bool {
    for (bars.each()) |maybe| {
        const sf = maybe orelse continue;
        if (surfaceMouseDown(app, sf, mouse_x, mouse_y)) return true;
    }
    return pointInStrip(bars, mouse_x, mouse_y);
}

/// Knob drag: the line or column under the knob, sent at most every
/// SCROLLBAR_THROTTLE_MS and kept pending in between.
fn surfaceDrag(app: *App, sf: Surface, mouse_x: i32, mouse_y: i32) void {
    const st = sf.state;
    if (!st.dragging) return;
    if (app.corep == null) return;

    var client: c.RECT = undefined;
    _ = c.GetClientRect(sf.hwnd, &client);
    const geom = geometry(app, sf, client.right, client.bottom);
    if (!geom.is_scrollable) return;

    const grid = scrollbarGrid(app, sf);
    const view = readView(app, sf, grid);
    if (view.read == .none) return;
    if (sf.axis == .vertical and view.nums[1] - view.nums[0] <= 0) return;

    // The drawn knob's own travel, and the point of it the press grabbed, so
    // the knob stays under the pointer instead of jumping to centre on it.
    const pointer_px = sf.axis.along(@floatFromInt(mouse_x), @floatFromInt(mouse_y));
    const scroll_ratio = helpers.scrollbarDragRatio(geom, pointer_px, st.drag_grab_px) orelse return;

    // What the ratio names is the core's rule, shared with the macOS surfaces.
    switch (sf.axis) {
        .vertical => {
            var drag: app_mod.zonvie_scrollbar_drag_target = undefined;
            app_mod.zonvie_core_scrollbar_drag_target(scroll_ratio, view.nums[0], view.nums[1], view.nums[2], &drag);
            st.pending_target = drag.line;
            st.pending_use_bottom = drag.use_bottom != 0;
        },
        .horizontal => {
            st.pending_target = app_mod.zonvie_core_hscrollbar_drag_leftcol(scroll_ratio, view.nums[0], view.nums[1], view.nums[2]);
        },
    }

    const now: i64 = @intCast(c.GetTickCount64());
    const wait_ms = app_mod.SCROLLBAR_THROTTLE_MS - (now - st.last_scroll_time);
    if (wait_ms > 0) {
        // Trailing send, so a pause mid-drag still lands where the knob is.
        _ = c.SetTimer(sf.hwnd, timerId(sf.axis, .drag_flush), @intCast(wait_ms), null);
        return;
    }
    st.last_scroll_time = now;
    sendPending(app, sf, grid);
    st.pending_target = -1;
}

/// A pointer move while a knob is held. True when a bar is being dragged:
/// the move is the bar's, not the editor's.
pub fn mouseMove(app: *App, bars: Bars, mouse_x: i32, mouse_y: i32) bool {
    for (bars.each()) |maybe| {
        const sf = maybe orelse continue;
        if (!sf.state.dragging) continue;
        surfaceDrag(app, sf, mouse_x, mouse_y);
        return true;
    }
    return false;
}

/// Send the drag position the throttle held back, if any.
fn flushPendingDrag(app: *App, sf: Surface) void {
    const st = sf.state;
    _ = c.KillTimer(sf.hwnd, timerId(sf.axis, .drag_flush));
    if (st.pending_target < 0) return;
    if (app.corep != null) {
        sendPending(app, sf, scrollbarGrid(app, sf));
        st.last_scroll_time = @intCast(c.GetTickCount64());
    }
    st.pending_target = -1;
}

fn surfaceMouseUp(app: *App, sf: Surface) void {
    const st = sf.state;
    if (st.dragging) {
        // Send the position the throttle held back before releasing.
        flushPendingDrag(app, sf);
        st.dragging = false;
        _ = c.ReleaseCapture();
        // An auto-hide that fired mid-drag was skipped; re-arm it.
        if (app.config.scrollbar.isScroll()) show(app, sf);
    }
    if (st.repeat_timer != 0) {
        _ = c.KillTimer(sf.hwnd, timerId(sf.axis, .repeat));
        st.repeat_timer = 0;
        st.repeat_dir = 0;
        _ = c.ReleaseCapture();
    }
}

/// The left button's release while a bar holds it
/// (WindowSurface.barPressHeld).
pub fn mouseUp(app: *App, bars: Bars) void {
    for (bars.each()) |maybe| {
        if (maybe) |sf| surfaceMouseUp(app, sf);
    }
}

/// Capture was taken away: WM_LBUTTONUP will not arrive, and it is the only
/// place a drag or track-repeat ends. The drag is cancelled rather than
/// committed -- its pending target was never confirmed by a mouse-up.
pub fn cancelPointer(bars: Bars) void {
    for (bars.each()) |maybe| {
        const sf = maybe orelse continue;
        const st = sf.state;
        if (st.dragging) {
            st.dragging = false;
            st.pending_target = -1;
            _ = c.KillTimer(sf.hwnd, timerId(sf.axis, .drag_flush));
        }
        if (st.repeat_timer != 0 or st.repeat_dir != 0) {
            _ = c.KillTimer(sf.hwnd, timerId(sf.axis, .repeat));
            st.repeat_timer = 0;
            st.repeat_dir = 0;
        }
    }
}

fn surfaceHover(app: *App, sf: Surface, mouse_x: i32, mouse_y: i32) bool {
    var client: c.RECT = undefined;
    _ = c.GetClientRect(sf.hwnd, &client);
    // Geometry only: entering the strip has to show a hidden bar.
    const in_track = helpers.scrollbarHit(geometry(app, sf, client.right, client.bottom), app.config.scrollbar.isAlways(), mouse_x, mouse_y) != .none;
    if (in_track and !sf.state.hover) {
        sf.state.hover = true;
        show(app, sf);
        return true;
    }
    // Scroll mode's auto-hide would fade the bar under the pointer.
    if (in_track and app.config.scrollbar.isScroll()) show(app, sf);
    if (!in_track and sf.state.hover) surfaceLeave(app, sf);
    return false;
}

/// Hover mode: show a bar while the pointer is over its track. Returns true
/// when the pointer just entered one (the caller may need WM_MOUSELEAVE).
pub fn hover(app: *App, bars: Bars, mouse_x: i32, mouse_y: i32) bool {
    if (!app.config.scrollbar.enabled or !app.config.scrollbar.isHover()) return false;
    var entered = false;
    for (bars.each()) |maybe| {
        const sf = maybe orelse continue;
        if (surfaceHover(app, sf, mouse_x, mouse_y)) entered = true;
    }
    return entered;
}

fn surfaceLeave(app: *App, sf: Surface) void {
    if (!sf.state.hover) return;
    sf.state.hover = false;
    if (!app.config.scrollbar.isAlways() and !app.config.scrollbar.isScroll()) hide(app, sf);
}

/// The pointer left the tracks (or the window).
pub fn leave(app: *App, bars: Bars) void {
    for (bars.each()) |maybe| {
        if (maybe) |sf| surfaceLeave(app, sf);
    }
}

/// Fade in, and in scroll mode arm the auto-hide.
fn show(app: *App, sf: Surface) void {
    if (!app.config.scrollbar.enabled) return;
    const st = sf.state;
    st.visible = true;
    st.target_alpha = 1.0;
    if (st.alpha < 1.0) {
        _ = c.SetTimer(sf.hwnd, timerId(sf.axis, .fade), app_mod.SCROLLBAR_FADE_INTERVAL, null);
    }
    if (st.hide_timer != 0) {
        _ = c.KillTimer(sf.hwnd, timerId(sf.axis, .autohide));
        st.hide_timer = 0;
    }
    if (app.config.scrollbar.isScroll() and !app.config.scrollbar.isAlways()) {
        const delay_ms: c.UINT = @intFromFloat(app.config.scrollbar.delay * 1000.0);
        st.hide_timer = c.SetTimer(sf.hwnd, timerId(sf.axis, .autohide), delay_ms, null);
    }
}

fn hide(app: *App, sf: Surface) void {
    if (!app.config.scrollbar.enabled) return;
    if (app.config.scrollbar.isAlways()) return; // Never hide in always mode
    const st = sf.state;
    if (st.dragging) return; // Don't hide while dragging
    st.target_alpha = 0.0;
    if (st.alpha > 0.0) {
        _ = c.SetTimer(sf.hwnd, timerId(sf.axis, .fade), app_mod.SCROLLBAR_FADE_INTERVAL, null);
    }
}

/// One fade step, from the fade timer.
fn fade(sf: Surface) void {
    const step: f32 = 0.15;
    const st = sf.state;
    var changed = false;
    if (st.alpha < st.target_alpha) {
        st.alpha = @min(st.target_alpha, st.alpha + step);
        changed = true;
    } else if (st.alpha > st.target_alpha) {
        st.alpha = @max(st.target_alpha, st.alpha - step);
        changed = true;
    }
    if (@abs(st.alpha - st.target_alpha) < 0.01) {
        st.alpha = st.target_alpha;
        _ = c.KillTimer(sf.hwnd, timerId(sf.axis, .fade));
        if (st.alpha <= 0.0) {
            st.visible = false;
            changed = true;
        }
    }
    if (changed) invalidateTrack(sf);
}

/// The bars' timers (isBarTimer). Returns false for any other timer id. A
/// timer of a bar the surface does not have is killed.
pub fn onTimer(app: *App, bars: Bars, timer_id: usize) bool {
    const timer = barTimer(timer_id) orelse return false;
    const sf = bars.of(timer.axis) orelse {
        _ = c.KillTimer(bars.vertical.hwnd, timer_id);
        return true;
    };
    const st = sf.state;
    switch (timer.kind) {
        .fade => fade(sf),
        .repeat => if (st.repeat_dir != 0) {
            pageScroll(app, sf, st.repeat_dir);
            // After the first delay, repeat at the faster interval.
            _ = c.KillTimer(sf.hwnd, timer_id);
            st.repeat_timer = c.SetTimer(sf.hwnd, timer_id, app_mod.SCROLLBAR_REPEAT_INTERVAL, null);
        },
        .drag_flush => if (st.dragging) flushPendingDrag(app, sf) else {
            _ = c.KillTimer(sf.hwnd, timer_id);
        },
        .autohide => {
            _ = c.KillTimer(sf.hwnd, timer_id);
            st.hide_timer = 0;
            hide(app, sf);
        },
    }
    return true;
}

/// Update scrollbar state based on viewport info (called from message loop)
pub fn updateScrollbar(hwnd: c.HWND, app: *App) void {
    if (!app.config.scrollbar.enabled) return;

    if (app.corep == null) return;

    // Every surface, as macOS updates every view after a flush: a viewport
    // can move in a window the cursor is not in (scrollbind, :windo). Each
    // surface's grid is the core's answer (scrollbarGrid), and updateSurface
    // acts only on a view change.
    updateBars(hwnd, app, mainBars(hwnd, app));
    var i: usize = 0;
    while (nthExternalBars(app, i)) |bars| : (i += 1) updateBars(hwnd, app, bars);
}

fn updateBars(retry_hwnd: c.HWND, app: *App, bars: Bars) void {
    for (bars.each()) |maybe| {
        if (maybe) |sf| updateSurface(retry_hwnd, app, sf);
    }
}

/// The i-th external window's bars. app.mu is not held across
/// updateSurface, which takes it itself.
fn nthExternalBars(app: *App, i: usize) ?Bars {
    app.mu.lockUncancelable(core.clock.io());
    defer app.mu.unlock(core.clock.io());
    var it = app.external_windows.iterator();
    var n: usize = 0;
    while (it.next()) |entry| : (n += 1) {
        if (n == i) return externalBars(app, entry.value_ptr.*, entry.key_ptr.*);
    }
    return null;
}

/// Show or hide one bar for the view its grid shows now. Acts on any change
/// of the view's three numbers, so a sideways scroll alone (leftcol) moves
/// the horizontal bar. `retry_hwnd` (the main window) receives the lock-busy
/// retry, which re-enters updateScrollbar.
fn updateSurface(retry_hwnd: c.HWND, app: *App, sf: Surface) void {
    const view = readView(app, sf, scrollbarGrid(app, sf));
    switch (view.read) {
        .fresh => {},
        .none => return,
        .cached => {
            // Lock busy: the cached view predates the flush that posted
            // this one-shot WM_APP_UPDATE_SCROLLBAR (already consumed), so
            // acting on it would silently drop the post-scroll show/repaint.
            // Retry shortly instead (mirrors macOS's 16ms timer re-arm).
            _ = c.SetTimer(retry_hwnd, app_mod.TIMER_SCROLLBAR_RETRY, app_mod.LOCK_RETRY_INTERVAL_MS, null);
            return;
        },
    }

    const st = sf.state;
    const view_changed = !std.mem.eql(i64, &view.nums, &st.last_view) or st.last_view[0] == -1;
    if (!view_changed) return;
    // "scroll" mode shows a bar for a scroll on its own axis. The horizontal
    // view also changes with the longest shown line, which every vertical
    // scroll of a 'nowrap' buffer moves: that redraws the knob without
    // showing the bar.
    const scrolled = sf.axis == .vertical or st.last_view[0] == -1 or st.last_view[0] != view.nums[0];
    st.last_view = view.nums;

    if (viewMetrics(sf.axis, view.nums).is_scrollable == 0 and !app.config.scrollbar.isAlways()) {
        hide(app, sf);
        return;
    }
    if ((app.config.scrollbar.isScroll() and scrolled) or app.config.scrollbar.isAlways()) show(app, sf);
    invalidateTrack(sf);
}
