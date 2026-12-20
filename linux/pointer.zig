//! The pointer over a surface: the cell a position names, the grid a held
//! press keeps addressing, and the state a gesture carries. No window system
//! here: main.zig feeds it the positions and buttons it gets.

const std = @import("std");
const core = @import("zonvie_core");
const clock = core.clock;
const rules = core.frontend_rules;
const App = @import("app.zig").App;
const transform = @import("transform.zig");
const layer_geom = @import("layer_geom.zig");
const overlay_layout = @import("overlay_layout.zig");
const trackpad = @import("trackpad.zig");
const gl_renderer = @import("renderer/gl_renderer.zig");
const core_timers = @import("core_timers.zig");
const applog = @import("app_log.zig");

/// One window's pointer: the surface it addresses and the press it is
/// tracking. The main window's lives in App.
pub const Pointer = struct {
    app: *App,
    /// 1 for the main window.
    surface_id: i64 = 1,
    /// Logical surface px of the last pointer motion; the wheel has no position.
    x: f64 = 0,
    y: f64 = 0,
    /// The buttons held since a press sent to Neovim, and the grid the
    /// claiming press chose.
    claim: rules.PressClaim = .{},
    press_grid_id: i64 = 1,
    drag_row: i32 = -1,
    drag_col: i32 = -1,
    /// The scrollbar took the held press; Neovim never saw it.
    bar_held: bool = false,
    /// The pointer shows the hand: the cell under it holds a URL.
    url_hand: bool = false,
    /// A left press on an ext UI panel, which Neovim never sees.
    panel_press: ?PanelPress = null,
    /// The message grid (-102 / -103) the pointer rests on, 0 for none.
    msg_hover: i64 = 0,
    /// Logical px of the pointer over the overlay panelHover watches (a
    /// popup's: its own area), null while it is elsewhere. Read again after
    /// every flush (refreshPanelHover): a panel opens, moves or closes under
    /// a pointer that sends no motion.
    hover_at: ?[2]f64 = null,
    /// The touchpad gesture and the wheel's fractional steps.
    scroll: trackpad.State = .{},
};

/// A left press held on a panel: on msg_show's close badge (a click
/// dismisses it on release over the badge), or dragging the cmdline or
/// msg_show.
pub const PanelPress = struct {
    kind: overlay_layout.Kind,
    badge: bool,
    /// Logical surface px of the press.
    x: f64,
    y: f64,
    /// The panel at the press, surface px.
    rect: overlay_layout.Rect,
    /// Past the threshold: the panel follows the pointer.
    moved: bool = false,
};

pub const Cell = struct { grid_id: i64, row: i32, col: i32 };

fn refreshGrids(app: *App, cp: *core.zonvie_core) void {
    var total: usize = 0;
    const n = core.zonvie_core_try_get_visible_grids_complete(cp, &app.pointer_grids, app.pointer_grids.len, &total);
    if (n >= 0) app.pointer_grids_len = @intCast(n);
}

/// Which of the core's two pixel -> grid 1 cell rules under split islands a
/// pointer event reads (include/zonvie_core.h). On the lattice they are one.
pub const CellRule = enum {
    /// A press, a wheel event, a hover: the cell that owns the pixel
    /// (zonvie_split_map_hit_cell_at). A card's pixels are its window's.
    hit,
    /// A drag in progress and its release: the pixel's position
    /// (zonvie_split_map_cell_at), where a separator's span is the gap and
    /// the paddings on both sides, wider than a cell, so the separator
    /// follows the pointer and stays under it.
    position,
};

/// Surface cell under logical surface px (x, y). On the main surface under
/// split islands, the cell the split map gives by `rule` (splitCell): by
/// either rule a gap is the separator or statusline cell that parts the
/// cards, so a press and drag there resize.
fn surfaceCell(app: *App, surface_id: i64, x: f64, y: f64, rule: CellRule) ?@TypeOf(transform.pxToCell(0, 0, 1, 1)) {
    app.mu.lockUncancelable(clock.io());
    const cw = app.cell_w_px;
    const ch = app.cell_h_px;
    const s: f64 = app.scale;
    const split = surface_id == 1 and app.splitActive();
    var cell: @TypeOf(transform.pxToCell(0, 0, 1, 1)) = undefined;
    if (split) cell = splitCell(&app.split.map, x * s, y * s, rule);
    app.mu.unlock(clock.io());
    if (cw == 0 or ch == 0) return null;
    if (split) return cell;
    return transform.pxToCell(x * s, y * s, cw, ch);
}

