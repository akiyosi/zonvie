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

    // Dedupe: a move within the same cell sends nothing more.
    const n0 = try g.evalInt("get(g:, 'mmn', 0)");
    _ = platform.moveTo(g.app_pid, b.x + b.w * 0.30 + 1, b.y + b.h * 0.25);
    gui_io.sleepNs(400 * std.time.ns_per_ms);
    const n1 = try g.evalInt("get(g:, 'mmn', 0)");
    std.debug.print("[gui] same-cell move: count {d} -> {d}\n", .{ n0, n1 });
    if (n1 != n0) return error.SameCellMoveSent;

    // Off: no event reaches Neovim.
    try g.exec("luaeval('(function() vim.o.mousemoveevent = false vim.g.mmn = 0 return 1 end)()')");
    gui_io.sleepNs(300 * std.time.ns_per_ms);
    _ = platform.moveTo(g.app_pid, b.x + b.w * 0.75, b.y + b.h * 0.60);
    _ = platform.moveTo(g.app_pid, b.x + b.w * 0.25, b.y + b.h * 0.85);
    gui_io.sleepNs(500 * std.time.ns_per_ms);
    const off = try g.evalInt("get(g:, 'mmn', 0)");
    std.debug.print("[gui] moves with mousemoveevent off: {d}\n", .{off});
    if (off != 0) return error.MoveSentWithOptionOff;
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
