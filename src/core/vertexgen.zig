const std = @import("std");

/// Persistent buffers for HarfBuzz shaping output.
/// Reuse across calls to avoid per-call heap allocations on the hot path.
pub const ShapingBuffers = struct {
    glyph_ids: std.ArrayListUnmanaged(u32) = .empty,
    clusters: std.ArrayListUnmanaged(u32) = .empty,
    x_adv: std.ArrayListUnmanaged(i32) = .empty,
    y_adv: std.ArrayListUnmanaged(i32) = .empty,
    x_off: std.ArrayListUnmanaged(i32) = .empty,
    y_off: std.ArrayListUnmanaged(i32) = .empty,

    /// Pre-size buffers once per flush, before any setLen() call. setLen()
    /// allocates nothing for a run of at most `max_glyph_count` glyphs.
    pub fn preSizeForFlush(self: *ShapingBuffers, alloc: std.mem.Allocator, max_glyph_count: usize) !void {
        try self.ensureCapacity(alloc, max_glyph_count);
    }

    /// Ensure all buffers have at least `cap` capacity.
    /// Setup-phase only; do not call from hot-path flush loop.
    pub fn ensureCapacity(self: *ShapingBuffers, alloc: std.mem.Allocator, cap: usize) !void {
        try self.glyph_ids.ensureTotalCapacity(alloc, cap);
        try self.clusters.ensureTotalCapacity(alloc, cap);
        try self.x_adv.ensureTotalCapacity(alloc, cap);
        try self.y_adv.ensureTotalCapacity(alloc, cap);
        try self.x_off.ensureTotalCapacity(alloc, cap);
        try self.y_off.ensureTotalCapacity(alloc, cap);
    }

    /// Check if all buffers have at least `cap` capacity (for assertions).
    pub fn hasCapacity(self: *const ShapingBuffers, cap: usize) bool {
        return self.glyph_ids.capacity >= cap and
               self.clusters.capacity >= cap and
               self.x_adv.capacity >= cap and
               self.y_adv.capacity >= cap and
               self.x_off.capacity >= cap and
               self.y_off.capacity >= cap;
    }

    /// Set the logical length of all buffers. Allocates when `n` exceeds the
    /// pre-sized capacity: a run's glyph count is bounded neither by the
    /// pre-size (a row may hold MAX_GRID_COLS cells plus overflow scalars) nor
    /// by its scalar count (the shaper may return more glyphs).
    pub fn setLen(self: *ShapingBuffers, alloc: std.mem.Allocator, n: usize) !void {
        // Fast-path: capacity is sufficient, no allocation needed.
        if (self.hasCapacity(n)) {
            self.glyph_ids.items.len = n;
            self.clusters.items.len = n;
            self.x_adv.items.len = n;
            self.y_adv.items.len = n;
            self.x_off.items.len = n;
            self.y_off.items.len = n;
            return;
        }

        try self.ensureCapacity(alloc, n);
        self.glyph_ids.items.len = n;
        self.clusters.items.len = n;
        self.x_adv.items.len = n;
        self.y_adv.items.len = n;
        self.x_off.items.len = n;
        self.y_off.items.len = n;
    }

    /// Free all backing memory.
    pub fn deinit(self: *ShapingBuffers, alloc: std.mem.Allocator) void {
        self.glyph_ids.deinit(alloc);
        self.clusters.deinit(alloc);
        self.x_adv.deinit(alloc);
        self.y_adv.deinit(alloc);
        self.x_off.deinit(alloc);
        self.y_off.deinit(alloc);
    }
};

test "setLen allocates nothing up to the pre-sized capacity and fails past it" {
    var bufs = ShapingBuffers{};
    defer bufs.deinit(std.testing.allocator);
    try bufs.preSizeForFlush(std.testing.allocator, 64);
    const cap = @min(bufs.glyph_ids.capacity, @min(bufs.clusters.capacity, @min(bufs.x_adv.capacity, @min(bufs.y_adv.capacity, @min(bufs.x_off.capacity, bufs.y_off.capacity)))));
    try std.testing.expect(cap >= 64);

    // Every allocation request fails, so a setLen that succeeds made none.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var n: usize = 0;
    while (n <= cap) : (n += 1) {
        try bufs.setLen(failing.allocator(), n);
        try std.testing.expectEqual(n, bufs.glyph_ids.items.len);
    }
    try std.testing.expectError(error.OutOfMemory, bufs.setLen(failing.allocator(), cap + 1));
}