/// The grid 1 cell the split map gives device px (x, y) of the main view by
/// `rule`. Pure.
pub fn splitCell(map: *const core.SplitMap, x: f64, y: f64, rule: CellRule) @TypeOf(transform.pxToCell(0, 0, 1, 1)) {
    var row: i32 = 0;
    var col: i32 = 0;
    const xi: i32 = @intFromFloat(@floor(x));
    const yi: i32 = @intFromFloat(@floor(y));
    switch (rule) {
        .hit => core.zonvie_split_map_hit_cell_at(map, xi, yi, &row, &col),
        .position => core.zonvie_split_map_cell_at(map, xi, yi, &row, &col),
    }
    return .{ .row = row, .col = col };
}

/// How far around a grid's layer a pixel still names the layer's edge cell,
/// device px per side. Zero on the lattice: outside the layer the rows and
/// columns run on (a drag past a window's edge scrolls it).
pub const EdgePad = struct {
    left: f32 = 0,
    top: f32 = 0,
    right: f32 = 0,
    bottom: f32 = 0,

    /// Every pixel names a cell of the grid: the pixel of an event the core
    /// already gave to this grid (zonvie_core_resolve_pointer_px), which
    /// under split islands may lie anywhere in the window's card.
    pub const owned: EdgePad = .{ .left = std.math.inf(f32), .top = std.math.inf(f32), .right = std.math.inf(f32), .bottom = std.math.inf(f32) };
};

/// What gridCell does with a pixel outside the grid's layer.
const Edge = enum {
    /// The rows and columns run on, negative or past the end.
    run_on,
    /// A split window's card padding names the window's edge cell (cardPad);
    /// past the card, and for any other grid, as `run_on`. A drag in the
    /// grid a press chose: resting in the card it must not scroll the window.
    card,
    /// EdgePad.owned.
    owned,
};

/// The padding of window `grid_id`'s card in `map`: the pixels around its
/// layer that are drawn as its card. None below a window whose statusline
/// row is in the card (the row is right under the grid), and none for a grid
/// that is not a window of the map (a float). Pure.
pub fn cardPad(map: *const core.SplitMap, grid_id: i64) EdgePad {
    const pad_x: f32 = @floatFromInt(@max(0, map.x.boundary_step_px - map.x.edge_step_px));
    const pad_y: f32 = @floatFromInt(@max(0, map.y.boundary_step_px - map.y.edge_step_px));
    for (map.windows[0..@min(map.len, map.windows.len)]) |w| {
        if (w.grid_id != grid_id) continue;
        return .{ .left = pad_x, .top = pad_y, .right = pad_x, .bottom = if (w.status != 0) 0 else pad_y };
    }
    return .{};
}

/// Layer-local `local_px` on one axis of a layer `extent_px` long, with a
/// pixel less than `before_px` ahead of the layer or `after_px` past it
/// moved to the layer's first or last pixel. Pure.
/// Post: a pixel inside the layer, or farther out than the pad, is unchanged.
pub fn snapIntoLayer(local_px: f32, extent_px: u32, before_px: f32, after_px: f32) f32 {
    const extent: f32 = @floatFromInt(extent_px);
    if (local_px < 0) return if (-local_px <= before_px) 0 else local_px;
    if (local_px >= extent) return if (local_px - extent < after_px) @max(0, extent - 1) else local_px;
    return local_px;
}

