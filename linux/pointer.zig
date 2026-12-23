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
    /// Split islands: the drag the claiming press began on grid 1
    /// (rootDragBegin), all zero for any other press.
    press_drag: core.split_islands.Drag = .{},
    drag_row: i32 = -1,
    drag_col: i32 = -1,
    /// The scrollbar took the held press; Neovim never saw it.
    bar_held: bool = false,
    /// The buttons down on this surface, whoever took the press: bit n is
    /// evdev code BTN_LEFT + n. A leave empties it, since a press that hands
    /// the pointer to the compositor (a window move) gets no release.
    buttons_down: u8 = 0,
    /// The shape the pointer shows over the editor: the hand where the cell
    /// under it holds a URL, a resize arrow over a split islands divider.
    cursor: EditorCursor = .text,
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

/// What the pointer shows over the editor's grids. The frontend's own
/// regions (the chrome, the window's edges) set their shapes themselves.
pub const EditorCursor = enum {
    text,
    /// Over a cell whose highlight carries a URL.
    hand,
    /// Split islands: over a separator column, or dragging one.
    col_resize,
    /// Split islands: over a statusline or a separator row, or dragging one.
    row_resize,

    /// The shape for a split islands divider (core.split_islands.Divider),
    /// null for none. Pure.
    pub fn ofDivider(d: core.split_islands.Divider) ?EditorCursor {
        return switch (d) {
            .none => null,
            .cols => .col_resize,
            .rows => .row_resize,
        };
    }

    /// The divider this shape stands for; none for the text and the hand.
    pub fn divider(self: EditorCursor) core.split_islands.Divider {
        return switch (self) {
            .text, .hand => .none,
            .col_resize => .cols,
            .row_resize => .rows,
        };
    }

    /// As a wp_cursor_shape_device_v1.shape. Pure.
    pub fn shape(self: EditorCursor) c_int {
        return switch (self) {
            .text => 9,
            .hand => 4,
            .col_resize => 30,
            .row_resize => 31,
        };
    }
};

test "EditorCursor: a divider's shape is its resize arrow, and names the divider back" {
    try std.testing.expectEqual(@as(?EditorCursor, null), EditorCursor.ofDivider(.none));
    try std.testing.expectEqual(@as(c_int, 30), EditorCursor.ofDivider(.cols).?.shape());
    try std.testing.expectEqual(@as(c_int, 31), EditorCursor.ofDivider(.rows).?.shape());
    try std.testing.expectEqual(@as(c_int, 9), EditorCursor.text.shape());
    try std.testing.expectEqual(@as(c_int, 4), EditorCursor.hand.shape());
    for ([_]core.split_islands.Divider{ .cols, .rows }) |d| try std.testing.expectEqual(d, EditorCursor.ofDivider(d).?.divider());
    try std.testing.expectEqual(core.split_islands.Divider.none, EditorCursor.hand.divider());
}

/// The divider the press this pointer holds drags, until its release; none
/// with no press held and for a press that moves none. Pure.
pub fn heldDivider(p: *const Pointer) core.split_islands.Divider {
    if (p.claim.owner == 0) return .none;
    return core.split_islands.dragDivider(p.press_drag);
}

fn refreshGrids(app: *App, cp: *core.zonvie_core) void {
    var total: usize = 0;
    const n = core.zonvie_core_try_get_visible_grids_complete(cp, &app.pointer_grids, app.pointer_grids.len, &total);
    if (n >= 0) app.pointer_grids_len = @intCast(n);
}

/// Which of the core's two pixel -> grid 1 cell rules under split islands a
/// pointer event reads (include/zonvie_core.h). On the lattice they are one.
pub const CellRule = union(enum) {
    /// A press, a wheel event, a hover: the cell that owns the pixel
    /// (zonvie_split_map_hit_cell_at). A card's pixels are its window's.
    hit,
    /// A drag in progress and its release, with the drag its press began
    /// (rootDragBegin): zonvie_split_map_drag_cell_at. A pressed separator
    /// or statusline moves a cell per cell the pointer has travelled; any
    /// other cell, and every cell of an all-zero drag, is the pixel's
    /// position (zonvie_split_map_cell_at).
    position: core.split_islands.Drag,
};

