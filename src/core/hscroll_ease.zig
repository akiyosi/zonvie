//! Pixel-smooth sideways scrolling of one window's text area.
//!
//! Neovim scrolls sideways by resending the rows, so the frontend learns of
//! it from the core (`Shift`, one per grid per flush) instead of from a row
//! shift. The rows that arrive are drawn `offset` away from where they
//! belong and a spring (scroll_ease.zig) brings them home. The strip the
//! offset opens at the trailing edge is filled from a frame the frontend
//! kept: the rows as they were before some earlier shift, drawn where that
//! content now sits. Only the text area moves; the gutter left of it and
//! the rows outside it (a winbar, a float's border) stay.
//!
//! `HEase` owns every decision: whether a shift animates, which outgoing
//! frame is worth keeping in which of its `slot_count` slots, and the two
//! clipped passes a frame is drawn in. A frontend keeps the slots' rows and
//! follows it. Std-only, so the tests run on every host.

const std = @import("std");
const scroll_ease = @import("scroll_ease.zig");

/// Frames a frontend keeps. Two, so that a stream of shifts in one
/// direction always has a frame covering the strip: the older one leaves
/// once it is a text area's width behind, and the younger has by then
/// fallen far enough behind to cover.
pub const slot_count = 2;

/// A window's text area in its grid, in cells.
pub const Region = extern struct {
    row: u32 = 0,
    rows: u32 = 0,
    col: u32 = 0,
    cols: u32 = 0,

    pub fn empty(self: Region) bool {
        return self.rows == 0 or self.cols == 0;
    }

    pub fn eql(a: Region, b: Region) bool {
        return a.row == b.row and a.rows == b.rows and a.col == b.col and a.cols == b.cols;
    }
};

/// What the flush being committed did to a grid's sideways view.
/// `cols_delta` > 0: 'leftcol' grew, the content moved left.
pub const Shift = extern struct {
    cols_delta: i32 = 0,
    region: Region = .{},
};

/// How one frame draws the region's rows. X is in pixels from the grid's
/// left edge; clips are half-open and partition the text area's width.
/// The committed rows are drawn translated by `new_dx_px` under the new
/// clip, then slot `old_slot`'s rows by `old_dx_px` under the old clip.
/// `old_slot` < 0: nothing kept covers the strip, and the old clip is left
/// to the background. At rest the new clip is the whole text area and the
/// old clip is empty.
pub const Passes = extern struct {
    new_dx_px: i32 = 0,
    new_clip_x0_px: i32 = 0,
    new_clip_x1_px: i32 = 0,
    old_slot: i32 = -1,
    old_dx_px: i32 = 0,
    old_clip_x0_px: i32 = 0,
    old_clip_x1_px: i32 = 0,
};