/// The cell logical surface px (x, y) names in `grid_id`, by the core's rule:
/// where the grid's committed layer sits and the sub-row ease the last frame
/// drew it with. Outside the layer by `edge`. Null when the surface has no
/// layer for the grid.
fn gridCell(p: *Pointer, grid_id: i64, x: f64, y: f64, edge: Edge) ?Cell {
    const app = p.app;
    // The ext UI grids are overlays this frontend places, not layers.
    if (grid_id <= 0) return null;
    var geom: core.pointer_target.GridGeometry = undefined;
    var local: [2]f32 = undefined;
    var ease_px: f32 = 0;
    var pad: EdgePad = .{};
    {
        app.mu.lockUncancelable(clock.io());
        defer app.mu.unlock(clock.io());
        if (app.cell_w_px == 0 or app.cell_h_px == 0) return null;
        const layer = for (app.surface.committedSurfaceLayers(p.surface_id)) |l| {
            if (l.grid_id == grid_id) break l;
        } else return null;
        const s: f64 = app.scale;
        local = .{
            @floatCast(x * s - @as(f64, @floatFromInt(layer.x_px))),
            @floatCast(y * s - @as(f64, @floatFromInt(layer.y_px))),
        };
        pad = switch (edge) {
            .run_on => .{},
            .card => if (p.surface_id == 1 and app.splitActive()) cardPad(&app.split.map, grid_id) else .{},
            .owned => EdgePad.owned,
        };
        // The grid's own cell and box when it is drawn in its own font, as
        // the painter places it (windows/input.zig gridCellAt).
        const g = layer_geom.Geom.of(layer, app.surface.gridFont(grid_id), app.cell_w_px, app.cell_h_px);
        geom = .{
            .cell_w_px = g.cell_w_px,
            .cell_h_px = g.row_h_px,
            .extent_w_px = g.widthPx(),
            .extent_h_px = g.heightPx(),
            .rows = @intCast(layer.rows),
            .cols = @intCast(layer.cols),
        };
        if (app.surface.gridEase(grid_id)) |e| {
            if (e.easing) ease_px = e.offset_px;
        }
    }
    for (app.pointer_grids[0..app.pointer_grids_len]) |g| {
        if (g.grid_id != grid_id) continue;
        geom.margin_top = g.margin_top;
        geom.margin_bottom = g.margin_bottom;
        break;
    }
    const lx = snapIntoLayer(local[0], geom.extent_w_px, pad.left, pad.right);
    const ly = snapIntoLayer(local[1], geom.extent_h_px, pad.top, pad.bottom);
    const hit = core.pointer_target.cellInGridEased(lx, ly, ease_px, geom);
    return .{ .grid_id = grid_id, .row = hit.row, .col = hit.col };
}

/// The surface's own root grid takes a position no grid claims. Only a drag
/// keeps a cell above or left of its first: Neovim scrolls a drag selection
/// by how far past the edge it is, and "row 0" would stop that scroll.
fn rootCell(p: *Pointer, x: f64, y: f64, allow_negative: bool, rule: CellRule) ?Cell {
    // Under split islands grid 1 is off its lattice: the split map names
    // its cell by `rule` (surfaceCell).
    const split = p.surface_id == 1 and splitActive(p.app);
    const lattice = if (split) null else gridCell(p, p.surface_id, x, y, .run_on);
    const c = lattice orelse blk: {
        const sc = surfaceCell(p.app, p.surface_id, x, y, rule) orelse return null;
        break :blk Cell{ .grid_id = p.surface_id, .row = sc.row, .col = sc.col };
    };
    if (allow_negative) return c;
    return .{ .grid_id = p.surface_id, .row = @max(0, c.row), .col = @max(0, c.col) };
}

/// On a miss the surface's own root grid takes the position.
fn splitActive(app: *App) bool {
    app.mu.lockUncancelable(clock.io());
    defer app.mu.unlock(clock.io());
    return app.splitActive();
}

