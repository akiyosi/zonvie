//! Split islands (`[window] island_mode = "split"`): every split window of
//! the main surface in a card of its own, laid out in pixels.
//!
//! Neovim lays split windows out in cells, with one cell between them: a
//! separator column, or the statusline row of the window above. This module
//! maps that cell layout onto pixels so the gap between two cards and the
//! padding round each grid are the editor card's pixel sizes, whatever the
//! cell size. Every function here is pure: the layout in, pixels out.
//!
//! The map works per axis. A cell edge `c` lands at
//!
//!     edgePx(c) = origin + c * cell + sum over boundaries b < c of extra(b)
//!
//! where a boundary is a cell that separates two windows:
//!   - `.replace`: the cell itself becomes the gap (a separator column, or a
//!     separator row); extra = gap + 2 * padding - cell.
//!   - `.after`: the cell stays in the card above it and the gap follows it
//!     (a window's statusline row); extra = gap + 2 * padding.
//! In both cases the step over the boundary cell is `cell + extra`, and the
//! inverse map sends every pixel of the gap and both paddings to that cell:
//! a drag there is a drag on the separator or the statusline, which Neovim
//! answers by resizing the windows.

const std = @import("std");
const rules = @import("frontend_rules.zig");

/// The most split windows one layout holds; past it the surface falls back
/// to one editor card. Also the frontends' card array length.
pub const max_splits: usize = 32;
/// Boundaries per axis: one per split edge at most.
pub const max_boundaries: usize = max_splits;

/// A split window's place on grid 1, in cells (Neovim's win_pos: the text
/// area and winbar, without the statusline and the separator).
pub const SplitRect = struct {
    grid_id: i64,
    row: u32,
    col: u32,
    rows: u32,
    cols: u32,
    /// The window's statusline is the grid 1 row right below it.
    has_status: bool,
    /// The statusline sits in the gap below the card, not in it: it parts
    /// two windows and a user's statusline may show either one (the focused
    /// window, under 'laststatus' 0), so it belongs to neither card.
    status_in_gap: bool = false,
};

/// `.edge`: as `.after`, for the boundary between the bottom cards and the
/// full-width rows under them (a global statusline, the cmdline); its step is
/// the axis' `edge_step_px`, a tighter one than between two cards.
pub const BoundaryKind = enum(u32) { replace = 0, after = 1, edge = 2 };

/// Extern: zonvie_split_boundary in include/zonvie_core.h.
pub const Boundary = extern struct {
    cell: u32,
    kind: BoundaryKind,
    /// Pixels the step over this boundary runs past its kind's: the slack a
    /// drawable leaves below the windows, put before the rows under them
    /// (stretchBottomEdge). Not part of the grid's fit (gridSizeFor).
    extra_px: i32 = 0,
};

pub const Metrics = struct {
    cell_w_px: i32,
    cell_h_px: i32,
    margin_px: i32,
    padding_px: i32,
    gap_px: i32,
};

/// One axis of the map. `boundaries` ascending, one per cell. Extern:
/// zonvie_split_axis in include/zonvie_core.h, so a frontend holds a copy
/// and maps a pointer through it without the core's lock.
pub const AxisMap = extern struct {
    origin_px: i32,
    cell_px: i32,
    /// gap + 2 * padding: the step over any boundary cell.
    boundary_step_px: i32,
    /// gap + padding: the step over an `.edge` boundary (the card's bottom
    /// padding, then the gap, and no padding on the row below).
    edge_step_px: i32,
    len: u32 = 0,
    buf: [max_boundaries]Boundary = undefined,

    /// A map crosses the ABI as plain data: the count is clamped, never
    /// trusted past the array.
    pub fn boundaries(self: *const AxisMap) []const Boundary {
        return self.buf[0..@min(self.len, max_boundaries)];
    }

    fn kindExtraPx(self: *const AxisMap, kind: BoundaryKind) i32 {
        return switch (kind) {
            .replace => self.boundary_step_px - self.cell_px,
            .after => self.boundary_step_px,
            .edge => self.edge_step_px,
        };
    }

    fn extraPx(self: *const AxisMap, b: Boundary) i32 {
        return self.kindExtraPx(b.kind) + @max(0, b.extra_px);
    }

    /// The pixel of cell edge `c` (the left/top edge of cell `c`).
    /// Post: strictly increasing in `c`.
    pub fn edgePx(self: *const AxisMap, c: u32) i32 {
        var px = self.origin_px + @as(i32, @intCast(c)) * self.cell_px;
        for (self.boundaries()) |b| {
            if (b.cell >= c) break;
            px += self.extraPx(b);
        }
        return px;
    }

    /// The cell whose span holds pixel `x`: inverse of edgePx. A boundary
    /// cell's span is the whole step over it, gap and paddings included.
    /// Pixels before the origin give cell 0.
    /// Post: cellAt(edgePx(c)) == c.
    pub fn cellAt(self: *const AxisMap, x: i32) u32 {
        if (x < self.origin_px) return 0;
        var base_px = self.origin_px;
        var base_cell: u32 = 0;
        for (self.boundaries()) |b| {
            // Plain cells before the boundary, then the boundary's own step.
            const plain_end = base_px + @as(i32, @intCast(b.cell - base_cell)) * self.cell_px;
            if (x < plain_end) return base_cell + @as(u32, @intCast(@divFloor(x - base_px, self.cell_px)));
            const step = self.cell_px + self.extraPx(b);
            if (x < plain_end + step) return b.cell;
            base_px = plain_end + step;
            base_cell = b.cell + 1;
        }
        return base_cell + @as(u32, @intCast(@divFloor(x - base_px, self.cell_px)));
    }

    /// The pixels `cells` cells take on this axis with its boundaries, the
    /// origin and the margin and padding after the last cell.
    pub fn extentPx(self: *const AxisMap, cells: u32, end_px: i32) i32 {
        return self.edgePx(cells) + end_px;
    }
};

