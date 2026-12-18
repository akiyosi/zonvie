// visual/shader_window_below_msg — the whole-surface chain's iBelowFloats
// keeps the message grid where it lies over a window that has a chain.
//
// iBelowFloats holds every layer that is not a float, the message grid
// included. A window chain's result is pasted over its window's rect of
// that picture, so a layer above the window must be drawn again there, or
// the paste hides it. The surface chain here returns iBelowFloats, the left
// split is tinted red, and a message of several lines (on a dark green
// MsgArea) rises over both splits: its rows must be as green over the
// tinted split as over the plain one.
//
// Neovim answers no request at the hit-enter prompt, so everything is set
// up before the message and only captures follow it.

const std = @import("std");
const driver = @import("../../driver.zig");
const app_log = @import("../../app_log.zig");
const gui_io = @import("../../gui_io.zig");
const common = @import("shader_window_common.zig");

const log_path = "tmp/gui_shader_window_below_msg.log";

fn isMsgGreen(r: u8, g: u8, b: u8) bool {
    return g > 50 and r < 10 and b < 10;
}

pub fn run(alloc: std.mem.Allocator) !void {
    var g = try common.open(alloc, log_path);
    defer g.deinit();

    try g.exec("execute('set laststatus=0')");
    try g.exec("execute('hi Normal guibg=#102030 guifg=#c0c0c0')");
    try g.exec("execute('hi MsgArea guibg=#004000 guifg=#ffffff')");
    try g.exec("setline(1, map(range(1, 100), {_, i -> printf('%3d %s', i, repeat(nr2char(65 + i % 26), 30))}))");
    try g.exec("execute('vsplit')");
    try common.define(g, alloc, "win_tint_red");
    try common.define(g, alloc, "win_below_probe");
    try common.assign(g, alloc, log_path, "win_tint_red", "vim.fn.win_getid(1)");
    const mark = try app_log.lineMark(alloc, log_path);
    try g.exec("execute('lua zonvie.shader.use(\"win_below_probe\")')");
    try app_log.waitAfter(alloc, log_path, "[CustomShader] active chain -> 'win_below_probe'", mark, 10_000);

    // Where the two splits are, from Neovim and the app's own geometry, read
    // while Neovim still answers: the columns of each, two cells in from
    // its edges, down to the bottom of the view (the message rises from
    // there).
    const cols = try g.evalInt("winwidth(1)");
    const rows = try g.evalInt("winheight(1)");
    var before = try driver.capture.captureMainWindow(alloc, g.app_pid, null);
    defer before.deinit(alloc);
    const geo = try common.geometry(alloc, log_path, before, cols, rows);
    const v = try common.view(alloc, log_path, before);
    const tinted_win = try common.winRect(g, geo, 1);
    const plain_win = try common.winRect(g, geo, 2);
    const margin = geo.widthPx(2);
    if (tinted_win.x1 <= tinted_win.x0 + 2 * margin or plain_win.x1 <= plain_win.x0 + 2 * margin) return error.GeometryUnusable;
    const plain_cols: common.Rect = .{ .x0 = plain_win.x0 + margin, .y0 = v.y0, .x1 = @min(plain_win.x1 - margin, before.w), .y1 = v.y1 };

    try g.remoteSend(":echo \"m1\\nm2\\nm3\\nm4\\nm5\\nm6\"<CR>");
    // Leave the prompt whatever the checks below decide.
    defer g.remoteSend("<CR>") catch {};

    // The message is drawn when two captures in a row show the same green
    // rows over the plain split, at least four cell rows of them: the idle
    // command line is one green row (MsgArea) before the message rises, and
    // the message is six lines and a prompt. Neovim answers nothing at the
    // prompt, so the captures are the only signal.
    const message_min_h: usize = @intFromFloat(@round(4 * geo.cell_h));
    var img = try driver.capture.captureMainWindow(alloc, g.app_pid, null);
    defer img.deinit(alloc);
    var over_plain = common.find(img, plain_cols, isMsgGreen);
    var timer = gui_io.Timer.start();
    while (true) {
        gui_io.sleepNs(50 * std.time.ns_per_ms);
        const next = try driver.capture.captureMainWindow(alloc, g.app_pid, null);
        const found = common.find(next, plain_cols, isMsgGreen);
        const settled = found.n != 0 and found.height() >= message_min_h and
            found.n == over_plain.n and found.y0 == over_plain.y0 and found.y1 == over_plain.y1;
        img.deinit(alloc);
        img = next;
        over_plain = found;
        if (settled) break;
        if (timer.read() / std.time.ns_per_ms >= 10_000) {
            std.debug.print("[gui] no settled message over the plain split: {d} green px, {d} px high (at least {d} wanted)\n", .{ found.n, found.height(), message_min_h });
            return error.MessageNotDrawn;
        }
    }

    // All but its last row, which is the command line under both windows.
    const rows_y1 = over_plain.y1 - over_plain.height() / 4;
    const plain: common.Rect = .{ .x0 = plain_cols.x0, .y0 = over_plain.y0, .x1 = plain_cols.x1, .y1 = rows_y1 };
    const tinted: common.Rect = .{ .x0 = tinted_win.x0 + margin, .y0 = over_plain.y0, .x1 = tinted_win.x1 - margin, .y1 = rows_y1 };
    const green_plain = common.find(img, plain, isMsgGreen).n;
    const green_tinted = common.find(img, tinted, isMsgGreen).n;
    std.debug.print(
        "[gui] message rows y={d}..{d} in iBelowFloats: {d} green px over the plain split, {d} over the tinted one\n",
        .{ over_plain.y0, rows_y1, green_plain, green_tinted },
    );
    if (green_tinted * 10 < green_plain * 9) return error.MessageMissingOverChainedWindow;
}
