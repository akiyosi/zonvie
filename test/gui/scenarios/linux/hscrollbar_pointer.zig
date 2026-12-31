// hscrollbar_pointer — with [scrollbar] horizontal = true the Linux bar under
// the grid answers a real pointer: dragging its knob to the right end scrolls
// a 'nowrap' window sideways, and a press on the track left of the knob pages
// back. Driven through the compositor's virtual pointer.
//
// Linux-only: linux/scrollbar.zig's input path for the horizontal axis.

const std = @import("std");
const driver = @import("../../driver.zig");
const platform = driver.platform;
const Gui = driver.Gui;
const app_log = @import("../../app_log.zig");
const gui_io = @import("../../gui_io.zig");

const log_path = "tmp/gui_hscrollbar_pointer.log";

pub fn run(alloc: std.mem.Allocator) !void {
    var ptr = platform.pointer() orelse {
        std.debug.print("[gui] skipped: no virtual pointer on this compositor\n", .{});
        return error.SkipZigTest;
    };
    defer ptr.deinit();

    std.Io.Dir.cwd().createDirPath(gui_io.io(), "tmp") catch {};
    std.Io.Dir.cwd().deleteFile(gui_io.io(), log_path) catch {};
    var g = try Gui.init(alloc, .{
        .app_args = &.{ "--log", log_path },
        // show_mode = "always", horizontal = true, the vertical bar overlaid.
        .config_dir = "test/gui/fixtures/config_hscrollbar",
    });
    defer g.deinit();
    g.activateApp();
    try app_log.waitFramesAfter(alloc, log_path, 1, 1, 0, 10_000);

    // One line far wider than any window: the knob is at its minimum length
    // or little more, at the left end of the track.
    try g.exec("execute('enew | setlocal nowrap | call setline(1, repeat(\"x\", 2000))')");
    try g.exec("execute('normal! gg0')");
    gui_io.sleepNs(500 * std.time.ns_per_ms);
    const b = g.mainWindowBounds() orelse return error.MainWindowNotFound;

    // The editor view inside the window's chrome, logical px.
    const v = try app_log.viewInsets(alloc, log_path);
    // The track's centre line, 2 + 6 logical px up from the view's bottom edge.
    const y = b.y + b.h - v.bottom - 8;
    const left = b.x + v.left;
    const right = b.x + b.w - v.right;
    // At column 0 the knob starts at the left end of the track, 2 px in, and
    // is at least 20 px long.
    ptr.drag(.{ left + 12, y }, .{ right - 4, y }, 12);
    gui_io.sleepNs(600 * std.time.ns_per_ms);
    const dragged = try g.evalInt("winsaveview().leftcol");

    // The knob is at the right end now: a press near the left end is on the
    // track before it, which pages left.
    ptr.click(left + 20, y, @import("../../linux_pointer.zig").btn_left);
    gui_io.sleepNs(600 * std.time.ns_per_ms);
    const paged = try g.evalInt("winsaveview().leftcol");

    // A press in the strip is never the grid's: the cursor stays on line 1.
    const line = try g.evalInt("line('.')");

    std.debug.print("[gui] leftcol after drag={d} after track press={d} line={d}\n", .{ dragged, paged, line });
    if (dragged <= 0) return error.KnobDragDidNotScroll;
    if (paged >= dragged) return error.TrackPressDidNotPage;
    if (line != 1) return error.StripPressReachedTheGrid;

    // The longest visible line is measured once a scroll has rested, and that
    // report comes with no flush after it: the bar reads the view again on
    // its own, with no key or pointer event following the scroll.
    // "abc", not "ab": "contentCols=2" would also match the 2000 above.
    var mark = try app_log.lineMark(alloc, log_path);
    try g.exec("execute('enew! | setlocal nowrap scrolloff=0')");
    try g.exec("setline(1, map(range(1, 300), 'v:val == 150 ? repeat(\"z\", 500) : \"abc\"'))");
    try app_log.waitAfter(alloc, log_path, "contentCols=3", mark, 2_000);
    mark = try app_log.lineMark(alloc, log_path);
    try g.remoteSend("150Gzt");
    try app_log.waitAfter(alloc, log_path, "contentCols=500", mark, 1_000);
    mark = try app_log.lineMark(alloc, log_path);
    try g.remoteSend("ggzt");
    try app_log.waitAfter(alloc, log_path, "contentCols=3", mark, 1_000);
}
