// visual/shader_window_tint — a chain assigned to one split recolours that
// split and nothing else.
//
// The left window gets a chain that forces red to 1. Its pixels must all be
// red-heavy; the right window, both statuslines and the command line must be
// the pixels they were before the assignment, because a window chain reads
// and writes its own window only.

const std = @import("std");
const common = @import("shader_window_common.zig");

const log_path = "tmp/gui_shader_window_tint.log";
const left_win = "vim.fn.win_getid(1)";

pub fn run(alloc: std.mem.Allocator) !void {
    var g = try common.open(alloc, log_path);
    defer g.deinit();

    try g.exec("setline(1, map(range(1, 200), {_, i -> printf('%3d %s', i, repeat(nr2char(65 + i % 26), 30))}))");
    try g.exec("execute('vsplit')");
    try g.exec("execute('wincmd l')");
    try common.define(g, alloc, "win_tint_red");

    var before = try g.captureStable(null, 8000);
    defer before.deinit(alloc);

    try common.assign(g, alloc, log_path, "win_tint_red", left_win);
    var after = try g.captureStable(null, 8000);
    defer after.deinit(alloc);

    const geo = try common.geometry(alloc, log_path, after, try g.evalInt("winwidth(1)"), try g.evalInt("winheight(1)"));
    const f = common.frameRect(after, try common.view(alloc, log_path, after));
    const win_bottom = geo.top + geo.win_h;

    const red = try common.redChannelFraction(after, f.x0, @max(f.y0, geo.top), common.fx(after, 0.45), win_bottom);
    const right = try common.regionDiff(before, after, common.fx(after, 0.55), f.y0, f.x1, f.y1);
    // Everything under the window's last row: both statuslines and the
    // command line, across the whole width.
    if (f.y1 -| win_bottom < @as(usize, @intFromFloat(geo.cell_h))) return error.NoRowsBelowWindow;
    const bottom_rows = try common.regionDiff(before, after, f.x0, win_bottom, f.x1, f.y1);
    // A tint that reached nothing would pass both "unchanged" checks.
    const left_changed = try common.regionDiff(before, after, f.x0, @max(f.y0, geo.top), common.fx(after, 0.45), win_bottom);
    std.debug.print(
        "[gui] window tint: red-heavy share of the left window {d:.4}; changed px left={d} right={d} bottom rows={d}\n",
        .{ red, left_changed, right, bottom_rows },
    );
    if (red < 0.95) return error.WindowNotTinted;
    if (left_changed == 0) return error.WindowNotTinted;
    if (right != 0) return error.OtherWindowChanged;
    if (bottom_rows != 0) return error.StatuslineOrCmdlineChanged;
}
