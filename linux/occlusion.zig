//! What a frame need not draw because the clear already shows it: the root
//! grid under its windows, and cells of the editor's background over the
//! clear, which holds that colour. No GL here; gl_renderer.zig draws by it.
//!
//! Every pixel stays as drawing it all would leave it, in whole and partial
//! frames alike. That rests on three things. The root is drawn only outside
//! the windows, so under a window lies the clear alone. A background is
//! left out only where nothing drawn before it reaches: not under a row of
//! its own grid whose glyphs reach down into it, and not on a window that
//! touches or overlaps another, across whose shared edge a glyph may reach
//! (a glyph reaches into a neighbouring cell at most, glyph_fit.zig, and
//! windows apart have a cell between them). And leaving a background in is
//! always right, so every doubt keeps it.
const std = @import("std");
const core = @import("zonvie_core");
const layer_geom = @import("layer_geom.zig");

pub const Rect = layer_geom.Rect;

/// One of the root's windows (no float, not the message grid).
pub const Window = struct {
    /// Its painted cells (layer_geom.cellsRect).
    rect: Rect,
    /// Its committed rows cover `rect`: every row there and not empty.
    /// Without them it hides nothing.
    painted: bool,
    /// It may leave backgrounds out: no grid font of its own (whose margin
    /// lies over the root) and no float drawn before it.
    plain: bool,
};

pub const Plan = struct {
    /// Root rows not drawn: hidden whole.
    skip: []const bool,
    /// The root's open rects, surface px, reaching the view's edges where
    /// they lie on the root's: its rows are drawn clipped to them.
    open: []const Rect,
    /// The windows too leave out cells of the editor's background.
    windows_drop: bool,
};

/// The plan for a root of `rows` rows of `row_h_px` at `root`, under
/// `windows`, in a view `view_w` x `view_h`. `skip` and `open` are the
/// caller's storage. Null when there is nothing to gain or no telling: no
/// window, one not painted, rows past `skip`, or more open rects than
/// `open` holds. The windows drop backgrounds only when every one is plain,
/// lies on whole root rows and stands clear of the others.
pub fn plan(root: Rect, row_h_px: u32, rows: u32, windows: []const Window, view_w: i32, view_h: i32, skip: []bool, open: []Rect) ?Plan {
    if (windows.len == 0 or windows.len > 64 or rows > skip.len or row_h_px == 0) return null;
    const h: i32 = @intCast(row_h_px);
    var covers: [64]Rect = undefined;
    var windows_drop = true;
    for (windows, 0..) |w, i| {
        if (!w.painted) return null;
        const c = w.rect;
        if (!w.plain or @mod(c.y - root.y, h) != 0 or @mod(c.h, h) != 0) windows_drop = false;
        // Touching counts: a glyph may reach across the shared edge.
        for (covers[0..i]) |o| {
            if (c.x <= o.x + o.w and o.x <= c.x + c.w and c.y <= o.y + o.h and o.y <= c.y + c.h) windows_drop = false;
        }
        covers[i] = c;
    }
    const n = layer_geom.openRects(root, row_h_px, rows, covers[0..windows.len], open) orelse return null;
    const marks = skip[0..rows];
    @memset(marks, true);
    for (open[0..n]) |r| {
        const r0: usize = @intCast(@divTrunc(r.y - root.y, h));
        const r1: usize = @intCast(@divTrunc(r.y + r.h - root.y, h));
        @memset(marks[r0..@min(r1, marks.len)], false);
    }
    // Past the root's cells nothing covers it: a rect at its edge reaches
    // the view's, so glyphs reaching out of the cells are not cut.
    const right = root.x + root.w;
    const bottom = root.y + @as(i32, @intCast(rows)) * h;
    for (open[0..n]) |*r| {
        if (r.x + r.w == right) r.w = @max(r.w, view_w - r.x);
        if (r.y + r.h == bottom) r.h = @max(r.h, view_h - r.y);
        if (r.x == root.x and r.x > 0) {
            r.w += r.x;
            r.x = 0;
        }
        if (r.y == root.y and r.y > 0) {
            r.h += r.y;
            r.y = 0;
        }
    }
    return .{ .skip = marks, .open = open[0..n], .windows_drop = windows_drop };
}

/// Whether a row draws below its own band: the band is its first quad, its
/// first cell background, which spans the row's height; a row that does
/// not start with one counts as reaching below.
pub fn reachesBelow(verts: []const core.Vertex) bool {
    if (verts.len < 6) return false;
    if (verts[0].texCoord[0] >= 0) return true;
    var bottom = verts[0].position[1];
    for (verts[1..6]) |v| bottom = @max(bottom, v.position[1]);
    for (verts[6..]) |v| if (v.position[1] > bottom) return true;
    return false;
}

