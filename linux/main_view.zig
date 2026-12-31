//! The main view's geometry, as pure functions: the Wayland surface's size
//! against the drawable the core lays the main grid out in, that drawable
//! against the main grid, and a cell's place in the view. No window system
//! and no App: main.zig and callbacks.zig gather the inputs.
//!
//! Three sizes are in play, each with one rule here and nowhere else:
//!   - the surface: the toplevel, logical px;
//!   - the view: what the chrome leaves of it, device px (App.drawable_*);
//!   - the drawable: what the view hands zonvie_core_update_layout_px, less
//!     a "column" scrollbar's strip beside it and the horizontal scrollbar's
//!     strip under it.
//! Under split islands every drawable <-> grid and cell -> px conversion is
//! the core's (zonvie_split_map_*), with the map of the committed frame.

const std = @import("std");
const core = @import("zonvie_core");
const rules = core.frontend_rules;
const split_islands = core.split_islands;
const split_plan = core.split_plan;
const scrollbar = @import("scrollbar.zig");

pub const Grid = scrollbar.Grid;
pub const Metrics = core.zonvie_split_islands_metrics;

/// The split islands metrics handed to the core at `scale`: the editor
/// card's margin and padding and the gap between two cards, device px.
pub fn splitMetrics(scale: f32) Metrics {
    return split_plan.metrics(@intFromFloat(scale), rules.island_margin_pt, rules.island_padding_pt);
}

/// What stands between the view's size and the drawable's: a "column"
/// scrollbar's strip off the width, the horizontal scrollbar's strip off the
/// height, and under split islands the core's own margin handed back beside
/// each (frontend_rules.splitLayoutWidthPx, splitLayoutHeightPx).
pub const Side = struct {
    bar: core.config.Config.ScrollbarConfig,
    scale: f32,
    /// Split islands' metrics (splitMetrics); null when they are off.
    split: ?Metrics = null,

    fn stripPx(s: Side) u32 {
        return scrollbar.columnStripPx(s.bar, s.scale);
    }

    fn rowStripPx(s: Side) u32 {
        return scrollbar.rowStripPx(s.bar, s.scale);
    }

    /// The core's margin a strip of `strip_px` hands back to the cards.
    fn handedBackPx(s: Side, strip_px: u32) u32 {
        const m = s.split orelse return 0;
        return @min(@as(u32, @intCast(@max(0, m.margin_px))), strip_px);
    }

    /// The view length that leaves `layout_px` beside a strip of `strip_px`.
    fn viewLenPx(s: Side, layout_px: u32, strip_px: u32) u32 {
        return layout_px + strip_px - @min(s.handedBackPx(strip_px), layout_px);
    }

    /// The drawable width a view `view_w_px` wide hands the core.
    pub fn layoutWidthPx(s: Side, view_w_px: u32) u32 {
        if (s.split) |m| return scrollbar.splitGridWidthPx(s.bar, view_w_px, s.scale, @intCast(@max(0, m.margin_px)));
        return scrollbar.gridWidthPx(s.bar, view_w_px, s.scale);
    }

    /// The view width that hands the core a drawable `layout_w_px` wide:
    /// layoutWidthPx's inverse.
    /// Post: layoutWidthPx(viewWidthPx(w)) == w for every w a view wider than
    /// the strip can give (w >= 1, and above the handed-back margin).
    pub fn viewWidthPx(s: Side, layout_w_px: u32) u32 {
        return s.viewLenPx(layout_w_px, s.stripPx());
    }

    /// The drawable height a view `view_h_px` high hands the core.
    pub fn layoutHeightPx(s: Side, view_h_px: u32) u32 {
        if (s.split) |m| return scrollbar.splitGridHeightPx(s.bar, view_h_px, s.scale, @intCast(@max(0, m.margin_px)));
        return scrollbar.gridHeightPx(s.bar, view_h_px, s.scale);
    }

    /// The view height that hands the core a drawable `layout_h_px` high:
    /// layoutHeightPx's inverse, with viewWidthPx's postcondition.
    pub fn viewHeightPx(s: Side, layout_h_px: u32) u32 {
        return s.viewLenPx(layout_h_px, s.rowStripPx());
    }

    /// The drawable a view of `view` px hands the core.
    pub fn layoutPx(s: Side, view: [2]u32) [2]u32 {
        return .{ s.layoutWidthPx(view[0]), s.layoutHeightPx(view[1]) };
    }

    /// The view that hands the core the drawable `layout`: layoutPx's inverse.
    pub fn viewPx(s: Side, layout: [2]u32) [2]u32 {
        return .{ s.viewWidthPx(layout[0]), s.viewHeightPx(layout[1]) };
    }
};