/// The grid and cell a press, a wheel event or a hover at logical surface px
/// (x, y) addresses: the pixel's owner (CellRule.hit).
/// Post under split islands: the cell lies inside the grid. A pixel of a
/// window's card outside its layer (the padding) names the window's edge
/// cell, never a row or column past it, which Neovim reads as a drag past
/// the window and scrolls.
pub fn resolve(p: *Pointer, cp: *core.zonvie_core, x: f64, y: f64, require_scrollable: c_int) ?Cell {
    const app = p.app;
    const c = surfaceCell(app, p.surface_id, x, y, .hit) orelse return null;
    refreshGrids(app, cp);
    var hit: core.zonvie_pointer_hit = undefined;
    var split = false;
    // Under split islands a float is hit by the rect it is drawn in, which
    // over a gap is off the map's cells, and a window by its card
    // (zonvie_core_resolve_pointer_px).
    const found = blk: {
        if (p.surface_id == 1) {
            app.mu.lockUncancelable(clock.io());
            defer app.mu.unlock(clock.io());
            if (app.splitActive()) {
                split = true;
                const s: f64 = app.scale;
                break :blk core.zonvie_core_resolve_pointer_px(&app.pointer_grids, app.pointer_grids_len, p.surface_id, &app.split.map, @intFromFloat(@floor(x * s)), @intFromFloat(@floor(y * s)), app.cell_w_px, app.cell_h_px, require_scrollable, &hit);
            }
        }
        break :blk core.zonvie_core_resolve_pointer_grid(&app.pointer_grids, app.pointer_grids_len, p.surface_id, c.row, c.col, require_scrollable, &hit);
    };
    if (found != 0) {
        if (hit.grid_id == p.surface_id) return rootCell(p, x, y, false, .hit);
        return gridCell(p, hit.grid_id, x, y, if (split) .owned else .run_on) orelse .{ .grid_id = hit.grid_id, .row = hit.row, .col = hit.col };
    }
    return rootCell(p, x, y, false, .hit);
}

/// Rebases a surface position into the grid the press chose, so a drag that
/// leaves a float keeps addressing it: the cell of a drag in progress and of
/// its release (CellRule.position on grid 1).
pub fn inPressGrid(p: *Pointer, x: f64, y: f64, allow_negative: bool) ?Cell {
    if (p.press_grid_id != p.surface_id) {
        if (gridCell(p, p.press_grid_id, x, y, .card)) |c| return c;
    }
    return rootCell(p, x, y, allow_negative, .position);
}

// =========================================================================
// The ext UI panels drawn in the view
// =========================================================================

const panel_drag_threshold = 3.0;

/// The panels drawn on the view and what placed them. Caller holds App.mu.
fn surfacePanels(p: *const Pointer) ?struct { rects: [4]?overlay_layout.Rect, in: overlay_layout.Inputs } {
    const app = p.app;
    if (app.drawable_w_px == 0 or app.cell_w_px == 0 or app.cell_h_px == 0) return null;
    // Laid out at the size of the surface the pointer is on, as it is drawn.
    const size: [2]u32 = if (p.surface_id == 1) .{ app.drawable_w_px, app.drawable_h_px } else if (app.ext_windows.get(p.surface_id)) |w| blk: {
        const v = @import("ext_window.zig").view(w);
        break :blk .{ v.w_px, v.h_px };
    } else return null;
    if (size[0] == 0 or size[1] == 0) return null;
    const in = gl_renderer.overlayInputs(app, p.surface_id, size[0], size[1]);
    return .{ .rects = overlay_layout.place(&app.overlays, in), .in = in };
}

/// A main-window position on a panel, surface px, with what placed it.
pub const PanelHit = struct {
    kind: overlay_layout.Kind,
    rect: overlay_layout.Rect,
    in: overlay_layout.Inputs,
    x_px: i32,
    y_px: i32,

    pub fn onBadge(self: PanelHit) bool {
        const b = overlay_layout.closeBadgeRect(self.kind, self.rect, self.in.scale) orelse return false;
        return overlay_layout.contains(b, self.x_px, self.y_px);
    }

    /// The panel grid's cell under the position.
    pub fn cell(self: PanelHit) Cell {
        const rc = overlay_layout.panelCell(self.kind, self.rect, self.x_px, self.y_px, self.in);
        return .{ .grid_id = overlay_layout.gridId(self.kind), .row = rc[0], .col = rc[1] };
    }
};

