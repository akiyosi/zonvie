//! Investigation micro-benchmarks for the shared core hot paths.
//!
//! Skipped unless ZONVIE_BENCH is set, so `zig build test` is unaffected:
//!   ZONVIE_BENCH=1 zig build corebench -Doptimize=ReleaseSafe -Dtest-filter=bench:
//!   ZONVIE_BENCH=1 zig build corebench -Doptimize=ReleaseFast -Dtest-filter=bench:
//!
//! The workload is a 50x200 viewport of this repository's flush.zig, tokenised
//! into highlight runs the way a syntax-highlighted buffer arrives.

const std = @import("std");
const builtin = @import("builtin");
const mp = @import("msgpack.zig");
const redraw = @import("redraw_handler.zig");
const rpc_session = @import("rpc_session.zig");
const grid_mod = @import("grid.zig");
const highlight = @import("highlight.zig");
const nvim_core = @import("nvim_core.zig");
const flush = @import("flush.zig");
const c_api = @import("c_api.zig");
const clock = @import("clock.zig");
const config = @import("config.zig");
const shelf_packer = @import("shelf_packer.zig");
const Logger = @import("log.zig").Logger;

const Core = nvim_core.Core;

const source_text = @embedFile("flush.zig");
const bench_rows: u32 = 50;
const bench_cols: u32 = 200;

fn enabled() bool {
    return std.c.getenv("ZONVIE_BENCH") != null;
}

fn iterations(default: usize) usize {
    const v = std.c.getenv("ZONVIE_BENCH_ITERS") orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(v), 10) catch default;
}

const Kind = enum { ascii, dense };

/// Lines of the source, split once.
fn splitLines(alloc: std.mem.Allocator) ![][]const u8 {
    var list: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, source_text, '\n');
    while (it.next()) |l| try list.append(alloc, l);
    return list.toOwnedSlice(alloc);
}

fn tokenClass(ch: u8) u8 {
    if (ch == ' ') return 0;
    if (std.ascii.isAlphanumeric(ch) or ch == '_') return 1;
    if (ch == '"' or ch == '\'') return 2;
    return 3;
}

/// One cell of the synthetic page: codepoint and highlight id.
const BenchCell = struct { cp: u32, hl: u32 };

/// Fill `out` (rows*cols) with page `page` of the workload.
fn fillPage(kind: Kind, lines: []const []const u8, page: usize, out: []BenchCell) void {
    var r: usize = 0;
    while (r < bench_rows) : (r += 1) {
        const row = out[r * bench_cols ..][0..bench_cols];
        switch (kind) {
            .ascii => {
                const line = lines[(page * bench_rows + r) % lines.len];
                var c: usize = 0;
                var tok_hl: u32 = 0;
                var prev_class: u8 = 255;
                var tok_seq: u32 = 0;
                while (c < bench_cols) : (c += 1) {
                    const ch: u8 = if (c < line.len and line[c] >= 0x20 and line[c] < 0x7f) line[c] else ' ';
                    const class = tokenClass(ch);
                    if (class != prev_class) {
                        prev_class = class;
                        tok_seq += 1;
                        tok_hl = if (class == 0) 0 else 1 + (class * 11 + tok_seq * 7) % 40;
                    }
                    row[c] = .{ .cp = ch, .hl = tok_hl };
                }
            },
            .dense => {
                const bases = [4]u32{ 0x21, 0xC0, 0x391, 0x410 };
                var c: usize = 0;
                while (c < bench_cols) : (c += 1) {
                    const i = (page * bench_rows + r) * 160 + c + page * 37;
                    row[c] = .{ .cp = bases[i % 4] + @as(u32, @intCast(i * 7 % 64)), .hl = 0 };
                }
            },
        }
    }
}