/// The surface against the drawable: the buffer scale, the chrome's share
/// of the window (header, sidebar, an editor card's frame) and the view's
/// own side. One pair of functions, drawablePx and surfaceFor, each the
/// other's inverse; viewPx and surfaceForView are their first halves, for
/// the sites that hold the view's size.
pub const Frame = struct {
    /// Integer buffer scale, >= 1.
    scale: u32,
    /// The chrome's left + right and top + bottom, device px.
    inset_w_px: u32,
    inset_h_px: u32,
    side: Side,

    /// The view of a surface `surface` logical px in size, device px.
    pub fn viewPx(f: Frame, surface: [2]u32) [2]u32 {
        return .{ surface[0] * f.scale -| f.inset_w_px, surface[1] * f.scale -| f.inset_h_px };
    }

    /// The smallest surface, whole logical px, whose view holds `view`.
    /// Post: viewPx(surfaceForView(v)) is v or up to scale - 1 px more on
    /// each axis, never less: the view loses no cell to the rounding.
    pub fn surfaceForView(f: Frame, view: [2]u32) [2]u32 {
        return .{ (view[0] + f.inset_w_px + f.scale - 1) / f.scale, (view[1] + f.inset_h_px + f.scale - 1) / f.scale };
    }

    /// The drawable a surface `surface` logical px in size hands
    /// zonvie_core_update_layout_px, device px.
    pub fn drawablePx(f: Frame, surface: [2]u32) [2]u32 {
        return f.side.layoutPx(f.viewPx(surface));
    }

    /// The smallest surface that hands the core a drawable holding
    /// `drawable`: drawablePx's inverse.
    /// Post: drawablePx(surfaceFor(d)) is d or up to scale - 1 px more on
    /// each axis (exactly d at scale 1), for d as Side.viewPx takes it.
    pub fn surfaceFor(f: Frame, drawable: [2]u32) [2]u32 {
        return f.surfaceForView(f.side.viewPx(drawable));
    }
};

/// The layout the core fits the main grid by while split islands are on and
/// no flush has laid a window out: one editor card round a grid 1 of any
/// size (zonvie_core.h on_surface_cards). Null for metrics no layout takes.
fn editorCardMap(m: Metrics, cell_w_px: u32, cell_h_px: u32) ?core.SplitMap {
    const splits = [_]split_islands.SplitRect{split_islands.editorCardSplit(1, 1)};
    const l = split_islands.layout(&splits, 1, 1, .{
        .cell_w_px = @intCast(cell_w_px),
        .cell_h_px = @intCast(cell_h_px),
        .margin_px = m.margin_px,
        .padding_px = m.padding_px,
        .gap_px = m.gap_px,
    }, .{}) catch return null;
    return split_islands.toMap(&l, &splits, 1, 1);
}

/// The main grid the core asks Neovim for when the main view is `view_w_px`
/// x `view_h_px` at a cell of `cell_w_px` x `cell_h_px`:
///   - without split islands, whole cells of what the scrollbars' strips leave
///     (scrollbar.gridFor);
///   - with them, zonvie_split_map_grid_size of `map`, the committed
///     layout's, for the drawable the view hands the core; before the first
///     layout (`map` null) of the editor card's, which is what the core
///     fits by until a flush lays the windows out.
/// The committed grid 1 is settled for the view when it is this grid.
/// Pre: both cell sizes are non-zero.
pub fn gridFor(side: Side, map: ?*const core.SplitMap, view_w_px: u32, view_h_px: u32, cell_w_px: u32, cell_h_px: u32) Grid {
    if (side.split) |m| {
        const editor = if (map == null) editorCardMap(m, cell_w_px, cell_h_px) else null;
        var g: Grid = undefined;
        const from: ?*const core.SplitMap = map orelse if (editor) |*e| e else null;
        if (core.zonvie_split_map_grid_size(from, @intCast(side.layoutWidthPx(view_w_px)), @intCast(side.layoutHeightPx(view_h_px)), &g.rows, &g.cols) != 0) return g;
    }
    return scrollbar.gridFor(side.bar, view_w_px, view_h_px, cell_w_px, cell_h_px, side.scale);
}

