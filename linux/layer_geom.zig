//! A layer's pixel geometry: the surface's cell, or the grid's own font
//! (on_grid_font) when it has one. Pure; the painter, the pointer and the
//! row store all size a grid from here, so they agree on where a row is.

const std = @import("std");
const core = @import("zonvie_core");

/// A grid's own font as on_grid_font reports it, published at commit.
pub const GridFont = struct {
    font_id: u32,
    cell_w_px: u32,
    /// Row height, 'linespace' included.
    cell_h_px: u32,
    /// The pixel box the core clips the layer to and frames it by, margin
    /// included; 0 only for a grid with no rows or columns.
    extent_w_px: u32,
    extent_h_px: u32,
};

pub const Geom = struct {
    cell_w_px: u32,
    row_h_px: u32,
    rows: u32,
    cols: u32,
    /// Set for a grid in its own font: the layer is clipped to it, and its
    /// last row reaches its bottom (the core draws the bottom margin with
    /// that row).
    extent: ?[2]u32 = null,

    /// Pre: `font`, when given, has non-zero cells (the core never sends a
    /// zero cell with a non-zero font_id).
    pub fn of(layer: core.Layer, font: ?GridFont, surface_cell_w_px: u32, surface_row_h_px: u32) Geom {
        if (font) |f| {
            std.debug.assert(f.cell_w_px != 0 and f.cell_h_px != 0);
            return .{ .cell_w_px = f.cell_w_px, .row_h_px = f.cell_h_px, .rows = layer.rows, .cols = layer.cols, .extent = .{ f.extent_w_px, f.extent_h_px } };
        }
        return .{ .cell_w_px = surface_cell_w_px, .row_h_px = surface_row_h_px, .rows = layer.rows, .cols = layer.cols };
    }

    pub fn widthPx(self: Geom) u32 {
        return if (self.extent) |e| e[0] else self.cols * self.cell_w_px;
    }

    pub fn heightPx(self: Geom) u32 {
        return if (self.extent) |e| e[1] else self.rows * self.row_h_px;
    }

    /// Rows [start, end) as a layer-local band [top, bottom), within the
    /// layer's box.
    pub fn rowsBandPx(self: Geom, start: u32, end: u32) [2]u32 {
        var top = start * self.row_h_px;
        var bottom = end * self.row_h_px;
        if (self.extent) |e| {
            if (end >= self.rows) bottom = e[1];
            top = @min(top, e[1]);
            bottom = @min(bottom, e[1]);
        }
        return .{ top, @max(top, bottom) };
    }
};

/// The anchor whose smooth scroll `layer` moves bodily with, or null: a
/// buffer-tracking float (ZONVIE_LAYER_FOLLOWS_SCROLL) not scrolled in its
/// own right, anchored to a window that is not itself a float (macOS
/// surfaceFloatFollowsAnchorScroll). `layers` is the surface's list.
pub fn scrollAnchor(layer: core.Layer, scrolled_in_own_right: bool, layers: []const core.Layer) ?core.Layer {
    if (layer.flags & core.LAYER_FOLLOWS_SCROLL == 0 or scrolled_in_own_right) return null;
    if (layer.anchor_grid == layer.grid_id) return null;
    for (layers) |a| {
        if (a.grid_id != layer.anchor_grid) continue;
        return if (a.flags & core.LAYER_FLOAT == 0) a else null;
    }
    return null;
}

const testing = std.testing;

/// A rect, surface px, top-left origin.
pub const Rect = struct { x: i32, y: i32, w: i32, h: i32 };

/// The painted cells of a window `g` placed at `layer`: rows x cells,
/// which a grid in its own font may leave short of its extent.
pub fn cellsRect(layer: core.Layer, g: Geom) Rect {
    var w = g.cols * g.cell_w_px;
    var h = g.rows * g.row_h_px;
    if (g.extent) |e| {
        w = @min(w, e[0]);
        h = @min(h, e[1]);
    }
    return .{ .x = layer.x_px, .y = layer.y_px, .w = @intCast(w), .h = @intCast(h) };
}

