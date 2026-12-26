//! When presentation pacing (draw once the frame before is shown) gives way
//! to the frame callback, and when it is tried again.
//!
//! Presentation pacing is the faster of the two while the compositor keeps
//! to its vblanks, and the slower when it does not: a frame drawn only after
//! the one before is shown then misses the next vblank too. So it is used
//! while frames keep landing one period apart, and left for the frame
//! callback when they keep missing.
//!
//! Only intervals between frames drawn back to back count: a gap with
//! nothing to draw, or the first frame after one, says nothing about the
//! pacing. No clock or I/O here; main.zig feeds it.

const std = @import("std");

pub const Mode = enum { presented, callback };

/// What paces the main window: the frame callback, presentation pacing
/// always (measurement only), or presentation pacing with the fallback.
pub const Choice = enum { callback, presented, adaptive };

/// ZONVIE_PRESENT_PACING (`env`), for measurement, comes before the
/// config's [performance] frame_pacing; a value it does not know is
/// ignored, as the config ignores one. "presented" exists only here.
pub fn choose(env: ?[]const u8, config_adaptive: bool) Choice {
    if (env) |v| {
        if (std.mem.eql(u8, v, "callback")) return .callback;
        if (std.mem.eql(u8, v, "presented")) return .presented;
        if (std.mem.eql(u8, v, "adaptive")) return .adaptive;
    }
    return if (config_adaptive) .adaptive else .callback;
}

/// A counted interval longer than this many refresh periods, in halves, is
/// a miss: 1.5 periods, between the one period of a frame that made its
/// vblank and the two of one that missed it.
const miss_halves = 3;
/// The last `window_frames` counted intervals; `fall_back_misses` misses
/// among them give up. Each interval is one trial of whether a frame made
/// its vblank, so this is a sample size and counts frames, at any refresh:
/// good pacing misses close to none, bad over half, and 8 of 16 is far
/// from both. It takes 16 periods, a quarter second at 60 Hz and less at
/// higher rates, where a miss costs less too.
const window_frames = 16;
const fall_back_misses = 8;
/// A retry succeeds after this long without giving up, and no fewer than
/// a window of counted frames. The point is to outlast a state that is
/// good for a moment and then bad again, which is a matter of time, not of
/// frames: at 240 Hz sixty frames would be a quarter second.
const success_ns: u64 = std.time.ns_per_s;
/// The wait before a retry doubles with each failed one, up to the cap, and
/// a success takes one doubling back: alternating good and bad states retry
/// less and less often.
const first_backoff_ns: u64 = 2 * std.time.ns_per_s;
/// Answers this many times running not come by the watchdog (100 ms, six
/// periods at 60 Hz) give up before the window fills: at 100 ms a frame the
/// window would take 1.6 s. One overdue answer can be a single stall of the
/// host; three running, over 300 ms, are not.
const overdue_fall_back = 3;
const max_backoff_ns: u64 = 64 * std.time.ns_per_s;

