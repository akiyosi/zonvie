//! Split islands (`[window] island_mode = "split"`) on the main view: what
//! the renderer draws from the core's on_surface_cards, as plain geometry.
//! Pure: no GL, no App; gl_renderer.zig draws it and pointer.zig maps
//! through the same map.
//!
//! The core places every window grid at its card already (its layer's
//! x_px/y_px). What is left to the frontend: the cards themselves, grid 1 in
//! pieces (each statusline and the full-width rows moved to where the map
//! puts them, the separators left undrawn as the gaps), the rows outside the
//! cards run on to the cards' outer edges in their edge cells' backgrounds,
//! and nothing drawn past grid 1's mapped bottom.

const std = @import("std");
const core = @import("zonvie_core");

pub const max_cards = 32;

/// zonvie_root_segment: a block of grid 1 cells and where the map puts it.
pub const Segment = std.meta.Elem(@FieldType(core.SplitMap, "segments"));

/// The last on_surface_cards of the main surface. Inactive with no cards.
/// Guarded by App.mu.
pub const State = struct {
    active: bool = false,
    len: usize = 0,
    cards: [max_cards]core.Card = undefined,
    map: core.SplitMap = undefined,

    pub fn slice(self: *const State) []const core.Card {
        return self.cards[0..self.len];
    }

    /// Take a callback's cards and map; none turns the cards off.
    pub fn set(self: *State, cards: []const core.Card, map: ?*const core.SplitMap) void {
        const n = @min(cards.len, max_cards);
        self.len = n;
        @memcpy(self.cards[0..n], cards[0..n]);
        if (map) |m| self.map = m.*;
        self.active = n != 0 and map != null;
    }

    pub fn segments(self: *const State) []const Segment {
        return self.map.segments[0..@min(self.map.segments_len, self.map.segments.len)];
    }
};

pub const max_segments = max_cards + 2;
/// Run-on strips kept per commit: two per row of the rows outside the cards.
pub const max_strips = 64;

/// A run-on strip and the edge cell background it is filled with.
pub const Strip = struct { rect: Rect, color: [4]f32 };

/// What a frame draws for split islands, worked out once per commit
/// (prepare) instead of per frame: the pieces of grid 1, the run-on strips
/// with their edge colours resolved from the committed rows, and grid 1's
/// bottom. Guarded by App.mu.
pub const Prepared = struct {
    pieces: [max_segments]Piece = undefined,
    pieces_len: usize = 0,
    strips: [max_strips]Strip = undefined,
    strips_len: usize = 0,
    root_bottom: i32 = 0,
    /// The strips, then every piece's rows, as one vertex list in view px:
    /// each piece's rows moved to its place and cut to its cells (bake), so
    /// a frame draws all of grid 1 in one call with no scissor. Capacity
    /// reused across commits.
    verts: std.ArrayListUnmanaged(core.Vertex) = .empty,
    /// Bumped by every prepare: the renderer uploads `verts` again.
    gen: u64 = 0,

    pub fn deinit(self: *Prepared, alloc: std.mem.Allocator) void {
        self.verts.deinit(alloc);
    }

    pub fn pieceSlice(self: *const Prepared) []const Piece {
        return self.pieces[0..self.pieces_len];
    }
    pub fn stripSlice(self: *const Prepared) []const Strip {
        return self.strips[0..self.strips_len];
    }
};

/// Fill `out` from `st` and grid 1's committed rows (`rows[i].verts.items`
/// the vertices of row i), baking the vertex list. On allocation failure the
/// list is left empty (the pieces and strips still hold). Pre: cell sizes > 0.
pub fn prepare(out: *Prepared, alloc: std.mem.Allocator, st: *const State, rows: anytype, cell_w: i32, cell_h: i32) void {
    prepareGeometry(out, st, rows, cell_w, cell_h);
    out.gen +%= 1;
    out.verts.clearRetainingCapacity();
    for (out.stripSlice()) |s| appendRect(&out.verts, alloc, s.rect, s.color) catch return out.verts.clearRetainingCapacity();
    for (out.pieceSlice()) |p| {
        var r: u32 = 0;
        while (r < p.rows) : (r += 1) {
            const row = p.row + r;
            if (row >= rows.len) break;
            bake(&out.verts, alloc, rows[row].verts.items, p) catch return out.verts.clearRetainingCapacity();
        }
    }
}

