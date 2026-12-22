// scrollbar_strip_owner — who owns the scrollbar strip at the right edge.
//
// show_mode "always": the scrollbar, always; a press pages or drags and a
// hover sends no 'mousemoveevent' move. "hover" and "scroll": the scrollbar
// only while it is drawn. While it is hidden a press is a grid click and a
// hover sends a move.
//
// A grid click moves the cursor and leaves the topline; a page click moves
// the topline. "Drawn" is read from the window's pixels: the strip against
// the same rows a little to its left.
//
// macOS-only: the pointer is driven with CGEvent (macos_window.zig).

const std = @import("std");
const driver = @import("../../driver.zig");
const platform = driver.platform;
const capture = driver.capture;
const Gui = driver.Gui;
const gui_io = @import("../../gui_io.zig");
const app_log = @import("../../app_log.zig");

const log_path = "tmp/gui_scrollbar_strip_owner.log";

const State = struct { top: i64, cur: i64, moves: i64 };

pub fn run(alloc: std.mem.Allocator) !void {
    if (!platform.accessibilityTrusted()) {
        std.debug.print("[gui] skipped: not trusted for Accessibility, so pointer events cannot be posted.\n", .{});
        return error.SkipZigTest;
    }
    if (!capture.hasScreenAccess()) {
        std.debug.print("[gui] skipped: no Screen Recording permission.\n", .{});
        return error.SkipZigTest;
    }
    std.Io.Dir.cwd().createDirPath(gui_io.io(), "tmp") catch {};

    try hoverMode(alloc);
    try scrollMode(alloc);
    try alwaysMode(alloc);
}

fn launch(alloc: std.mem.Allocator, config_dir: []const u8) !*Gui {
    std.Io.Dir.cwd().deleteFile(gui_io.io(), log_path) catch {};
    const g = try Gui.init(alloc, .{ .app_args = &.{ "--log", log_path }, .config_dir = config_dir });
    errdefer g.deinit();
    g.activateApp();
    try app_log.waitFramesAfter(alloc, log_path, 1, 1, 0, 10_000);
    try g.exec("luaeval('(function() " ++
        "vim.o.guicursor = \"a:block-blinkon0\" " ++
        "local l = {} for i = 1, 800 do l[i] = string.format(\"%3d line\", i) end vim.api.nvim_buf_set_lines(0, 0, -1, false, l) " ++
        "vim.cmd(\"400\") vim.cmd(\"normal! zz\") " ++
        "vim.o.mousemoveevent = true vim.g.mmn = 0 " ++
        "vim.keymap.set({\"n\"}, \"<MouseMove>\", function() vim.g.mm = vim.fn.getmousepos() vim.g.mmn = vim.g.mmn + 1 end) " ++
        "return 1 end)()')");
    gui_io.sleepNs(500 * std.time.ns_per_ms);
    return g;
}

fn state(g: *Gui) !State {
    return .{
        .top = try g.evalInt("line('w0')"),
        .cur = try g.evalInt("line('.')"),
        .moves = try g.evalInt("get(g:, 'mmn', 0)"),
    };
}

fn print(label: []const u8, a: State, b: State) void {
    std.debug.print("[gui] {s}: topline {d} -> {d}, cursor {d} -> {d}, moves +{d}\n", .{ label, a.top, b.top, a.cur, b.cur, b.moves - a.moves });
}

/// The strip's centre, in screen points.
fn stripX(b: platform.Bounds) f64 {
    return b.x + b.w - 7;
}

fn gridX(b: platform.Bounds) f64 {
    return b.x + b.w * 0.5;
}

/// Points per pixel row of the window, below the title bar.
const title_pt = 28.0;

fn yAt(b: platform.Bounds, frac: f64) f64 {
    return b.y + title_pt + (b.h - title_pt) * frac;
}

