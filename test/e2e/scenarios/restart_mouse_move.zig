// restart_mouse_move — with 'mousemoveevent' on, the first motion after
// :restart reaches the new server even on the cell last sent to the old one.
//
// The core drops a move that repeats the last cell, and the new server's grid
// ids start over, so the same (grid, row, col) names a cell it has not seen.
// Neither does a motion between the two sessions, which no server hears.

const std = @import("std");
const zc = @import("zonvie_core");
const Harness = @import("../harness.zig").Harness;

const count_moves = "lua vim.o.mousemoveevent = true vim.g.mmn = 0 " ++
    "vim.keymap.set('n', '<MouseMove>', function() vim.g.mmn = vim.g.mmn + 1 end)";

pub fn run(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{});
    defer h.deinit();
    try h.waitRowText(h.winGrid(), 0, "", h.opts.timeout_ms);

    try h.command(count_moves);
    try h.waitLua("vim.g.mmn", "0", h.opts.timeout_ms);
    const grid = h.winGrid();
    try expectFirstMove(h, grid);

    // waitLua wrote to the buffer; :restart refuses to drop a modified one.
    try h.command("set nomodified");
    const flush_before = h.flush_seq.load(.seq_cst);
    try h.command("restart");
    try h.waitUntil(@as(struct { u64, i64 }, .{ flush_before, grid }), struct {
        fn check(ctx: struct { u64, i64 }, hh: *Harness) bool {
            // The pointer keeps moving on the cell until the new server is there.
            if (hh.core.transport_kind != .socket) hh.core.sendMouseMove("", ctx[1], 3, 4);
            return hh.core.transport_kind == .socket and hh.flush_seq.load(.seq_cst) > ctx[0];
        }
    }.check, h.opts.timeout_ms);
    // The restarted server is not the harness's child.
    defer h.command("qa!") catch {};

    try h.command(count_moves);
    try h.waitLua("vim.g.mmn", "0", h.opts.timeout_ms);
    if (h.winGrid() != grid) return error.GridIdNotReused;
    try expectFirstMove(h, grid);
}

/// One move on (3, 4), once the core has the option, reaches the server.
fn expectFirstMove(h: *Harness, grid: i64) !void {
    try waitOption(h);
    h.core.sendMouseMove("", grid, 3, 4);
    try h.waitLua("vim.g.mmn", "1", h.opts.timeout_ms);
}

fn waitOption(h: *Harness) !void {
    try h.waitUntil({}, struct {
        fn check(_: void, hh: *Harness) bool {
            return hh.core.grid.mouse_move_event.load(.acquire);
        }
    }.check, h.opts.timeout_ms);
}
