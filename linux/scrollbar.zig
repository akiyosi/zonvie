//! The scrollbars ([scrollbar]): per surface one vertical bar at its right
//! edge, showing the viewport of the grid the core names for it, and with
//! `horizontal` one more in a strip of its own under the grid, showing that
//! grid's sideways view. The rules are the core's
//! (zonvie_core_try_scrollbar_grid, _scrollbar_metrics, _scrollbar_drag_target,
//! _hscrollbar_*); this file keeps the fade, the timers, the hit test and the
//! drag, one implementation for both axes. main thread, but for a bar's
//! `alpha`, which the renderer reads under App.mu, and commitViews.

const std = @import("std");
const core = @import("zonvie_core");
const clock = core.clock;
const App = @import("app.zig").App;
const glib = @import("glib.zig");
const applog = @import("app_log.zig");
const ui = @import("ui.zig");
const refresh = @import("refresh.zig");
const ext_window = @import("ext_window.zig");

const Config = core.config.Config.ScrollbarConfig;

/// Logical px, as windows/app.zig's SCROLLBAR_*.
const width_pt: f32 = 12;
const margin_pt: f32 = 2;
const min_knob_pt: f32 = 20;
/// The fade moves alpha by this much per second, whatever the refresh: a
/// full fade takes about 0.1 s. It steps once a display period.
const fade_per_s: f32 = 0.15 * 1000.0 / 16.0;
const repeat_delay_ms = 400;
const repeat_interval_ms = 100;
const drag_throttle_ns = 32 * std.time.ns_per_ms;

pub const Viewport = @import("surface_store.zig").ScrollView;
const SidewaysView = @import("surface_store.zig").SidewaysView;

/// The way a bar's knob travels: down the right edge, or along the bottom.
pub const Axis = enum(u1) { vertical, horizontal };
pub const axes = [_]Axis{ .vertical, .horizontal };

fn stripPx(scale: f32) u32 {
    return @intFromFloat(@round((width_pt + 2 * margin_pt) * scale));
}

/// Device px the "column" layout takes off a surface's right edge for the
/// strip the track sits in (windows/app.zig scrollbarReservedWidth); 0 when
/// the bar overlays the grid or is disabled.
pub fn columnStripPx(cfg: Config, scale: f32) u32 {
    return if (cfg.isColumn()) stripPx(scale) else 0;
}

/// Device px the horizontal bar takes off a surface's bottom edge for the
/// strip its track sits in, as thick as the column strip; 0 without the bar.
/// Whatever `layout` says: the rows above it are the statusline's and the
/// cmdline's, so this bar never overlays the grid.
pub fn rowStripPx(cfg: Config, scale: f32) u32 {
    return if (cfg.isHorizontal()) stripPx(scale) else 0;
}

/// What a strip of `strip_px` leaves of `len_px`, at least one px.
fn lessStripPx(len_px: u32, strip_px: u32) u32 {
    return if (len_px > strip_px) len_px - strip_px else @min(len_px, 1);
}

/// The width a surface of `w_px` gives its grid: less the column strip,
/// leaving the grid at least one px.
pub fn gridWidthPx(cfg: Config, w_px: u32, scale: f32) u32 {
    return lessStripPx(w_px, columnStripPx(cfg, scale));
}

/// The height a surface of `h_px` gives its grid: less the horizontal bar's
/// strip, leaving the grid at least one px.
pub fn gridHeightPx(cfg: Config, h_px: u32, scale: f32) u32 {
    return lessStripPx(h_px, rowStripPx(cfg, scale));
}

/// The width the core lays split islands' cards out in for a surface of
/// `w_px` (App.splitIslands): frontend_rules.splitLayoutWidthPx.
pub fn splitGridWidthPx(cfg: Config, w_px: u32, scale: f32, core_margin_px: u32) u32 {
    return core.frontend_rules.splitLayoutWidthPx(w_px, cfg.isColumn(), columnStripPx(cfg, scale), core_margin_px);
}

/// splitGridWidthPx for the height: frontend_rules.splitLayoutHeightPx.
pub fn splitGridHeightPx(cfg: Config, h_px: u32, scale: f32, core_margin_px: u32) u32 {
    return core.frontend_rules.splitLayoutHeightPx(h_px, rowStripPx(cfg, scale), core_margin_px);
}

pub const Grid = struct { rows: u32, cols: u32 };

/// The grid a surface of `w_px` x `h_px` holds at a cell of `cell_w_px` x
/// `cell_h_px`: whole cells of what the column strip and the horizontal
/// bar's strip leave, at least one each way. Pre: both cell sizes are
/// non-zero.
pub fn gridFor(cfg: Config, w_px: u32, h_px: u32, cell_w_px: u32, cell_h_px: u32, scale: f32) Grid {
    return .{ .rows = @max(1, gridHeightPx(cfg, h_px, scale) / cell_h_px), .cols = @max(1, gridWidthPx(cfg, w_px, scale) / cell_w_px) };
}

/// The smallest surface that holds a grid of `rows` x `cols`: gridFor's
/// inverse, the cells and the strips beside and under them.
pub fn sizeFor(cfg: Config, rows: u32, cols: u32, cell_w_px: u32, cell_h_px: u32, scale: f32) [2]u32 {
    return .{ cols * cell_w_px + columnStripPx(cfg, scale), rows * cell_h_px + rowStripPx(cfg, scale) };
}

/// One bar of a surface.
pub const Bar = struct {
    /// Under App.mu: the renderer reads it.
    alpha: f32 = 0,

    target_alpha: f32 = 0,
    hover: bool = false,
    dragging: bool = false,
    /// Where on the knob the press landed, px from its start along the axis.
    drag_grab_px: f32 = 0,
    /// The scroll a throttled drag still owes.
    pending: ?Scroll = null,
    last_send_ns: i128 = 0,
    repeat_dir: i8 = 0,
    fade_timer: c_uint = 0,
    /// When the fade last stepped, clock.nowNs.
    fade_last_ns: i128 = 0,
    hide_timer: c_uint = 0,
    repeat_timer: c_uint = 0,
    drag_timer: c_uint = 0,
    tag: Tag = undefined,
};

pub const State = struct {
    /// The committed view (SurfaceStore.scrollView) `update` last saw: what
    /// the pointer is tested against. Written under App.mu.
    vp: ?Viewport = null,
    /// The grid the core last named; kept while it has no viewport.
    grid: i64 = 0,
    /// By @intFromEnum(Axis).
    bars: [2]Bar = .{ .{}, .{} },

    pub fn bar(st: *State, axis: Axis) *Bar {
        return &st.bars[@intFromEnum(axis)];
    }

    /// Caller holds App.mu.
    pub fn alpha(st: *const State, axis: Axis) f32 {
        return st.bars[@intFromEnum(axis)].alpha;
    }
};

/// A surface's view and the strips its bars stand in, device px.
pub const Area = struct {
    w_px: f32,
    h_px: f32,
    scale: f32,
    /// columnStripPx: the horizontal track stops short of it.
    col_strip_px: f32 = 0,
    /// rowStripPx: the vertical track stops short of it.
    row_strip_px: f32 = 0,

    pub fn of(cfg: Config, w_px: u32, h_px: u32, scale: f32) Area {
        return .{
            .w_px = @floatFromInt(w_px),
            .h_px = @floatFromInt(h_px),
            .scale = scale,
            .col_strip_px = @floatFromInt(columnStripPx(cfg, scale)),
            .row_strip_px = @floatFromInt(rowStripPx(cfg, scale)),
        };
    }

    /// Whether (x, y) px is in the horizontal bar's strip: the bar's own
    /// ground, where no press is the grid's.
    pub fn inRowStrip(a: Area, x_px: f32, y_px: f32) bool {
        return a.row_strip_px > 0 and x_px >= 0 and x_px <= a.w_px and y_px >= a.h_px - a.row_strip_px and y_px <= a.h_px;
    }
};