/// The knob's centre, from the viewport: the strip spans the view's height.
fn knobY(g: *Gui, b: platform.Bounds) !f64 {
    const top = try g.evalInt("line('w0')");
    const bot = try g.evalInt("line('w$')");
    const total = try g.evalInt("line('$')");
    const mid: f64 = @as(f64, @floatFromInt(top + bot)) / 2.0 / @as(f64, @floatFromInt(total));
    return yAt(b, mid);
}

/// Pixels in the strip that differ clearly from the same row 40pt to its
/// left: zero while the bar is hidden.
fn drawnPx(alloc: std.mem.Allocator, g: *Gui, b: platform.Bounds) !u32 {
    var img = try capture.captureMainWindow(alloc, g.app_pid, null);
    defer img.deinit(alloc);
    const scale: f64 = @as(f64, @floatFromInt(img.w)) / b.w;
    const x0: u32 = @intFromFloat((b.w - 14) * scale);
    const x1: u32 = @intFromFloat((b.w - 2) * scale);
    const ref_dx: u32 = @intFromFloat(40 * scale);
    const y0: u32 = @intFromFloat((title_pt + 10) * scale);
    const y1: u32 = @intFromFloat((b.h - 10) * scale);
    var n: u32 = 0;
    var y = y0;
    while (y < y1) : (y += 1) {
        var x = x0;
        while (x < x1) : (x += 1) {
            const p = (y * img.w + x) * 4;
            const r = (y * img.w + x - ref_dx) * 4;
            var d: i32 = 0;
            var c: u32 = 0;
            while (c < 3) : (c += 1) d += @intCast(@abs(@as(i32, img.rgba[p + c]) - @as(i32, img.rgba[r + c])));
            if (d > 60) n += 1;
        }
    }
    return n;
}

fn click(g: *Gui, x: f64, y: f64) !void {
    if (!platform.pressAt(g.app_pid, x, y)) return error.PressRefused;
    gui_io.sleepNs(40 * std.time.ns_per_ms);
    platform.releaseAt(x, y);
    gui_io.sleepNs(400 * std.time.ns_per_ms);
}

fn expectGridClick(a: State, b: State) !void {
    if (b.top != a.top or b.cur == a.cur) return error.StripPressDidNotReachGrid;
}

fn expectPage(a: State, b: State) !void {
    if (b.top <= a.top) return error.StripPressDidNotPage;
}

/// Press the knob, drag it down by `dy` points over `steps`, holding
/// `hold_ms` first, and release.
fn dragKnob(g: *Gui, b: platform.Bounds, dy: f64, hold_ms: u64) !void {
    const x = stripX(b);
    const ky = try knobY(g, b);
    if (!platform.pressAt(g.app_pid, x, ky)) return error.PressRefused;
    var held: u64 = 0;
    var wiggle: f64 = 1;
    while (held < hold_ms) : (held += 100) {
        platform.dragHeldTo(x, ky + wiggle);
        wiggle = -wiggle;
        gui_io.sleepNs(100 * std.time.ns_per_ms);
    }
    var i: u32 = 1;
    while (i <= 20) : (i += 1) {
        platform.dragHeldTo(x, ky + dy * @as(f64, @floatFromInt(i)) / 20.0);
        gui_io.sleepNs(16 * std.time.ns_per_ms);
    }
    gui_io.sleepNs(100 * std.time.ns_per_ms);
    platform.releaseAt(x, ky + dy);
    gui_io.sleepNs(400 * std.time.ns_per_ms);
}