/// The smallest main view that gives a main grid of `rows` x `cols`:
/// gridFor's inverse (zonvie_split_map_size_px under split islands, with
/// `map` as gridFor takes it).
/// Post: gridFor(viewFor(r, c)) == (r, c), and still so for a view up to a
/// cell less one px larger on either axis.
pub fn viewFor(side: Side, map: ?*const core.SplitMap, rows: u32, cols: u32, cell_w_px: u32, cell_h_px: u32) [2]u32 {
    if (side.split) |m| {
        const editor = if (map == null) editorCardMap(m, cell_w_px, cell_h_px) else null;
        var w: i32 = 0;
        var h: i32 = 0;
        const from: ?*const core.SplitMap = map orelse if (editor) |*e| e else null;
        if (core.zonvie_split_map_size_px(from, rows, cols, &w, &h) != 0) {
            return side.viewPx(.{ @intCast(@max(1, w)), @intCast(@max(1, h)) });
        }
    }
    return side.viewPx(.{ cols * cell_w_px, rows * cell_h_px });
}

/// The main view to resize to when Neovim itself chose a main grid of `rows`
/// x `cols` (`:set columns` / `:set lines`) and the view is `view` now.
///   - Without split islands: viewFor, the whole cells, whatever `view`.
///   - With them: zonvie_split_map_resize_px for the drawable `view` hands
///     the core, with `map` as gridFor takes it: an axis whose count `view`
///     already gives keeps its pixels, any other gets viewFor's.
/// Post: gridFor(result) == (rows, cols); resizedView(result) == result; and
/// under split islands an axis of `view` that gives its count is unchanged.
pub fn resizedView(side: Side, map: ?*const core.SplitMap, view: [2]u32, rows: u32, cols: u32, cell_w_px: u32, cell_h_px: u32) [2]u32 {
    if (side.split) |m| {
        const editor = if (map == null) editorCardMap(m, cell_w_px, cell_h_px) else null;
        var w: i32 = 0;
        var h: i32 = 0;
        const from: ?*const core.SplitMap = map orelse if (editor) |*e| e else null;
        if (core.zonvie_split_map_resize_px(from, @intCast(side.layoutWidthPx(view[0])), @intCast(side.layoutHeightPx(view[1])), rows, cols, &w, &h) != 0) {
            return side.viewPx(.{ @intCast(@max(1, w)), @intCast(@max(1, h)) });
        }
    }
    return viewFor(side, map, rows, cols, cell_w_px, cell_h_px);
}

/// The view snapped to the grid it gives: the smallest view with gridFor's
/// grid for `view`, so no remainder is left past the last cell (and under
/// split islands past the last card's padding and margin).
/// Post: no larger than `view` on either axis unless a side was raised to
/// its one-cell minimum; snappedView of the result is the result.
pub fn snappedView(side: Side, map: ?*const core.SplitMap, view: [2]u32, cell_w_px: u32, cell_h_px: u32) [2]u32 {
    const g = gridFor(side, map, view[0], view[1], cell_w_px, cell_h_px);
    return viewFor(side, map, g.rows, g.cols, cell_w_px, cell_h_px);
}

/// Whether `map` was laid out for a cell of `cell_w_px` x `cell_h_px`. A
/// font or scale change reaches the frontend before the flush that lays the
/// cards out again: until then the committed map sizes nothing.
pub fn mapIsForCell(map: *const core.SplitMap, cell_w_px: u32, cell_h_px: u32) bool {
    return map.x.cell_px == cell_w_px and map.y.cell_px == cell_h_px;
}