/// A bar's track and the knob in it, px of the surface's view.
/// Invariant: when `scrollable`, track start <= knob_start <= knob_end <=
/// track end along the axis.
pub const Geometry = struct {
    axis: Axis,
    track_left: f32,
    track_top: f32,
    track_right: f32,
    track_bottom: f32,
    /// The knob's span along the axis: y for the vertical bar, x for the
    /// horizontal one. Across it the knob is as wide as the track.
    knob_start: f32,
    knob_end: f32,
    scrollable: bool,

    /// The track's span along the axis.
    pub fn trackSpan(g: Geometry) [2]f32 {
        return switch (g.axis) {
            .vertical => .{ g.track_top, g.track_bottom },
            .horizontal => .{ g.track_left, g.track_right },
        };
    }
};

/// (x, y)'s coordinate along `axis`.
fn along(axis: Axis, x: f32, y: f32) f32 {
    return switch (axis) {
        .vertical => y,
        .horizontal => x,
    };
}

/// The core's knob rule for `vp` on `axis`.
fn metrics(axis: Axis, vp: Viewport) core.zonvie_scrollbar_metrics {
    var m: core.zonvie_scrollbar_metrics = undefined;
    switch (axis) {
        .vertical => core.zonvie_core_scrollbar_metrics(vp.topline, vp.botline, vp.line_count, &m),
        .horizontal => core.zonvie_core_hscrollbar_metrics(vp.h.leftcol, vp.h.text_cols, vp.h.content_cols, &m),
    }
    return m;
}

/// The `axis` bar's track in `a` and the knob in it for `vp`:
///   - vertical: at the right edge, from the top down to the horizontal
///     bar's strip;
///   - horizontal: in the strip at the bottom edge, as wide as the grid, so
///     not under the column strip.
/// Each keeps the bar's margin from the edges. With nothing to scroll, or a
/// track of no length, the knob spans the track.
pub fn geometry(axis: Axis, vp: Viewport, a: Area) Geometry {
    const margin = margin_pt * a.scale;
    const thick = width_pt * a.scale;
    var g: Geometry = switch (axis) {
        .vertical => .{
            .axis = axis,
            .track_left = a.w_px - thick - margin,
            .track_right = a.w_px - margin,
            .track_top = margin,
            .track_bottom = a.h_px - a.row_strip_px - margin,
            .knob_start = 0,
            .knob_end = 0,
            .scrollable = false,
        },
        .horizontal => .{
            .axis = axis,
            .track_left = margin,
            .track_right = a.w_px - a.col_strip_px - margin,
            .track_top = a.h_px - thick - margin,
            .track_bottom = a.h_px - margin,
            .knob_start = 0,
            .knob_end = 0,
            .scrollable = false,
        },
    };
    const span = g.trackSpan();
    g.knob_start = span[0];
    g.knob_end = span[1];
    const track_len = span[1] - span[0];
    const m = metrics(axis, vp);
    if (m.is_scrollable == 0 or track_len <= 0) return g;
    // The minimum knob is this frontend's chrome; the clamped position keeps
    // it in the track past the content's end.
    const knob_len = @min(track_len, @max(min_knob_pt * a.scale, track_len * @as(f32, @floatCast(m.knob_proportion))));
    g.knob_start = span[0] + (track_len - knob_len) * @as(f32, @floatCast(m.scroll_position));
    g.knob_end = g.knob_start + knob_len;
    g.scrollable = true;
    return g;
}

/// `track_before` is above the vertical knob, left of the horizontal one.
pub const Hit = enum { none, knob, track_before, track_after };

/// With nothing to scroll, only an always-mode bar is there to hit. Its knob
/// spans the track, so a press on it is a drag with no travel.
pub fn hitTest(g: Geometry, is_always: bool, x: f32, y: f32) Hit {
    if (!g.scrollable and !is_always) return .none;
    if (x < g.track_left or x > g.track_right or y < g.track_top or y > g.track_bottom) return .none;
    const at = along(g.axis, x, y);
    if (at >= g.knob_start and at <= g.knob_end) return .knob;
    return if (at < g.knob_start) .track_before else .track_after;
}

pub const RectPx = struct { x: i32, y: i32, w: i32, h: i32 };

/// The whole px the renderer fills for `g`: the track, and the knob (at
/// least one px long) when `g.scrollable`. Across the axis the edges round
/// outward, along it toward zero.
pub fn rects(g: Geometry) struct { track: RectPx, knob: RectPx } {
    const span = g.trackSpan();
    const track_at: i32 = @intFromFloat(span[0]);
    const track_len: i32 = @intFromFloat(span[1] - span[0]);
    const knob_at: i32 = @intFromFloat(g.knob_start);
    const knob_len: i32 = @intFromFloat(@max(1, g.knob_end - g.knob_start));
    switch (g.axis) {
        .vertical => {
            const x: i32 = @intFromFloat(@floor(g.track_left));
            const w: i32 = @intFromFloat(@ceil(g.track_right - g.track_left));
            return .{ .track = .{ .x = x, .y = track_at, .w = w, .h = track_len }, .knob = .{ .x = x, .y = knob_at, .w = w, .h = knob_len } };
        },
        .horizontal => {
            const y: i32 = @intFromFloat(@floor(g.track_top));
            const h: i32 = @intFromFloat(@ceil(g.track_bottom - g.track_top));
            return .{ .track = .{ .x = track_at, .y = y, .w = track_len, .h = h }, .knob = .{ .x = knob_at, .y = y, .w = knob_len, .h = h } };
        },
    }
}

/// What a left press at (x, y) px of a surface's view is to its bars.
pub const Press = union(enum) {
    /// The grid's.
    none,
    /// In the horizontal bar's strip but on no bar: nobody's, and never the
    /// grid's, whose cells end above the strip.
    strip,
    bar: struct { axis: Axis, hit: Hit, g: Geometry },
};

/// Where a press at (x_px, y_px) lands. `shown[@intFromEnum(axis)]`: that
/// bar is there to press (drawn, or always-mode). `vp` null: no bar has a
/// view yet. Pre: `cfg.enabled`.
pub fn pressAt(cfg: Config, vp: ?Viewport, a: Area, shown: [2]bool, x_px: f32, y_px: f32) Press {
    std.debug.assert(cfg.enabled);
    if (vp) |v| for (axes) |axis| {
        if (axis == .horizontal and !cfg.isHorizontal()) continue;
        if (!shown[@intFromEnum(axis)]) continue;
        const g = geometry(axis, v, a);
        const hit = hitTest(g, cfg.isAlways(), x_px, y_px);
        if (hit != .none) return .{ .bar = .{ .axis = axis, .hit = hit, .g = g } };
    };
    return if (a.inRowStrip(x_px, y_px)) .strip else .none;
}

/// How far along its travel (0 start, 1 end) a knob dragged to `at_px` along
/// the axis is, held `grab_px` from its start. Null with no travel.
pub fn dragRatio(g: Geometry, at_px: f32, grab_px: f32) ?f32 {
    const span = g.trackSpan();
    const travel = (span[1] - span[0]) - (g.knob_end - g.knob_start);
    if (!g.scrollable or travel <= 0) return null;
    return std.math.clamp((at_px - span[0] - grab_px) / travel, 0, 1);
}

/// A scroll a bar asks the core for.
pub const Scroll = union(enum) {
    line: struct { line: i64, use_bottom: bool },
    leftcol: i64,
};