/// The parts of the root's rows [0, `rows`) of height `row_h_px` from
/// `root.y`, `root.w` wide, that `covers` leave open, as rects: per row the
/// x-spans that no cover spanning the row's full height hides, consecutive
/// rows with the same spans merged into one band. A rect may be any of the
/// root's windows, each painting every cell of its rect opaque. Null when
/// the rects outnumber `out`, `covers` holds more than 64 or rows have no
/// height.
pub fn openRects(root: Rect, row_h_px: u32, rows: u32, covers: []const Rect, out: []Rect) ?usize {
    if (row_h_px == 0 or covers.len > 64) return null;
    const h: i32 = @intCast(row_h_px);
    const right = root.x + root.w;
    var n: usize = 0;
    // The previous row's rects: out[band..band + band_len].
    var band: usize = 0;
    var band_len: usize = 0;
    var spans: [64][2]i32 = undefined;
    var open: [65][2]i32 = undefined;
    for (0..rows) |r| {
        const top = root.y + @as(i32, @intCast(r)) * h;
        var k: usize = 0;
        for (covers) |cv| {
            if (cv.w <= 0 or cv.h <= 0 or cv.y > top or cv.y + cv.h < top + h) continue;
            // Insertion by left edge: a handful of windows per row.
            var i = k;
            while (i > 0 and spans[i - 1][0] > cv.x) : (i -= 1) spans[i] = spans[i - 1];
            spans[i] = .{ cv.x, cv.x + cv.w };
            k += 1;
        }
        var m: usize = 0;
        var reach = root.x;
        for (spans[0..k]) |sp| {
            if (reach >= right) break;
            const end = @min(sp[0], right);
            if (end > reach) {
                open[m] = .{ reach, end };
                m += 1;
            }
            reach = @max(reach, sp[1]);
        }
        if (reach < right) {
            open[m] = .{ reach, right };
            m += 1;
        }
        if (r > 0 and m == band_len and sameSpans(out[band .. band + band_len], open[0..m])) {
            for (out[band .. band + band_len]) |*o| o.h += h;
            continue;
        }
        if (n + m > out.len) return null;
        band = n;
        band_len = m;
        for (open[0..m]) |o| {
            out[n] = .{ .x = o[0], .y = top, .w = o[1] - o[0], .h = h };
            n += 1;
        }
    }
    return n;
}

fn sameSpans(rects: []const Rect, spans: []const [2]i32) bool {
    for (rects, spans) |r, sp| {
        if (r.x != sp[0] or r.x + r.w != sp[1]) return false;
    }
    return true;
}

/// Height, in px of the root grid at integer-or-not `scale`, across which
/// window separators fade in: a captionless window's top band (`band_pt`),
/// which lies over the grid since its editor reaches the window top, as
/// Windows fades them (sidebar_caption.separatorFadePx). 0 with a caption
/// or title band, below which the grid starts.
pub fn separatorFadePx(captionless: bool, band_pt: i32, scale: f32) f32 {
    return if (captionless) @as(f32, @floatFromInt(band_pt)) * scale else 0;
}

test "separators fade across a captionless band only" {
    try std.testing.expectEqual(@as(f32, 64), separatorFadePx(true, 32, 2));
    try std.testing.expectEqual(@as(f32, 0), separatorFadePx(false, 32, 2));
}

test "a buffer-tracking float follows the window it is anchored to" {
    const win: core.Layer = .{ .grid_id = 2, .anchor_grid = 1, .x_px = 0, .y_px = 0, .rows = 10, .cols = 10, .z = 1, .flags = core.LAYER_MOUSE_ENABLED };
    var float: core.Layer = .{ .grid_id = 5, .anchor_grid = 2, .x_px = 0, .y_px = 0, .rows = 2, .cols = 4, .z = 2, .flags = core.LAYER_FLOAT | core.LAYER_FOLLOWS_SCROLL };
    const layers = [_]core.Layer{ win, float };
    try testing.expectEqual(@as(i64, 2), scrollAnchor(float, false, &layers).?.grid_id);
    // Scrolled itself, it keeps its own offset.
    try testing.expect(scrollAnchor(float, true, &layers) == null);
    // A fixed float stays put.
    float.flags = core.LAYER_FLOAT;
    try testing.expect(scrollAnchor(float, false, &layers) == null);
}

