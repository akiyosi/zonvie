// ext_float_panels — a completion popupmenu in an external float (a stock
// Neovim's nvim_open_win external=true) is a popup of that external window,
// drawn there under its cursor; once the external window is closed the
// popupmenu is a popup of the main window again and the app keeps running.
//
// Linux-only: linux/popup_place.zig hostSurface and linux/panel_popup.zig
// surfaceClosing.

const std = @import("std");
const driver = @import("../../driver.zig");
const app_log = @import("../../app_log.zig");
const gui_io = @import("../../gui_io.zig");

const log_path = "tmp/gui_ext_float_panels.log";

pub fn run(alloc: std.mem.Allocator) !void {
    std.Io.Dir.cwd().createDirPath(gui_io.io(), "tmp") catch {};
    std.Io.Dir.cwd().deleteFile(gui_io.io(), log_path) catch {};
    var g = try driver.Gui.init(alloc, .{
        .app_args = &.{ "--extpopup", "--log", log_path },
        .config_dir = "test/gui/fixtures/config",
    });
    defer g.deinit();
    g.activateApp();
    try app_log.waitFramesAfter(alloc, log_path, 1, 1, 0, 10_000);

    var mark = try app_log.lineMark(alloc, log_path);
    try g.exec("luaeval('vim.api.nvim_open_win(0, true, {external=true, width=60, height=12})')");
    try app_log.waitAfter(alloc, log_path, "[external_window] open", mark, 5_000);
    gui_io.sleepNs(500 * std.time.ns_per_ms);

    mark = try app_log.lineMark(alloc, log_path);
    try g.exec("execute('call setline(1, [\"alpha\", \"alphabet\", \"alpine\", \"\"]) | normal! G')");
    try g.exec("feedkeys(\"Aal\\<C-n>\", \"t\")");
    // A popup of the external window's surface, then drawn there.
    try app_log.waitAfter(alloc, log_path, "[panel_popup] show popupmenu on surface ", mark, 5_000);
    try app_log.waitAfter(alloc, log_path, "[overlay] popupmenu", mark, 5_000);
    const pum = try g.evalInt("pumvisible()");
    const shown = try app_log.linesAfter(alloc, log_path, "[panel_popup] show popupmenu on surface ", mark);
    defer alloc.free(shown);
    if (std.mem.endsWith(u8, std.mem.trimEnd(u8, shown, "\n"), " surface 1")) return error.PopupmenuNotOnExternalWindow;

    // With the external window closed, the menu opened again in the main
    // window is a popup of the main window.
    try g.exec("feedkeys(\"\\<Esc>\", \"t\")");
    gui_io.sleepNs(300 * std.time.ns_per_ms);
    try g.exec("execute('close')");
    gui_io.sleepNs(300 * std.time.ns_per_ms);
    mark = try app_log.lineMark(alloc, log_path);
    try g.exec("feedkeys(\"oal\\<C-n>\", \"t\")");
    try app_log.waitAfter(alloc, log_path, "[panel_popup] show popupmenu on surface 1", mark, 5_000);
    const alive = try g.evalInt("1");
    std.debug.print("[gui] ext float panels: pumvisible={d}, alive after close={d}\n", .{ pum, alive });
    if (pum != 1) return error.PopupmenuNotShown;
}