/// A solid rect as two background triangles (texCoord.x < 0).
fn appendRect(list: *std.ArrayListUnmanaged(core.Vertex), alloc: std.mem.Allocator, r: Rect, color: [4]f32) !void {
    const x0: f32 = @floatFromInt(r.x);
    const y0: f32 = @floatFromInt(r.y);
    const x1: f32 = @floatFromInt(r.right());
    const y1: f32 = @floatFromInt(r.bottom());
    const pts = [_][2]f32{ .{ x0, y0 }, .{ x1, y0 }, .{ x0, y1 }, .{ x1, y0 }, .{ x1, y1 }, .{ x0, y1 } };
    for (pts) |p| try list.append(alloc, .{ .position = p, .texCoord = .{ -1, -1 }, .color = color, .grid_id = 0, .deco_flags = 0, .deco_phase = 0 });
}

/// One grid 1 row's triangles moved to piece `p`'s place and cut to its
/// cells, as its scissor cut them: a background triangle is clamped to the
/// cells (a background run is an axis-aligned rect, so clamping its corners
/// clips it exactly); any other triangle (glyph, decoration) is kept whole
/// when it lies inside the cells' columns and dropped when it reaches past
/// them, so another window's cells on the same row never show.
pub fn bake(list: *std.ArrayListUnmanaged(core.Vertex), alloc: std.mem.Allocator, verts: []const core.Vertex, p: Piece) !void {
    const dx: f32 = @floatFromInt(p.dx);
    const dy: f32 = @floatFromInt(p.dy);
    const x0: f32 = @floatFromInt(p.cells.x);
    const x1: f32 = @floatFromInt(p.cells.right());
    const y0: f32 = @floatFromInt(p.cells.y);
    const y1: f32 = @floatFromInt(p.cells.bottom());
    var i: usize = 0;
    while (i + 2 < verts.len) : (i += 3) {
        var tri = [3]core.Vertex{ verts[i], verts[i + 1], verts[i + 2] };
        for (&tri) |*v| {
            v.position[0] += dx;
            v.position[1] += dy;
        }
        const lo = @min(tri[0].position[0], tri[1].position[0], tri[2].position[0]);
        const hi = @max(tri[0].position[0], tri[1].position[0], tri[2].position[0]);
        if (hi <= x0 or lo >= x1) continue;
        const plain_bg = tri[0].texCoord[0] < 0 and tri[0].deco_flags & deco_visual_mask == 0;
        if (plain_bg) {
            for (&tri) |*v| {
                v.position[0] = std.math.clamp(v.position[0], x0, x1);
                v.position[1] = std.math.clamp(v.position[1], y0, y1);
            }
        } else if (lo < x0 or hi > x1) continue;
        try list.appendSlice(alloc, &tri);
    }
}

fn prepareGeometry(out: *Prepared, st: *const State, rows: anytype, cell_w: i32, cell_h: i32) void {
    out.pieces_len = 0;
    out.strips_len = 0;
    out.root_bottom = rootBottomPx(st, cell_h);
    for (st.segments()) |s| {
        if (out.pieces_len == out.pieces.len) break;
        const p = piece(st, s, cell_w, cell_h);
        out.pieces[out.pieces_len] = p;
        out.pieces_len += 1;
        if (p.fill == null) continue;
        var r: u32 = 0;
        while (r < p.rows) : (r += 1) {
            const row = p.row + r;
            if (row >= rows.len) break;
            const verts = rows[row].verts.items;
            const sides = runOnStrips(p, p.cells.y + @as(i32, @intCast(r)) * cell_h, cell_h);
            if (sides.left) |l| if (cellBg(verts, s.col, cell_w)) |c| addStrip(out, l, c);
            if (sides.right) |rr| if (cellBg(verts, s.col + s.cols - 1, cell_w)) |c| addStrip(out, rr, c);
        }
    }
}

