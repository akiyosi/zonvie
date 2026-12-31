// hscroll_split_islands_ease — under split islands a sideways scroll glides
// in the scrolled window's own pane, and the other panes keep their pixels.
//
// A pane is redrawn only when its terms change, so an ease that the terms
// did not carry would be drawn once, at rest, on the commit. Observed through
// the app's own lines, as hscroll_keys_ease does:
//   [hscroll_seed] offsetPx=<px>                       the shift was seeded
//   [hscroll_draw] dxPx=<px>                           a frame with the offset
//   [split_islands] panes redrawn=<n>/<m> reasons=...  the panes that frame drew
//   [hscroll_rest]                                     the ease came to rest
//
// Three claims:
//   * the offset is planned over several frames and comes to rest;
//   * each of those frames redraws exactly one pane, whole ("/full"): rows
//     drawn over the pane's pixels ("/part") would land at rest;
//   * leftcol lands where Neovim put it.
//
// macOS-only: split islands and the sideways ease are macOS frontend code.

const std = @import("std");
const driver = @import("../../driver.zig");
const Gui = driver.Gui;
const gui_io = @import("../../gui_io.zig");
const app_log = @import("../../app_log.zig");

const log_path = "tmp/gui_hscroll_split_ease.log";
const min_offset_frames = 3;

pub fn run(alloc: std.mem.Allocator) !void {
    std.Io.Dir.cwd().createDirPath(gui_io.io(), "tmp") catch {};
    std.Io.Dir.cwd().deleteFile(gui_io.io(), log_path) catch {};

    var g = try Gui.init(alloc, .{
        .app_args = &.{ "--log", log_path },
        .config_dir = "test/gui/fixtures/config_split_islands",
    });
    defer g.deinit();
    g.activateApp();
    try app_log.waitFramesAfter(alloc, log_path, 1, 1, 0, 10_000);

    try g.exec("execute('set nowrap number sidescroll=1 sidescrolloff=0 mousescroll=ver:3,hor:6 | " ++
        "call setline(1, map(range(1, 30), {_, v -> repeat(\"0123456789abcdefghij\", 20) .. v})) | vsplit')");
    gui_io.sleepNs(800 * std.time.ns_per_ms);
    if (try g.evalInt("winsaveview().leftcol") != 0) return error.DidNotStartAtColumnZero;

    const t0 = try app_log.nowMs(alloc, log_path);
    try g.remoteSend("3zl");
    try app_log.waitForSince(alloc, log_path, "[hscroll_rest]", t0, 5_000);
    if (try g.evalInt("winsaveview().leftcol") != 3) return error.NeovimDidNotScroll;

    const seed = (try app_log.lastLineSince(alloc, log_path, "[hscroll_seed]", t0)) orelse return error.NoSeedLogged;
    defer alloc.free(seed);
    if ((app_log.field(seed, "offsetPx") orelse 0) <= 0) return error.SeedHasTheWrongSign;

    const offset_frames = try app_log.countLinesSince(alloc, log_path, "[hscroll_draw]", t0);
    if (offset_frames < min_offset_frames) return error.SidewaysScrollNotEased;

    const panes = try app_log.linesSince(alloc, log_path, "[split_islands] panes redrawn=", t0);
    defer alloc.free(panes);
    var eased_panes: usize = 0;
    var it = std.mem.splitScalar(u8, panes, '\n');
    while (it.next()) |line| {
        if (std.mem.indexOf(u8, line, "panes redrawn=0/") != null or line.len == 0) continue;
        if (std.mem.indexOf(u8, line, "panes redrawn=1/") == null) return error.AnotherPaneWasRedrawn;
        if (std.mem.indexOf(u8, line, "/part") != null) return error.RowsDrawnAtRestOverAnEasingPane;
        eased_panes += 1;
    }
    std.debug.print("[gui] split hscroll 3zl: offset frames={d} pane redraws={d}\n", .{ offset_frames, eased_panes });
    if (eased_panes < min_offset_frames) return error.PaneNotRedrawnWhileEasing;

    // Mid-ease pictures for a person to look at; nothing is asserted on them.
    try g.remoteSend("6zl");
    var i: usize = 0;
    while (i < 6) : (i += 1) {
        var img = driver.capture.captureMainWindow(alloc, g.app_pid, null) catch break;
        defer img.deinit(alloc);
        var buf: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "tmp/gui_hscroll_split_ease_{d}{s}", .{ i, driver.capture.image_ext }) catch break;
        driver.capture.writeImage(alloc, path, img) catch break;
    }
    gui_io.sleepNs(600 * std.time.ns_per_ms);
}