const Enc = struct {
    buf: std.ArrayListUnmanaged(u8) = .empty,
    alloc: std.mem.Allocator,

    fn arr(self: *Enc, n: usize) !void {
        if (n < 16) {
            try self.buf.append(self.alloc, 0x90 | @as(u8, @intCast(n)));
        } else {
            try self.buf.append(self.alloc, 0xdc);
            try self.buf.appendSlice(self.alloc, &std.mem.toBytes(std.mem.nativeToBig(u16, @intCast(n))));
        }
    }
    fn str(self: *Enc, s: []const u8) !void {
        if (s.len < 32) {
            try self.buf.append(self.alloc, 0xa0 | @as(u8, @intCast(s.len)));
        } else {
            try self.buf.append(self.alloc, 0xd9);
            try self.buf.append(self.alloc, @intCast(s.len));
        }
        try self.buf.appendSlice(self.alloc, s);
    }
    fn int(self: *Enc, v: u32) !void {
        if (v < 128) {
            try self.buf.append(self.alloc, @intCast(v));
        } else if (v < 256) {
            try self.buf.append(self.alloc, 0xcc);
            try self.buf.append(self.alloc, @intCast(v));
        } else {
            try self.buf.append(self.alloc, 0xcd);
            try self.buf.appendSlice(self.alloc, &std.mem.toBytes(std.mem.nativeToBig(u16, @intCast(v))));
        }
    }
};

/// Encode a page as one `redraw` notification holding one grid_line event for
/// grid 2, with Neovim's cell folding: hl only where it changes, a repeat
/// count for runs of identical cells.
fn encodePage(alloc: std.mem.Allocator, cells: []const BenchCell, wire_cells: *usize) ![]u8 {
    var e = Enc{ .alloc = alloc };
    try e.arr(3);
    try e.int(2);
    try e.str("redraw");
    try e.arr(1);
    try e.arr(1 + bench_rows);
    try e.str("grid_line");
    var r: usize = 0;
    while (r < bench_rows) : (r += 1) {
        const row = cells[r * bench_cols ..][0..bench_cols];
        // Count wire cells first (array header needs the count).
        var n: usize = 0;
        var c: usize = 0;
        while (c < bench_cols) {
            var run: usize = 1;
            while (c + run < bench_cols and row[c + run].cp == row[c].cp and row[c + run].hl == row[c].hl) run += 1;
            n += 1;
            c += run;
        }
        wire_cells.* += n;
        try e.arr(5);
        try e.int(2);
        try e.int(@intCast(r));
        try e.int(0);
        try e.arr(n);
        c = 0;
        var last_hl: u32 = std.math.maxInt(u32);
        while (c < bench_cols) {
            var run: usize = 1;
            while (c + run < bench_cols and row[c + run].cp == row[c].cp and row[c + run].hl == row[c].hl) run += 1;
            var utf8: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(@intCast(row[c].cp), &utf8) catch unreachable;
            const need_hl = row[c].hl != last_hl or run > 1;
            try e.arr(if (run > 1) 3 else if (need_hl) 2 else 1);
            try e.str(utf8[0..len]);
            if (need_hl) try e.int(row[c].hl);
            if (run > 1) try e.int(@intCast(run));
            last_hl = row[c].hl;
            c += run;
        }
        try e.buf.append(alloc, 0xc2); // wrap = false
    }
    return e.buf.toOwnedSlice(alloc);
}

fn median(values: []u64) u64 {
    std.mem.sort(u64, values, {}, std.sort.asc(u64));
    return values[values.len / 2];
}

fn report(name: []const u8, samples: []u64, units: usize, unit_name: []const u8) void {
    const med = median(samples);
    const lo = samples[samples.len / 20];
    const hi = samples[samples.len - 1 - samples.len / 20];
    std.debug.print(
        "BENCH {s} mode={s} n={d} median_us={d:.1} p5_us={d:.1} p95_us={d:.1} ns_per_{s}={d:.2}\n",
        .{
            name,                                           @tagName(builtin.mode), samples.len,
            @as(f64, @floatFromInt(med)) / 1000.0,          @as(f64, @floatFromInt(lo)) / 1000.0,
            @as(f64, @floatFromInt(hi)) / 1000.0,           unit_name,
            @as(f64, @floatFromInt(med)) / @as(f64, @floatFromInt(@max(1, units))),
        },
    );
}

