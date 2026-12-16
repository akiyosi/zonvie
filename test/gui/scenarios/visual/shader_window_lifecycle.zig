// visual/shader_window_lifecycle — a window's chain follows the window
// through a resize, a change of chain, its close and a server restart, and
// its previous frame is that window's own.
//
// The app makes a window's textures when the chain is attached and when the
// window's size changes, and at no other time: each making is one
// `[WindowChain] ... textures` line.

const std = @import("std");
const builtin = @import("builtin");
const app_log = @import("../../app_log.zig");
const gui_io = @import("../../gui_io.zig");
const common = @import("shader_window_common.zig");

const Image = common.Image;

const log_path = "tmp/gui_shader_window_lifecycle.log";
const left_win = "vim.fn.win_getid(1)";

fn isRedHeavy(r: u8, _: u8, _: u8) bool {
    return r > 215;
}

fn redShare(img: Image, rect: common.Rect) f64 {
    const area = (rect.x1 - rect.x0) * (rect.y1 - rect.y0);
    if (area == 0) return 0;
    return @as(f64, @floatFromInt(common.find(img, rect, isRedHeavy).n)) / @as(f64, @floatFromInt(area));
}

fn textures(alloc: std.mem.Allocator) !usize {
    return common.countChainLines(alloc, log_path, " textures ");
}

/// Magenta column runs along the pixel row `y` over [x0, x1), and where the
/// first starts.
fn columnRuns(img: Image, y: usize, x0: usize, x1: usize) struct { count: usize, first_x: usize } {
    var count: usize = 0;
    var first_x: usize = 0;
    var inside = false;
    var x = x0;
    while (x < @min(x1, img.w)) : (x += 1) {
        const i = (y * img.w + x) * 4;
        const hit = common.isMagenta(img.rgba[i], img.rgba[i + 1], img.rgba[i + 2]);
        if (hit and !inside) {
            if (count == 0) first_x = x;
            count += 1;
        }
        inside = hit;
    }
    return .{ .count = count, .first_x = first_x };
}

/// What win_prev_probe shows in the window at `rect`: the counter block
/// risen to magenta, and one column where the shader draws it.
fn checkPrevFrame(img: Image, rect: common.Rect, label: []const u8) !void {
    const block: common.Rect = .{ .x0 = rect.x0 + 4, .y0 = rect.y1 - 28, .x1 = rect.x0 + 28, .y1 = rect.y1 - 4 };
    const risen = common.find(img, block, common.isMagenta).n;
    const block_area = (block.x1 - block.x0) * (block.y1 - block.y0);
    const cols = columnRuns(img, rect.y0 + (rect.y1 - rect.y0) / 4, rect.x0, rect.x1);
    std.debug.print(
        "[gui] previous frame {s}: counter block magenta {d} of {d} px; {d} column(s), first at window x={d}\n",
        .{ label, risen, block_area, cols.count, cols.first_x -| rect.x0 },
    );
    if (risen != block_area) return error.PreviousFrameNotOwnOutput;
    if (cols.count != 1) return error.PreviousFrameFromAnotherSize;
    if (cols.first_x != rect.x0 + 96) return error.PreviousFrameFromAnotherSize;
}

