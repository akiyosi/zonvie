// visual/partial_matches_full_winblend — a 'winblend' float shows what is under it.
//
// A float's blended background is composited over the layers beneath it. Two
// things have to hold. The text under the float is visible through it, and
// stops being visible when that text goes away. And a partial redraw leaves
// the pixels a full redraw would: the back buffer keeps its previous content,
// so a blended background drawn again over its own earlier output would
// darken a little with every repaint of the rows around it.

const std = @import("std");
const fixture = @import("fixture.zig");
const visual = @import("../../visual.zig");
const app_log = @import("../../app_log.zig");
const driver = @import("../../driver.zig");
const gui_io = @import("../../gui_io.zig");

const full_frame_marker = "[trace] event=full_frame_done";
const crop: driver.capture.Crop = .{ .w_pt = 600, .h_pt = 400 };

const dense = "MMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMM";

/// Inside the float, on rows where the float itself has no text and the
/// window beneath has `dense`.
const float_interior: visual.Region = .{ .x0 = 0.08, .x1 = 0.40, .y0 = 0.10, .y1 = 0.19 };

pub fn run(alloc: std.mem.Allocator) !void {
    try runWith(alloc, "partial_matches_full_winblend", "tmp/gui_partial_matches_full_winblend.log", "test/gui/fixtures/config");
}

pub fn runWith(alloc: std.mem.Allocator, name: []const u8, log_path: []const u8, config_dir: []const u8) !void {
    std.Io.Dir.cwd().deleteFile(gui_io.io(), log_path) catch {};
    var g = try fixture.openWithLogConfigAndEnv(alloc, log_path, config_dir, &.{
        .{ "ZONVIE_TEST_FULL_REDRAW", "1" },
    });
    defer g.deinit();

    const under = "['row one', '" ++ dense ++ "', '" ++ dense ++ "', '" ++ dense ++ "', '" ++ dense ++ "', '" ++ dense ++ "', 'row seven', 'row eight']";
    try g.exec("setline(1, " ++ under ++ ")");
    try g.exec("execute('hi NormalFloat guibg=#203060 guifg=#ffffff')");

    // Rows 1..5 of the editor; only the float's first line has text.
    try g.exec(
        "luaeval('(function() local b = vim.api.nvim_create_buf(false, true) " ++
            "vim.api.nvim_buf_set_lines(b, 0, -1, false, {\"FLOAT\", \"\", \"\", \"\", \"\"}) " ++
            "_G.z_buf = b " ++
            "_G.z_float = vim.api.nvim_open_win(b, false, {relative=\"editor\", row=1, col=4, width=30, height=5}) " ++
            "vim.api.nvim_set_option_value(\"winblend\", 40, {win=_G.z_float}) " ++
            "return 1 end)()')",
    );
    var blended = try g.captureStable(crop, 8000);
    defer blended.deinit(alloc);

    // The text under the float goes away: it was showing through, so the
    // float's own interior changes.
    const edits_start = try app_log.nowMs(alloc, log_path);
    try g.exec("setline(3, ['', '', ''])");
    var under_blank = try g.captureStable(crop, 8000);
    defer under_blank.deinit(alloc);
    const seen_through = visual.regionDiffRatio(blended, under_blank, float_interior, 8);
    std.debug.print("[gui] {s}: float interior changed with the text under it: {d:.4}\n", .{ name, seen_through });
    if (seen_through == 0) return error.FloatNotSeeThrough;

    // And comes back: the same pixels as before, with nothing accumulated.
    try g.exec("setline(3, ['" ++ dense ++ "', '" ++ dense ++ "', '" ++ dense ++ "'])");
    var restored = try g.captureStable(crop, 8000);
    defer restored.deinit(alloc);
    try visual.assertRegionUnchanged(alloc, name, blended, restored, .{}, .{
        .tol_per_channel = 2,
        .max_diff_ratio = 0,
    });

    // The float's own rows change too.
    try g.exec("luaeval('vim.api.nvim_buf_set_lines(_G.z_buf, 2, 3, false, {\"inside\"})')");
    var partial = try g.captureStable(crop, 8000);
    defer partial.deinit(alloc);
    if (visual.regionDiffRatio(restored, partial, .{}, 8) == 0) return error.EditsNotVisible;
    if (try app_log.containsSince(alloc, log_path, full_frame_marker, edits_start)) {
        std.debug.print("[gui] {s}: a full frame drew the edits, not a partial one\n", .{name});
        return error.EditsDrawnWhole;
    }

    const forced = try app_log.nowMs(alloc, log_path);
    driver.platform.forceFullRedraw(g.app_pid);
    try app_log.waitForSince(alloc, log_path, full_frame_marker, forced, 5000);
    var full = try g.captureStable(crop, 8000);
    defer full.deinit(alloc);

    try visual.assertRegionUnchanged(alloc, name, partial, full, .{}, .{
        .tol_per_channel = 2,
        .max_diff_ratio = 0,
    });
}
