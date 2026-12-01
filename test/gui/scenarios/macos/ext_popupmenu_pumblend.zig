// ext_popupmenu_pumblend — 'pumblend' thins zonvie's own popupmenu.
//
// With ext_popupmenu the menu is a window of its own, so 'pumblend' cannot
// composite it inside the editor's surface: the window's fill takes the
// blend's alpha and the Pmenu cells let that fill through, for the window
// system to composite over whatever is behind. A capture of the menu window
// alone shows it: the same Pmenu cell is the opaque Pmenu colour without a
// blend and something else with one.

const std = @import("std");
const driver = @import("../../driver.zig");
const gui_io = @import("../../gui_io.zig");
const Gui = driver.Gui;
const platform = driver.platform;

const Rgb = [3]u8;

fn menuWindow(g: *Gui, main_number: u32) ?platform.MainWindow {
    var wins: [16]platform.MainWindow = undefined;
    const n = platform.windowsForPid(g.app_pid, &wins);
    for (wins[0..n]) |w| {
        if (w.number != main_number and w.bounds.w > 40 and w.bounds.h > 20) return w;
    }
    return null;
}

/// Open the menu under `pumblend` and return the colour of a Pmenu cell with
/// no text in it: right of the words, on a row that is not selected.
fn pmenuCell(alloc: std.mem.Allocator, g: *Gui, main_number: u32, base: u32, comptime pumblend: []const u8) !Rgb {
    try g.exec("execute('set pumblend=" ++ pumblend ++ "')");
    try g.exec("setline(2, '')");
    try g.remoteSend("2Gia<C-n>");
    try g.waitWindowCount(base + 1, 10_000);
    gui_io.sleepNs(800 * std.time.ns_per_ms);
    const w = menuWindow(g, main_number) orelse return error.MenuWindowNotFound;
    var img = try driver.capture.captureWindow(alloc, w.number);
    defer img.deinit(alloc);
    const x = img.w - 40;
    const y = img.h / 2 + 20;
    const p = img.rgba[(y * img.w + x) * 4 ..][0..4];
    std.debug.print("[gui] ext_popupmenu_pumblend: pumblend={s} cell {d},{d},{d} alpha {d}\n", .{ pumblend, p[0], p[1], p[2], p[3] });
    try g.remoteSend("<C-e><Esc>");
    try g.waitWindowCount(base, 10_000);
    return .{ p[0], p[1], p[2] };
}

fn distance(a: Rgb, b: Rgb) u32 {
    var d: u32 = 0;
    for (a, b) |x, y| d += @abs(@as(i32, x) - @as(i32, y));
    return d;
}

pub fn run(alloc: std.mem.Allocator) !void {
    var g = try Gui.init(alloc, .{ .app_args = &.{"--extpopup"} });
    defer g.deinit();
    g.activateApp();
    gui_io.sleepNs(1500 * std.time.ns_per_ms);
    const main = platform.mainWindowForPid(g.app_pid) orelse return error.MainWindowNotFound;
    const base = g.windowCount();

    try g.exec("setline(1, ['apple apricot avocado almond', ''])");
    try g.exec("execute('set completeopt=menu,menuone')");
    try g.exec("execute('hi Pmenu guibg=#402050 guifg=#ffffff')");

    const plain = try pmenuCell(alloc, g, main.number, base, "0");
    const blended = try pmenuCell(alloc, g, main.number, base, "30");
    const more = try pmenuCell(alloc, g, main.number, base, "60");
    const back = try pmenuCell(alloc, g, main.number, base, "0");

    // Vacuity: the probe sits on the Pmenu colour (lightened as every panel
    // background is), not on text or the border.
    if (distance(plain, .{ 0x40, 0x20, 0x50 }) > 60) return error.ProbeNotOnPmenuCell;
    if (distance(plain, blended) < 30) return error.PumblendHadNoEffect;
    if (distance(blended, more) < 10) return error.PumblendNotGraded;
    // Turning it off again restores the opaque menu.
    if (distance(plain, back) > 6) return error.PumblendDidNotReset;
}