const Noop = struct {
    fn preFlush(_: *u8) anyerror!void {}
    fn flushFn(_: *u8, _: u32, _: u32) anyerror!void {}
    fn guifont(_: *u8, _: []const u8) anyerror!void {}
    fn linespace(_: *u8, _: i32) anyerror!void {}
};

fn applyRedraw(grid: *grid_mod.Grid, hl: *highlight.Highlights, arena: std.mem.Allocator, params: []mp.Value, log: *Logger) !void {
    var ctx: u8 = 0;
    try redraw.handleRedraw(grid, hl, arena, params, log, &ctx, Noop.preFlush, Noop.flushFn, &ctx, Noop.guifont, &ctx, Noop.linespace, null, null, null, null, null);
}

fn benchDecodeApply(kind: Kind) !void {
    const alloc = std.heap.c_allocator;
    const lines = try splitLines(alloc);
    defer alloc.free(lines);
    const page_cells = try alloc.alloc(BenchCell, bench_rows * bench_cols);
    defer alloc.free(page_cells);

    var wire: [2][]u8 = undefined;
    var wire_cells: [2]usize = .{ 0, 0 };
    for (0..2) |p| {
        fillPage(kind, lines, p, page_cells);
        wire[p] = try encodePage(alloc, page_cells, &wire_cells[p]);
    }
    defer for (wire) |w| alloc.free(w);

    var grid = grid_mod.Grid.init(alloc);
    defer grid.deinit();
    var hl = highlight.Highlights.init(alloc);
    defer hl.deinit();
    try grid.resizeGrid(1, bench_rows + 2, bench_cols);
    try grid.resizeGrid(2, bench_rows, bench_cols);
    try grid.setWinPos(2, 1000, 0, 0);
    var log = Logger{};

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const n = iterations(400);
    const dec = try alloc.alloc(u64, n);
    defer alloc.free(dec);
    const app = try alloc.alloc(u64, n);
    defer alloc.free(app);
    const dec_frame = try alloc.alloc(u64, n);
    defer alloc.free(dec_frame);
    var arena_peak: usize = 0;
    for (0..n + 20) |i| {
        const p = i % 2;
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        var sr = mp.SliceReader{ .data = wire[p] };
        const t0 = clock.nowNs();
        const root = try mp.decode(arena, &sr);
        const t1 = clock.nowNs();
        try applyRedraw(&grid, &hl, arena, root.arr[2].arr, &log);
        const t2 = clock.nowNs();
        arena_peak = @max(arena_peak, arena_state.queryCapacity());
        // The run loop's reader (in-place strings when it offers takeSlice).
        _ = arena_state.reset(.retain_capacity);
        var fsr = rpc_session.FrameSliceReader{ .data = wire[p] };
        const t3 = clock.nowNs();
        const root2 = try mp.decode(arena_state.allocator(), &fsr);
        const t4 = clock.nowNs();
        if (root2.arr.len != 3) return error.BenchDecodeMismatch;
        if (i >= 20) {
            dec[i - 20] = @intCast(t1 - t0);
            app[i - 20] = @intCast(t2 - t1);
            dec_frame[i - 20] = @intCast(t4 - t3);
        }
        // Vacuity gate: the page reached grid 2.
        if (i < 2) {
            fillPage(kind, lines, p, page_cells);
            const buf = grid.bufForConst(2).?;
            for (page_cells, buf.cells) |want, got| {
                if (want.cp != got.cp or want.hl != got.hl) return error.BenchCellsNotWritten;
            }
        }
    }
    const grid_cells = bench_rows * bench_cols;
    std.debug.print("BENCH info kind={s} wire_bytes={d} wire_cells={d} grid_cells={d} arena_bytes={d}\n", .{ @tagName(kind), wire[0].len, wire_cells[0], grid_cells, arena_peak });
    var name_buf: [64]u8 = undefined;
    report(try std.fmt.bufPrint(&name_buf, "decode_{s}", .{@tagName(kind)}), dec, wire_cells[0], "wirecell");
    report(try std.fmt.bufPrint(&name_buf, "apply_{s}", .{@tagName(kind)}), app, grid_cells, "gridcell");
    report(try std.fmt.bufPrint(&name_buf, "decode_framereader_{s}", .{@tagName(kind)}), dec_frame, wire_cells[0], "wirecell");
}

