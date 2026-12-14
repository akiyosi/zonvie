// windows/shader_window_device_loss — a window's chain comes back after the
// D3D11 device is lost.
//
// A recovery replaces the device and every renderer on it, so the compiled
// chains and each window's chain textures are gone with the old one. The
// assignment is the core's and outlives them: the new renderer must compile
// the chain again and draw the window through it, with no new `use`.
//
// ZONVIE_TEST_DEVICE_LOSS lets the test start a recovery on a healthy device.

const std = @import("std");
const driver = @import("../../driver.zig");
const app_log = @import("../../app_log.zig");
const common = @import("../visual/shader_window_common.zig");

const log_path = "tmp/gui_shader_window_device_loss.log";
const left_win = "vim.fn.win_getid(1)";

pub fn run(alloc: std.mem.Allocator) !void {
    var g = try common.openWithEnv(alloc, log_path, &.{.{ "ZONVIE_TEST_DEVICE_LOSS", "1" }});
    defer g.deinit();

    try g.exec("setline(1, map(range(1, 200), {_, i -> printf('%3d %s', i, repeat(nr2char(65 + i % 26), 30))}))");
    try g.exec("execute('vsplit')");
    try common.define(g, alloc, "win_tint_red");

    var before = try g.captureStable(null, 8000);
    defer before.deinit(alloc);
    try common.assign(g, alloc, log_path, "win_tint_red", left_win);
    var tinted = try g.captureStable(null, 8000);
    defer tinted.deinit(alloc);
    const f = common.frameRect(before, try common.view(alloc, log_path, before));
    const tint_px = try common.regionDiff(before, tinted, f.x0, f.y0, f.x1, f.y1);
    if (tint_px == 0) return error.WindowNotTinted;

    const mark = try app_log.lineMark(alloc, log_path);
    driver.platform.simulateDeviceLoss(g.app_pid);
    try app_log.waitAfter(alloc, log_path, "device-lost recovery attempt", mark, 10_000);
    // The new renderer has no state for the window until it reconciles.
    try common.waitChain(alloc, log_path, "chain='win_tint_red'", " attached", mark);
    var after = try g.captureStable(null, 8000);
    defer after.deinit(alloc);

    const differ = try common.regionDiff(tinted, after, f.x0, f.y0, f.x1, f.y1);
    std.debug.print(
        "[gui] device loss: the chain changed {d} px; after the recovery {d} px differ from the frame before it\n",
        .{ tint_px, differ },
    );
    if (differ != 0) {
        common.printDiffBox("frame after the recovery", tinted, after, f.x0, f.y0, f.x1, f.y1);
        return error.ChainNotRestoredAfterDeviceLoss;
    }
}