fn hoverMode(alloc: std.mem.Allocator) !void {
    std.debug.print("[gui] --- show_mode hover ---\n", .{});
    const g = try launch(alloc, "test/gui/fixtures/config_scrollbar_hover");
    defer g.deinit();
    const b = g.mainWindowBounds() orelse return error.NoMainWindow;
    const saved = platform.moveTo(g.app_pid, gridX(b), yAt(b, 0.5)) orelse return error.MoveRefused;
    defer platform.restorePointer(saved);
    gui_io.sleepNs(300 * std.time.ns_per_ms);
    const base = try drawnPx(alloc, g, b);
    std.debug.print("[gui] hidden: strip pixels {d}\n", .{base});

    // Regression: a wiggle inside one cell sends nothing, a crossing one move.
    var s0 = try state(g);
    _ = platform.moveTo(g.app_pid, gridX(b) + 1, yAt(b, 0.5));
    gui_io.sleepNs(300 * std.time.ns_per_ms);
    var s1 = try state(g);
    print("grid wiggle", s0, s1);
    if (s1.moves != s0.moves) return error.WiggleSentMove;
    _ = platform.moveTo(g.app_pid, gridX(b) + 40, yAt(b, 0.5));
    gui_io.sleepNs(300 * std.time.ns_per_ms);
    s0 = s1;
    s1 = try state(g);
    print("grid cell crossing", s0, s1);
    if (s1.moves != s0.moves + 1) return error.CrossingMoveCount;

    // 1. Hidden: a press with no hover before it.
    s0 = try state(g);
    try click(g, stripX(b), yAt(b, 0.8));
    s1 = try state(g);
    print("hover hidden, press", s0, s1);
    try expectGridClick(s0, s1);

    // 1b. Entering the strip and pressing at once: the move goes to Neovim.
    _ = platform.moveTo(g.app_pid, gridX(b), yAt(b, 0.5));
    gui_io.sleepNs(700 * std.time.ns_per_ms);
    s0 = try state(g);
    _ = platform.moveTo(g.app_pid, stripX(b), yAt(b, 0.3)) orelse return error.MoveRefused;
    try click(g, stripX(b), yAt(b, 0.3));
    s1 = try state(g);
    print("hover enter+press at once", s0, s1);
    if (s1.moves <= s0.moves) return error.HiddenStripSentNoMove;
    try expectGridClick(s0, s1);

    // A few frames after entering the bar is on screen and takes the press.
    _ = platform.moveTo(g.app_pid, gridX(b), yAt(b, 0.5));
    gui_io.sleepNs(700 * std.time.ns_per_ms);
    s0 = try state(g);
    _ = platform.moveTo(g.app_pid, stripX(b), yAt(b, 0.95)) orelse return error.MoveRefused;
    gui_io.sleepNs(40 * std.time.ns_per_ms);
    try click(g, stripX(b), yAt(b, 0.95));
    s1 = try state(g);
    print("hover enter, press 40ms later", s0, s1);
    try expectPage(s0, s1);

    // 2. Drawn: rest on the strip until the bar is on screen.
    _ = platform.moveTo(g.app_pid, gridX(b), yAt(b, 0.5));
    gui_io.sleepNs(700 * std.time.ns_per_ms);
    _ = platform.moveTo(g.app_pid, stripX(b), yAt(b, 0.92));
    gui_io.sleepNs(600 * std.time.ns_per_ms);
    const px = try drawnPx(alloc, g, b);
    std.debug.print("[gui] hover drawn: strip pixels {d}\n", .{px});
    if (px < base * 2 + 200) return error.BarNotDrawn;
    s0 = try state(g);
    _ = platform.moveTo(g.app_pid, stripX(b) - 1, yAt(b, 0.85));
    gui_io.sleepNs(150 * std.time.ns_per_ms);
    _ = platform.moveTo(g.app_pid, stripX(b) + 1, yAt(b, 0.75));
    gui_io.sleepNs(300 * std.time.ns_per_ms);
    s1 = try state(g);
    print("hover over drawn bar", s0, s1);
    if (s1.moves != s0.moves) return error.DrawnBarSentMove;

    s0 = try state(g);
    try click(g, stripX(b), yAt(b, 0.95));
    s1 = try state(g);
    print("hover drawn, press below knob", s0, s1);
    try expectPage(s0, s1);

    s0 = try state(g);
    try dragKnob(g, b, 60, 0);
    s1 = try state(g);
    print("hover drawn, knob drag", s0, s1);
    if (s1.top <= s0.top) return error.KnobDragDidNotScroll;
}

