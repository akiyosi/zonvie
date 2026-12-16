// visual/shader_window_partial_matches_full — with a window drawn through a
// shader chain, a frame built by partial redraws is pixel-identical to the
// same commit drawn whole.
//
// A frontend that keeps the composed frame and repaints only what changed
// has to run a window's chain again when its rows or its cursor change, lay
// the kept result back where a neighbour's rows changed, and redraw a float
// lying over the window. One window has a chain and a float over it;
// the one beside it has none. Rows of both, the float and the cursor change by
// partial frames; the app is then told to redraw everything
// (ZONVIE_TEST_FULL_REDRAW) and the two captures must match.

const std = @import("std");
const builtin = @import("builtin");
const common = @import("shader_window_common.zig");
const visual = @import("../../visual.zig");
const app_log = @import("../../app_log.zig");
const driver = @import("../../driver.zig");

const log_path = "tmp/gui_shader_window_partial_matches_full.log";
const full_frame_marker = "[trace] event=full_frame_done";
/// Linux logs each frame whose composed picture was repainted in bands
/// (linux/renderer/gl_renderer.zig renderKeptBands), whether the back buffer
/// then took those bands or, having missed a frame, the whole picture.
const partial_frame_marker = "[trace] event=kept_bands";
const crop: driver.capture.Crop = .{ .w_pt = 700, .h_pt = 420 };

/// Whether the app logged `marker` past line `after_line`.
fn seenAfter(alloc: std.mem.Allocator, marker: []const u8, after_line: usize) !bool {
    const lines = try app_log.linesAfter(alloc, log_path, marker, after_line);
    defer alloc.free(lines);
    return lines.len != 0;
}

/// One change drawn by partial frames, then the same state drawn whole: the
/// two must match. `change` is a Vim expression.
fn step(g: *driver.Gui, alloc: std.mem.Allocator, comptime name: []const u8, change: []const u8, before: driver.capture.Image) !driver.capture.Image {
    // By line, not by time: an idle app logs nothing after a forced frame, so
    // the log's last timestamp would be that frame's own.
    const start = try app_log.lineMark(alloc, log_path);
    try g.exec(change);
    var partial = try g.captureStable(crop, 8000);
    defer partial.deinit(alloc);
    if (visual.regionDiffRatio(before, partial, .{}, 8) == 0) {
        std.debug.print("[gui] shader_window_partial_matches_full: {s} never changed the screen\n", .{name});
        return error.ChangeNotVisible;
    }
    if (try seenAfter(alloc, full_frame_marker, start)) {
        std.debug.print("[gui] shader_window_partial_matches_full: a full frame drew {s}; nothing partial was measured\n", .{name});
        return error.ChangeDrawnWhole;
    }
    // On Linux a frame drawn whole for another reason would match trivially.
    if (builtin.os.tag == .linux and !try seenAfter(alloc, partial_frame_marker, start)) {
        std.debug.print("[gui] shader_window_partial_matches_full: {s} drew no partial frame\n", .{name});
        return error.NoPartialFrame;
    }
    const forced = try app_log.lineMark(alloc, log_path);
    driver.platform.forceFullRedraw(g.app_pid);
    try app_log.waitAfter(alloc, log_path, full_frame_marker, forced, 5000);
    var full = try g.captureStable(crop, 8000);
    errdefer full.deinit(alloc);
    try visual.assertRegionUnchanged(alloc, "shader_window_partial_matches_full_" ++ name, partial, full, .{}, .{
        .tol_per_channel = 2,
        .max_diff_ratio = 0,
    });
    return full;
}

pub fn run(alloc: std.mem.Allocator) !void {
    var g = try common.openWithEnv(alloc, log_path, &.{
        .{ "ZONVIE_TEST_FULL_REDRAW", "1" },
    });
    defer g.deinit();

    // The window with the chain is the left one and narrow, so both windows
    // lie inside the crop on a wide screen too.
    try g.exec("setline(1, map(range(1, 12), {_, i -> printf('plain row %d', i)}))");
    try g.exec("execute('leftabove vnew')");
    try g.exec("setline(1, map(range(1, 12), {_, i -> printf('chained row %d', i)}))");
    try g.exec("execute('vertical resize 30')");
    try g.exec("luaeval('(function() local b = vim.api.nvim_create_buf(false, true) " ++
        "vim.api.nvim_buf_set_lines(b, 0, -1, false, {\"float one\", \"float two\"}) " ++
        "_G.z_float = vim.api.nvim_open_win(b, false, {relative=\"win\", win=vim.api.nvim_get_current_win(), row=4, col=4, width=14, height=2, style=\"minimal\"}) " ++
        "return 1 end)()')");
    try g.exec("execute('normal! gg0')");
    try common.define(g, alloc, "win_tint_red");
    try common.assign(g, alloc, log_path, "win_tint_red", "vim.api.nvim_get_current_win()");

    var settled = try g.captureStable(crop, 8000);
    defer settled.deinit(alloc);

    // A row of the window with the chain: its chain runs again.
    var a = try step(g, alloc, "chained_row", "setline(2, 'CHAINED ROW EDITED')", settled);
    defer a.deinit(alloc);
    // A row of the window beside it: the chain's kept result is laid back.
    var b = try step(g, alloc, "plain_row", "setbufline(winbufnr(winnr('#')), 2, 'PLAIN ROW EDITED')", a);
    defer b.deinit(alloc);
    // The float over the window with the chain.
    var c = try step(g, alloc, "float_row", "luaeval('vim.api.nvim_buf_set_lines(vim.api.nvim_win_get_buf(_G.z_float), 0, 1, false, {\"FLOAT EDITED\"})')", b);
    defer c.deinit(alloc);
    // The cursor alone, which the chain's input holds.
    var d = try step(g, alloc, "cursor", "execute('normal! 8G')", c);
    defer d.deinit(alloc);

    // The frame after a forced full redraw lands in a back buffer that
    // missed it and takes the whole composed picture. After a few frames of
    // bands the back buffer takes bands too: that copy is compared here.
    for ([_][]const u8{ "setline(10, 'primer one')", "setline(10, 'primer two')", "setline(10, 'primer three')" }) |primer| {
        try g.exec(primer);
        var img = try g.captureStable(crop, 8000);
        img.deinit(alloc);
    }
    var primed = try g.captureStable(crop, 8000);
    defer primed.deinit(alloc);
    const banded_start = try app_log.lineMark(alloc, log_path);
    var e = try step(g, alloc, "banded_copy", "setline(4, 'BANDS TO THE BACK BUFFER')", primed);
    defer e.deinit(alloc);
    if (builtin.os.tag == .linux) {
        const banded = try seenAfter(alloc, "[trace] event=partial_frame", banded_start);
        std.debug.print("[gui] shader_window_partial_matches_full: the back buffer took bands: {}\n", .{banded});
    }
}