/// The panel at logical px (x, y) of the view, by the layout its frames are
/// drawn with; null elsewhere.
pub fn panelAt(p: *const Pointer, x: f64, y: f64) ?PanelHit {
    const app = p.app;
    app.mu.lockUncancelable(clock.io());
    defer app.mu.unlock(clock.io());
    const panels = surfacePanels(p) orelse return null;
    const rects = panels.rects;
    const xp: i32 = @intFromFloat(@floor(x * app.scale));
    const yp: i32 = @intFromFloat(@floor(y * app.scale));
    const kind = overlay_layout.hit(&rects, xp, yp) orelse return null;
    return .{ .kind = kind, .rect = rects[@intFromEnum(kind)].?, .in = panels.in, .x_px = xp, .y_px = yp };
}

/// A press on a panel. Every button is swallowed: the core refuses buttons
/// on its own grids (pointer_target.buttonReachesNeovim), and neither macOS
/// nor Windows selects a popupmenu item on a click. A left press with no
/// editor button held may close msg_show by its badge or drag the cmdline or
/// msg_show.
pub fn pressPanel(p: *Pointer, h: PanelHit, left: bool, x: f64, y: f64) void {
    if (!left or p.claim.held_mask != 0 or p.panel_press != null) return;
    const badge = h.onBadge();
    if (!badge and h.kind != .cmdline and h.kind != .msg_show) return;
    p.panel_press = .{ .kind = h.kind, .badge = badge, .x = x, .y = y, .rect = h.rect };
}

/// The left button let go of a panel press: a badge click dismisses
/// msg_show when it ends on the badge too.
pub fn releasePanel(p: *Pointer, pp: PanelPress, x: f64, y: f64) void {
    if (!pp.badge) return;
    const h = panelAt(p, x, y) orelse return;
    if (h.kind != .msg_show or !h.onBadge()) return;
    const cp = p.app.corep orelse return;
    core.zonvie_core_dismiss_msg_show(cp);
    core_timers.scheduleMsg(p.app);
}

/// Moves the dragged panel with the pointer once it is past the threshold.
/// The first real move pins msg_show until it closes
/// (MsgShowChrome.dragEnded), as Windows' WM_MOVING does; the cmdline keeps
/// its spot for the session.
pub fn dragPanel(p: *Pointer, pp: *PanelPress, x: f64, y: f64) void {
    const dx = x - pp.x;
    const dy = y - pp.y;
    if (!pp.moved and @abs(dx) < panel_drag_threshold and @abs(dy) < panel_drag_threshold) return;
    const app = p.app;
    if (!pp.moved) @import("panel_popup.zig").beginDrag(app, pp.kind);
    pp.moved = true;
    {
        app.mu.lockUncancelable(clock.io());
        defer app.mu.unlock(clock.io());
        var r = pp.rect;
        r.x += @intFromFloat(@round(dx * app.scale));
        r.y += @intFromFloat(@round(dy * app.scale));
        switch (pp.kind) {
            .cmdline => {
                app.cmdline_user = r;
                app.cmdline_user_surface = p.surface_id;
            },
            .msg_show => {
                app.msg_show_user = .{ r.x, r.y };
                app.msg_chrome.dragEnded(true);
            },
            .popupmenu, .msg_history => unreachable,
        }
    }
    app.queueRenderAll();
    // The copy button travels with its panel, and so does its popup.
    @import("shell.zig").rebuild(app, true);
    @import("panel_popup.zig").update(app);
}

