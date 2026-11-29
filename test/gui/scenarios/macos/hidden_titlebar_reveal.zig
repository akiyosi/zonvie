// hidden_titlebar_reveal — `titlebar_style = "hidden"`: the window buttons
// show only once the pointer has rested in the top band for the drag bar's
// delay (frontend_rules DragBar.reveal_ms), as on every frontend, and hide
// again when it leaves. Before the reveal they take no click: a press where
// the close button will appear leaves the window open.
//
// Seen in captures of the window's top-left corner, where the traffic lights
// sit, against one taken with the pointer away from the band.
//
// macOS only: AppKit's standard window buttons and CGEvent pointer moves.

const std = @import("std");
const driver = @import("../../driver.zig");
const platform = driver.platform;
const Gui = driver.Gui;
const gui_io = @import("../../gui_io.zig");
const visual = @import("../../visual.zig");
const fixture = @import("../visual/fixture.zig");

/// frontend_rules DragBar.reveal_ms.
const reveal_ms = 2000;
/// The traffic lights' corner, in points from the window's top left.
const lights_w_pt = 80.0;
const lights_h_pt = 30.0;
/// The close button's centre, points from the window's top left.
const close_x_pt = 14.0;
const close_y_pt = 14.0;

fn corner(alloc: std.mem.Allocator, g: *Gui) !driver.capture.Image {
    return driver.capture.captureMainWindow(alloc, g.app_pid, null);
}

fn cornerDiff(a: driver.capture.Image, b: driver.capture.Image, bounds: platform.Bounds) f64 {
    const region: visual.Region = .{ .x0 = 0, .y0 = 0, .x1 = lights_w_pt / bounds.w, .y1 = lights_h_pt / bounds.h };
    return visual.regionDiffRatio(a, b, region, 24);
}

pub fn run(alloc: std.mem.Allocator) !void {
    try fixture.requireScreenAccess();
    var g = try Gui.init(alloc, .{ .config_dir = "test/gui/fixtures/config_titlebar_hidden" });
    defer g.deinit();
    g.activateApp();
    // The cursor cell sits under the lights' corner: keep it still.
    try g.exec("execute('set guicursor=a:block-blinkon0')");
    gui_io.sleepNs(1500 * std.time.ns_per_ms);

    const b = g.mainWindowBounds() orelse return error.MainWindowNotFound;
    const away_x = b.x + b.w / 2;
    const away_y = b.y + b.h / 2;
    const band_x = b.x + close_x_pt;
    const band_y = b.y + close_y_pt;

    const restore = platform.moveTo(g.app_pid, away_x, away_y) orelse return error.SkipZigTest;
    defer platform.restorePointer(restore);
    gui_io.sleepNs(800 * std.time.ns_per_ms);
    var base = try corner(alloc, g);
    defer base.deinit(alloc);

    // Into the band, onto the close button's spot.
    _ = platform.moveTo(g.app_pid, band_x, band_y) orelse return error.PointerNotMoved;
    gui_io.sleepNs(600 * std.time.ns_per_ms);
    var early = try corner(alloc, g);
    defer early.deinit(alloc);
    gui_io.sleepNs((reveal_ms + 200) * std.time.ns_per_ms);
    var late = try corner(alloc, g);
    defer late.deinit(alloc);

    // Out of the band again.
    _ = platform.moveTo(g.app_pid, away_x, away_y) orelse return error.PointerNotMoved;
    gui_io.sleepNs(600 * std.time.ns_per_ms);
    var gone = try corner(alloc, g);
    defer gone.deinit(alloc);

    const d_early = cornerDiff(base, early, b);
    const d_late = cornerDiff(base, late, b);
    const d_gone = cornerDiff(base, gone, b);
    std.debug.print("[gui] hidden_titlebar_reveal: corner differs {d:.4} at 0.6s, {d:.4} after the delay, {d:.4} after leaving\n", .{ d_early, d_late, d_gone });
    if (d_late < 0.05) return error.ButtonsNeverShown;
    if (d_early > 0.02) return error.ButtonsShownBeforeDelay;
    if (d_gone > 0.02) return error.ButtonsStayedAfterLeaving;

    // A press on the close button's spot before the reveal closes nothing.
    _ = platform.moveTo(g.app_pid, band_x, band_y) orelse return error.PointerNotMoved;
    gui_io.sleepNs(500 * std.time.ns_per_ms);
    if (!platform.clickAt(g.app_pid, band_x, band_y)) return error.PointerNotMoved;
    gui_io.sleepNs(800 * std.time.ns_per_ms);
    if (g.windowCount() != 1) return error.HiddenCloseButtonTookClick;
}
