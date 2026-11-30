//! Fitting a rasterized glyph into the cells Neovim gave its character.
//!
//! Neovim decides how many cells a character takes ('ambiwidth', emoji
//! width, East Asian Width); the font that ends up drawing it does not know
//! that. A fallback CJK font draws U+25A0 two cells wide even when
//! 'ambiwidth' is "single", and some color emoji are a little wider than
//! two cells. Drawn as they come, such glyphs spill into the neighbouring
//! cell and overlap its character.
//!
//! The fit works on the rasterized bitmap, so it is the same on every
//! frontend and needs nothing from the rasterizer beyond the bitmap it
//! already returns:
//!   - ink that fits the cells' width but sticks out of them is shifted in;
//!   - ink wider than the cells is resampled down (area average, which is
//!     exact coverage for any scale) about its text line's center.
//! A little slack on either side (Fit.slackPx) keeps a glyph designed to
//! fill its cell from being resampled over an antialiasing fringe. Only the
//! horizontal extent decides the fit; a resampled glyph shrinks in both
//! directions, and the vertical extent is otherwise left to the existing
//! row trimming.
//!
//! Every function here is pure: inputs in, result out, no Core access.

const std = @import("std");

/// How a glyph is fitted: the cells it may use and how far its ink may
/// stick out of them before it is resampled. The bitmap a glyph ends up
/// with depends on this, so it is part of the glyph's cache key.
pub const Fit = enum(u2) {
    /// Drawn as rasterized.
    none = 0,
    /// One cell.
    one = 1,
    /// Two cells: a double-width character, or an icon followed by a blank.
    two = 2,
    /// One cell of an italic run. The slant leans the glyph over its
    /// neighbour by design, as it does for the ASCII around it, so it gets
    /// half a cell of slack; a glyph drawn for two cells still exceeds that
    /// and is resampled.
    one_slanted = 3,

    pub fn cols(self: Fit) u32 {
        return switch (self) {
            .none => 0,
            .one, .one_slanted => 1,
            .two => 2,
        };
    }

    /// Pixels of ink allowed outside the cells on either side, for cells
    /// `cell_w_px` wide. The upright slack absorbs what antialiasing and
    /// subpixel filtering add to a glyph designed to fill its cell.
    pub fn slackPx(self: Fit, cell_w_px: u32) u32 {
        return switch (self) {
            .none => 0,
            .one, .two => @max(1, cell_w_px / 16),
            .one_slanted => cell_w_px / 2,
        };
    }
};

/// What the fit of a character depends on.
pub const CellInfo = struct {
    scalar: u32,
    /// Cells Neovim gave the character (0 for a zero-width scalar).
    cols: u32,
    italic: bool = false,
    /// The cell after the character holds a space. Only read when
    /// usesNextCell; callers may leave it false otherwise.
    next_is_blank: bool = false,
};

/// Whether CellInfo.next_is_blank can change the fit of `scalar` in `cols`
/// cells: only a private-use icon in one cell looks at its neighbour.
pub inline fn usesNextCell(scalar: u32, cols: u32) bool {
    return cols == 1 and scalar >= 0xE000 and classify(scalar) == .icon;
}

/// The fit for a character.
///
/// - ASCII comes from the primary font, which is designed for the cell;
///   italic overhang and programming-ligature pieces extend past it on
///   purpose.
/// - Joining glyphs (box drawing, Powerline, bracket pieces, cursive
///   scripts) meet their neighbours at the cell edge; shrinking or shifting
///   them leaves gaps.
/// - A private-use icon is drawn wider than its one cell by fonts that
///   expect a blank after it; it takes that blank when there is one.
pub inline fn fitFor(cell: CellInfo) Fit {
    if (cell.cols == 0 or cell.scalar < 0x80) return .none;
    return switch (classify(cell.scalar)) {
        .joining => .none,
        .icon => if (cell.cols >= 2 or cell.next_is_blank) .two else .one,
        .plain => if (cell.cols >= 2) .two else if (cell.italic) .one_slanted else .one,
    };
}

const Class = enum { plain, joining, icon };

