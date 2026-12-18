// visual/shader_dynamic_init — a chain that init.lua defines and selects is
// what the window draws.
//
// init.lua runs before the renderer has a pipeline, so the frontend cannot
// compile when the core first announces the chain; it compiles once the
// pipelines exist (the end of buildCustomShaderPipelines). The app spawns
// its own nvim here, the way a plain launch does, so init.lua runs after the
// UI attached and `zonvie.shader` exists.

const std = @import("std");
const fixture = @import("fixture.zig");
const driver = @import("../../driver.zig");
const app_log = @import("../../app_log.zig");
const gui_io = @import("../../gui_io.zig");

const log_path = "tmp/gui_shader_dynamic_init.log";

fn greenPixels(img: driver.capture.Image) usize {
    var n: usize = 0;
    var i: usize = (img.h / 8) * img.w * 4;
    while (i + 3 < img.rgba.len) : (i += 4) {
        if (img.rgba[i] < 40 and img.rgba[i + 1] > 215 and img.rgba[i + 2] < 40) n += 1;
    }
    return n;
}

pub fn run(alloc: std.mem.Allocator) !void {
    try fixture.requireScreenAccess();
    std.Io.Dir.cwd().createDirPath(gui_io.io(), "tmp") catch {};
    std.Io.Dir.cwd().deleteFile(gui_io.io(), log_path) catch {};
    var g = try driver.Gui.init(alloc, .{
        .app_args = &.{ "--log", log_path },
        .config_dir = "test/gui/fixtures/config_dynamic_shader_init",
        .embedded = true,
        .nvim_args = &.{ "-u", "test/gui/fixtures/config_dynamic_shader_init/init.lua" },
    });
    defer g.deinit();
    driver.platform.pinWindow(g.app_pid, 80, 80);
    try g.exec("execute('set guicursor+=a:blinkon0')");

    try app_log.waitFor(alloc, log_path, "[CustomShader] active chain -> 'green'", 15_000);
    var img = try g.captureStable(null, 8000);
    defer img.deinit(alloc);
    const n = greenPixels(img);
    const area = (img.h - img.h / 8) * img.w;
    std.debug.print("[gui] init.lua chain: green={d} of {d}\n", .{ n, area });
    if (n * 2 < area) return error.InitChainNotDrawn;
}