pub const LayoutError = error{ TooManySplits, InvalidLayout, InvalidMetrics };

/// A card on the surface, in surface pixels.
pub const Card = struct {
    grid_id: i64,
    x_px: i32,
    y_px: i32,
    w_px: i32,
    h_px: i32,
    /// Where the window's grid (layer) starts.
    grid_x_px: i32,
    grid_y_px: i32,
    /// Where its statusline row goes, at the card's bottom inside the
    /// padding; null for a window without one.
    status_x_px: ?i32,
    status_y_px: ?i32,
};

pub const Layout = struct {
    x: AxisMap,
    y: AxisMap,
    cards_buf: [max_splits]Card = undefined,
    cards_len: usize = 0,
    /// Grid 1 has full-width rows under the bottom windows (a global
    /// statusline, the cmdline). They sit in no card, so no padding follows
    /// them: only the margin parts them from the drawable's bottom.
    rows_below: bool = false,

    pub fn cards(self: *const Layout) []const Card {
        return self.cards_buf[0..self.cards_len];
    }

    /// The pixels after grid 1's last row: the margin, plus the bottom
    /// card's padding when that row is in a card.
    pub fn endHPx(self: *const Layout, m: Metrics, area: Area) i32 {
        return (if (self.rows_below) 0 else m.padding_px) + m.margin_px + area.bottom;
    }

    pub fn cardFor(self: *const Layout, grid_id: i64) ?Card {
        for (self.cards()) |c| if (c.grid_id == grid_id) return c;
        return null;
    }
};

/// A split window as the pointer map sees it. Extern: zonvie_split_window.
pub const MapWindow = extern struct {
    grid_id: i64,
    row: u32,
    col: u32,
    rows: u32,
    cols: u32,
    grid_x_px: i32,
    grid_y_px: i32,
    /// 1 when the window's statusline row is in its card, at `status_y_px`.
    status: u32,
    status_y_px: i32,
};

/// What a pointer needs of a layout, as plain data the frontend copies from
/// on_surface_cards and maps through without the core's lock. Extern:
/// zonvie_split_map in include/zonvie_core.h.
pub const Map = extern struct {
    x: AxisMap,
    y: AxisMap,
    len: u32 = 0,
    _pad: u32 = 0,
    windows: [max_splits]MapWindow = undefined,
    segments_len: u32 = 0,
    _pad2: u32 = 0,
    segments: [max_segments]Segment = undefined,
};

/// Each statusline, plus the rows above and below all windows.
pub const max_segments: usize = max_splits + 2;

/// A block of grid 1 cells drawn as one piece: cell (`row`, `col`) goes at
/// (`x_px`, `y_px`) and the rest run on from it in plain cells. Grid 1 cells
/// in no segment (separators) are not drawn: they are the gaps.
/// Extern: zonvie_root_segment.
pub const Segment = extern struct {
    row: u32,
    rows: u32,
    col: u32,
    cols: u32,
    x_px: i32,
    y_px: i32,
};

/// The grid 1 segments of `l`: each window's statusline in its card, and the
/// full-width rows above the top windows (a tabline) and below the bottom
/// ones (a global statusline, the cmdline), which cross no column boundary
/// and so run on from the map's x origin.
/// Post: segments do not overlap, and none covers a window's grid cell.
pub fn rootSegments(l: *const Layout, splits: []const SplitRect, grid_rows: u32, grid_cols: u32, out: *[max_segments]Segment) u32 {
    std.debug.assert(splits.len == l.cards_len);
    var n: u32 = 0;
    var top: u32 = grid_rows;
    var bottom: u32 = 0;
    for (l.cards(), splits) |c, s| {
        top = @min(top, s.row);
        bottom = @max(bottom, s.row + s.rows + @intFromBool(s.has_status));
        if (c.status_y_px) |sy| {
            out[n] = .{ .row = s.row + s.rows, .rows = 1, .col = s.col, .cols = s.cols, .x_px = c.status_x_px.?, .y_px = sy };
            n += 1;
        }
    }
    if (splits.len == 0) return 0;
    if (top > 0) {
        out[n] = .{ .row = 0, .rows = top, .col = 0, .cols = grid_cols, .x_px = l.x.origin_px, .y_px = l.y.edgePx(0) };
        n += 1;
    }
    if (bottom < grid_rows) {
        out[n] = .{ .row = bottom, .rows = grid_rows - bottom, .col = 0, .cols = grid_cols, .x_px = l.x.origin_px, .y_px = l.y.edgePx(bottom) };
        n += 1;
    }
    return n;
}

/// `l`'s pointer map; `splits` are the windows `l` was made from, in order.
pub fn toMap(l: *const Layout, splits: []const SplitRect, grid_rows: u32, grid_cols: u32) Map {
    std.debug.assert(splits.len == l.cards_len);
    var m: Map = .{ .x = l.x, .y = l.y, .len = @intCast(l.cards_len) };
    m.segments_len = rootSegments(l, splits, grid_rows, grid_cols, &m.segments);
    for (l.cards(), splits, 0..) |c, s, i| m.windows[i] = .{
        .grid_id = s.grid_id,
        .row = s.row,
        .col = s.col,
        .rows = s.rows,
        .cols = s.cols,
        .grid_x_px = c.grid_x_px,
        .grid_y_px = c.grid_y_px,
        .status = @intFromBool(s.has_status),
        .status_y_px = c.status_y_px orelse 0,
    };
    return m;
}

