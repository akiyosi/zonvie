// visual/shader_window_stack — a window chain runs under the whole-surface
// chain: the surface chain reads the window chain's result.
//
// The whole surface swaps red and blue. The left window also has a chain
// that forces red to 1, so after the swap its pixels are blue-heavy. The
// right window must be exactly what the swap alone draws: the window chain
// reaches no other window, with a surface chain running or not.

const std = @import("std");
const common = @import("shader_window_common.zig");

const log_path = "tmp/gui_shader_window_stack.log";
const left_win = "vim.fn.win_getid(1)";

fn isBlueHeavy(_: u8, _: u8, b: u8) bool {
    return b > 215;
}

fn share(img: common.Image, rect: common.Rect) f64 {
    const area = (rect.x1 - rect.x0) * (rect.y1 - rect.y0);
    return @as(f64, @floatFromInt(common.find(img, rect, isBlueHeavy).n)) / @as(f64, @floatFromInt(area));
}

pub fn run(alloc: std.mem.Allocator) !void {
    var g = try common.open(alloc, log_path);
    defer g.deinit();

    // A background that is neither black nor blue-heavy.
    try g.exec("execute('hi Normal guibg=#203040 guifg=#c0c0c0')");
    try g.exec("setline(1, map(range(1, 200), {_, i -> printf('%3d %s', i, repeat(nr2char(65 + i % 26), 30))}))");
    try g.exec("execute('vsplit')");
    try g.exec("execute('wincmd l')");
    try common.defineFrom(g, alloc, "swap", "test/gui/fixtures/shaders/swap_red_blue.glsl", "");
    try common.define(g, alloc, "win_tint_red");

    try common.useWhole(g, alloc, log_path, "swap");
    var swapped = try g.captureStable(null, 8000);
    defer swapped.deinit(alloc);

    try common.assign(g, alloc, log_path, "win_tint_red", left_win);
    var stacked = try g.captureStable(null, 8000);
    defer stacked.deinit(alloc);

    const geo = try common.geometry(alloc, log_path, stacked, try g.evalInt("winwidth(1)"), try g.evalInt("winheight(1)"));
    const left = (try common.winRect(g, geo, 1)).inset(1);
    const right = try common.winRect(g, geo, 2);
    const frame = common.frameRect(stacked, try common.view(alloc, log_path, stacked));

    const blue_before = share(swapped, left);
    const blue = share(stacked, left);
    const right_diff = try common.regionDiff(swapped, stacked, right.x0, frame.y0, frame.x1, right.y1);
    const below_diff = try common.regionDiff(swapped, stacked, 0, right.y1, frame.x1, frame.y1);
    std.debug.print(
        "[gui] window chain under a surface chain: blue-heavy share of the left window {d:.4} (swap alone {d:.4}); right window differs by {d} px, rows below by {d} px\n",
        .{ blue, blue_before, right_diff, below_diff },
    );
    // A page that is blue-heavy under the swap alone would prove nothing.
    if (blue_before > 0.5) return error.ProbePageAlreadyBlue;
    if (blue < 0.95) return error.SurfaceChainDidNotReadWindowChain;
    if (right_diff != 0) return error.OtherWindowChanged;
    if (below_diff != 0) return error.StatuslineOrCmdlineChanged;

    // Nothing lies under a split: its chain reads the default background
    // as iBelowFloats.
    try common.useNone(g, alloc, log_path);
    try common.define(g, alloc, "win_below_probe");
    try common.assign(g, alloc, log_path, "win_below_probe", left_win);
    var below = try g.captureStable(null, 8000);
    defer below.deinit(alloc);
    // A cell of the right window past the end of its text.
    const ref_x = right.x0 + geo.widthPx(42);
    const ref_y = right.y0 + @as(usize, @intFromFloat(geo.cell_h * 5.5));
    const ref = (ref_y * below.w + ref_x) * 4;
    const bg = [3]u8{ below.rgba[ref], below.rgba[ref + 1], below.rgba[ref + 2] };
    var off: usize = 0;
    var y = left.y0;
    while (y < left.y1) : (y += 1) {
        var x = left.x0;
        while (x < left.x1) : (x += 1) {
            const i = (y * below.w + x) * 4;
            var c: usize = 0;
            while (c < 3) : (c += 1) {
                if (@abs(@as(i32, below.rgba[i + c]) - @as(i32, bg[c])) > 2) {
                    off += 1;
                    break;
                }
            }
        }
    }
    std.debug.print(
        "[gui] iBelowFloats of a split: background ({d},{d},{d}); {d} px of the window differ from it\n",
        .{ bg[0], bg[1], bg[2], off },
    );
    // Black is what an unbound iBelowFloats reads.
    if (@as(u32, bg[0]) + bg[1] + bg[2] < 60) return error.BackgroundTooDarkToTell;
    if (off != 0) return error.BelowFloatsNotDefaultBackground;
}
