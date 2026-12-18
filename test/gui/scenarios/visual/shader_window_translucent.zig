// visual/shader_window_translucent — a 'winblend' float with a chain still
// shows what is under it.
//
// A translucent float is drawn alone over a transparent ground, its chain
// runs on that, and the result is laid over the frame under the float. With
// an identity chain the float's rectangle must be what it is without a chain,
// to within 4 per channel (the two orders of blending round differently).
// A tint on the same float shows the chain is the one drawing it.

const std = @import("std");
const common = @import("shader_window_common.zig");

const log_path = "tmp/gui_shader_window_translucent.log";
const float_win = "vim.g.zonvie_test_float";

const float_row = 3;
const float_col = 4;
const float_w = 24;
const float_h = 6;

const open_float = std.fmt.comptimePrint(
    \\luaeval('(function() local b = vim.api.nvim_create_buf(false, true) vim.api.nvim_buf_set_lines(b, 0, -1, false, {{"FLOAT 1 abcdefghij", "FLOAT 2 klmnopqrst", "", "FLOAT 4 efghijklmn"}}) vim.g.zonvie_test_float = vim.api.nvim_open_win(b, false, {{relative="editor", row={d}, col={d}, width={d}, height={d}, style="minimal"}}) return 1 end)()')
, .{ float_row, float_col, float_w, float_h });

/// The largest difference of one channel between `a` and `b` over `rect`,
/// and how many pixels differ by more than `tolerance` in some channel.
fn channelDiff(a: common.Image, b: common.Image, rect: common.Rect, tolerance: u32) struct { max: u32, over: usize } {
    if (a.w != b.w or a.h != b.h) return .{ .max = 255, .over = (rect.x1 - rect.x0) * (rect.y1 - rect.y0) };
    var max: u32 = 0;
    var over: usize = 0;
    var y = rect.y0;
    while (y < @min(rect.y1, a.h)) : (y += 1) {
        var x = rect.x0;
        while (x < @min(rect.x1, a.w)) : (x += 1) {
            const i = (y * a.w + x) * 4;
            var worst: u32 = 0;
            var c: usize = 0;
            while (c < 3) : (c += 1) worst = @max(worst, @abs(@as(i32, a.rgba[i + c]) - @as(i32, b.rgba[i + c])));
            max = @max(max, worst);
            if (worst > tolerance) over += 1;
        }
    }
    return .{ .max = max, .over = over };
}

pub fn run(alloc: std.mem.Allocator) !void {
    var g = try common.open(alloc, log_path);
    defer g.deinit();

    try g.exec("setline(1, map(range(1, 200), {_, i -> printf('%3d %s', i, repeat(nr2char(65 + i % 26), 60))}))");
    try common.define(g, alloc, "win_identity");
    try common.define(g, alloc, "win_tint_red");

    var no_float = try g.captureStable(null, 8000);
    defer no_float.deinit(alloc);

    try g.exec(open_float);
    var solid = try g.captureStable(null, 8000);
    defer solid.deinit(alloc);

    try g.exec("execute('lua vim.api.nvim_set_option_value(\"winblend\", 30, { win = vim.g.zonvie_test_float })')");
    var blended = try g.captureStable(null, 8000);
    defer blended.deinit(alloc);

    try common.assign(g, alloc, log_path, "win_identity", float_win);
    var shaded = try g.captureStable(null, 8000);
    defer shaded.deinit(alloc);

    const geo = try common.geometry(alloc, log_path, shaded, float_w, float_h);
    const rect: common.Rect = .{
        .x0 = geo.col(float_col),
        .y0 = geo.row(float_row),
        .x1 = geo.col(float_col + float_w),
        .y1 = geo.row(float_row + float_h),
    };
    const frame = common.frameRect(shaded, try common.view(alloc, log_path, shaded));

    // The float is there, and the text under it shows through it.
    const float_px = try common.regionDiff(no_float, blended, rect.x0, rect.y0, rect.x1, rect.y1);
    const through_px = try common.regionDiff(solid, blended, rect.x0, rect.y0, rect.x1, rect.y1);
    const inside = channelDiff(blended, shaded, rect, 4);
    const outside = channelDiff(blended, shaded, frame, 4);
    std.debug.print(
        "[gui] translucent float ({d},{d})-({d},{d}): {d} px differ from the frame without it, {d} px from the same float opaque\n",
        .{ rect.x0, rect.y0, rect.x1, rect.y1, float_px, through_px },
    );
    std.debug.print(
        "[gui] identity chain on it: largest channel difference {d} in its rect ({d} px over 4), {d} in the whole frame ({d} px over 4)\n",
        .{ inside.max, inside.over, outside.max, outside.over },
    );
    if (float_px < 1000) return error.FloatNotDrawn;
    if (through_px < 1000) return error.FloatNotTranslucent;
    if (inside.over != 0) return error.TranslucentFloatChangedByIdentity;
    if (outside.over != 0) return error.FrameChangedByFloatChain;

    // A tint on the float: every pixel of it red-heavy, the frame around it
    // as it was, and the text under it still showing in green and blue.
    try common.assign(g, alloc, log_path, "win_tint_red", float_win);
    var tinted = try g.captureStable(null, 8000);
    defer tinted.deinit(alloc);
    const red = try common.redChannelFraction(tinted, rect.x0, rect.y0, rect.x1, rect.y1);
    var around: usize = 0;
    // The float can start at or above the frame's top (the frame leaves out
    // the title bar), so the strip above it may not exist.
    if (rect.y0 > frame.y0) around += try common.regionDiff(blended, tinted, frame.x0, frame.y0, frame.x1, rect.y0);
    around += try common.regionDiff(blended, tinted, frame.x0, rect.y1, frame.x1, frame.y1);
    around += try common.regionDiff(blended, tinted, frame.x0, rect.y0, rect.x0, rect.y1);
    around += try common.regionDiff(blended, tinted, rect.x1, rect.y0, frame.x1, rect.y1);
    // Green and blue of the tinted float against the unshaded translucent one.
    var gb_over: usize = 0;
    {
        var y = rect.y0;
        while (y < rect.y1) : (y += 1) {
            var x = rect.x0;
            while (x < rect.x1) : (x += 1) {
                const i = (y * tinted.w + x) * 4;
                const dg = @abs(@as(i32, tinted.rgba[i + 1]) - @as(i32, blended.rgba[i + 1]));
                const db = @abs(@as(i32, tinted.rgba[i + 2]) - @as(i32, blended.rgba[i + 2]));
                if (dg > 4 or db > 4) gb_over += 1;
            }
        }
    }
    std.debug.print(
        "[gui] tint on the translucent float: red-heavy share {d:.4}; {d} px around it differ; {d} px of it differ in green or blue by more than 4\n",
        .{ red, around, gb_over },
    );
    if (red < 1.0) return error.TranslucentFloatNotTinted;
    if (around != 0) return error.TintLeftFloatRect;
    if (gb_over != 0) return error.TintLostFrameUnderFloat;
}