/// The surface edges the chrome leaves, in pixels (a title band on top).
pub const Area = rules.EdgeInsetsPx;

fn insertBoundary(m: *AxisMap, b: Boundary) LayoutError!void {
    var i: usize = 0;
    while (i < m.len and m.buf[i].cell < b.cell) : (i += 1) {}
    if (i < m.len and m.buf[i].cell == b.cell) {
        // A cell is one kind of boundary for every window that meets it.
        if (m.buf[i].kind != b.kind) return error.InvalidLayout;
        return;
    }
    if (m.len == max_boundaries) return error.TooManySplits;
    std.mem.copyBackwards(Boundary, m.buf[i + 1 .. m.len + 1], m.buf[i..m.len]);
    m.buf[i] = b;
    m.len += 1;
}

fn overlaps(a: SplitRect, b: SplitRect) bool {
    return a.col < b.col + b.cols and b.col < a.col + a.cols and
        a.row < b.row + b.rows and b.row < a.row + a.rows;
}

/// Whether a window starts on the row right after the one below `s` (its
/// statusline or separator row), side by side with it.
fn windowBelow(splits: []const SplitRect, s: SplitRect) bool {
    const next = s.row + s.rows + 1;
    for (splits) |o| {
        if (o.row == next and o.col < s.col + s.cols and s.col < o.col + o.cols) return true;
    }
    return false;
}

/// Whether split `i` has a statusline of its own on the grid 1 row below it,
/// by 'laststatus': 2 always; 1 with two windows or more; 0 when another
/// window follows below; 3 never (a separator row parts the windows, and the
/// one global statusline stays on grid 1).
pub fn hasStatus(splits: []const SplitRect, i: usize, laststatus: u8) bool {
    return switch (laststatus) {
        2 => true,
        1 => splits.len >= 2,
        0 => windowBelow(splits, splits[i]),
        else => false,
    };
}

/// The pixel layout of `splits` on a grid 1 of `grid_rows` x `grid_cols`.
///
/// Pre (else an error, and the caller draws one editor card instead; the
/// layout comes from Neovim, so a bad one must not stop the GUI):
///   - cell sizes > 0, margin, padding and gap >= 0, gap + 2 * padding > 0;
///   - at most max_splits splits, none empty, none overlapping, each with
///     its statusline row inside grid 1.
/// Post:
///   - each card holds its grid (`cols * cell_w` x `rows * cell_h`) past the
///     padding, and its statusline row below the grid when it has one;
///   - no two cards overlap, and two cards meeting at a boundary are
///     exactly `gap_px` apart;
///   - cards sharing a boundary line up on it.
pub fn layout(splits: []const SplitRect, grid_rows: u32, grid_cols: u32, m: Metrics, area: Area) LayoutError!Layout {
    if (m.cell_w_px <= 0 or m.cell_h_px <= 0 or m.margin_px < 0 or m.padding_px < 0 or m.gap_px < 0 or
        m.gap_px + 2 * m.padding_px <= 0) return error.InvalidMetrics;
    if (splits.len > max_splits) return error.TooManySplits;

    const step = m.gap_px + 2 * m.padding_px;
    const edge_step = m.gap_px + m.padding_px;
    var out: Layout = .{
        .x = .{ .origin_px = area.left + m.margin_px + m.padding_px, .cell_px = m.cell_w_px, .boundary_step_px = step, .edge_step_px = edge_step },
        .y = .{ .origin_px = area.top + m.margin_px + m.padding_px, .cell_px = m.cell_h_px, .boundary_step_px = step, .edge_step_px = edge_step },
    };

    for (splits, 0..) |s, i| {
        const status_rows: u32 = @intFromBool(s.has_status);
        if (s.rows == 0 or s.cols == 0) return error.InvalidLayout;
        if (@as(u64, s.col) + s.cols > grid_cols or @as(u64, s.row) + s.rows + status_rows > grid_rows) return error.InvalidLayout;
        for (splits[0..i]) |o| if (overlaps(s, o)) return error.InvalidLayout;
        // The separator column right of a window not at the grid's edge.
        if (s.col + s.cols < grid_cols) try insertBoundary(&out.x, .{ .cell = s.col + s.cols, .kind = .replace });
        // Below a window: its statusline (kept in its card, the gap after
        // it), or a separator row when it has none and another window
        // follows. The row under the bottom windows (a global statusline,
        // the cmdline) is not a separator and keeps its cell; the gap comes
        // after the window's last row so the card's padding stays off it.
        const below = s.row + s.rows;
        if (s.has_status and s.status_in_gap) {
            // A gap before the statusline row and one after it: the row
            // stands alone between the cards.
            try insertBoundary(&out.y, .{ .cell = below - 1, .kind = .after });
            if (below + 1 < grid_rows) try insertBoundary(&out.y, .{ .cell = below, .kind = .after });
        } else if (s.has_status) {
            const kind: BoundaryKind = if (windowBelow(splits, s)) .after else .edge;
            if (below + 1 < grid_rows) try insertBoundary(&out.y, .{ .cell = below, .kind = kind });
        } else if (windowBelow(splits, s)) {
            try insertBoundary(&out.y, .{ .cell = below, .kind = .replace });
        } else if (below < grid_rows) {
            try insertBoundary(&out.y, .{ .cell = below - 1, .kind = .edge });
        }
    }

    var bottom_rows: u32 = 0;
    for (splits) |s| bottom_rows = @max(bottom_rows, s.row + s.rows + @intFromBool(s.has_status));
    out.rows_below = bottom_rows > 0 and bottom_rows < grid_rows;

    for (splits) |s| {
        const status_rows: u32 = @intFromBool(s.has_status and !s.status_in_gap);
        const gx = out.x.edgePx(s.col);
        const gy = out.y.edgePx(s.row);
        const right = out.x.edgePx(s.col + s.cols);
        // From the last row's start: a boundary after that row (a bottom
        // window without a statusline) lies past the grid, not in it.
        const grid_bottom = out.y.edgePx(s.row + s.rows - 1) + m.cell_h_px;
        const bottom = grid_bottom + @as(i32, @intCast(status_rows)) * m.cell_h_px;
        out.cards_buf[out.cards_len] = .{
            .grid_id = s.grid_id,
            .x_px = gx - m.padding_px,
            .y_px = gy - m.padding_px,
            .w_px = right - gx + 2 * m.padding_px,
            .h_px = bottom - gy + 2 * m.padding_px,
            .grid_x_px = gx,
            .grid_y_px = gy,
            .status_x_px = if (s.has_status) gx else null,
            .status_y_px = if (s.has_status) out.y.edgePx(s.row + s.rows) else null,
        };
        out.cards_len += 1;
    }
    return out;
}

