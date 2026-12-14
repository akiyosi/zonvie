// visual/shader_window_tab_switch — a window's chain follows its window
// across tab switches.
//
// The assignment belongs to the window id. While another tab is shown the
// window is not drawn, so its chain stops (`detached`) and nothing of it
// shows in that tab. Back in its tab the chain runs again (`attached`)
// without a new `use`, and with the other tab closed the frame is the one
// the window had before the switch.

const std = @import("std");
const common = @import("shader_window_common.zig");
const app_log = @import("../../app_log.zig");

const log_path = "tmp/gui_shader_window_tab_switch.log";
const left_win = "vim.fn.win_getid(1)";

/// The share of red-heavy pixels in the editor view of `img`.
fn redShare(alloc: std.mem.Allocator, img: common.Image) !f64 {
    const f = common.frameRect(img, try common.view(alloc, log_path, img));
    return common.redChannelFraction(img, f.x0, f.y0, f.x1, f.y1);
}

pub fn run(alloc: std.mem.Allocator) !void {
    var g = try common.open(alloc, log_path);
    defer g.deinit();

    try g.exec("execute('hi Normal guibg=#102030 guifg=#c0c0c0')");
    try g.exec("setline(1, map(range(1, 200), {_, i -> printf('%3d %s', i, repeat(nr2char(65 + i % 26), 30))}))");
    try g.exec("execute('vsplit')");
    try common.define(g, alloc, "win_tint_red");
    try common.assign(g, alloc, log_path, "win_tint_red", left_win);
    var tinted = try g.captureStable(null, 8000);
    defer tinted.deinit(alloc);
    const share_tinted = try redShare(alloc, tinted);

    // Another tab: the window is not drawn, and its chain stops.
    var mark = try app_log.lineMark(alloc, log_path);
    try g.exec("execute('tabnew')");
    try common.waitChain(alloc, log_path, "grid=", " detached", mark);
    var other = try g.captureStable(null, 8000);
    defer other.deinit(alloc);
    const share_other = try redShare(alloc, other);

    // Back in its tab: the chain runs again, with no new use().
    mark = try app_log.lineMark(alloc, log_path);
    try g.exec("execute('tabprevious')");
    try common.waitChain(alloc, log_path, "chain='win_tint_red'", " attached", mark);
    var back = try g.captureStable(null, 8000);
    defer back.deinit(alloc);
    const share_back = try redShare(alloc, back);

    // One tab again: the layout is the one the first capture had.
    try g.exec("execute('tabonly')");
    var alone = try g.captureStable(null, 8000);
    defer alone.deinit(alloc);
    const f = common.frameRect(tinted, try common.view(alloc, log_path, tinted));
    const differ = try common.regionDiff(tinted, alone, f.x0, f.y0, f.x1, f.y1);

    std.debug.print(
        "[gui] tab switch: red-heavy share {d:.4} with the chain, {d:.4} in the other tab, {d:.4} back; {d} px differ once the other tab is closed\n",
        .{ share_tinted, share_other, share_back, differ },
    );
    if (share_tinted < 0.2) return error.WindowNotTinted;
    if (share_other > 0.05) return error.ChainShowsInOtherTab;
    if (share_back < 0.2) return error.ChainLostAcrossTabSwitch;
    if (differ != 0) {
        common.printDiffBox("frame after the tab switch", tinted, alone, f.x0, f.y0, f.x1, f.y1);
        return error.FrameChangedAcrossTabSwitch;
    }
}
