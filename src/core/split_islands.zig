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

/// The most split windows one layout holds; past it the surface gets one
/// editor card (editorCardSplit). Also the frontends' card array length.
pub const max_splits: usize = 32;
/// The main surface's root grid. Never a split window's id, so a card or a
/// map window with this id is the editor card: all of grid 1 in one card.
pub const root_grid_id: i64 = 1;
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

/// `.edge`: as `.after`, for the boundary between the cards and the
/// full-width rows outside them: after the bottom windows' last row (a global
/// statusline, the cmdline under them), and after the last row above the top
/// windows (a tabline). Its step is the axis' `edge_step_px`, a tighter one
/// than between two cards: those rows are in no card and have no padding.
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

/// A run of plain cells on one axis (AxisMap.latticeRuns).
pub const LatticeRun = struct { from_px: f32, origin_px: f32 };
pub const lattice_runs_max: usize = max_boundaries + 1;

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

    /// The axis as runs of plain cells, for a consumer that maps a pixel by
    /// `cell = floor((px - origin) / cell_px)` (a shader): run `i` holds the
    /// pixels from `out[i].from_px` up to the next run's, and the first one
    /// every pixel before that too. Within a run edgePx(c) is
    /// `origin_px + c * cell_px` for every cell drawn there. A run ends
    /// halfway through the pixels a boundary adds: the near half is the
    /// padding of the card before it, the far half of the card after.
    /// Post: 1 <= result <= lattice_runs_max; from_px ascending.
    pub fn latticeRuns(self: *const AxisMap, out: *[lattice_runs_max]LatticeRun) usize {
        var origin = self.origin_px;
        out[0] = .{ .from_px = @floatFromInt(self.origin_px), .origin_px = @floatFromInt(origin) };
        var n: usize = 1;
        for (self.boundaries()) |b| {
            const extra = self.extraPx(b);
            const edge = origin + @as(i32, @intCast(b.cell)) * self.cell_px;
            // `.replace`: the cell itself is the gap. Else the cell is
            // drawn and the added pixels follow it.
            const added_from = if (b.kind == .replace) edge else edge + self.cell_px;
            const added = if (b.kind == .replace) self.cell_px + extra else extra;
            origin += extra;
            out[n] = .{
                .from_px = @as(f32, @floatFromInt(added_from)) + @as(f32, @floatFromInt(added)) * 0.5,
                .origin_px = @floatFromInt(origin),
            };
            n += 1;
        }
        return n;
    }

    /// The pixels `cells` cells take on this axis with its boundaries, the
    /// origin and the margin and padding after the last cell.
    pub fn extentPx(self: *const AxisMap, cells: u32, end_px: i32) i32 {
        return self.edgePx(cells) + end_px;
    }
};