/// The grid 1 size that fits `drawable` with this layout's boundaries: the
/// most cells whose mapped extent, plus the margin and padding after the
/// last cell and the area's far edges, stay inside it. At least 1 x 1.
/// The boundaries are the current layout's; Neovim re-splits a resized
/// grid in proportion and keeps their number, so one answer settles it.
pub fn gridSizeFor(l: *const Layout, drawable_w_px: i32, drawable_h_px: i32, m: Metrics, area: Area) struct { rows: u32, cols: u32 } {
    const end_w = m.padding_px + m.margin_px + area.right;
    return .{
        .rows = fitCells(&l.y, drawable_h_px, l.endHPx(m, area)),
        .cols = fitCells(&l.x, drawable_w_px, end_w),
    };
}

/// Widen the cards at grid 1's right edge out to the drawable's, less the
/// margin and the area: gridSizeFor leaves up to a cell of slack after the
/// last column, which would otherwise show as ground wider than the left
/// margin. Only the cards grow; the grids and the map stay where they are.
/// Pre: `l` is layout(splits, _, grid_cols, m, area).
pub fn stretchRightEdge(l: *Layout, splits: []const SplitRect, grid_cols: u32, drawable_w_px: i32, m: Metrics, area: Area) void {
    std.debug.assert(splits.len == l.cards_len);
    const right_px = drawable_w_px - area.right - m.margin_px;
    for (splits, l.cards_buf[0..l.cards_len]) |s, *c| {
        if (s.col + s.cols != grid_cols) continue;
        if (right_px > c.x_px + c.w_px) c.w_px = right_px - c.x_px;
    }
}

/// The vertical counterpart of stretchRightEdge. gridSizeFor leaves up to a
/// cell of slack under the last row. When grid 1 has rows under the bottom
/// windows (a global statusline, the cmdline), the slack goes before them:
/// added to the step over the boundary after the bottom windows (its
/// `extra_px`, so the map, the segments and the pointer follow), and the
/// bottom cards grow down by it. Those rows then end where a full drawable
/// would put them. With no row under the windows the bottom cards grow to
/// the drawable's bottom, less the margin and the area. The grids stay
/// where they are.
/// Pre: `l` is layout(splits, grid_rows, _, m, area), not stretched before.
pub fn stretchBottomEdge(l: *Layout, splits: []const SplitRect, grid_rows: u32, drawable_h_px: i32, m: Metrics, area: Area) void {
    std.debug.assert(splits.len == l.cards_len);
    var bottom: u32 = 0;
    for (splits) |s| bottom = @max(bottom, s.row + s.rows + @intFromBool(s.has_status));
    if (bottom == 0) return;
    var grow_px: i32 = 0;
    if (bottom < grid_rows) {
        const slack_px = drawable_h_px - l.y.extentPx(grid_rows, l.endHPx(m, area));
        if (slack_px <= 0) return;
        const b = for (l.y.buf[0..@min(l.y.len, max_boundaries)]) |*b| {
            if (b.cell == bottom - 1) break b;
        } else return;
        b.extra_px += slack_px;
        grow_px = slack_px;
    }
    const bottom_px = drawable_h_px - area.bottom - m.margin_px;
    for (splits, l.cards_buf[0..l.cards_len]) |s, *c| {
        if (s.row + s.rows + @intFromBool(s.has_status) != bottom) continue;
        if (grow_px > 0) {
            c.h_px += grow_px;
        } else if (bottom_px > c.y_px + c.h_px) {
            c.h_px = bottom_px - c.y_px;
        }
    }
}

fn fitCells(axis: *const AxisMap, drawable_px: i32, end_px: i32) u32 {
    // Every boundary counts, wherever the fitted count ends: each lies inside
    // the grid it was made from, and Neovim keeps them all through the resize.
    // Leaving out those past the fitted count asked for a size whose own
    // layout no longer fit (a shrink past the bottom statusline's boundary),
    // and a second round trip.
    var gaps_px: i32 = 0;
    for (axis.boundaries()) |b| gaps_px += axis.kindExtraPx(b.kind);
    const room_px = drawable_px - axis.origin_px - gaps_px - end_px;
    return @max(1, std.math.lossyCast(u32, @divFloor(room_px, axis.cell_px)));
}