/// The pointer over the view (logical px), or gone when null: the message
/// panel it rests on stops its auto-hide countdown
/// (zonvie_core_set_msg_hover) and msg_show shows its close badge.
pub fn panelHover(p: *Pointer, at: ?[2]f64) void {
    const app = p.app;
    const h: ?PanelHit = if (at) |pt| panelAt(p, pt[0], pt[1]) else null;
    const grid: i64 = if (h) |v| switch (v.kind) {
        .msg_show, .msg_history => overlay_layout.gridId(v.kind),
        else => 0,
    } else 0;
    const on_show = if (h) |v| v.kind == .msg_show else false;
    const on_badge = if (h) |v| v.onBadge() else false;
    app.mu.lockUncancelable(clock.io());
    const badge_changed = app.msg_chrome.pointer(on_show, on_badge);
    app.mu.unlock(clock.io());
    if (grid != p.msg_hover) if (app.corep) |cp| {
        if (p.msg_hover != 0) core.zonvie_core_set_msg_hover(cp, p.msg_hover, 0);
        if (grid != 0) core.zonvie_core_set_msg_hover(cp, grid, 1);
        p.msg_hover = grid;
        // What the GUI harness reads the hover from.
        applog.appLog("[msg_hover] surface={d} grid={d}\n", .{ p.surface_id, grid });
        // Both transitions move the earliest deadline (zonvie_core.h).
        core_timers.scheduleMsg(app);
    };
    // Last: a popup's draw dispatches the pointer events queued behind this
    // one, which come back here, and the hover they set must not be undone
    // by this call's.
    if (badge_changed) app.queueRenderAll();
}

/// The pointer is off the view.
pub fn panelLeft(p: *Pointer) void {
    p.hover_at = null;
    panelHover(p, null);
}

/// The panel hover again where the pointer rests: a flush can open a message
/// under a still pointer or close the one it held. Main thread.
pub fn refreshPanelHover(app: *App) void {
    const p = &app.pointer;
    const at = p.hover_at orelse return;
    panelHover(p, at);
}

test "splitCell: the split map's cell, a boundary's whole step naming the boundary cell" {
    var map = std.mem.zeroes(core.SplitMap);
    map.x = .{ .origin_px = 24, .cell_px = 10, .boundary_step_px = 36, .edge_step_px = 24 };
    map.y = .{ .origin_px = 24, .cell_px = 20, .boundary_step_px = 36, .edge_step_px = 24 };
    // A separator column at col 40 (its cell becomes the gap: step 36).
    map.x.len = 1;
    map.x.buf[0] = .{ .cell = 40, .kind = .replace };
    try std.testing.expectEqual(@as(i32, 0), splitCell(&map, 24, 24, .position).col);
    try std.testing.expectEqual(@as(i32, 39), splitCell(&map, 24 + 395, 24, .position).col);
    // Anywhere in the gap: the separator, so a drag there resizes.
    try std.testing.expectEqual(@as(i32, 40), splitCell(&map, 24 + 400 + 30, 24, .position).col);
    try std.testing.expectEqual(@as(i32, 41), splitCell(&map, 24 + 400 + 36, 24, .position).col);
    try std.testing.expectEqual(@as(i32, 2), splitCell(&map, 30, 24 + 45, .position).row);
}

/// Two windows side by side at a 20 x 40 px cell, margin 12, padding 12,
/// gap 16: grid 2 (40 columns, its statusline in the card) left of the
/// separator column 40, grid 3 (40 columns, no statusline) right of it.
fn testSplitMap() core.SplitMap {
    const si = core.split_islands;
    const splits = [_]si.SplitRect{
        .{ .grid_id = 2, .row = 0, .col = 0, .rows = 10, .cols = 40, .has_status = true },
        .{ .grid_id = 3, .row = 0, .col = 41, .rows = 11, .cols = 40, .has_status = false },
    };
    const l = si.layout(&splits, 12, 81, .{ .cell_w_px = 20, .cell_h_px = 40, .margin_px = 12, .padding_px = 12, .gap_px = 16 }, .{}) catch unreachable;
    return si.toMap(&l, &splits, 12, 81);
}

