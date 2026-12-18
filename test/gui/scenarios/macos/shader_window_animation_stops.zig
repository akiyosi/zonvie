// shader_window_animation_stops — a window chain that reads iTime keeps the
// every-vsync draw loop alive only while a window on screen draws through it.
//
// With no whole-surface chain, the loop has to run while the chain is
// assigned to a split, stop when the assignment is removed, and stop when
// the assigned window is in a tab that is not shown: a hidden window draws
// nothing, so nothing of it can animate.
//
// macOS-only: counts the main renderer's `[draw] draw(in:) called` lines.

const std = @import("std");
const app_log = @import("../../app_log.zig");
const gui_io = @import("../../gui_io.zig");
const common = @import("../visual/shader_window_common.zig");

const log_path = "tmp/gui_shader_window_animation_stops.log";
const window_ms: u64 = 1500;
const left_win = "vim.fn.win_getid(1)";

fn drawsOver(alloc: std.mem.Allocator, ms: u64) !usize {
    const t0 = try app_log.nowMs(alloc, log_path);
    gui_io.sleepNs(ms * std.time.ns_per_ms);
    return app_log.countLinesSince(alloc, log_path, app_log.main_draw_marker, t0);
}

pub fn run(alloc: std.mem.Allocator) !void {
    var g = try common.open(alloc, log_path);
    defer g.deinit();
    try g.exec("execute('set laststatus=0')");
    try g.exec("execute('vsplit')");
    try common.defineFrom(g, alloc, "anim", "test/gui/fixtures/shaders/animated_probe.glsl", "");

    // Gate: without the assignment the window is idle.
    gui_io.sleepNs(1000 * std.time.ns_per_ms);
    const before = try drawsOver(alloc, window_ms);

    try common.assign(g, alloc, log_path, "anim", left_win);
    gui_io.sleepNs(300 * std.time.ns_per_ms);
    const assigned = try drawsOver(alloc, window_ms);

    try common.unassign(g, alloc, log_path, left_win);
    // The loop parks after its idle count; give it that long.
    gui_io.sleepNs(1000 * std.time.ns_per_ms);
    const removed = try drawsOver(alloc, window_ms);

    try common.assign(g, alloc, log_path, "anim", left_win);
    gui_io.sleepNs(300 * std.time.ns_per_ms);
    const reassigned = try drawsOver(alloc, window_ms);
    // The assigned window leaves the screen with its tab.
    const mark = try app_log.lineMark(alloc, log_path);
    try g.exec("execute('tabnew')");
    try common.waitChain(alloc, log_path, "grid=", " detached", mark);
    gui_io.sleepNs(1000 * std.time.ns_per_ms);
    const hidden = try drawsOver(alloc, window_ms);

    std.debug.print(
        "[gui] main draws over {d}ms: before={d} assigned={d} removed={d} assigned again={d} in a hidden tab={d}\n",
        .{ window_ms, before, assigned, removed, reassigned, hidden },
    );
    if (before > 3) return error.IdleWindowKeptDrawing;
    if (assigned < 20 or reassigned < 20) return error.WindowChainNotAnimating;
    if (removed > 3) return error.AnimationKeptRunningAfterRemoval;
    if (hidden > 3) return error.AnimationKeptRunningForHiddenWindow;
}
