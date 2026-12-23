// mousemove_event — with 'mousemoveevent' on, resting the pointer (no button)
// over a split window or a float delivers <MouseMove> to Neovim on that
// window's cell, and nothing is delivered with the option off.
//
// Asserted on Neovim's own answer: a <MouseMove> mapping stores
// getmousepos(), whose winid names the window the event's grid resolved to.
//
// macOS-only: the pointer is driven with CGEvent (macos_window.zig).

const std = @import("std");
const driver = @import("../../driver.zig");
const platform = driver.platform;
const Gui = driver.Gui;
const gui_io = @import("../../gui_io.zig");
const app_log = @import("../../app_log.zig");

const log_path = "tmp/gui_mousemove_event.log";

pub fn run(alloc: std.mem.Allocator) !void {
    if (!platform.accessibilityTrusted()) {
        std.debug.print("[gui] skipped: not trusted for Accessibility, so pointer events cannot be posted.\n", .{});
        return error.SkipZigTest;
    }
    std.Io.Dir.cwd().createDirPath(gui_io.io(), "tmp") catch {};
    std.Io.Dir.cwd().deleteFile(gui_io.io(), log_path) catch {};

    var g = try Gui.init(alloc, .{
        .app_args = &.{ "--log", log_path },
        .config_dir = "test/gui/fixtures/config_no_scrollbar",
    });
    defer g.deinit();
    g.activateApp();
    try app_log.waitFramesAfter(alloc, log_path, 1, 1, 0, 10_000);

    // Two side-by-side splits and a float over the upper left quarter.
    try g.exec("luaeval('(function() " ++
        "vim.cmd(\"vsplit\") _G.z_left = vim.api.nvim_get_current_win() vim.cmd(\"wincmd l\") _G.z_right = vim.api.nvim_get_current_win() " ++
        "local b = vim.api.nvim_create_buf(false, true) " ++
        "_G.z_float = vim.api.nvim_open_win(b, false, {relative=\"editor\", row=1, col=1, width=math.floor(vim.o.columns/2)-6, height=math.floor(vim.o.lines/2)-3, style=\"minimal\", border=\"none\"}) " ++
        "vim.o.mousemoveevent = true " ++
        "vim.keymap.set({\"n\"}, \"<MouseMove>\", function() vim.g.mm = vim.fn.getmousepos() vim.g.mmn = (vim.g.mmn or 0) + 1 end) " ++
        "return 1 end)()')");
    gui_io.sleepNs(500 * std.time.ns_per_ms);

    const b = g.mainWindowBounds() orelse return error.NoMainWindow;
    std.debug.print("[gui] main window {d:.0}x{d:.0} at ({d:.0},{d:.0})\n", .{ b.w, b.h, b.x, b.y });
    const saved = platform.moveTo(g.app_pid, b.x + 1, b.y + 1) orelse return error.MoveRefused;
    defer platform.restorePointer(saved);

    try expectHover(g, b.x + b.w * 0.25, b.y + b.h * 0.30, "_G.z_float");
    try expectHover(g, b.x + b.w * 0.25, b.y + b.h * 0.80, "_G.z_left");
    try expectHover(g, b.x + b.w * 0.75, b.y + b.h * 0.50, "_G.z_right");
    try expectHover(g, b.x + b.w * 0.30, b.y + b.h * 0.25, "_G.z_float");

    try expectSameCellDeduped(alloc, g, log_path, b.x + b.w * 0.75, b.y + b.h * 0.50);

    // A drag away and back: the first motion after it names the cell last
    // moved to, and is sent all the same.
    const ax = b.x + b.w * 0.70;
    const ay = b.y + b.h * 0.50;
    _ = platform.moveTo(g.app_pid, ax, ay) orelse return error.MoveRefused;
    gui_io.sleepNs(settle_ns);
    if (!platform.pressAt(g.app_pid, ax, ay)) return error.PressRefused;
    gui_io.sleepNs(settle_ns);
    platform.dragHeldTo(ax + 60, ay);
    gui_io.sleepNs(settle_ns);
    platform.releaseAt(ax + 60, ay);
    gui_io.sleepNs(settle_ns);
    const d0 = try sentMoves(alloc, log_path);
    _ = platform.moveTo(g.app_pid, ax, ay) orelse return error.MoveRefused;
    gui_io.sleepNs(settle_ns);
    const d1 = try sentMoves(alloc, log_path);
    std.debug.print("[gui] back to the hovered cell after a drag: sent {d} -> {d}\n", .{ d0, d1 });
    if (d1 != d0 + 1) return error.MoveAfterDragNotSent;

    // Off: nothing is sent.
    try g.exec("luaeval('(function() vim.o.mousemoveevent = false return 1 end)()')");
    gui_io.sleepNs(300 * std.time.ns_per_ms);
    const off0 = try sentMoves(alloc, log_path);
    _ = platform.moveTo(g.app_pid, b.x + b.w * 0.75, b.y + b.h * 0.60) orelse return error.MoveRefused;
    _ = platform.moveTo(g.app_pid, b.x + b.w * 0.25, b.y + b.h * 0.85) orelse return error.MoveRefused;
    gui_io.sleepNs(500 * std.time.ns_per_ms);
    const off = try sentMoves(alloc, log_path) - off0;
    std.debug.print("[gui] moves with mousemoveevent off: {d}\n", .{off});
    if (off != 0) return error.MoveSentWithOptionOff;
}