pub fn fixed26_6ToPx(v: i32) f32 {
    return @as(f32, @floatFromInt(v)) / 64.0;
}

/// A glyph quad's vertical extent and the texture v range it samples.
pub const GlyphSpanY = struct { y0: f32, y1: f32, v0: f32, v1: f32 };

/// Trim a box-drawing glyph (U+2500–257F) to its cell rows [top, bottom),
/// cutting the texture v range in proportion; any other glyph is returned
/// unchanged. These glyphs are drawn to join the next row's, and a font's
/// outline often overshoots the cell (Menlo's │ at 13pt: 1px above, 2px
/// below). A row redrawn under its own scissor loses that ink while a full
/// redraw kept it, so the join blended twice depending on which path drew
/// last; trimming the quad makes every path draw the same pixels.
/// Precondition: top <= bottom (a cell's own rows).
pub fn trimBoxDrawingSpanY(scalar: u32, span: GlyphSpanY, top: f32, bottom: f32) GlyphSpanY {
    std.debug.assert(top <= bottom);
    if (scalar < 0x2500 or scalar > 0x257F) return span;
    const height = span.y1 - span.y0;
    if (height <= 0) return span;
    const y0 = std.math.clamp(span.y0, top, bottom);
    const y1 = std.math.clamp(span.y1, top, bottom);
    const v_per_px = (span.v1 - span.v0) / height;
    return .{
        .y0 = y0,
        .y1 = y1,
        .v0 = span.v0 + (y0 - span.y0) * v_per_px,
        .v1 = span.v0 + (y1 - span.y0) * v_per_px,
    };
}

/// A glyph quad's horizontal extent and the texture u range it samples.
pub const GlyphSpanX = struct { x0: f32, x1: f32, u0: f32, u1: f32 };

/// `span` cut off at `x_max`, its texture u range cut in proportion;
/// unchanged when it ends at or before `x_max`. A span that starts past
/// `x_max` comes back empty (x0 == x1).
pub fn clipSpanX(span: GlyphSpanX, x_max: f32) GlyphSpanX {
    const width = span.x1 - span.x0;
    if (width <= 0 or span.x1 <= x_max) return span;
    const x1 = @max(span.x0, x_max);
    return .{
        .x0 = span.x0,
        .x1 = x1,
        .u0 = span.u0,
        .u1 = span.u0 + (x1 - span.x0) * (span.u1 - span.u0) / width,
    };
}

test "clipSpanX cuts the quad and its texture span in proportion" {
    const s = clipSpanX(.{ .x0 = 0, .x1 = 15, .u0 = 0, .u1 = 0.3 }, 10);
    try std.testing.expectEqual(@as(f32, 10), s.x1);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), s.u1, 1e-6);
    const kept = clipSpanX(.{ .x0 = 0, .x1 = 8, .u0 = 0, .u1 = 0.3 }, 10);
    try std.testing.expectEqual(@as(f32, 8), kept.x1);
    try std.testing.expectEqual(@as(f32, 0.3), kept.u1);
    const past = clipSpanX(.{ .x0 = 12, .x1 = 15, .u0 = 0, .u1 = 0.3 }, 10);
    try std.testing.expectEqual(past.x0, past.x1);
}

test "trimBoxDrawingSpanY trims box drawing only, in proportion" {
    const span = GlyphSpanY{ .y0 = 9, .y1 = 22, .v0 = 0, .v1 = 1.3 };
    const trimmed = trimBoxDrawingSpanY(0x2502, span, 10, 20);
    try std.testing.expectApproxEqAbs(@as(f32, 10), trimmed.y0, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 20), trimmed.y1, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), trimmed.v0, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.1), trimmed.v1, 0.0001);

    // Both ends of the block, and just outside it.
    try std.testing.expectApproxEqAbs(@as(f32, 10), trimBoxDrawingSpanY(0x2500, span, 10, 20).y0, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 20), trimBoxDrawingSpanY(0x257F, span, 10, 20).y1, 0.0001);
    try std.testing.expectEqual(span, trimBoxDrawingSpanY(0x24FF, span, 10, 20));
    try std.testing.expectEqual(span, trimBoxDrawingSpanY(0x2580, span, 10, 20));

    // A glyph already inside its cell is untouched.
    const inside = GlyphSpanY{ .y0 = 12, .y1 = 18, .v0 = 0.2, .v1 = 0.8 };
    try std.testing.expectEqual(inside, trimBoxDrawingSpanY(0x2502, inside, 10, 20));
}