/// The drag a press at logical surface px (x, y) that chose `grid_id` begins
/// under split islands (zonvie_split_map_drag_begin); all zero for a press on
/// any grid but the main surface's root, and on the lattice.
pub fn rootDragBegin(p: *Pointer, grid_id: i64, x: f64, y: f64) core.split_islands.Drag {
    var drag: core.split_islands.Drag = .{};
    if (grid_id != p.surface_id or p.surface_id != 1) return drag;
    const app = p.app;
    app.mu.lockUncancelable(clock.io());
    defer app.mu.unlock(clock.io());
    if (!app.splitActive()) return drag;
    const s: f64 = app.scale;
    core.zonvie_split_map_drag_begin(&app.split.map, @intFromFloat(@floor(x * s)), @intFromFloat(@floor(y * s)), &drag);
    return drag;
}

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
        .position => |drag| core.zonvie_split_map_drag_cell_at(map, &drag, xi, yi, &row, &col),
    }
    return .{ .row = row, .col = col };
}

/// Which pointer event reads a split window's cell
/// (zonvie_split_map_window_pointer_px): `.owned` a press, a wheel event or
/// a hover the core's hit test gave to the grid, `.drag` a drag in the grid
/// a press chose and its release.
pub const PointerRule = core.split_islands.PointerRule;

/// The layer-local device px to read grid `grid_id`'s cell at, for a pointer
/// at device px (`x_px`, `y_px`) of the main view laid out by `split`, the
/// grid's layer at `origin_px`. The core's rule
/// (zonvie_split_map_window_pointer_px) is asked at the pixel the pointer is
/// in. Pure.
/// Post, each axis on its own:
///   - where the core moves the pixel (onto the grid's edge, off the card's
///     padding or stretched slack): the moved pixel, layer-local;
///   - where it does not, and for a grid that is no window of the map (a
///     float): the pointer's own fractional position, layer-local, so the
///     rows and columns run on outside the layer and a scroll ease reads the
///     same sub-pixel as on the lattice.
pub fn windowLocalPx(split: *const core.split_plan.State, grid_id: i64, rule: PointerRule, x_px: f64, y_px: f64, origin_px: [2]i32) [2]f32 {
    var local: [2]f32 = .{
        @floatCast(x_px - @as(f64, @floatFromInt(origin_px[0]))),
        @floatCast(y_px - @as(f64, @floatFromInt(origin_px[1]))),
    };
    const at: [2]i32 = .{ @intFromFloat(@floor(x_px)), @intFromFloat(@floor(y_px)) };
    var read = at;
    if (core.zonvie_split_map_window_pointer_px(&split.map, &split.cards, split.len, grid_id, @intFromEnum(rule), at[0], at[1], &read[0], &read[1]) == 0) return local;
    for (&local, at, read, origin_px) |*l, a, r, o| {
        if (r != a) l.* = @floatFromInt(r - o);
    }
    return local;
}

/// Layer-local `local_px` on one axis of a layer `extent_px` long, moved to
/// the layer's first or last pixel when it lies outside. Pure.
/// Post: a pixel inside the layer is unchanged.
pub fn clampIntoLayer(local_px: f32, extent_px: u32) f32 {
    const extent: f32 = @floatFromInt(extent_px);
    if (local_px < 0) return 0;
    if (local_px >= extent) return @max(0, extent - 1);
    return local_px;
}

