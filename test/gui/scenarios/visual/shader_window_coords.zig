// visual/shader_window_coords — a window chain's fragCoord and iResolution
// span the window, not the surface.
//
// The chain paints the left half of iResolution red. Assigned to the left
// split, red must fill the left half of that split (a quarter of the frame)
// and stop there. With surface coordinates it would run to the middle of the
// frame instead.

const std = @import("std");
const common = @import("shader_window_common.zig");

const log_path = "tmp/gui_shader_window_coords.log";
const left_win = "vim.fn.win_getid(1)";

pub fn run(alloc: std.mem.Allocator) !void {
    var g = try common.open(alloc, log_path);
    defer g.deinit();

    try g.exec("execute('vsplit')");
    try g.exec("execute('wincmd l')");
    try common.define(g, alloc, "win_left_half_red");
    try common.assign(g, alloc, log_path, "win_left_half_red", left_win);

    var img = try g.captureStable(null, 8000);
    defer img.deinit(alloc);
    const geo = try common.geometry(alloc, log_path, img, try g.evalInt("winwidth(1)"), try g.evalInt("winheight(1)"));
    const y0 = @max(img.h / 8, geo.top);
    const y1 = geo.top + geo.win_h;

    const v = try common.view(alloc, log_path, img);
    const left = try common.redFraction(img, v.x0, y0, common.fx(img, 0.20), y1);
    const middle = try common.redFraction(img, common.fx(img, 0.30), y0, common.fx(img, 0.45), y1);
    const right = try common.redFraction(img, common.fx(img, 0.50), y0, v.x1, y1);
    std.debug.print("[gui] window coords: red share 0-20% {d:.4}, 30-45% {d:.4}, right half {d:.4}\n", .{ left, middle, right });
    if (left <= 0.95) return error.RedMissingFromWindowLeftHalf;
    if (middle != 0) return error.RedPastWindowMiddle;
    if (right != 0) return error.RedOutsideWindow;
}