test "CellRule: a card's padding is its window's for a press, the separator's for a drag; the gap is the separator's for both" {
    const map = testSplitMap();
    const left = map.windows[0];
    const right = map.windows[1];
    const left_end: f64 = @floatFromInt(left.grid_x_px + 40 * 20);
    const right_x: f64 = @floatFromInt(right.grid_x_px);
    const y: f64 = @floatFromInt(left.grid_y_px + 3 * 40 + 5);
    try std.testing.expectEqual(left_end + 12 + 16 + 12, right_x);
    const cols = struct {
        fn at(m: *const core.SplitMap, x: f64, py: f64) [2]i32 {
            return .{ splitCell(m, x, py, .hit).col, splitCell(m, x, py, .position).col };
        }
    }.at;
    // In a grid the two rules are one.
    try std.testing.expectEqual([2]i32{ 39, 39 }, cols(&map, left_end - 1, y));
    try std.testing.expectEqual([2]i32{ 41, 41 }, cols(&map, right_x, y));
    // The left card's right padding, first and last pixel.
    try std.testing.expectEqual([2]i32{ 39, 40 }, cols(&map, left_end, y));
    try std.testing.expectEqual([2]i32{ 39, 40 }, cols(&map, left_end + 11, y));
    // The gap, first and last pixel: a press there starts the resize the
    // drag continues.
    try std.testing.expectEqual([2]i32{ 40, 40 }, cols(&map, left_end + 12, y));
    try std.testing.expectEqual([2]i32{ 40, 40 }, cols(&map, left_end + 27, y));
    // The right card's left padding.
    try std.testing.expectEqual([2]i32{ 41, 40 }, cols(&map, left_end + 28, y));
    try std.testing.expectEqual([2]i32{ 41, 40 }, cols(&map, right_x - 1, y));
    // The row is the window's by both rules.
    try std.testing.expectEqual(@as(i32, 3), splitCell(&map, right_x - 1, y, .hit).row);
    try std.testing.expectEqual(@as(i32, 3), splitCell(&map, right_x - 1, y, .position).row);
}

test "cardPad: the card's padding around a window's layer, none under an in-card statusline, none for a float" {
    const map = testSplitMap();
    try std.testing.expectEqual(EdgePad{ .left = 12, .top = 12, .right = 12, .bottom = 0 }, cardPad(&map, 2));
    try std.testing.expectEqual(EdgePad{ .left = 12, .top = 12, .right = 12, .bottom = 12 }, cardPad(&map, 3));
    try std.testing.expectEqual(EdgePad{}, cardPad(&map, 9));
}

test "snapIntoLayer: the pad names the layer's edge cell, past it the lattice runs on" {
    const cellOf = struct {
        // A layer of 40 columns of 20 px.
        fn col(local_px: f32, before_px: f32, after_px: f32) i32 {
            const x = snapIntoLayer(local_px, 800, before_px, after_px);
            return core.pointer_target.cellInGrid(x, 0, 20, 40, 800, 400).col;
        }
    }.col;
    // Inside the layer nothing moves.
    try std.testing.expectEqual(@as(f32, 0), snapIntoLayer(0, 800, 12, 12));
    try std.testing.expectEqual(@as(f32, 799), snapIntoLayer(799, 800, 12, 12));
    // On the lattice (no pad) the columns run on either side.
    try std.testing.expectEqual(@as(i32, -1), cellOf(-1, 0, 0));
    try std.testing.expectEqual(@as(i32, 40), cellOf(800, 0, 0));
    // A card's padding of 12 px: the edge cell; the gap past it runs on.
    try std.testing.expectEqual(@as(i32, 0), cellOf(-1, 12, 12));
    try std.testing.expectEqual(@as(i32, 0), cellOf(-12, 12, 12));
    try std.testing.expectEqual(@as(i32, -1), cellOf(-13, 12, 12));
    try std.testing.expectEqual(@as(i32, 39), cellOf(800, 12, 12));
    try std.testing.expectEqual(@as(i32, 39), cellOf(811, 12, 12));
    try std.testing.expectEqual(@as(i32, 40), cellOf(812, 12, 12));
    // A pixel the core gave to the grid: always a cell of it.
    const o = EdgePad.owned;
    try std.testing.expectEqual(@as(i32, 0), cellOf(-5000, o.left, o.right));
    try std.testing.expectEqual(@as(i32, 39), cellOf(5000, o.left, o.right));
}
