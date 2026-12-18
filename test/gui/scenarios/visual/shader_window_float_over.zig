// visual/shader_window_float_over — a float above a window that has a chain
// keeps its own pixels.
//
// The chain's result is pasted over the window's whole rectangle, which the
// float sits inside. The float must be neither fed to the chain (it would
// come out tinted) nor lost under the paste: its rectangle has to be the
// pixels it was before the assignment, at rest and after the window under it
// scrolled.

const std = @import("std");
const common = @import("shader_window_common.zig");

const log_path = "tmp/gui_shader_window_float_over.log";
const left_win = "vim.fn.win_getid(1)";

const float_row = 3;
const float_col = 4;
const float_w = 20;
const float_h = 5;

pub fn run(alloc: std.mem.Allocator) !void {
    var g = try common.open(alloc, log_path);
    defer g.deinit();

    try g.exec("setline(1, map(range(1, 400), {_, i -> printf('%3d %s', i, repeat(nr2char(65 + i % 26), 30))}))");
    try g.exec("execute('vsplit')");
    try g.exec(std.fmt.comptimePrint(
        \\luaeval('(function() local b = vim.api.nvim_create_buf(false, true) vim.api.nvim_buf_set_lines(b, 0, -1, false, {{"FLOAT 1 abcdefghij", "FLOAT 2 klmnopqrst", "FLOAT 3 uvwxyzabcd", "FLOAT 4 efghijklmn", "FLOAT 5 opqrstuvwx"}}) vim.api.nvim_open_win(b, false, {{relative="editor", row={d}, col={d}, width={d}, height={d}, style="minimal"}}) return 1 end)()')
    , .{ float_row, float_col, float_w, float_h }));
    try g.exec("execute('1wincmd w')");
    try common.define(g, alloc, "win_tint_red");

    var before = try g.captureStable(null, 8000);
    defer before.deinit(alloc);

    try common.assign(g, alloc, log_path, "win_tint_red", left_win);
    var tinted = try g.captureStable(null, 8000);
    defer tinted.deinit(alloc);

    const geo = try common.geometry(alloc, log_path, tinted, try g.evalInt("winwidth(1)"), try g.evalInt("winheight(1)"));
    // The float's rectangle, one pixel in from each edge.
    const fx0 = geo.col(float_col) + 1;
    const fx1 = geo.col(float_col + float_w) - 1;
    const fy0 = geo.row(float_row) + 1;
    const fy1 = geo.row(float_row + float_h) - 1;
    // The same rows of the window, to the right of the float.
    const bx0 = geo.col(float_col + float_w + 2);
    const bx1 = geo.col(float_col + float_w + 10);
    if (bx1 > geo.win_w) return error.WindowTooNarrowForProbe;

    // A float the app never drew would leave both captures equal trivially.
    const float_ink = try common.regionDiff(before, tinted, fx0, fy0, fx1, fy1);
    const beside = try common.redChannelFraction(tinted, bx0, fy0, bx1, fy1);
    const float_red = try common.redChannelFraction(tinted, fx0, fy0, fx1, fy1);
    std.debug.print(
        "[gui] float over a tinted window: float rect ({d},{d})-({d},{d}) differs by {d} px; red-heavy share beside {d:.4}, inside {d:.4}\n",
        .{ fx0, fy0, fx1, fy1, float_ink, beside, float_red },
    );
    if (float_ink != 0) return error.FloatChangedUnderWindowChain;
    if (beside < 0.95) return error.WindowBesideFloatNotTinted;
    if (float_red > 0.5) return error.FloatTinted;

    var i: usize = 0;
    while (i < 5) : (i += 1) try g.remoteSend("<C-e>");
    if (try g.evalInt("line('w0')") != 6) return error.WindowDidNotScroll;
    var scrolled = try g.captureStable(null, 8000);
    defer scrolled.deinit(alloc);
    const moved = try common.regionDiff(tinted, scrolled, bx0, fy0, bx1, fy1);
    const float_after_scroll = try common.regionDiff(before, scrolled, fx0, fy0, fx1, fy1);
    std.debug.print("[gui] after 5 scrolled rows: float rect differs by {d} px ({d} px moved beside it)\n", .{ float_after_scroll, moved });
    if (moved == 0) return error.ScrollDidNotRender;
    if (float_after_scroll != 0) return error.FloatChangedAfterScroll;
}
