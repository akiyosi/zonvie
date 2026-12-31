//! One grid's smooth sideways scroll (core hscroll_ease.zig) and the frames
//! it keeps: the text area's rows as they were before a shift, drawn in the
//! strip the offset opens. Lives with the grid's committed rows, so it is
//! touched only under App.mu.

const std = @import("std");
const core = @import("zonvie_core");
const hscroll_ease = core.hscroll_ease;
const Vertex = core.Vertex;
const ScrollInput = @import("grid_ease.zig").ScrollInput;

const Verts = std.ArrayListUnmanaged(Vertex);

/// The rows of a text area, first to last, each still positioned at its
/// grid row. `rows[len..]` are spare buffers.
pub const Frame = struct {
    rows: std.ArrayListUnmanaged(Verts) = .empty,
    len: usize = 0,

    fn deinit(self: *Frame, alloc: std.mem.Allocator) void {
        for (self.rows.items) |*r| r.deinit(alloc);
        self.rows.deinit(alloc);
    }

    pub fn kept(self: *const Frame) []const Verts {
        return self.rows.items[0..self.len];
    }
};

pub const GridHEase = struct {
    ease: hscroll_ease.HEase = .{},
    frames: [hscroll_ease.slot_count]Frame = @splat(.{}),
    /// Set by `plan`: this frame draws the text area as `passes` says. The
    /// frame that brings the ease to rest is one too, so the last picture
    /// drawn is at rest.
    easing: bool = false,
    passes: hscroll_ease.Passes = .{},

    pub fn deinit(self: *GridHEase, alloc: std.mem.Allocator) void {
        for (&self.frames) |*f| f.deinit(alloc);
    }

    /// The spring animates: frames must keep coming.
    pub fn moving(self: *const GridHEase) bool {
        return self.ease.moving();
    }

    /// The next frame draws this grid's rows where no commit put them, so
    /// no damage names what changes: it is drawn whole. Also true for the
    /// frame after an eased one, which draws the rows back at rest.
    pub fn movesRows(self: *const GridHEase) bool {
        return self.ease.moving() or self.easing;
    }

    /// The text area this frame draws eased, or null when it draws the grid
    /// as committed.
    pub fn region(self: *const GridHEase) ?hscroll_ease.Region {
        return if (self.easing and !self.ease.region.empty()) self.ease.region else null;
    }

    /// The rows are no longer the kept frames moved sideways. The frames'
    /// buffers stay for the next capture.
    pub fn reset(self: *GridHEase) void {
        self.ease.reset();
        for (&self.frames) |*f| f.len = 0;
    }

    /// A commit carries `shift`: seed the ease and keep what it asks for of
    /// the outgoing `rows` (the grid's committed rows, before the commit's
    /// rows replace them). `replaced` has a bit per row the commit replaces;
    /// such a row's buffer is taken and the row left with a spare one, the
    /// others are copied. Out of memory lands the scroll at once.
    pub fn seedAndKeep(
        self: *GridHEase,
        alloc: std.mem.Allocator,
        rows: anytype,
        replaced: *const std.DynamicBitSetUnmanaged,
        shift: hscroll_ease.Shift,
        in: ScrollInput,
    ) void {
        const row_end = @as(usize, shift.region.row) + shift.region.rows;
        if (!in.animation or in.col_w_px == 0 or row_end > rows.len) return self.reset();
        const slot = self.ease.seed(in.now_ns, shift, @intCast(in.col_w_px), in.mousescroll_hor, in.large_jump);
        if (!self.ease.moving()) for (&self.frames) |*f| {
            f.len = 0;
        };
        if (slot < 0) return;
        self.keep(alloc, &self.frames[@intCast(slot)], rows, shift.region.row, row_end, replaced) catch self.reset();
    }

    fn keep(
        _: *GridHEase,
        alloc: std.mem.Allocator,
        frame: *Frame,
        rows: anytype,
        row_start: usize,
        row_end: usize,
        replaced: *const std.DynamicBitSetUnmanaged,
    ) !void {
        const n = row_end - row_start;
        frame.len = 0;
        while (frame.rows.items.len < n) try frame.rows.append(alloc, .empty);
        for (frame.rows.items[0..n], row_start..) |*dst, i| {
            const src = &rows[i].verts;
            if (i < replaced.bit_length and replaced.isSet(i)) {
                std.mem.swap(Verts, dst, src);
            } else {
                dst.clearRetainingCapacity();
                try dst.appendSlice(alloc, src.items);
            }
        }
        frame.len = n;
    }

    /// Advance the ease for a frame drawn at `now_ns` and settle how it
    /// draws the text area. `row_limit` is the grid's committed row count.
    pub fn plan(self: *GridHEase, now_ns: i64, col_w_px: u32, row_limit: usize) void {
        const was_moving = self.ease.moving();
        self.ease.tick(now_ns);
        const r = self.ease.region;
        if (self.ease.cell_w_px != 0 and (self.ease.cell_w_px != @as(i32, @intCast(col_w_px)) or @as(usize, r.row) + r.rows > row_limit)) self.reset();
        if (!self.ease.moving()) for (&self.frames) |*f| {
            f.len = 0;
        };
        self.easing = was_moving or self.ease.moving();
        self.passes = self.ease.passes();
    }

    /// The kept rows `passes` draws in the old clip; empty when none cover it.
    pub fn oldRows(self: *const GridHEase) []const Verts {
        if (self.passes.old_slot < 0) return &.{};
        return self.frames[@intCast(self.passes.old_slot)].kept();
    }
};

