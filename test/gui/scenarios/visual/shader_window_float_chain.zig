// visual/shader_window_float_chain — a float with a chain of its own.
//
// A float's chain reads the frame under the float as iBelowFloats, cut to
// the float's rectangle. With a chain that returns only that, the float's
// rectangle must be the frame as it is with no float at all, and when the
// split under the float has a chain too, it must be that split's shaded
// picture. The float's own pixels reach neither.
//
// The last part scrolls the split under the float while captures are taken.
// Through the below probe every capture of the float's rectangle must still
// be the tinted split; through an identity chain it must be the float as it
// was before any chain, in every capture: the paste of the split's result
// must not take the float away, and the float's chain must not read the
// split.

const std = @import("std");
const common = @import("shader_window_common.zig");
const driver = @import("../../driver.zig");
const gui_io = @import("../../gui_io.zig");

const log_path = "tmp/gui_shader_window_float_chain.log";
const left_win = "vim.fn.win_getid(1)";
const float_win = "vim.g.zonvie_test_float";

const float_row = 3;
const float_col = 4;
const float_w = 20;
const float_h = 5;

const open_float = std.fmt.comptimePrint(
    \\luaeval('(function() local b = vim.api.nvim_create_buf(false, true) vim.api.nvim_buf_set_lines(b, 0, -1, false, {{"FLOAT 1 abcdefghij", "FLOAT 2 klmnopqrst", "FLOAT 3 uvwxyzabcd", "FLOAT 4 efghijklmn", "FLOAT 5 opqrstuvwx"}}) vim.g.zonvie_test_float = vim.api.nvim_open_win(b, false, {{relative="editor", row={d}, col={d}, width={d}, height={d}, style="minimal"}}) return 1 end)()')
, .{ float_row, float_col, float_w, float_h });

/// Pixels of `rect` that are not `plain`'s pixel with its red channel at
/// full: red below 250, or green or blue off by more than 2.
fn notTintOf(plain: common.Image, img: common.Image, rect: common.Rect) usize {
    if (plain.w != img.w or plain.h != img.h) return (rect.x1 - rect.x0) * (rect.y1 - rect.y0);
    var n: usize = 0;
    var y = rect.y0;
    while (y < @min(rect.y1, img.h)) : (y += 1) {
        var x = rect.x0;
        while (x < @min(rect.x1, img.w)) : (x += 1) {
            const i = (y * img.w + x) * 4;
            const dg = @abs(@as(i32, plain.rgba[i + 1]) - @as(i32, img.rgba[i + 1]));
            const db = @abs(@as(i32, plain.rgba[i + 2]) - @as(i32, img.rgba[i + 2]));
            if (img.rgba[i] < 250 or dg > 2 or db > 2) n += 1;
        }
    }
    return n;
}

fn diff(a: common.Image, b: common.Image, r: common.Rect) !usize {
    return common.regionDiff(a, b, r.x0, r.y0, r.x1, r.y1);
}

fn redShare(img: common.Image, r: common.Rect) !f64 {
    return common.redChannelFraction(img, r.x0, r.y0, r.x1, r.y1);
}

/// Whether pixel row `y` of `rect` holds text: a pixel whose green is well
/// off the row's first pixel (the background; the tint leaves green alone).
fn rowHasInk(img: common.Image, rect: common.Rect, y: usize) bool {
    const bg = img.rgba[(y * img.w + rect.x0) * 4 + 1];
    var x = rect.x0;
    while (x < rect.x1) : (x += 1) {
        const g = img.rgba[(y * img.w + x) * 4 + 1];
        if (@abs(@as(i32, g) - @as(i32, bg)) > 60) return true;
    }
    return false;
}