/// Whether the committed `layers` are a first frame worth mapping the
/// window for: Neovim's screen at the grid the view settles on (`want`,
/// gridFor with the committed map), so the frame is not laid out again for
/// another size right after it shows.
///   - Without split islands (`split` null): grid 1 is `want`.
///   - With them: also a layout is committed (`split.have_layout`), and it
///     is the windows' own. The core's first layout can be the editor card
///     of a flush that placed no window yet; the windows' layout that
///     follows moves every cell and may fit another grid, so that frame
///     waits for a window's layer (`split.windows_on_view` false leaves the
///     wait out: every window is a surface of its own).
pub fn firstFrameReady(layers: []const core.Layer, want: Grid, split: ?struct { have_layout: bool, windows_on_view: bool }) bool {
    var root_settled = false;
    var has_window = false;
    for (layers) |l| {
        if (l.grid_id == 1) {
            root_settled = l.rows == want.rows and l.cols == want.cols;
        } else if (l.flags & (core.LAYER_FLOAT | core.LAYER_MSG) == 0) {
            has_window = true;
        }
    }
    if (!root_settled) return false;
    const s = split orelse return true;
    return s.have_layout and (has_window or !s.windows_on_view);
}

/// Where the main view draws cell (`row`, `col`) of grid `grid_id` under
/// split islands, view px: zonvie_split_map_cell_px. Null for a grid the map
/// does not place (a float: its cells run on from its layer's origin).
pub fn cellPx(map: *const core.SplitMap, grid_id: i64, row: i32, col: i32) ?[2]i32 {
    var x: i32 = 0;
    var y: i32 = 0;
    if (core.zonvie_split_map_cell_px(map, grid_id, row, col, &x, &y) == 0) return null;
    return .{ x, y };
}

/// Where the main view draws the grid 1 cells [row, row + rows) x [col, col
/// + cols) under split islands: from its first cell's top-left to its last
/// cell's bottom-right, each where the map draws it. Null for an empty block.
pub fn cellsRectPx(map: *const core.SplitMap, row: i32, col: i32, rows: i32, cols: i32) ?rules.Rect {
    if (rows <= 0 or cols <= 0) return null;
    const first = cellPx(map, split_islands.root_grid_id, row, col) orelse return null;
    const last = cellPx(map, split_islands.root_grid_id, row + rows - 1, col + cols - 1) orelse return null;
    return .{ .left = first[0], .top = first[1], .right = last[0] + map.x.cell_px, .bottom = last[1] + map.y.cell_px };
}

// =========================================================================
// Tests
// =========================================================================

const testing = std.testing;
const Bar = core.config.Config.ScrollbarConfig;

const bars = [_]Bar{
    .{ .enabled = true, .layout = .column },
    .{ .enabled = true, .layout = .overlay },
    .{ .enabled = false, .layout = .column },
    .{ .enabled = true, .layout = .column, .horizontal = true },
    .{ .enabled = true, .layout = .overlay, .horizontal = true },
};

/// Two windows side by side with their statuslines and the cmdline, as the
/// core lays them out at scale 2 for a 20 x 40 px cell.
fn testMap(grid_rows: u32, grid_cols: u32) core.SplitMap {
    const m = splitMetrics(2);
    const left = (grid_cols - 1) / 2;
    const splits = [_]split_islands.SplitRect{
        .{ .grid_id = 2, .row = 0, .col = 0, .rows = grid_rows - 2, .cols = left, .has_status = true },
        .{ .grid_id = 3, .row = 0, .col = left + 1, .rows = grid_rows - 2, .cols = grid_cols - left - 1, .has_status = true },
    };
    const l = split_islands.layout(&splits, grid_rows, grid_cols, .{ .cell_w_px = 20, .cell_h_px = 40, .margin_px = m.margin_px, .padding_px = m.padding_px, .gap_px = m.gap_px }, .{}) catch unreachable;
    return split_islands.toMap(&l, &splits, grid_rows, grid_cols);
}