fn addStrip(out: *Prepared, r: Rect, c: [4]f32) void {
    if (out.strips_len == out.strips.len) return;
    out.strips[out.strips_len] = .{ .rect = r, .color = c };
    out.strips_len += 1;
}

/// Rows [lo, hi) of piece `p` whose pixel rows meet the band [top, bottom)
/// (view px); all of them for a null band. Empty when it misses.
pub fn pieceRowsInBand(p: Piece, row_h: i32, band: ?[2]i32) [2]u32 {
    const b = band orelse return .{ 0, p.rows };
    const top = @max(b[0], p.cells.y);
    const bottom = @min(b[1], p.cells.y + @as(i32, @intCast(p.rows)) * row_h);
    if (top >= bottom) return .{ 0, 0 };
    const lo: u32 = @intCast(@divFloor(top - p.cells.y, row_h));
    const hi: u32 = @intCast(@divFloor(bottom - p.cells.y + row_h - 1, row_h));
    return .{ lo, @min(hi, p.rows) };
}

pub const Rect = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,

    pub fn right(self: Rect) i32 {
        return self.x + self.w;
    }
    pub fn bottom(self: Rect) i32 {
        return self.y + self.h;
    }
};

pub fn cardRect(c: core.Card) Rect {
    return .{ .x = c.x_px, .y = c.y_px, .w = c.w_px, .h = c.h_px };
}

/// One piece of grid 1: rows [row, row + rows) drawn with the root layer
/// moved by (dx, dy) and clipped to `cells`. A piece outside the cards also
/// owns `fill`, the strip it spans (the cards' outer edges for a row above or
/// below them all, the card above for a statusline in a gap): past its cells
/// there the row's edge cells' backgrounds run on.
pub const Piece = struct {
    row: u32,
    rows: u32,
    cells: Rect,
    dx: i32,
    dy: i32,
    /// Null for a piece inside a card (a window's statusline).
    fill: ?Rect,
};

/// How segment `s` of `st` is drawn. Pre: cell sizes > 0.
pub fn piece(st: *const State, s: Segment, cell_w: i32, cell_h: i32) Piece {
    const cells: Rect = .{ .x = s.x_px, .y = s.y_px, .w = @as(i32, @intCast(s.cols)) * cell_w, .h = @as(i32, @intCast(s.rows)) * cell_h };
    var out: Piece = .{
        .row = s.row,
        .rows = s.rows,
        .cells = cells,
        .dx = s.x_px - @as(i32, @intCast(s.col)) * cell_w,
        .dy = s.y_px - @as(i32, @intCast(s.row)) * cell_h,
        .fill = null,
    };
    var top: i32 = std.math.maxInt(i32);
    var bottom: i32 = std.math.minInt(i32);
    var left: i32 = std.math.maxInt(i32);
    var right_edge: i32 = std.math.minInt(i32);
    for (st.slice()) |c| {
        const r = cardRect(c);
        // Inside a card: its statusline, drawn with the card.
        if (cells.x >= r.x and cells.y >= r.y and cells.right() <= r.right() and cells.bottom() <= r.bottom()) return out;
        top = @min(top, r.y);
        bottom = @max(bottom, r.bottom());
        left = @min(left, r.x);
        right_edge = @max(right_edge, r.right());
    }
    if (st.len == 0) return out;
    var fill = cells;
    if (cells.y < top or cells.y >= bottom) {
        fill.x = @min(left, cells.x);
        fill.w = @max(right_edge, cells.right()) - fill.x;
    } else {
        // A statusline in a gap spans the card above it.
        var above: ?Rect = null;
        for (st.slice()) |c| {
            const r = cardRect(c);
            if (r.x <= cells.x and cells.x < r.right() and r.bottom() <= cells.y) {
                if (above == null or r.bottom() > above.?.bottom()) above = r;
            }
        }
        if (above) |a| {
            fill.x = @min(a.x, cells.x);
            fill.w = @max(a.right(), cells.right()) - fill.x;
        }
    }
    out.fill = fill;
    return out;
}

