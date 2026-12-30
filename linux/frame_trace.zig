//! Fixed-capacity binary ring tracer for frame-timing investigation, the
//! Linux side of macOS's FrameTracer: the same tags and the same CSV, so one
//! analysis reads either.
//!
//! Recording is a branch when disabled and, when enabled, an atomic index
//! bump plus a 32-byte store into a ring allocated once at startup: no
//! allocation, no formatting and no I/O while the app runs. The ring becomes
//! CSV only when dumped.
//!
//! Enable with `ZONVIE_TRACE=1`. Dump with `kill -USR1 <pid>`; the CSV lands
//! at `ZONVIE_TRACE_PATH` (default `zonvie-frametrace.csv` in the cwd).
//! Columns: t_ns,tag,seq,a,b. Times are on the presentation clock
//! (`setClock`), so the compositor's on-screen times compare directly.

const std = @import("std");

/// Values shared with macOS FrameTraceTag; a Linux-only tag takes a number
/// macOS does not use, so one analysis reads both.
pub const Tag = enum(u32) {
    drawBegin = 1,
    drawEnd = 2,
    /// a = 1 for a buffer given back undrawn (a stale size), else 0.
    presentCall = 5,
    /// a = on-screen time in ns, 0 when the frame was discarded. b = the
    /// presentCall time of that frame.
    presented = 6,
    /// a = commit generation, counted from 1.
    commitFlush = 11,
    /// a = the core keycode, or the character when it has none.
    inputSend = 12,
    /// The frame took the committed state. a = the commit generation it
    /// took (0 before the first commit).
    frameContent = 15,
    /// Written with the same t_ns as the presented record it details. seq =
    /// wp_presentation_feedback flags (1 vsync, 2 hw_clock, 4
    /// hw_completion, 8 zero_copy), a = the output's MSC, b = refresh in ns
    /// (0 when unknown).
    presentedDetail = 27,
    /// queueRender found a frame callback or a presentation feedback
    /// pending: the draw waits for it.
    renderDeferred = 28,
    /// The frame callback fired. a = 1 when a draw was owed, else 0.
    frameCallback = 29,
    /// The swap returned. a = 1 for a buffer given back undrawn, 2 for a
    /// swap that failed, else 0.
    swapEnd = 30,
    /// The buffer age query returned, at the start of a draw. a = the age.
    bufferAge = 31,
    /// The pacing switched (adaptive pacing). a = 0 to presentation
    /// pacing, 1 to the frame callback.
    pacingSwitch = 32,
};

const Event = extern struct {
    t_ns: u64,
    a: u64,
    b: u64,
    tag: u32,
    seq: u32,
};

/// 1 << 18 events = 8 MiB: minutes of continuous drawing before wrap.
const capacity = 1 << 18;
const mask: u64 = capacity - 1;

var ring: ?[]Event = null;
var write_index: std.atomic.Value(u64) = .init(0);
var commit_gen: std.atomic.Value(u64) = .init(0);
/// Linux's CLOCK_MONOTONIC.
var clock_id: c_int = 1;

extern "c" fn clock_gettime(clk: c_int, ts: *std.c.timespec) c_int;

/// Read once at startup; every record checks only this.
pub var enabled: bool = false;

/// Main thread, before any record: reads ZONVIE_TRACE and allocates the
/// ring when it is "1".
pub fn init() void {
    const v = std.c.getenv("ZONVIE_TRACE") orelse return;
    if (!std.mem.eql(u8, std.mem.span(v), "1")) return;
    ring = std.heap.page_allocator.alloc(Event, capacity) catch return;
    enabled = true;
}

/// The clock the compositor stamps presentation times with (its clock_id
/// event); CLOCK_MONOTONIC until told.
pub fn setClock(clk: c_int) void {
    clock_id = clk;
}

pub fn nowNs() u64 {
    var ts: std.c.timespec = undefined;
    if (clock_gettime(clock_id, &ts) != 0) return 0;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Any thread.
pub fn record(tag: Tag, a: u64, b: u64, seq: u32, t_ns: u64) void {
    if (!enabled) return;
    const r = ring orelse return;
    const i = write_index.fetchAdd(1, .monotonic);
    r[@intCast(i & mask)] = .{ .t_ns = if (t_ns != 0) t_ns else nowNs(), .a = a, .b = b, .tag = @intFromEnum(tag), .seq = seq };
}

pub fn trace(tag: Tag, a: u64, b: u64) void {
    record(tag, a, b, 0, 0);
}

/// A flush was committed: counts the generation a frame can then take.
pub fn commitFlush() void {
    if (!enabled) return;
    trace(.commitFlush, commit_gen.fetchAdd(1, .monotonic) + 1, 0);
}

/// The frame takes the committed state, under the lock that publishes it.
pub fn frameContent() void {
    if (!enabled) return;
    trace(.frameContent, commit_gen.load(.monotonic), 0);
}

fn formatEvent(buf: []u8, e: Event) []const u8 {
    return std.fmt.bufPrint(buf, "{d},{d},{d},{d},{d}\n", .{ e.t_ns, e.tag, e.seq, e.a, e.b }) catch unreachable;
}

const FILE = opaque {};
extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*FILE;
extern "c" fn fwrite(p: [*]const u8, size: usize, n: usize, f: *FILE) usize;
extern "c" fn fclose(f: *FILE) c_int;

/// Writes the ring out, oldest first. Main thread: no frame is drawn while
/// it writes, so it is asked for after the frames to be read.
pub fn dump() void {
    const r = ring orelse return;
    const path: [*:0]const u8 = std.c.getenv("ZONVIE_TRACE_PATH") orelse "zonvie-frametrace.csv";
    const f = fopen(path, "w") orelse {
        std.debug.print("[frametrace] cannot open {s}\n", .{path});
        return;
    };
    defer _ = fclose(f);
    const total = write_index.load(.monotonic);
    const count = @min(total, capacity);
    const start = total - count;
    const header = "t_ns,tag,seq,a,b\n";
    _ = fwrite(header, 1, header.len, f);
    var out: [1 << 16]u8 = undefined;
    var n: usize = 0;
    var k: u64 = 0;
    while (k < count) : (k += 1) {
        // 5 fields of at most 20 digits, commas and a newline.
        if (n + 110 > out.len) {
            _ = fwrite(&out, 1, n, f);
            n = 0;
        }
        n += formatEvent(out[n..], r[@intCast((start + k) & mask)]).len;
    }
    _ = fwrite(&out, 1, n, f);
    std.debug.print("[frametrace] wrote {d} events to {s}\n", .{ count, path });
}

test "formatEvent writes the macOS CSV columns in order" {
    var buf: [128]u8 = undefined;
    const line = formatEvent(&buf, .{ .t_ns = 10, .tag = 6, .seq = 3, .a = 20, .b = 30 });
    try std.testing.expectEqualStrings("10,6,3,20,30\n", line);
    const max = formatEvent(&buf, .{ .t_ns = std.math.maxInt(u64), .tag = std.math.maxInt(u32), .seq = std.math.maxInt(u32), .a = std.math.maxInt(u64), .b = std.math.maxInt(u64) });
    try std.testing.expect(max.len < 110);
}