/// The RPC loop's read pattern: decode from the start of the pending bytes,
/// and on EndOfStream read more and decode again from the start. `chunk` is
/// how many bytes each read delivers (8192 for a macOS unix socket).
fn benchChunkedDecode(kind: Kind, chunk: usize) !void {
    const alloc = std.heap.c_allocator;
    const lines = try splitLines(alloc);
    defer alloc.free(lines);
    const page_cells = try alloc.alloc(BenchCell, bench_rows * bench_cols);
    defer alloc.free(page_cells);
    var wire_cells: usize = 0;
    fillPage(kind, lines, 0, page_cells);
    const wire = try encodePage(alloc, page_cells, &wire_cells);
    defer alloc.free(wire);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const n = iterations(400);
    const samples = try alloc.alloc(u64, n);
    defer alloc.free(samples);
    var attempts: usize = 0;
    for (0..n + 20) |i| {
        const t0 = clock.nowNs();
        var have: usize = @min(chunk, wire.len);
        attempts = 0;
        while (true) {
            _ = arena_state.reset(.retain_capacity);
            var sr = mp.SliceReader{ .data = wire[0..have] };
            attempts += 1;
            if (mp.decode(arena_state.allocator(), &sr)) |_| {
                break;
            } else |e| {
                if (e != error.EndOfStream) return e;
                have = @min(wire.len, have + chunk);
            }
        }
        const t1 = clock.nowNs();
        if (i >= 20) samples[i - 20] = @intCast(t1 - t0);
    }
    var name_buf: [64]u8 = undefined;
    std.debug.print("BENCH info chunked kind={s} chunk={d} wire_bytes={d} attempts={d}\n", .{ @tagName(kind), chunk, wire.len, attempts });
    report(try std.fmt.bufPrint(&name_buf, "decode_chunked_{s}_{d}", .{ @tagName(kind), chunk }), samples, wire_cells, "wirecell");
}

test "bench: chunked decode retry" {
    if (!enabled()) return error.SkipZigTest;
    try benchChunkedDecode(.dense, 1 << 20);
    try benchChunkedDecode(.dense, 8192);
    try benchChunkedDecode(.dense, 4096);
}

test "bench: grid_line decode and apply (ascii)" {
    if (!enabled()) return error.SkipZigTest;
    try benchDecodeApply(.ascii);
}

test "bench: grid_line decode and apply (dense)" {
    if (!enabled()) return error.SkipZigTest;
    try benchDecodeApply(.dense);
}

// ---------------------------------------------------------------------------
// Flush
// ---------------------------------------------------------------------------

var shape_calls: u64 = 0;

