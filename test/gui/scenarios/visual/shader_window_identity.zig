// visual/shader_window_identity — a window drawn through a chain that
// returns its input is the window drawn without one, pixel for pixel.
//
// This pins the window texture's coordinate space: texel (x, y) of what the
// chain reads is the frame's pixel at the window's origin plus (x, y), at
// rest and after the window scrolled. A texture that was offset, scaled or
// drawn from stale rows would show as a difference here.

const std = @import("std");
const common = @import("shader_window_common.zig");

const log_path = "tmp/gui_shader_window_identity.log";
const left_win = "vim.fn.win_getid(1)";

pub fn run(alloc: std.mem.Allocator) !void {
    var g = try common.open(alloc, log_path);
    defer g.deinit();

    // Every line differs across its width, so a shifted row cannot hide.
    try g.exec("setline(1, map(range(1, 400), {_, i -> printf('%3d %s', i, repeat(nr2char(65 + i % 26), 30))}))");
    try g.exec("execute('vsplit')");
    try g.exec("execute('wincmd l')");
    try g.exec("execute('normal! 40Gzt')");
    try g.exec("execute('wincmd h')");
    try common.define(g, alloc, "win_identity");

    var plain = try g.captureStable(null, 8000);
    defer plain.deinit(alloc);

    try common.assign(g, alloc, log_path, "win_identity", left_win);
    var chained = try g.captureStable(null, 8000);
    defer chained.deinit(alloc);

    const title = plain.h / 8;
    const right = common.frameRight(plain);
    const at_rest = try common.regionDiff(plain, chained, 0, title, right, plain.h);
    std.debug.print("[gui] window identity at rest: {d} px differ\n", .{at_rest});
    if (at_rest != 0) {
        common.printDiffBox("frame at rest", plain, chained, 0, title, right, plain.h);
        return error.IdentityChainChangedFrame;
    }

    var i: usize = 0;
    while (i < 10) : (i += 1) try g.remoteSend("<C-e>");
    if (try g.evalInt("line('w0')") != 11) return error.WindowDidNotScroll;
    var scrolled_chained = try g.captureStable(null, 8000);
    defer scrolled_chained.deinit(alloc);
    // A scroll the capture never saw would make the last comparison vacuous.
    const moved = try common.regionDiff(chained, scrolled_chained, 0, title, common.fx(plain, 0.45), plain.h);
    if (moved == 0) return error.ScrollDidNotRender;

    try common.unassign(g, alloc, log_path, left_win);
    var scrolled_plain = try g.captureStable(null, 8000);
    defer scrolled_plain.deinit(alloc);

    const after_scroll = try common.regionDiff(scrolled_chained, scrolled_plain, 0, title, right, plain.h);
    std.debug.print("[gui] window identity after 10 scrolled rows: {d} px differ ({d} px moved by the scroll)\n", .{ after_scroll, moved });
    if (after_scroll != 0) {
        common.printDiffBox("scrolled frame", scrolled_chained, scrolled_plain, 0, title, right, plain.h);
        return error.IdentityChainChangedScrolledFrame;
    }
}