/// Where grid 1 ends (surface px): the bottom of its last card or piece.
/// A layer reaching past it (the message grid, as tall as grid 1 and placed
/// at the cmdline row) is cut there, as the grid's own edge cuts it without
/// cards.
pub fn rootBottomPx(st: *const State, cell_h: i32) i32 {
    var b: i32 = 0;
    for (st.slice()) |c| b = @max(b, c.y_px + c.h_px);
    for (st.segments()) |s| b = @max(b, s.y_px + @as(i32, @intCast(s.rows)) * cell_h);
    return b;
}

/// DECO_VISUAL_MASK (Shaders.metal, main.glsl): a quad with none of these
/// and texCoord.x < 0 is a plain background.
const deco_visual_mask: u32 = 0x7F | (1 << 8) | (1 << 11);

/// The background colour of cell `col` in one row's vertices (cell `cell_w`
/// px wide, x from the row's left): the plain background quad over the
/// cell's centre, the last one when several overlap, as the last draws on
/// top. Null when none covers it (the default background, from the clear).
pub fn cellBg(verts: []const core.Vertex, col: u32, cell_w: i32) ?[4]f32 {
    const cx = (@as(f32, @floatFromInt(col)) + 0.5) * @as(f32, @floatFromInt(cell_w));
    var found: ?[4]f32 = null;
    var i: usize = 0;
    while (i + 2 < verts.len) : (i += 3) {
        const a = verts[i];
        if (a.texCoord[0] >= 0 or a.deco_flags & deco_visual_mask != 0) continue;
        const x0 = @min(a.position[0], verts[i + 1].position[0], verts[i + 2].position[0]);
        const x1 = @max(a.position[0], verts[i + 1].position[0], verts[i + 2].position[0]);
        if (x0 <= cx and cx < x1) found = a.color;
    }
    return found;
}

/// How far a cursor on grid 1 moves (dx, dy): with the piece that holds its
/// cell, whose top-left vertex it reads; none in a gap, where no piece is.
pub fn cursorShift(st: *const State, verts: []const core.Vertex, cell_w: i32, cell_h: i32) [2]i32 {
    if (verts.len == 0) return .{ 0, 0 };
    var x: f32 = verts[0].position[0];
    var y: f32 = verts[0].position[1];
    for (verts) |v| {
        x = @min(x, v.position[0]);
        y = @min(y, v.position[1]);
    }
    const row: i64 = @intFromFloat(@floor(y / @as(f32, @floatFromInt(cell_h))));
    const col: i64 = @intFromFloat(@floor(x / @as(f32, @floatFromInt(cell_w))));
    for (st.segments()) |s| {
        if (row < s.row or row >= s.row + s.rows or col < s.col or col >= s.col + s.cols) continue;
        return .{ s.x_px - @as(i32, @intCast(s.col)) * cell_w, s.y_px - @as(i32, @intCast(s.row)) * cell_h };
    }
    return .{ 0, 0 };
}

/// The view px bands grid 1 rows [row_start, row_end) occupy under split
/// islands: one per segment that holds any of them, at that segment's place.
/// Rows in no segment (the separators, and the rows under the window grids)
/// are not shown and damage nothing. Returns the number written to `out`.
pub fn rootRowBands(segs: []const Segment, row_start: u32, row_end: u32, row_h: i32, out: [][2]i32) usize {
    var n: usize = 0;
    for (segs) |s| {
        const lo = @max(row_start, s.row);
        const hi = @min(row_end, s.row + s.rows);
        if (lo >= hi or n == out.len) continue;
        out[n] = .{ s.y_px + @as(i32, @intCast(lo - s.row)) * row_h, s.y_px + @as(i32, @intCast(hi - s.row)) * row_h };
        n += 1;
    }
    return n;
}

