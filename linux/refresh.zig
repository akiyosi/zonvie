//! The length of one display refresh, for what is timed by it.
//!
//! The compositor's word comes first: wp_presentation's refresh for the
//! frame just shown, which follows the output the window is on and a mode
//! change at once. It is 0 on a variable refresh output or when the
//! compositor does not know; the current mode of the outputs the window is
//! on stands in then. Only when neither says is 60 Hz assumed.

const std = @import("std");

pub const fallback_period_ns: u64 = std.time.ns_per_s / 60;

/// `presented_refresh_ns`: the last presentation's refresh, 0 when unknown.
/// `output_mhz`: the current mode's refresh of the window's outputs in mHz,
/// 0 when unknown.
pub fn periodNs(presented_refresh_ns: u64, output_mhz: i32) u64 {
    if (presented_refresh_ns != 0) return presented_refresh_ns;
    if (output_mhz > 0) return std.time.ns_per_s * 1000 / @as(u64, @intCast(output_mhz));
    return fallback_period_ns;
}

/// `n` periods in whole ms for a glib timeout, never 0.
pub fn periodsMs(period_ns: u64, n: u64) c_uint {
    const ms = std.math.divCeil(u64, period_ns * n, std.time.ns_per_ms) catch unreachable;
    return @intCast(@max(1, @min(ms, std.math.maxInt(c_uint))));
}

const testing = std.testing;

test "the presentation's refresh comes first" {
    try testing.expectEqual(@as(u64, 6_944_444), periodNs(6_944_444, 60_000));
}

test "the output's mode stands in for an unknown refresh, at any rate" {
    try testing.expectEqual(@as(u64, 33_333_333), periodNs(0, 30_000));
    try testing.expectEqual(@as(u64, 16_666_666), periodNs(0, 60_000));
    try testing.expectEqual(@as(u64, 16_678_063), periodNs(0, 59_959));
    try testing.expectEqual(@as(u64, 8_333_333), periodNs(0, 120_000));
    try testing.expectEqual(@as(u64, 6_944_444), periodNs(0, 144_000));
    try testing.expectEqual(@as(u64, 4_166_666), periodNs(0, 240_000));
}

test "60 Hz only when nothing says" {
    try testing.expectEqual(fallback_period_ns, periodNs(0, 0));
    try testing.expectEqual(fallback_period_ns, periodNs(0, -1));
}

test "periods in ms round up and never reach 0" {
    try testing.expectEqual(@as(c_uint, 17), periodsMs(16_666_666, 1));
    try testing.expectEqual(@as(c_uint, 100), periodsMs(16_666_666, 6));
    try testing.expectEqual(@as(c_uint, 25), periodsMs(4_166_666, 6));
    try testing.expectEqual(@as(c_uint, 1), periodsMs(0, 6));
}
