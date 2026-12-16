// visual/shader_window_extwin_animation — a chain that reads iTime, assigned
// to an external window, keeps that window presenting frames with no input,
// and only while it is assigned.
//
// An idle external window redraws no row, so every frame of the animation is
// one the window presents with nothing of its own changed. The frames are
// counted from the app's `[trace] event=frame_done` lines, and the pixels
// are checked too: win_prev_probe's counter block reaches magenta only after
// four frames of the chain's own output have reached the window.
//
// The cursor stays in the main window, so no cursor redraw carries the
// external window's frames.

const std = @import("std");
const builtin = @import("builtin");
const driver = @import("../../driver.zig");
const app_log = @import("../../app_log.zig");
const gui_io = @import("../../gui_io.zig");
const common = @import("shader_window_common.zig");

const log_path = "tmp/gui_shader_window_extwin_animation.log";
const ext_win = "vim.g.zonvie_test_ext";
const window_ms: u64 = 1500;
/// Frames an animating window must complete over `window_ms`. The slowest CI
/// runner presents an animated window chain about 27 times a second, 40
/// frames over the window: a quarter of that still tells an animation from
/// the few frames a stalled one leaves.
const min_animating: usize = 10;
/// Frames an idle window may complete over `window_ms`.
const max_idle: usize = 3;

/// Frames the external window completes over `ms` with nothing sent to it.
fn framesOver(alloc: std.mem.Allocator, ms: u64) !usize {
    const mark = try app_log.lineMark(alloc, log_path);
    gui_io.sleepNs(ms * std.time.ns_per_ms);
    return app_log.externalFramesAfter(alloc, log_path, mark);
}

/// The width and height of the last `[WindowChain] ... textures <w>x<h>` line.
fn lastTextures(alloc: std.mem.Allocator) ![2]usize {
    const lines = try app_log.linesAfter(alloc, log_path, " textures ", 0);
    defer alloc.free(lines);
    var it = std.mem.splitBackwardsScalar(u8, std.mem.trimEnd(u8, lines, "\n"), '\n');
    const line = it.next() orelse return error.LogLineMissing;
    const at = std.mem.indexOf(u8, line, " textures ") orelse return error.LogLineMissing;
    var nums = std.mem.splitScalar(u8, std.mem.trim(u8, line[at + " textures ".len ..], " \r"), 'x');
    const w = try std.fmt.parseInt(usize, nums.next() orelse return error.TexturesLineUnparsable, 10);
    const h = try std.fmt.parseInt(usize, nums.next() orelse return error.TexturesLineUnparsable, 10);
    return .{ w, h };
}

pub fn run(alloc: std.mem.Allocator) !void {
    var g = try common.open(alloc, log_path);
    defer g.deinit();
    try common.define(g, alloc, "win_prev_probe");

    const before = driver.snapshotWindows(g.app_pid);
    const mark = try app_log.lineMark(alloc, log_path);
    try g.exec(
        "luaeval('(function() local b = vim.api.nvim_create_buf(false, true) " ++
            "vim.api.nvim_buf_set_lines(b, 0, -1, true, {\"one one one one one one\", \"two two two two two two\", \"three three three three\"}) " ++
            "vim.g.zonvie_test_ext = vim.api.nvim_open_win(b, false, {external=true, width=40, height=12}) return 1 end)()')",
    );
    const win = try driver.waitNewWindow(g.app_pid, before.slice(), 100);
    try app_log.waitFramesAfter(alloc, log_path, app_log.any_external_surface, 2, mark, 10_000);
    {
        var settled = try driver.captureWindowStable(alloc, win.number, 8000);
        settled.deinit(alloc);
    }
    if (try g.evalInt("win_getid() != g:zonvie_test_ext") != 1) return error.CursorInExternalWindow;

    // Gate: without the chain the window is idle.
    const idle = try framesOver(alloc, window_ms);

    try common.assign(g, alloc, log_path, "win_prev_probe", ext_win);
    gui_io.sleepNs(300 * std.time.ns_per_ms);
    const assigned = try framesOver(alloc, window_ms);

    // The chain's output stands still once the counter has risen, while its
    // frames keep coming.
    var fed = try driver.captureWindowStable(alloc, win.number, 8000);
    defer fed.deinit(alloc);
    const tex = try lastTextures(alloc);
    if (tex[1] > fed.h) return error.CaptureSmallerThanGrid;
    // macOS: the grid is at the bottom of the OS window, under a title bar.
    // Linux and Windows: the capture starts at the grid's top.
    const grid_bottom = if (builtin.os.tag == .macos) fed.h else tex[1];
    // The counter block is the grid's lower-left 32 px; the OS may round
    // that corner off, so not all of it shows.
    const block: common.Rect = .{ .x0 = 0, .y0 = grid_bottom -| 40, .x1 = @min(fed.w, 96), .y1 = grid_bottom };
    const risen = common.find(fed, block, common.isMagenta).n;

    try common.unassign(g, alloc, log_path, ext_win);
    // A draw loop parks after its idle count; give it that long.
    gui_io.sleepNs(1000 * std.time.ns_per_ms);
    const removed = try framesOver(alloc, window_ms);

    std.debug.print(
        "[gui] external window frames over {d}ms: idle={d} assigned={d} removed={d}; counter block magenta {d} of {d} px (chain textures {d}x{d})\n",
        .{ window_ms, idle, assigned, removed, risen, 32 * 32, tex[0], tex[1] },
    );
    if (idle > max_idle) return error.IdleExternalWindowKeptDrawing;
    if (assigned < min_animating) return error.ExternalWindowChainNotAnimating;
    if (risen < 32 * 32 / 2) return error.ExternalWindowChainFramesNotShown;
    if (removed > max_idle) return error.AnimationKeptRunningAfterRemoval;
}