test "Side: the view's width and height and the drawable's are each other's inverse" {
    for (bars) |bar| for ([_]?Metrics{ null, splitMetrics(2) }) |split| {
        const s: Side = .{ .bar = bar, .scale = 2, .split = split };
        var w: u32 = 40;
        while (w < 3000) : (w += 37) {
            try testing.expectEqual(w, s.viewWidthPx(s.layoutWidthPx(w)));
            try testing.expectEqual(w, s.layoutWidthPx(s.viewWidthPx(w)));
            try testing.expectEqual(w, s.viewHeightPx(s.layoutHeightPx(w)));
            try testing.expectEqual(w, s.layoutHeightPx(s.viewHeightPx(w)));
        }
    };
    // A column bar at scale 2 takes 32 px; under split islands the cards
    // get the core's 12 px margin back.
    const column: Side = .{ .bar = bars[0], .scale = 2 };
    try testing.expectEqual(@as(u32, 968), column.layoutWidthPx(1000));
    const split: Side = .{ .bar = bars[0], .scale = 2, .split = splitMetrics(2) };
    try testing.expectEqual(@as(u32, 980), split.layoutWidthPx(1000));
    try testing.expectEqual(@as(u32, 1000), split.viewWidthPx(980));
    // No horizontal bar: the height is the view's. With it the same 32 px
    // come off the height, whatever the vertical bar's layout.
    try testing.expectEqual(@as(u32, 1000), column.layoutHeightPx(1000));
    try testing.expectEqual(@as(u32, 1000), split.layoutHeightPx(1000));
    for (bars[3..5]) |bar| {
        const under: Side = .{ .bar = bar, .scale = 2 };
        try testing.expectEqual(@as(u32, 968), under.layoutHeightPx(1000));
        try testing.expectEqual(@as(u32, 1000), under.viewHeightPx(968));
        const under_split: Side = .{ .bar = bar, .scale = 2, .split = splitMetrics(2) };
        try testing.expectEqual(@as(u32, 980), under_split.layoutHeightPx(1000));
        try testing.expectEqual(@as(u32, 1000), under_split.viewHeightPx(980));
    }
    try testing.expectEqual(@as(u32, 1000), (Side{ .bar = bars[4], .scale = 2 }).layoutWidthPx(1000));
}

test "Frame: surface -> drawable -> surface round-trips, never losing a px of the drawable" {
    for (bars) |bar| for ([_]?Metrics{ null, splitMetrics(2) }) |split| for ([_]u32{ 1, 2, 3 }) |scale| {
        const f: Frame = .{ .scale = scale, .inset_w_px = 7 * scale + 1, .inset_h_px = 40 * scale, .side = .{ .bar = bar, .scale = @floatFromInt(scale), .split = split } };
        var w: u32 = 200;
        while (w < 2000) : (w += 61) {
            const surface = [2]u32{ w, w / 2 + 50 };
            // A surface is the smallest one for its own drawable.
            try testing.expectEqual(surface, f.surfaceFor(f.drawablePx(surface)));
            // A drawable comes back whole, with less than a logical px more.
            const d = [2]u32{ w * scale + 3, w + 11 };
            const back = f.drawablePx(f.surfaceFor(d));
            try testing.expect(back[0] >= d[0] and back[0] < d[0] + scale);
            try testing.expect(back[1] >= d[1] and back[1] < d[1] + scale);
        }
    };
}

test "gridFor and viewFor are inverse through the split map, the strip and the surface's rounding" {
    for (bars) |bar| {
        const side: Side = .{ .bar = bar, .scale = 2, .split = splitMetrics(2) };
        const f: Frame = .{ .scale = 2, .inset_w_px = 401, .inset_h_px = 77, .side = side };
        const map = testMap(30, 81);
        var cols: u32 = 20;
        while (cols < 240) : (cols += 13) {
            const rows = cols / 3 + 4;
            const view = viewFor(side, &map, rows, cols, 20, 40);
            try testing.expectEqual(Grid{ .rows = rows, .cols = cols }, gridFor(side, &map, view[0], view[1], 20, 40));
            // One px less on either axis loses a cell: the view is the smallest.
            try testing.expectEqual(cols - 1, gridFor(side, &map, view[0] - 1, view[1], 20, 40).cols);
            try testing.expectEqual(rows - 1, gridFor(side, &map, view[0], view[1] - 1, 20, 40).rows);
            // `:set columns` / `:set lines`: the surface sized for the grid
            // gives that grid, and asking again asks for the same surface.
            const surface = f.surfaceForView(view);
            const got = f.viewPx(surface);
            try testing.expectEqual(Grid{ .rows = rows, .cols = cols }, gridFor(side, &map, got[0], got[1], 20, 40));
            try testing.expectEqual(surface, f.surfaceForView(viewFor(side, &map, rows, cols, 20, 40)));
        }
    }
}