/// The scroll a knob at `ratio` of its travel names for `vp`.
pub fn dragTarget(axis: Axis, vp: Viewport, ratio: f32) Scroll {
    switch (axis) {
        .vertical => {
            var target: core.zonvie_scrollbar_drag_target = undefined;
            core.zonvie_core_scrollbar_drag_target(ratio, vp.topline, vp.botline, vp.line_count, &target);
            return .{ .line = .{ .line = target.line, .use_bottom = target.use_bottom != 0 } };
        },
        .horizontal => return .{ .leftcol = core.zonvie_core_hscrollbar_drag_leftcol(ratio, vp.h.leftcol, vp.h.text_cols, vp.h.content_cols) },
    }
}

/// Whether `v` shows something else on `axis` than `prev` did: the bar of
/// that axis then shows itself (scroll mode), the other one stays as it is.
pub fn axisChanged(axis: Axis, prev: ?Viewport, v: Viewport) bool {
    const p = prev orelse return true;
    if (p.grid != v.grid) return true;
    return switch (axis) {
        .vertical => p.topline != v.topline or p.botline != v.botline or p.line_count != v.line_count,
        .horizontal => !std.meta.eql(p.h, v.h),
    };
}

/// Whether a change axisChanged reports is a scroll on `axis`, which "scroll"
/// mode shows the bar for. The horizontal view also changes with the longest
/// shown line, which every vertical scroll of a 'nowrap' buffer moves: that
/// moves the knob without showing the bar. Pre: axisChanged(axis, prev, v).
pub fn axisScrolled(axis: Axis, prev: ?Viewport, v: Viewport) bool {
    const p = prev orelse return true;
    return axis == .vertical or p.grid != v.grid or p.h.leftcol != v.h.leftcol;
}

test "axisScrolled: the horizontal bar shows for a leftcol change, not for a longer line" {
    const base = sideways(10, 80, 200);
    try testing.expect(axisScrolled(.horizontal, null, base));
    try testing.expect(axisScrolled(.horizontal, base, sideways(11, 80, 200)));
    try testing.expect(!axisScrolled(.horizontal, base, sideways(10, 80, 260)));
    try testing.expect(axisScrolled(.vertical, base, sideways(10, 80, 260)));
}

/// Track and knob colours at a bar's current alpha, as Windows draws them.
pub fn colors(app: *const App, alpha: f32) struct { track: [4]f32, knob: [4]f32 } {
    const cfg = app.scrollbar_cfg;
    const a = alpha * cfg.opacity;
    const track_a: f32 = if (cfg.isAlways()) 1 else a * 0.5;
    return .{ .track = .{ 0.2, 0.2, 0.2, track_a }, .knob = .{ 0.7, 0.7, 0.7, a } };
}

/// Whether the configuration has an `axis` bar at all.
fn configured(cfg: Config, axis: Axis) bool {
    return switch (axis) {
        .vertical => cfg.enabled,
        .horizontal => cfg.isHorizontal(),
    };
}

/// The view the renderer draws surface `id`'s `axis` bar for, null for none.
/// Caller holds App.mu.
pub fn drawn(app: *const App, st: *const State, id: i64, axis: Axis) ?Viewport {
    if (!configured(app.scrollbar_cfg, axis) or st.alpha(axis) <= 0.001) return null;
    return app.surface.scrollView(id);
}

// =========================================================================
// Surfaces
// =========================================================================

const Surface = struct { st: *State, id: i64 };

/// One bar of a surface.
const Ref = struct {
    sf: Surface,
    axis: Axis,

    fn bar(r: Ref) *Bar {
        return r.sf.st.bar(r.axis);
    }

    /// The grid the bar scrolls.
    fn grid(r: Ref) i64 {
        return if (r.sf.st.grid != 0) r.sf.st.grid else r.sf.id;
    }
};

/// The main surface (1) or an open external window's. Main thread.
fn surface(app: *App, id: i64) ?Surface {
    if (id == 1) return .{ .st = &app.scrollbar, .id = 1 };
    const w = app.ext_windows.get(id) orelse return null;
    return .{ .st = &w.scrollbar, .id = id };
}

/// The surface's view as its bars are drawn in it (the renderer's target
/// size), and its last viewport. Main thread.
fn surfaceArea(app: *App, sf: Surface) ?struct { a: Area, vp: ?Viewport } {
    app.mu.lockUncancelable(clock.io());
    const vp = sf.st.vp;
    const scale = app.scale;
    var size = [2]u32{ app.drawable_w_px, app.drawable_h_px };
    app.mu.unlock(clock.io());
    if (sf.id != 1) {
        const v = ext_window.view(app.ext_windows.get(sf.id) orelse return null);
        size = .{ v.w_px, v.h_px };
    }
    return .{ .a = Area.of(app.scrollbar_cfg, size[0], size[1], scale), .vp = vp };
}

// =========================================================================
// Viewport updates
// =========================================================================

/// At a commit, on the core thread inside the flush (the core's grid lock
/// and App.mu held): each surface's bars take the viewport and the sideways
/// view the commit's rows are of, so the frame that draws them draws the
/// knobs there too.
pub fn commitViews(app: *App) void {
    if (!app.scrollbar_cfg.enabled) return;
    const cp = app.corep orelse return;
    const with_h = app.scrollbar_cfg.isHorizontal();
    app.surface.main.scroll_view = viewLocked(cp, 1, with_h);
    var it = app.surface.others.iterator();
    while (it.next()) |kv| kv.value_ptr.*.scroll_view = viewLocked(cp, kv.key_ptr.*, with_h);
}

fn viewLocked(cp: *core.zonvie_core, id: i64, with_h: bool) ?Viewport {
    const grid = core.zonvie_core_scrollbar_grid_locked(cp, id);
    var info: core.ViewportInfo = undefined;
    if (core.zonvie_core_get_viewport_locked(cp, grid, &info) != 1) return null;
    var v: Viewport = .{ .grid = grid, .topline = info.topline, .botline = info.botline, .line_count = info.line_count };
    if (with_h) {
        // A grid with no sideways view scrolls nothing sideways: `h` stays 0.
        var h: core.HorizontalViewInfo = undefined;
        if (core.zonvie_core_get_horizontal_view_locked(cp, grid, &h) == 1) {
            v.h = .{ .leftcol = h.leftcol, .text_cols = h.text_cols, .content_cols = h.content_cols };
        }
    }
    return v;
}

/// After every committed flush: each surface's bars show or hide for the
/// view the commit gave them. The commit's own frame draws the knobs.
pub fn update(app: *App) void {
    if (!app.scrollbar_cfg.enabled or app.corep == null) return;
    updateSurfaces(app);
    if (app.scrollbar_cfg.isHorizontal()) armReread(app);
}

fn updateSurfaces(app: *App) void {
    updateSurface(app, 1);
    var it = app.ext_windows.keyIterator();
    while (it.next()) |id| updateSurface(app, id.*);
}

/// The longest shown line is reported only once a scroll has stopped
/// (ZONVIE_HSCROLL_SETTLE_MS), and no flush follows that report: read the
/// sideways views again ZONVIE_HSCROLL_REREAD_MS after the last flush. One
/// timer at a time; a later due time re-arms it when it fires.
fn armReread(app: *App) void {
    app.scrollbar_reread_due_ns = clock.nowNs() + @as(i128, core.hscroll_reread_ms) * std.time.ns_per_ms;
    if (app.scrollbar_reread_timer != 0) return;
    app.scrollbar_reread_timer = glib.g_timeout_add(core.hscroll_reread_ms, &onReread, app);
}

