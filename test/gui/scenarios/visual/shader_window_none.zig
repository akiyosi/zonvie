// visual/shader_window_none — a session without a window assignment does no
// window-chain work, and an assignment that was removed leaves none behind.
//
// Defining chains is not assigning them: until `use(name, { win })` the app
// must log no `[WindowChain]` line at all. One assignment makes that
// window's textures once; removing it logs one `detached` and puts back the
// frame the session drew before.

const std = @import("std");
const common = @import("shader_window_common.zig");

const log_path = "tmp/gui_shader_window_none.log";
const left_win = "vim.fn.win_getid(1)";

pub fn run(alloc: std.mem.Allocator) !void {
    var g = try common.open(alloc, log_path);
    defer g.deinit();

    try g.exec("setline(1, map(range(1, 200), {_, i -> printf('%3d %s', i, repeat(nr2char(65 + i % 26), 30))}))");
    try g.exec("execute('vsplit')");
    try common.define(g, alloc, "win_tint_red");
    try common.define(g, alloc, "win_identity");

    var before = try g.captureStable(null, 8000);
    defer before.deinit(alloc);
    const early = try common.countChainLines(alloc, log_path, "grid=");
    if (early != 0) {
        std.debug.print("[gui] {d} [WindowChain] lines before any assignment\n", .{early});
        return error.WindowChainWorkWithoutAssignment;
    }

    try common.assign(g, alloc, log_path, "win_tint_red", left_win);
    var tinted = try g.captureStable(null, 8000);
    defer tinted.deinit(alloc);
    const f = common.frameRect(before, try common.view(alloc, log_path, before));
    if (try common.regionDiff(before, tinted, f.x0, f.y0, common.fx(before, 0.45), f.y1) == 0) return error.WindowNotTinted;

    try common.unassign(g, alloc, log_path, left_win);
    var after = try g.captureStable(null, 8000);
    defer after.deinit(alloc);

    const detached = try common.countChainLines(alloc, log_path, " detached");
    const textures = try common.countChainLines(alloc, log_path, " textures ");
    const left_over = try common.regionDiff(before, after, f.x0, f.y0, f.x1, f.y1);
    std.debug.print("[gui] window chain removed: detached={d} textures={d}; {d} px differ from before the assignment\n", .{ detached, textures, left_over });
    if (detached != 1) return error.DetachedLineCount;
    if (textures != 1) return error.TextureCreationCount;
    if (left_over != 0) {
        common.printDiffBox("frame not restored", before, after, f.x0, f.y0, f.x1, f.y1);
        return error.FrameNotRestored;
    }
}
