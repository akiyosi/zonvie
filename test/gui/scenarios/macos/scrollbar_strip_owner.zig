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
const mousemove_event = @import("mousemove_event.zig");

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

/// Less than the knob's area over an 800-line buffer (about 170 square points).
const knob_area_min = 80;

/// More lines than a page: a drag that only paged, or stopped early, falls short.
const drag_lines_min = 50;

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

/// Area of the strip, in square points so that it is the same on a 1x and a 2x
/// display, that differs clearly from the same rows 40pt to its left: only the
/// window's edge while the bar is hidden.
fn drawnArea(alloc: std.mem.Allocator, g: *Gui, b: platform.Bounds) !u32 {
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
    return @intFromFloat(@as(f64, @floatFromInt(n)) / (scale * scale));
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
    // Still: any motion would push the hide deadline out.
    gui_io.sleepNs(hold_ms * std.time.ns_per_ms);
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
    const base = try drawnArea(alloc, g, b);
    std.debug.print("[gui] hidden: strip area {d}\n", .{base});

    // Regression: motion inside one cell sends nothing, a crossing one move.
    try mousemove_event.expectSameCellDeduped(alloc, g, log_path, gridX(b), yAt(b, 0.5));
    var s0 = try state(g);
    _ = platform.moveTo(g.app_pid, gridX(b) + 80, yAt(b, 0.5)) orelse return error.MoveRefused;
    gui_io.sleepNs(300 * std.time.ns_per_ms);
    var s1 = try state(g);
    print("grid cell crossing", s0, s1);
    if (s1.moves != s0.moves + 1) return error.CrossingMoveCount;

    // 1. Hidden: a press with no hover before it.
    s0 = try state(g);
    try click(g, stripX(b), yAt(b, 0.8));
    s1 = try state(g);
    print("hover hidden, press", s0, s1);
    try expectGridClick(s0, s1);

    // 1b. Entering the strip and pressing at once: the move goes to Neovim.
    _ = platform.moveTo(g.app_pid, gridX(b), yAt(b, 0.5)) orelse return error.MoveRefused;
    gui_io.sleepNs(700 * std.time.ns_per_ms);
    s0 = try state(g);
    _ = platform.moveTo(g.app_pid, stripX(b), yAt(b, 0.3)) orelse return error.MoveRefused;
    try click(g, stripX(b), yAt(b, 0.3));
    s1 = try state(g);
    print("hover enter+press at once", s0, s1);
    if (s1.moves <= s0.moves) return error.HiddenStripSentNoMove;
    try expectGridClick(s0, s1);

    // A few frames after entering the bar is on screen and takes the press.
    _ = platform.moveTo(g.app_pid, gridX(b), yAt(b, 0.5)) orelse return error.MoveRefused;
    gui_io.sleepNs(700 * std.time.ns_per_ms);
    s0 = try state(g);
    _ = platform.moveTo(g.app_pid, stripX(b), yAt(b, 0.95)) orelse return error.MoveRefused;
    gui_io.sleepNs(150 * std.time.ns_per_ms);
    try click(g, stripX(b), yAt(b, 0.95));
    s1 = try state(g);
    print("hover enter, press 150ms later", s0, s1);
    try expectPage(s0, s1);

    // 2. Drawn: rest on the strip until the bar is on screen.
    _ = platform.moveTo(g.app_pid, gridX(b), yAt(b, 0.5)) orelse return error.MoveRefused;
    gui_io.sleepNs(700 * std.time.ns_per_ms);
    _ = platform.moveTo(g.app_pid, stripX(b), yAt(b, 0.92)) orelse return error.MoveRefused;
    gui_io.sleepNs(600 * std.time.ns_per_ms);
    const px = try drawnArea(alloc, g, b);
    std.debug.print("[gui] hover drawn: strip area {d}\n", .{px});
    if (px < base + knob_area_min) return error.BarNotDrawn;
    s0 = try state(g);
    _ = platform.moveTo(g.app_pid, stripX(b) - 1, yAt(b, 0.85)) orelse return error.MoveRefused;
    gui_io.sleepNs(150 * std.time.ns_per_ms);
    _ = platform.moveTo(g.app_pid, stripX(b) + 1, yAt(b, 0.75)) orelse return error.MoveRefused;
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
    if (s1.top < s0.top + drag_lines_min) return error.KnobDragDidNotScroll;

    try expectFadingBarTakes(alloc, g, b);
}

