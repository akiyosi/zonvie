// visual/shader_dynamic_hl_ranges — a chain whose highlight groups land in
// a shifted bit range still reads its own markers, at its own cells.
//
// Every defined chain owns a contiguous range of the 32-bit cell group mask.
// ts_faultline reads its three groups at fixed bits 0..2; defined after a
// chain that takes the first eight bits (ts_spotlight), its groups sit at
// bits 8..10, and only a compile with that chain's range
// (zonvie_shader_compile_glsl_ex) shifts them back to where the shader
// reads. Unshifted, it reads ts_spotlight's function-band bits instead, and
// what it marks is the functions, not the syntax error.
//
// The oracle is the brief's: the region that reacts must be the one that
// reacts when ts_faultline is the config.toml chain (config_ts_faultline),
// on the same buffer with the same syntax error. Red is what ts_faultline
// adds around a broken token (visual/ts_shader_samples). The first chain
// (ts_spotlight) must show none of it.

const std = @import("std");
const fixture = @import("fixture.zig");
const driver = @import("../../driver.zig");
const app_log = @import("../../app_log.zig");
const gui_io = @import("../../gui_io.zig");
const Image = driver.capture.Image;

const log_path = "tmp/gui_shader_dynamic_hl_ranges.log";
const ref_log_path = "tmp/gui_shader_dynamic_hl_ranges_ref.log";
const config_dir = "test/gui/fixtures/config_dynamic_shader_init";
const ref_config_dir = "test/gui/fixtures/config_ts_faultline";

/// ts_shader_samples' floor for ts_faultline (1x display).
const min_red_px: usize = 80;
const settle_ms: u64 = 2600;
/// How far (px) a red pixel may sit from a red pixel of the reference and
/// still count as the same region: the cracks animate in and then rest, so
/// two launches agree on where, not on every pixel.
const near_px: usize = 6;
/// Share of the dynamic chain's red that must lie in the reference's region.
const min_overlap: f64 = 0.8;

fn isRed(img: Image, i: usize) bool {
    const r: u16 = img.rgba[i];
    const g: u16 = img.rgba[i + 1];
    const b: u16 = img.rgba[i + 2];
    return r > g + 50 and r > b + 50;
}

/// First row below the title bar, as ts_shader_samples cuts it.
fn firstRow(img: Image) usize {
    return @intFromFloat(@as(f64, @floatFromInt(img.h)) * 0.10);
}

fn redPixels(img: Image) usize {
    var n: usize = 0;
    var i: usize = firstRow(img) * img.w * 4;
    while (i + 3 < img.rgba.len) : (i += 4) {
        if (isRed(img, i)) n += 1;
    }
    return n;
}

fn redNear(img: Image, x: usize, y: usize) bool {
    const y0 = if (y > near_px) y - near_px else 0;
    const y1 = @min(img.h - 1, y + near_px);
    const x0 = if (x > near_px) x - near_px else 0;
    const x1 = @min(img.w - 1, x + near_px);
    var yy = y0;
    while (yy <= y1) : (yy += 1) {
        var xx = x0;
        while (xx <= x1) : (xx += 1) {
            if (isRed(img, (yy * img.w + xx) * 4)) return true;
        }
    }
    return false;
}

/// Fraction of `img`'s red pixels that have a red pixel of `ref` nearby.
fn overlapWith(img: Image, ref: Image) f64 {
    var red: usize = 0;
    var inside: usize = 0;
    var y: usize = firstRow(img);
    while (y < img.h) : (y += 1) {
        var x: usize = 0;
        while (x < img.w) : (x += 1) {
            if (!isRed(img, (y * img.w + x) * 4)) continue;
            red += 1;
            if (redNear(ref, x, y)) inside += 1;
        }
    }
    if (red == 0) return 0;
    return @as(f64, @floatFromInt(inside)) / @as(f64, @floatFromInt(red));
}

/// The buffer both launches show: the Lua sample with a dangling operator.
fn showBrokenBuffer(g: *driver.Gui) !void {
    g.activateApp();
    try g.exec("execute('set laststatus=0 noruler noshowcmd nowrap signcolumn=yes background=dark')");
    try g.exec("execute('edit! test/gui/fixtures/ts_shader_sample.lua')");
    try g.exec("setline(13, '  local mixed = (1 + )')");
}