pub const Governor = struct {
    mode: Mode = .presented,
    /// Bit i: the i-th latest counted interval missed.
    misses: u16 = 0,
    counted: u8 = 0,
    /// A retry is under way since `retry_started_ns`, `good_frames`
    /// counted into it.
    retrying: bool = false,
    good_frames: u32 = 0,
    retry_started_ns: u64 = 0,
    /// Doublings of the backoff owed to failed retries.
    failures: u6 = 0,
    retry_at_ns: u64 = 0,
    /// Answers not come by the watchdog, running.
    overdue_run: u8 = 0,
    /// Switches either way, for the trace.
    switches: u32 = 0,

    /// A frame drawn right after the one before was shown, shown
    /// `interval_ns` after it, on a display whose refresh period is
    /// `period_ns` now (refresh.periodNs). Returns the new mode on a switch.
    pub fn frame(self: *Governor, now_ns: u64, interval_ns: u64, period_ns: u64) ?Mode {
        if (self.mode != .presented or period_ns == 0) return null;
        self.overdue_run = 0;
        const miss = interval_ns * 2 > period_ns * miss_halves;
        if (self.count(miss)) return self.fallBack(now_ns);
        if (self.retrying) {
            self.good_frames += 1;
            if (self.good_frames >= window_frames and now_ns -| self.retry_started_ns >= success_ns) {
                self.retrying = false;
                self.failures -|= 1;
            }
        }
        return null;
    }

    /// The answer for a frame drawn with more to draw did not come by the
    /// watchdog, which draws on without it: a miss, counted once for that
    /// frame (its late answer is not passed in). Returns the new mode on a
    /// switch.
    pub fn overdue(self: *Governor, now_ns: u64) ?Mode {
        if (self.mode != .presented) return null;
        self.overdue_run +|= 1;
        if (self.count(true) or self.overdue_run >= overdue_fall_back) return self.fallBack(now_ns);
        return null;
    }

    /// Adds one counted interval; true when the window says give up.
    fn count(self: *Governor, miss: bool) bool {
        self.misses = (self.misses << 1) | @intFromBool(miss);
        if (self.counted < window_frames) self.counted += 1;
        return self.counted == window_frames and @popCount(self.misses) >= fall_back_misses;
    }

    fn fallBack(self: *Governor, now_ns: u64) Mode {
        if (self.retrying) self.failures = @min(self.failures + 1, maxFailures());
        self.retrying = false;
        self.overdue_run = 0;
        self.mode = .callback;
        self.retry_at_ns = now_ns + backoff(self.failures);
        self.switches += 1;
        return .callback;
    }

    /// Under the frame callback: whether presentation pacing is due to be
    /// tried again. Returns the new mode on a switch.
    pub fn tick(self: *Governor, now_ns: u64) ?Mode {
        if (self.mode != .callback or now_ns < self.retry_at_ns) return null;
        self.mode = .presented;
        self.misses = 0;
        self.counted = 0;
        self.overdue_run = 0;
        self.retrying = true;
        self.good_frames = 0;
        self.retry_started_ns = now_ns;
        self.switches += 1;
        return .presented;
    }

    fn maxFailures() u6 {
        return std.math.log2_int(u64, max_backoff_ns / first_backoff_ns);
    }

    fn backoff(failures: u6) u64 {
        return first_backoff_ns << failures;
    }
};

const testing = std.testing;
const T: u64 = 16_678_000;
const ms = std.time.ns_per_ms;

fn run(g: *Governor, now: *u64, n: usize, interval: u64) ?Mode {
    var last: ?Mode = null;
    for (0..n) |_| {
        now.* += interval;
        if (g.frame(now.*, interval, T)) |m| last = m;
        if (g.tick(now.*)) |m| last = m;
    }
    return last;
}

test "stays on presentation pacing while frames make their vblanks" {
    var g: Governor = .{};
    var now: u64 = 0;
    try testing.expectEqual(@as(?Mode, null), run(&g, &now, 10_000, T));
    try testing.expectEqual(Mode.presented, g.mode);
    try testing.expectEqual(@as(u32, 0), g.switches);
}

test "an occasional miss does not give up" {
    var g: Governor = .{};
    var now: u64 = 0;
    for (0..2000) |i| {
        const iv: u64 = if (i % 5 == 0) 2 * T else T;
        now += iv;
        _ = g.frame(now, iv, T);
    }
    try testing.expectEqual(Mode.presented, g.mode);
}

test "bad from the start falls back within the window and retries later" {
    var g: Governor = .{};
    var now: u64 = 0;
    try testing.expectEqual(@as(?Mode, .callback), run(&g, &now, window_frames, 2 * T));
    try testing.expectEqual(Mode.callback, g.mode);
    // Nothing before the backoff.
    try testing.expectEqual(@as(?Mode, null), g.tick(now + first_backoff_ns - 1));
    try testing.expectEqual(@as(?Mode, .presented), g.tick(now + first_backoff_ns));
}

test "worsening part way falls back" {
    var g: Governor = .{};
    var now: u64 = 0;
    _ = run(&g, &now, 500, T);
    try testing.expectEqual(Mode.presented, g.mode);
    try testing.expectEqual(@as(?Mode, .callback), run(&g, &now, window_frames, 2 * T));
}