/// The cell logical surface px (x, y) names in `grid_id`, by the core's rule:
/// where the grid's committed layer sits and the sub-row ease the last frame
/// drew it with. Null when the surface has no layer for the grid.
///
/// `rule` is the event's under split islands, null for one that reads the
/// layer alone. Outside the layer the rows and columns run on, negative or
/// past the end, except, on the main surface under split islands:
///   - `.drag`: on the padding or stretched slack of the window's card the
///     cell is the window's edge cell (windowLocalPx), so a drag resting in
///     the card does not scroll the window;
///   - `.owned`: the cell lies inside the grid. A window owns its whole card
///     (windowLocalPx), and any grid the hit test named, a float too, is
///     read inside the layer drawn now: the hit is from the grid snapshot,
///     which a commit can be a frame ahead of or behind.
fn gridCell(p: *Pointer, grid_id: i64, x: f64, y: f64, rule: ?PointerRule) ?Cell {
    const app = p.app;
    // The ext UI grids are overlays this frontend places, not layers.
    if (grid_id <= 0) return null;
    var geom: core.pointer_target.GridGeometry = undefined;
    var local: [2]f32 = undefined;
    var ease_px: f32 = 0;
    var owned = false;
    {
        app.mu.lockUncancelable(clock.io());
        defer app.mu.unlock(clock.io());
        if (app.cell_w_px == 0 or app.cell_h_px == 0) return null;
        const layer = for (app.surface.committedSurfaceLayers(p.surface_id)) |l| {
            if (l.grid_id == grid_id) break l;
        } else return null;
        const s: f64 = app.scale;
        const split_rule: ?PointerRule = if (p.surface_id == 1 and app.splitActive()) rule else null;
        if (split_rule) |r| {
            local = windowLocalPx(&app.split, grid_id, r, x * s, y * s, .{ layer.x_px, layer.y_px });
            owned = r == .owned;
        } else local = .{
            @floatCast(x * s - @as(f64, @floatFromInt(layer.x_px))),
            @floatCast(y * s - @as(f64, @floatFromInt(layer.y_px))),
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
    if (owned) local = .{ clampIntoLayer(local[0], geom.extent_w_px), clampIntoLayer(local[1], geom.extent_h_px) };
    const hit = core.pointer_target.cellInGridEased(local[0], local[1], ease_px, geom);
    return .{ .grid_id = grid_id, .row = hit.row, .col = hit.col };
}

/// The surface's own root grid takes a position no grid claims. Only a drag
/// keeps a cell above or left of its first: Neovim scrolls a drag selection
/// by how far past the edge it is, and "row 0" would stop that scroll.
fn rootCell(p: *Pointer, x: f64, y: f64, allow_negative: bool, rule: CellRule) ?Cell {
    // Under split islands grid 1 is off its lattice: the split map names
    // its cell by `rule` (surfaceCell).
    const split = p.surface_id == 1 and splitActive(p.app);
    const lattice = if (split) null else gridCell(p, p.surface_id, x, y, null);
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
        return gridCell(p, hit.grid_id, x, y, if (split) .owned else null) orelse .{ .grid_id = hit.grid_id, .row = hit.row, .col = hit.col };
    }
    return rootCell(p, x, y, false, .hit);
}

/// Rebases a surface position into the grid the press chose, so a drag that
/// leaves a float keeps addressing it: the cell of a drag in progress and of
/// its release (CellRule.position on grid 1).
pub fn inPressGrid(p: *Pointer, x: f64, y: f64, allow_negative: bool) ?Cell {
    if (p.press_grid_id != p.surface_id) {
        if (gridCell(p, p.press_grid_id, x, y, .drag)) |c| return c;
    }
    return rootCell(p, x, y, allow_negative, .{ .position = p.press_drag });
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
    try std.testing.expectEqual(@as(i32, 0), splitCell(&map, 24, 24, .{ .position = .{} }).col);
    try std.testing.expectEqual(@as(i32, 39), splitCell(&map, 24 + 395, 24, .{ .position = .{} }).col);
    // Anywhere in the gap: the separator, so a drag there resizes.
    try std.testing.expectEqual(@as(i32, 40), splitCell(&map, 24 + 400 + 30, 24, .{ .position = .{} }).col);
    try std.testing.expectEqual(@as(i32, 41), splitCell(&map, 24 + 400 + 36, 24, .{ .position = .{} }).col);
    try std.testing.expectEqual(@as(i32, 2), splitCell(&map, 30, 24 + 45, .{ .position = .{} }).row);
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
            return .{ splitCell(m, x, py, .hit).col, splitCell(m, x, py, .{ .position = .{} }).col };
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
    try std.testing.expectEqual(@as(i32, 3), splitCell(&map, right_x - 1, y, .{ .position = .{} }).row);
}

/// The committed split state of `splits` at a 20 x 40 px cell, margin 12,
/// padding 12, gap 16, the right cards stretched to a drawable `slack_w_px`
/// wider than the layout needs.
fn testSplitState(splits: []const core.split_islands.SplitRect, grid_rows: u32, grid_cols: u32, slack_w_px: i32) core.split_plan.State {
    const si = core.split_islands;
    const m: si.Metrics = .{ .cell_w_px = 20, .cell_h_px = 40, .margin_px = 12, .padding_px = 12, .gap_px = 16 };
    var l = si.layout(splits, grid_rows, grid_cols, m, .{}) catch unreachable;
    si.stretchRightEdge(&l, splits, grid_cols, l.x.extentPx(grid_cols, l.end_w_px) + slack_w_px, m, .{});
    const map = si.toMap(&l, splits, grid_rows, grid_cols);
    var cards: [core.split_plan.max_cards]core.Card = undefined;
    for (l.cards(), 0..) |c, i| cards[i] = .{ .grid_id = c.grid_id, .x_px = c.x_px, .y_px = c.y_px, .w_px = c.w_px, .h_px = c.h_px };
    var st: core.split_plan.State = .{};
    st.set(cards[0..l.cards().len], &map);
    return st;
}

test "windowLocalPx: a card's padding and stretched slack read the layer's edge pixel, every other pixel its own fractional position" {
    // testSplitMap's windows, the right card stretched over 9 px of slack.
    // Grid 2: x 24..823, y 24..423, its statusline row y 424..463 in the
    // card. Grid 3: x 864..1663, y 24..463; its card x 852..1684 (padding
    // 852..863 and 1664..1675, slack 1676..1684), y 12..475.
    const st = testSplitState(&.{
        .{ .grid_id = 2, .row = 0, .col = 0, .rows = 10, .cols = 40, .has_status = true },
        .{ .grid_id = 3, .row = 0, .col = 41, .rows = 11, .cols = 40, .has_status = false },
    }, 12, 81, 9);
    try std.testing.expectEqual(core.Card{ .grid_id = 3, .x_px = 852, .y_px = 12, .w_px = 833, .h_px = 464 }, st.cards[1]);
    const o3: [2]i32 = .{ st.map.windows[1].grid_x_px, st.map.windows[1].grid_y_px };
    try std.testing.expectEqual([2]i32{ 864, 24 }, o3);
    const at = windowLocalPx;
    for ([_]PointerRule{ .owned, .drag }) |rule| {
        // In the grid: the fractional position, untouched.
        try std.testing.expectEqual([2]f32{ 6.5, 6.25 }, at(&st, 3, rule, 870.5, 30.25, o3));
        // The left and right padding, the slack past it, the top and bottom
        // padding: the layer's edge pixel on that axis alone.
        try std.testing.expectEqual([2]f32{ 0, 6.25 }, at(&st, 3, rule, 852.5, 30.25, o3));
        try std.testing.expectEqual([2]f32{ 0, 6.25 }, at(&st, 3, rule, 863.75, 30.25, o3));
        try std.testing.expectEqual([2]f32{ 799, 6.25 }, at(&st, 3, rule, 1664.5, 30.25, o3));
        try std.testing.expectEqual([2]f32{ 799, 6.25 }, at(&st, 3, rule, 1684.5, 30.25, o3));
        try std.testing.expectEqual([2]f32{ 6.5, 0 }, at(&st, 3, rule, 870.5, 12.5, o3));
        try std.testing.expectEqual([2]f32{ 6.5, 439 }, at(&st, 3, rule, 870.5, 464.5, o3));
        try std.testing.expectEqual([2]f32{ 6.5, 439 }, at(&st, 3, rule, 870.5, 475.5, o3));
        // A grid that is no window of the map (a float), anywhere.
        try std.testing.expectEqual([2]f32{ -9.5, 700.25 }, at(&st, 9, rule, 890.5, 800.25, .{ 900, 100 }));
    }
    // Past the card a drag runs on from the layer's origin: the gap, the
    // margin right of the slack, above and below the card.
    try std.testing.expectEqual([2]f32{ -12.5, 6.25 }, at(&st, 3, .drag, 851.5, 30.25, o3));
    try std.testing.expectEqual([2]f32{ 821.5, 6.25 }, at(&st, 3, .drag, 1685.5, 30.25, o3));
    try std.testing.expectEqual([2]f32{ 6.5, -12.5 }, at(&st, 3, .drag, 870.5, 11.5, o3));
    try std.testing.expectEqual([2]f32{ 6.5, 452.5 }, at(&st, 3, .drag, 870.5, 476.5, o3));
    // An owned pixel is always the grid's.
    try std.testing.expectEqual([2]f32{ 799, 0 }, at(&st, 3, .owned, 1690.5, 5.5, o3));
    // The statusline row in grid 2's card: the row past the window for a
    // drag, as on the lattice; the last row for a press.
    try std.testing.expectEqual([2]f32{ 6.5, 400.5 }, at(&st, 2, .drag, 30.5, 424.5, .{ 24, 24 }));
    try std.testing.expectEqual([2]f32{ 6.5, 399 }, at(&st, 2, .owned, 30.5, 424.5, .{ 24, 24 }));
    // The cells gridCell reads there: a drag resting on the slack names the
    // last column, one pixel on the column past it.
    const geom: core.pointer_target.GridGeometry = .{ .cell_w_px = 20, .cell_h_px = 40, .extent_w_px = 800, .extent_h_px = 440, .rows = 11, .cols = 40 };
    const slack = at(&st, 3, .drag, 1684.5, 475.5, o3);
    const slack_cell = core.pointer_target.cellInGridEased(slack[0], slack[1], 0, geom);
    try std.testing.expectEqual([2]i32{ 10, 39 }, .{ slack_cell.row, slack_cell.col });
    const past = at(&st, 3, .drag, 1685.5, 476.5, o3);
    const past_cell = core.pointer_target.cellInGridEased(past[0], past[1], 0, geom);
    try std.testing.expectEqual([2]i32{ 11, 41 }, .{ past_cell.row, past_cell.col });
}

test "windowLocalPx: under a window whose statusline stands in the gap the card's bottom padding is the window's" {
    // 'laststatus' 0, two stacked windows: grid 2's rows y 24..223, its
    // card's bottom padding 224..235, then the gap its statusline stands in.
    const st = testSplitState(&.{
        .{ .grid_id = 2, .row = 0, .col = 0, .rows = 5, .cols = 81, .has_status = true, .status_in_gap = true },
        .{ .grid_id = 3, .row = 6, .col = 0, .rows = 5, .cols = 81, .has_status = false },
    }, 12, 81, 0);
    try std.testing.expectEqual(@as(i32, 236), st.cards[0].y_px + st.cards[0].h_px);
    try std.testing.expectEqual([2]f32{ 6.5, 199 }, windowLocalPx(&st, 2, .drag, 30.5, 224.5, .{ 24, 24 }));
    try std.testing.expectEqual([2]f32{ 6.5, 199 }, windowLocalPx(&st, 2, .drag, 30.5, 235.5, .{ 24, 24 }));
    try std.testing.expectEqual([2]f32{ 6.5, 212.5 }, windowLocalPx(&st, 2, .drag, 30.5, 236.5, .{ 24, 24 }));
}

test "clampIntoLayer: a pixel outside the layer is its first or last pixel" {
    try std.testing.expectEqual(@as(f32, 0), clampIntoLayer(-0.5, 800));
    try std.testing.expectEqual(@as(f32, 0.25), clampIntoLayer(0.25, 800));
    try std.testing.expectEqual(@as(f32, 799.75), clampIntoLayer(799.75, 800));
    try std.testing.expectEqual(@as(f32, 799), clampIntoLayer(800, 800));
    try std.testing.expectEqual(@as(f32, 0), clampIntoLayer(5, 0));
}

