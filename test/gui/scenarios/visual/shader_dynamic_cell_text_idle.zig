// visual/shader_dynamic_cell_text_idle — the first chain that reads cell
// text, defined and selected at runtime on an idle screen, has its cells
// without anything else changing on screen.
//
// Unlike macos/shader_dynamic_inputs_without_flush, the chain declares no
// `@zonvie-hl-groups`: a declaration makes the core write to Neovim, which
// answers with a flush of its own, and that flush fills the input whether
// or not the frontend drives one. Here nothing but the frontend can.
//
// win_cell_rows paints magenta over every cell whose background is pure
// green, so magenta appears only once the cell text holds the buffer.

const std = @import("std");
const fixture = @import("fixture.zig");
const driver = @import("../../driver.zig");
const app_log = @import("../../app_log.zig");
const gui_io = @import("../../gui_io.zig");
const Image = driver.capture.Image;

const log_path = "tmp/gui_shader_dynamic_cell_text_idle.log";
const config_dir = "test/gui/fixtures/config_hosted_opaque";

/// Long enough for the setup's redraws to flush and the app to go idle.
const idle_ms: u64 = 1500;
const settle_ms: u64 = 1500;

fn count(img: Image, comptime pred: fn (r: u8, g: u8, b: u8) bool) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i + 3 < img.rgba.len) : (i += 4) {
        if (pred(img.rgba[i], img.rgba[i + 1], img.rgba[i + 2])) n += 1;
    }
    return n;
}

fn isGreen(r: u8, g: u8, b: u8) bool {
    return g > 230 and r < 25 and b < 25;
}

fn isMagenta(r: u8, g: u8, b: u8) bool {
    return r > 230 and b > 230 and g < 25;
}

pub fn run(alloc: std.mem.Allocator) !void {
    std.Io.Dir.cwd().createDirPath(gui_io.io(), "tmp") catch {};
    std.Io.Dir.cwd().deleteFile(gui_io.io(), log_path) catch {};

    var g = try fixture.openWithLogAndConfig(alloc, log_path, config_dir);
    defer g.deinit();
    g.activateApp();
    try g.exec("execute('set laststatus=0 noruler noshowcmd nowrap guicursor+=a:blinkon0')");
    try g.exec("execute('hi GuiGreen guibg=#00ff00 guifg=#00ff00')");
    try g.exec("setline(1, ['aaaa bbbb cccc', 'dddd eeee'])");
    try g.exec("matchadd('GuiGreen', 'bbbb')");
    gui_io.sleepNs(idle_ms * std.time.ns_per_ms);

    var before = try driver.capture.captureMainWindow(alloc, g.app_pid, null);
    defer before.deinit(alloc);
    const green = count(before, isGreen);
    if (green == 0) return error.NoGreenCells;

    const mark = try app_log.lineMark(alloc, log_path);
    try g.exec("execute('lua zonvie.shader.define(\"c\", { paths = { \"test/gui/fixtures/shaders/win_cell_rows.glsl\" } }) zonvie.shader.use(\"c\")')");
    try app_log.waitAfter(alloc, log_path, "[CustomShader] active chain -> 'c'", mark, 10_000);
    gui_io.sleepNs(settle_ms * std.time.ns_per_ms);

    var after = try driver.capture.captureMainWindow(alloc, g.app_pid, null);
    defer after.deinit(alloc);
    const magenta = count(after, isMagenta);
    const left = count(after, isGreen);
    std.debug.print("[gui] green cells before the chain: {d} px; with it: {d} px magenta, {d} px still green\n", .{ green, magenta, left });
    if (magenta != green or left != 0) return error.CellTextMissingWithoutFlush;
}
