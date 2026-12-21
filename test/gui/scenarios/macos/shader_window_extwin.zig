// shader_window_extwin — a chain assigned to an external window.
//
// `zonvie.shader.use(name, { win = <external window> })` runs the chain on
// that window's own surface, in that window's own coordinates: a shader that
// paints the left half of iResolution red paints the left half of the
// external window's grid, whatever the main window's size. A float hosted on
// the external window is not fed to the chain and keeps its pixels, and the
// main window does not change. The hosted float takes a chain of its own the
// same way, in the float's coordinates.
//
// The second part moves a window that has a chain from the main window to an
// external one: the main surface drops its state, the new surface makes one.
//
// Captures the external window by its window number.

const std = @import("std");
const builtin = @import("builtin");
const driver = @import("../../driver.zig");
const app_log = @import("../../app_log.zig");
const common = @import("../visual/shader_window_common.zig");

const log_path = "tmp/gui_shader_window_extwin.log";
const ext_win = "vim.g.zonvie_test_ext";
const float_win = "vim.g.zonvie_test_float";

/// The two numbers of the last `[WindowChain] grid=<g> textures <w>x<h>` line.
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

fn isNotRed(r: u8, g: u8, b: u8) bool {
    return !common.isRed(r, g, b);
}

fn whole(img: common.Image) common.Rect {
    return .{ .x0 = 0, .y0 = 0, .x1 = img.w, .y1 = img.h };
}

/// A normal external window draws its grid in the editor card: on an edge no
/// chrome band holds, the grid sits island_margin_pt + island_padding_pt in
/// from the surface (src/core/frontend_rules.zig cardLayoutPx).
const card_grid_inset_pt: f64 = 6 + 6;

/// `card_grid_inset_pt` in the capture's px; `win` is the captured window.
fn cardInsetPx(img: common.Image, win: anytype) usize {
    const scale = @as(f64, @floatFromInt(img.w)) / win.bounds.w;
    return @intFromFloat(@round(card_grid_inset_pt * scale));
}

/// The rows of an external window's capture that hold its grid of `grid_h`
/// px, the card inset `inset_px` from the bare edges. macOS: the card is at
/// the bottom of the OS window, under a title bar that holds red of its own.
/// Linux and Windows: the capture has no title bar and the card starts at its
/// top; rows the grid does not fill are below it.
fn gridRows(img: common.Image, grid_h: usize, inset_px: usize) [2]usize {
    if (builtin.os.tag != .macos) return .{ inset_px, inset_px + grid_h };
    return .{ img.h - inset_px - grid_h, img.h - inset_px };
}

/// The red block a `win_left_half_red` chain paints must be the left half of
/// a `tex[0]` x `tex[1]` grid that starts `inset_px` in from the left, and no
/// red may lie right of it.
fn expectLeftHalfRed(label: []const u8, img: common.Image, tex: [2]usize, inset_px: usize) !common.Found {
    if (tex[1] + inset_px > img.h) return error.CaptureSmallerThanGrid;
    const rows = gridRows(img, tex[1], inset_px);
    const view: common.Rect = .{ .x0 = 0, .y0 = rows[0], .x1 = img.w, .y1 = rows[1] };
    const red = common.find(img, view, common.isRed);
    std.debug.print(
        "[gui] {s}: capture {d}x{d}, chain textures {d}x{d}; red {d} px in {d}x{d} at ({d},{d})\n",
        .{ label, img.w, img.h, tex[0], tex[1], red.n, red.width(), red.height(), if (red.n == 0) 0 else red.x0, if (red.n == 0) 0 else red.y0 },
    );
    if (red.n == 0) return error.ExternalWindowNotShaded;
    const half = tex[0] / 2;
    if (red.width() + 2 < half or red.width() > half + 2) return error.RedNotHalfTheWindow;
    if (red.height() + 2 < tex[1] or red.height() > tex[1] + 2) return error.RedNotTheWindowHeight;
    if (red.x0 + 2 < inset_px or red.x0 > inset_px + 2) return error.RedNotAtTheCardInset;
    // The grid starts where the red does; its right half holds none.
    const right = common.find(img, .{ .x0 = red.x1 + 1, .y0 = view.y0, .x1 = img.w, .y1 = img.h }, common.isRed);
    if (right.n != 0) return error.RedInRightHalf;
    return red;
}