/// The strips of `p.fill` left and right of its cells for one row starting at
/// `y` (each null when empty).
pub fn runOnStrips(p: Piece, y: i32, row_h: i32) struct { left: ?Rect, right: ?Rect } {
    const f = p.fill orelse return .{ .left = null, .right = null };
    const l: Rect = .{ .x = f.x, .y = y, .w = p.cells.x - f.x, .h = row_h };
    const r: Rect = .{ .x = p.cells.right(), .y = y, .w = f.right() - p.cells.right(), .h = row_h };
    return .{ .left = if (l.w > 0) l else null, .right = if (r.w > 0) r else null };
}

/// The split islands metrics the core lays the cards out with, device px:
/// the editor card's margin and padding, and macOS's gap between two cards
/// (EditorCardLayout.splitGapPt), each times the integer scale.
pub fn metrics(scale: i32, margin_pt: i32, padding_pt: i32) core.zonvie_split_islands_metrics {
    const s = @max(1, scale);
    return .{ .margin_px = margin_pt * s, .padding_px = padding_pt * s, .gap_px = split_gap_pt * s };
}

/// Ground between two split islands' cards (macOS EditorCardLayout.splitGapPt).
pub const split_gap_pt: i32 = 8;

// =========================================================================
// Tests
// =========================================================================

fn testState(cards: []const core.Card, segs: []const Segment) State {
    var st: State = .{};
    var map: core.SplitMap = std.mem.zeroes(core.SplitMap);
    map.segments_len = @intCast(segs.len);
    @memcpy(map.segments[0..segs.len], segs);
    st.set(cards, &map);
    return st;
}

const two_cards = [_]core.Card{
    .{ .grid_id = 2, .x_px = 12, .y_px = 12, .w_px = 400, .h_px = 600 },
    .{ .grid_id = 3, .x_px = 428, .y_px = 12, .w_px = 400, .h_px = 600 },
};

test "piece: a statusline inside its card is drawn with the card, moved to its place" {
    const st = testState(&two_cards, &.{.{ .row = 28, .rows = 1, .col = 41, .cols = 38, .x_px = 440, .y_px = 580 }});
    const p = piece(&st, st.segments()[0], 10, 20);
    try std.testing.expect(p.fill == null);
    // Cell (28, 41) lands at (440, 580).
    try std.testing.expectEqual(@as(i32, 440 - 410), p.dx);
    try std.testing.expectEqual(@as(i32, 580 - 560), p.dy);
    try std.testing.expectEqual(Rect{ .x = 440, .y = 580, .w = 380, .h = 20 }, p.cells);
}

test "piece: a row under all cards spans their outer edges" {
    const st = testState(&two_cards, &.{.{ .row = 29, .rows = 1, .col = 0, .cols = 80, .x_px = 24, .y_px = 640 }});
    const p = piece(&st, st.segments()[0], 10, 20);
    try std.testing.expectEqual(Rect{ .x = 12, .y = 640, .w = 828 - 12, .h = 20 }, p.fill.?);
    const s = runOnStrips(p, 640, 20);
    try std.testing.expectEqual(Rect{ .x = 12, .y = 640, .w = 12, .h = 20 }, s.left.?);
    try std.testing.expectEqual(Rect{ .x = 824, .y = 640, .w = 4, .h = 20 }, s.right.?);
}

test "piece: a statusline in a gap spans the card above it" {
    const cards = [_]core.Card{
        .{ .grid_id = 2, .x_px = 12, .y_px = 12, .w_px = 400, .h_px = 200 },
        .{ .grid_id = 4, .x_px = 12, .y_px = 260, .w_px = 400, .h_px = 200 },
        .{ .grid_id = 3, .x_px = 428, .y_px = 12, .w_px = 400, .h_px = 448 },
    };
    const st = testState(&cards, &.{.{ .row = 10, .rows = 1, .col = 0, .cols = 38, .x_px = 24, .y_px = 224 }});
    const p = piece(&st, st.segments()[0], 10, 20);
    try std.testing.expectEqual(Rect{ .x = 12, .y = 224, .w = 400, .h = 20 }, p.fill.?);
}