/// The Neovim cell (grid 1 coordinates) under surface pixel (`x_px`,
/// `y_px`). Pure, and lock-free for a frontend holding a copy of `m`.
///   - In a window's grid, or its statusline row: the cell of that window
///     the pixel is drawn from (a grid and its statusline run on from their
///     own origin, not through the map).
///   - Anywhere else (a gap, a padding, the margin): the cell the inverse map
///     gives, a separator or a statusline next to it, so Neovim takes a drag
///     there for a window resize.
/// The caller resolves the cell to a grid as for any cell
/// (zonvie_core_resolve_pointer_grid), floats included.
pub fn cellAtPx(m: *const Map, x_px: i32, y_px: i32) struct { row: u32, col: u32 } {
    if (m.x.cell_px <= 0 or m.y.cell_px <= 0) return .{ .row = 0, .col = 0 };
    for (m.windows[0..@min(m.len, max_splits)]) |w| {
        const gw = @as(i32, @intCast(w.cols)) * m.x.cell_px;
        if (x_px < w.grid_x_px or x_px >= w.grid_x_px + gw) continue;
        const col = w.col + @as(u32, @intCast(@divFloor(x_px - w.grid_x_px, m.x.cell_px)));
        const gh = @as(i32, @intCast(w.rows)) * m.y.cell_px;
        if (y_px >= w.grid_y_px and y_px < w.grid_y_px + gh)
            return .{ .row = w.row + @as(u32, @intCast(@divFloor(y_px - w.grid_y_px, m.y.cell_px))), .col = col };
        if (w.status != 0 and y_px >= w.status_y_px and y_px < w.status_y_px + m.y.cell_px)
            return .{ .row = w.row + w.rows, .col = col };
    }
    return .{ .row = m.y.cellAt(y_px), .col = m.x.cellAt(x_px) };
}

// ---------------------------------------------------------------------------
// Tests

const test_m: Metrics = .{ .cell_w_px = 10, .cell_h_px = 20, .margin_px = 12, .padding_px = 12, .gap_px = 12 };

/// Two windows side by side on an 81 x 30 grid: 40 cols, separator at 40,
/// 40 cols; both with a statusline on row 28 (cmdline on row 29).
const side_by_side = [_]SplitRect{
    .{ .grid_id = 2, .row = 0, .col = 0, .rows = 28, .cols = 40, .has_status = true },
    .{ .grid_id = 3, .row = 0, .col = 41, .rows = 28, .cols = 40, .has_status = true },
};

test "edgePx and cellAt are inverse and strictly increasing over boundaries" {
    const l = try layout(&side_by_side, 30, 81, test_m, .{});
    var prev: i32 = std.math.minInt(i32);
    for (0..82) |i| {
        const c: u32 = @intCast(i);
        const px = l.x.edgePx(c);
        try std.testing.expect(px > prev);
        prev = px;
        try std.testing.expectEqual(c, l.x.cellAt(px));
    }
}

test "the gap and both paddings map to the separator cell" {
    const l = try layout(&side_by_side, 30, 81, test_m, .{});
    const left = l.cardFor(2).?;
    const right = l.cardFor(3).?;
    // Exactly gap_px between the cards.
    try std.testing.expectEqual(test_m.gap_px, right.x_px - (left.x_px + left.w_px));
    // From the left grid's last pixel + 1 to the right grid's first pixel - 1.
    var x = left.grid_x_px + 40 * test_m.cell_w_px;
    while (x < right.grid_x_px) : (x += 1) try std.testing.expectEqual(@as(u32, 40), l.x.cellAt(x));
    const m = toMap(&l, &side_by_side, 30, 81);
    const in_gap = cellAtPx(&m, left.x_px + left.w_px + 1, left.grid_y_px + 3 * 20);
    try std.testing.expectEqual(@as(u32, 3), in_gap.row);
    try std.testing.expectEqual(@as(u32, 40), in_gap.col);
    // Right grid's first cell is Neovim's (0, 41).
    const first = cellAtPx(&m, right.grid_x_px, right.grid_y_px);
    try std.testing.expectEqual(@as(u32, 41), first.col);
}

test "a card holds its grid and statusline inside the padding" {
    const l = try layout(&side_by_side, 30, 81, test_m, .{ .top = 40 });
    const c = l.cardFor(2).?;
    try std.testing.expectEqual(@as(i32, 40 + 12), c.y_px);
    try std.testing.expectEqual(c.x_px + test_m.padding_px, c.grid_x_px);
    try std.testing.expectEqual(c.y_px + test_m.padding_px, c.grid_y_px);
    try std.testing.expectEqual(c.grid_y_px + 28 * 20, c.status_y_px.?);
    try std.testing.expectEqual(c.status_y_px.? + 20 + test_m.padding_px, c.y_px + c.h_px);
}

test "a statusline row between stacked windows keeps its cell and is followed by the gap" {
    const stacked = [_]SplitRect{
        .{ .grid_id = 2, .row = 0, .col = 0, .rows = 10, .cols = 80, .has_status = true },
        .{ .grid_id = 3, .row = 11, .col = 0, .rows = 17, .cols = 80, .has_status = true },
    };
    const l = try layout(&stacked, 30, 80, test_m, .{});
    const top = l.cardFor(2).?;
    const bottom = l.cardFor(3).?;
    try std.testing.expectEqual(test_m.gap_px, bottom.y_px - (top.y_px + top.h_px));
    // A drag in the gap is a drag on the upper window's statusline row.
    try std.testing.expectEqual(@as(u32, 10), l.y.cellAt(top.y_px + top.h_px + 1));
    const m = toMap(&l, &stacked, 30, 80);
    try std.testing.expectEqual(@as(u32, 11), cellAtPx(&m, bottom.grid_x_px, bottom.grid_y_px).row);
    // The upper window's statusline, at its card's bottom, is row 10.
    try std.testing.expectEqual(@as(u32, 10), cellAtPx(&m, top.grid_x_px + 5, top.status_y_px.? + 1).row);
}