pub fn run(alloc: std.mem.Allocator) !void {
    var g = try common.open(alloc, log_path);
    defer g.deinit();

    try g.exec("setline(1, map(range(1, 200), {_, i -> printf('%3d %s', i, repeat(nr2char(65 + i % 26), 30))}))");
    try common.define(g, alloc, "win_left_half_red");
    try common.define(g, alloc, "win_below_probe");

    // 1) A window born external, with a float hosted on it.
    var before = driver.snapshotWindows(g.app_pid);
    var mark = try app_log.lineMark(alloc, log_path);
    try g.exec(
        "luaeval('(function() local b = vim.api.nvim_create_buf(false, true) " ++
            "vim.api.nvim_buf_set_lines(b, 0, -1, true, {\"one one one one one one\", \"two two two two two two\", \"three three three three\", \"four\", \"five\", \"six\"}) " ++
            "vim.g.zonvie_test_ext = vim.api.nvim_open_win(b, false, {external=true, width=40, height=12}) return 1 end)()')",
    );
    const win = try driver.waitNewWindow(g.app_pid, before.slice(), 100);
    try app_log.waitFramesAfter(alloc, log_path, app_log.any_external_surface, 2, mark, 10_000);
    var bare = try driver.captureWindowStable(alloc, win.number, 8000);
    defer bare.deinit(alloc);

    try g.exec(
        "luaeval('(function() local b = vim.api.nvim_create_buf(false, true) " ++
            "vim.api.nvim_buf_set_lines(b, 0, -1, true, {\"FLOAT A\", \"FLOAT B\"}) " ++
            "vim.g.zonvie_test_float = vim.api.nvim_open_win(b, false, {relative=\"win\", win=vim.g.zonvie_test_ext, row=2, col=3, width=10, height=2, style=\"minimal\"}) return 1 end)()')",
    );
    var hosted = try driver.captureWindowStable(alloc, win.number, 8000);
    defer hosted.deinit(alloc);
    const float_box = common.changed(bare, hosted, whole(hosted), 6);
    if (float_box.n < 200) return error.HostedFloatNotDrawn;
    const float_rect: common.Rect = .{ .x0 = float_box.x0, .y0 = float_box.y0, .x1 = float_box.x1, .y1 = float_box.y1 };

    var main_before = try g.captureStable(null, 8000);
    defer main_before.deinit(alloc);

    try common.assign(g, alloc, log_path, "win_left_half_red", ext_win);
    var shaded = try driver.captureWindowStable(alloc, win.number, 8000);
    defer shaded.deinit(alloc);
    var main_after = try g.captureStable(null, 8000);
    defer main_after.deinit(alloc);

    const tex = try lastTextures(alloc);
    const inset_px = cardInsetPx(shaded, win);
    const red = try expectLeftHalfRed("external window", shaded, tex, inset_px);
    const float_diff = try common.regionDiff(hosted, shaded, float_rect.x0, float_rect.y0, float_rect.x1, float_rect.y1);
    const float_in_red = float_rect.x0 >= red.x0 and float_rect.x1 <= red.x1 and float_rect.y0 >= red.y0 and float_rect.y1 <= red.y1;
    const frame = common.frameRect(main_after, try common.view(alloc, log_path, main_after));
    const main_diff = try common.regionDiff(main_before, main_after, frame.x0, frame.y0, frame.x1, frame.y1);
    std.debug.print(
        "[gui] hosted float ({d},{d})-({d},{d}), inside the red half: {}; {d} px of it differ with the chain; the main window differs by {d} px\n",
        .{ float_rect.x0, float_rect.y0, float_rect.x1, float_rect.y1, float_in_red, float_diff, main_diff },
    );
    if (!float_in_red) return error.HostedFloatNotOverShadedHalf;
    if (float_diff != 0) return error.HostedFloatChangedByRootChain;
    if (main_diff != 0) return error.MainWindowChangedByExternalChain;

    mark = try app_log.lineMark(alloc, log_path);
    try common.unassign(g, alloc, log_path, ext_win);
    var cleared = try driver.captureWindowStable(alloc, win.number, 8000);
    defer cleared.deinit(alloc);
    // Not the title bar, whose close button is red.
    const grid_rows = gridRows(cleared, tex[1], inset_px);
    const left = common.find(cleared, .{ .x0 = 0, .y0 = grid_rows[0], .x1 = cleared.w, .y1 = grid_rows[1] }, common.isRed);
    const back = try common.regionDiff(hosted, cleared, 0, 0, cleared.w, cleared.h);
    std.debug.print("[gui] chain removed from the external window: {d} red px; {d} px differ from before the chain\n", .{ left.n, back });
    if (left.n != 0) return error.ExternalWindowStillShaded;
    if (back != 0) return error.ExternalWindowNotRestored;

    // The float hosted on the external window takes a chain of its own: the
    // left half of the float turns red and nothing outside the float changes.
    try common.assign(g, alloc, log_path, "win_left_half_red", float_win);
    var float_shaded = try driver.captureWindowStable(alloc, win.number, 8000);
    defer float_shaded.deinit(alloc);
    const float_tex = try lastTextures(alloc);
    const float_red = common.find(float_shaded, .{ .x0 = 0, .y0 = grid_rows[0], .x1 = float_shaded.w, .y1 = grid_rows[1] }, common.isRed);
    std.debug.print(
        "[gui] hosted float with its own chain: chain textures {d}x{d}; red {d} px in {d}x{d} at ({d},{d})\n",
        .{ float_tex[0], float_tex[1], float_red.n, float_red.width(), float_red.height(), if (float_red.n == 0) 0 else float_red.x0, if (float_red.n == 0) 0 else float_red.y0 },
    );
    if (float_red.n == 0) return error.HostedFloatNotShaded;
    const float_half = float_tex[0] / 2;
    if (float_red.width() + 2 < float_half or float_red.width() > float_half + 2) return error.RedNotHalfTheFloat;
    if (float_red.height() + 2 < float_tex[1] or float_red.height() > float_tex[1] + 2) return error.RedNotTheFloatHeight;
    // The float's own box, from where the red starts; what the float drew
    // before the chain lies inside it.
    const float_own: common.Rect = .{
        .x0 = float_red.x0,
        .y0 = float_red.y0,
        .x1 = @min(float_shaded.w, float_red.x0 + float_tex[0]),
        .y1 = @min(float_shaded.h, float_red.y0 + float_tex[1]),
    };
    if (float_rect.x0 + 2 < float_own.x0 or float_rect.x1 > float_own.x1 + 2 or
        float_rect.y0 + 2 < float_own.y0 or float_rect.y1 > float_own.y1 + 2) return error.RedNotOnTheHostedFloat;
    const all_diff = try common.regionDiff(hosted, float_shaded, 0, 0, float_shaded.w, float_shaded.h);
    const own_diff = try common.regionDiff(hosted, float_shaded, float_own.x0, float_own.y0, float_own.x1, float_own.y1);
    std.debug.print("[gui] hosted float's chain: {d} px differ in the float, {d} px in the whole window\n", .{ own_diff, all_diff });
    if (all_diff != own_diff) return error.HostedFloatChainLeftTheFloat;

    try common.unassign(g, alloc, log_path, float_win);
    var float_cleared = try driver.captureWindowStable(alloc, win.number, 8000);
    defer float_cleared.deinit(alloc);
    const float_back = try common.regionDiff(hosted, float_cleared, 0, 0, float_cleared.w, float_cleared.h);
    std.debug.print("[gui] chain removed from the hosted float: {d} px differ from before the chain\n", .{float_back});
    if (float_back != 0) return error.HostedFloatNotRestored;

    // The hosted float's chain reads the frame under the float as
    // iBelowFloats. Returning only that, the window is as it was before the
    // float opened; with a chain on the external window too, the float shows
    // that window's shaded picture.
    try common.assign(g, alloc, log_path, "win_below_probe", float_win);
    var probe = try driver.captureWindowStable(alloc, win.number, 8000);
    defer probe.deinit(alloc);
    const probe_diff = try common.regionDiff(bare, probe, 0, 0, probe.w, probe.h);
    try common.assign(g, alloc, log_path, "win_left_half_red", ext_win);
    var probe_shaded = try driver.captureWindowStable(alloc, win.number, 8000);
    defer probe_shaded.deinit(alloc);
    const probe_not_red = common.find(probe_shaded, float_rect, isNotRed);
    std.debug.print(
        "[gui] hosted float returning iBelowFloats: {d} px differ from the window without the float; over the shaded window {d} px of the float are not red\n",
        .{ probe_diff, probe_not_red.n },
    );
    if (probe_diff != 0) return error.HostedFloatBelowNotTheFrameUnder;
    if (probe_not_red.n != 0) return error.HostedFloatBelowMissedRootChain;
    try common.unassign(g, alloc, log_path, float_win);
    try common.unassign(g, alloc, log_path, ext_win);

    // 2) A split with a chain becomes an external window.
    try g.exec("execute('vsplit')");
    try g.exec("execute('lua vim.g.zonvie_test_moved = vim.api.nvim_get_current_win()')");
    try common.assign(g, alloc, log_path, "win_left_half_red", "vim.g.zonvie_test_moved");
    before = driver.snapshotWindows(g.app_pid);
    mark = try app_log.lineMark(alloc, log_path);
    try g.exec("execute('lua vim.api.nvim_win_set_config(vim.g.zonvie_test_moved, { external = true, width = 30, height = 8 })')");
    const moved = try driver.waitNewWindow(g.app_pid, before.slice(), 100);
    try common.waitChain(alloc, log_path, "grid=", " detached", mark);
    try common.waitChain(alloc, log_path, "chain='win_left_half_red'", " attached", mark);
    var moved_img = try driver.captureWindowStable(alloc, moved.number, 8000);
    defer moved_img.deinit(alloc);
    const moved_red = try expectLeftHalfRed("split moved to an external window", moved_img, try lastTextures(alloc), cardInsetPx(moved_img, moved));
    // The cursor is in this window, at its first cell: it is part of what
    // the chain read, so the red the chain paints covers it, and no cursor
    // is drawn over the result. The upper half only: the OS window's bottom
    // corners are rounded off in the capture.
    const not_red = common.find(moved_img, .{ .x0 = moved_red.x0, .y0 = moved_red.y0, .x1 = moved_red.x1, .y1 = moved_red.y0 + moved_red.height() / 2 }, isNotRed);
    std.debug.print(
        "[gui] cursor on the external window's shaded half: {d} px not red, in {d}x{d} at ({d},{d})\n",
        .{ not_red.n, not_red.width(), not_red.height(), if (not_red.n == 0) 0 else not_red.x0, if (not_red.n == 0) 0 else not_red.y0 },
    );
    if (try g.evalInt("win_getid() == g:zonvie_test_moved && line('.') == 1 && col('.') == 1") != 1) return error.CursorNotInMovedWindow;
    if (not_red.n != 0) return error.CursorDrawnOverExternalChain;
    var main_moved = try g.captureStable(null, 8000);
    defer main_moved.deinit(alloc);
    const stale = common.find(main_moved, common.frameRect(main_moved, try common.view(alloc, log_path, main_moved)), common.isRed);
    std.debug.print("[gui] main window after the move: {d} red px\n", .{stale.n});
    if (stale.n != 0) return error.MainWindowKeptMovedChain;
}