test "rootBottomPx: the lowest card or piece" {
    const st = testState(&two_cards, &.{.{ .row = 29, .rows = 2, .col = 0, .cols = 80, .x_px = 24, .y_px = 640 }});
    try std.testing.expectEqual(@as(i32, 680), rootBottomPx(&st, 20));
}

test "set: no cards or no map turns the islands off" {
    var st: State = .{};
    st.set(&two_cards, null);
    try std.testing.expect(!st.active);
    var map = std.mem.zeroes(core.SplitMap);
    st.set(&two_cards, &map);
    try std.testing.expect(st.active);
    st.set(&.{}, &map);
    try std.testing.expect(!st.active);
}

fn quad(x0: f32, x1: f32, color: [4]f32, uv_x: f32, deco: u32) [6]core.Vertex {
    var out: [6]core.Vertex = undefined;
    const xs = [6]f32{ x0, x1, x0, x1, x1, x0 };
    for (&out, xs) |*v, x| v.* = .{ .position = .{ x, 0 }, .texCoord = .{ uv_x, 0 }, .color = color, .grid_id = 1, .deco_flags = deco, .deco_phase = 0 };
    return out;
}

test "cellBg: the plain background over the cell, never glyph ink or a decoration" {
    const red = [4]f32{ 1, 0, 0, 1 };
    const green = [4]f32{ 0, 1, 0, 1 };
    var verts: [18]core.Vertex = undefined;
    const bg = quad(0, 100, red, -1, 0); // cells 0..9
    const glyph = quad(90, 100, green, 0.5, 0); // ink over cell 9
    const under = quad(90, 100, green, -1, 1 << 1); // an underline
    @memcpy(verts[0..6], &bg);
    @memcpy(verts[6..12], &glyph);
    @memcpy(verts[12..18], &under);
    try std.testing.expectEqual(red, cellBg(&verts, 9, 10).?);
    try std.testing.expectEqual(red, cellBg(&verts, 0, 10).?);
    try std.testing.expect(cellBg(&verts, 10, 10) == null);
}

test "metrics: margin, padding and the macOS gap, scaled" {
    const m = metrics(2, 6, 6);
    try std.testing.expectEqual(@as(i32, 12), m.margin_px);
    try std.testing.expectEqual(@as(i32, 12), m.padding_px);
    try std.testing.expectEqual(@as(i32, 16), m.gap_px);
}

test "cursorShift: a grid 1 cursor moves with the piece holding its cell" {
    const st = testState(&two_cards, &.{.{ .row = 29, .rows = 1, .col = 0, .cols = 80, .x_px = 24, .y_px = 640 }});
    // A cursor at cell (29, 3): its top-left vertex at (30, 580).
    var verts: [6]core.Vertex = quad(30, 40, .{ 1, 1, 1, 1 }, -1, 1 << 6);
    for (&verts) |*v| v.position[1] = 580;
    try std.testing.expectEqual([2]i32{ 24, 60 }, cursorShift(&st, &verts, 10, 20));
    // In no piece: where it is.
    for (&verts) |*v| v.position[1] = 100;
    try std.testing.expectEqual([2]i32{ 0, 0 }, cursorShift(&st, &verts, 10, 20));
}

test "rootRowBands: grid 1 rows go to their segments' places; rows in none damage nothing" {
    const segs = [_]Segment{
        .{ .row = 10, .rows = 1, .col = 0, .cols = 40, .x_px = 24, .y_px = 260 }, // a statusline
        .{ .row = 28, .rows = 2, .col = 0, .cols = 80, .x_px = 24, .y_px = 640 }, // statusline + cmdline
    };
    var out: [4][2]i32 = undefined;
    // Row 29 (the cmdline): the second row of the bottom segment.
    try std.testing.expectEqual(@as(usize, 1), rootRowBands(&segs, 29, 30, 20, &out));
    try std.testing.expectEqual([2]i32{ 660, 680 }, out[0]);
    // Rows 5..11: only row 10 is shown, in its statusline segment.
    try std.testing.expectEqual(@as(usize, 1), rootRowBands(&segs, 5, 11, 20, &out));
    try std.testing.expectEqual([2]i32{ 260, 280 }, out[0]);
    // Rows under the windows: nothing.
    try std.testing.expectEqual(@as(usize, 0), rootRowBands(&segs, 0, 10, 20, &out));
    // Across both segments: one band each.
    try std.testing.expectEqual(@as(usize, 2), rootRowBands(&segs, 0, 30, 20, &out));
}