/// A colour's 8-bit RGB as 0xRRGGBB, as a unorm8 framebuffer stores it.
pub fn rgb8(c: [4]f32) u32 {
    var out: u32 = 0;
    for (c[0..3]) |v| out = out << 8 | @as(u32, @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255)));
    return out;
}

/// A row's vertices without its leading background quads of colour `bg`
/// (0xRRGGBB, opaque), as the runs to keep: compared as the 8-bit colour
/// the framebuffer stores, which is what the clear holds. The core emits a
/// row's cell backgrounds first, as plain solid quads (uv.x < 0, no
/// decoration but DECO_SCROLLABLE); the first other quad ends the search.
pub const KeptRuns = struct {
    verts: []const core.Vertex,
    bg: u32,
    at: usize = 0,
    searching: bool = true,

    pub fn next(self: *KeptRuns) ?[]const core.Vertex {
        const verts = self.verts;
        if (self.at >= verts.len) return null;
        const from = self.at;
        var i = from;
        while (self.searching and i + 6 <= verts.len) : (i += 6) {
            const v = verts[i];
            if (v.texCoord[0] >= 0 or v.deco_flags & ~core.DECO_SCROLLABLE != 0) break;
            if (v.color[3] != 1 or rgb8(v.color) != self.bg) continue;
            self.at = i + 6;
            if (i > from) return verts[from..i];
            return self.next();
        }
        self.searching = false;
        self.at = verts.len;
        return verts[from..];
    }
};

const testing = std.testing;

fn solid(y0: f32, y1: f32, rgb: u32, alpha: f32, deco: u32) [6]core.Vertex {
    const c: [4]f32 = .{
        @as(f32, @floatFromInt((rgb >> 16) & 0xff)) / 255.0,
        @as(f32, @floatFromInt((rgb >> 8) & 0xff)) / 255.0,
        @as(f32, @floatFromInt(rgb & 0xff)) / 255.0,
        alpha,
    };
    var q: [6]core.Vertex = undefined;
    for (&q, [_]f32{ y0, y1, y0, y0, y1, y1 }) |*v, y| v.* = .{ .position = .{ 0, y }, .texCoord = .{ -1, -1 }, .color = c, .grid_id = 2, .deco_flags = deco, .deco_phase = 0 };
    return q;
}

fn glyph(y0: f32, y1: f32) [6]core.Vertex {
    var q = solid(y0, y1, 0xffffff, 1, 0);
    for (&q) |*v| v.texCoord = .{ 0.5, 0.5 };
    return q;
}

const bg: u32 = 0x14161b;

fn keptLen(verts: []const core.Vertex) usize {
    var it: KeptRuns = .{ .verts = verts, .bg = bg };
    var n: usize = 0;
    while (it.next()) |run| n += run.len;
    return n;
}

test "a row's default backgrounds are left out, its other backgrounds and glyphs kept" {
    const row = solid(0, 10, bg, 1, 0) ++ solid(0, 10, 0x303030, 1, 0) ++ solid(0, 10, bg, 1, core.DECO_SCROLLABLE) ++ glyph(1, 9);
    try testing.expectEqual(@as(usize, 12), keptLen(&row));
    var it: KeptRuns = .{ .verts = &row, .bg = bg };
    const first = it.next().?;
    try testing.expectEqual(@as(usize, 6), first.len);
    try testing.expectEqual(@as(u32, 0x303030), rgb8(first[0].color));
    try testing.expect(it.next().?[0].texCoord[0] >= 0);
    try testing.expectEqual(@as(?[]const core.Vertex, null), it.next());
}

test "only opaque, undecorated backgrounds before the first other quad are left out" {
    // A translucent default background blends with what is under it.
    try testing.expectEqual(@as(usize, 6), keptLen(&solid(0, 10, bg, 0.5, 0)));
    // A decoration of the default colour is no background.
    try testing.expectEqual(@as(usize, 6), keptLen(&solid(0, 10, bg, 1, 1)));
    // Past the first glyph nothing is searched: a solid of that colour
    // there (a block glyph, a cursor) stays.
    const row = glyph(1, 9) ++ solid(0, 10, bg, 1, 0);
    try testing.expectEqual(@as(usize, 12), keptLen(&row));
    try testing.expectEqual(@as(usize, 0), keptLen(&.{}));
    try testing.expectEqual(@as(usize, 0), keptLen(&solid(0, 10, bg, 1, 0)));
}

test "the colour is compared as the framebuffer stores it" {
    // 27/255 as the core's multiply by 1/255 rounds it, one ulp from the
    // division.
    var q = solid(0, 10, bg, 1, 0);
    for (&q) |*v| v.color[2] = @as(f32, 27.0) * @as(f32, 1.0 / 255.0);
    try testing.expectEqual(@as(usize, 0), keptLen(&q));
    try testing.expectEqual(@as(u32, 0xff0080), rgb8(.{ 1.2, -0.1, 0.5, 1 }));
}

