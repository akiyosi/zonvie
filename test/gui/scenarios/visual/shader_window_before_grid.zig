// visual/shader_window_before_grid — a chain assigned to a window before
// the app has seen that window's grid.
//
// `vsplit | lua zonvie.shader.use(name, { win = 0 })` in one command, and the
// README's `BufWinEnter` autocmd on a new split, both reach the core before
// the redraw that places the new window. The app reads the window names when
// the assignment arrives, finds no grid for the window yet, and must read
// them again when the layout later flags that window. Each arm ends with the
// new window drawn through the chain: its pixels red-heavy, the other window
// not.
//
// The last arm does the same on an external window: a float opened on it and
// assigned in one call, while no other window has a chain, so the names the
// external surface last read are empty.

const std = @import("std");
const driver = @import("../../driver.zig");
const common = @import("shader_window_common.zig");
const app_log = @import("../../app_log.zig");

const log_path = "tmp/gui_shader_window_before_grid.log";

pub fn run(alloc: std.mem.Allocator) !void {
    var g = try common.open(alloc, log_path);
    defer g.deinit();

    try g.exec("setline(1, map(range(1, 200), {_, i -> printf('%3d %s', i, repeat(nr2char(65 + i % 26), 30))}))");
    try common.define(g, alloc, "win_tint_red");

    // One command: the split and the assignment.
    var mark = try app_log.lineMark(alloc, log_path);
    try g.exec("execute('vsplit | lua zonvie.shader.use(\"win_tint_red\", { win = 0 })')");
    try common.waitChain(alloc, log_path, "chain='win_tint_red'", " attached", mark);
    try expectLeftTinted(g, alloc, "single command");

    mark = try app_log.lineMark(alloc, log_path);
    try g.exec("execute('close')");
    try common.waitChain(alloc, log_path, "grid=", " detached", mark);

    // The README's example: assign on BufWinEnter, then open a split.
    try g.exec("execute('lua vim.api.nvim_create_autocmd(\"BufWinEnter\", { callback = function(ev) local md = vim.bo[ev.buf].filetype == \"markdown\"; zonvie.shader.use(md and \"win_tint_red\" or nil, { win = 0 }) end })')");
    mark = try app_log.lineMark(alloc, log_path);
    try g.exec("execute('vsplit gui_shader_window_before_grid.md')");
    try common.waitChain(alloc, log_path, "chain='win_tint_red'", " attached", mark);
    if (try g.evalInt("&filetype ==# 'markdown'") != 1) return error.NotMarkdown;
    try expectLeftTinted(g, alloc, "BufWinEnter");
    try hostedFloat(g, alloc);
}

/// Window 1 (the new left split) is drawn through the red chain (red channel
/// high everywhere); window 2 is not (almost no pure red: its text is not red).
fn expectLeftTinted(g: anytype, alloc: std.mem.Allocator, arm: []const u8) !void {
    var img = try g.captureStable(null, 8000);
    defer img.deinit(alloc);
    const geo = try common.geometry(alloc, log_path, img, try g.evalInt("winwidth(1)"), try g.evalInt("winheight(1)"));
    const left = (try common.winRect(g, geo, 1)).inset(2);
    const right = (try common.winRect(g, geo, 2)).inset(2);
    const left_red = try common.redChannelFraction(img, left.x0, left.y0, left.x1, left.y1);
    const right_red = try common.redFraction(img, right.x0, right.y0, @min(right.x1, common.frameRight(img, try common.view(alloc, log_path, img))), right.y1);
    std.debug.print("[gui] before grid ({s}): red-heavy share left={d:.4} right={d:.4}\n", .{ arm, left_red, right_red });
    if (left_red < 0.95) return error.WindowNotTinted;
    if (right_red > 0.05) return error.OtherWindowTinted;
}

/// A float hosted on an external window, opened and assigned in one call
/// with no chain on any other window.
fn hostedFloat(g: *driver.Gui, alloc: std.mem.Allocator) !void {
    // No window keeps a chain, and no new window is assigned one.
    try g.exec("execute('lua vim.api.nvim_clear_autocmds({ event = \"BufWinEnter\" })')");
    var mark = try app_log.lineMark(alloc, log_path);
    try g.exec("execute('close')");
    try common.waitChain(alloc, log_path, "grid=", " detached", mark);

    const before = driver.snapshotWindows(g.app_pid);
    mark = try app_log.lineMark(alloc, log_path);
    try g.exec(
        "luaeval('(function() local b = vim.api.nvim_create_buf(false, true) " ++
            "vim.api.nvim_buf_set_lines(b, 0, -1, true, {\"one one one one one one\", \"two two two two two two\", \"three three three three\"}) " ++
            "vim.g.zonvie_test_ext = vim.api.nvim_open_win(b, false, {external=true, width=40, height=12}) return 1 end)()')",
    );
    const win = try driver.waitNewWindow(g.app_pid, before.slice(), 100);
    try app_log.waitFramesAfter(alloc, log_path, app_log.any_external_surface, 2, mark, 10_000);
    var bare = try driver.captureWindowStable(alloc, win.number, 8000);
    defer bare.deinit(alloc);

    mark = try app_log.lineMark(alloc, log_path);
    try g.exec(
        "luaeval('(function() local b = vim.api.nvim_create_buf(false, true) " ++
            "local w = vim.api.nvim_open_win(b, false, {relative=\"win\", win=vim.g.zonvie_test_ext, row=2, col=3, width=10, height=2, style=\"minimal\"}) " ++
            "zonvie.shader.use(\"win_tint_red\", { win = w }) return 1 end)()')",
    );
    try common.waitChain(alloc, log_path, "chain='win_tint_red'", " attached", mark);
    var tinted = try driver.captureWindowStable(alloc, win.number, 8000);
    defer tinted.deinit(alloc);
    const box = common.changed(bare, tinted, .{ .x0 = 0, .y0 = 0, .x1 = tinted.w, .y1 = tinted.h }, 6);
    if (box.n < 200) return error.HostedFloatNotDrawn;
    const red = try common.redChannelFraction(tinted, box.x0, box.y0, box.x1, box.y1);
    std.debug.print("[gui] before grid (float on an external window): {d} px changed, red-heavy share {d:.4}\n", .{ box.n, red });
    if (red < 0.95) return error.WindowNotTinted;
}