test "cards that share a boundary line up on it" {
    // Left column split in two, right window full height.
    const tree = [_]SplitRect{
        .{ .grid_id = 2, .row = 0, .col = 0, .rows = 13, .cols = 40, .has_status = true },
        .{ .grid_id = 3, .row = 14, .col = 0, .rows = 14, .cols = 40, .has_status = true },
        .{ .grid_id = 4, .row = 0, .col = 41, .rows = 28, .cols = 39, .has_status = true },
    };
    const l = try layout(&tree, 30, 80, test_m, .{});
    const a = l.cardFor(2).?;
    const b = l.cardFor(3).?;
    const c = l.cardFor(4).?;
    try std.testing.expectEqual(a.x_px + a.w_px, b.x_px + b.w_px);
    try std.testing.expectEqual(a.y_px, c.y_px);
    try std.testing.expectEqual(b.y_px + b.h_px, c.y_px + c.h_px);
}

test "a bad layout is an error, not a crash" {
    const overlapping = [_]SplitRect{
        .{ .grid_id = 2, .row = 0, .col = 0, .rows = 10, .cols = 50, .has_status = false },
        .{ .grid_id = 3, .row = 5, .col = 40, .rows = 10, .cols = 40, .has_status = false },
    };
    try std.testing.expectError(error.InvalidLayout, layout(&overlapping, 30, 80, test_m, .{}));
    const outside = [_]SplitRect{.{ .grid_id = 2, .row = 0, .col = 0, .rows = 30, .cols = 80, .has_status = true }};
    try std.testing.expectError(error.InvalidLayout, layout(&outside, 30, 80, test_m, .{}));
    var many: [max_splits + 1]SplitRect = undefined;
    for (&many, 0..) |*s, i| s.* = .{ .grid_id = @intCast(i + 2), .row = 0, .col = @intCast(i * 2), .rows = 1, .cols = 1, .has_status = false };
    try std.testing.expectError(error.TooManySplits, layout(&many, 30, 200, test_m, .{}));
    try std.testing.expectError(error.InvalidMetrics, layout(&side_by_side, 30, 81, .{ .cell_w_px = 0, .cell_h_px = 20, .margin_px = 0, .padding_px = 0, .gap_px = 1 }, .{}));
}

test "gridSizeFor fits the mapped extent inside the drawable and round-trips" {
    const l = try layout(&side_by_side, 30, 81, test_m, .{ .top = 40 });
    const end_w = test_m.padding_px + test_m.margin_px;
    // The width the current 81 cols take is answered with 81 cols.
    const w = l.x.extentPx(81, end_w);
    const h = l.y.extentPx(30, end_w);
    const size = gridSizeFor(&l, w, h, test_m, .{ .top = 40 });
    try std.testing.expectEqual(@as(u32, 81), size.cols);
    try std.testing.expectEqual(@as(u32, 30), size.rows);
    // One pixel less loses a column.
    try std.testing.expectEqual(@as(u32, 80), gridSizeFor(&l, w - 1, h, test_m, .{ .top = 40 }).cols);
}

test "gridSizeFor settles a shrink in one answer when the boundary lies past the fitted rows" {
    // One window, its statusline and the cmdline on 30 rows; the 600 px
    // drawable holds fewer. The boundary after the statusline (cell 28) is
    // past the answer, yet Neovim keeps it inside the resized grid.
    const one = [_]SplitRect{.{ .grid_id = 2, .row = 0, .col = 0, .rows = 28, .cols = 100, .has_status = true }};
    const l = try layout(&one, 30, 100, test_m, .{});
    const size = gridSizeFor(&l, 1000, 600, test_m, .{});
    const resized = [_]SplitRect{.{ .grid_id = 2, .row = 0, .col = 0, .rows = size.rows - 2, .cols = size.cols, .has_status = true }};
    const l2 = try layout(&resized, size.rows, size.cols, test_m, .{});
    try std.testing.expectEqual(size.rows, gridSizeFor(&l2, 1000, 600, test_m, .{}).rows);
    try std.testing.expectEqual(size.cols, gridSizeFor(&l2, 1000, 600, test_m, .{}).cols);
    try std.testing.expect(l2.y.extentPx(size.rows, l2.endHPx(test_m, .{})) <= 600);
}

test "stretchRightEdge takes the slack after the last column into the right cards" {
    var l = try layout(&side_by_side, 30, 81, test_m, .{});
    const end_w = test_m.padding_px + test_m.margin_px;
    // A drawable 7 px wider than 81 cols need: the slack fitCells leaves.
    const w = l.x.extentPx(81, end_w) + 7;
    try std.testing.expectEqual(@as(u32, 81), gridSizeFor(&l, w, 1000, test_m, .{}).cols);
    const left_before = l.cards()[0];
    const right_before = l.cards()[1];
    stretchRightEdge(&l, &side_by_side, 81, w, test_m, .{});
    // The left card is untouched; the right one now ends a margin from the edge.
    try std.testing.expectEqual(left_before, l.cards()[0]);
    const r = l.cards()[1];
    try std.testing.expectEqual(right_before.x_px, r.x_px);
    try std.testing.expectEqual(w - test_m.margin_px, r.x_px + r.w_px);
    try std.testing.expectEqual(right_before.w_px + 7, r.w_px);
    try std.testing.expectEqual(right_before.grid_x_px, r.grid_x_px);
}