const testing = std.testing;

const TestRow = struct { verts: Verts = .empty };

fn vtx(x: f32) Vertex {
    return .{ .position = .{ x, 0 }, .texCoord = .{ -1, -1 }, .color = .{ 1, 1, 1, 1 }, .grid_id = 2, .deco_flags = 0, .deco_phase = 0 };
}

const input: ScrollInput = .{ .now_ns = 1, .row_h_px = 20, .col_w_px = 10, .mousescroll_ver = 3, .mousescroll_hor = 6, .large_jump = .snap };
const area: hscroll_ease.Region = .{ .row = 1, .rows = 2, .col = 2, .cols = 30 };

test "a seeded shift takes a replaced row's buffer and copies one the commit leaves" {
    var e: GridHEase = .{};
    defer e.deinit(testing.allocator);
    var rows: [3]TestRow = .{ .{}, .{}, .{} };
    defer for (&rows) |*r| r.verts.deinit(testing.allocator);
    try rows[1].verts.append(testing.allocator, vtx(11));
    try rows[2].verts.append(testing.allocator, vtx(22));
    var replaced = try std.DynamicBitSetUnmanaged.initEmpty(testing.allocator, 3);
    defer replaced.deinit(testing.allocator);
    replaced.set(1);
    e.seedAndKeep(testing.allocator, &rows, &replaced, .{ .cols_delta = 2, .region = area }, input);
    try testing.expect(e.moving());
    try testing.expect(e.movesRows());
    const kept = e.frames[0].kept();
    try testing.expectEqual(@as(usize, 2), kept.len);
    try testing.expectEqual(@as(f32, 11), kept[0].items[0].position[0]);
    try testing.expectEqual(@as(f32, 22), kept[1].items[0].position[0]);
    // Row 1 gave its buffer away; row 2 still has its own.
    try testing.expectEqual(@as(usize, 0), rows[1].verts.items.len);
    try testing.expectEqual(@as(usize, 1), rows[2].verts.items.len);
}

test "plan eases until rest, drawing the resting frame once" {
    var e: GridHEase = .{};
    defer e.deinit(testing.allocator);
    var rows: [3]TestRow = .{ .{}, .{}, .{} };
    var replaced: std.DynamicBitSetUnmanaged = .{};
    e.seedAndKeep(testing.allocator, &rows, &replaced, .{ .cols_delta = 2, .region = area }, input);
    var now: i64 = 1;
    var frames: usize = 0;
    while (true) : (frames += 1) {
        e.plan(now, 10, 3);
        if (!e.moving()) break;
        try testing.expect(e.region() != null);
        try testing.expect(e.passes.new_dx_px >= 0);
        now += std.time.ns_per_s / 60;
        try testing.expect(frames < 120);
    }
    try testing.expect(e.region() != null);
    try testing.expectEqual(@as(i32, 0), e.passes.new_dx_px);
    try testing.expectEqual(@as(usize, 0), e.oldRows().len);
    e.plan(now + 1, 10, 3);
    try testing.expect(!e.movesRows());
    try testing.expectEqual(@as(?hscroll_ease.Region, null), e.region());
}

test "with the animation off, or a text area the rows do not hold, nothing eases" {
    var e: GridHEase = .{};
    defer e.deinit(testing.allocator);
    var rows: [3]TestRow = .{ .{}, .{}, .{} };
    var replaced: std.DynamicBitSetUnmanaged = .{};
    var off = input;
    off.animation = false;
    e.seedAndKeep(testing.allocator, &rows, &replaced, .{ .cols_delta = 2, .region = area }, off);
    try testing.expect(!e.movesRows());
    var tall = area;
    tall.rows = 3;
    e.seedAndKeep(testing.allocator, &rows, &replaced, .{ .cols_delta = 2, .region = tall }, input);
    try testing.expect(!e.movesRows());
}

test "another cell width voids the ease" {
    var e: GridHEase = .{};
    defer e.deinit(testing.allocator);
    var rows: [3]TestRow = .{ .{}, .{}, .{} };
    var replaced: std.DynamicBitSetUnmanaged = .{};
    e.seedAndKeep(testing.allocator, &rows, &replaced, .{ .cols_delta = 2, .region = area }, input);
    e.plan(2, 12, 3);
    try testing.expect(!e.moving());
    try testing.expectEqual(@as(i32, 0), e.passes.new_dx_px);
}