fn settleAndCapture(g: *driver.Gui, alloc: std.mem.Allocator) !Image {
    try g.exec("execute('normal! gg')");
    try g.exec("execute('normal! 12G25|')");
    gui_io.sleepNs(settle_ms * std.time.ns_per_ms);
    return driver.capture.captureMainWindow(alloc, g.app_pid, null);
}

fn useAndCapture(g: *driver.Gui, alloc: std.mem.Allocator, expr: []const u8, marker: []const u8) !Image {
    const mark = try app_log.lineMark(alloc, log_path);
    try g.exec(expr);
    try app_log.waitAfter(alloc, log_path, marker, mark, 10_000);
    return settleAndCapture(g, alloc);
}

fn referenceCapture(alloc: std.mem.Allocator) !Image {
    std.Io.Dir.cwd().deleteFile(gui_io.io(), ref_log_path) catch {};
    var g = try fixture.openWithLogAndConfig(alloc, ref_log_path, ref_config_dir);
    defer g.deinit();
    try showBrokenBuffer(g);
    return settleAndCapture(g, alloc);
}

pub fn run(alloc: std.mem.Allocator) !void {
    std.Io.Dir.cwd().createDirPath(gui_io.io(), "tmp") catch {};
    std.Io.Dir.cwd().deleteFile(gui_io.io(), log_path) catch {};

    var ref = try referenceCapture(alloc);
    defer ref.deinit(alloc);

    var g = try fixture.openWithLogAndConfig(alloc, log_path, config_dir);
    defer g.deinit();
    try showBrokenBuffer(g);

    const mark = try app_log.lineMark(alloc, log_path);
    try g.exec("execute('lua zonvie.shader.define(\"first\", { paths = { \"contrib/shaders/ts_spotlight.glsl\" } })')");
    try g.exec("execute('lua zonvie.shader.define(\"second\", { paths = { \"contrib/shaders/ts_faultline.glsl\" } })')");
    // Generations are registry-wide: "first" took 1.
    try app_log.waitAfter(alloc, log_path, "[CustomShader] chain 'second' gen 2 compiled", mark, 15_000);

    var second = try useAndCapture(g, alloc, "execute('lua zonvie.shader.use(\"second\")')", "[CustomShader] active chain -> 'second'");
    defer second.deinit(alloc);
    var first = try useAndCapture(g, alloc, "execute('lua zonvie.shader.use(\"first\")')", "[CustomShader] active chain -> 'first'");
    defer first.deinit(alloc);
    var none = try useAndCapture(g, alloc, "execute('lua zonvie.shader.use(false)')", "[CustomShader] active chain -> none");
    defer none.deinit(alloc);

    const red_ref = redPixels(ref);
    const red_second = redPixels(second);
    const red_first = redPixels(first);
    const red_none = redPixels(none);
    std.debug.print("[gui] red pixels: reference={d} second={d} first={d} none={d}\n", .{ red_ref, red_second, red_first, red_none });
    // Gate: the reference launch has to show the crack, or there is no region to compare.
    if (red_ref < red_none + min_red_px) return error.ReferenceShowedNoMarkers;
    if (ref.w != second.w or ref.h != second.h) {
        std.debug.print("[gui] capture sizes differ: reference {d}x{d}, second {d}x{d}\n", .{ ref.w, ref.h, second.w, second.h });
        return error.CaptureSizeMismatch;
    }
    if (red_second < red_none + min_red_px) return error.ShiftedChainMissedItsMarkers;
    const overlap = overlapWith(second, ref);
    const reverse = overlapWith(ref, second);
    std.debug.print("[gui] second's red inside the reference region: {d:.3}; reference's red inside second's: {d:.3}\n", .{ overlap, reverse });
    if (overlap < min_overlap or reverse < min_overlap) return error.MarkersOnWrongCells;
    // The first chain owns bits 0..7 and does not draw ts_faultline's crack.
    if (red_first >= red_none + min_red_px) return error.FirstChainShowsSecondsMarkers;
}