test "stretchBottomEdge puts the slack before the rows under the windows" {
    var l = try layout(&side_by_side, 30, 81, test_m, .{});
    // The cmdline is in no card: only the margin follows it.
    const end = test_m.margin_px;
    try std.testing.expectEqual(end, l.endHPx(test_m, .{}));
    // A drawable 9 px taller than 30 rows need.
    const h = l.y.extentPx(30, end) + 9;
    const before_cmdline = l.y.edgePx(29);
    const cards_before = l.cards_buf;
    stretchBottomEdge(&l, &side_by_side, 30, h, test_m, .{});
    // The cmdline (row 29) moves down by the slack and ends where the
    // drawable does, less the margin, as far from it as the top card is
    // from the top; the grid fit ignores it.
    try std.testing.expectEqual(test_m.margin_px, l.cards()[0].y_px);
    try std.testing.expectEqual(h - test_m.margin_px, l.y.edgePx(30));
    try std.testing.expectEqual(before_cmdline + 9, l.y.edgePx(29));
    try std.testing.expectEqual(h, l.y.extentPx(30, end));
    try std.testing.expectEqual(@as(u32, 30), gridSizeFor(&l, 1000, h, test_m, .{}).rows);
    // Both cards grow down by the slack; their grids stay.
    for (l.cards(), cards_before[0..2]) |c, b| {
        try std.testing.expectEqual(b.h_px + 9, c.h_px);
        try std.testing.expectEqual(b.grid_y_px, c.grid_y_px);
        try std.testing.expectEqual(b.status_y_px, c.status_y_px);
    }
    // The pointer: the cmdline's first pixel is row 29, the slack the
    // statusline row's.
    try std.testing.expectEqual(@as(u32, 29), l.y.cellAt(l.y.edgePx(29)));
    try std.testing.expectEqual(@as(u32, 28), l.y.cellAt(l.y.edgePx(29) - 1));
}

test "stretchBottomEdge grows the bottom cards to the margin with no row under them" {
    const full = [_]SplitRect{
        .{ .grid_id = 2, .row = 0, .col = 0, .rows = 30, .cols = 40, .has_status = false },
        .{ .grid_id = 3, .row = 0, .col = 41, .rows = 30, .cols = 40, .has_status = false },
    };
    var l = try layout(&full, 30, 81, test_m, .{});
    const h = l.y.extentPx(30, test_m.padding_px + test_m.margin_px) + 5;
    stretchBottomEdge(&l, &full, 30, h, test_m, .{});
    for (l.cards()) |c| try std.testing.expectEqual(h - test_m.margin_px, c.y_px + c.h_px);
}

test "hasStatus follows laststatus" {
    const stacked = [_]SplitRect{
        .{ .grid_id = 2, .row = 0, .col = 0, .rows = 10, .cols = 80, .has_status = false },
        .{ .grid_id = 3, .row = 11, .col = 0, .rows = 17, .cols = 80, .has_status = false },
    };
    try std.testing.expect(hasStatus(&stacked, 1, 2));
    try std.testing.expect(hasStatus(&stacked, 1, 1));
    try std.testing.expect(!hasStatus(stacked[0..1], 0, 1));
    // 0: the upper window keeps a statusline as the separator, the last none.
    try std.testing.expect(hasStatus(&stacked, 0, 0));
    try std.testing.expect(!hasStatus(&stacked, 1, 0));
    try std.testing.expect(!hasStatus(&stacked, 0, 3));
}

test "a statusline at its card's bottom below a shorter grid still hits its own row" {
    // Left: one window over the full height; right: two stacked windows, so
    // the right column's statusline boundary at row 13 stretches the left
    // window's card past its text.
    const tree = [_]SplitRect{
        .{ .grid_id = 2, .row = 0, .col = 0, .rows = 28, .cols = 40, .has_status = true },
        .{ .grid_id = 3, .row = 0, .col = 41, .rows = 13, .cols = 39, .has_status = true },
        .{ .grid_id = 4, .row = 14, .col = 41, .rows = 14, .cols = 39, .has_status = true },
    };
    const l = try layout(&tree, 30, 80, test_m, .{});
    const m = toMap(&l, &tree, 30, 80);
    const left = l.cardFor(2).?;
    // The left status lies a boundary below its grid's last row.
    try std.testing.expect(left.status_y_px.? > left.grid_y_px + 28 * 20);
    try std.testing.expectEqual(@as(u32, 28), cellAtPx(&m, left.grid_x_px + 1, left.status_y_px.? + 1).row);
    // The slack between them falls back to the map, which stays inside the
    // window's own rows: a click there lands in the window, not a neighbour.
    const slack = cellAtPx(&m, left.grid_x_px + 1, left.grid_y_px + 28 * 20 + 1);
    try std.testing.expect(slack.row < 28);
    try std.testing.expect(slack.col < 40);
}

test "laststatus=3: a separator row between windows, the global statusline keeps its cell" {
    // Rows 0-9, separator 10, rows 11-27, global statusline 28, cmdline 29.
    const stacked = [_]SplitRect{
        .{ .grid_id = 2, .row = 0, .col = 0, .rows = 10, .cols = 80, .has_status = false },
        .{ .grid_id = 3, .row = 11, .col = 0, .rows = 17, .cols = 80, .has_status = false },
    };
    const l = try layout(&stacked, 30, 80, test_m, .{});
    // The separator row, and the gap after the bottom window's last row.
    try std.testing.expectEqual(@as(usize, 2), l.y.boundaries().len);
    try std.testing.expectEqual(Boundary{ .cell = 10, .kind = .replace }, l.y.boundaries()[0]);
    try std.testing.expectEqual(Boundary{ .cell = 27, .kind = .edge }, l.y.boundaries()[1]);
    const top = l.cardFor(2).?;
    try std.testing.expectEqual(test_m.gap_px, l.cardFor(3).?.y_px - (top.y_px + top.h_px));
    // The global statusline row is a whole cell right after the last grid.
    try std.testing.expectEqual(l.y.edgePx(28) + test_m.cell_h_px, l.y.edgePx(29));
}

