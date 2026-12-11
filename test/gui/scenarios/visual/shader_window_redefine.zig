// visual/shader_window_redefine — one chain on two windows follows its
// definition: both windows draw a redefinition, both keep the last good one
// when a redefinition fails to compile, and both lose it on `undefine`.

const std = @import("std");
const app_log = @import("../../app_log.zig");
const common = @import("shader_window_common.zig");

const Image = common.Image;

const log_path = "tmp/gui_shader_window_redefine.log";

fn isRedHeavy(r: u8, _: u8, _: u8) bool {
    return r > 215;
}

fn share(img: Image, rect: common.Rect, comptime pred: fn (r: u8, g: u8, b: u8) bool) f64 {
    const area = (rect.x1 - rect.x0) * (rect.y1 - rect.y0);
    if (area == 0) return 0;
    return @as(f64, @floatFromInt(common.find(img, rect, pred).n)) / @as(f64, @floatFromInt(area));
}

/// The halves of a window either side of its middle column.
fn halves(rect: common.Rect) [2]common.Rect {
    const mid = rect.x0 + (rect.x1 - rect.x0) / 2;
    return .{
        .{ .x0 = rect.x0 + 1, .y0 = rect.y0 + 1, .x1 = mid - 2, .y1 = rect.y1 - 1 },
        .{ .x0 = mid + 2, .y0 = rect.y0 + 1, .x1 = rect.x1 - 1, .y1 = rect.y1 - 1 },
    };
}

pub fn run(alloc: std.mem.Allocator) !void {
    var g = try common.open(alloc, log_path);
    defer g.deinit();

    try g.exec("execute('hi Normal guibg=#000000 guifg=#808080')");
    try g.exec("setline(1, map(range(1, 200), {_, i -> printf('%3d %s', i, repeat(nr2char(65 + i % 26), 30))}))");
    try g.exec("execute('vsplit')");

    var plain = try g.captureStable(null, 8000);
    defer plain.deinit(alloc);

    try common.defineFrom(g, alloc, "x", "test/gui/fixtures/shaders/win_tint_red.glsl", "");
    try common.assign(g, alloc, log_path, "x", "vim.fn.win_getid(1)");
    // Read while the last textures line is still window 1's.
    const geo = try common.geometry(alloc, log_path, plain, try g.evalInt("winwidth(1)"), try g.evalInt("winheight(1)"));
    try common.assign(g, alloc, log_path, "x", "vim.fn.win_getid(2)");
    var tinted = try g.captureStable(null, 8000);
    defer tinted.deinit(alloc);

    const wins = [2]common.Rect{ try common.winRect(g, geo, 1), try common.winRect(g, geo, 2) };
    for (wins, 0..) |rect, i| {
        const red = share(tinted, rect.inset(1), isRedHeavy);
        std.debug.print("[gui] chain on two windows: red-heavy share of window {d} {d:.4}\n", .{ i + 1, red });
        if (red < 0.95) return error.WindowNotTinted;
    }

    // Redefined: both windows draw the new shader.
    var mark = try app_log.lineMark(alloc, log_path);
    try common.defineFrom(g, alloc, "x", "test/gui/fixtures/shaders/win_left_half_red.glsl", "");
    try common.waitChainLines(alloc, log_path, "chain='x' gen=2", " attached", mark, 2);
    var redefined = try g.captureStable(null, 8000);
    defer redefined.deinit(alloc);
    for (wins, 0..) |rect, i| {
        const h = halves(rect);
        const first = share(redefined, h[0], common.isRed);
        const second_red = share(redefined, h[1], common.isRed);
        const second_tint = share(redefined, h[1], isRedHeavy);
        std.debug.print(
            "[gui] redefined: window {d} pure red share of the first half {d:.4}, the second {d:.4} (red-heavy {d:.4})\n",
            .{ i + 1, first, second_red, second_tint },
        );
        if (first < 0.99 or second_red > 0.01) return error.RedefinitionNotDrawn;
        if (second_tint > 0.5) return error.OldDefinitionStillDrawn;
    }

    // A redefinition that fails to compile changes nothing on screen.
    mark = try app_log.lineMark(alloc, log_path);
    try common.defineFrom(g, alloc, "x", "test/gui/fixtures/shaders/broken.glsl", "");
    try app_log.waitAfter(alloc, log_path, "[CustomShader] chain 'x' gen 3 failed", mark, 10_000);
    var after_failure = try g.captureStable(null, 8000);
    defer after_failure.deinit(alloc);
    // Both windows and what lies between them; the command line below
    // them holds the failure's message.
    const frame: common.Rect = .{ .x0 = wins[0].x0, .y0 = wins[0].y0, .x1 = @min(wins[1].x1, common.frameRight(redefined, try common.view(alloc, log_path, redefined))), .y1 = wins[0].y1 };
    const failure_diff = try common.regionDiff(redefined, after_failure, frame.x0, frame.y0, frame.x1, frame.y1);
    const detached = try common.countChainLines(alloc, log_path, " detached");
    std.debug.print("[gui] failed redefinition: frame differs by {d} px; detached lines {d}\n", .{ failure_diff, detached });
    if (failure_diff != 0) return error.FailedRedefinitionChangedFrame;
    if (detached != 0) return error.FailedRedefinitionDetached;

    // Undefined: both windows are drawn as they were before any chain.
    mark = try app_log.lineMark(alloc, log_path);
    try g.exec("execute('lua zonvie.shader.undefine(\"x\")')");
    try common.waitChainLines(alloc, log_path, "grid=", " detached", mark, 2);
    var undefined_frame = try g.captureStable(null, 8000);
    defer undefined_frame.deinit(alloc);
    const left_over = common.find(undefined_frame, frame, common.isRed).n;
    const undefine_diff = try common.regionDiff(plain, undefined_frame, frame.x0, frame.y0, frame.x1, frame.y1);
    std.debug.print("[gui] undefined: {d} pure red px; frame differs from before the chain by {d} px\n", .{ left_over, undefine_diff });
    if (left_over != 0) return error.ChainDrawnAfterUndefine;
    if (undefine_diff != 0) return error.FrameNotRestoredAfterUndefine;
}