test "resizedView: `:set columns` leaves the height alone, `:set lines` the width, and asking twice asks the same" {
    const map = testMap(30, 81);
    for (bars) |bar| {
        const side: Side = .{ .bar = bar, .scale = 2, .split = splitMetrics(2) };
        const f: Frame = .{ .scale = 2, .inset_w_px = 400, .inset_h_px = 76, .side = side };
        // A surface whose view gives 30 x 81 with slack on both axes.
        const snug = viewFor(side, &map, 30, 81, 20, 40);
        const surface = f.surfaceForView(.{ snug[0] + 14, snug[1] + 26 });
        const view = f.viewPx(surface);
        try testing.expectEqual(Grid{ .rows = 30, .cols = 81 }, gridFor(side, &map, view[0], view[1], 20, 40));

        const narrow = resizedView(side, &map, view, 30, 60, 20, 40);
        try testing.expectEqual([2]u32{ viewFor(side, &map, 30, 60, 20, 40)[0], view[1] }, narrow);
        try testing.expectEqual(Grid{ .rows = 30, .cols = 60 }, gridFor(side, &map, narrow[0], narrow[1], 20, 40));
        // The surface keeps its height, and from the view it then has the
        // same answer again.
        const s1 = f.surfaceForView(narrow);
        try testing.expectEqual(surface[1], s1[1]);
        try testing.expectEqual(s1, f.surfaceForView(resizedView(side, &map, f.viewPx(s1), 30, 60, 20, 40)));

        const tall = resizedView(side, &map, view, 44, 81, 20, 40);
        try testing.expectEqual([2]u32{ view[0], viewFor(side, &map, 44, 81, 20, 40)[1] }, tall);
        try testing.expectEqual(surface[0], f.surfaceForView(tall)[0]);
        // The grid the view gives already: the view itself.
        try testing.expectEqual(view, resizedView(side, &map, view, 30, 81, 20, 40));
    }
    // Without split islands: whole cells, as viewFor.
    const plain: Side = .{ .bar = bars[0], .scale = 2 };
    try testing.expectEqual(viewFor(plain, null, 21, 76, 10, 19), resizedView(plain, null, .{ 799, 407 }, 21, 76, 10, 19));
}

test "gridFor: before the first layout the grid clears the editor card's margin and padding" {
    const side: Side = .{ .bar = bars[1], .scale = 2, .split = splitMetrics(2) };
    // Margin 12 and padding 12 on every side: 2000 - 48 px of 20, 1200 - 48 of 40.
    try testing.expectEqual(Grid{ .rows = 28, .cols = 97 }, gridFor(side, null, 2000, 1200, 20, 40));
    const view = viewFor(side, null, 28, 97, 20, 40);
    try testing.expectEqual([2]u32{ 97 * 20 + 48, 28 * 40 + 48 }, view);
    // Two windows, their statuslines and the cmdline need more for the same
    // grid: the separator column becomes a gap and two paddings (40 px for
    // its 20), and the cards end a gap (16 px) above the cmdline.
    const map = testMap(28, 97);
    try testing.expectEqual([2]u32{ view[0] + 20, view[1] + 16 }, viewFor(side, &map, 28, 97, 20, 40));
    try testing.expectEqual(Grid{ .rows = 28, .cols = 97 }, gridFor(side, &map, view[0] + 20, view[1] + 16, 20, 40));
    try testing.expectEqual(Grid{ .rows = 27, .cols = 96 }, gridFor(side, &map, view[0] + 19, view[1] + 15, 20, 40));
}

