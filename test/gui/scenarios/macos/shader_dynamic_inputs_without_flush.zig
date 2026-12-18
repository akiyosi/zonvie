// shader_dynamic_inputs_without_flush — the first chain that reads cell
// text, defined and selected at runtime on an idle screen, shows its markers
// without anything else changing on screen.
//
// Cell text and highlight groups reach the shader only while the frontend
// has enabled that input. Enabling it arms a full cell-text resend, but the
// frontend enables it after compiling the chain, which can be after the
// flush that followed the Lua call. With no later flush the cell-text
// texture would stay empty until the next keypress, and ts_faultline would
// mark nothing.
//
// The launch has no [shaders] chain, so no input is on before the define.
// The buffer is set up and the cursor placed first; after the one exec that
// defines and selects the chain nothing is sent to Neovim before the
// capture. Red is what ts_faultline adds around the broken token
// (visual/ts_shader_samples).
//
// macOS-only: the other frontends are not verified by this scenario.

const std = @import("std");
const fixture = @import("../visual/fixture.zig");
const driver = @import("../../driver.zig");
const app_log = @import("../../app_log.zig");
const gui_io = @import("../../gui_io.zig");
const Image = driver.capture.Image;

const log_path = "tmp/gui_shader_dynamic_inputs_without_flush.log";
const config_dir = "test/gui/fixtures/config_hosted_opaque";

/// ts_shader_samples' floor for ts_faultline (1x display).
const min_red_px: usize = 80;
const settle_ms: u64 = 2600;
/// Long enough for the setup's redraws to flush and the app to go idle.
const idle_ms: u64 = 1500;

fn isRed(img: Image, i: usize) bool {
    const r: u16 = img.rgba[i];
    const g: u16 = img.rgba[i + 1];
    const b: u16 = img.rgba[i + 2];
    return r > g + 50 and r > b + 50;
}

/// Red pixels below the title bar, as ts_shader_samples cuts it.
fn redPixels(img: Image) usize {
    const first_row: usize = @intFromFloat(@as(f64, @floatFromInt(img.h)) * 0.10);
    var n: usize = 0;
    var i: usize = first_row * img.w * 4;
    while (i + 3 < img.rgba.len) : (i += 4) {
        if (isRed(img, i)) n += 1;
    }
    return n;
}

pub fn run(alloc: std.mem.Allocator) !void {
    std.Io.Dir.cwd().createDirPath(gui_io.io(), "tmp") catch {};
    std.Io.Dir.cwd().deleteFile(gui_io.io(), log_path) catch {};

    var g = try fixture.openWithLogAndConfig(alloc, log_path, config_dir);
    defer g.deinit();
    g.activateApp();
    try g.exec("execute('set laststatus=0 noruler noshowcmd nowrap signcolumn=yes background=dark')");
    try g.exec("execute('edit! test/gui/fixtures/ts_shader_sample.lua')");
    try g.exec("setline(13, '  local mixed = (1 + )')");
    try g.exec("execute('normal! 12G25|')");
    gui_io.sleepNs(idle_ms * std.time.ns_per_ms);

    var before = try driver.capture.captureMainWindow(alloc, g.app_pid, null);
    defer before.deinit(alloc);

    const mark = try app_log.lineMark(alloc, log_path);
    try g.exec("execute('lua zonvie.shader.define(\"f\", { paths = { \"contrib/shaders/ts_faultline.glsl\" } }) zonvie.shader.use(\"f\")')");
    try app_log.waitAfter(alloc, log_path, "[CustomShader] chain 'f' gen 1 compiled", mark, 15_000);
    try app_log.waitAfter(alloc, log_path, "[CustomShader] active chain -> 'f'", mark, 10_000);
    gui_io.sleepNs(settle_ms * std.time.ns_per_ms);

    var after = try driver.capture.captureMainWindow(alloc, g.app_pid, null);
    defer after.deinit(alloc);

    const red_before = redPixels(before);
    const red_after = redPixels(after);
    std.debug.print("[gui] red pixels: before={d} after={d}\n", .{ red_before, red_after });
    if (red_after < red_before + min_red_px) {
        // Tells a missing resend from a chain that draws nothing here: a
        // cursor move makes Neovim flush.
        try g.exec("execute('normal! 12G24|')");
        gui_io.sleepNs(settle_ms * std.time.ns_per_ms);
        var moved = try driver.capture.captureMainWindow(alloc, g.app_pid, null);
        defer moved.deinit(alloc);
        std.debug.print("[gui] red pixels after a cursor move: {d}\n", .{redPixels(moved)});
        return error.MarkersMissingWithoutFlush;
    }
}
