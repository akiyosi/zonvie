// hscrollbar_follows_leftcol — with [scrollbar] horizontal = true the main
// surface gives up a strip under its grid, and the bar in it follows the
// sideways view of the window the cursor is in.
//
// Read from the app's own `[hscrollbar]` line, as scrollbar_follows_own_surface
// reads `[scrollbar]`: the line carries the view the knob is placed from.
// Scrolled from the keyboard for the same reason as there.
//
// Four claims:
//   * a 'nowrap' window with a line longer than itself reports that line's
//     width and column 0;
//   * `zl` moves the reported leftcol by what Neovim moved;
//   * under 'wrap' nothing scrolls sideways (contentCols 0).
//   * a longer line scrolled into view from above or below lengthens the bar
//     after the scroll stops.
//
// macOS-only: SurfaceScrollbarController is macOS frontend code.

const std = @import("std");
const driver = @import("../../driver.zig");
const platform = driver.platform;
const Gui = driver.Gui;
const gui_io = @import("../../gui_io.zig");
const app_log = @import("../../app_log.zig");

const log_path = "tmp/gui_hscrollbar.log";
const marker = "[hscrollbar]";

const Report = struct { leftcol: i64, text_cols: i64, content_cols: i64 };

fn last(alloc: std.mem.Allocator, since_ms: f64) !?Report {
    const line = (try app_log.lastLineSince(alloc, log_path, marker, since_ms)) orelse return null;
    defer alloc.free(line);
    return .{
        .leftcol = @intFromFloat(app_log.field(line, "leftcol") orelse return null),
        .text_cols = @intFromFloat(app_log.field(line, "textCols") orelse return null),
        .content_cols = @intFromFloat(app_log.field(line, "contentCols") orelse return null),
    };
}

/// The first report since `since_ms` that `pred` accepts.
fn waitReport(alloc: std.mem.Allocator, since_ms: f64, comptime pred: fn (Report) bool) !Report {
    var timer = gui_io.Timer.start();
    var seen: ?Report = null;
    while (timer.read() / std.time.ns_per_ms < 5_000) {
        if (try last(alloc, since_ms)) |r| {
            seen = r;
            if (pred(r)) return r;
        }
        gui_io.sleepNs(50 * std.time.ns_per_ms);
    }
    std.debug.print("[gui] hscrollbar: last report {any}\n", .{seen});
    return error.HorizontalBarDidNotReport;
}

pub fn run(alloc: std.mem.Allocator) !void {
    std.Io.Dir.cwd().createDirPath(gui_io.io(), "tmp") catch {};
    std.Io.Dir.cwd().deleteFile(gui_io.io(), log_path) catch {};

    var g = try Gui.init(alloc, .{
        .app_args = &.{ "--log", log_path },
        .config_dir = "test/gui/fixtures/config_hscrollbar",
    });
    defer g.deinit();
    g.activateApp();
    try app_log.waitFramesAfter(alloc, log_path, 1, 1, 0, 10_000);

    const t0 = try app_log.nowMs(alloc, log_path);
    try g.exec("execute('set nowrap sidescroll=1 sidescrolloff=0 | call setline(1, [repeat(\"x\", 400), \"short\"])')");
    const start = try waitReport(alloc, t0, struct {
        fn ok(r: Report) bool {
            return r.content_cols == 400 and r.leftcol == 0 and r.text_cols > 0;
        }
    }.ok);
    if (start.text_cols >= 400) return error.WindowWiderThanTheLine;

    const t1 = try app_log.nowMs(alloc, log_path);
    try g.remoteSend("25zl");
    _ = try waitReport(alloc, t1, struct {
        fn ok(r: Report) bool {
            return r.leftcol == 25 and r.content_cols == 400;
        }
    }.ok);
    const nvim_leftcol = try g.evalInt("winsaveview().leftcol");
    if (nvim_leftcol != 25) return error.NeovimDidNotScroll;

    const t2 = try app_log.nowMs(alloc, log_path);
    try g.exec("execute('set wrap')");
    _ = try waitReport(alloc, t2, struct {
        fn ok(r: Report) bool {
            return r.content_cols == 0 and r.leftcol == 0;
        }
    }.ok);
    std.debug.print("[gui] hscrollbar: textCols={d}, followed leftcol 0 -> 25 -> wrap\n", .{start.text_cols});

    // The bar answers a real pointer ("always" mode keeps it drawn). Back to
    // column 0, where the knob starts at the strip's left end.
    try g.exec("execute('set nowrap | normal! 0')");
    gui_io.sleepNs(400 * std.time.ns_per_ms);
    if (try g.evalInt("winsaveview().leftcol") != 0) return error.DidNotReturnToColumnZero;
    const b = g.mainWindowBounds() orelse return error.MainWindowNotFound;
    // The strip's centre line: the scroller's thickness is 15 or 16 pt.
    const y = b.y + b.h - 7;

    // Drag the knob right.
    const x0 = b.x + 30;
    if (!platform.pressAt(g.app_pid, x0, y)) return error.PressRefused;
    var i: u32 = 1;
    while (i <= 20) : (i += 1) {
        platform.dragHeldTo(x0 + 120.0 * @as(f64, @floatFromInt(i)) / 20.0, y);
        gui_io.sleepNs(16 * std.time.ns_per_ms);
    }
    gui_io.sleepNs(100 * std.time.ns_per_ms);
    platform.releaseAt(x0 + 120, y);
    gui_io.sleepNs(500 * std.time.ns_per_ms);
    const dragged = try g.evalInt("winsaveview().leftcol");
    // The statusline and the command line stayed where they were: the press
    // was the bar's, not a click on the grid's last rows.
    if (try g.evalInt("line('.')") != 1) return error.StripPressReachedTheGrid;

    // A press on the track left of the knob pages back.
    if (!platform.pressAt(g.app_pid, b.x + 50, y)) return error.PressRefused;
    gui_io.sleepNs(40 * std.time.ns_per_ms);
    platform.releaseAt(b.x + 50, y);
    gui_io.sleepNs(500 * std.time.ns_per_ms);
    const paged = try g.evalInt("winsaveview().leftcol");

    std.debug.print("[gui] hscrollbar: knob drag leftcol 0 -> {d}, track press -> {d}\n", .{ dragged, paged });
    if (dragged < 20) return error.KnobDragDidNotScroll;
    if (paged >= dragged) return error.TrackPressDidNotPage;

    // A long line a vertical scroll brings into view lengthens the bar once
    // the scroll has stopped. That report follows no redraw of Neovim's own,
    // so the frontend has to pick it up without one.
    const t3 = try app_log.nowMs(alloc, log_path);
    try g.exec("execute('normal! 0') .. execute('set scrolloff=0') .. " ++
        "setline(1, map(range(1, 300), 'v:val == 150 ? repeat(\"z\", 500) : \"ab\"'))");
    _ = try waitReport(alloc, t3, struct {
        fn ok(r: Report) bool {
            return r.content_cols == 2;
        }
    }.ok);
    const t4 = try app_log.nowMs(alloc, log_path);
    try g.remoteSend("150Gzt");
    _ = try waitReport(alloc, t4, struct {
        fn ok(r: Report) bool {
            return r.content_cols == 500;
        }
    }.ok);
    std.debug.print("[gui] hscrollbar: a line scrolled into view lengthened the bar 2 -> 500\n", .{});
}
