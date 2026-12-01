// visual/winblend_scroll_matches_full — scrolling in and under a 'winblend' float.
//
// A row scroll is normally served by copying the back buffer's pixels. A
// blended float's pixels hold the window beneath it as well, so copying them
// would carry that window's text along with the float's; and a copy of the
// window beneath drags the float's pixels with it. Either way the frame after
// the scroll must be the one a full redraw produces.

const std = @import("std");
const fixture = @import("fixture.zig");
const visual = @import("../../visual.zig");
const app_log = @import("../../app_log.zig");
const driver = @import("../../driver.zig");
const gui_io = @import("../../gui_io.zig");

const full_frame_marker = "[trace] event=full_frame_done";
const crop: driver.capture.Crop = .{ .w_pt = 600, .h_pt = 400 };

pub fn run(alloc: std.mem.Allocator) !void {
    try runWith(alloc, "winblend_scroll_matches_full", "tmp/gui_winblend_scroll_matches_full.log", "test/gui/fixtures/config");
}

pub fn runWith(alloc: std.mem.Allocator, name: []const u8, log_path: []const u8, config_dir: []const u8) !void {
    std.Io.Dir.cwd().deleteFile(gui_io.io(), log_path) catch {};
    var g = try fixture.openWithLogConfigAndEnv(alloc, log_path, config_dir, &.{
        .{ "ZONVIE_TEST_FULL_REDRAW", "1" },
    });
    defer g.deinit();

    try g.exec("execute('set laststatus=0 noruler noshowcmd showtabline=0 scrolloff=0 nowrap noswapfile')");
    try g.exec("execute('set guicursor=a:block-blinkon0')");
    // A scroll of up to 'mousescroll' ver rows eases, and an eased frame
    // refuses every copy; the 3-row scrolls below must stay past it.
    try g.exec("execute('set mousescroll=ver:1')");
    // Every line differs, so a row left where it was shows.
    try g.exec("setline(1, map(range(1, 80), 'printf(\"under %02d MMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMM\", v:val)'))");
    try g.exec("execute('hi NormalFloat guibg=#203060 guifg=#ffffff')");
    try g.exec(
        "luaeval('(function() local b = vim.api.nvim_create_buf(false, true) " ++
            "local lines = {} for i = 1, 40 do lines[i] = \"f\" .. i end " ++
            "vim.api.nvim_buf_set_lines(b, 0, -1, false, lines) " ++
            "_G.z_float = vim.api.nvim_open_win(b, false, {relative=\"editor\", row=2, col=4, width=30, height=6}) " ++
            "vim.api.nvim_set_option_value(\"winblend\", 40, {win=_G.z_float}) " ++
            "return 1 end)()')",
    );
    var settled = try g.captureStable(crop, 8000);
    defer settled.deinit(alloc);

    // 1. The float scrolls its own content.
    try expectPartialMatchesFull(alloc, g, name, log_path, settled, "luaeval('vim.fn.win_execute(_G.z_float, \"normal! 4Gzt\")')");
    var after_float = try g.captureStable(crop, 8000);
    defer after_float.deinit(alloc);

    // 2. The window under it scrolls.
    try expectPartialMatchesFull(alloc, g, name, log_path, after_float, "execute('normal! 4Gzt')");
}

/// Run `cmd`, which must change the screen without a full frame, and compare
/// the frame it leaves with a forced full redraw.
fn expectPartialMatchesFull(
    alloc: std.mem.Allocator,
    g: anytype,
    name: []const u8,
    log_path: []const u8,
    before: driver.capture.Image,
    comptime cmd: []const u8,
) !void {
    const start = try app_log.nowMs(alloc, log_path);
    try g.exec(cmd);
    var partial = try g.captureStable(crop, 8000);
    defer partial.deinit(alloc);
    if (visual.regionDiffRatio(before, partial, .{}, 8) == 0) {
        std.debug.print("[gui] {s}: `{s}` never changed the screen\n", .{ name, cmd });
        return error.EditsNotVisible;
    }
    if (try app_log.containsSince(alloc, log_path, full_frame_marker, start)) {
        std.debug.print("[gui] {s}: a full frame drew `{s}`, not a partial one\n", .{ name, cmd });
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
