// shader_dynamic_animation_stops — switching from a chain that reads iTime
// to one that does not stops the every-vsync draw loop.
//
// An animating chain keeps the loop alive by re-arming it on every frame
// (anyCustomShaderNeedsAnimation). A switch has to drop that flag with the
// chain, or the window keeps drawing 60 frames a second of a static picture.
//
// macOS-only: counts the main renderer's `[draw] draw(in:) called` lines.

const std = @import("std");
const driver = @import("../../driver.zig");
const app_log = @import("../../app_log.zig");
const gui_io = @import("../../gui_io.zig");

const log_path = "tmp/gui_shader_dynamic_animation_stops.log";
const window_ms: u64 = 1500;

fn drawsOver(alloc: std.mem.Allocator, ms: u64) !usize {
    const t0 = try app_log.nowMs(alloc, log_path);
    gui_io.sleepNs(ms * std.time.ns_per_ms);
    return app_log.countLinesSince(alloc, log_path, app_log.main_draw_marker, t0);
}

fn useAndWait(g: *driver.Gui, alloc: std.mem.Allocator, expr: []const u8, marker: []const u8) !void {
    const mark = try app_log.lineMark(alloc, log_path);
    try g.exec(expr);
    try app_log.waitAfter(alloc, log_path, marker, mark, 10_000);
}

pub fn run(alloc: std.mem.Allocator) !void {
    std.Io.Dir.cwd().createDirPath(gui_io.io(), "tmp") catch {};
    std.Io.Dir.cwd().deleteFile(gui_io.io(), log_path) catch {};
    var g = try driver.Gui.init(alloc, .{
        .app_args = &.{ "--log", log_path },
        .config_dir = "test/gui/fixtures/config_dynamic_shader_init",
    });
    defer g.deinit();
    try g.exec("execute('set nocursorline noruler noshowcmd laststatus=0 guicursor+=a:blinkon0')");

    try g.exec("execute('lua zonvie.shader.define(\"anim\", { paths = { \"test/gui/fixtures/shaders/animated_probe.glsl\" } })')");
    try g.exec("execute('lua zonvie.shader.define(\"still\", { paths = { \"test/gui/fixtures/shaders/solid_green.glsl\" } })')");
    try useAndWait(g, alloc, "execute('lua zonvie.shader.use(\"anim\")')", "[CustomShader] active chain -> 'anim'");
    gui_io.sleepNs(300 * std.time.ns_per_ms);
    const animating = try drawsOver(alloc, window_ms);

    try useAndWait(g, alloc, "execute('lua zonvie.shader.use(\"still\")')", "[CustomShader] active chain -> 'still'");
    // The loop parks after its idle count; give it that long.
    gui_io.sleepNs(1000 * std.time.ns_per_ms);
    const idle = try drawsOver(alloc, window_ms);

    std.debug.print("[gui] main draws over {d}ms: animating={d} after switch={d}\n", .{ window_ms, animating, idle });
    // Gate: the animating chain has to have driven the loop.
    if (animating < 20) return error.ChainNotAnimating;
    if (idle > 3) return error.AnimationKeptRunning;
}