pub const LayoutError = error{ TooManySplits, InvalidLayout, InvalidMetrics };
/// Why a surface has the one editor card instead of its windows' cards: no
/// layout of them (LayoutError), or one whose fit Neovim does not hold
/// (`FitRefused`, Core.wantedMainGrid).
pub const Fallback = LayoutError || error{FitRefused};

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
    /// The pixels after grid 1's last column and last row (the padding of a
    /// card there, the margin, the area's far edge): what a drawable needs
    /// past the mapped cells. `end_h_px` is endHPx.
    end_w_px: i32 = 0,
    end_h_px: i32 = 0,

    pub fn cards(self: *const Layout) []const Card {
        return self.cards_buf[0..self.cards_len];
    }

    /// The pixels after grid 1's last row: the margin, plus the bottom
    /// card's padding when that row is in a card.
    pub fn endHPx(self: *const Layout, m: Metrics, area: Area) i32 {
        return (if (self.rows_below) 0 else m.padding_px) + m.margin_px + area.bottom;
    }

    /// Whether this is layout() of editorCardSplit: one card round grid 1.
    pub fn isEditorCard(self: *const Layout) bool {
        return self.cards_len == 1 and self.cards_buf[0].grid_id == root_grid_id;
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
    /// Grid 1's size in cells; 0 x 0 in a map that was not made by toMap.
    grid_rows: u32 = 0,
    grid_cols: u32 = 0,
    /// Layout.end_w_px / end_h_px.
    end_w_px: i32 = 0,
    end_h_px: i32 = 0,
    /// Where grid 1 ends (surface px): the bottom of its lowest card or
    /// segment. Nothing of the main surface's layers is drawn below it.
    root_bottom_px: i32 = 0,
    _pad3: u32 = 0,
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
/// and so run on from the map's x origin. For the editor card
/// (editorCardSplit) one segment: all of grid 1 at the card's grid origin.
/// Post: segments do not overlap, and none covers a split window's grid cell.
pub fn rootSegments(l: *const Layout, splits: []const SplitRect, grid_rows: u32, grid_cols: u32, out: *[max_segments]Segment) u32 {
    std.debug.assert(splits.len == l.cards_len);
    if (splits.len == 1 and splits[0].grid_id == root_grid_id) {
        out[0] = .{ .row = 0, .rows = grid_rows, .col = 0, .cols = grid_cols, .x_px = l.cards_buf[0].grid_x_px, .y_px = l.cards_buf[0].grid_y_px };
        return 1;
    }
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
    var m: Map = .{ .x = l.x, .y = l.y, .len = @intCast(l.cards_len), .grid_rows = grid_rows, .grid_cols = grid_cols, .end_w_px = l.end_w_px, .end_h_px = l.end_h_px };
    m.segments_len = rootSegments(l, splits, grid_rows, grid_cols, &m.segments);
    for (l.cards()) |c| m.root_bottom_px = @max(m.root_bottom_px, c.y_px + c.h_px);
    for (m.segments[0..m.segments_len]) |s| m.root_bottom_px = @max(m.root_bottom_px, s.y_px + @as(i32, @intCast(s.rows)) * l.y.cell_px);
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

    // Rows above the top windows (a tabline) are in no card: they start at
    // the margin with no padding, and the top cards start a gap below them,
    // as the rows under the bottom windows end at the margin a gap below the
    // bottom cards.
    var top_rows: u32 = if (splits.len == 0) 0 else grid_rows;
    for (splits) |s| top_rows = @min(top_rows, s.row);
    if (top_rows > 0) {
        out.y.origin_px = area.top + m.margin_px;
        try insertBoundary(&out.y, .{ .cell = top_rows - 1, .kind = .edge });
    }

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
    out.end_w_px = m.padding_px + m.margin_px + area.right;
    out.end_h_px = out.endHPx(m, area);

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

/// The editor card: grid 1 itself as the one "window" of a layout, for a
/// surface whose split windows cannot be laid out (more than max_splits, a
/// layout that breaks layout()'s preconditions, or none yet). layout() of it
/// gives one card round all of grid 1, margin and padding on every side, no
/// boundary, and the split layers on the plain cell lattice from the card's
/// grid origin: the look of the editor island, through the same contract.
pub fn editorCardSplit(grid_rows: u32, grid_cols: u32) SplitRect {
    return .{ .grid_id = root_grid_id, .row = 0, .col = 0, .rows = grid_rows, .cols = grid_cols, .has_status = false };
}

/// The grid 1 size that fits `drawable` with this layout's boundaries: the
/// most cells whose mapped extent, plus the margin and padding after the
/// last cell and the area's far edges, stay inside it. At least 1 x 1.
/// The boundaries are the current layout's. Neovim keeps a window tree's
/// boundaries through a resize only while every window keeps its minimum
/// size: past that the windows run off the grid (columns), or Neovim gives
/// another size than asked (rows). The fitted size is smaller than the
/// drawable's plain cells by the boundaries' pixels, so a tree can hold at
/// the latter and not at the former; the caller must not take the fit for
/// granted (Core.wantedMainGrid).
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

/// The pixels `cells` cells need on `axis`: fitCells' inverse. The slack a
/// stretch put on a boundary (`extra_px`) is not needed and left out.
fn fitExtentPx(axis: *const AxisMap, cells: u32, end_px: i32) i32 {
    var px: i64 = @as(i64, axis.origin_px) + @as(i64, cells) * axis.cell_px + end_px;
    for (axis.boundaries()) |b| px += axis.kindExtraPx(b.kind);
    return std.math.lossyCast(i32, px);
}

pub const GridSize = struct { rows: u32, cols: u32 };
pub const SizePx = struct { w_px: i32, h_px: i32 };

/// The grid 1 size the core asks Neovim for when the main surface's drawable
/// (what the frontend passes to zonvie_core_update_layout_px) is `w_px` x
/// `h_px` and the layout is `m`'s: gridSizeFor, from the map alone, so a
/// frontend answers "which grid does this size give" without the core's lock.
/// Null for a map with no cell size (not made by toMap).
/// Post: at least 1 x 1; mapGridSize(m, mapSizePx(m, r, c)) == (r, c).
pub fn mapGridSize(m: *const Map, w_px: i32, h_px: i32) ?GridSize {
    if (m.x.cell_px <= 0 or m.y.cell_px <= 0) return null;
    return .{ .rows = fitCells(&m.y, h_px, m.end_h_px), .cols = fitCells(&m.x, w_px, m.end_w_px) };
}

/// The smallest drawable that gives a grid 1 of `rows` x `cols` with `m`'s
/// layout: the cells, every boundary's gap and paddings, the margins. The
/// inverse of mapGridSize. Both hold while the layout keeps its boundaries,
/// as it does when Neovim resizes the windows of an unchanged window tree.
/// Null as for mapGridSize.
/// Post: mapSizePx(m, mapGridSize(m, w, h)) <= (w, h) unless a side was
/// raised to its one-cell minimum.
pub fn mapSizePx(m: *const Map, rows: u32, cols: u32) ?SizePx {
    if (m.x.cell_px <= 0 or m.y.cell_px <= 0) return null;
    return .{ .w_px = fitExtentPx(&m.x, cols, m.end_w_px), .h_px = fitExtentPx(&m.y, rows, m.end_h_px) };
}

/// The drawable to give the main surface when Neovim itself chose a grid 1
/// of `rows` x `cols` (`:set columns` / `:set lines`) while the drawable is
/// `w_px` x `h_px`. Each axis on its own:
///   - the drawable already gives the requested count (mapGridSize): its
///     pixels, unchanged. The slack a drawable holds past its cells (up to a
///     cell, which the stretched cards cover) is the user's window size and
///     no part of a request on the other axis;
///   - else the smallest size for the count (mapSizePx), as a window sized
///     to a grid on the plain lattice has no slack on the axis it was sized.
/// Null as for mapGridSize. Pre: rows, cols >= 1.
/// Post:
///   - mapGridSize(m, result) == (rows, cols);
///   - idempotent: mapResizePx(m, result, rows, cols) == result;
///   - an axis whose count mapGridSize(m, w_px, h_px) already gives keeps
///     its pixels exactly.
pub fn mapResizePx(m: *const Map, w_px: i32, h_px: i32, rows: u32, cols: u32) ?SizePx {
    const have = mapGridSize(m, w_px, h_px) orelse return null;
    return .{
        .w_px = if (have.cols == cols) w_px else fitExtentPx(&m.x, cols, m.end_w_px),
        .h_px = if (have.rows == rows) h_px else fitExtentPx(&m.y, rows, m.end_h_px),
    };
}

fn mapWindows(m: *const Map) []const MapWindow {
    return m.windows[0..@min(m.len, max_splits)];
}

fn mapSegments(m: *const Map) []const Segment {
    return m.segments[0..@min(m.segments_len, max_segments)];
}

/// A segment that spans grid 1's width: a row above or below all windows,
/// or the statusline of a window as wide as the grid. No separator lies in
/// its rows, so a pixel left or right of its cells belongs to its edge cell.
fn fullWidth(m: *const Map, s: Segment) bool {
    return s.col == 0 and m.grid_cols != 0 and s.cols == m.grid_cols;
}

/// The column of segment `s` drawn at `x_px`, clamped into the segment.
fn segmentCol(m: *const Map, s: Segment, x_px: i32) u32 {
    const c = std.math.clamp(@divFloor(@as(i64, x_px) - s.x_px, m.x.cell_px), 0, @as(i64, s.cols -| 1));
    return s.col + @as(u32, @intCast(c));
}

pub const Cell = struct { row: u32, col: u32 };

/// The pixels a window's card owns for the pointer, half-open, from the map
/// alone: the rect layout() and the stretches give the card, run on outwards
/// without end on each side where the card lies at grid 1's edge (the margin
/// there, and the slack the card is stretched over, have no other owner).
const CardSpan = struct {
    left_px: i64,
    right_px: i64,
    top_px: i64,
    bottom_px: i64,
    /// The window's statusline row is drawn in the card, under its grid.
    status_in_card: bool,

    fn holds(self: CardSpan, x_px: i32, y_px: i32) bool {
        return x_px >= self.left_px and x_px < self.right_px and y_px >= self.top_px and y_px < self.bottom_px;
    }
};

/// Pre: `w` is a window of `m` with rows and cols >= 1, `m` has a cell size.
/// The padding is the axes' own: boundary_step_px - edge_step_px.
fn cardSpan(m: *const Map, w: MapWindow) CardSpan {
    const far = std.math.maxInt(i64);
    const pad_x: i64 = @max(0, m.x.boundary_step_px - m.x.edge_step_px);
    const pad_y: i64 = @max(0, m.y.boundary_step_px - m.y.edge_step_px);
    const ch: i64 = m.y.cell_px;
    // layout()'s card bottom: from the last row's start, so a boundary after
    // that row lies past the card.
    const rows_bottom: i64 = @as(i64, m.y.edgePx(w.row + w.rows - 1)) + ch;
    const status_in_card = w.status != 0 and w.status_y_px == rows_bottom;
    const last_row = w.row + w.rows - 1 + @intFromBool(status_in_card);
    // stretchBottomEdge grows the card by the slack it put on the boundary
    // after the card's last row.
    var stretch_px: i64 = 0;
    for (m.y.boundaries()) |b| {
        if (b.cell == last_row) stretch_px = @max(0, b.extra_px);
    }
    return .{
        .left_px = if (w.col == 0) -far else @as(i64, w.grid_x_px) - pad_x,
        .right_px = if (m.grid_cols != 0 and w.col + w.cols >= m.grid_cols) far else @as(i64, m.x.edgePx(w.col + w.cols)) + pad_x,
        .top_px = if (w.row == 0) -far else @as(i64, w.grid_y_px) - pad_y,
        .bottom_px = if (m.grid_rows != 0 and last_row + 1 >= m.grid_rows) far else rows_bottom + (if (status_in_card) ch else 0) + pad_y + stretch_px,
        .status_in_card = status_in_card,
    };
}

/// The cell of `cells` plain cells of `cell_px` from `origin_px` that is
/// nearest pixel `px`. Pre: cells >= 1, cell_px > 0.
fn nearestCell(px: i32, origin_px: i32, cell_px: i32, cells: u32) u32 {
    return @intCast(std.math.clamp(@divFloor(@as(i64, px) - origin_px, cell_px), 0, @as(i64, cells - 1)));
}

/// The Neovim cell (grid 1 coordinates) that owns surface pixel (`x_px`,
/// `y_px`) for a press or a wheel event: which window, statusline or
/// separator the pointer is on. Pure, lock-free on a copy of `m`.
///   - Inside a window's card (cardSpan: its grid, its statusline row when
///     that is in the card, its four paddings, the slack a stretched card
///     covers, and the margin beyond a card at grid 1's edge): a cell of
///     that window, the nearest to the pixel; from its statusline row down,
///     the statusline cell. So every pixel of a card's drawn rect belongs to
///     the card's own window, and none to its neighbour.
///   - Anywhere else (a gap between two cards, a statusline standing in the
///     gap, a full-width row, the gap next to one): cellAtPx. The gap
///     between two cards is the separator or statusline cell that parts
///     them, so a press there starts Neovim's window resize.
/// Post: as cellAtPx (the cell lies inside grid 1), and
/// hitCellAtPx(cellPx(m, root_grid_id, r, c)) == (r, c) for every cell of a
/// window, a statusline or a full-width row.
/// Not for the position of a drag in progress, which is dragCellAtPx's.
/// Pre for a resize by dragging: gap_px > 0 (with no gap between two cards,
/// no pixel is the separator's).
pub fn hitCellAtPx(m: *const Map, x_px: i32, y_px: i32) Cell {
    if (m.x.cell_px <= 0 or m.y.cell_px <= 0) return .{ .row = 0, .col = 0 };
    for (mapWindows(m)) |w| {
        if (w.rows == 0 or w.cols == 0) continue;
        const card = cardSpan(m, w);
        if (!card.holds(x_px, y_px)) continue;
        const col = w.col + nearestCell(x_px, w.grid_x_px, m.x.cell_px, w.cols);
        if (card.status_in_card and y_px >= w.status_y_px) return .{ .row = w.row + w.rows, .col = col };
        return .{ .row = w.row + nearestCell(y_px, w.grid_y_px, m.y.cell_px, w.rows), .col = col };
    }
    return cellAtPx(m, x_px, y_px);
}

/// The Neovim cell (grid 1 coordinates) under surface pixel (`x_px`,
/// `y_px`), as a position: what a drag in progress reports on an axis that
/// moves no divider (dragCellAtPx), and the cell of a pixel hitCellAtPx gives
/// to no card. Pure, and lock-free for a frontend holding a copy of `m`.
/// The exact inverse of how grid 1 and the windows are drawn (cellPx):
///   - In a window's grid: that window's cell, on the plain lattice from the
///     grid's origin.
///   - In a segment (a statusline, a full-width row): the segment's cell, on
///     the plain lattice from the segment's origin. In the rows of a segment
///     as wide as grid 1, left or right of its cells (the margin, where the
///     edge cells' backgrounds run on): its first or last cell.
///   - Between a card and its window's statusline standing in the gap below
///     it ('laststatus' 0), and beside that row within the card's width: the
///     statusline cell, as the gap below the row is. The whole space between
///     the two cards is then the row that parts them.
///   - Anywhere else (a gap, a padding, the margin): the cell the axes' inverse
///     map gives, a separator or a statusline next to it, so Neovim takes a
///     drag there for a window resize. Between the rows above the windows and
///     the top cards it is the first window row, as the margin above the top
///     cards is without such rows, never a row of the tabline.
/// Post: with `m` from toMap, row < grid_rows and col < grid_cols; and
/// cellAtPx(cellPx(m, root_grid_id, r, c)) == (r, c) for every grid 1 cell.
/// The cell names the window or grid 1 cell drawn at the pixel. A float is
/// drawn off this map, in plain cells from its layer's origin, and is hit by
/// that rect (pointer_target.resolvePx), not by this cell.
pub fn cellAtPx(m: *const Map, x_px: i32, y_px: i32) Cell {
    if (m.x.cell_px <= 0 or m.y.cell_px <= 0) return .{ .row = 0, .col = 0 };
    for (mapWindows(m)) |w| {
        const gw = @as(i32, @intCast(w.cols)) * m.x.cell_px;
        if (x_px < w.grid_x_px or x_px >= w.grid_x_px + gw) continue;
        const col = w.col + @as(u32, @intCast(@divFloor(x_px - w.grid_x_px, m.x.cell_px)));
        const gh = @as(i32, @intCast(w.rows)) * m.y.cell_px;
        if (y_px >= w.grid_y_px and y_px < w.grid_y_px + gh)
            return .{ .row = w.row + @as(u32, @intCast(@divFloor(y_px - w.grid_y_px, m.y.cell_px))), .col = col };
        if (w.status != 0 and y_px >= w.status_y_px and y_px < w.status_y_px + m.y.cell_px)
            return .{ .row = w.row + w.rows, .col = col };
    }
    const segs = mapSegments(m);
    for (segs) |s| {
        if (y_px < s.y_px or y_px >= s.y_px + @as(i32, @intCast(s.rows)) * m.y.cell_px) continue;
        const inside = x_px >= s.x_px and x_px < s.x_px + @as(i32, @intCast(s.cols)) * m.x.cell_px;
        if (!inside and !fullWidth(m, s)) continue;
        return .{ .row = s.row + @as(u32, @intCast(@divFloor(y_px - s.y_px, m.y.cell_px))), .col = segmentCol(m, s, x_px) };
    }
    for (mapWindows(m)) |w| {
        if (w.status == 0 or w.rows == 0 or w.cols == 0) continue;
        const card = cardSpan(m, w);
        if (card.status_in_card or x_px < card.left_px or x_px >= card.right_px) continue;
        if (y_px < card.bottom_px or y_px >= @as(i64, w.status_y_px) + m.y.cell_px) continue;
        return .{ .row = w.row + w.rows, .col = w.col + nearestCell(x_px, w.grid_x_px, m.x.cell_px, w.cols) };
    }
    var row = m.y.cellAt(y_px);
    // The step over the last row above the windows holds the gap and the top
    // cards' padding; those pixels are the windows', not the tabline's.
    for (segs) |s| {
        if (s.row == 0 and fullWidth(m, s) and row < s.rows and y_px >= s.y_px) row = s.rows;
    }
    if (m.grid_rows != 0) row = @min(row, m.grid_rows - 1);
    var col = m.x.cellAt(x_px);
    for (segs) |s| {
        if (fullWidth(m, s) and row >= s.row and row < s.row + s.rows) col = segmentCol(m, s, x_px);
    }
    if (m.grid_cols != 0) col = @min(col, m.grid_cols - 1);
    return .{ .row = row, .col = col };
}

/// A drag on grid 1, as its press began it (dragBegin): plain data a frontend
/// keeps from the press to the release. All zero: a drag that moves no
/// divider. Extern: zonvie_split_drag in include/zonvie_core.h.
pub const Drag = extern struct {
    /// The pressed cell (hitCellAtPx) and the surface pixel of the press.
    row: u32 = 0,
    col: u32 = 0,
    x_px: i32 = 0,
    y_px: i32 = 0,
    /// 1: the press is on a statusline or a separator row, which the drag
    /// moves up and down; the row then follows the pointer's travel.
    by_row: u32 = 0,
    /// 1: the same for a separator column, left and right.
    by_col: u32 = 0,
};

fn boundaryKindAt(axis: *const AxisMap, cell: u32) ?BoundaryKind {
    for (axis.boundaries()) |b| {
        if (b.cell == cell) return b.kind;
    }
    return null;
}

/// The whole cells a pointer has travelled from `from_px` to `px` on an axis
/// of `cell_px` cells, counted as from the middle of a cell.
/// Post: 0 at `from_px`; non-decreasing in `px`; one more every `cell_px`
/// pixels; the first step after at most cell_px / 2 + 1 pixels either way.
fn travelCells(px: i32, from_px: i32, cell_px: i32) i64 {
    return @divFloor(@as(i64, px) - from_px + @divTrunc(cell_px, 2), cell_px);
}

fn movedCell(cell: u32, by: i64, cells: u32) u32 {
    const last: i64 = if (cells != 0) @as(i64, cells) - 1 else std.math.maxInt(u32);
    return @intCast(std.math.clamp(@as(i64, cell) + by, 0, last));
}

/// The drag a press on grid 1 at surface pixel (`x_px`, `y_px`) begins: the
/// cell the press owns (hitCellAtPx), and the axes on which that cell is a
/// divider Neovim moves with the drag. Pure.
///   - `by_row`: the cell is a window's statusline (in its card or in the gap
///     below it; the separator cell right of it too), or a separator row
///     between two stacked windows ('laststatus' 3).
///   - `by_col`: the cell is a separator column's, drawn by no window and no
///     segment.
/// A cell of a window's grid (the editor card's too), of a full-width row
/// (a tabline, a global statusline, the cmdline) or any other gives neither:
/// such a cell is one cell high and wide where it is drawn, and a drag from
/// it is a position (cellAtPx).
pub fn dragBegin(m: *const Map, x_px: i32, y_px: i32) Drag {
    const cell = hitCellAtPx(m, x_px, y_px);
    var d: Drag = .{ .row = cell.row, .col = cell.col, .x_px = x_px, .y_px = y_px };
    var status = false;
    for (mapWindows(m)) |w| {
        if (cell.row >= w.row and cell.row - w.row < w.rows and cell.col >= w.col and cell.col - w.col < w.cols) return d;
        if (w.status != 0 and cell.row == w.row + w.rows and cell.col >= w.col and cell.col - w.col <= w.cols) status = true;
    }
    const drawn = for (mapSegments(m)) |s| {
        if (cell.row >= s.row and cell.row - s.row < s.rows and cell.col >= s.col and cell.col - s.col < s.cols) break true;
    } else false;
    d.by_row = @intFromBool(status or (!drawn and boundaryKindAt(&m.y, cell.row) == .replace));
    d.by_col = @intFromBool(!drawn and boundaryKindAt(&m.x, cell.col) != null);
    return d;
}

/// What a drag moves, for the pointer's shape. Extern: ZONVIE_SPLIT_DIVIDER_*.
pub const Divider = enum(c_int) {
    /// No divider: the drag is a position (a selection, a click).
    none = 0,
    /// A separator column: the windows beside it change width.
    cols = 1,
    /// A statusline or a separator row: the windows change height.
    rows = 2,
};

/// The divider drag `d` moves: what the pointer's shape promises over the
/// pixel `d` was begun at (dragBegin), and shows while `d` is in progress.
/// Pure.
///   - `d.by_row`: `.rows`, with `d.by_col` set too. Neovim takes a press on
///     a statusline or a separator row for that row's drag before it looks
///     at the column, so where a separator column meets such a row the row
///     moves.
///   - `d.by_col` alone: `.cols`.
///   - neither (an all-zero drag): `.none`.
/// Post: `.none` exactly when dragCellAtPx(m, d, ..) is cellAtPx(m, ..) on
/// both axes, so the shape never promises a resize a press does not begin
/// and never hides one it does.
pub fn dragDivider(d: Drag) Divider {
    if (d.by_row != 0) return .rows;
    if (d.by_col != 0) return .cols;
    return .none;
}

/// The Neovim cell (grid 1 coordinates) a drag `d` in progress, or its
/// release, reports with the pointer at surface pixel (`x_px`, `y_px`). Pure.
///
/// A divider's draggable span (the gap between two cards, with a statusline
/// in it up to the whole space between them) is wider than the one cell
/// Neovim gives it, so no map from the pixel alone moves the divider a cell
/// per cell of travel from every pixel of the span. On an axis the drag moves
/// a divider on, the cell is therefore the pressed one moved by the pointer's
/// travel since the press, as on a plain lattice pressed in mid cell:
///   - `d.by_row`: row = d.row + travelCells(y_px - d.y_px), inside grid 1;
///   - `d.by_col`: the same for the column;
///   - any other axis: cellAtPx's.
/// Post:
///   - at the press pixel, on a divider axis, the pressed cell: a press that
///     does not move resizes nothing;
///   - on a divider axis the cell does not depend on `m`'s layout (only on
///     grid 1's size, which clamps it): Neovim moving the divider to the
///     reported cell, and the cards with it, does not change the answer, so
///     the divider never moves back under a resting pointer;
///   - non-decreasing in each pixel coordinate on a divider axis, one cell
///     per cell of travel, the first after at most half a cell and a pixel;
///   - with neither axis a divider's (a zero `d`): cellAtPx(m, x_px, y_px).
pub fn dragCellAtPx(m: *const Map, d: Drag, x_px: i32, y_px: i32) Cell {
    var cell = cellAtPx(m, x_px, y_px);
    if (m.x.cell_px <= 0 or m.y.cell_px <= 0) return cell;
    if (d.by_row != 0) cell.row = movedCell(d.row, travelCells(y_px, d.y_px, m.y.cell_px), m.grid_rows);
    if (d.by_col != 0) cell.col = movedCell(d.col, travelCells(x_px, d.x_px, m.x.cell_px), m.grid_cols);
    return cell;
}

/// Where cell (`row`, `col`) of grid `grid_id` is drawn: its top-left, in
/// surface pixels. Pure; the one cell -> pixel rule of a split layout.
///   - `grid_id` a window of `m` (a split, or root_grid_id's editor card
///     window): the window's own cell, on the plain lattice from its grid
///     origin. `row` and `col` may lie outside the window (the row below its
///     last line, a negative column): the lattice runs on.
///   - `grid_id` == root_grid_id: a grid 1 cell. In a window's cells, where
///     that window draws it; in a segment, where the segment draws it; else
///     (a separator, the gap) where the axes map its edges. Negative `row`
///     and `col` count as 0.
///   - Any other grid (a float, the message grid, an external window): null.
///     Its cells are on the plain lattice from its layer's x_px / y_px.
/// Null also for a map with no cell size.
pub fn cellPx(m: *const Map, grid_id: i64, row: i32, col: i32) ?[2]i32 {
    const cw: i64 = m.x.cell_px;
    const ch: i64 = m.y.cell_px;
    if (cw <= 0 or ch <= 0) return null;
    if (grid_id != root_grid_id) {
        for (mapWindows(m)) |w| {
            if (w.grid_id != grid_id) continue;
            return .{ std.math.lossyCast(i32, w.grid_x_px + col * cw), std.math.lossyCast(i32, w.grid_y_px + row * ch) };
        }
        return null;
    }
    const r: u32 = @intCast(@max(0, row));
    const c: u32 = @intCast(@max(0, col));
    for (mapWindows(m)) |w| {
        if (r < w.row or r - w.row >= w.rows or c < w.col or c - w.col >= w.cols) continue;
        return .{ std.math.lossyCast(i32, w.grid_x_px + (c - w.col) * cw), std.math.lossyCast(i32, w.grid_y_px + (r - w.row) * ch) };
    }
    for (mapSegments(m)) |s| {
        if (r < s.row or r - s.row >= s.rows or c < s.col or c - s.col >= s.cols) continue;
        return .{ std.math.lossyCast(i32, s.x_px + (c - s.col) * cw), std.math.lossyCast(i32, s.y_px + (r - s.row) * ch) };
    }
    return .{ m.x.edgePx(c), m.y.edgePx(r) };
}

/// A pixel rect, half-open: [x_px, x_px + w_px) x [y_px, y_px + h_px).
pub const RectPx = struct { x_px: i32, y_px: i32, w_px: i32, h_px: i32 };

/// Which pointer event asks windowPointerPx. Extern: ZONVIE_SPLIT_POINTER_*.
pub const PointerRule = enum(c_int) {
    /// A press, a wheel event, a hover that hitCellAtPx gave to the window:
    /// every pixel names a cell of it.
    owned = 0,
    /// A drag in progress in the window a press chose, and its release.
    drag = 1,
};

/// The surface pixel to read window `grid_id`'s cell at, for a pointer at
/// surface pixel (`x_px`, `y_px`): the pixel itself, or the nearest pixel of
/// the window's grid where the pointer is on the window's card and not on
/// its cells. A frontend takes the cell from the returned pixel as it takes
/// any cell from its layer (the layer's origin, the grid's font, the scroll
/// ease), so the one rule here is which pixels of a card stand for the
/// window's edge cells. Pure.
///
/// The grid is `cols` x `rows` of the map's cells from (grid_x_px,
/// grid_y_px). `card` is the card as drawn (on_surface_cards), stretches
/// included; null = no card, the grid alone.
///   - `.owned`: the pixel clamped into the grid, on both axes.
///     Post: the result is inside the grid.
///   - `.drag`, each axis on its own:
///       * inside the grid: unchanged;
///       * between the card's left (top) edge and the grid: the grid's first
///         pixel; between the grid and the card's right edge: its last;
///       * between the grid and the card's bottom edge: its last pixel, up
///         to the window's statusline row when that row is in the card. The
///         statusline row and what lies under it are unchanged: the row is
///         a row past the window, as on the lattice;
///       * outside the card: unchanged, so the rows and columns run on from
///         the grid's origin, negative or past the end, and a drag held past
///         the window scrolls it.
///     Post: a pixel in the card's padding or in the slack a stretched card
///     covers gives a pixel of the grid's edge row or column, so a drag
///     resting where it was pressed reports the cell the press did.
/// Null when `grid_id` is no window of `m` with cells (a float, grid 1, the
/// message grid) or `m` has no cell size: such a grid has no card, and its
/// rows and columns run on from its layer on every side.
pub fn windowPointerPx(m: *const Map, grid_id: i64, card: ?RectPx, rule: PointerRule, x_px: i32, y_px: i32) ?[2]i32 {
    // Grid 1's cell is the map's own (cellAtPx, hitCellAtPx), also where it
    // is the editor card's window.
    if (m.x.cell_px <= 0 or m.y.cell_px <= 0 or grid_id == root_grid_id) return null;
    const w = for (mapWindows(m)) |w| {
        if (w.grid_id == grid_id and w.rows != 0 and w.cols != 0) break w;
    } else return null;
    const gx0: i64 = w.grid_x_px;
    const gy0: i64 = w.grid_y_px;
    const gx1: i64 = gx0 + @as(i64, w.cols) * m.x.cell_px;
    const gy1: i64 = gy0 + @as(i64, w.rows) * m.y.cell_px;
    if (rule == .owned) return .{
        std.math.lossyCast(i32, std.math.clamp(@as(i64, x_px), gx0, gx1 - 1)),
        std.math.lossyCast(i32, std.math.clamp(@as(i64, y_px), gy0, gy1 - 1)),
    };
    const c = card orelse return .{ x_px, y_px };
    const cx1: i64 = @as(i64, c.x_px) + c.w_px;
    const cy1: i64 = @as(i64, c.y_px) + c.h_px;
    // The statusline row inside the card ends the pixels under the grid
    // that are the window's own.
    const below_end: i64 = if (w.status != 0 and w.status_y_px >= gy1 and w.status_y_px < cy1) w.status_y_px else cy1;
    return .{
        std.math.lossyCast(i32, snapAxis(x_px, gx0, gx1, c.x_px, cx1)),
        std.math.lossyCast(i32, snapAxis(y_px, gy0, gy1, c.y_px, below_end)),
    };
}

/// `px` moved to the first or last pixel of [lo, hi) when it lies in
/// [outer_lo, lo) or [hi, outer_hi); else unchanged. Pre: lo < hi.
fn snapAxis(px: i32, lo: i64, hi: i64, outer_lo: i64, outer_hi: i64) i64 {
    if (px < lo) return if (px >= outer_lo) lo else px;
    if (px >= hi) return if (px < outer_hi) hi - 1 else px;
    return px;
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

/// The origin a shader maps pixel `px` by: the last run starting at or
/// before it, the first run for any pixel before that.
fn latticeOriginAt(runs: []const LatticeRun, px: f32) f32 {
    var o = runs[0].origin_px;
    for (runs[1..]) |r| {
        if (px >= r.from_px) o = r.origin_px;
    }
    return o;
}

test "latticeRuns: a plain-lattice lookup finds every drawn cell at its first and last pixel" {
    const l = try layout(&side_by_side, 30, 81, test_m, .{});
    inline for (.{ l.x, l.y }, .{ @as(u32, 81), @as(u32, 30) }) |axis, cells| {
        var buf: [lattice_runs_max]LatticeRun = undefined;
        const runs = buf[0..axis.latticeRuns(&buf)];
        try std.testing.expectEqual(axis.boundaries().len + 1, runs.len);
        for (0..cells) |i| {
            const c: u32 = @intCast(i);
            var is_gap = false;
            for (axis.boundaries()) |b| {
                if (b.cell == c and b.kind == .replace) is_gap = true;
            }
            if (is_gap) continue;
            const first = axis.edgePx(c);
            for ([_]i32{ first, first + axis.cell_px - 1 }) |px| {
                const f: f32 = @floatFromInt(px);
                const found = @floor((f - latticeOriginAt(runs, f)) / @as(f32, @floatFromInt(axis.cell_px)));
                try std.testing.expectEqual(@as(f32, @floatFromInt(c)), found);
            }
        }
    }
}

test "latticeRuns: an axis with no boundary is one run from its origin" {
    const one = [_]SplitRect{.{ .grid_id = 2, .row = 0, .col = 0, .rows = 29, .cols = 81, .has_status = false }};
    const l = try layout(&one, 30, 81, test_m, .{});
    var buf: [lattice_runs_max]LatticeRun = undefined;
    try std.testing.expectEqual(@as(usize, 1), l.x.latticeRuns(&buf));
    try std.testing.expectEqual(@as(f32, @floatFromInt(l.x.origin_px)), buf[0].origin_px);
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

/// Every grid 1 cell goes to its pixel and back, and every pixel of the
/// drawable names a cell inside the grid.
fn expectRoundTrip(splits: []const SplitRect, grid_rows: u32, grid_cols: u32) !void {
    var l = try layout(splits, grid_rows, grid_cols, test_m, .{});
    const need = mapSizePx(&toMap(&l, splits, grid_rows, grid_cols), grid_rows, grid_cols).?;
    stretchRightEdge(&l, splits, grid_cols, need.w_px + 7, test_m, .{});
    stretchBottomEdge(&l, splits, grid_rows, need.h_px + 9, test_m, .{});
    const m = toMap(&l, splits, grid_rows, grid_cols);
    for (0..grid_rows) |r| for (0..grid_cols) |c| {
        const px = cellPx(&m, root_grid_id, @intCast(r), @intCast(c)).?;
        const back = cellAtPx(&m, px[0], px[1]);
        try std.testing.expectEqual(Cell{ .row = @intCast(r), .col = @intCast(c) }, back);
        // The cell's last pixel too, where it is drawn as a whole cell.
        const last = cellAtPx(&m, px[0] + test_m.cell_w_px - 1, px[1] + test_m.cell_h_px - 1);
        try std.testing.expectEqual(Cell{ .row = @intCast(r), .col = @intCast(c) }, last);
    };
    var y: i32 = -3;
    while (y < need.h_px + 12) : (y += 3) {
        var x: i32 = -3;
        while (x < need.w_px + 12) : (x += 3) {
            const cell = cellAtPx(&m, x, y);
            try std.testing.expect(cell.row < grid_rows and cell.col < grid_cols);
        }
    }
    try expectCardsOwnTheirPixels(&l, &m, splits, need.w_px + 7, need.h_px + 9);
}

/// hitCellAtPx's contract against the cards as drawn (`l`, stretched to
/// `w_px` x `h_px`): every pixel of a card's rect names a cell of that card's
/// window (its statusline row included when the card holds it), every pixel
/// in no card names cellAtPx's cell, and a cell that is drawn is hit on
/// itself.
fn expectCardsOwnTheirPixels(l: *const Layout, m: *const Map, splits: []const SplitRect, w_px: i32, h_px: i32) !void {
    var y: i32 = 0;
    while (y < h_px) : (y += 1) {
        var x: i32 = 0;
        while (x < w_px) : (x += 1) {
            const hit = hitCellAtPx(m, x, y);
            try std.testing.expect(hit.row < m.grid_rows and hit.col < m.grid_cols);
            const owner: ?usize = for (l.cards(), 0..) |c, i| {
                if (x >= c.x_px and x < c.x_px + c.w_px and y >= c.y_px and y < c.y_px + c.h_px) break i;
            } else null;
            if (owner) |i| {
                const s = splits[i];
                const status_rows: u32 = @intFromBool(s.has_status and !s.status_in_gap);
                try std.testing.expect(hit.col >= s.col and hit.col < s.col + s.cols);
                try std.testing.expect(hit.row >= s.row and hit.row < s.row + s.rows + status_rows);
            } else {
                // The margin beyond a card at the grid's edge is that card's
                // too; every other pixel in no card is cellAtPx's.
                const at_edge = x < l.x.origin_px or y < l.y.origin_px or x >= w_px - l.end_w_px or y >= h_px - l.end_h_px;
                if (!at_edge) try std.testing.expectEqual(cellAtPx(m, x, y), hit);
            }
        }
    }
    for (0..m.grid_rows) |r| for (0..m.grid_cols) |c| {
        const cell: Cell = .{ .row = @intCast(r), .col = @intCast(c) };
        const drawn = for (splits) |s| {
            const in_cols = cell.col >= s.col and cell.col < s.col + s.cols;
            if (in_cols and cell.row >= s.row and cell.row < s.row + s.rows + @intFromBool(s.has_status)) break true;
        } else for (m.segments[0..m.segments_len]) |s| {
            if (cell.row >= s.row and cell.row < s.row + s.rows and cell.col >= s.col and cell.col < s.col + s.cols) break true;
        } else false;
        if (!drawn) continue;
        const px = cellPx(m, root_grid_id, @intCast(r), @intCast(c)).?;
        try std.testing.expectEqual(cell, hitCellAtPx(m, px[0], px[1]));
        try std.testing.expectEqual(cell, hitCellAtPx(m, px[0] + test_m.cell_w_px - 1, px[1] + test_m.cell_h_px - 1));
    };
}

/// Windows at 100 %: cell 11 x 22, margin 6, padding 6, gap 8.
const win_m: Metrics = .{ .cell_w_px = 11, .cell_h_px = 22, .margin_px = 6, .padding_px = 6, .gap_px = 8 };

fn expectCells(m: *const Map, x_px: i32, y_px: i32, hit: Cell, position: Cell) !void {
    try std.testing.expectEqual(hit, hitCellAtPx(m, x_px, y_px));
    try std.testing.expectEqual(position, cellAtPx(m, x_px, y_px));
}

test "hitCellAtPx: every pixel class of three cards side by side" {
    // `:vsplit | vsplit` on 35 x 127 in a 1440 x 811 drawable: 42 columns,
    // the separator 42, 42 columns, the separator 85, 41 columns; 33 rows,
    // the statuslines on row 33, the cmdline on row 34.
    const splits = [_]SplitRect{
        .{ .grid_id = 2, .row = 0, .col = 0, .rows = 33, .cols = 42, .has_status = true },
        .{ .grid_id = 3, .row = 0, .col = 43, .rows = 33, .cols = 42, .has_status = true },
        .{ .grid_id = 4, .row = 0, .col = 86, .rows = 33, .cols = 41, .has_status = true },
    };
    var l = try layout(&splits, 35, 127, win_m, .{});
    stretchRightEdge(&l, &splits, 127, 1440, win_m, .{});
    stretchBottomEdge(&l, &splits, 35, 811, win_m, .{});
    const m = toMap(&l, &splits, 35, 127);
    // The cards: x 6..479, 488..961, 970..1433; y 6..774 (9 px of slack).
    const want_x = [3][2]i32{ .{ 6, 480 }, .{ 488, 962 }, .{ 970, 1434 } };
    for (l.cards(), want_x) |c, w| {
        try std.testing.expectEqual(w, [2]i32{ c.x_px, c.x_px + c.w_px });
        try std.testing.expectEqual([2]i32{ 6, 775 }, [2]i32{ c.y_px, c.y_px + c.h_px });
    }
    const y: i32 = 12 + 5 * 22 + 3; // row 5
    const at = struct {
        fn f(row: u32, col: u32) Cell {
            return .{ .row = row, .col = col };
        }
    }.f;
    // The left margin and the left card's left padding: its first column.
    for ([_]i32{ 0, 5, 6, 11 }) |x| try expectCells(&m, x, y, at(5, 0), at(5, 0));
    // Its grid, first and last pixel.
    try expectCells(&m, 12, y, at(5, 0), at(5, 0));
    try expectCells(&m, 473, y, at(5, 41), at(5, 41));
    // Its right padding: its last column for a press or the wheel, the
    // separator as a position.
    for ([_]i32{ 474, 479 }) |x| try expectCells(&m, x, y, at(5, 41), at(5, 42));
    // The gap: the separator, by both.
    for ([_]i32{ 480, 487 }) |x| try expectCells(&m, x, y, at(5, 42), at(5, 42));
    // The middle card's left padding: its own first column, not the
    // separator, which Neovim counts to the window on the left.
    for ([_]i32{ 488, 493 }) |x| try expectCells(&m, x, y, at(5, 43), at(5, 42));
    try expectCells(&m, 494, y, at(5, 43), at(5, 43));
    try expectCells(&m, 955, y, at(5, 84), at(5, 84));
    for ([_]i32{ 956, 961 }) |x| try expectCells(&m, x, y, at(5, 84), at(5, 85));
    for ([_]i32{ 962, 969 }) |x| try expectCells(&m, x, y, at(5, 85), at(5, 85));
    for ([_]i32{ 970, 975 }) |x| try expectCells(&m, x, y, at(5, 86), at(5, 85));
    try expectCells(&m, 976, y, at(5, 86), at(5, 86));
    try expectCells(&m, 1426, y, at(5, 126), at(5, 126));
    // The right card's padding, the slack it is stretched over, the margin.
    for ([_]i32{ 1427, 1433, 1434, 1439 }) |x| try expectCells(&m, x, y, at(5, 126), at(5, 126));

    // Down the middle card's left padding (x 490) and its grid (x 500).
    // The top margin and the top padding: the first row.
    for ([_]i32{ 0, 5, 6, 11 }) |py| {
        try expectCells(&m, 490, py, at(0, 43), at(0, 42));
        try expectCells(&m, 500, py, at(0, 43), at(0, 43));
    }
    // The statusline row (738..759), the bottom padding and the slack
    // (760..774): the statusline, in the card's own columns.
    for ([_]i32{ 738, 759, 760, 774 }) |py| {
        try expectCells(&m, 490, py, at(33, 43), at(33, 42));
        try expectCells(&m, 500, py, at(33, 43), at(33, 43));
    }
    // The gap above the cmdline (775..782): the statusline, by the axes.
    for ([_]i32{ 775, 782 }) |py| try expectCells(&m, 500, py, at(33, 43), at(33, 43));
    // The cmdline (783..804), in plain cells, and the margin under it.
    for ([_]i32{ 783, 804, 805, 810 }) |py| try expectCells(&m, 12 + 50 * 11, py, at(34, 50), at(34, 50));
}

test "hitCellAtPx: stacked cards, with the statusline in the card, a separator row, and the statusline in the gap" {
    const at = struct {
        fn f(row: u32) Cell {
            return .{ .row = row, .col = 7 };
        }
    }.f;
    const x: i32 = 12 + 7 * 11 + 2;
    // 'laststatus' 2: rows 0-9, statusline 10, rows 11-27, statusline 28,
    // the cmdline 29. The upper card: y 6..259, the lower from 268.
    {
        const splits = [_]SplitRect{
            .{ .grid_id = 2, .row = 0, .col = 0, .rows = 10, .cols = 80, .has_status = true },
            .{ .grid_id = 3, .row = 11, .col = 0, .rows = 17, .cols = 80, .has_status = true },
        };
        const l = try layout(&splits, 30, 80, win_m, .{});
        const m = toMap(&l, &splits, 30, 80);
        try std.testing.expectEqual(@as(i32, 260), l.cards()[0].y_px + l.cards()[0].h_px);
        try std.testing.expectEqual(@as(i32, 268), l.cards()[1].y_px);
        try expectCells(&m, x, 231, at(9), at(9));
        // The statusline and the upper card's bottom padding.
        for ([_]i32{ 232, 253, 254, 259 }) |y| try expectCells(&m, x, y, at(10), at(10));
        // The gap: the statusline, so a drag there resizes.
        for ([_]i32{ 260, 267 }) |y| try expectCells(&m, x, y, at(10), at(10));
        // The lower card's top padding: its own first row.
        for ([_]i32{ 268, 273 }) |y| try expectCells(&m, x, y, at(11), at(10));
        try expectCells(&m, x, 274, at(11), at(11));
    }
    // 'laststatus' 3: rows 0-9, the separator row 10, rows 11-27, the
    // global statusline 28, the cmdline 29.
    {
        const splits = [_]SplitRect{
            .{ .grid_id = 2, .row = 0, .col = 0, .rows = 10, .cols = 80, .has_status = false },
            .{ .grid_id = 3, .row = 11, .col = 0, .rows = 17, .cols = 80, .has_status = false },
        };
        const l = try layout(&splits, 30, 80, win_m, .{});
        const m = toMap(&l, &splits, 30, 80);
        try std.testing.expectEqual(@as(i32, 238), l.cards()[0].y_px + l.cards()[0].h_px);
        try std.testing.expectEqual(@as(i32, 246), l.cards()[1].y_px);
        // The upper card's bottom padding: its last row; as a position, the
        // separator row.
        for ([_]i32{ 232, 237 }) |y| try expectCells(&m, x, y, at(9), at(10));
        for ([_]i32{ 238, 245 }) |y| try expectCells(&m, x, y, at(10), at(10));
        for ([_]i32{ 246, 251 }) |y| try expectCells(&m, x, y, at(11), at(10));
        try expectCells(&m, x, 252, at(11), at(11));
        // The lower card's bottom padding, then the gap above the global
        // statusline: the last window row.
        const low = l.cards()[1];
        try expectCells(&m, x, low.y_px + low.h_px - 1, at(27), at(27));
        try expectCells(&m, x, low.y_px + low.h_px, at(27), at(27));
        try expectCells(&m, x, low.y_px + low.h_px + 8, at(28), at(28));
    }
    // 'laststatus' 0: rows 0-9, the statusline 10 in the gap, rows 11-28,
    // the cmdline 29.
    {
        const splits = [_]SplitRect{
            .{ .grid_id = 2, .row = 0, .col = 0, .rows = 10, .cols = 80, .has_status = true, .status_in_gap = true },
            .{ .grid_id = 3, .row = 11, .col = 0, .rows = 18, .cols = 80, .has_status = false },
        };
        const l = try layout(&splits, 30, 80, win_m, .{});
        const m = toMap(&l, &splits, 30, 80);
        const sy = l.cards()[0].status_y_px.?;
        try std.testing.expectEqual(@as(i32, 238), l.cards()[0].y_px + l.cards()[0].h_px);
        try std.testing.expectEqual(@as(i32, 252), sy);
        try std.testing.expectEqual(@as(i32, 288), l.cards()[1].y_px);
        // The upper card's bottom padding: its last row.
        for ([_]i32{ 232, 237 }) |y| try expectCells(&m, x, y, at(9), at(9));
        // Between the cards, above the row, on it and below it: the row.
        for ([_]i32{ 238, 251, 252, 273, 274, 287 }) |y| try expectCells(&m, x, y, at(10), at(10));
        // Beside the row, under the card's left padding: its first cell.
        try expectCells(&m, 8, sy + 3, .{ .row = 10, .col = 0 }, .{ .row = 10, .col = 0 });
        // The lower card's top padding: its own first row.
        for ([_]i32{ 288, 293 }) |y| try expectCells(&m, x, y, at(11), at(10));
        try expectCells(&m, x, 294, at(11), at(11));
    }
}

test "cellAtPx: a drag keeps the separator under the pointer" {
    // Neovim moves the separator to the column a drag reports and the cards
    // move with it. The pointer must then still report the separator, or the
    // next motion event moves it back: the position rule's span for it (the
    // gap and both paddings) is at least a cell wide.
    const cols: u32 = 127;
    var sep: u32 = 42;
    const x: i32 = 474 - 1; // one pixel left of the separator's span
    var moves: u32 = 0;
    for (0..4) |_| {
        const splits = [_]SplitRect{
            .{ .grid_id = 2, .row = 0, .col = 0, .rows = 33, .cols = sep, .has_status = true },
            .{ .grid_id = 3, .row = 0, .col = sep + 1, .rows = 33, .cols = cols - sep - 1, .has_status = true },
        };
        const l = try layout(&splits, 35, cols, win_m, .{});
        const m = toMap(&l, &splits, 35, cols);
        const col = cellAtPx(&m, x, 100).col;
        if (col == sep) break;
        sep = col;
        moves += 1;
    }
    try std.testing.expectEqual(@as(u32, 1), moves);
    try std.testing.expectEqual(@as(u32, 41), sep);
}

const tabline_side = [_]SplitRect{
    .{ .grid_id = 2, .row = 1, .col = 0, .rows = 27, .cols = 40, .has_status = true },
    .{ .grid_id = 3, .row = 1, .col = 41, .rows = 27, .cols = 40, .has_status = true },
};

test "cellPx and cellAtPx are inverse on every cell of every kind of layout" {
    try expectRoundTrip(&side_by_side, 30, 81);
    try expectRoundTrip(&tabline_side, 30, 81);
    // Two windows over one as wide as the grid: an x boundary inside it.
    try expectRoundTrip(&.{
        .{ .grid_id = 2, .row = 0, .col = 0, .rows = 13, .cols = 40, .has_status = true },
        .{ .grid_id = 3, .row = 0, .col = 41, .rows = 13, .cols = 40, .has_status = true },
        .{ .grid_id = 4, .row = 14, .col = 0, .rows = 14, .cols = 81, .has_status = true },
    }, 30, 81);
    // laststatus=3 with a tabline; laststatus=0 with the statusline in the gap.
    try expectRoundTrip(&.{
        .{ .grid_id = 2, .row = 1, .col = 0, .rows = 10, .cols = 80, .has_status = false },
        .{ .grid_id = 3, .row = 12, .col = 0, .rows = 16, .cols = 80, .has_status = false },
    }, 30, 80);
    try expectRoundTrip(&.{
        .{ .grid_id = 2, .row = 0, .col = 0, .rows = 10, .cols = 80, .has_status = true, .status_in_gap = true },
        .{ .grid_id = 3, .row = 11, .col = 0, .rows = 18, .cols = 80, .has_status = false },
    }, 30, 80);
    try expectRoundTrip(&.{editorCardSplit(30, 81)}, 30, 81);
}

test "a full-width row is hit where it is drawn: in plain cells past the gaps" {
    const l = try layout(&side_by_side, 30, 81, test_m, .{});
    const m = toMap(&l, &side_by_side, 30, 81);
    const cmdline = m.segments[2];
    try std.testing.expectEqual(@as(u32, 29), cmdline.row);
    // Column 60 of the cmdline lies right of the separator, drawn in plain
    // cells from the segment's origin; the axis map would name a column a
    // gap's worth further left.
    const x = cmdline.x_px + 60 * test_m.cell_w_px + 3;
    try std.testing.expectEqual(Cell{ .row = 29, .col = 60 }, cellAtPx(&m, x, cmdline.y_px + 5));
    try std.testing.expect(l.x.cellAt(x) < 60);
    // The margins beside the row are its edge cells', where their
    // backgrounds run on.
    try std.testing.expectEqual(Cell{ .row = 29, .col = 0 }, cellAtPx(&m, 2, cmdline.y_px + 5));
    try std.testing.expectEqual(Cell{ .row = 29, .col = 80 }, cellAtPx(&m, cmdline.x_px + 81 * test_m.cell_w_px + 30, cmdline.y_px + 5));
    // Below the row, the margin: still the row, in plain cells.
    try std.testing.expectEqual(Cell{ .row = 29, .col = 60 }, cellAtPx(&m, x, cmdline.y_px + test_m.cell_h_px + 4));
    // The gap between the windows, at their rows, stays the separator.
    try std.testing.expectEqual(@as(u32, 40), cellAtPx(&m, l.cardFor(3).?.x_px - 1, l.cardFor(2).?.grid_y_px + 5).col);
}

test "rows above the windows: a tabline at the margin, the top cards a gap below it" {
    const l = try layout(&tabline_side, 30, 81, test_m, .{ .top = 40 });
    const m = toMap(&l, &tabline_side, 30, 81);
    var tab: ?Segment = null;
    for (m.segments[0..m.segments_len]) |s| if (s.row == 0) {
        tab = s;
    };
    // The tabline starts at the margin, with no padding above it.
    try std.testing.expectEqual(@as(i32, 40 + test_m.margin_px), tab.?.y_px);
    const tab_bottom = tab.?.y_px + test_m.cell_h_px;
    for (l.cards()) |c| {
        // The card clears the row by the gap; its grid follows the padding.
        try std.testing.expectEqual(tab_bottom + test_m.gap_px, c.y_px);
        try std.testing.expectEqual(c.y_px + test_m.padding_px, c.grid_y_px);
    }
    // The pointer: the row itself, then the first window row from the gap on.
    try std.testing.expectEqual(Cell{ .row = 0, .col = 50 }, cellAtPx(&m, tab.?.x_px + 50 * test_m.cell_w_px, tab.?.y_px + 1));
    try std.testing.expectEqual(@as(u32, 1), cellAtPx(&m, tab.?.x_px + 50, tab_bottom).row);
    try std.testing.expectEqual(@as(u32, 1), cellAtPx(&m, tab.?.x_px + 50, tab_bottom + test_m.gap_px + 3).row);
    // Above the row, the margin: the row.
    try std.testing.expectEqual(@as(u32, 0), cellAtPx(&m, tab.?.x_px + 50, tab.?.y_px - 2).row);
    // The grid fit counts the step: the size the layout needs gives the grid back.
    const need = mapSizePx(&m, 30, 81).?;
    const fit = gridSizeFor(&l, need.w_px, need.h_px, test_m, .{ .top = 40 });
    try std.testing.expectEqual(@as(u32, 30), fit.rows);
    try std.testing.expectEqual(@as(u32, 29), gridSizeFor(&l, need.w_px, need.h_px - 1, test_m, .{ .top = 40 }).rows);
    // Top and bottom are alike: the margin, the full-width row, the gap.
    try std.testing.expectEqual(need.h_px - test_m.margin_px, l.y.edgePx(30));
}

test "editorCardSplit: one card round all of grid 1, the same margin on every side" {
    const splits = [_]SplitRect{editorCardSplit(30, 81)};
    var l = try layout(&splits, 30, 81, test_m, .{});
    const m0 = toMap(&l, &splits, 30, 81);
    const need = mapSizePx(&m0, 30, 81).?;
    stretchRightEdge(&l, &splits, 81, need.w_px + 4, test_m, .{});
    stretchBottomEdge(&l, &splits, 30, need.h_px + 6, test_m, .{});
    try std.testing.expectEqual(@as(usize, 1), l.cards().len);
    const c = l.cards()[0];
    try std.testing.expectEqual(root_grid_id, c.grid_id);
    try std.testing.expectEqual(test_m.margin_px, c.x_px);
    try std.testing.expectEqual(test_m.margin_px, c.y_px);
    try std.testing.expectEqual(need.w_px + 4 - test_m.margin_px, c.x_px + c.w_px);
    try std.testing.expectEqual(need.h_px + 6 - test_m.margin_px, c.y_px + c.h_px);
    try std.testing.expectEqual(@as(u32, 0), l.x.len + l.y.len);
    // Grid 1 whole, as one segment at the card's grid origin.
    const m = toMap(&l, &splits, 30, 81);
    try std.testing.expectEqual(@as(u32, 1), m.segments_len);
    try std.testing.expectEqual(Segment{ .row = 0, .rows = 30, .col = 0, .cols = 81, .x_px = c.grid_x_px, .y_px = c.grid_y_px }, m.segments[0]);
    try std.testing.expectEqual(c.y_px + c.h_px, m.root_bottom_px);
    // A split layer's cell is on the plain lattice from that origin.
    try std.testing.expectEqual([2]i32{ c.grid_x_px + 41 * test_m.cell_w_px, c.grid_y_px + 3 * test_m.cell_h_px }, cellPx(&m, root_grid_id, 3, 41).?);
    // The grid it fits leaves the margin and padding out.
    try std.testing.expectEqual(GridSize{ .rows = 30, .cols = 81 }, mapGridSize(&m, need.w_px + 4, need.h_px + 6).?);
}

test "mapGridSize and mapSizePx are inverse, are gridSizeFor, and leave a stretch's slack out" {
    var l = try layout(&side_by_side, 30, 81, test_m, .{});
    const m0 = toMap(&l, &side_by_side, 30, 81);
    const need = mapSizePx(&m0, 30, 81).?;
    try std.testing.expectEqual(l.x.extentPx(81, l.end_w_px), need.w_px);
    try std.testing.expectEqual(l.y.extentPx(30, l.end_h_px), need.h_px);
    var rows: u32 = 3;
    while (rows < 60) : (rows += 7) {
        const cols = rows * 3;
        const px = mapSizePx(&m0, rows, cols).?;
        try std.testing.expectEqual(GridSize{ .rows = rows, .cols = cols }, mapGridSize(&m0, px.w_px, px.h_px).?);
        try std.testing.expectEqual(cols - 1, mapGridSize(&m0, px.w_px - 1, px.h_px).?.cols);
        try std.testing.expectEqual(rows - 1, mapGridSize(&m0, px.w_px, px.h_px - 1).?.rows);
    }
    var h: i32 = 300;
    while (h < 900) : (h += 37) {
        const g = gridSizeFor(&l, 2 * h, h, test_m, .{});
        try std.testing.expectEqual(GridSize{ .rows = g.rows, .cols = g.cols }, mapGridSize(&m0, 2 * h, h).?);
        const back = mapSizePx(&m0, g.rows, g.cols).?;
        try std.testing.expect(back.w_px <= 2 * h and back.h_px <= h);
    }
    // A drawable 9 px taller: the slack goes before the cmdline, and the
    // size the grid needs stays what it was.
    stretchBottomEdge(&l, &side_by_side, 30, need.h_px + 9, test_m, .{});
    const m1 = toMap(&l, &side_by_side, 30, 81);
    try std.testing.expectEqual(need, mapSizePx(&m1, 30, 81).?);
    try std.testing.expectEqual(need.h_px + 9 - test_m.margin_px, m1.root_bottom_px);
    try std.testing.expect(mapGridSize(&std.mem.zeroes(Map), 100, 100) == null);
    try std.testing.expect(mapSizePx(&std.mem.zeroes(Map), 10, 10) == null);
}

test "the margin, the padding and the gap are the metrics' pixels at every cell size" {
    // Cells smaller than the gap and the padding too (a 9 pt font at 1x).
    var cw: i32 = 3;
    while (cw <= 24) : (cw += 1) {
        const metrics: Metrics = .{ .cell_w_px = cw, .cell_h_px = 2 * cw + 1, .margin_px = 6, .padding_px = 6, .gap_px = 8 };
        const l = try layout(&side_by_side, 30, 81, metrics, .{});
        const left = l.cardFor(2).?;
        const right = l.cardFor(3).?;
        try std.testing.expectEqual(@as(i32, 6), left.x_px);
        try std.testing.expectEqual(@as(i32, 6), left.y_px);
        try std.testing.expectEqual(@as(i32, 12), left.grid_x_px);
        try std.testing.expectEqual(left.grid_x_px + 40 * cw + 6, left.x_px + left.w_px);
        try std.testing.expectEqual(@as(i32, 8), right.x_px - (left.x_px + left.w_px));
        try std.testing.expectEqual(right.x_px + 6, right.grid_x_px);
    }
}

test "mapResizePx: only the axis whose count changes is resized, to its smallest size, and the answer is its own fixed point" {
    // Windows at 1x: one window, its statusline and the cmdline, in a
    // drawable of 1431 x 811 that gives 127 x 35 with 9 px of slack below.
    const one = [_]SplitRect{.{ .grid_id = 2, .row = 0, .col = 0, .rows = 33, .cols = 127, .has_status = true }};
    const l = try layout(&one, 35, 127, win_m, .{});
    const m = toMap(&l, &one, 35, 127);
    try std.testing.expectEqual(GridSize{ .rows = 35, .cols = 127 }, mapGridSize(&m, 1431, 811).?);
    try std.testing.expectEqual(SizePx{ .w_px = 127 * 11 + 24, .h_px = 35 * 22 + 32 }, mapSizePx(&m, 35, 127).?);
    // `:set columns=100`: the width for 100 columns, the height as it is.
    const narrow = mapResizePx(&m, 1431, 811, 35, 100).?;
    try std.testing.expectEqual(SizePx{ .w_px = 100 * 11 + 24, .h_px = 811 }, narrow);
    try std.testing.expectEqual(narrow, mapResizePx(&m, narrow.w_px, narrow.h_px, 35, 100).?);
    // `:set lines=40`: the height for 40 rows, the width as it is.
    try std.testing.expectEqual(SizePx{ .w_px = 1431, .h_px = 40 * 22 + 32 }, mapResizePx(&m, 1431, 811, 40, 127).?);
    // The grid the drawable gives already: nothing moves.
    try std.testing.expectEqual(SizePx{ .w_px = 1431, .h_px = 811 }, mapResizePx(&m, 1431, 811, 35, 127).?);

    // Every layout kind, every slack within a cell, every request.
    const editor = [_]SplitRect{editorCardSplit(30, 81)};
    const layouts = [_][]const SplitRect{ &editor, &side_by_side, &tabline_side };
    for (layouts) |splits| {
        const lay = try layout(splits, 30, 81, win_m, .{});
        const map = toMap(&lay, splits, 30, 81);
        var slack: i32 = 0;
        while (slack < 22) : (slack += 3) {
            const base = mapSizePx(&map, 30, 81).?;
            const w = base.w_px + @mod(slack, 11);
            const h = base.h_px + slack;
            for ([_]GridSize{ .{ .rows = 30, .cols = 81 }, .{ .rows = 30, .cols = 100 }, .{ .rows = 40, .cols = 81 }, .{ .rows = 12, .cols = 60 }, .{ .rows = 1, .cols = 1 } }) |want| {
                const got = mapResizePx(&map, w, h, want.rows, want.cols).?;
                try std.testing.expectEqual(want, mapGridSize(&map, got.w_px, got.h_px).?);
                try std.testing.expectEqual(got, mapResizePx(&map, got.w_px, got.h_px, want.rows, want.cols).?);
                if (want.cols == 81) try std.testing.expectEqual(w, got.w_px);
                if (want.rows == 30) try std.testing.expectEqual(h, got.h_px);
                const smallest = mapSizePx(&map, want.rows, want.cols).?;
                if (want.cols != 81) try std.testing.expectEqual(smallest.w_px, got.w_px);
                if (want.rows != 30) try std.testing.expectEqual(smallest.h_px, got.h_px);
            }
        }
    }
    try std.testing.expect(mapResizePx(&std.mem.zeroes(Map), 100, 100, 10, 10) == null);
}

test "cellPx: a window's own cells run on from its grid origin, not through the axes" {
    // Two windows over one as wide as the grid: the lower window's columns
    // cross the upper separator's boundary, which its grid does not have.
    const tree = [_]SplitRect{
        .{ .grid_id = 2, .row = 0, .col = 0, .rows = 13, .cols = 40, .has_status = true },
        .{ .grid_id = 3, .row = 0, .col = 41, .rows = 13, .cols = 40, .has_status = true },
        .{ .grid_id = 4, .row = 14, .col = 0, .rows = 14, .cols = 81, .has_status = true },
    };
    const l = try layout(&tree, 30, 81, test_m, .{});
    const m = toMap(&l, &tree, 30, 81);
    const low = l.cardFor(4).?;
    const want = [2]i32{ low.grid_x_px + 60 * test_m.cell_w_px, low.grid_y_px + 2 * test_m.cell_h_px };
    // Window-local and global name the same pixel; the x axis alone is off.
    try std.testing.expectEqual(want, cellPx(&m, 4, 2, 60).?);
    try std.testing.expectEqual(want, cellPx(&m, root_grid_id, 16, 60).?);
    try std.testing.expect(l.x.edgePx(60) != want[0]);
    // The row below a window's last line and a column left of it: the lattice
    // runs on (a popup anchored under the last line).
    const up = l.cardFor(3).?;
    try std.testing.expectEqual([2]i32{ up.grid_x_px - test_m.cell_w_px, up.grid_y_px + 13 * test_m.cell_h_px }, cellPx(&m, 3, 13, -1).?);
    // A statusline cell, in its segment; a separator cell, on the axes.
    try std.testing.expectEqual([2]i32{ up.status_x_px.? + 5 * test_m.cell_w_px, up.status_y_px.? }, cellPx(&m, root_grid_id, 13, 46).?);
    try std.testing.expectEqual([2]i32{ l.x.edgePx(40), l.y.edgePx(3) }, cellPx(&m, root_grid_id, 3, 40).?);
    // A grid the map does not hold (a float): the caller's layer origin.
    try std.testing.expect(cellPx(&m, 1001, 0, 0) == null);
}

fn cardRectPx(l: *const Layout, grid_id: i64) RectPx {
    const c = l.cardFor(grid_id).?;
    return .{ .x_px = c.x_px, .y_px = c.y_px, .w_px = c.w_px, .h_px = c.h_px };
}

/// The window-local cell a frontend reads at windowPointerPx's pixel: plain
/// cells from the grid's origin, running on outside the grid.
fn pointerCell(m: *const Map, l: *const Layout, grid_id: i64, rule: PointerRule, x_px: i32, y_px: i32) [2]i32 {
    const px = windowPointerPx(m, grid_id, cardRectPx(l, grid_id), rule, x_px, y_px).?;
    const c = l.cardFor(grid_id).?;
    return .{ @divFloor(px[1] - c.grid_y_px, m.y.cell_px), @divFloor(px[0] - c.grid_x_px, m.x.cell_px) };
}

/// windowPointerPx's contract on every pixel of a `w_px` x `h_px` surface,
/// against the cards as drawn and against hitCellAtPx:
///   - owned: always a cell of the window; where hitCellAtPx gives the pixel
///     to one of the window's cells, that cell;
///   - drag: in the card on an axis (down to an in-card statusline row), the
///     owned cell on that axis; elsewhere the plain cell from the grid's
///     origin, so the lattice runs on.
fn expectWindowPointer(l: *const Layout, m: *const Map, splits: []const SplitRect, w_px: i32, h_px: i32) !void {
    for (splits, l.cards()) |s, c| {
        const rows: i32 = @intCast(s.rows);
        const cols: i32 = @intCast(s.cols);
        const status_in_card = s.has_status and !s.status_in_gap;
        const below_end: i32 = if (status_in_card) c.status_y_px.? else c.y_px + c.h_px;
        var y: i32 = -3;
        while (y < h_px + 3) : (y += 1) {
            var x: i32 = -3;
            while (x < w_px + 3) : (x += 1) {
                const owned = pointerCell(m, l, s.grid_id, .owned, x, y);
                try std.testing.expect(owned[0] >= 0 and owned[0] < rows and owned[1] >= 0 and owned[1] < cols);
                const hit = hitCellAtPx(m, x, y);
                if (hit.row >= s.row and hit.row < s.row + s.rows and hit.col >= s.col and hit.col < s.col + s.cols) {
                    try std.testing.expectEqual([2]i32{ @intCast(hit.row - s.row), @intCast(hit.col - s.col) }, owned);
                }
                const drag = pointerCell(m, l, s.grid_id, .drag, x, y);
                const plain = [2]i32{ @divFloor(y - c.grid_y_px, m.y.cell_px), @divFloor(x - c.grid_x_px, m.x.cell_px) };
                const in_card_x = x >= c.x_px and x < c.x_px + c.w_px;
                const in_card_y = y >= c.y_px and y < below_end;
                try std.testing.expectEqual(if (in_card_y) owned[0] else plain[0], drag[0]);
                try std.testing.expectEqual(if (in_card_x) owned[1] else plain[1], drag[1]);
            }
        }
    }
}

test "windowPointerPx: every pixel class of a card at the Windows metrics" {
    // The layout of "hitCellAtPx: every pixel class of three cards side by
    // side": cards at x 6..479, 488..961, 970..1433 and y 6..774; the middle
    // grid at x 494..955, y 12..737, its statusline row at y 738..759.
    const splits = [_]SplitRect{
        .{ .grid_id = 2, .row = 0, .col = 0, .rows = 33, .cols = 42, .has_status = true },
        .{ .grid_id = 3, .row = 0, .col = 43, .rows = 33, .cols = 42, .has_status = true },
        .{ .grid_id = 4, .row = 0, .col = 86, .rows = 33, .cols = 41, .has_status = true },
    };
    var l = try layout(&splits, 35, 127, win_m, .{});
    stretchRightEdge(&l, &splits, 127, 1440, win_m, .{});
    stretchBottomEdge(&l, &splits, 35, 811, win_m, .{});
    const m = toMap(&l, &splits, 35, 127);
    const y: i32 = 12 + 5 * 22 + 3; // row 5
    const col = struct {
        fn f(map: *const Map, lay: *const Layout, grid_id: i64, rule: PointerRule, x: i32, py: i32) i32 {
            return pointerCell(map, lay, grid_id, rule, x, py)[1];
        }
    }.f;
    const row = struct {
        fn f(map: *const Map, lay: *const Layout, grid_id: i64, rule: PointerRule, x: i32, py: i32) i32 {
            return pointerCell(map, lay, grid_id, rule, x, py)[0];
        }
    }.f;
    // The middle window (grid 3). Its grid: both rules, the plain cell.
    for ([_]PointerRule{ .owned, .drag }) |rule| {
        try std.testing.expectEqual(@as(i32, 0), col(&m, &l, 3, rule, 494, y));
        try std.testing.expectEqual(@as(i32, 41), col(&m, &l, 3, rule, 955, y));
        try std.testing.expectEqual(@as(i32, 5), row(&m, &l, 3, rule, 494, y));
        // Its left padding (488..493) and right padding (956..961): the
        // edge column, never -1 or 42.
        for ([_]i32{ 488, 493 }) |x| try std.testing.expectEqual(@as(i32, 0), col(&m, &l, 3, rule, x, y));
        for ([_]i32{ 956, 961 }) |x| try std.testing.expectEqual(@as(i32, 41), col(&m, &l, 3, rule, x, y));
        // Its top padding (6..11): row 0.
        for ([_]i32{ 6, 11 }) |py| try std.testing.expectEqual(@as(i32, 0), row(&m, &l, 3, rule, 600, py));
        try std.testing.expectEqual(@as(i32, 32), row(&m, &l, 3, rule, 600, 737));
    }
    // Past the card a drag runs on: the gap left of it (480..487) and the
    // left card beyond, the gap right of it (962..969), the margin above.
    try std.testing.expectEqual(@as(i32, -1), col(&m, &l, 3, .drag, 487, y));
    try std.testing.expectEqual(@as(i32, -2), col(&m, &l, 3, .drag, 480, y));
    try std.testing.expectEqual(@as(i32, -10), col(&m, &l, 3, .drag, 494 - 10 * 11, y));
    try std.testing.expectEqual(@as(i32, 42), col(&m, &l, 3, .drag, 962, y));
    try std.testing.expectEqual(@as(i32, -1), row(&m, &l, 3, .drag, 600, 5));
    try std.testing.expectEqual(@as(i32, -2), row(&m, &l, 3, .drag, 600, -11));
    // The statusline row in the card and everything under it: rows past the
    // window for a drag, as on the lattice.
    try std.testing.expectEqual(@as(i32, 33), row(&m, &l, 3, .drag, 600, 738));
    try std.testing.expectEqual(@as(i32, 34), row(&m, &l, 3, .drag, 600, 760));
    // Each axis on its own: above the card in the left padding.
    try std.testing.expectEqual([2]i32{ -1, 0 }, pointerCell(&m, &l, 3, .drag, 490, 5));

    // The right window (grid 4): its grid ends at x 1426, its card at 1433
    // with the padding (1427..1432) and a pixel of stretched slack (1433).
    for ([_]PointerRule{ .owned, .drag }) |rule| {
        for ([_]i32{ 1426, 1427, 1432, 1433 }) |x| try std.testing.expectEqual(@as(i32, 40), col(&m, &l, 4, rule, x, y));
    }
    // The margin beyond the card is the window's for a press (the core gave
    // it the pixel) and runs on for a drag.
    try std.testing.expectEqual(@as(i32, 40), col(&m, &l, 4, .owned, 1439, y));
    try std.testing.expectEqual(@as(i32, 41), col(&m, &l, 4, .drag, 1434, y));
    try std.testing.expectEqual(@as(i32, 0), col(&m, &l, 2, .owned, 0, y));
    try std.testing.expectEqual(@as(i32, -1), col(&m, &l, 2, .drag, 5, y));
    try std.testing.expectEqual(@as(i32, 0), col(&m, &l, 2, .drag, 6, y));

    try expectWindowPointer(&l, &m, &splits, 1440, 811);
}

test "windowPointerPx: the bottom padding and the stretched slack of a card with no statusline" {
    // 'laststatus' 3, two stacked windows: the upper grid at y 12..231, its
    // card's bottom padding 232..237, the gap 238..245. The lower window's
    // card is stretched down over the slack before the global statusline.
    const splits = [_]SplitRect{
        .{ .grid_id = 2, .row = 0, .col = 0, .rows = 10, .cols = 80, .has_status = false },
        .{ .grid_id = 3, .row = 11, .col = 0, .rows = 17, .cols = 80, .has_status = false },
    };
    var l = try layout(&splits, 30, 80, win_m, .{});
    const need = gridSizeForPx(&l);
    stretchRightEdge(&l, &splits, 80, need[0] + 7, win_m, .{});
    stretchBottomEdge(&l, &splits, 30, need[1] + 9, win_m, .{});
    const m = toMap(&l, &splits, 30, 80);
    const x: i32 = 100;
    for ([_]PointerRule{ .owned, .drag }) |rule| {
        for ([_]i32{ 231, 232, 237 }) |y| try std.testing.expectEqual(@as(i32, 9), pointerCell(&m, &l, 2, rule, x, y)[0]);
    }
    try std.testing.expectEqual(@as(i32, 10), pointerCell(&m, &l, 2, .drag, x, 238)[0]);
    // The lower card: 9 px of slack under its padding are still the card.
    const low = l.cardFor(3).?;
    const grid_bottom = low.grid_y_px + 17 * 22;
    try std.testing.expectEqual(grid_bottom + 6 + 9, low.y_px + low.h_px);
    for ([_]PointerRule{ .owned, .drag }) |rule| {
        for ([_]i32{ grid_bottom, grid_bottom + 6, grid_bottom + 14 }) |y| try std.testing.expectEqual(@as(i32, 16), pointerCell(&m, &l, 3, rule, x, y)[0]);
    }
    try std.testing.expectEqual(@as(i32, 17), pointerCell(&m, &l, 3, .drag, x, grid_bottom + 15)[0]);
    // The right edge: 7 px of slack past the padding.
    const grid_right = low.grid_x_px + 80 * 11;
    try std.testing.expectEqual(@as(i32, 79), pointerCell(&m, &l, 3, .drag, grid_right + 6 + 6, 300)[1]);
    try std.testing.expectEqual(@as(i32, 81), pointerCell(&m, &l, 3, .drag, grid_right + 6 + 7, 300)[1]);
    try expectWindowPointer(&l, &m, &splits, need[0] + 7, need[1] + 9);
}

/// The drawable `l` needs, at win_m.
fn gridSizeForPx(l: *const Layout) [2]i32 {
    return .{ l.x.extentPx(80, l.end_w_px), l.y.extentPx(30, l.end_h_px) };
}

test "windowPointerPx: a band between a grid and its statusline, a statusline in the gap, and grids with no card" {
    // Two stacked windows beside a tall one: the tall window's 27 rows run
    // on in plain cells, and its statusline sits a boundary's step lower.
    const splits = [_]SplitRect{
        .{ .grid_id = 2, .row = 0, .col = 0, .rows = 10, .cols = 40, .has_status = true },
        .{ .grid_id = 4, .row = 11, .col = 0, .rows = 16, .cols = 40, .has_status = true },
        .{ .grid_id = 3, .row = 0, .col = 41, .rows = 27, .cols = 40, .has_status = true },
    };
    const l = try layout(&splits, 29, 81, win_m, .{});
    const m = toMap(&l, &splits, 29, 81);
    const tall = l.cardFor(3).?;
    const grid_bottom = tall.grid_y_px + 27 * 22;
    try std.testing.expectEqual(grid_bottom + 20, tall.status_y_px.?);
    const x = tall.grid_x_px + 30;
    for ([_]PointerRule{ .owned, .drag }) |rule| {
        for ([_]i32{ grid_bottom, grid_bottom + 19 }) |y| try std.testing.expectEqual(@as(i32, 26), pointerCell(&m, &l, 3, rule, x, y)[0]);
    }
    try std.testing.expect(pointerCell(&m, &l, 3, .drag, x, grid_bottom + 20)[0] >= 27);
    try expectWindowPointer(&l, &m, &splits, l.x.extentPx(81, l.end_w_px), l.y.extentPx(29, l.end_h_px));

    // 'laststatus' 0: the statusline stands in the gap, so the card's bottom
    // padding is the window's own down to the card's edge.
    const gap = [_]SplitRect{
        .{ .grid_id = 2, .row = 0, .col = 0, .rows = 10, .cols = 80, .has_status = true, .status_in_gap = true },
        .{ .grid_id = 3, .row = 11, .col = 0, .rows = 18, .cols = 80, .has_status = false },
    };
    const lg = try layout(&gap, 30, 80, win_m, .{});
    const mg = toMap(&lg, &gap, 30, 80);
    for ([_]i32{ 232, 237 }) |y| try std.testing.expectEqual(@as(i32, 9), pointerCell(&mg, &lg, 2, .drag, 100, y)[0]);
    try std.testing.expectEqual(@as(i32, 10), pointerCell(&mg, &lg, 2, .drag, 100, 238)[0]);
    try expectWindowPointer(&lg, &mg, &gap, lg.x.extentPx(80, lg.end_w_px), lg.y.extentPx(30, lg.end_h_px));

    // No card given: a press is still clamped into the grid, a drag is not.
    try std.testing.expectEqual([2]i32{ lg.cardFor(2).?.grid_x_px, 12 }, windowPointerPx(&mg, 2, null, .owned, 0, 0).?);
    try std.testing.expectEqual([2]i32{ 8, 8 }, windowPointerPx(&mg, 2, null, .drag, 8, 8).?);
    // A float, grid 1 and a map with no cell size: no window, no rule.
    try std.testing.expect(windowPointerPx(&mg, 1001, null, .owned, 8, 8) == null);
    try std.testing.expect(windowPointerPx(&mg, root_grid_id, null, .drag, 8, 8) == null);
    try std.testing.expect(windowPointerPx(&std.mem.zeroes(Map), 2, null, .owned, 8, 8) == null);
}

/// The layouts a divider is dragged in, on a 30 x 81 grid with the cmdline
/// on row 29; `at` is the divider's cell on its axis.
const DragScene = enum {
    /// 'laststatus' 0: the upper window's statusline (row `at`) in the gap.
    status_in_gap,
    /// 'laststatus' 2: the upper window's statusline (row `at`) in its card.
    status_in_card,
    /// 'laststatus' 3: a separator row `at`, the global statusline on row 28.
    separator_row,
    /// Two windows side by side, the separator column `at`.
    separator_col,

    fn vertical(self: DragScene) bool {
        return self == .separator_col;
    }

    fn splits(self: DragScene, at: u32) [2]SplitRect {
        return switch (self) {
            .status_in_gap => .{
                .{ .grid_id = 2, .row = 0, .col = 0, .rows = at, .cols = 81, .has_status = true, .status_in_gap = true },
                .{ .grid_id = 3, .row = at + 1, .col = 0, .rows = 28 - at, .cols = 81, .has_status = false },
            },
            .status_in_card => .{
                .{ .grid_id = 2, .row = 0, .col = 0, .rows = at, .cols = 81, .has_status = true },
                .{ .grid_id = 3, .row = at + 1, .col = 0, .rows = 27 - at, .cols = 81, .has_status = true },
            },
            .separator_row => .{
                .{ .grid_id = 2, .row = 0, .col = 0, .rows = at, .cols = 81, .has_status = false },
                .{ .grid_id = 3, .row = at + 1, .col = 0, .rows = 27 - at, .cols = 81, .has_status = false },
            },
            .separator_col => .{
                .{ .grid_id = 2, .row = 0, .col = 0, .rows = 28, .cols = at, .has_status = true },
                .{ .grid_id = 3, .row = 0, .col = at + 1, .rows = 28, .cols = 80 - at, .has_status = true },
            },
        };
    }

    fn map(self: DragScene, at: u32, metrics: Metrics) !Map {
        const s = self.splits(at);
        const l = try layout(&s, 30, 81, metrics, .{});
        return toMap(&l, &s, 30, 81);
    }
};

/// A drag of `scene`'s divider, pixel by pixel, from every pixel a press
/// gives to the divider and in both directions, with Neovim's answer
/// modelled: the divider moves to each cell the drag reports and the layout
/// is made anew. The reported cell must
///   - not change while the pointer rests (the press pixel, and the same
///     pixel again after each move: no jitter);
///   - never step back, and step by one cell;
///   - step first within half a cell and a pixel, then once per cell.
/// Returns the length of the pressable span, in pixels.
fn expectDragFollows(scene: DragScene, metrics: Metrics) !i32 {
    const from: u32 = if (scene.vertical()) 40 else 10;
    const cell_px = if (scene.vertical()) metrics.cell_w_px else metrics.cell_h_px;
    const m0 = try scene.map(from, metrics);
    // The pixel line across the divider, through the middle of the windows.
    const cross: i32 = if (scene.vertical()) 100 else 300;
    const extent = if (scene.vertical()) m0.x.edgePx(81) else m0.y.edgePx(30);
    var span_px: i32 = 0;
    var p: i32 = 0;
    while (p < extent) : (p += 1) {
        const press: [2]i32 = if (scene.vertical()) .{ p, cross } else .{ cross, p };
        const hit = hitCellAtPx(&m0, press[0], press[1]);
        if ((if (scene.vertical()) hit.col else hit.row) != from) continue;
        span_px += 1;
        const drag = dragBegin(&m0, press[0], press[1]);
        try std.testing.expectEqual(@as(u32, @intFromBool(!scene.vertical())), drag.by_row);
        try std.testing.expectEqual(@as(u32, @intFromBool(scene.vertical())), drag.by_col);
        for ([_]i32{ -1, 1 }) |dir| {
            var at = from;
            var last_step: ?i32 = null;
            var steps: u32 = 0;
            var t: i32 = 0;
            while (t <= 4 * cell_px) : (t += 1) {
                const x = if (scene.vertical()) p + dir * t else cross;
                const y = if (scene.vertical()) cross else p + dir * t;
                const m = try scene.map(at, metrics);
                const cell = dragCellAtPx(&m, drag, x, y);
                const now = if (scene.vertical()) cell.col else cell.row;
                if (now == at) continue;
                try std.testing.expectEqual(@as(i64, at) + dir, @as(i64, now));
                if (last_step) |prev| {
                    try std.testing.expectEqual(cell_px, t - prev);
                } else {
                    try std.testing.expect(t >= 1 and t <= @divTrunc(cell_px, 2) + 1);
                }
                last_step = t;
                steps += 1;
                at = now;
                // Neovim has moved the divider: the same pixel, the new map.
                const moved = try scene.map(at, metrics);
                try std.testing.expectEqual(cell, dragCellAtPx(&moved, drag, x, y));
            }
            try std.testing.expectEqual(@as(u32, 4), steps);
        }
    }
    return span_px;
}

test "dragCellAtPx: a divider follows the pointer a cell per cell, from every pixel of its span" {
    // The first metrics are a Retina Mac's (17 x 33 px cells), where the
    // statusline in the gap can be pressed on 89 px between the cards.
    const mac: Metrics = .{ .cell_w_px = 17, .cell_h_px = 33, .margin_px = 12, .padding_px = 12, .gap_px = 16 };
    try std.testing.expectEqual(@as(i32, 2 * (16 + 12) + 33), try expectDragFollows(.status_in_gap, mac));
    try std.testing.expectEqual(@as(i32, 33 + 12 + 16), try expectDragFollows(.status_in_card, mac));
    try std.testing.expectEqual(@as(i32, 16), try expectDragFollows(.separator_row, mac));
    try std.testing.expectEqual(@as(i32, 16), try expectDragFollows(.separator_col, mac));
    for ([_]Metrics{ test_m, win_m }) |metrics| {
        for ([_]DragScene{ .status_in_gap, .status_in_card, .separator_row, .separator_col }) |scene| {
            try std.testing.expect(try expectDragFollows(scene, metrics) >= metrics.gap_px);
        }
    }
}

test "dragBegin: only a divider's axis follows the travel, any other drag is a position" {
    // A tabline over two windows side by side, their statuslines on row 28,
    // the cmdline on row 29.
    const l = try layout(&tabline_side, 30, 81, test_m, .{});
    const m = toMap(&l, &tabline_side, 30, 81);
    const left = l.cardFor(2).?;
    const right = l.cardFor(3).?;
    const gap_x = left.x_px + left.w_px + 1;
    const Axes = struct { by_row: u32, by_col: u32 };
    const axes = struct {
        fn f(d: Drag) Axes {
            return .{ .by_row = d.by_row, .by_col = d.by_col };
        }
    }.f;
    // The separator column; beside the statuslines, their row as well.
    try std.testing.expectEqual(Axes{ .by_row = 0, .by_col = 1 }, axes(dragBegin(&m, gap_x, left.grid_y_px + 50)));
    try std.testing.expectEqual(Axes{ .by_row = 1, .by_col = 1 }, axes(dragBegin(&m, gap_x, left.status_y_px.? + 3)));
    // A statusline in its card.
    try std.testing.expectEqual(Axes{ .by_row = 1, .by_col = 0 }, axes(dragBegin(&m, right.grid_x_px + 30, right.status_y_px.? + 3)));
    // A window's cell, the tabline (over the separator column too) and the
    // cmdline: positions, whatever the pointer has travelled.
    const cmdline_y = m.y.edgePx(29) + 3;
    for ([_][2]i32{ .{ left.grid_x_px + 30, left.grid_y_px + 50 }, .{ gap_x, m.y.edgePx(0) + 3 }, .{ gap_x, cmdline_y } }) |press| {
        const d = dragBegin(&m, press[0], press[1]);
        try std.testing.expectEqual(Axes{ .by_row = 0, .by_col = 0 }, axes(d));
        var x: i32 = 0;
        while (x < 900) : (x += 7) {
            var y: i32 = 0;
            while (y < 700) : (y += 5) try std.testing.expectEqual(cellAtPx(&m, x, y), dragCellAtPx(&m, d, x, y));
        }
    }
    // The editor card: grid 1 is one window, and a drag in it selects text.
    const editor = [_]SplitRect{editorCardSplit(30, 81)};
    const le = try layout(&editor, 30, 81, test_m, .{});
    const me = toMap(&le, &editor, 30, 81);
    try std.testing.expectEqual(Axes{ .by_row = 0, .by_col = 0 }, axes(dragBegin(&me, 300, 300)));
    // A drag held past grid 1 stays inside it.
    const sep = dragBegin(&m, gap_x, left.grid_y_px + 50);
    try std.testing.expectEqual(@as(u32, 0), dragCellAtPx(&m, sep, -5000, 100).col);
    try std.testing.expectEqual(@as(u32, 80), dragCellAtPx(&m, sep, 5000, 100).col);
}

fn dividerAt(m: *const Map, x_px: i32, y_px: i32) Divider {
    return dragDivider(dragBegin(m, x_px, y_px));
}

fn expectDivider(m: *const Map, want: Divider, x_px: i32, ys: []const i32) !void {
    for (ys) |y| try std.testing.expectEqual(want, dividerAt(m, x_px, y));
}

test "dragDivider: every pixel class of cards side by side" {
    // The layout of "hitCellAtPx: every pixel class of three cards side by
    // side": cards at x 6..479, 488..961, 970..1433, y 6..774; the
    // statuslines at y 738..759, the cmdline at y 783..804.
    const splits = [_]SplitRect{
        .{ .grid_id = 2, .row = 0, .col = 0, .rows = 33, .cols = 42, .has_status = true },
        .{ .grid_id = 3, .row = 0, .col = 43, .rows = 33, .cols = 42, .has_status = true },
        .{ .grid_id = 4, .row = 0, .col = 86, .rows = 33, .cols = 41, .has_status = true },
    };
    var l = try layout(&splits, 35, 127, win_m, .{});
    stretchRightEdge(&l, &splits, 127, 1440, win_m, .{});
    stretchBottomEdge(&l, &splits, 35, 811, win_m, .{});
    const m = toMap(&l, &splits, 35, 127);
    const y: i32 = 125;
    // Across a window row: the outer margin, a card's padding and grid, and
    // the stretched slack are the window's; only the gap is the separator.
    for ([_]i32{ 0, 5, 6, 11, 12, 473, 474, 479, 488, 493, 494, 955, 956, 961, 970, 976, 1426, 1433, 1439 }) |x| {
        try std.testing.expectEqual(Divider.none, dividerAt(&m, x, y));
    }
    for ([_]i32{ 480, 487, 962, 969 }) |x| try std.testing.expectEqual(Divider.cols, dividerAt(&m, x, y));
    // Down a card: the top margin, the top padding and the grid, then the
    // statusline in the card, the padding and slack under it and the gap
    // above the cmdline (all the statusline's), then the cmdline and the
    // margin under it.
    try expectDivider(&m, .none, 500, &.{ 0, 5, 6, 11, 12, 737 });
    try expectDivider(&m, .rows, 500, &.{ 738, 759, 760, 774, 775, 782 });
    try expectDivider(&m, .none, 500, &.{ 783, 804, 805, 810 });
    // Down the gap between two cards: the separator column, from the top
    // margin on (no card owns the margin above a gap), then beside the
    // statuslines their row, which Neovim drags there, then the cmdline.
    try expectDivider(&m, .cols, 484, &.{ 0, 5, 6, 12, 737 });
    try std.testing.expectEqual(@as(u32, 1), dragBegin(&m, 484, 745).by_col);
    try expectDivider(&m, .rows, 484, &.{ 738, 759, 774, 775, 782 });
    try expectDivider(&m, .none, 484, &.{ 783, 804, 810 });
}

test "dragDivider: every pixel class of stacked cards under each 'laststatus'" {
    const x: i32 = 12 + 7 * 11 + 2;
    // 'laststatus' 2: the upper card's statusline 232..253 and bottom
    // padding 254..259, the gap 260..267, the lower card from 268.
    {
        const splits = [_]SplitRect{
            .{ .grid_id = 2, .row = 0, .col = 0, .rows = 10, .cols = 80, .has_status = true },
            .{ .grid_id = 3, .row = 11, .col = 0, .rows = 17, .cols = 80, .has_status = true },
        };
        const l = try layout(&splits, 30, 80, win_m, .{});
        const m = toMap(&l, &splits, 30, 80);
        try expectDivider(&m, .none, x, &.{ 12, 231 });
        try expectDivider(&m, .rows, x, &.{ 232, 253, 254, 259, 260, 267 });
        try expectDivider(&m, .none, x, &.{ 268, 273, 274 });
        // The card's side paddings and the margins beside the statusline.
        for ([_]i32{ 0, 6, 11 }) |px| try std.testing.expectEqual(Divider.rows, dividerAt(&m, px, 240));
        // The last window's statusline, which Neovim drags against the
        // cmdline, and the cmdline.
        const low = l.cards()[1];
        try std.testing.expectEqual(Divider.rows, dividerAt(&m, x, low.status_y_px.? + 3));
        try std.testing.expectEqual(Divider.none, dividerAt(&m, x, m.y.edgePx(29) + 3));
    }
    // 'laststatus' 3: the upper card ends at 237, the separator row is the
    // gap 238..245, the lower card starts at 246; under it the gap, the
    // global statusline and the cmdline.
    {
        const splits = [_]SplitRect{
            .{ .grid_id = 2, .row = 0, .col = 0, .rows = 10, .cols = 80, .has_status = false },
            .{ .grid_id = 3, .row = 11, .col = 0, .rows = 17, .cols = 80, .has_status = false },
        };
        const l = try layout(&splits, 30, 80, win_m, .{});
        const m = toMap(&l, &splits, 30, 80);
        try expectDivider(&m, .none, x, &.{ 231, 232, 237 });
        try expectDivider(&m, .rows, x, &.{ 238, 245 });
        try expectDivider(&m, .none, x, &.{ 246, 251, 252 });
        const low = l.cards()[1];
        const bottom = low.y_px + low.h_px;
        try expectDivider(&m, .none, x, &.{ bottom - 1, bottom, bottom + 7, bottom + 8, bottom + 8 + 21, bottom + 8 + 22, bottom + 8 + 43 });
    }
    // 'laststatus' 0: the upper card ends at 237; the ground above the
    // statusline 238..251, the row 252..273, the ground below 274..287; the
    // lower card from 288.
    {
        const splits = [_]SplitRect{
            .{ .grid_id = 2, .row = 0, .col = 0, .rows = 10, .cols = 80, .has_status = true, .status_in_gap = true },
            .{ .grid_id = 3, .row = 11, .col = 0, .rows = 18, .cols = 80, .has_status = false },
        };
        const l = try layout(&splits, 30, 80, win_m, .{});
        const m = toMap(&l, &splits, 30, 80);
        try expectDivider(&m, .none, x, &.{ 231, 232, 237 });
        try expectDivider(&m, .rows, x, &.{ 238, 251, 252, 273, 274, 287 });
        try expectDivider(&m, .none, x, &.{ 288, 293, 294 });
        // Beside the row, under the card's left padding.
        try std.testing.expectEqual(Divider.rows, dividerAt(&m, 8, 255));
    }
}

/// dragDivider's contract at every pixel of `m` up to (`w_px`, `h_px`):
/// `.none` exactly where the drag a press begins is a position, `.cols`
/// where a cell of travel moves the pressed column by one, `.rows` the
/// pressed row. Returns the pixels counted for each.
fn expectDividerIsThePress(m: *const Map, w_px: i32, h_px: i32) ![3]u32 {
    var counts = [3]u32{ 0, 0, 0 };
    var y: i32 = 0;
    while (y < h_px) : (y += 1) {
        var x: i32 = 0;
        while (x < w_px) : (x += 1) {
            const d = dragBegin(m, x, y);
            const divider = dragDivider(d);
            counts[@intCast(@intFromEnum(divider))] += 1;
            const to = [2]i32{ x + m.x.cell_px, y + m.y.cell_px };
            const moved = dragCellAtPx(m, d, to[0], to[1]);
            const position = cellAtPx(m, to[0], to[1]);
            switch (divider) {
                .none => try std.testing.expectEqual(position, moved),
                .cols => {
                    try std.testing.expectEqual(@min(d.col + 1, m.grid_cols - 1), moved.col);
                    try std.testing.expectEqual(position.row, moved.row);
                },
                .rows => try std.testing.expectEqual(@min(d.row + 1, m.grid_rows - 1), moved.row),
            }
        }
    }
    return counts;
}

test "dragDivider: at every pixel it is the drag a press there begins" {
    const layouts = [_]struct { splits: []const SplitRect, rows: u32, cols: u32, cols_px: bool, rows_px: bool }{
        .{ .splits = &side_by_side, .rows = 30, .cols = 81, .cols_px = true, .rows_px = true },
        .{ .splits = &tabline_side, .rows = 30, .cols = 81, .cols_px = true, .rows_px = true },
        // Two windows over one as wide as the grid.
        .{ .splits = &.{
            .{ .grid_id = 2, .row = 0, .col = 0, .rows = 13, .cols = 40, .has_status = true },
            .{ .grid_id = 3, .row = 0, .col = 41, .rows = 13, .cols = 40, .has_status = true },
            .{ .grid_id = 4, .row = 14, .col = 0, .rows = 14, .cols = 81, .has_status = true },
        }, .rows = 30, .cols = 81, .cols_px = true, .rows_px = true },
        // 'laststatus' 3 with a tabline: a separator row, a global statusline.
        .{ .splits = &.{
            .{ .grid_id = 2, .row = 1, .col = 0, .rows = 10, .cols = 80, .has_status = false },
            .{ .grid_id = 3, .row = 12, .col = 0, .rows = 16, .cols = 80, .has_status = false },
        }, .rows = 30, .cols = 80, .cols_px = false, .rows_px = true },
        // 'laststatus' 0: the statusline in the gap.
        .{ .splits = &.{
            .{ .grid_id = 2, .row = 0, .col = 0, .rows = 10, .cols = 80, .has_status = true, .status_in_gap = true },
            .{ .grid_id = 3, .row = 11, .col = 0, .rows = 18, .cols = 80, .has_status = false },
        }, .rows = 30, .cols = 80, .cols_px = false, .rows_px = true },
        // The editor card: one window, no divider anywhere.
        .{ .splits = &.{editorCardSplit(30, 81)}, .rows = 30, .cols = 81, .cols_px = false, .rows_px = false },
    };
    for (layouts) |s| {
        var l = try layout(s.splits, s.rows, s.cols, test_m, .{});
        const need = mapSizePx(&toMap(&l, s.splits, s.rows, s.cols), s.rows, s.cols).?;
        stretchRightEdge(&l, s.splits, s.cols, need.w_px + 7, test_m, .{});
        stretchBottomEdge(&l, s.splits, s.rows, need.h_px + 9, test_m, .{});
        const m = toMap(&l, s.splits, s.rows, s.cols);
        const counts = try expectDividerIsThePress(&m, need.w_px + 7, need.h_px + 9);
        try std.testing.expect(counts[0] > 0);
        try std.testing.expectEqual(s.cols_px, counts[1] > 0);
        try std.testing.expectEqual(s.rows_px, counts[2] > 0);
    }
    // An all-zero drag, the one a frontend keeps for any other press.
    try std.testing.expectEqual(Divider.none, dragDivider(.{}));
}