test "prepare: pieces, strips with resolved edge colours, and grid 1's bottom, once" {
    const st = testState(&two_cards, &.{.{ .row = 1, .rows = 1, .col = 0, .cols = 80, .x_px = 24, .y_px = 640 }});
    const red = [4]f32{ 1, 0, 0, 1 };
    const Row = struct { verts: std.ArrayListUnmanaged(core.Vertex) };
    var bg = quad(0, 800, red, -1, 0);
    var rows = [_]Row{ .{ .verts = .empty }, .{ .verts = .{ .items = &bg, .capacity = bg.len } } };
    var out: Prepared = .{};
    defer out.deinit(std.testing.allocator);
    prepare(&out, std.testing.allocator, &st, &rows, 10, 20);
    // Two strips (6 vertices each), then the row cut to the cells.
    try std.testing.expectEqual(@as(usize, 2 * 6 + 6), out.verts.items.len);
    try std.testing.expectEqual(@as(usize, 1), out.pieces_len);
    try std.testing.expectEqual(@as(usize, 2), out.strips_len);
    try std.testing.expectEqual(Rect{ .x = 12, .y = 640, .w = 12, .h = 20 }, out.strips[0].rect);
    try std.testing.expectEqual(red, out.strips[1].color);
    try std.testing.expectEqual(@as(i32, 660), out.root_bottom);
}

test "pieceRowsInBand: only the rows a band meets" {
    const p: Piece = .{ .row = 28, .rows = 3, .cells = .{ .x = 0, .y = 600, .w = 100, .h = 60 }, .dx = 0, .dy = 0, .fill = null };
    try std.testing.expectEqual([2]u32{ 0, 3 }, pieceRowsInBand(p, 20, null));
    try std.testing.expectEqual([2]u32{ 1, 2 }, pieceRowsInBand(p, 20, .{ 620, 640 }));
    try std.testing.expectEqual([2]u32{ 1, 3 }, pieceRowsInBand(p, 20, .{ 625, 700 }));
    try std.testing.expectEqual([2]u32{ 0, 0 }, pieceRowsInBand(p, 20, .{ 0, 600 }));
}

test "bake: rows moved to the piece, backgrounds clamped to its cells, glyphs past them dropped" {
    const p: Piece = .{ .row = 0, .rows = 1, .cells = .{ .x = 100, .y = 500, .w = 50, .h = 20 }, .dx = 100, .dy = 500, .fill = null };
    var list: std.ArrayListUnmanaged(core.Vertex) = .empty;
    defer list.deinit(std.testing.allocator);
    const red = [4]f32{ 1, 0, 0, 1 };
    // A background run over cells 0..9 (x 0..100), wider than the piece's 5.
    const bg = quad(0, 100, red, -1, 0);
    try bake(&list, std.testing.allocator, &bg, p);
    try std.testing.expectEqual(@as(usize, 6), list.items.len);
    for (list.items) |v| {
        try std.testing.expect(v.position[0] >= 100 and v.position[0] <= 150);
        try std.testing.expectEqual(@as(f32, 500), v.position[1]);
    }
    list.clearRetainingCapacity();
    // A glyph inside the cells is kept, moved; one reaching past them dropped.
    const inside = quad(10, 20, red, 0.5, 0);
    const across = quad(45, 55, red, 0.5, 0);
    try bake(&list, std.testing.allocator, &inside, p);
    try bake(&list, std.testing.allocator, &across, p);
    try std.testing.expectEqual(@as(usize, 6), list.items.len);
    try std.testing.expectEqual(@as(f32, 110), list.items[0].position[0]);
}