/// Runs once per non-ASCII glyph drawn, cached or not, so the planes are
/// split first: the bulk of what a row holds (CJK, Hangul, emoji) is told
/// apart in a few comparisons.
inline fn classify(scalar: u32) Class {
    if (scalar < 0x2380) {
        if (scalar < 0x0600) return .plain;
        return switch (scalar) {
            0x0600...0x077F, // Arabic, Syriac, Arabic Supplement
            0x07C0...0x07FF, // N'Ko
            0x0870...0x08FF, // Arabic Extended-B, -A
            0x1800...0x18AF, // Mongolian
            => .joining,
            else => .plain,
        };
    }
    if (scalar < 0x2600) {
        return switch (scalar) {
            0x239B...0x23B3, // bracket pieces, horizontal line extension
            0x23BA...0x23BD, // horizontal scan lines
            0x2500...0x259F, // box drawing, block elements
            => .joining,
            else => .plain,
        };
    }
    if (scalar < 0xE000) return .plain;
    if (scalar < 0xF900) {
        // The BMP private use area; Powerline separators join.
        return if (scalar >= 0xE0A0 and scalar <= 0xE0D7) .joining else .icon;
    }
    if (scalar < 0x1CC00) {
        return switch (scalar) {
            0xFB50...0xFDFF, // Arabic Presentation Forms-A
            0xFE70...0xFEFF, // Arabic Presentation Forms-B
            => .joining,
            else => .plain,
        };
    }
    if (scalar < 0xF0000) {
        return switch (scalar) {
            0x1CC00...0x1CEBF, // Symbols for Legacy Computing Supplement
            0x1FB00...0x1FBFF, // Symbols for Legacy Computing
            => .joining,
            else => .plain,
        };
    }
    return switch (scalar) {
        0xF0000...0xFFFFD, 0x100000...0x10FFFD => .icon,
        else => .plain,
    };
}

/// The cache key of a glyph fitted as `fit`: `key` (a glyphCacheSlotKey or
/// clusterCacheKey) with the fit in its top two bits. `.none` returns `key`
/// unchanged, so unfitted entries keep the keys they always had. A
/// glyphCacheSlotKey never sets those bits, so its four fits are four keys
/// and none is the invalid sentinel; a clusterCacheKey with extras is a
/// 64-bit hash, where fits stay apart with the hash's own collision odds.
pub fn keyWithFit(key: u64, fit: Fit) u64 {
    return key ^ (@as(u64, @intFromEnum(fit)) << 62);
}

/// The cache hash for the same entry; `hash` is the base key's hash.
pub fn hashWithFit(hash: u32, fit: Fit) u32 {
    return hash ^ (@as(u32, @intFromEnum(fit)) *% 0x85EBCA6B);
}

/// A read-only view of a bitmap the rasterizer returned.
pub const BitmapView = struct {
    pixels: [*]const u8,
    width: u32,
    height: u32,
    /// Bytes per row; at least width * bytes_per_pixel.
    pitch: u32,
    bytes_per_pixel: u32,
    /// The rows are stored bottom row first (a negative zonvie_glyph_bitmap
    /// pitch). row(0) is the top row either way.
    bottom_up: bool = false,

    fn row(self: BitmapView, y: u32) []const u8 {
        const stored = if (self.bottom_up) self.height - 1 - y else y;
        return self.pixels[@as(usize, stored) * self.pitch ..][0 .. @as(usize, self.width) * self.bytes_per_pixel];
    }
};

/// Columns [lo, hi) of the bitmap that hold any ink.
pub const InkSpan = struct {
    lo: u32,
    hi: u32,

    pub fn width(self: InkSpan) u32 {
        return self.hi - self.lo;
    }
};

/// Coverage at or below this is not ink: the faint fringe antialiasing and
/// subpixel filtering leave around a glyph is not worth resampling it for.
pub const INK_THRESHOLD: u8 = 16;

/// Bitmaps wider or taller than this are not fitted. No glyph is this
/// large; the bound keeps the resampler's fixed-point steps in range.
pub const MAX_SRC_PX: u32 = 8192;