test "a state that stays bad retries less and less often, up to the cap" {
    var g: Governor = .{};
    var now: u64 = 0;
    var waits: [10]u64 = undefined;
    for (&waits) |*w| {
        _ = run(&g, &now, window_frames, 2 * T);
        try testing.expectEqual(Mode.callback, g.mode);
        w.* = g.retry_at_ns - now;
        now = g.retry_at_ns;
        try testing.expectEqual(@as(?Mode, .presented), g.tick(now));
    }
    try testing.expectEqual(first_backoff_ns, waits[0]);
    for (waits[1..], waits[0 .. waits.len - 1]) |w, prev| try testing.expect(w >= prev);
    try testing.expectEqual(max_backoff_ns, waits[waits.len - 1]);
}

test "alternating good and bad does not retry without end" {
    // Good for less than the success run, then bad: every retry fails, so
    // the backoff keeps growing however often the state improves.
    var g: Governor = .{};
    var now: u64 = 0;
    _ = run(&g, &now, window_frames, 2 * T);
    var retries: u32 = 0;
    const end = now + 600 * std.time.ns_per_s;
    while (now < end) {
        if (g.mode == .callback) {
            now = @max(now + 100 * ms, g.retry_at_ns);
            if (g.tick(now) != null) retries += 1;
            continue;
        }
        _ = run(&g, &now, 30, T);
        _ = run(&g, &now, window_frames, 2 * T);
    }
    // 2+4+8+16+32 s, then one per 64 s: about 13 in ten minutes.
    try testing.expect(retries <= 14);
}

test "a retry that holds long enough succeeds and takes a doubling back" {
    var g: Governor = .{};
    var now: u64 = 0;
    _ = run(&g, &now, window_frames, 2 * T); // fall back, failures 0
    now = g.retry_at_ns;
    _ = g.tick(now);
    _ = run(&g, &now, window_frames, 2 * T); // retry fails, failures 1
    try testing.expectEqual(@as(u6, 1), g.failures);
    now = g.retry_at_ns;
    _ = g.tick(now);
    _ = run(&g, &now, 60, T);
    try testing.expect(!g.retrying);
    try testing.expectEqual(@as(u6, 0), g.failures);
    try testing.expectEqual(Mode.presented, g.mode);
}

test "ignored without a refresh, and under the frame callback" {
    var g: Governor = .{};
    try testing.expectEqual(@as(?Mode, null), g.frame(1, 10 * T, 0));
    g.mode = .callback;
    try testing.expectEqual(@as(?Mode, null), g.frame(1, 10 * T, T));
}

test "answers that stop coming give up after three overdue, before the window fills" {
    var g: Governor = .{};
    var now: u64 = 0;
    _ = run(&g, &now, 100, T);
    now += 100 * ms;
    try testing.expectEqual(@as(?Mode, null), g.overdue(now));
    now += 100 * ms;
    try testing.expectEqual(@as(?Mode, null), g.overdue(now));
    now += 100 * ms;
    try testing.expectEqual(@as(?Mode, .callback), g.overdue(now));
    try testing.expectEqual(first_backoff_ns, g.retry_at_ns - now);
}

test "every answer 200 ms late gives up on the third frame" {
    var g: Governor = .{};
    var now: u64 = 0;
    var switched_at: usize = 0;
    for (1..10) |i| {
        now += 200 * ms;
        if (g.overdue(now)) |_| {
            switched_at = i;
            break;
        }
    }
    try testing.expectEqual(@as(usize, overdue_fall_back), switched_at);
}

test "an answer in time between overdue ones restarts the run, and each frame counts once" {
    // Late answers arriving in a batch are not passed in: only the frames
    // drawn after them, back to back, are.
    var g: Governor = .{};
    var now: u64 = 0;
    for (0..20) |_| {
        now += 100 * ms;
        try testing.expectEqual(@as(?Mode, null), g.overdue(now));
        now += 100 * ms;
        try testing.expectEqual(@as(?Mode, null), g.overdue(now));
        for (0..6) |_| {
            now += T;
            try testing.expectEqual(@as(?Mode, null), g.frame(now, T, T));
        }
    }
    // Two misses in each eight counted: 4 of the last 16.
    try testing.expectEqual(@as(u5, 4), @popCount(g.misses));
    try testing.expectEqual(Mode.presented, g.mode);
}