test "snappedView: the smallest view for the grid a view gives, and its own fixed point" {
    const map = testMap(30, 81);
    for (bars) |bar| for ([_]bool{ false, true }) |on| {
        const side: Side = .{ .bar = bar, .scale = 2, .split = if (on) splitMetrics(2) else null };
        const m: ?*const core.SplitMap = if (on) &map else null;
        var w: u32 = 600;
        while (w < 2600) : (w += 71) {
            const view = [2]u32{ w, w / 2 + 123 };
            const snapped = snappedView(side, m, view, 20, 40);
            try testing.expect(snapped[0] <= view[0] and snapped[1] <= view[1]);
            try testing.expectEqual(gridFor(side, m, view[0], view[1], 20, 40), gridFor(side, m, snapped[0], snapped[1], 20, 40));
            try testing.expectEqual(snapped, snappedView(side, m, snapped, 20, 40));
        }
    };
    try testing.expect(mapIsForCell(&map, 20, 40));
    try testing.expect(!mapIsForCell(&map, 22, 40));
}

test "firstFrameReady: the settled grid, and under split islands the windows' own layout" {
    const want: Grid = .{ .rows = 30, .cols = 81 };
    const root: core.Layer = .{ .grid_id = 1, .anchor_grid = 1, .x_px = 0, .y_px = 0, .rows = 30, .cols = 81, .z = 0, .flags = 0 };
    const win: core.Layer = .{ .grid_id = 2, .anchor_grid = 1, .x_px = 24, .y_px = 24, .rows = 28, .cols = 81, .z = 1, .flags = 0 };
    const float: core.Layer = .{ .grid_id = 5, .anchor_grid = 2, .x_px = 60, .y_px = 60, .rows = 3, .cols = 9, .z = 2, .flags = core.LAYER_FLOAT };
    // Without split islands: grid 1 at the view's grid, whatever else.
    try testing.expect(firstFrameReady(&.{root}, want, null));
    try testing.expect(!firstFrameReady(&.{root}, .{ .rows = 29, .cols = 81 }, null));
    try testing.expect(!firstFrameReady(&.{}, want, null));
    // With them: not before a layout, nor on the editor card of a flush
    // with no window yet (a float is no window), then with the windows.
    try testing.expect(!firstFrameReady(&.{ root, win }, want, .{ .have_layout = false, .windows_on_view = true }));
    try testing.expect(!firstFrameReady(&.{ root, float }, want, .{ .have_layout = true, .windows_on_view = true }));
    try testing.expect(firstFrameReady(&.{ root, win }, want, .{ .have_layout = true, .windows_on_view = true }));
    try testing.expect(!firstFrameReady(&.{ root, win }, .{ .rows = 29, .cols = 81 }, .{ .have_layout = true, .windows_on_view = true }));
    // Every window a surface of its own: grid 1 alone is the frame.
    try testing.expect(firstFrameReady(&.{root}, want, .{ .have_layout = true, .windows_on_view = false }));
}

test "gridFor and viewFor without split islands: whole cells beside the strip" {
    const side: Side = .{ .bar = bars[0], .scale = 2 };
    try testing.expectEqual(scrollbar.gridFor(bars[0], 800, 400, 10, 19, 2), gridFor(side, null, 800, 400, 10, 19));
    // 76 columns of 10 px and the 32 px strip.
    try testing.expectEqual([2]u32{ 792, 399 }, viewFor(side, null, 21, 76, 10, 19));
    try testing.expectEqual(Grid{ .rows = 21, .cols = 76 }, gridFor(side, null, 792, 399, 10, 19));
}