/// The inked columns of `bm`, or null when it has no ink. A pixel is ink
/// when any of its channels is above `threshold`.
pub fn inkSpan(bm: BitmapView, threshold: u8) ?InkSpan {
    var lo: u32 = bm.width;
    var hi: u32 = 0;
    const bpp = bm.bytes_per_pixel;
    var y: u32 = 0;
    while (y < bm.height) : (y += 1) {
        const r = bm.row(y);
        // Only columns outside the span found so far can widen it.
        var x: u32 = 0;
        while (x < lo) : (x += 1) {
            if (isInk(r[@as(usize, x) * bpp ..][0..bpp], threshold)) {
                lo = x;
                break;
            }
        }
        if (lo == bm.width) continue;
        x = bm.width;
        while (x > @max(hi, lo + 1)) : (x -= 1) {
            if (isInk(r[@as(usize, x - 1) * bpp ..][0..bpp], threshold)) {
                hi = x;
                break;
            }
        }
        hi = @max(hi, lo + 1);
    }
    if (lo == bm.width) return null;
    return .{ .lo = lo, .hi = hi };
}

fn isInk(px: []const u8, threshold: u8) bool {
    for (px) |b| if (b > threshold) return true;
    return false;
}

/// What to do with a glyph so its ink stays inside its cells.
pub const Plan = union(enum) {
    /// The ink already lies inside the cells.
    keep,
    /// Move the bitmap right by this many pixels (negative moves it left).
    shift: i32,
    /// Resample the inked columns down to `dst_w` x `dst_h` and place the
    /// result with these bearings.
    scale: Scale,
};

pub const Scale = struct {
    /// Inked source columns to resample.
    src_lo: u32,
    src_hi: u32,
    dst_w: u32,
    dst_h: u32,
    bearing_x: i32,
    bearing_y: i32,
};

/// The text line a glyph is drawn on, from its baseline: `ascent_px` above
/// it and `descent_px` below it (both measured as distances, >= 0).
pub const LineBox = struct {
    ascent_px: f32,
    descent_px: f32,

    /// The line's vertical center, above the baseline (negative below).
    /// Metrics that are not finite numbers describe no line; the baseline
    /// stands in for its center.
    fn center(self: LineBox) f64 {
        if (!std.math.isFinite(self.ascent_px) or !std.math.isFinite(self.descent_px)) return 0;
        return (@as(f64, self.ascent_px) - @as(f64, self.descent_px)) / 2;
    }
};

/// The plan for a bitmap of `height` rows (> 0) whose left edge is
/// `bearing_x` from the pen and top edge `bearing_y` above the baseline,
/// inked in columns `ink`, placed in cells `avail_w_px` wide (> 0) on the
/// text line `line`. The ink may stick out of the cells by `slack_px` on
/// either side (Fit.slackPx).
///
/// Ink no wider than the cells plus the slack is not resampled. It is
/// shifted the least distance that brings it within the slack of the cells,
/// so a glyph that only slightly overhangs keeps its designed position.
///
/// Wider ink is resampled to exactly the cells' width.
///
/// A scaled glyph is drawn as if its whole text line were scaled about the
/// line's center: every height y above the baseline becomes
/// c + (y - c) * scale. Its place against the baseline, ascent and descent
/// keeps its proportions, and a glyph whose font sits it off the line's
/// center (a CJK face's ideographic box is higher than a Latin line) moves
/// only that offset times the scale away from it, instead of keeping the
/// whole offset at a smaller size.
pub fn plan(bearing_x: i32, bearing_y: i32, height: u32, ink: InkSpan, avail_w_px: u32, slack_px: u32, line: LineBox) Plan {
    std.debug.assert(avail_w_px > 0 and height > 0 and ink.hi > ink.lo);
    const ink_w: i64 = ink.width();
    const ink_left: i64 = @as(i64, bearing_x) + ink.lo;
    const slack: i64 = slack_px;
    const max_left: i64 = @as(i64, avail_w_px) + slack - ink_w;
    if (max_left >= 0) {
        // max_left >= 0 > -slack - 1, so the range is not empty.
        const target = std.math.clamp(ink_left, -slack, max_left);
        if (target == ink_left) return .keep;
        return .{ .shift = saturateI32(target - ink_left) };
    }
    // ink_w > avail_w_px >= 1, so the scale is in (0, 1).
    const dst_w = avail_w_px;
    const scale = @as(f64, @floatFromInt(dst_w)) / @as(f64, @floatFromInt(ink_w));
    const dst_h: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(height)) * scale))));
    const c = line.center();
    const top = c + (@as(f64, @floatFromInt(bearing_y)) - c) * scale;
    return .{ .scale = .{
        .src_lo = ink.lo,
        .src_hi = ink.hi,
        .dst_w = dst_w,
        .dst_h = dst_h,
        .bearing_x = 0,
        .bearing_y = std.math.lossyCast(i32, @round(top)),
    } };
}