pub fn run(alloc: std.mem.Allocator) !void {
    var g = try common.open(alloc, log_path);
    defer g.deinit();

    try g.exec("execute('hi Normal guibg=#000000 guifg=#808080')");
    try g.exec("setline(1, map(range(1, 200), {_, i -> printf('%3d %s', i, repeat(nr2char(65 + i % 26), 30))}))");
    try g.exec("execute('vsplit')");
    try common.define(g, alloc, "win_tint_red");
    try common.define(g, alloc, "win_left_half_red");
    try common.define(g, alloc, "win_prev_probe");

    // Assigned: the tint fills the window.
    try common.assign(g, alloc, log_path, "win_tint_red", left_win);
    var assigned = try g.captureStable(null, 8000);
    defer assigned.deinit(alloc);
    const cols_before = try g.evalInt("winwidth(1)");
    const geo = try common.geometry(alloc, log_path, assigned, cols_before, try g.evalInt("winheight(1)"));
    const wide = try common.winRect(g, geo, 1);
    const made_at_assign = try textures(alloc);
    if (made_at_assign != 1) return error.TexturesNotMadeOnce;
    if (redShare(assigned, wide.inset(1)) < 0.95) return error.WindowNotTinted;

    // Resized: textures once more, and the tint ends where the window does.
    var mark = try app_log.lineMark(alloc, log_path);
    try g.exec("execute('vertical resize -10')");
    try common.waitChain(alloc, log_path, "grid=", " textures ", mark);
    var resized = try g.captureStable(null, 8000);
    defer resized.deinit(alloc);
    const narrow = try common.winRect(g, geo, 1);
    const made_at_resize = try textures(alloc);
    // The columns the window gave up, less the separator's.
    const given_up: common.Rect = .{ .x0 = narrow.x1 + geo.widthPx(2), .y0 = wide.y0, .x1 = wide.x1, .y1 = wide.y1 };
    const narrow_red = redShare(resized, narrow.inset(1));
    const given_up_red = redShare(resized, given_up);
    std.debug.print(
        "[gui] resize {d} -> {d} columns: textures lines {d} -> {d}; red-heavy share inside {d:.4}, in the columns given up {d:.4}\n",
        .{ cols_before, try g.evalInt("winwidth(1)"), made_at_assign, made_at_resize, narrow_red, given_up_red },
    );
    if (try g.evalInt("winwidth(1)") != cols_before - 10) return error.WindowDidNotResize;
    if (made_at_resize != made_at_assign + 1) return error.TexturesNotRemadeOnResize;
    if (narrow_red < 0.95) return error.TintDidNotFollowResize;
    if (given_up_red > 0.5) return error.TintLeftBehind;

    // Another chain on the same window: attached, with no textures made.
    try common.assign(g, alloc, log_path, "win_left_half_red", left_win);
    var replaced = try g.captureStable(null, 8000);
    defer replaced.deinit(alloc);
    const half = narrow.x0 + (narrow.x1 - narrow.x0) / 2;
    const first_half = try common.redFraction(replaced, narrow.x0 + 1, narrow.y0 + 1, half - 2, narrow.y1 - 1);
    const second_half = try common.redFraction(replaced, half + 2, narrow.y0 + 1, narrow.x1 - 1, narrow.y1 - 1);
    const made_at_replace = try textures(alloc);
    std.debug.print(
        "[gui] chain replaced: textures lines {d}; pure red share of the first half {d:.4}, the second {d:.4}\n",
        .{ made_at_replace, first_half, second_half },
    );
    if (made_at_replace != made_at_resize) return error.TexturesRemadeOnChainChange;
    if (first_half < 0.99 or second_half > 0.01) return error.ReplacementChainNotDrawn;

    // Closed: detached, and nothing of the chain is left on screen.
    mark = try app_log.lineMark(alloc, log_path);
    try g.exec("execute('1close')");
    try common.waitChain(alloc, log_path, "grid=", " detached", mark);
    var closed = try g.captureStable(null, 8000);
    defer closed.deinit(alloc);
    const red_after_close = common.find(closed, common.frameRect(closed, try common.view(alloc, log_path, closed)), common.isRed).n;
    std.debug.print("[gui] window closed: {d} pure red px\n", .{red_after_close});
    if (red_after_close != 0) return error.ChainDrawnAfterClose;

    // A new split with a chain that reads its previous frame.
    try g.exec("execute('vsplit')");
    try common.assign(g, alloc, log_path, "win_prev_probe", left_win);
    var fed = try g.captureStable(null, 8000);
    defer fed.deinit(alloc);
    try checkPrevFrame(fed, try common.winRect(g, geo, 1), "after the assignment");
    mark = try app_log.lineMark(alloc, log_path);
    try g.exec("execute('vertical resize -10')");
    try common.waitChain(alloc, log_path, "grid=", " textures ", mark);
    var fed_resized = try g.captureStable(null, 8000);
    defer fed_resized.deinit(alloc);
    try checkPrevFrame(fed_resized, try common.winRect(g, geo, 1), "after a resize");

    // A server restart ends every assignment. Only where the server has it.
    if (try g.evalInt("exists(':restart')") != 2) {
        std.debug.print("[gui] :restart not available; restart arm skipped\n", .{});
        return;
    }
    // A modified buffer would hold the old server back.
    try g.exec("execute('set nomodified')");
    const old_pid = try g.evalInt("getpid()");
    mark = try app_log.lineMark(alloc, log_path);
    try g.remoteSend(":restart<CR>");
    try common.waitChain(alloc, log_path, "grid=", " detached", mark);
    // The new server is nobody's child; end it here.
    var timer = gui_io.Timer.start();
    var new_pid: i64 = old_pid;
    while (timer.read() / std.time.ns_per_ms < 15_000) : (gui_io.sleepNs(100 * std.time.ns_per_ms)) {
        new_pid = g.evalInt("getpid()") catch continue;
        if (new_pid != old_pid) break;
    }
    defer if (new_pid != old_pid) killPid(alloc, new_pid);
    var restarted = try g.captureStable(null, 8000);
    defer restarted.deinit(alloc);
    const marks_after_restart = common.find(restarted, common.frameRect(restarted, try common.view(alloc, log_path, restarted)), common.isMagenta).n;
    std.debug.print("[gui] server restarted: {d} magenta px\n", .{marks_after_restart});
    if (marks_after_restart != 0) return error.ChainDrawnAfterRestart;
}

fn killPid(alloc: std.mem.Allocator, pid: i64) void {
    var buf: [24]u8 = undefined;
    const pid_str = std.fmt.bufPrint(&buf, "{d}", .{pid}) catch return;
    const argv: []const []const u8 = if (builtin.os.tag == .windows) &.{ "taskkill", "/F", "/PID", pid_str } else &.{ "kill", "-9", pid_str };
    const result = std.process.run(alloc, gui_io.io(), .{ .argv = argv }) catch return;
    alloc.free(result.stdout);
    alloc.free(result.stderr);
}
