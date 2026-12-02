// visual/shader_dynamic_hl_ranges — a chain whose highlight groups land in
// a shifted bit range still reads its own markers.
//
// Every defined chain owns a contiguous range of the 32-bit cell group mask.
// ts_faultline reads its three groups at fixed bits 0..2; defined after a
// chain that takes the first eight bits (ts_spotlight), its groups sit at
// bits 8..10, and only a compile with that chain's range
// (zonvie_shader_compile_glsl_ex) shifts them back to where the shader
// reads. Unshifted, it reads ts_spotlight's bits and draws no crack.
//
// The oracle is visual/ts_shader_samples' one for ts_faultline: on a buffer
// with a syntax error, the chain adds red pixels around the broken token.

const std = @import("std");
const fixture = @import("fixture.zig");
const driver = @import("../../driver.zig");
const app_log = @import("../../app_log.zig");
const gui_io = @import("../../gui_io.zig");
const Image = driver.capture.Image;

const log_path = "tmp/gui_shader_dynamic_hl_ranges.log";
const config_dir = "test/gui/fixtures/config_dynamic_shader_init";

/// ts_shader_samples' floor for ts_faultline (1x display).
const min_red_px: usize = 80;
const settle_ms: u64 = 2600;

/// Same rule and chrome cut as ts_shader_samples.
fn redPixels(img: Image) usize {
    const first_row: usize = @intFromFloat(@as(f64, @floatFromInt(img.h)) * 0.10);
    var n: usize = 0;
    var i: usize = first_row * img.w * 4;
    while (i + 3 < img.rgba.len) : (i += 4) {
        const r: u16 = img.rgba[i];
        const g: u16 = img.rgba[i + 1];
        const b: u16 = img.rgba[i + 2];
        if (r > g + 50 and r > b + 50) n += 1;
    }
    return n;
}

fn useAndCapture(g: *driver.Gui, alloc: std.mem.Allocator, expr: []const u8, marker: []const u8) !usize {
    const mark = try app_log.lineMark(alloc, log_path);
    try g.exec(expr);
    try app_log.waitAfter(alloc, log_path, marker, mark, 10_000);
    try g.exec("execute('normal! gg')");
    try g.exec("execute('normal! 12G25|')");
    gui_io.sleepNs(settle_ms * std.time.ns_per_ms);
    var img = try driver.capture.captureMainWindow(alloc, g.app_pid, null);
    defer img.deinit(alloc);
    return redPixels(img);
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

    const mark = try app_log.lineMark(alloc, log_path);
    try g.exec("execute('lua zonvie.shader.define(\"first\", { paths = { \"contrib/shaders/ts_spotlight.glsl\" } })')");
    try g.exec("execute('lua zonvie.shader.define(\"second\", { paths = { \"contrib/shaders/ts_faultline.glsl\" } })')");
    try app_log.waitAfter(alloc, log_path, "[CustomShader] chain 'second' gen 1 compiled", mark, 15_000);

    const red_second = try useAndCapture(g, alloc, "execute('lua zonvie.shader.use(\"second\")')", "[CustomShader] active chain -> 'second'");
    const red_first = try useAndCapture(g, alloc, "execute('lua zonvie.shader.use(\"first\")')", "[CustomShader] active chain -> 'first'");
    const red_none = try useAndCapture(g, alloc, "execute('lua zonvie.shader.use(false)')", "[CustomShader] active chain -> none");
    std.debug.print("[gui] red pixels: second={d} first={d} none={d}\n", .{ red_second, red_first, red_none });
    if (red_second < red_none + min_red_px) return error.ShiftedChainMissedItsMarkers;
}