fn onReread(data: ?*anyopaque) callconv(.c) c_int {
    const app: *App = @ptrCast(@alignCast(data.?));
    app.scrollbar_reread_timer = 0;
    const left_ns = app.scrollbar_reread_due_ns - clock.nowNs();
    if (left_ns > 0) {
        app.scrollbar_reread_timer = glib.g_timeout_add(@intCast(@divFloor(left_ns, std.time.ns_per_ms) + 1), &onReread, app);
        return 0;
    }
    const cp = app.corep orelse return 0;
    var changed = rereadSurface(app, cp, 1);
    var it = app.ext_windows.keyIterator();
    while (it.next()) |id| changed = rereadSurface(app, cp, id.*) or changed;
    if (changed) {
        updateSurfaces(app);
        app.queueRenderAll();
    }
    return 0;
}

/// Whether the core now holds another sideways view for the grid surface
/// `id`'s bar shows than the one its last commit took. A busy core is
/// inside a flush, whose commit takes the view itself.
fn rereadSurface(app: *App, cp: *core.zonvie_core, id: i64) bool {
    const sf = surface(app, id) orelse return false;
    var h: core.HorizontalViewInfo = undefined;
    const now: SidewaysView = switch (core.zonvie_core_try_get_horizontal_view(cp, sf.st.grid, &h)) {
        1 => .{ .leftcol = h.leftcol, .text_cols = h.text_cols, .content_cols = h.content_cols },
        0 => .{},
        else => return false,
    };
    app.mu.lockUncancelable(clock.io());
    defer app.mu.unlock(clock.io());
    return app.surface.setSidewaysView(id, now);
}

fn updateSurface(app: *App, id: i64) void {
    const sf = surface(app, id) orelse return;
    app.mu.lockUncancelable(clock.io());
    const vp = app.surface.scrollView(id);
    const prev = sf.st.vp;
    sf.st.vp = vp;
    app.mu.unlock(clock.io());
    const v = vp orelse return;
    sf.st.grid = v.grid;
    const cfg = app.scrollbar_cfg;
    for (axes) |axis| {
        if (!configured(cfg, axis) or !axisChanged(axis, prev, v)) continue;
        const ref: Ref = .{ .sf = sf, .axis = axis };
        // The view the horizontal knob is placed from, as macOS logs it.
        if (axis == .horizontal) applog.appLog("[hscrollbar] surface={d} grid={d} leftcol={d} textCols={d} contentCols={d}\n", .{ id, v.grid, v.h.leftcol, v.h.text_cols, v.h.content_cols });
        if (metrics(axis, v).is_scrollable == 0 and !cfg.isAlways()) {
            hide(app, ref);
        } else if ((cfg.isScroll() and axisScrolled(axis, prev, v)) or cfg.isAlways()) show(app, ref);
    }
}

// =========================================================================
// Fade
// =========================================================================

fn show(app: *App, ref: Ref) void {
    const b = ref.bar();
    b.target_alpha = 1;
    armFade(app, ref);
    if (b.hide_timer != 0) {
        _ = glib.g_source_remove(b.hide_timer);
        b.hide_timer = 0;
    }
    const cfg = app.scrollbar_cfg;
    if (cfg.isScroll() and !cfg.isAlways()) {
        b.hide_timer = glib.g_timeout_add(@intFromFloat(cfg.delay * 1000), &onHideTimer, tagOf(app, ref));
    }
}

fn hide(app: *App, ref: Ref) void {
    const b = ref.bar();
    if (app.scrollbar_cfg.isAlways() or b.dragging) return;
    b.target_alpha = 0;
    armFade(app, ref);
}

/// What a timer carries. It lives in the Bar, which outlives every timer
/// it arms: an external window cancels them before it frees its State.
const Tag = struct { app: *App, id: i64, axis: Axis };

fn tagOf(app: *App, ref: Ref) *Tag {
    const b = ref.bar();
    b.tag = .{ .app = app, .id = ref.sf.id, .axis = ref.axis };
    return &b.tag;
}

/// The bar a timer was armed for; null when its surface is gone.
fn refOf(data: ?*anyopaque) ?struct { app: *App, ref: Ref } {
    const tag: *Tag = @ptrCast(@alignCast(data.?));
    const sf = surface(tag.app, tag.id) orelse return null;
    return .{ .app = tag.app, .ref = .{ .sf = sf, .axis = tag.axis } };
}

fn armFade(app: *App, ref: Ref) void {
    const b = ref.bar();
    if (b.fade_timer != 0 or b.alpha == b.target_alpha) return;
    b.fade_last_ns = clock.nowNs();
    b.fade_timer = glib.g_timeout_add(fadeIntervalMs(), &onFade, tagOf(app, ref));
}

fn fadeIntervalMs() c_uint {
    return refresh.periodsMs(ui.window.framePeriodNs(), 1);
}

fn onFade(data: ?*anyopaque) callconv(.c) c_int {
    const t = refOf(data) orelse return 0;
    const app = t.app;
    const b = t.ref.bar();
    const now = clock.nowNs();
    const fade_step: f32 = fade_per_s * @as(f32, @floatFromInt(now - b.fade_last_ns)) / std.time.ns_per_s;
    b.fade_last_ns = now;
    app.mu.lockUncancelable(clock.io());
    if (b.alpha < b.target_alpha) b.alpha = @min(b.target_alpha, b.alpha + fade_step) else b.alpha = @max(b.target_alpha, b.alpha - fade_step);
    const done = @abs(b.alpha - b.target_alpha) < 0.01;
    if (done) b.alpha = b.target_alpha;
    app.mu.unlock(clock.io());
    app.queueRenderAll();
    if (!done) {
        b.fade_timer = glib.g_timeout_add(fadeIntervalMs(), &onFade, tagOf(app, t.ref));
    } else b.fade_timer = 0;
    return 0;
}

fn onHideTimer(data: ?*anyopaque) callconv(.c) c_int {
    const t = refOf(data) orelse return 0;
    t.ref.bar().hide_timer = 0;
    hide(t.app, t.ref);
    return 0;
}

// =========================================================================
// Pointer
// =========================================================================

const Pressed = struct { press: Press, x_px: f32, y_px: f32 };

/// pressAt for logical (x, y) on `sf` as its bars stand now.
fn pressOn(app: *App, sf: Surface, x: f64, y: f64) Pressed {
    const s = surfaceArea(app, sf) orelse return .{ .press = .none, .x_px = 0, .y_px = 0 };
    const cfg = app.scrollbar_cfg;
    const x_px = @as(f32, @floatCast(x)) * s.a.scale;
    const y_px = @as(f32, @floatCast(y)) * s.a.scale;
    var shown: [2]bool = undefined;
    for (axes) |axis| shown[@intFromEnum(axis)] = cfg.isAlways() or sf.st.bar(axis).alpha > 0.001;
    return .{ .press = pressAt(cfg, s.vp, s.a, shown, x_px, y_px), .x_px = x_px, .y_px = y_px };
}

/// Whether press() would take a press at logical (x, y) on surface `id`:
/// its own test, with no effect, for a pointer shape that must not promise
/// the editor's press where a bar or the horizontal bar's strip takes it.
pub fn takesPress(app: *App, id: i64, x: f64, y: f64) bool {
    if (!app.scrollbar_cfg.enabled) return false;
    const sf = surface(app, id) orelse return false;
    return pressOn(app, sf, x, y).press != .none;
}