const settle_ns = 100 * std.time.ns_per_ms;

/// Moves the app has sent so far. Read from its log, since Neovim itself drops
/// a move that repeats the last cell: a <MouseMove> count cannot tell whether
/// one was sent.
pub fn sentMoves(alloc: std.mem.Allocator, log: []const u8) !usize {
    return app_log.countLinesSince(alloc, log, ") move mod=", 0);
}

/// From (x, y), step right a point at a time until a move is sent: the pointer
/// is then within a point of a cell's left edge, and two more single-point
/// steps stay inside that cell. They must send nothing.
pub fn expectSameCellDeduped(alloc: std.mem.Allocator, g: *Gui, log: []const u8, x: f64, y: f64) !void {
    _ = platform.moveTo(g.app_pid, x, y) orelse return error.MoveRefused;
    gui_io.sleepNs(settle_ns);
    const n0 = try sentMoves(alloc, log);
    var dx: f64 = 1;
    while (try sentMoves(alloc, log) == n0) : (dx += 1) {
        if (dx > 40) return error.NoCellCrossing;
        _ = platform.moveTo(g.app_pid, x + dx, y) orelse return error.MoveRefused;
        gui_io.sleepNs(settle_ns);
    }
    const n1 = try sentMoves(alloc, log);
    var i: u32 = 0;
    while (i < 2) : (i += 1) {
        _ = platform.moveTo(g.app_pid, x + dx + @as(f64, @floatFromInt(i)), y) orelse return error.MoveRefused;
        gui_io.sleepNs(settle_ns);
    }
    const n2 = try sentMoves(alloc, log);
    std.debug.print("[gui] crossing after {d:.0}pt: sent +{d}, then inside the cell: +{d}\n", .{ dx - 1, n1 - n0, n2 - n1 });
    if (n1 != n0 + 1) return error.CrossingMoveCount;
    if (n2 != n1) return error.SameCellMoveSent;
}

/// Move the pointer to (x, y) and wait for <MouseMove> to name `win`.
fn expectHover(g: *Gui, x: f64, y: f64, comptime win: []const u8) !void {
    try g.exec("luaeval('(function() vim.g.mm = nil return 1 end)()')");
    var attempt: u32 = 0;
    while (attempt < 3) : (attempt += 1) {
        _ = platform.moveTo(g.app_pid, x + @as(f64, @floatFromInt(attempt)) * 9, y) orelse return error.MoveRefused;
        var tries: u32 = 0;
        while (tries < 15) : (tries += 1) {
            gui_io.sleepNs(100 * std.time.ns_per_ms);
            const hit = try g.evalInt("luaeval('vim.g.mm and vim.g.mm.winid == " ++ win ++ " and 1 or 0')");
            if (hit == 1) {
                const line = try g.evalInt("luaeval('vim.g.mm.winrow')");
                const col = try g.evalInt("luaeval('vim.g.mm.wincol')");
                std.debug.print("[gui] hover ({d:.0},{d:.0}) -> {s} winrow={d} wincol={d}\n", .{ x, y, win, line, col });
                if (line < 1 or col < 1) return error.HoverCellOutsideWindow;
                return;
            }
        }
    }
    const got = g.evalInt("luaeval('vim.g.mm and vim.g.mm.winid or -1')") catch -2;
    std.debug.print("[gui] hover ({d:.0},{d:.0}) never named {s}; last winid {d}\n", .{ x, y, win, got });
    return error.HoverMissedWindow;
}