fn saturateI32(v: i64) i32 {
    return @intCast(std.math.clamp(v, std.math.minInt(i32), std.math.maxInt(i32)));
}

/// The u32 scratch downscale needs for a `src_h`-row source resampled to
/// `dst_w` columns of `bpp` channels.
pub fn downscaleScratchLen(src_h: u32, dst_w: u32, bpp: u32) usize {
    return @as(usize, src_h) * dst_w * bpp;
}

/// Resample columns [src_lo, src_hi) of `src` into `dst` (`dst_w` x `dst_h`,
/// tightly packed, src.bytes_per_pixel per pixel) by area averaging: each
/// destination pixel is the coverage-weighted mean of the source pixels its
/// footprint overlaps. Channels are averaged independently: exact for
/// coverage and premultiplied color, and for subpixel coverage a per-channel
/// average that keeps each channel's total but not its subpixel phase.
/// Never upsamples: dst_w <= src_hi - src_lo and dst_h <= src.height.
///
/// The box filter is separable, so it runs as a horizontal pass into
/// `scratch` (downscaleScratchLen) and a vertical pass out of it, in 16.16
/// fixed point: no float conversion per pixel.
pub fn downscale(src: BitmapView, src_lo: u32, src_hi: u32, dst: []u8, dst_w: u32, dst_h: u32, scratch: []u32) void {
    const bpp = src.bytes_per_pixel;
    std.debug.assert(dst_w > 0 and dst_h > 0 and dst_w <= src_hi - src_lo and dst_h <= src.height);
    std.debug.assert(dst.len >= @as(usize, dst_w) * dst_h * bpp);
    std.debug.assert(scratch.len >= downscaleScratchLen(src.height, dst_w, bpp));
    // The channel count is a compile-time constant in each copy, so the
    // per-channel loops unroll.
    switch (bpp) {
        inline 1, 3, 4 => |n| downscaleChannels(n, src, src_lo, src_hi, dst, dst_w, dst_h, scratch),
        else => unreachable,
    }
}

fn downscaleChannels(comptime bpp: u32, src: BitmapView, src_lo: u32, src_hi: u32, dst: []u8, dst_w: u32, dst_h: u32, scratch: []u32) void {
    // One 64-bit sum per channel, as scalars: no SIMD target multiplies
    // 64-bit lanes, so a vector here is taken apart lane by lane.
    const Acc = [bpp]u64;
    const row_len = @as(usize, dst_w) * bpp;

    // Horizontal: each scratch value is a column-footprint mean, times 256
    // to keep 8 fractional bits for the vertical pass.
    const fx = Footprint.init(src_hi - src_lo, dst_w);
    var sy: u32 = 0;
    while (sy < src.height) : (sy += 1) {
        const r = src.row(sy)[@as(usize, src_lo) * bpp ..];
        const out = scratch[@as(usize, sy) * row_len ..][0..row_len];
        var dx: u32 = 0;
        while (dx < dst_w) : (dx += 1) {
            var acc: Acc = @splat(0);
            var it = fx.cells(dx);
            while (it.next()) |cw| {
                const px = r[@as(usize, cw.i) * bpp ..][0..bpp];
                inline for (0..bpp) |c| acc[c] += @as(u64, cw.w) * px[c];
            }
            inline for (0..bpp) |c| out[@as(usize, dx) * bpp + c] = @intCast(fx.mean(acc[c], 8, false));
        }
    }

    // Vertical: the same footprint walk down each pixel column of the
    // scratch; the mean comes back from x256, rounded.
    const fy = Footprint.init(src.height, dst_h);
    var dy: u32 = 0;
    while (dy < dst_h) : (dy += 1) {
        const out = dst[@as(usize, dy) * row_len ..][0..row_len];
        var i: usize = 0;
        while (i < row_len) : (i += bpp) {
            var acc: Acc = @splat(0);
            var it = fy.cells(dy);
            while (it.next()) |cw| {
                const v = scratch[cw.i * row_len + i ..][0..bpp];
                inline for (0..bpp) |c| acc[c] += @as(u64, cw.w) * v[c];
            }
            inline for (0..bpp) |c| out[i + c] = @intCast(@min(255, fy.mean(acc[c], -8, true)));
        }
    }
}