/// Whether logical (x, y) on surface `id` is in the horizontal bar's strip
/// (Area.inRowStrip), on the bar or beside it.
pub fn inStrip(app: *App, id: i64, x: f64, y: f64) bool {
    if (!app.scrollbar_cfg.isHorizontal()) return false;
    const sf = surface(app, id) orelse return false;
    const s = surfaceArea(app, sf) orelse return false;
    return s.a.inRowStrip(@as(f32, @floatCast(x)) * s.a.scale, @as(f32, @floatCast(y)) * s.a.scale);
}

/// A press at logical (x, y) on surface `id`. True when a bar took it, or
/// it fell in the horizontal bar's strip: Neovim must not see it.
pub fn press(app: *App, id: i64, x: f64, y: f64) bool {
    if (!app.scrollbar_cfg.enabled) return false;
    const sf = surface(app, id) orelse return false;
    const p = pressOn(app, sf, x, y);
    switch (p.press) {
        .none => return false,
        .strip => applog.appLog("[scrollbar] press surface={d} strip\n", .{id}),
        .bar => |hit| {
            applog.appLog("[scrollbar] press surface={d} axis={s} hit={s}\n", .{ id, @tagName(hit.axis), @tagName(hit.hit) });
            const ref: Ref = .{ .sf = sf, .axis = hit.axis };
            const b = ref.bar();
            switch (hit.hit) {
                .none => unreachable,
                .knob => {
                    b.dragging = true;
                    b.drag_grab_px = along(hit.axis, p.x_px, p.y_px) - hit.g.knob_start;
                },
                .track_before, .track_after => {
                    const dir: i8 = if (hit.hit == .track_before) -1 else 1;
                    pageScroll(app, ref, dir);
                    b.repeat_dir = dir;
                    b.repeat_timer = glib.g_timeout_add(repeat_delay_ms, &onRepeat, tagOf(app, ref));
                },
            }
            show(app, ref);
        },
    }
    return true;
}

fn send(app: *App, ref: Ref, scroll: Scroll) void {
    const cp = app.corep orelse return;
    switch (scroll) {
        .line => |l| core.zonvie_core_scroll_to_line(cp, ref.grid(), l.line, l.use_bottom),
        .leftcol => |c| core.zonvie_core_scroll_to_leftcol(cp, ref.grid(), c),
    }
}

/// A press on the track beside the knob: a page toward `dir`.
fn pageScroll(app: *App, ref: Ref, dir: i8) void {
    const cp = app.corep orelse return;
    switch (ref.axis) {
        .vertical => core.zonvie_core_page_scroll(cp, ref.grid(), dir > 0),
        .horizontal => {
            const h = (ref.sf.st.vp orelse return).h;
            send(app, ref, .{ .leftcol = core.zonvie_core_hscrollbar_page_leftcol(dir > 0, h.leftcol, h.text_cols, h.content_cols) });
        },
    }
}

fn onRepeat(data: ?*anyopaque) callconv(.c) c_int {
    const t = refOf(data) orelse return 0;
    const b = t.ref.bar();
    if (b.repeat_dir == 0) {
        b.repeat_timer = 0;
        return 0;
    }
    pageScroll(t.app, t.ref, b.repeat_dir);
    b.repeat_timer = glib.g_timeout_add(repeat_interval_ms, &onRepeat, tagOf(t.app, t.ref));
    return 0;
}

/// Pointer motion at logical (x, y). True when a knob drag consumed it.
pub fn motion(app: *App, id: i64, x: f64, y: f64) bool {
    if (!app.scrollbar_cfg.enabled) return false;
    const sf = surface(app, id) orelse return false;
    const s = surfaceArea(app, sf) orelse return false;
    const x_px = @as(f32, @floatCast(x)) * s.a.scale;
    const y_px = @as(f32, @floatCast(y)) * s.a.scale;
    for (axes) |axis| {
        const ref: Ref = .{ .sf = sf, .axis = axis };
        if (!ref.bar().dragging) continue;
        if (s.vp) |vp| drag(app, ref, vp, geometry(axis, vp, s.a), along(axis, x_px, y_px));
        return true;
    }
    for (axes) |axis| {
        if (!configured(app.scrollbar_cfg, axis)) continue;
        const g: ?Geometry = if (s.vp) |vp| geometry(axis, vp, s.a) else null;
        hover(app, .{ .sf = sf, .axis = axis }, g, x_px, y_px);
    }
    return false;
}

/// The dragged knob is at `at_px` along its axis: the scroll it names goes
/// to the core now, or, inside the throttle interval, when that ends.
fn drag(app: *App, ref: Ref, vp: Viewport, g: Geometry, at_px: f32) void {
    const b = ref.bar();
    const ratio = dragRatio(g, at_px, b.drag_grab_px) orelse return;
    b.pending = dragTarget(ref.axis, vp, ratio);
    const wait_ns = drag_throttle_ns - (clock.nowNs() - b.last_send_ns);
    if (wait_ns > 0) {
        // A trailing send, so a pause mid-drag lands where the knob is.
        if (b.drag_timer == 0) b.drag_timer = glib.g_timeout_add(@intCast(@divTrunc(wait_ns, std.time.ns_per_ms) + 1), &onDragFlush, tagOf(app, ref));
        return;
    }
    flushDrag(app, ref);
}

fn flushDrag(app: *App, ref: Ref) void {
    const b = ref.bar();
    const scroll = b.pending orelse return;
    if (app.corep == null) return;
    send(app, ref, scroll);
    b.last_send_ns = clock.nowNs();
    b.pending = null;
}

fn onDragFlush(data: ?*anyopaque) callconv(.c) c_int {
    const t = refOf(data) orelse return 0;
    t.ref.bar().drag_timer = 0;
    if (t.ref.bar().dragging) flushDrag(t.app, t.ref);
    return 0;
}

/// The press press() took is released. True when it was a bar's.
pub fn release(app: *App, id: i64) bool {
    const sf = surface(app, id) orelse return false;
    var was = false;
    for (axes) |axis| {
        const ref: Ref = .{ .sf = sf, .axis = axis };
        const b = ref.bar();
        was = was or b.dragging or b.repeat_dir != 0;
        if (b.dragging) {
            flushDrag(app, ref);
            b.dragging = false;
            // An auto-hide that fired mid-drag was skipped; re-arm it.
            if (app.scrollbar_cfg.isScroll()) show(app, ref);
        }
        b.repeat_dir = 0;
        if (b.repeat_timer != 0) {
            _ = glib.g_source_remove(b.repeat_timer);
            b.repeat_timer = 0;
        }
    }
    return was;
}

/// Hover mode: shown while the pointer is over the track. `g` null: the bar
/// has no view, so no track.
fn hover(app: *App, ref: Ref, g: ?Geometry, x_px: f32, y_px: f32) void {
    const cfg = app.scrollbar_cfg;
    if (!cfg.isHover()) return;
    const b = ref.bar();
    const in_track = if (g) |v| hitTest(v, cfg.isAlways(), x_px, y_px) != .none else false;
    if (in_track and !b.hover) {
        b.hover = true;
        show(app, ref);
    } else if (in_track and cfg.isScroll()) {
        show(app, ref);
    } else if (!in_track and b.hover) {
        leaveBar(app, ref);
    }
}

fn leaveBar(app: *App, ref: Ref) void {
    const b = ref.bar();
    if (!b.hover) return;
    b.hover = false;
    const cfg = app.scrollbar_cfg;
    if (!cfg.isAlways() and !cfg.isScroll()) hide(app, ref);
}

/// The pointer left the surface.
pub fn leave(app: *App, id: i64) void {
    const sf = surface(app, id) orelse return;
    for (axes) |axis| leaveBar(app, .{ .sf = sf, .axis = axis });
}

