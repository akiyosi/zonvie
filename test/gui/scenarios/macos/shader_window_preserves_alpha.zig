// shader_window_preserves_alpha — a window chain keeps the alpha its
// definition's `preserve_alpha` says, and what it pastes into the frame has
// that alpha.
//
// Alpha does not reach a capture, so the whole surface runs a chain that
// shows it as a grey level: white is opaque. Three window chains are then
// held to it:
//   - an identity chain defined with preserve_alpha: the frame's alpha is
//     what it is without the assignment;
//   - a shader that owns its alpha and clears the left half of its window,
//     defined with preserve_alpha: that half arrives clear, so the window
//     runs the alpha-keeping passes and the paste writes alpha as it is;
//   - the same shader defined without preserve_alpha: opaque everywhere.
//
// macOS and Linux: the frontends that compile a chain with and without
// preserve_alpha.

const std = @import("std");
const gui_io = @import("../../gui_io.zig");
const fixture = @import("../visual/fixture.zig");
const common = @import("../visual/shader_window_common.zig");

const Image = common.Image;

const log_path = "tmp/gui_shader_window_preserves_alpha.log";
const left_win = "vim.fn.win_getid(1)";

fn isWhite(r: u8, g: u8, b: u8) bool {
    return r > 250 and g > 250 and b > 250;
}

fn isBlack(r: u8, g: u8, b: u8) bool {
    return r < 5 and g < 5 and b < 5;
}

fn share(img: Image, rect: common.Rect, comptime pred: fn (r: u8, g: u8, b: u8) bool) f64 {
    const area = (rect.x1 - rect.x0) * (rect.y1 - rect.y0);
    if (area == 0) return 0;
    return @as(f64, @floatFromInt(common.find(img, rect, pred).n)) / @as(f64, @floatFromInt(area));
}

pub fn run(alloc: std.mem.Allocator) !void {
    std.Io.Dir.cwd().createDirPath(gui_io.io(), "tmp") catch {};
    std.Io.Dir.cwd().deleteFile(gui_io.io(), log_path) catch {};
    var g = try fixture.openWithLogAndConfig(alloc, log_path, "test/gui/fixtures/config_preserve_alpha_shader");
    defer g.deinit();
    try g.exec("execute('set nocursorline noruler noshowcmd scrolloff=0 nowrap noswapfile')");
    try g.exec("setline(1, map(range(1, 200), {_, i -> printf('%3d %s', i, repeat(nr2char(65 + i % 26), 30))}))");
    try g.exec("execute('vsplit')");

    try common.defineFrom(g, alloc, "alpha_view", "test/gui/fixtures/shaders/win_alpha_view.glsl", "preserve_alpha = false,");
    try common.defineFrom(g, alloc, "ident", "test/gui/fixtures/shaders/win_identity.glsl", "preserve_alpha = true,");
    try common.defineFrom(g, alloc, "owned", "test/gui/fixtures/shaders/win_alpha_owned.glsl", "preserve_alpha = true,");
    try common.defineFrom(g, alloc, "flat", "test/gui/fixtures/shaders/win_alpha_owned.glsl", "preserve_alpha = false,");

    try common.useWhole(g, alloc, log_path, "alpha_view");
    var unassigned = try g.captureStable(null, 8000);
    defer unassigned.deinit(alloc);
    const frame = common.frameRect(unassigned, try common.view(alloc, log_path, unassigned));
    const opaque_share = share(unassigned, frame, isWhite);

    try common.assign(g, alloc, log_path, "ident", left_win);
    var identity = try g.captureStable(null, 8000);
    defer identity.deinit(alloc);
    const geo = try common.geometry(alloc, log_path, identity, try g.evalInt("winwidth(1)"), try g.evalInt("winheight(1)"));
    const win = (try common.winRect(g, geo, 1)).inset(1);
    const mid = win.x0 + (win.x1 - win.x0) / 2;
    const first: common.Rect = .{ .x0 = win.x0, .y0 = win.y0, .x1 = mid - 2, .y1 = win.y1 };
    const second: common.Rect = .{ .x0 = mid + 2, .y0 = win.y0, .x1 = win.x1, .y1 = win.y1 };
    const identity_diff = try common.regionDiff(unassigned, identity, frame.x0, frame.y0, frame.x1, frame.y1);
    std.debug.print(
        "[gui] alpha of the frame: opaque share {d:.4} without a window chain; an identity chain that keeps alpha changes {d} px of it\n",
        .{ opaque_share, identity_diff },
    );
    if (opaque_share < 0.999) return error.FrameNotOpaque;
    if (identity_diff != 0) return error.WindowChainChangedAlpha;

    try common.assign(g, alloc, log_path, "owned", left_win);
    var owned = try g.captureStable(null, 8000);
    defer owned.deinit(alloc);
    const owned_clear = share(owned, first, isBlack);
    const owned_opaque = share(owned, second, isWhite);
    const owned_outside = try common.regionDiff(unassigned, owned, win.x1 + 2, frame.y0, frame.x1, frame.y1);

    try common.assign(g, alloc, log_path, "flat", left_win);
    var flat = try g.captureStable(null, 8000);
    defer flat.deinit(alloc);
    const flat_opaque = share(flat, win, isWhite);
    std.debug.print(
        "[gui] a shader that clears its left half: kept alpha -> clear share {d:.4}, opaque share of the other half {d:.4}, {d} px changed outside the window; alpha not kept -> opaque share {d:.4}\n",
        .{ owned_clear, owned_opaque, owned_outside, flat_opaque },
    );
    if (owned_clear < 0.999) return error.WindowChainLostPreserveAlpha;
    if (owned_opaque < 0.999) return error.WindowChainChangedAlpha;
    if (owned_outside != 0) return error.OtherWindowChanged;
    if (flat_opaque < 0.999) return error.OpaqueChainNotOpaque;
}