test "a float anchored to a float does not follow" {
    const outer: core.Layer = .{ .grid_id = 4, .anchor_grid = 1, .x_px = 0, .y_px = 0, .rows = 5, .cols = 5, .z = 2, .flags = core.LAYER_FLOAT };
    const inner: core.Layer = .{ .grid_id = 6, .anchor_grid = 4, .x_px = 0, .y_px = 0, .rows = 1, .cols = 1, .z = 3, .flags = core.LAYER_FLOAT | core.LAYER_FOLLOWS_SCROLL };
    try testing.expect(scrollAnchor(inner, false, &.{ outer, inner }) == null);
}

fn testLayer(rows: u32, cols: u32) core.Layer {
    return .{ .grid_id = 2, .anchor_grid = 1, .x_px = 0, .y_px = 0, .rows = rows, .cols = cols, .z = 1, .flags = 0 };
}

test "a grid on the surface's font fills rows x cell" {
    const g = Geom.of(testLayer(3, 4), null, 8, 16);
    try testing.expectEqual(@as(u32, 32), g.widthPx());
    try testing.expectEqual(@as(u32, 48), g.heightPx());
    try testing.expectEqual([2]u32{ 16, 48 }, g.rowsBandPx(1, 3));
    try testing.expect(g.extent == null);
}

test "a grid in its own font uses its cell and is boxed by its extent" {
    const f: GridFont = .{ .font_id = 1, .cell_w_px = 12, .cell_h_px = 20, .extent_w_px = 50, .extent_h_px = 70 };
    const g = Geom.of(testLayer(3, 4), f, 8, 16);
    try testing.expectEqual(@as(u32, 50), g.widthPx());
    try testing.expectEqual(@as(u32, 70), g.heightPx());
    // The last row reaches the extent's bottom margin.
    try testing.expectEqual([2]u32{ 20, 70 }, g.rowsBandPx(1, 3));
    try testing.expectEqual([2]u32{ 0, 40 }, g.rowsBandPx(0, 2));
}

test "a band below a shrunk extent is empty, never inverted" {
    const f: GridFont = .{ .font_id = 1, .cell_w_px = 12, .cell_h_px = 20, .extent_w_px = 50, .extent_h_px = 30 };
    const g = Geom.of(testLayer(5, 4), f, 8, 16);
    try testing.expectEqual([2]u32{ 30, 30 }, g.rowsBandPx(2, 4));
}

fn expectOpen(want: []const Rect, root: Rect, rows: u32, covers: []const Rect) !void {
    var out: [8]Rect = undefined;
    const n = openRects(root, 10, rows, covers, &out) orelse return error.TestUnexpectedResult;
    try testing.expectEqualSlices(Rect, want, out[0..n]);
}

test "a single window leaves the rows past it open as one band" {
    // Root 100 px wide, rows 10 px; the window covers rows 0..3, then a
    // statusline and the cmdline row on the root.
    try expectOpen(&.{.{ .x = 0, .y = 40, .w = 100, .h = 20 }}, .{ .x = 0, .y = 0, .w = 100, .h = 60 }, 6, &.{.{ .x = 0, .y = 0, .w = 100, .h = 40 }});
}

test "a vertical split leaves its separator column open, not its rows" {
    try expectOpen(&.{.{ .x = 49, .y = 0, .w = 1, .h = 30 }}, .{ .x = 0, .y = 0, .w = 100, .h = 30 }, 3, &.{
        .{ .x = 0, .y = 0, .w = 49, .h = 30 },
        .{ .x = 50, .y = 0, .w = 50, .h = 30 },
    });
}

test "windows side by side with no gap close their rows together" {
    try expectOpen(&.{.{ .x = 0, .y = 0, .w = 50, .h = 10 }}, .{ .x = 0, .y = 0, .w = 100, .h = 30 }, 3, &.{
        .{ .x = 50, .y = 0, .w = 50, .h = 30 },
        .{ .x = 0, .y = 10, .w = 50, .h = 20 },
    });
}

test "a window covering only part of a row's height leaves that row open" {
    try expectOpen(&.{.{ .x = 0, .y = 10, .w = 100, .h = 10 }}, .{ .x = 0, .y = 0, .w = 100, .h = 20 }, 2, &.{.{ .x = 0, .y = 0, .w = 100, .h = 15 }});
}

test "no covers or empty rects leave the root open whole" {
    try expectOpen(&.{.{ .x = 0, .y = 0, .w = 100, .h = 20 }}, .{ .x = 0, .y = 0, .w = 100, .h = 20 }, 2, &.{});
    try expectOpen(&.{.{ .x = 0, .y = 0, .w = 100, .h = 20 }}, .{ .x = 0, .y = 0, .w = 100, .h = 20 }, 2, &.{.{ .x = 0, .y = 0, .w = 0, .h = 20 }});
}