test "without split islands the view for a grid is whole cells and the strips, at every scale, bar and view in hand" {
    const cells = [_][2]u32{ .{ 10, 19 }, .{ 11, 22 }, .{ 22, 49 } };
    const grids = [_]Grid{ .{ .rows = 1, .cols = 1 }, .{ .rows = 17, .cols = 72 }, .{ .rows = 30, .cols = 81 }, .{ .rows = 61, .cols = 240 } };
    for ([_]f32{ 1, 2, 3 }) |scale| for (bars) |bar| for (cells) |cell| for (grids) |g| {
        const side: Side = .{ .bar = bar, .scale = scale };
        const want = [2]u32{ g.cols * cell[0] + scrollbar.columnStripPx(bar, scale), g.rows * cell[1] + scrollbar.rowStripPx(bar, scale) };
        try testing.expectEqual(want, viewFor(side, null, g.rows, g.cols, cell[0], cell[1]));
        // The view in hand has no say: one that gives the grid with slack,
        // one that gives another grid, a degenerate one.
        var slack: u32 = 0;
        while (slack < cell[1]) : (slack += 5) {
            const loose = [2]u32{ want[0] + @min(slack, cell[0] - 1), want[1] + slack };
            try testing.expectEqual(g, gridFor(side, null, loose[0], loose[1], cell[0], cell[1]));
            try testing.expectEqual(want, resizedView(side, null, loose, g.rows, g.cols, cell[0], cell[1]));
            try testing.expectEqual(want, snappedView(side, null, loose, cell[0], cell[1]));
        }
        try testing.expectEqual(want, resizedView(side, null, .{ 1594, 866 }, g.rows, g.cols, cell[0], cell[1]));
        try testing.expectEqual(want, resizedView(side, null, .{ 1, 1 }, g.rows, g.cols, cell[0], cell[1]));
    };
}

test "cellPx and cellsRectPx: a cell where its window draws it" {
    const map = testMap(30, 81);
    const right = map.windows[1];
    // Grid 1 cell (3, right.col + 5) is the right window's (3, 5).
    try testing.expectEqual([2]i32{ right.grid_x_px + 5 * 20, right.grid_y_px + 3 * 40 }, cellPx(&map, 1, 3, @intCast(right.col + 5)).?);
    try testing.expectEqual(cellPx(&map, 1, 3, @intCast(right.col + 5)).?, cellPx(&map, 3, 3, 5).?);
    try testing.expect(cellPx(&map, 1001, 0, 0) == null);
    // The right window's cells as a rect: its grid, in plain cells.
    const r = cellsRectPx(&map, 0, @intCast(right.col), @intCast(right.rows), @intCast(right.cols)).?;
    try testing.expectEqual(rules.Rect{ .left = right.grid_x_px, .top = right.grid_y_px, .right = right.grid_x_px + @as(i32, @intCast(right.cols)) * 20, .bottom = right.grid_y_px + @as(i32, @intCast(right.rows)) * 40 }, r);
    try testing.expect(cellsRectPx(&map, 0, 0, 0, 5) == null);
}

test "the horizontal bar's strip stands under the rows: a view sized for N rows shows N rows and the strip" {
    // Scale 2: a 32 px strip under 19 px rows, and beside 10 px columns for
    // the column layout.
    const under: Side = .{ .bar = bars[4], .scale = 2 };
    try testing.expectEqual(Grid{ .rows = 19, .cols = 80 }, gridFor(under, null, 800, 400, 10, 19));
    try testing.expectEqual([2]u32{ 800, 19 * 19 + 32 }, viewFor(under, null, 19, 80, 10, 19));
    try testing.expectEqual(Grid{ .rows = 19, .cols = 80 }, gridFor(under, null, 800, 19 * 19 + 32, 10, 19));
    try testing.expectEqual(Grid{ .rows = 18, .cols = 80 }, gridFor(under, null, 800, 19 * 19 + 31, 10, 19));
    const both: Side = .{ .bar = bars[3], .scale = 2 };
    try testing.expectEqual([2]u32{ 800 + 32, 19 * 19 + 32 }, viewFor(both, null, 19, 80, 10, 19));
    // Under split islands the cards' own layout is fitted to what the strip
    // leaves, less the margin it hands back: 32 - 12 px.
    const map = testMap(30, 81);
    const plain: Side = .{ .bar = bars[1], .scale = 2, .split = splitMetrics(2) };
    const split: Side = .{ .bar = bars[4], .scale = 2, .split = splitMetrics(2) };
    const without = viewFor(plain, &map, 30, 81, 20, 40);
    try testing.expectEqual([2]u32{ without[0], without[1] + 20 }, viewFor(split, &map, 30, 81, 20, 40));
    try testing.expectEqual(Grid{ .rows = 30, .cols = 81 }, gridFor(split, &map, without[0], without[1] + 20, 20, 40));
    try testing.expectEqual(@as(u32, 29), gridFor(split, &map, without[0], without[1] + 19, 20, 40).rows);
}
