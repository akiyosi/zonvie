// visual/shader_window_over_limit — a surface with more layers than the
// window stage plans draws without its window chains, and says so.
//
// The stage plans at most 128 layers of a surface
// (frontend_rules.window_stage_layers_max), the same on every frontend. One
// window with a chain and 128 floats are past that: the window is drawn
// plain, the log holds the core's one line for it, and with the floats
// closed the chain runs again.

const std = @import("std");
const common = @import("shader_window_common.zig");
const app_log = @import("../../app_log.zig");

const log_path = "tmp/gui_shader_window_over_limit.log";

const open_floats =
    "execute('lua local b = vim.api.nvim_create_buf(false, true) local ws = {} " ++
    "for i = 1, 128 do ws[i] = vim.api.nvim_open_win(b, false, { relative = \"editor\", " ++
    "row = i % 8, col = i % 16, width = 1, height = 1, focusable = false, style = \"minimal\" }) end " ++
    "vim.g.zonvie_test_floats = ws')";
const close_floats =
    "execute('lua for _, w in ipairs(vim.g.zonvie_test_floats) do vim.api.nvim_win_close(w, true) end')";

/// The share of red-heavy pixels in the editor view of `img`.
fn redShare(alloc: std.mem.Allocator, img: common.Image) !f64 {
    const f = common.frameRect(img, try common.view(alloc, log_path, img));
    return common.redChannelFraction(img, f.x0, f.y0, f.x1, f.y1);
}

pub fn run(alloc: std.mem.Allocator) !void {
    var g = try common.open(alloc, log_path);
    defer g.deinit();

    try g.exec("execute('hi Normal guibg=#102030 guifg=#c0c0c0')");
    try g.exec("execute('hi NormalFloat guibg=#102030 guifg=#c0c0c0')");
    try g.exec("setline(1, map(range(1, 200), {_, i -> printf('%3d %s', i, repeat(nr2char(65 + i % 26), 30))}))");
    try common.define(g, alloc, "win_tint_red");
    try common.assign(g, alloc, log_path, "win_tint_red", "vim.fn.win_getid(1)");
    var tinted = try g.captureStable(null, 8000);
    defer tinted.deinit(alloc);
    const share_tinted = try redShare(alloc, tinted);

    const mark = try app_log.lineMark(alloc, log_path);
    try g.exec(open_floats);
    try common.waitChain(alloc, log_path, "stage_layers: ", " over the limit of 128; drawn without window chains", mark);
    var over = try g.captureStable(null, 8000);
    defer over.deinit(alloc);
    const share_over = try redShare(alloc, over);
    const lines = try common.countChainLines(alloc, log_path, "stage_layers: ");

    try g.exec(close_floats);
    var back = try g.captureStable(null, 8000);
    defer back.deinit(alloc);
    const f = common.frameRect(tinted, try common.view(alloc, log_path, tinted));
    const differ = try common.regionDiff(tinted, back, f.x0, f.y0, f.x1, f.y1);

    std.debug.print(
        "[gui] over the stage's layer limit: red-heavy share {d:.4} with the chain, {d:.4} past the limit ({d} log line); {d} px differ once back under it\n",
        .{ share_tinted, share_over, lines, differ },
    );
    if (share_tinted < 0.2) return error.WindowNotTinted;
    if (share_over > 0.05) return error.ChainRanPastTheLimit;
    // Logged once for the whole time the surface is past the limit.
    if (lines != 1) return error.LimitLineCount;
    if (differ != 0) {
        common.printDiffBox("frame back under the limit", tinted, back, f.x0, f.y0, f.x1, f.y1);
        return error.ChainNotRestoredUnderTheLimit;
    }
}