test "covers past the root's edges open nothing outside it" {
    try expectOpen(&.{.{ .x = 10, .y = 0, .w = 90, .h = 10 }}, .{ .x = 0, .y = 0, .w = 100, .h = 10 }, 1, &.{
        .{ .x = -5, .y = 0, .w = 15, .h = 10 },
        .{ .x = 120, .y = 0, .w = 10, .h = 10 },
    });
}

test "no row height, or more rects than room, plans nothing" {
    var out: [1]Rect = undefined;
    try testing.expectEqual(@as(?usize, null), openRects(.{ .x = 0, .y = 0, .w = 100, .h = 20 }, 0, 2, &.{}, &out));
    // Two open spans on one row need two rects.
    try testing.expectEqual(@as(?usize, null), openRects(.{ .x = 0, .y = 0, .w = 100, .h = 10 }, 10, 1, &.{.{ .x = 40, .y = 0, .w = 20, .h = 10 }}, &out));
}

test "the same spans after other rows start a new band; a covered row between ends one" {
    // Rows 0 and 2 open across, row 1 open on the left half only.
    try expectOpen(&.{
        .{ .x = 0, .y = 0, .w = 100, .h = 10 },
        .{ .x = 0, .y = 10, .w = 50, .h = 10 },
        .{ .x = 0, .y = 20, .w = 100, .h = 10 },
    }, .{ .x = 0, .y = 0, .w = 100, .h = 30 }, 3, &.{.{ .x = 50, .y = 10, .w = 50, .h = 10 }});
    // Row 1 covered whole: rows 0 and 2 do not merge across it.
    try expectOpen(&.{
        .{ .x = 0, .y = 0, .w = 100, .h = 10 },
        .{ .x = 0, .y = 20, .w = 100, .h = 10 },
    }, .{ .x = 0, .y = 0, .w = 100, .h = 30 }, 3, &.{.{ .x = 0, .y = 10, .w = 100, .h = 10 }});
}

test "a root off the origin, covers that overlap, and a cover starting inside a row" {
    try expectOpen(&.{.{ .x = -20, .y = 5, .w = 10, .h = 20 }}, .{ .x = -20, .y = 5, .w = 100, .h = 20 }, 2, &.{
        .{ .x = -10, .y = 5, .w = 60, .h = 20 },
        .{ .x = 30, .y = 5, .w = 50, .h = 20 },
    });
    // The cover starts 4 px into row 0: that row stays open.
    try expectOpen(&.{.{ .x = 0, .y = 0, .w = 100, .h = 10 }}, .{ .x = 0, .y = 0, .w = 100, .h = 20 }, 2, &.{.{ .x = 0, .y = 4, .w = 100, .h = 16 }});
}

test "more than 64 covers plan nothing; rects that just fit do" {
    var out: [2]Rect = undefined;
    const many: [65]Rect = @splat(.{ .x = 0, .y = 0, .w = 1, .h = 10 });
    try testing.expectEqual(@as(?usize, null), openRects(.{ .x = 0, .y = 0, .w = 100, .h = 10 }, 10, 1, &many, &out));
    try testing.expectEqual(@as(?usize, 2), openRects(.{ .x = 0, .y = 0, .w = 100, .h = 10 }, 10, 1, &.{.{ .x = 40, .y = 0, .w = 20, .h = 10 }}, &out));
}

test "a grid in its own font covers its cells, not its extent's margin" {
    const g = Geom.of(.{ .grid_id = 2, .anchor_grid = 1, .x_px = 5, .y_px = 7, .rows = 2, .cols = 3, .z = 1, .flags = 0 }, .{ .font_id = 1, .cell_w_px = 10, .cell_h_px = 20, .extent_w_px = 40, .extent_h_px = 45 }, 8, 16);
    const r = cellsRect(.{ .grid_id = 2, .anchor_grid = 1, .x_px = 5, .y_px = 7, .rows = 2, .cols = 3, .z = 1, .flags = 0 }, g);
    try std.testing.expectEqual(Rect{ .x = 5, .y = 7, .w = 30, .h = 40 }, r);
}