/// Layout must match `zonvie_hscroll_ease` (include/zonvie_frontend.h).
pub const HEase = extern struct {
    spring: scroll_ease.Spring = .{},
    cell_w_px: i32 = 0,
    region: Region = .{},
    /// Per slot, how many columns the view has moved since the slot's frame
    /// was the committed one; 0 marks the slot free. Invariant: a nonzero
    /// lead is at most `region.cols` in magnitude, past which the frame
    /// shares no column with the view.
    lead_cols: [slot_count]i32 = @splat(0),

    pub fn moving(self: *const HEase) bool {
        return self.spring.moving();
    }

    /// Forget the offset and every kept frame: the rows no longer are the
    /// kept frames moved sideways (a vertical scroll, a resize, a clear).
    pub fn reset(self: *HEase) void {
        self.* = .{};
    }

    /// Advance to `now_ns`. At rest the kept frames are released.
    pub fn tick(self: *HEase, now_ns: i64) void {
        self.spring.tick(now_ns);
        if (!self.spring.moving()) self.lead_cols = @splat(0);
    }

    /// Take the shift of the flush being committed. Returns the slot the
    /// outgoing rows of the region must be kept in, replacing what it held,
    /// or -1 to keep nothing. Call before the new rows replace the old.
    /// `live_hor` is 'mousescroll' hor, the columns one wheel event is
    /// worth: it caps what animates, as 'ver' does for rows.
    pub fn seed(
        self: *HEase,
        now_ns: i64,
        shift: Shift,
        cell_w_px: i32,
        live_hor: i32,
        mode: scroll_ease.LargeJumpBehavior,
    ) i32 {
        if (cell_w_px <= 0 or shift.region.empty()) {
            self.reset();
            return -1;
        }
        // An offset built against another text area means nothing here.
        if (self.cell_w_px != cell_w_px or !self.region.eql(shift.region)) {
            self.* = .{ .cell_w_px = cell_w_px, .region = shift.region };
        }
        const took = self.spring.seed(now_ns, shift.cols_delta, cell_w_px, live_hor, mode);
        const cols: u64 = self.region.cols;
        for (&self.lead_cols) |*lead| {
            if (lead.* == 0) continue;
            const next = @as(i64, lead.*) + shift.cols_delta;
            lead.* = if (@abs(next) > cols) 0 else @intCast(next);
        }
        if (!took) {
            if (!self.spring.moving()) self.lead_cols = @splat(0);
            return -1;
        }
        // The outgoing frame is `cols_delta` behind. A slot of it can only
        // cover if it shares columns with the view.
        if (@abs(@as(i64, shift.cols_delta)) > cols) return -1;
        const offset_px = roundPx(self.spring.offset_px);
        if (offset_px == 0) return -1;
        const main = self.coveringSlot(offset_px) orelse {
            const slot = self.freeSlot() orelse 0;
            self.lead_cols = @splat(0);
            self.lead_cols[slot] = shift.cols_delta;
            return @intCast(slot);
        };
        // The main frame is on its way out: start its successor.
        if (2 * @abs(@as(i64, self.lead_cols[main])) < cols) return -1;
        const other = 1 - main;
        const main_lead = self.lead_cols[main];
        const other_lead = self.lead_cols[other];
        if (other_lead != 0 and (other_lead < 0) == (main_lead < 0)) return -1;
        self.lead_cols[other] = shift.cols_delta;
        return @intCast(other);
    }

    /// The passes of a frame drawn now (after `tick`).
    pub fn passes(self: *const HEase) Passes {
        const x0: i32 = @intCast(@as(i64, self.region.col) * self.cell_w_px);
        const x1: i32 = @intCast(@as(i64, self.region.col + self.region.cols) * self.cell_w_px);
        const off = roundPx(self.spring.offset_px);
        if (off == 0) return .{ .new_clip_x0_px = x0, .new_clip_x1_px = x1, .old_clip_x0_px = x1, .old_clip_x1_px = x1 };
        var p: Passes = .{ .new_dx_px = off };
        if (off > 0) {
            const edge = @min(x0 +| off, x1);
            p.old_clip_x0_px = x0;
            p.old_clip_x1_px = edge;
            p.new_clip_x0_px = edge;
            p.new_clip_x1_px = x1;
        } else {
            const edge = @max(x1 +| off, x0);
            p.new_clip_x0_px = x0;
            p.new_clip_x1_px = edge;
            p.old_clip_x0_px = edge;
            p.old_clip_x1_px = x1;
        }
        if (self.coveringSlot(off)) |slot| {
            p.old_slot = @intCast(slot);
            p.old_dx_px = off -| self.lead_cols[slot] *| self.cell_w_px;
        }
        return p;
    }

    /// The slot to fill the strip an offset of `offset_px` opens: one whose
    /// frame lies on the strip's side. The nearest that reaches across the
    /// strip, else the farthest, which covers what it can.
    fn coveringSlot(self: *const HEase, offset_px: i32) ?usize {
        if (offset_px == 0) return null;
        var best: ?usize = null;
        var best_covers = false;
        for (self.lead_cols, 0..) |lead, i| {
            if (lead == 0 or (lead < 0) != (offset_px < 0)) continue;
            const reach_px: u64 = @as(u64, @abs(lead)) * @abs(self.cell_w_px);
            const covers = reach_px >= @abs(offset_px);
            const b = best orelse {
                best = i;
                best_covers = covers;
                continue;
            };
            const nearer = @abs(lead) < @abs(self.lead_cols[b]);
            if ((covers and !best_covers) or (covers == best_covers and nearer == covers)) {
                best = i;
                best_covers = covers;
            }
        }
        return best;
    }

    fn freeSlot(self: *const HEase) ?usize {
        for (self.lead_cols, 0..) |lead, i| if (lead == 0) return i;
        return null;
    }
};