test "answers stopping right after a retry fail it and lengthen the wait" {
    var g: Governor = .{};
    var now: u64 = 0;
    _ = run(&g, &now, window_frames, 2 * T);
    now = g.retry_at_ns;
    try testing.expectEqual(@as(?Mode, .presented), g.tick(now));
    for (0..overdue_fall_back) |_| {
        now += 100 * ms;
        _ = g.overdue(now);
    }
    try testing.expectEqual(Mode.callback, g.mode);
    try testing.expectEqual(@as(u6, 1), g.failures);
    try testing.expectEqual(2 * first_backoff_ns, g.retry_at_ns - now);
}

const rates_mhz = [_]u64{ 30_000, 60_000, 120_000, 144_000, 240_000 };

fn periodOf(mhz: u64) u64 {
    return std.time.ns_per_s * 1000 / mhz;
}

fn runAt(g: *Governor, now: *u64, n: usize, interval: u64, period: u64) ?Mode {
    var last: ?Mode = null;
    for (0..n) |_| {
        now.* += interval;
        if (g.frame(now.*, interval, period)) |m| last = m;
        if (g.tick(now.*)) |m| last = m;
    }
    return last;
}

test "at every refresh, frames that make their vblank stay on presentation pacing" {
    for (rates_mhz) |mhz| {
        const p = periodOf(mhz);
        var g: Governor = .{};
        var now: u64 = 0;
        try testing.expectEqual(@as(?Mode, null), runAt(&g, &now, 5000, p, p));
        try testing.expectEqual(@as(u32, 0), g.switches);
    }
}

test "at every refresh, frames that miss fall back within one window of frames" {
    for (rates_mhz) |mhz| {
        const p = periodOf(mhz);
        var g: Governor = .{};
        var now: u64 = 0;
        try testing.expectEqual(@as(?Mode, null), runAt(&g, &now, window_frames - 1, 2 * p, p));
        try testing.expectEqual(@as(?Mode, .callback), runAt(&g, &now, 1, 2 * p, p));
    }
}

test "at every refresh, a retry succeeds after a second, not after a count of frames" {
    for (rates_mhz) |mhz| {
        const p = periodOf(mhz);
        var g: Governor = .{};
        var now: u64 = 0;
        _ = runAt(&g, &now, window_frames, 2 * p, p);
        now = g.retry_at_ns;
        _ = g.tick(now);
        const started = now;
        while (g.retrying) _ = runAt(&g, &now, 1, p, p);
        const took = now - started;
        try testing.expect(took >= success_ns);
        try testing.expect(took < success_ns + @max(p, window_frames * p));
    }
}

test "a refresh change part way does not fall back" {
    var g: Governor = .{};
    var now: u64 = 0;
    // 144 Hz, then 60 Hz with the period passed one frame late (the first
    // interval at the new rate is judged by the old period), then 240 Hz.
    const fast = periodOf(144_000);
    const slow = periodOf(60_000);
    _ = runAt(&g, &now, 200, fast, fast);
    _ = runAt(&g, &now, 1, slow, fast);
    _ = runAt(&g, &now, 200, slow, slow);
    _ = runAt(&g, &now, 200, periodOf(240_000), periodOf(240_000));
    try testing.expectEqual(Mode.presented, g.mode);
    try testing.expectEqual(@as(u32, 0), g.switches);
}

test "the config chooses, the environment comes first, and unknown values are ignored" {
    try testing.expectEqual(Choice.callback, choose(null, false));
    try testing.expectEqual(Choice.adaptive, choose(null, true));
    try testing.expectEqual(Choice.callback, choose("callback", true));
    try testing.expectEqual(Choice.adaptive, choose("adaptive", false));
    try testing.expectEqual(Choice.presented, choose("presented", true));
    try testing.expectEqual(Choice.adaptive, choose("bogus", true));
    try testing.expectEqual(Choice.callback, choose("", false));
}