/// The source cells under each destination cell along one axis, in 16.16
/// fixed point: destination cell d covers [d * step, (d + 1) * step).
const Footprint = struct {
    /// Source cells per destination cell, 16.16 (>= 1.0).
    step: u32,
    src_n: u32,
    /// 2^48 / step: a mean is a multiply and a shift, not a division per
    /// output value.
    recip: u64,

    const recip_shift = 48;

    fn init(src_n: u32, dst_n: u32) Footprint {
        const step: u32 = @intCast((@as(u64, src_n) << 16) / dst_n);
        return .{ .step = step, .src_n = src_n, .recip = (@as(u64, 1) << recip_shift) / step };
    }

    /// `acc` (a sum weighted by overlaps totalling one footprint) divided by
    /// the footprint, times 2^scale_log2; rounded to nearest when `round`,
    /// else truncated.
    fn mean(self: Footprint, acc: u64, comptime scale_log2: comptime_int, comptime round: bool) u64 {
        const shift = recip_shift - scale_log2;
        const prod = @as(u128, acc) * self.recip;
        const bias: u128 = if (round) @as(u128, 1) << (shift - 1) else 0;
        return @intCast((prod + bias) >> shift);
    }

    const Weighted = struct { i: u32, w: u32 };

    const Iter = struct {
        pos: u64,
        end: u64,
        src_n: u32,

        /// The next source cell and its overlap with the footprint, 16.16.
        fn next(self: *Iter) ?Weighted {
            if (self.pos >= self.end) return null;
            const i: u32 = @intCast(self.pos >> 16);
            if (i >= self.src_n) return null;
            const cell_end = (@as(u64, i) + 1) << 16;
            const stop = @min(cell_end, self.end);
            const w: u32 = @intCast(stop - self.pos);
            self.pos = stop;
            return .{ .i = i, .w = w };
        }
    };

    fn cells(self: Footprint, d: u32) Iter {
        const start = @as(u64, d) * self.step;
        return .{ .pos = start, .end = start + self.step, .src_n = self.src_n };
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn view(pixels: []const u8, w: u32, h: u32, bpp: u32) BitmapView {
    return .{ .pixels = pixels.ptr, .width = w, .height = h, .pitch = w * bpp, .bytes_per_pixel = bpp };
}

test "fitFor: ASCII and joining glyphs are never fitted" {
    for ([_]u32{ 'a', 0x2502, 0x2588, 0xE0B0, 0x1FB00, 0x23AF, 0x23BA, 0x1CC00, 0x0628, 0x0710, 0x1820 }) |s| {
        try testing.expectEqual(Fit.none, fitFor(.{ .scalar = s, .cols = 1, .next_is_blank = true }));
    }
    try testing.expectEqual(Fit.none, fitFor(.{ .scalar = 0x25A0, .cols = 0 }));
}

test "fitFor: a character is fitted into the cells Neovim gave it" {
    try testing.expectEqual(Fit.one, fitFor(.{ .scalar = 0x25A0, .cols = 1 })); // ■ ambiwidth=single
    try testing.expectEqual(Fit.one, fitFor(.{ .scalar = 0x2014, .cols = 1 }));
    try testing.expectEqual(Fit.one, fitFor(.{ .scalar = 0x25A0, .cols = 1, .next_is_blank = true }));
    try testing.expectEqual(Fit.two, fitFor(.{ .scalar = 0x25A0, .cols = 2 })); // ■ ambiwidth=double
    try testing.expectEqual(Fit.two, fitFor(.{ .scalar = 0x1F600, .cols = 3 }));
}

test "usesNextCell: exactly the characters whose fit the next cell changes" {
    for ([_]u32{ 'a', 0xE9, 0x25A0, 0x2502, 0x6F22, 0xE0B0, 0xF07B, 0xF0001, 0x1F600 }) |s| {
        for ([_]u32{ 0, 1, 2 }) |cols| {
            const changes = fitFor(.{ .scalar = s, .cols = cols, .next_is_blank = true }) !=
                fitFor(.{ .scalar = s, .cols = cols, .next_is_blank = false });
            try testing.expectEqual(changes, usesNextCell(s, cols));
        }
    }
}

test "fitFor: an italic one-cell character gets the slanted fit, a two-cell one does not" {
    try testing.expectEqual(Fit.one_slanted, fitFor(.{ .scalar = 0xE9, .cols = 1, .italic = true }));
    try testing.expectEqual(Fit.two, fitFor(.{ .scalar = 0x6F22, .cols = 2, .italic = true }));
}

test "fitFor: an icon takes the blank cell after it, and only then" {
    try testing.expectEqual(Fit.two, fitFor(.{ .scalar = 0xF07B, .cols = 1, .next_is_blank = true }));
    try testing.expectEqual(Fit.one, fitFor(.{ .scalar = 0xF07B, .cols = 1 }));
    try testing.expectEqual(Fit.one, fitFor(.{ .scalar = 0xF07B, .cols = 1, .italic = true }));
    try testing.expectEqual(Fit.two, fitFor(.{ .scalar = 0xF0001, .cols = 1, .next_is_blank = true }));
    try testing.expectEqual(Fit.two, fitFor(.{ .scalar = 0x100000, .cols = 2 }));
}

test "Fit: cols and slack" {
    try testing.expectEqual(@as(u32, 0), Fit.none.cols());
    try testing.expectEqual(@as(u32, 1), Fit.one.cols());
    try testing.expectEqual(@as(u32, 2), Fit.two.cols());
    try testing.expectEqual(@as(u32, 1), Fit.one_slanted.cols());
    try testing.expectEqual(@as(u32, 0), Fit.none.slackPx(16));
    try testing.expectEqual(@as(u32, 1), Fit.one.slackPx(8));
    try testing.expectEqual(@as(u32, 1), Fit.one.slackPx(16));
    try testing.expectEqual(@as(u32, 2), Fit.two.slackPx(32));
    try testing.expectEqual(@as(u32, 8), Fit.one_slanted.slackPx(16));
}

test "keyWithFit: unfitted keys are unchanged, the four fits never share a key or the invalid sentinel" {
    const slot_key: u64 = 0xFF_FFFF_FFFF; // every bit glyphCacheSlotKey can set
    try testing.expectEqual(slot_key, keyWithFit(slot_key, .none));
    try testing.expectEqual(@as(u32, 77), hashWithFit(77, .none));
    const fits = [_]Fit{ .none, .one, .two, .one_slanted };
    for (fits, 0..) |a, i| {
        try testing.expect(keyWithFit(slot_key, a) != std.math.maxInt(u64));
        for (fits[i + 1 ..]) |b| {
            try testing.expect(keyWithFit(slot_key, a) != keyWithFit(slot_key, b));
            try testing.expect(hashWithFit(7, a) != hashWithFit(7, b));
        }
    }
}

test "inkSpan ignores pixels at or below the threshold" {
    const px = [_]u8{ 0, 16, 17, 200, 3, 0 };
    try testing.expectEqual(InkSpan{ .lo = 2, .hi = 4 }, inkSpan(view(&px, 6, 1, 1), 16).?);
    try testing.expectEqual(InkSpan{ .lo = 1, .hi = 5 }, inkSpan(view(&px, 6, 1, 1), 0).?);
    try testing.expectEqual(@as(?InkSpan, null), inkSpan(view(&px, 6, 1, 1), 200));
}

test "inkSpan measures LCD pixels by their strongest channel" {
    const px = [_]u8{ 0, 0, 9, 0, 40, 0, 0, 0, 0 };
    try testing.expectEqual(InkSpan{ .lo = 1, .hi = 2 }, inkSpan(view(&px, 3, 1, 3), 16).?);
}

test "plan keeps a glyph that overhangs by no more than the slack" {
    try testing.expectEqual(Plan.keep, plan(0, 12, 16, .{ .lo = 0, .hi = 17 }, 16, 1, test_line));
    try testing.expectEqual(Plan.keep, plan(-1, 12, 16, .{ .lo = 0, .hi = 10 }, 16, 1, test_line));
    try testing.expectEqual(Plan{ .shift = 2 }, plan(-3, 12, 16, .{ .lo = 0, .hi = 10 }, 16, 1, test_line));
    try testing.expectEqual(Plan{ .shift = -2 }, plan(9, 12, 16, .{ .lo = 0, .hi = 10 }, 16, 1, test_line));
}

test "plan scales a glyph wider than its cells plus the slack to exactly the cells" {
    const p = plan(0, 12, 16, .{ .lo = 0, .hi = 19 }, 16, 1, test_line);
    try testing.expectEqual(@as(u32, 16), p.scale.dst_w);
    try testing.expectEqual(@as(i32, 0), p.scale.bearing_x);
}

test "plan leaves an italic glyph where it was drawn until it passes a cell and a half" {
    try testing.expectEqual(Plan.keep, plan(2, 12, 16, .{ .lo = 0, .hi = 20 }, 16, 8, test_line));
    try testing.expectEqual(@as(u32, 16), plan(0, 12, 16, .{ .lo = 0, .hi = 26 }, 16, 8, test_line).scale.dst_w);
}

test "plan saturates on bearings and metrics no font produces" {
    try testing.expectEqual(Plan{ .shift = std.math.maxInt(i32) }, plan(std.math.minInt(i32), 0, 1, .{ .lo = 0, .hi = 1 }, 10, 0, test_line));
    const nan_line: LineBox = .{ .ascent_px = std.math.nan(f32), .descent_px = 4 };
    try testing.expectEqual(@as(i32, 7), plan(0, 14, 16, .{ .lo = 0, .hi = 20 }, 10, 0, nan_line).scale.bearing_y);
    const huge_line: LineBox = .{ .ascent_px = 1e30, .descent_px = 0 };
    try testing.expectEqual(@as(i32, std.math.maxInt(i32)), plan(0, 14, 16, .{ .lo = 0, .hi = 20 }, 10, 0, huge_line).scale.bearing_y);
}

test "downscale averages unevenly covered pixels" {
    // 3 -> 2 columns: each destination pixel covers 1.5 source pixels.
    const px = [_]u8{ 0, 255, 0 };
    var dst: [2]u8 = undefined;
    var scratch: [2]u32 = undefined; // downscaleScratchLen(1, 2, 1): the exact minimum
    downscale(view(&px, 3, 1, 1), 0, 3, &dst, 2, 1, &scratch);
    try testing.expectEqual([2]u8{ 85, 85 }, dst);
}

test "inkSpan finds the inked columns and ignores blank padding" {
    // 6x2, ink in columns 1 and 4 (row 0) and 2 (row 1).
    const px = [_]u8{ 0, 9, 0, 0, 5, 0, 0, 0, 7, 0, 0, 0 };
    const s = inkSpan(view(&px, 6, 2, 1), 0).?;
    try testing.expectEqual(@as(u32, 1), s.lo);
    try testing.expectEqual(@as(u32, 5), s.hi);
    const blank = [_]u8{0} ** 8;
    try testing.expect(inkSpan(view(&blank, 4, 2, 1), 0) == null);
}

test "inkSpan counts any channel of a multi-channel pixel" {
    // 3x1 RGBA: only the green channel of the last pixel is set.
    const px = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0 };
    const s = inkSpan(view(&px, 3, 1, 4), 0).?;
    try testing.expectEqual(@as(u32, 2), s.lo);
    try testing.expectEqual(@as(u32, 3), s.hi);
}

test "inkSpan honours the pitch" {
    // width 2, pitch 4: the padding bytes past the row must not count.
    const px = [_]u8{ 0, 0, 255, 255, 0, 3, 255, 255 };
    const bm: BitmapView = .{ .pixels = &px, .width = 2, .height = 2, .pitch = 4, .bytes_per_pixel = 1 };
    const s = inkSpan(bm, 0).?;
    try testing.expectEqual(@as(u32, 1), s.lo);
    try testing.expectEqual(@as(u32, 2), s.hi);
}

test "a bottom-up bitmap reads its top row first" {
    // Stored bottom row first: the top row is [0, 4], the bottom [6, 0].
    const px = [_]u8{ 6, 0, 0, 4 };
    const bm: BitmapView = .{ .pixels = &px, .width = 2, .height = 2, .pitch = 2, .bytes_per_pixel = 1, .bottom_up = true };
    var out: [2]u8 = undefined;
    var scratch: [64]u32 = undefined;
    downscale(bm, 0, 2, &out, 1, 2, &scratch);
    try testing.expectEqualSlices(u8, &.{ 2, 3 }, &out);
}

/// 12px above the baseline, 4px below: the line's center is 4px up.
const test_line: LineBox = .{ .ascent_px = 12, .descent_px = 4 };

test "plan keeps ink that lies inside the cells" {
    try testing.expectEqual(Plan.keep, plan(1, 10, 12, .{ .lo = 1, .hi = 8 }, 10, 0, test_line));
}

test "plan shifts overhanging ink the least distance" {
    // Ink [3, 12) in a 10px cell overhangs 2px right.
    try testing.expectEqual(Plan{ .shift = -2 }, plan(0, 10, 12, .{ .lo = 3, .hi = 12 }, 10, 0, test_line));
    // Ink starting left of the pen moves right.
    try testing.expectEqual(Plan{ .shift = 3 }, plan(-4, 10, 12, .{ .lo = 1, .hi = 5 }, 10, 0, test_line));
}

test "plan scales a glyph about its line's center" {
    // 20px of ink into 10px: half size, 16 rows -> 8. The glyph spans
    // y 14..-2 (center 6, 2px above the line's center 4), as a CJK face
    // places it higher than the Latin line.
    const s = plan(0, 14, 16, .{ .lo = 0, .hi = 20 }, 10, 0, test_line).scale;
    try testing.expectEqual(@as(u32, 10), s.dst_w);
    try testing.expectEqual(@as(u32, 8), s.dst_h);
    try testing.expectEqual(@as(i32, 0), s.bearing_x);
    // Scaled about y = 4: top 4 + (14 - 4) / 2 = 9, so 9..1 (center 5).
    // The 2px offset from the line's center halves with the glyph; keeping
    // the glyph's own center would have left all of it.
    try testing.expectEqual(@as(i32, 9), s.bearing_y);
}

test "plan keeps a glyph centered on its line centered" {
    // Spans 12..-4, centered on the line's center 4: stays centered (8..0).
    const s = plan(0, 12, 16, .{ .lo = 0, .hi = 20 }, 10, 0, test_line).scale;
    try testing.expectEqual(@as(i32, 8), s.bearing_y);
    try testing.expectEqual(@as(u32, 8), s.dst_h);
}

test "plan keeps a glyph on the baseline proportionally above it" {
    // Spans 8..0, sitting on the baseline: bottom 4 + (0 - 4) / 2 = 2.
    const s = plan(0, 8, 8, .{ .lo = 0, .hi = 20 }, 10, 0, test_line).scale;
    try testing.expectEqual(@as(i32, 6), s.bearing_y);
    try testing.expectEqual(@as(u32, 4), s.dst_h);
}

test "plan's scaled result fills exactly the cells' width" {
    var w: u32 = 1;
    while (w < 40) : (w += 1) {
        const s = plan(-3, 5, 30, .{ .lo = 2, .hi = 2 + w + 1 }, w, 0, test_line).scale;
        try testing.expectEqual(w, s.dst_w);
        try testing.expect(s.dst_h >= 1 and s.dst_h <= 30);
    }
}

test "downscale averages area exactly at an integer factor" {
    // 4x2 -> 2x1: each output is the mean of a 2x2 block.
    const px = [_]u8{ 0, 100, 200, 200, 100, 200, 200, 200 };
    var out: [2]u8 = undefined;
    var scratch: [64]u32 = undefined;
    downscale(view(&px, 4, 2, 1), 0, 4, &out, 2, 1, &scratch);
    try testing.expectEqual(@as(u8, 100), out[0]);
    try testing.expectEqual(@as(u8, 200), out[1]);
}

test "downscale preserves total coverage at a fractional factor" {
    // A solid 3x3 block shrunk to 2x2 stays solid.
    const px = [_]u8{255} ** 9;
    var out: [4]u8 = undefined;
    var scratch: [64]u32 = undefined;
    downscale(view(&px, 3, 3, 1), 0, 3, &out, 2, 2, &scratch);
    for (out) |b| try testing.expectEqual(@as(u8, 255), b);
}

test "downscale reads only the requested columns and keeps channels apart" {
    // 3x1 RGBA; columns [1, 3) averaged into one pixel.
    const px = [_]u8{ 255, 255, 255, 255, 10, 20, 30, 40, 30, 40, 50, 60 };
    var out: [4]u8 = undefined;
    var scratch: [64]u32 = undefined;
    downscale(view(&px, 3, 1, 4), 1, 3, &out, 1, 1, &scratch);
    try testing.expectEqualSlices(u8, &.{ 20, 30, 40, 50 }, &out);
}