/// An external window closes: its timers must not outlive it.
pub fn cancelTimers(st: *State) void {
    for (&st.bars) |*b| {
        for ([_]*c_uint{ &b.fade_timer, &b.hide_timer, &b.repeat_timer, &b.drag_timer }) |t| {
            if (t.* != 0) _ = glib.g_source_remove(t.*);
            t.* = 0;
        }
    }
}

const testing = std.testing;

fn plainArea(w_px: f32, h_px: f32, scale: f32) Area {
    return .{ .w_px = w_px, .h_px = h_px, .scale = scale };
}

/// A view at the first line of a long buffer whose window is `text_cols`
/// wide, shows from `leftcol`, and whose longest shown line is `content_cols`.
fn sideways(leftcol: i64, text_cols: i64, content_cols: i64) Viewport {
    return .{ .grid = 2, .topline = 0, .botline = 30, .line_count = 300, .h = .{ .leftcol = leftcol, .text_cols = text_cols, .content_cols = content_cols } };
}

const both_cfg: Config = .{ .enabled = true, .layout = .column, .horizontal = true, .show_mode = "scroll" };

test "the knob spans the visible share of the track and stays in it past EOF" {
    const g = geometry(.vertical, .{ .topline = 0, .botline = 50, .line_count = 100 }, plainArea(800, 604, 1));
    try testing.expect(g.scrollable);
    try testing.expectEqual(@as(f32, 800 - 12 - 2), g.track_left);
    try testing.expectEqual(@as(f32, 2), g.knob_start);
    try testing.expectEqual(@as(f32, 2 + 300), g.knob_end);
    const past = geometry(.vertical, .{ .topline = 99, .botline = 100, .line_count = 100 }, plainArea(800, 604, 1));
    try testing.expect(past.knob_end <= past.track_bottom);
    try testing.expect(!geometry(.vertical, .{ .topline = 0, .botline = 10, .line_count = 10 }, plainArea(800, 600, 1)).scrollable);
}

test "the knob's pixel is a function of the buffer's line count: a longer buffer at the same top line can sit a pixel higher" {
    // A view 1594 x 866 px at scale 2 (a 1642 x 986 px window less the
    // editor card's frame and a 72 px header), a min-height knob, top line
    // 59 of a 15-row window whose wrapped lines show 1 to 9 buffer lines.
    // The knob's travel is 866 - 8 - 40 = 818 px, and its offset
    // 818 * 58 / (lines - visible): 2.02 px for 23444 lines, 1.9999 px for
    // 23732. A screenshot of a file that grew between two builds differs by
    // this pixel with no change of the code.
    var visible: i64 = 1;
    while (visible <= 9) : (visible += 1) {
        const shorter = geometry(.vertical, .{ .topline = 58, .botline = 58 + visible, .line_count = 23444 }, plainArea(1594, 866, 2));
        const longer = geometry(.vertical, .{ .topline = 58, .botline = 58 + visible, .line_count = 23732 }, plainArea(1594, 866, 2));
        try testing.expectEqual(@as(i32, 6), rects(shorter).knob.y);
        try testing.expectEqual(@as(i32, 5), rects(longer).knob.y);
        try testing.expectEqual(@as(f32, 40), shorter.knob_end - shorter.knob_start);
        try testing.expectEqual(@as(f32, 40), longer.knob_end - longer.knob_start);
        try testing.expectEqual(@as(f32, 4), longer.track_top);
        try testing.expectEqual(@as(f32, 1594 - 28), longer.track_left);
    }
}

test "a press finds the knob or the track either side of it" {
    const g = geometry(.vertical, .{ .topline = 25, .botline = 50, .line_count = 100 }, plainArea(800, 604, 1));
    try testing.expectEqual(Hit.knob, hitTest(g, false, 790, (g.knob_start + g.knob_end) / 2));
    try testing.expectEqual(Hit.track_before, hitTest(g, false, 790, g.knob_start - 5));
    try testing.expectEqual(Hit.track_after, hitTest(g, false, 790, g.knob_end + 5));
    try testing.expectEqual(Hit.none, hitTest(g, false, 400, 300));
}

test "with nothing to scroll, the strip is the bar's in always mode only" {
    const g = geometry(.vertical, .{ .topline = 0, .botline = 10, .line_count = 10 }, plainArea(800, 604, 1));
    for ([_]f32{ g.track_top, 300, g.track_bottom }) |y| {
        try testing.expectEqual(Hit.knob, hitTest(g, true, 790, y));
        try testing.expectEqual(Hit.none, hitTest(g, false, 790, y));
    }
    try testing.expectEqual(Hit.none, hitTest(g, true, 400, 300));
    // No travel: a drag from here moves nothing.
    try testing.expectEqual(g.track_bottom - g.track_top, g.knob_end - g.knob_start);
    try testing.expectEqual(@as(?f32, null), dragRatio(g, 300, 0));
}

test "the column layout takes the track's strip off the grid, the overlay nothing" {
    var cfg: Config = .{ .enabled = true, .layout = .column };
    // (12 + 2 * 2) pt at scale 2.
    try testing.expectEqual(@as(u32, 32), columnStripPx(cfg, 2));
    try testing.expectEqual(@as(u32, 768), gridWidthPx(cfg, 800, 2));
    try testing.expectEqual(@as(u32, 1), gridWidthPx(cfg, 20, 2));
    cfg.layout = .overlay;
    try testing.expectEqual(@as(u32, 800), gridWidthPx(cfg, 800, 2));
    cfg = .{ .enabled = false, .layout = .column };
    try testing.expectEqual(@as(u32, 0), columnStripPx(cfg, 2));
}

test "the horizontal bar takes a strip as thick as the column's off the grid's height, whatever the layout" {
    for ([_]core.config.Config.ScrollbarLayout{ .overlay, .column }) |layout| {
        var cfg: Config = .{ .enabled = true, .layout = layout, .horizontal = true };
        try testing.expectEqual(@as(u32, 32), rowStripPx(cfg, 2));
        try testing.expectEqual(@as(u32, 16), rowStripPx(cfg, 1));
        try testing.expectEqual(@as(u32, 568), gridHeightPx(cfg, 600, 2));
        // A surface no higher than the strip keeps one px for the grid.
        try testing.expectEqual(@as(u32, 1), gridHeightPx(cfg, 32, 2));
        try testing.expectEqual(@as(u32, 1), gridHeightPx(cfg, 33, 2));
        try testing.expectEqual(@as(u32, 0), gridHeightPx(cfg, 0, 2));
        cfg.horizontal = false;
        try testing.expectEqual(@as(u32, 0), rowStripPx(cfg, 2));
        try testing.expectEqual(@as(u32, 600), gridHeightPx(cfg, 600, 2));
        cfg = .{ .enabled = false, .layout = layout, .horizontal = true };
        try testing.expectEqual(@as(u32, 0), rowStripPx(cfg, 2));
    }
}

test "a surface's grid is whole cells of what the strip leaves, at least one" {
    var cfg: Config = .{ .enabled = true, .layout = .column };
    // 800 px less the 32 px strip is 768 px: 76 cells of 10, 21 rows of 19.
    try testing.expectEqual(Grid{ .rows = 21, .cols = 76 }, gridFor(cfg, 800, 400, 10, 19, 2));
    try testing.expectEqual(Grid{ .rows = 1, .cols = 1 }, gridFor(cfg, 20, 5, 10, 19, 2));
    cfg.layout = .overlay;
    try testing.expectEqual(Grid{ .rows = 21, .cols = 80 }, gridFor(cfg, 800, 400, 10, 19, 2));
    // The horizontal bar's 32 px leave 368 px: 19 rows of 19.
    cfg.horizontal = true;
    try testing.expectEqual(Grid{ .rows = 19, .cols = 80 }, gridFor(cfg, 800, 400, 10, 19, 2));
    try testing.expectEqual(Grid{ .rows = 1, .cols = 2 }, gridFor(cfg, 20, 5, 10, 19, 2));
}