test "laststatus=0: the statusline between two windows stands in the gap, outside both cards" {
    // Rows 0-9, statusline 10, rows 11-28, cmdline 29.
    const stacked = [_]SplitRect{
        .{ .grid_id = 2, .row = 0, .col = 0, .rows = 10, .cols = 80, .has_status = true, .status_in_gap = true },
        .{ .grid_id = 3, .row = 11, .col = 0, .rows = 18, .cols = 80, .has_status = false },
    };
    const l = try layout(&stacked, 30, 80, test_m, .{});
    const top = l.cardFor(2).?;
    const bottom = l.cardFor(3).?;
    // The top card holds its grid alone.
    try std.testing.expectEqual(top.grid_y_px + 10 * test_m.cell_h_px + test_m.padding_px, top.y_px + top.h_px);
    // The row sits gap + padding below the top card and above the bottom one.
    const sy = top.status_y_px.?;
    try std.testing.expectEqual(top.y_px + top.h_px + test_m.gap_px + test_m.padding_px, sy);
    try std.testing.expectEqual(sy + test_m.cell_h_px + test_m.gap_px + test_m.padding_px, bottom.y_px);
    // A drag anywhere between the cards is a drag on the statusline row.
    try std.testing.expectEqual(@as(u32, 10), l.y.cellAt(sy));
    // Its segment lies in no card, so a frontend draws it frameless.
    var segs: [max_segments]Segment = undefined;
    const n = rootSegments(&l, &stacked, 30, 80, &segs);
    try std.testing.expect(n >= 1);
    try std.testing.expectEqual(@as(u32, 10), segs[0].row);
    for (l.cards()) |c| {
        const inside = segs[0].y_px >= c.y_px and segs[0].y_px + test_m.cell_h_px <= c.y_px + c.h_px;
        try std.testing.expect(!inside);
    }
}

test "a separator cell larger than gap and paddings still maps monotonically" {
    const big: Metrics = .{ .cell_w_px = 40, .cell_h_px = 80, .margin_px = 2, .padding_px = 2, .gap_px = 4 };
    const l = try layout(&side_by_side, 30, 81, big, .{});
    var prev: i32 = std.math.minInt(i32);
    for (0..82) |i| {
        const px = l.x.edgePx(@intCast(i));
        try std.testing.expect(px > prev);
        prev = px;
        try std.testing.expectEqual(@as(u32, @intCast(i)), l.x.cellAt(px));
    }
    const left = l.cardFor(2).?;
    try std.testing.expectEqual(big.gap_px, l.cardFor(3).?.x_px - (left.x_px + left.w_px));
}

test "rootSegments: each statusline in its card, the cmdline rows below at the x origin" {
    const l = try layout(&side_by_side, 30, 81, test_m, .{});
    var segs: [max_segments]Segment = undefined;
    const n = rootSegments(&l, &side_by_side, 30, 81, &segs);
    try std.testing.expectEqual(@as(u32, 3), n);
    const right = l.cardFor(3).?;
    try std.testing.expectEqual(Segment{ .row = 28, .rows = 1, .col = 41, .cols = 40, .x_px = right.status_x_px.?, .y_px = right.status_y_px.? }, segs[1]);
    // Row 29 (cmdline) spans the separator column, so it runs on unmapped.
    try std.testing.expectEqual(Segment{ .row = 29, .rows = 1, .col = 0, .cols = 81, .x_px = l.x.origin_px, .y_px = l.y.edgePx(29) }, segs[2]);
    // Below both cards, past the padding.
    try std.testing.expect(segs[2].y_px >= right.y_px + right.h_px);
}

test "rootSegments: a tabline above, a laststatus=3 statusline below, no separator row" {
    const stacked = [_]SplitRect{
        .{ .grid_id = 2, .row = 1, .col = 0, .rows = 10, .cols = 80, .has_status = false },
        .{ .grid_id = 3, .row = 12, .col = 0, .rows = 16, .cols = 80, .has_status = false },
    };
    const l = try layout(&stacked, 30, 80, test_m, .{});
    var segs: [max_segments]Segment = undefined;
    const n = rootSegments(&l, &stacked, 30, 80, &segs);
    try std.testing.expectEqual(@as(u32, 2), n);
    try std.testing.expectEqual(@as(u32, 0), segs[0].row);
    try std.testing.expectEqual(@as(u32, 1), segs[0].rows);
    try std.testing.expectEqual(@as(u32, 28), segs[1].row);
    try std.testing.expectEqual(@as(u32, 2), segs[1].rows);
    try std.testing.expectEqual(@as(u32, 2), toMap(&l, &stacked, 30, 80).segments_len);
}

test "laststatus=3: the cards end a gap above the global statusline" {
    const side = [_]SplitRect{
        .{ .grid_id = 2, .row = 0, .col = 0, .rows = 28, .cols = 40, .has_status = false },
        .{ .grid_id = 3, .row = 0, .col = 41, .rows = 28, .cols = 39, .has_status = false },
    };
    const l = try layout(&side, 30, 80, test_m, .{});
    var segs: [max_segments]Segment = undefined;
    const n = rootSegments(&l, &side, 30, 80, &segs);
    try std.testing.expectEqual(@as(u32, 1), n);
    try std.testing.expectEqual(@as(u32, 28), segs[0].row);
    for (l.cards()) |c| {
        // The grid keeps its height; row 28 starts the gap past the card,
        // with no padding of its own above it.
        try std.testing.expectEqual(c.grid_y_px + 28 * test_m.cell_h_px + test_m.padding_px, c.y_px + c.h_px);
        try std.testing.expectEqual(c.y_px + c.h_px + test_m.gap_px, segs[0].y_px);
    }
}