fn roundPx(v: f64) i32 {
    return @intFromFloat(std.math.clamp(@round(v), -1e9, 1e9));
}

const testing = std.testing;
const region: Region = .{ .row = 1, .rows = 20, .col = 4, .cols = 40 };

fn shiftBy(cols_delta: i32) Shift {
    return .{ .cols_delta = cols_delta, .region = region };
}

test "a shift left starts the rows a shift to the right and keeps the outgoing frame" {
    var e: HEase = .{};
    try testing.expectEqual(@as(i32, 0), e.seed(1, shiftBy(3), 10, 6, .snap));
    const p = e.passes();
    // Text area x: [40, 440). The new rows start 30 px right of home.
    try testing.expectEqual(@as(i32, 30), p.new_dx_px);
    try testing.expectEqual(@as(i32, 70), p.new_clip_x0_px);
    try testing.expectEqual(@as(i32, 440), p.new_clip_x1_px);
    // The kept frame, 3 columns behind, sits exactly where it was drawn.
    try testing.expectEqual(@as(i32, 0), p.old_slot);
    try testing.expectEqual(@as(i32, 0), p.old_dx_px);
    try testing.expectEqual(@as(i32, 40), p.old_clip_x0_px);
    try testing.expectEqual(@as(i32, 70), p.old_clip_x1_px);
}

test "a shift right opens the strip at the right edge" {
    var e: HEase = .{};
    try testing.expectEqual(@as(i32, 0), e.seed(1, shiftBy(-2), 10, 6, .snap));
    const p = e.passes();
    try testing.expectEqual(@as(i32, -20), p.new_dx_px);
    try testing.expectEqual(@as(i32, 40), p.new_clip_x0_px);
    try testing.expectEqual(@as(i32, 420), p.new_clip_x1_px);
    try testing.expectEqual(@as(i32, 0), p.old_dx_px);
    try testing.expectEqual(@as(i32, 420), p.old_clip_x0_px);
    try testing.expectEqual(@as(i32, 440), p.old_clip_x1_px);
}

test "at rest the whole text area is the new clip and nothing is kept" {
    var e: HEase = .{};
    _ = e.seed(1, shiftBy(1), 10, 6, .snap);
    var now: i64 = 1;
    var frames: usize = 0;
    while (e.moving()) : (frames += 1) {
        now += std.time.ns_per_s / 60;
        e.tick(now);
        const p = e.passes();
        // The clips always partition the text area.
        try testing.expectEqual(@as(i32, 40), @min(p.new_clip_x0_px, p.old_clip_x0_px));
        try testing.expectEqual(@as(i32, 440), @max(p.new_clip_x1_px, p.old_clip_x1_px));
        try testing.expect(frames < 120);
    }
    const p = e.passes();
    try testing.expectEqual(@as(i32, 0), p.new_dx_px);
    try testing.expectEqual(@as(i32, 40), p.new_clip_x0_px);
    try testing.expectEqual(@as(i32, 440), p.new_clip_x1_px);
    try testing.expectEqual(@as(i32, -1), p.old_slot);
    try testing.expectEqual(p.old_clip_x0_px, p.old_clip_x1_px);
    try testing.expectEqual([2]i32{ 0, 0 }, e.lead_cols);
}