test "sizeFor is the smallest surface for a grid: one px less on either axis loses a cell" {
    const cfgs = [_]Config{
        .{ .enabled = true, .layout = .column, .horizontal = true },
        .{ .enabled = true, .layout = .overlay, .horizontal = true },
        .{ .enabled = true, .layout = .column },
        .{ .enabled = false },
    };
    for (cfgs) |cfg| for ([_]f32{ 1, 2 }) |scale| {
        const want: Grid = .{ .rows = 24, .cols = 80 };
        const size = sizeFor(cfg, want.rows, want.cols, 10, 19, scale);
        try testing.expectEqual([2]u32{ 800 + columnStripPx(cfg, scale), 24 * 19 + rowStripPx(cfg, scale) }, size);
        try testing.expectEqual(want, gridFor(cfg, size[0], size[1], 10, 19, scale));
        try testing.expectEqual(@as(u32, 79), gridFor(cfg, size[0] - 1, size[1], 10, 19, scale).cols);
        try testing.expectEqual(@as(u32, 23), gridFor(cfg, size[0], size[1] - 1, 10, 19, scale).rows);
    };
}

test "splitGridWidthPx: an overlay bar keeps the margins, a column bar stands beside the cards" {
    var cfg: Config = .{ .enabled = true, .layout = .overlay };
    try testing.expectEqual(@as(u32, 1000), splitGridWidthPx(cfg, 1000, 2, 12));
    // Scale 2: strip 32 px; the core's 12 px margin after the cards is given
    // back, so the cards end at 1000 - 32 = 968 and the track starts at 972.
    cfg.layout = .column;
    try testing.expectEqual(@as(u32, 1000 - 32 + 12), splitGridWidthPx(cfg, 1000, 2, 12));
    const g = geometry(.vertical, .{ .topline = 0, .botline = 10, .line_count = 100 }, plainArea(1000, 500, 2));
    try testing.expectEqual(@as(f32, 1000 - 32 + 4), g.track_left);
    cfg.enabled = false;
    try testing.expectEqual(@as(u32, 1000), splitGridWidthPx(cfg, 1000, 2, 12));
}

test "splitGridHeightPx: the horizontal bar stands under the cards, its strip off and the core's margin handed back" {
    var cfg: Config = .{ .enabled = true, .layout = .overlay, .horizontal = true };
    // The cards end at 500 - 32 = 468 and the track starts at 472.
    try testing.expectEqual(@as(u32, 500 - 32 + 12), splitGridHeightPx(cfg, 500, 2, 12));
    const g = geometry(.horizontal, sideways(0, 80, 200), Area.of(cfg, 1000, 500, 2));
    try testing.expectEqual(@as(f32, 500 - 32 + 4), g.track_top);
    cfg.horizontal = false;
    try testing.expectEqual(@as(u32, 500), splitGridHeightPx(cfg, 500, 2, 12));
}

test "the horizontal track lies in the bottom strip, as wide as the grid; the vertical one ends above it" {
    // Scale 1: both strips 16 px.
    const a = Area.of(both_cfg, 800, 604, 1);
    const h = geometry(.horizontal, sideways(0, 80, 200), a);
    try testing.expectEqual(@as(f32, 2), h.track_left);
    try testing.expectEqual(@as(f32, 800 - 16 - 2), h.track_right);
    try testing.expectEqual(@as(f32, 604 - 12 - 2), h.track_top);
    try testing.expectEqual(@as(f32, 604 - 2), h.track_bottom);
    const v = geometry(.vertical, sideways(0, 80, 200), a);
    try testing.expectEqual(@as(f32, 604 - 16 - 2), v.track_bottom);
    try testing.expectEqual(@as(f32, 800 - 12 - 2), v.track_left);
    // An overlay vertical bar leaves no column strip: the track runs on to
    // the right edge's margin.
    var overlay = both_cfg;
    overlay.layout = .overlay;
    try testing.expectEqual(@as(f32, 800 - 2), geometry(.horizontal, sideways(0, 80, 200), Area.of(overlay, 800, 604, 1)).track_right);
    // Without the horizontal bar the vertical track is the whole height's.
    overlay.horizontal = false;
    try testing.expectEqual(@as(f32, 604 - 2), geometry(.vertical, sideways(0, 80, 200), Area.of(overlay, 800, 604, 1)).track_bottom);
}

test "the horizontal knob spans the shown share of the longest line and reaches both ends of the track" {
    const a = Area.of(both_cfg, 800, 604, 1);
    // 80 of 200 columns: 0.4 of the 780 px track.
    const left = geometry(.horizontal, sideways(0, 80, 200), a);
    try testing.expect(left.scrollable);
    try testing.expectEqual(left.track_left, left.knob_start);
    try testing.expectApproxEqAbs(@as(f32, 312), left.knob_end - left.knob_start, 0.01);
    const right = geometry(.horizontal, sideways(120, 80, 200), a);
    try testing.expectApproxEqAbs(right.track_right, right.knob_end, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 312), right.knob_end - right.knob_start, 0.01);
    // Scrolled past the longest line: at the right end, inside the track.
    const past = geometry(.horizontal, sideways(150, 80, 200), a);
    try testing.expect(past.scrollable);
    try testing.expectApproxEqAbs(past.track_right, past.knob_end, 0.01);
    try testing.expect(past.knob_start >= past.track_left);
    // A long line against a narrow window: the knob is never under 20 pt.
    const long = geometry(.horizontal, sideways(0, 10, 100000), a);
    try testing.expectEqual(@as(f32, 20), long.knob_end - long.knob_start);
}

test "nothing scrolls sideways: the longest line fits, 'wrap', or a grid with no sideways view" {
    const a = Area.of(both_cfg, 800, 604, 1);
    for ([_]Viewport{ sideways(0, 80, 80), sideways(0, 80, 0), sideways(0, 0, 0), .{ .topline = 0, .botline = 30, .line_count = 300 } }) |vp| {
        const g = geometry(.horizontal, vp, a);
        try testing.expect(!g.scrollable);
        // The knob spans the track: the bar is hit in always mode only, and
        // a drag from there has no travel.
        try testing.expectEqual(g.track_left, g.knob_start);
        try testing.expectEqual(g.track_right, g.knob_end);
        try testing.expectEqual(Hit.knob, hitTest(g, true, 400, 596));
        try testing.expectEqual(Hit.none, hitTest(g, false, 400, 596));
        try testing.expectEqual(@as(?f32, null), dragRatio(g, 400, 0));
    }
}

test "a surface too small for a track has no knob to hit, and a short track's knob does not leave it" {
    // Scale 2: margins 4 px, strips 32 px. 30 px wide: the track would run
    // from 4 to 30 - 32 - 4.
    const tiny = Area.of(both_cfg, 30, 30, 2);
    for (axes) |axis| {
        const g = geometry(axis, sideways(40, 80, 200), tiny);
        try testing.expect(!g.scrollable);
        try testing.expectEqual(Hit.none, hitTest(g, true, 2, 28));
    }
    // 70 px wide: a 30 px track, shorter than the 40 px minimum knob.
    const short = geometry(.horizontal, sideways(40, 80, 200), Area.of(both_cfg, 70, 200, 2));
    try testing.expect(short.scrollable);
    try testing.expectEqual(short.track_left, short.knob_start);
    try testing.expectEqual(short.track_right, short.knob_end);
    try testing.expectEqual(@as(?f32, null), dragRatio(short, 20, 0));
}