/// Back onto the strip while the bar still fades out: it is on screen, so it
/// takes the motion and the press. The fade lasts 300ms; a slow machine can
/// come back after its end, where the grid is right, so one of a few tries
/// has to find the bar.
fn expectFadingBarTakes(alloc: std.mem.Allocator, g: *Gui, b: platform.Bounds) !void {
    var kept_move = false;
    var kept_press = false;
    var i: u32 = 0;
    while (i < 3) : (i += 1) {
        try leaveShownBar(g, b);
        const m0 = try mousemove_event.sentMoves(alloc, log_path);
        _ = platform.moveTo(g.app_pid, stripX(b), yAt(b, 0.7)) orelse return error.MoveRefused;
        gui_io.sleepNs(300 * std.time.ns_per_ms);
        const m1 = try mousemove_event.sentMoves(alloc, log_path);
        if (m1 == m0) kept_move = true;

        try g.exec("luaeval('(function() vim.cmd(\"400\") vim.cmd(\"normal! zz\") return 1 end)()')");
        const s0 = try state(g);
        try leaveShownBar(g, b);
        _ = platform.moveTo(g.app_pid, stripX(b), yAt(b, 0.95)) orelse return error.MoveRefused;
        try click(g, stripX(b), yAt(b, 0.95));
        const s1 = try state(g);
        if (s1.top > s0.top) kept_press = true;
        std.debug.print("[gui] back onto the fading bar: sent +{d}, press topline {d} -> {d}\n", .{ m1 - m0, s0.top, s1.top });
    }
    if (!kept_move) return error.FadingBarSentMove;
    if (!kept_press) return error.FadingBarLostPress;
}

/// Show the bar, then leave the strip and wait for its fade-out to begin.
fn leaveShownBar(g: *Gui, b: platform.Bounds) !void {
    _ = platform.moveTo(g.app_pid, stripX(b), yAt(b, 0.9)) orelse return error.MoveRefused;
    gui_io.sleepNs(600 * std.time.ns_per_ms);
    _ = platform.moveTo(g.app_pid, gridX(b), yAt(b, 0.5)) orelse return error.MoveRefused;
    gui_io.sleepNs(50 * std.time.ns_per_ms);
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
    const base = try drawnArea(alloc, g, b);
    std.debug.print("[gui] scroll after auto-hide: strip area {d}\n", .{base});

    // 3. Hidden: hover sends a move, a press is a grid click.
    var s0 = try state(g);
    _ = platform.moveTo(g.app_pid, stripX(b), yAt(b, 0.3)) orelse return error.MoveRefused;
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
    const px = try drawnArea(alloc, g, b);
    std.debug.print("[gui] scroll after wheel: strip area {d}\n", .{px});
    if (px < base + knob_area_min) return error.BarNotDrawn;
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
    if (s1.top < s0.top + drag_lines_min) return error.HeldKnobDragDidNotScroll;
}

fn alwaysMode(alloc: std.mem.Allocator) !void {
    std.debug.print("[gui] --- show_mode always ---\n", .{});
    const g = try launch(alloc, "test/gui/fixtures/config_scrollbar_always");
    defer g.deinit();
    const b = g.mainWindowBounds() orelse return error.NoMainWindow;
    const saved = platform.moveTo(g.app_pid, gridX(b), yAt(b, 0.5)) orelse return error.MoveRefused;
    defer platform.restorePointer(saved);
    gui_io.sleepNs(300 * std.time.ns_per_ms);
    std.debug.print("[gui] always: strip area {d}\n", .{try drawnArea(alloc, g, b)});

    // 4. No moves over the strip, and a press pages.
    var s0 = try state(g);
    _ = platform.moveTo(g.app_pid, stripX(b), yAt(b, 0.3)) orelse return error.MoveRefused;
    gui_io.sleepNs(150 * std.time.ns_per_ms);
    _ = platform.moveTo(g.app_pid, stripX(b), yAt(b, 0.85)) orelse return error.MoveRefused;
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