/// Scroll window 1 one row every 120 ms from a Neovim timer and capture
/// while it runs. Returns the captures; the caller frees them.
fn captureWhileScrolling(alloc: std.mem.Allocator, g: *driver.Gui, comptime n: usize) ![n]common.Image {
    const top_before = try g.evalInt("line('w0')");
    try g.exec("timer_start(120, {-> execute(\"normal! \\<C-e>\")}, {'repeat': 20})");
    var out: [n]common.Image = undefined;
    var have: usize = 0;
    errdefer for (out[0..have]) |*img| img.deinit(alloc);
    while (have < n) : (have += 1) {
        gui_io.sleepNs(70 * std.time.ns_per_ms);
        out[have] = try driver.capture.captureMainWindow(alloc, g.app_pid, null);
    }
    // The timer outlasts the captures.
    var waited: usize = 0;
    while (try g.evalInt("line('w0')") < top_before + 20 and waited < 50) : (waited += 1) {
        gui_io.sleepNs(200 * std.time.ns_per_ms);
    }
    if (try g.evalInt("line('w0')") != top_before + 20) return error.WindowDidNotScroll;
    return out;
}

pub fn run(alloc: std.mem.Allocator) !void {
    var g = try common.open(alloc, log_path);
    defer g.deinit();

    try g.exec("setline(1, map(range(1, 400), {_, i -> printf('%3d %s', i, repeat(nr2char(65 + i % 26), 30))}))");
    try g.exec("execute('vsplit')");
    try g.exec("execute('1wincmd w')");
    try common.define(g, alloc, "win_below_probe");
    try common.define(g, alloc, "win_tint_red");
    try common.define(g, alloc, "win_identity");

    // The frame with no float: what a float's iBelowFloats must be.
    var no_float = try g.captureStable(null, 8000);
    defer no_float.deinit(alloc);

    try g.exec(open_float);
    var plain = try g.captureStable(null, 8000);
    defer plain.deinit(alloc);

    // 1) The float returns what is under it.
    try common.assign(g, alloc, log_path, "win_below_probe", float_win);
    var probe = try g.captureStable(null, 8000);
    defer probe.deinit(alloc);

    const geo = try common.geometry(alloc, log_path, probe, float_w, float_h);
    const rect: common.Rect = .{
        .x0 = geo.col(float_col),
        .y0 = geo.row(float_row),
        .x1 = geo.col(float_col + float_w),
        .y1 = geo.row(float_row + float_h),
    };
    const frame = common.frameRect(probe, try common.view(alloc, log_path, probe));
    const float_ink = try diff(no_float, plain, rect);
    const through = try diff(no_float, probe, rect);
    const elsewhere = try diff(no_float, probe, frame);
    std.debug.print(
        "[gui] float returning iBelowFloats: rect ({d},{d})-({d},{d}); the float covers {d} px of it; with the chain {d} px differ from the frame without a float, {d} px in the whole frame\n",
        .{ rect.x0, rect.y0, rect.x1, rect.y1, float_ink, through, elsewhere },
    );
    // A float that drew nothing would make the comparison empty.
    if (float_ink < 1000) return error.FloatNotDrawn;
    if (through != 0) {
        common.printDiffBox("float rect", no_float, probe, rect.x0, rect.y0, rect.x1, rect.y1);
        return error.BelowFloatsNotFrameUnderFloat;
    }
    if (elsewhere != 0) {
        common.printDiffBox("frame", no_float, probe, frame.x0, frame.y0, frame.x1, frame.y1);
        return error.FloatChainChangedFrame;
    }

    // 2) The split under it has a chain too: the float shows that split's
    // shaded picture, not its unshaded rows.
    try common.assign(g, alloc, log_path, "win_tint_red", left_win);
    var both = try g.captureStable(null, 8000);
    defer both.deinit(alloc);
    const not_tinted = notTintOf(no_float, both, rect);
    const red_before = try redShare(no_float, rect);
    std.debug.print(
        "[gui] float over a tinted split: {d} px of its rect are not the split's tinted pixel (red-heavy share {d:.4}, without the tint {d:.4})\n",
        .{ not_tinted, try redShare(both, rect), red_before },
    );
    if (red_before > 0.5) return error.SplitAlreadyRed;
    if (not_tinted != 0) return error.BelowFloatsMissedWindowChain;

    // 3) The split scrolls under the float. Through the below probe the
    // float's rectangle stays the tinted split in every capture.
    {
        var shots = try captureWhileScrolling(alloc, g, 12);
        defer for (&shots) |*img| img.deinit(alloc);
        // Every buffer line repeats one letter, so a pixel row holds ink
        // inside the float's rect exactly when it does in the same split
        // beside the float: the rows seen through the float are where the
        // split draws them, also between two rows of a scroll.
        const inside: common.Rect = .{ .x0 = geo.col(float_col + 2), .y0 = rect.y0, .x1 = geo.col(float_col + float_w - 2), .y1 = rect.y1 };
        const beside: common.Rect = .{ .x0 = geo.col(float_col + float_w + 2), .y0 = rect.y0, .x1 = geo.col(float_col + float_w + 8), .y1 = rect.y1 };
        var worst: f64 = 1;
        var moving: usize = 0;
        var off_rows: usize = 0;
        var ink_rows: usize = 0;
        for (shots, 0..) |img, i| {
            worst = @min(worst, try redShare(img, rect));
            if (i > 0 and (try diff(shots[i - 1], img, rect)) != 0) moving += 1;
            var y = rect.y0;
            while (y < rect.y1) : (y += 1) {
                const a = rowHasInk(img, inside, y);
                if (a) ink_rows += 1;
                if (a != rowHasInk(img, beside, y)) off_rows += 1;
            }
        }
        std.debug.print(
            "[gui] below probe while the split scrolls: red-heavy share of the float's rect at least {d:.4}; it changed between {d} of 11 capture pairs; {d} pixel rows with ink, {d} not in step with the split beside the float\n",
            .{ worst, moving, ink_rows, off_rows },
        );
        if (moving < 3) return error.ScrollNotSeenThroughFloat;
        if (worst < 1.0) return error.FloatShowedThroughBelowProbe;
        if (ink_rows == 0) return error.NoInkSeenThroughFloat;
        if (off_rows != 0) return error.BelowFloatsOutOfStepWithSplit;
    }
    var hidden_after = blk: {
        // The settled picture under the float, taken with the float hidden.
        try g.exec("execute('lua vim.api.nvim_win_set_config(vim.g.zonvie_test_float, { hide = true })')");
        const img = try g.captureStable(null, 8000);
        try g.exec("execute('lua vim.api.nvim_win_set_config(vim.g.zonvie_test_float, { hide = false })')");
        break :blk img;
    };
    defer hidden_after.deinit(alloc);
    var probe_after = try g.captureStable(null, 8000);
    defer probe_after.deinit(alloc);
    const after = try diff(hidden_after, probe_after, rect);
    std.debug.print("[gui] below probe after the scroll: {d} px of the float's rect differ from the frame with the float hidden\n", .{after});
    if (try diff(both, probe_after, rect) == 0) return error.ScrollDidNotRender;
    if (after != 0) return error.BelowFloatsStaleAfterScroll;

    // 4) An identity chain on the float: the float's own pixels, in every
    // capture while the tinted split scrolls under it.
    try common.assign(g, alloc, log_path, "win_identity", float_win);
    var ident = try g.captureStable(null, 8000);
    defer ident.deinit(alloc);
    const at_rest = try diff(plain, ident, rect);
    std.debug.print("[gui] identity on the float over the tinted split: {d} px differ from the float without a chain\n", .{at_rest});
    if (at_rest != 0) return error.FloatChangedByIdentity;
    {
        // The split's rows right of the float, which the scroll moves.
        const beside: common.Rect = .{
            .x0 = geo.col(float_col + float_w + 2),
            .y0 = rect.y0,
            .x1 = geo.col(float_col + float_w + 10),
            .y1 = rect.y1,
        };
        var shots = try captureWhileScrolling(alloc, g, 12);
        defer for (&shots) |*img| img.deinit(alloc);
        var lost: usize = 0;
        var moving: usize = 0;
        for (shots, 0..) |img, i| {
            lost = @max(lost, try diff(plain, img, rect));
            if (i > 0 and (try diff(shots[i - 1], img, beside)) != 0) moving += 1;
        }
        std.debug.print(
            "[gui] identity on the float while the split scrolls: at most {d} px of the float differ; the split beside it changed between {d} of 11 capture pairs\n",
            .{ lost, moving },
        );
        if (moving < 3) return error.ScrollNotRendered;
        if (lost != 0) return error.FloatLostWhileSplitScrolled;
    }
}