fn wheel(g: *Gui) !void {
    const mw = platform.mainWindowForPid(g.app_pid) orelse return error.NoMainWindow;
    if (!platform.scrollBegin(g.app_pid, mw)) return error.ScrollRefused;
    var i: u32 = 0;
    while (i < 6) : (i += 1) {
        platform.scrollStep(-30);
        gui_io.sleepNs(16 * std.time.ns_per_ms);
    }
    platform.scrollEnd();
    gui_io.sleepNs(250 * std.time.ns_per_ms);
}

fn scrollMode(alloc: std.mem.Allocator) !void {
    std.debug.print("[gui] --- show_mode scroll ---\n", .{});
    const g = try launch(alloc, "test/gui/fixtures/config_scrollbar_scroll");
    defer g.deinit();
    const b = g.mainWindowBounds() orelse return error.NoMainWindow;
    const saved = platform.moveTo(g.app_pid, gridX(b), yAt(b, 0.5)) orelse return error.MoveRefused;
    defer platform.restorePointer(saved);
    gui_io.sleepNs(2500 * std.time.ns_per_ms);
    const base = try drawnPx(alloc, g, b);
    std.debug.print("[gui] scroll after auto-hide: strip pixels {d}\n", .{base});

    // 3. Hidden: hover sends a move, a press is a grid click.
    var s0 = try state(g);
    _ = platform.moveTo(g.app_pid, stripX(b), yAt(b, 0.3));
    gui_io.sleepNs(300 * std.time.ns_per_ms);
    var s1 = try state(g);
    print("scroll hidden, hover", s0, s1);
    if (s1.moves != s0.moves + 1) return error.HiddenStripSentNoMove;
    s0 = s1;
    try click(g, stripX(b), yAt(b, 0.8));
    s1 = try state(g);
    print("scroll hidden, press", s0, s1);
    try expectGridClick(s0, s1);

    // Right after a wheel scroll the bar is up and takes the press.
    try wheel(g);
    const px = try drawnPx(alloc, g, b);
    std.debug.print("[gui] scroll after wheel: strip pixels {d}\n", .{px});
    if (px < base * 2 + 200) return error.BarNotDrawn;
    s0 = try state(g);
    try click(g, stripX(b), yAt(b, 0.95));
    s1 = try state(g);
    print("scroll visible, press below knob", s0, s1);
    try expectPage(s0, s1);

    // 5. A knob drag held past the hide delay still scrolls.
    gui_io.sleepNs(2500 * std.time.ns_per_ms);
    try wheel(g);
    s0 = try state(g);
    try dragKnob(g, b, 60, 1800);
    s1 = try state(g);
    print("scroll knob drag held 1.8s", s0, s1);
    if (s1.top <= s0.top) return error.HeldKnobDragDidNotScroll;
}

fn alwaysMode(alloc: std.mem.Allocator) !void {
    std.debug.print("[gui] --- show_mode always ---\n", .{});
    const g = try launch(alloc, "test/gui/fixtures/config_scrollbar_always");
    defer g.deinit();
    const b = g.mainWindowBounds() orelse return error.NoMainWindow;
    const saved = platform.moveTo(g.app_pid, gridX(b), yAt(b, 0.5)) orelse return error.MoveRefused;
    defer platform.restorePointer(saved);
    gui_io.sleepNs(300 * std.time.ns_per_ms);
    std.debug.print("[gui] always: strip pixels {d}\n", .{try drawnPx(alloc, g, b)});

    // 4. No moves over the strip, and a press pages.
    var s0 = try state(g);
    _ = platform.moveTo(g.app_pid, stripX(b), yAt(b, 0.3));
    gui_io.sleepNs(150 * std.time.ns_per_ms);
    _ = platform.moveTo(g.app_pid, stripX(b), yAt(b, 0.85));
    gui_io.sleepNs(300 * std.time.ns_per_ms);
    var s1 = try state(g);
    print("always, hover strip", s0, s1);
    if (s1.moves != s0.moves) return error.AlwaysStripSentMove;
    s0 = s1;
    try click(g, stripX(b), yAt(b, 0.95));
    s1 = try state(g);
    print("always, press below knob", s0, s1);
    try expectPage(s0, s1);
}