test "a row reaches below when a vertex lies under its first background" {
    try testing.expect(!reachesBelow(&(solid(0, 10, bg, 1, 0) ++ glyph(1, 10))));
    try testing.expect(reachesBelow(&(solid(0, 10, bg, 1, 0) ++ glyph(1, 12))));
    // No leading background to measure by: taken as reaching.
    try testing.expect(reachesBelow(&glyph(1, 9)));
    try testing.expect(!reachesBelow(&.{}));
}

fn win(x: i32, y: i32, w: i32, h: i32) Window {
    return .{ .rect = .{ .x = x, .y = y, .w = w, .h = h }, .painted = true, .plain = true };
}

const root_rect: Rect = .{ .x = 0, .y = 0, .w = 100, .h = 60 };

test "one window: its rows are skipped, the rest open to the view's edges, backgrounds dropped" {
    var skip: [8]bool = undefined;
    var open: [4]Rect = undefined;
    const p = plan(root_rect, 10, 6, &.{win(0, 0, 100, 40)}, 104, 66, &skip, &open).?;
    try testing.expectEqualSlices(bool, &.{ true, true, true, true, false, false }, p.skip);
    // Right of the cells and below them is the view's margin.
    try testing.expectEqualSlices(Rect, &.{.{ .x = 0, .y = 40, .w = 104, .h = 26 }}, p.open);
    try testing.expect(p.windows_drop);
}

test "a vertical split: every row is drawn, clipped to the separator column" {
    var skip: [8]bool = undefined;
    var open: [4]Rect = undefined;
    const p = plan(root_rect, 10, 6, &.{ win(0, 0, 49, 50), win(50, 0, 50, 50) }, 100, 60, &skip, &open).?;
    try testing.expectEqualSlices(bool, &.{ false, false, false, false, false, false }, p.skip);
    try testing.expectEqualSlices(Rect, &.{ .{ .x = 49, .y = 0, .w = 1, .h = 50 }, .{ .x = 0, .y = 50, .w = 100, .h = 10 } }, p.open);
    try testing.expect(p.windows_drop);
}

test "a root off the view's corner opens up to the corner" {
    var skip: [8]bool = undefined;
    var open: [4]Rect = undefined;
    const p = plan(.{ .x = 4, .y = 6, .w = 100, .h = 20 }, 10, 2, &.{win(4, 6, 100, 10)}, 110, 30, &skip, &open).?;
    try testing.expectEqualSlices(Rect, &.{.{ .x = 0, .y = 16, .w = 110, .h = 14 }}, p.open);
}

test "windows that touch or overlap, off the root's rows, or not plain keep their backgrounds" {
    var skip: [8]bool = undefined;
    var open: [4]Rect = undefined;
    // Side by side with no separator.
    try testing.expect(!plan(root_rect, 10, 6, &.{ win(0, 0, 50, 40), win(50, 0, 50, 40) }, 100, 60, &skip, &open).?.windows_drop);
    // Stacked with no statusline between.
    try testing.expect(!plan(root_rect, 10, 6, &.{ win(0, 0, 100, 20), win(0, 20, 100, 20) }, 100, 60, &skip, &open).?.windows_drop);
    try testing.expect(!plan(root_rect, 10, 6, &.{ win(0, 0, 60, 40), win(40, 10, 60, 30) }, 100, 60, &skip, &open).?.windows_drop);
    // Half a row down, and half a row short.
    try testing.expect(!plan(root_rect, 10, 6, &.{win(0, 5, 100, 40)}, 100, 60, &skip, &open).?.windows_drop);
    try testing.expect(!plan(root_rect, 10, 6, &.{win(0, 0, 100, 35)}, 100, 60, &skip, &open).?.windows_drop);
    var w = win(0, 0, 100, 40);
    w.plain = false;
    const p = plan(root_rect, 10, 6, &.{w}, 100, 60, &skip, &open).?;
    try testing.expect(!p.windows_drop);
    // The root is still left out under it.
    try testing.expect(p.skip[0]);
}

test "nothing is planned without a window, with one not painted, or past the storage" {
    var skip: [8]bool = undefined;
    var open: [4]Rect = undefined;
    try testing.expect(plan(root_rect, 10, 6, &.{}, 100, 60, &skip, &open) == null);
    var w = win(0, 0, 100, 40);
    w.painted = false;
    try testing.expect(plan(root_rect, 10, 6, &.{w}, 100, 60, &skip, &open) == null);
    try testing.expect(plan(root_rect, 10, 9, &.{win(0, 0, 100, 40)}, 100, 60, &skip, &open) == null);
    try testing.expect(plan(root_rect, 0, 6, &.{win(0, 0, 100, 40)}, 100, 60, &skip, &open) == null);
    var one: [1]Rect = undefined;
    try testing.expect(plan(root_rect, 10, 6, &.{ win(0, 0, 49, 50), win(50, 0, 50, 50) }, 100, 60, &skip, &one) == null);
}