test "a second shift the same way keeps the first frame, which still covers" {
    var e: HEase = .{};
    try testing.expectEqual(@as(i32, 0), e.seed(1, shiftBy(2), 10, 6, .snap));
    try testing.expectEqual(@as(i32, -1), e.seed(1, shiftBy(2), 10, 6, .snap));
    const p = e.passes();
    try testing.expectEqual(@as(i32, 40), p.new_dx_px);
    try testing.expectEqual(@as(i32, 0), p.old_slot);
    try testing.expectEqual(@as(i32, 0), p.old_dx_px);
}

test "a reversal past the kept frame draws that frame on the other side" {
    var e: HEase = .{};
    _ = e.seed(1, shiftBy(2), 10, 6, .snap);
    // Back by 5: the view is 3 columns left of the kept frame, the strip on
    // the right, and the kept frame still sits where it was drawn.
    try testing.expectEqual(@as(i32, -1), e.seed(1, shiftBy(-5), 10, 6, .snap));
    const p = e.passes();
    try testing.expectEqual(@as(i32, -30), p.new_dx_px);
    try testing.expectEqual(@as(i32, 0), p.old_slot);
    try testing.expectEqual(@as(i32, 0), p.old_dx_px);
}

test "a reversal back to the kept frame takes the outgoing one instead" {
    var e: HEase = .{};
    _ = e.seed(1, shiftBy(2), 10, 6, .snap);
    e.tick(1 + std.time.ns_per_s / 10);
    const before = e.passes().new_dx_px;
    try testing.expect(before > 0 and before < 20);
    try testing.expectEqual(@as(i32, 0), e.seed(1 + std.time.ns_per_s / 10, shiftBy(-2), 10, 6, .snap));
    const p = e.passes();
    try testing.expectEqual(before - 20, p.new_dx_px);
    try testing.expectEqual(@as(i32, 0), p.old_slot);
    try testing.expectEqual(before, p.old_dx_px);
    try testing.expectEqual([2]i32{ -2, 0 }, e.lead_cols);
}

test "a stream one way always has a frame across the strip" {
    var e: HEase = .{};
    var now: i64 = 1;
    var i: usize = 0;
    while (i < 200) : (i += 1) {
        _ = e.seed(now, shiftBy(6), 10, 6, .snap);
        const p = e.passes();
        try testing.expect(p.old_slot >= 0);
        const lead = e.lead_cols[@intCast(p.old_slot)];
        try testing.expect(lead > 0 and lead <= 40);
        try testing.expect(lead * 10 >= p.new_dx_px);
        now += std.time.ns_per_s / 30;
        e.tick(now);
    }
}

test "a jump past one wheel event snaps and releases what was kept" {
    var e: HEase = .{};
    try testing.expectEqual(@as(i32, -1), e.seed(1, shiftBy(7), 10, 6, .snap));
    try testing.expect(!e.moving());
    try testing.expectEqual(@as(i32, 0), e.passes().new_dx_px);
}

test "a partial jump wider than the text area animates its cap over the background" {
    var e: HEase = .{};
    try testing.expectEqual(@as(i32, -1), e.seed(1, shiftBy(100), 10, 6, .partial));
    const p = e.passes();
    try testing.expectEqual(@as(i32, 60), p.new_dx_px);
    try testing.expectEqual(@as(i32, -1), p.old_slot);
}

test "another text area voids the ease" {
    var e: HEase = .{};
    _ = e.seed(1, shiftBy(2), 10, 6, .snap);
    var other = shiftBy(1);
    other.region.col = 6;
    try testing.expectEqual(@as(i32, 0), e.seed(1, other, 10, 6, .snap));
    try testing.expectEqual(@as(i32, 10), e.passes().new_dx_px);
    try testing.expectEqual(@as(i32, -1), e.seed(1, .{ .cols_delta = 1 }, 10, 6, .snap));
    try testing.expect(!e.moving());
}