const Sink = struct {
    rows: u64 = 0,
    verts: u64 = 0,
    /// When set, each row is copied here the way a frontend copies it into
    /// its own vertex storage.
    copy_into: ?[]c_api.Vertex = null,

    fn onRow(ctx: ?*anyopaque, _: i64, _: u32, row_count: u32, verts: ?[*]const c_api.Vertex, vert_count: usize, flags: u32, _: u32, _: u32) callconv(.c) void {
        const self: *Sink = @ptrCast(@alignCast(ctx.?));
        if (flags & c_api.VERT_UPDATE_MAIN == 0) return;
        self.rows += row_count;
        self.verts += vert_count;
        if (self.copy_into) |dst| {
            if (verts) |v| @memcpy(dst[0..vert_count], v[0..vert_count]);
        }
    }
    fn onLayout(_: ?*anyopaque, _: i64, _: [*]const c_api.Layer, _: usize, _: u32, _: u32) callconv(.c) void {}
    fn onRowScroll(_: ?*anyopaque, _: i64, _: u32, _: u32, _: u32, _: u32, _: i32, _: u32, _: u32) callconv(.c) void {}
    fn rasterize(_: ?*anyopaque, _: u32, _: u32, out: *c_api.GlyphBitmap) callconv(.c) c_int {
        out.* = .{ .pixels = null, .width = 7, .height = 12, .pitch = 7, .bearing_x = 0, .bearing_y = 11, .advance_26_6 = 64 * 8, .ascent_px = 12, .descent_px = 4, .bytes_per_pixel = 1 };
        return 1;
    }
    fn upload(_: ?*anyopaque, _: u32, _: u32, _: u32, _: u32, _: *const c_api.GlyphBitmap) callconv(.c) void {}
    fn create(_: ?*anyopaque, _: u32, _: u32) callconv(.c) void {}
    fn shape(_: ?*anyopaque, scalars: [*]const u32, n: usize, _: u32, gids: [*]u32, clusters: [*]u32, xadv: [*]i32, xoff: [*]i32, yoff: [*]i32, cap: usize) callconv(.c) usize {
        if (cap < n) return n;
        shape_calls += 1;
        for (0..n) |i| {
            gids[i] = scalars[i];
            clusters[i] = @intCast(i);
            xadv[i] = 64 * 8;
            xoff[i] = 0;
            yoff[i] = 0;
        }
        return n;
    }
    fn asciiTable(_: ?*anyopaque, _: u32, gids: [*]u32, xadv: [*]i32, trig: [*]u8) callconv(.c) c_int {
        for (0..128) |i| {
            gids[i] = @intCast(i);
            xadv[i] = 64 * 8;
            trig[i] = 0;
        }
        return 1;
    }
};

fn initBenchCore(core: *Core, sink: *Sink, shaping: bool) !void {
    try core.grid.resize(bench_rows + 2, bench_cols);
    try core.grid.resizeGrid(2, bench_rows, bench_cols);
    try core.grid.setWinPos(2, 1000, 0, 0);
    core.grid.cursor_visible = false;
    core.cell_w_px = 8;
    core.cell_h_px = 16;
    core.drawable_w_px = bench_cols * 8;
    core.drawable_h_px = (bench_rows + 2) * 16;
    core.atlas_w = config.atlas_size_default;
    core.atlas_h = config.atlas_size_default;
    core.atlas_packer = shelf_packer.ShelfPacker.init(core.atlas_w, core.atlas_h);
    core.atlas_initialized = true;
    core.ext_cmdline_enabled = true;
    core.ext_popupmenu_enabled = true;
    core.grid.screen_cols = bench_cols;
    core.ctx = sink;
    core.cb.on_vertices_row = Sink.onRow;
    core.cb.on_surface_layout = Sink.onLayout;
    core.cb.on_grid_row_scroll = Sink.onRowScroll;
    core.cb.on_rasterize_glyph = Sink.rasterize;
    core.cb.on_atlas_upload = Sink.upload;
    core.cb.on_atlas_create = Sink.create;
    if (shaping) {
        core.cb.on_shape_text_run = Sink.shape;
        core.cb.on_rasterize_glyph_by_id = Sink.rasterize;
        core.cb.on_get_ascii_table = Sink.asciiTable;
    }
    var id: u32 = 1;
    while (id <= 40) : (id += 1) {
        try core.hl.define(id, 0x202020 + id * 0x050301, if (id % 9 == 0) 0x303040 else null, null, false, 0, .{ .bold = id % 5 == 0, .italic = id % 7 == 0, .underline = id % 13 == 0 }, false);
    }
}

fn writePage(core: *Core, cells: []const BenchCell) void {
    var r: u32 = 0;
    while (r < bench_rows) : (r += 1) {
        var c: u32 = 0;
        while (c < bench_cols) : (c += 1) {
            const cell = cells[r * bench_cols + c];
            core.grid.putCellGrid(2, r, c, cell.cp, cell.hl);
        }
    }
}

const FlushShape = enum { full, scroll1, idle };