test "a press finds the horizontal knob or the track left and right of it" {
    const g = geometry(.horizontal, sideways(60, 80, 200), Area.of(both_cfg, 800, 604, 1));
    const y = (g.track_top + g.track_bottom) / 2;
    try testing.expectEqual(Hit.knob, hitTest(g, false, (g.knob_start + g.knob_end) / 2, y));
    try testing.expectEqual(Hit.knob, hitTest(g, false, g.knob_start, y));
    try testing.expectEqual(Hit.knob, hitTest(g, false, g.knob_end, y));
    try testing.expectEqual(Hit.track_before, hitTest(g, false, g.knob_start - 5, y));
    try testing.expectEqual(Hit.track_after, hitTest(g, false, g.knob_end + 5, y));
    // The grid's last row above the strip, and the column strip's corner.
    try testing.expectEqual(Hit.none, hitTest(g, false, 400, g.track_top - 3));
    try testing.expectEqual(Hit.none, hitTest(g, false, 795, y));
}

test "pressAt: a bar takes its press, the strip swallows the rest, the grid keeps what is above" {
    const a = Area.of(both_cfg, 800, 604, 1);
    const vp = sideways(60, 80, 200);
    const h = geometry(.horizontal, vp, a);
    const v = geometry(.vertical, vp, a);
    const strip_y = (h.track_top + h.track_bottom) / 2;
    const knob_x = (h.knob_start + h.knob_end) / 2;
    const on_h = pressAt(both_cfg, vp, a, .{ true, true }, knob_x, strip_y);
    try testing.expectEqual(Axis.horizontal, on_h.bar.axis);
    try testing.expectEqual(Hit.knob, on_h.bar.hit);
    try testing.expectEqual(Hit.track_after, pressAt(both_cfg, vp, a, .{ true, true }, h.knob_end + 9, strip_y).bar.hit);
    const on_v = pressAt(both_cfg, vp, a, .{ true, true }, 790, (v.knob_start + v.knob_end) / 2);
    try testing.expectEqual(Axis.vertical, on_v.bar.axis);
    try testing.expectEqual(Hit.knob, on_v.bar.hit);
    // A faded-out bar takes nothing, but its strip is still not the grid's.
    try testing.expectEqual(Press.strip, pressAt(both_cfg, vp, a, .{ true, false }, knob_x, strip_y));
    try testing.expectEqual(Press.none, pressAt(both_cfg, vp, a, .{ false, true }, 790, 300));
    // The strip's margins, its corner under the column strip, its first px.
    try testing.expectEqual(Press.strip, pressAt(both_cfg, vp, a, .{ true, true }, knob_x, 603.5));
    try testing.expectEqual(Press.strip, pressAt(both_cfg, vp, a, .{ true, true }, 795, strip_y));
    try testing.expectEqual(Press.strip, pressAt(both_cfg, vp, a, .{ true, true }, 0, 604 - 16));
    // The last px of the grid above the strip.
    try testing.expectEqual(Press.none, pressAt(both_cfg, vp, a, .{ true, true }, 400, 604 - 16 - 0.5));
    // No view yet: no bar, the strip all the same.
    try testing.expectEqual(Press.strip, pressAt(both_cfg, null, a, .{ true, true }, knob_x, strip_y));
    try testing.expectEqual(Press.none, pressAt(both_cfg, null, a, .{ true, true }, 790, 300));
    // Nothing scrolls sideways: the strip, unless always-mode owns it.
    const still = sideways(0, 80, 80);
    try testing.expectEqual(Press.strip, pressAt(both_cfg, still, a, .{ true, true }, knob_x, strip_y));
    var always = both_cfg;
    always.show_mode = "always";
    try testing.expectEqual(Hit.knob, pressAt(always, still, a, .{ true, true }, knob_x, strip_y).bar.hit);
}

test "pressAt without the horizontal bar: no strip, and the bottom rows are the grid's" {
    const cfg: Config = .{ .enabled = true, .layout = .column };
    const a = Area.of(cfg, 800, 604, 1);
    const vp = sideways(60, 80, 200);
    try testing.expectEqual(Press.none, pressAt(cfg, vp, a, .{ true, true }, 400, 598));
    try testing.expectEqual(Press.none, pressAt(cfg, null, a, .{ true, true }, 400, 598));
    // The vertical track runs to the bottom margin.
    try testing.expectEqual(Axis.vertical, pressAt(cfg, vp, a, .{ true, true }, 790, 598).bar.axis);
}

test "a dragged knob names its place in the travel, and the horizontal one the leftcol there" {
    const vp = sideways(60, 80, 200);
    const g = geometry(.horizontal, vp, Area.of(both_cfg, 800, 604, 1));
    const knob_len = g.knob_end - g.knob_start;
    // Held 10 px into the knob.
    try testing.expectEqual(@as(?f32, 0), dragRatio(g, g.track_left + 10, 10));
    try testing.expectEqual(@as(?f32, 1), dragRatio(g, g.track_right - knob_len + 10, 10));
    try testing.expectEqual(@as(?f32, 0), dragRatio(g, -500, 10));
    try testing.expectEqual(@as(?f32, 1), dragRatio(g, 5000, 10));
    // Not moved: the knob names the view it is drawn for.
    const same = dragRatio(g, g.knob_start + 10, 10).?;
    try testing.expectEqual(Scroll{ .leftcol = 60 }, dragTarget(.horizontal, vp, same));
    try testing.expectEqual(Scroll{ .leftcol = 0 }, dragTarget(.horizontal, vp, 0));
    try testing.expectEqual(Scroll{ .leftcol = 120 }, dragTarget(.horizontal, vp, 1));
    // The vertical knob at the end of its travel: the last line at the bottom.
    const down = dragTarget(.vertical, .{ .topline = 0, .botline = 50, .line_count = 100 }, 1);
    try testing.expectEqual(@as(i64, 100), down.line.line);
    try testing.expect(down.line.use_bottom);
}

test "rects: whole px, the knob as thick as its track and at least one px long" {
    const a = Area.of(both_cfg, 800, 604, 1);
    const h = rects(geometry(.horizontal, sideways(0, 80, 200), a));
    try testing.expectEqual(RectPx{ .x = 2, .y = 590, .w = 780, .h = 12 }, h.track);
    try testing.expectEqual(RectPx{ .x = 2, .y = 590, .w = 312, .h = 12 }, h.knob);
    const v = rects(geometry(.vertical, .{ .topline = 0, .botline = 50, .line_count = 100 }, plainArea(800, 604, 1)));
    try testing.expectEqual(RectPx{ .x = 786, .y = 2, .w = 12, .h = 600 }, v.track);
    try testing.expectEqual(RectPx{ .x = 786, .y = 2, .w = 12, .h = 300 }, v.knob);
}

test "axisChanged: a sideways-only change is the horizontal bar's, a vertical one the vertical bar's" {
    const base = sideways(10, 80, 200);
    for (axes) |axis| {
        try testing.expect(axisChanged(axis, null, base));
        try testing.expect(!axisChanged(axis, base, base));
        var other_grid = base;
        other_grid.grid = 4;
        try testing.expect(axisChanged(axis, base, other_grid));
    }
    try testing.expect(axisChanged(.horizontal, base, sideways(11, 80, 200)));
    try testing.expect(axisChanged(.horizontal, base, sideways(10, 80, 201)));
    try testing.expect(!axisChanged(.vertical, base, sideways(11, 80, 200)));
    var down = base;
    down.topline = 5;
    down.botline = 35;
    try testing.expect(axisChanged(.vertical, base, down));
    try testing.expect(!axisChanged(.horizontal, base, down));
}