fn benchFlush(kind: Kind, shape: FlushShape, copy: bool) !void {
    const alloc = std.heap.c_allocator;
    const lines = try splitLines(alloc);
    defer alloc.free(lines);
    const pages = try alloc.alloc(BenchCell, 2 * bench_rows * bench_cols);
    defer alloc.free(pages);
    fillPage(kind, lines, 0, pages[0 .. bench_rows * bench_cols]);
    fillPage(kind, lines, 1, pages[bench_rows * bench_cols ..]);

    var core = Core.initForTest(alloc);
    defer core.deinitForTest();
    var sink = Sink{};
    const copy_buf = try alloc.alloc(c_api.Vertex, bench_cols * 6 * 4);
    defer alloc.free(copy_buf);
    if (copy) sink.copy_into = copy_buf;
    try initBenchCore(&core, &sink, true);
    var fctx = flush.FlushCtx{ .core = &core };

    writePage(&core, pages[0 .. bench_rows * bench_cols]);
    try fctx.onFlush(bench_rows + 2, bench_cols);
    if (core.flush_aborted) return error.BenchFlushAborted;

    const n = iterations(400);
    const samples = try alloc.alloc(u64, n);
    defer alloc.free(samples);
    sink.rows = 0;
    sink.verts = 0;
    shape_calls = 0;
    var total_rows: u64 = 0;
    for (0..n + 20) |i| {
        switch (shape) {
            .full => writePage(&core, pages[(i % 2) * bench_rows * bench_cols ..][0 .. bench_rows * bench_cols]),
            .scroll1 => {
                core.grid.scrollGrid(2, 0, bench_rows, 0, bench_cols, 1, 0);
                const src = pages[(i % (2 * bench_rows)) * bench_cols ..][0..bench_cols];
                for (src, 0..) |cell, c| core.grid.putCellGrid(2, bench_rows - 1, @intCast(c), cell.cp, cell.hl);
            },
            .idle => core.grid.putCellGrid(2, 10, 5, 'a' + @as(u32, @intCast(i % 2)), 0),
        }
        const rows_before = sink.rows;
        const t0 = clock.nowNs();
        try fctx.onFlush(bench_rows + 2, bench_cols);
        const t1 = clock.nowNs();
        if (core.flush_aborted) return error.BenchFlushAborted;
        if (i >= 20) {
            samples[i - 20] = @intCast(t1 - t0);
            total_rows += sink.rows - rows_before;
        }
    }
    const rows_per_flush = @as(f64, @floatFromInt(total_rows)) / @as(f64, @floatFromInt(n));
    const verts_per_flush = @as(f64, @floatFromInt(sink.verts)) / @as(f64, @floatFromInt(n + 20));
    var name_buf: [96]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "flush_{s}_{s}{s}", .{ @tagName(kind), @tagName(shape), if (copy) "_copy" else "" });
    std.debug.print("BENCH info {s} rows_per_flush={d:.1} verts_per_flush={d:.0} vertex_bytes_per_flush={d:.0} shape_calls_per_flush={d:.2}\n", .{ name, rows_per_flush, verts_per_flush, verts_per_flush * @sizeOf(c_api.Vertex), @as(f64, @floatFromInt(shape_calls)) / @as(f64, @floatFromInt(n + 20)) });
    report(name, samples, @intFromFloat(@max(1.0, rows_per_flush)), "row");
}

test "bench: flush full viewport (ascii)" {
    if (!enabled()) return error.SkipZigTest;
    try benchFlush(.ascii, .full, false);
    try benchFlush(.ascii, .full, true);
}

test "bench: flush full viewport (dense)" {
    if (!enabled()) return error.SkipZigTest;
    try benchFlush(.dense, .full, false);
}

test "bench: flush one-row scroll" {
    if (!enabled()) return error.SkipZigTest;
    try benchFlush(.ascii, .scroll1, false);
    try benchFlush(.dense, .scroll1, false);
}

test "bench: flush single dirty cell" {
    if (!enabled()) return error.SkipZigTest;
    try benchFlush(.ascii, .idle, false);
}
