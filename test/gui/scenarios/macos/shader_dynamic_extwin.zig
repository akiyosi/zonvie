// shader_dynamic_extwin — an external window opened while a named chain is
// active draws with that chain, not the default one.
//
// Every surface reads the active arrays from SharedRenderResources, so a
// window born after the switch must find them already repointed.
//
// macOS and Linux. Captures the external window by its window number.

const std = @import("std");
const driver = @import("../../driver.zig");
const app_log = @import("../../app_log.zig");
const gui_io = @import("../../gui_io.zig");
const fixture = @import("../visual/fixture.zig");

const log_path = "tmp/gui_shader_dynamic_extwin.log";

fn greenPixels(img: driver.capture.Image) usize {
    var n: usize = 0;
    var i: usize = (img.h / 8) * img.w * 4;
    while (i + 3 < img.rgba.len) : (i += 4) {
        if (img.rgba[i] < 40 and img.rgba[i + 1] > 215 and img.rgba[i + 2] < 40) n += 1;
    }
    return n;
}

pub fn run(alloc: std.mem.Allocator) !void {
    std.Io.Dir.cwd().createDirPath(gui_io.io(), "tmp") catch {};
    std.Io.Dir.cwd().deleteFile(gui_io.io(), log_path) catch {};
    var g = try fixture.openWithLogConfigAndEnv(alloc, log_path, "test/gui/fixtures/config_dynamic_shader_init", &.{.{ "ZONVIE_DRAW_TRACE", "1" }});
    defer g.deinit();

    var mark = try app_log.lineMark(alloc, log_path);
    try g.exec("execute('lua zonvie.shader.define(\"green\", { paths = { \"test/gui/fixtures/shaders/solid_green.glsl\" } })')");
    try g.exec("execute('lua zonvie.shader.use(\"green\")')");
    try app_log.waitAfter(alloc, log_path, "[CustomShader] active chain -> 'green'", mark, 10_000);

    const before = driver.snapshotWindows(g.app_pid);
    mark = try app_log.lineMark(alloc, log_path);
    try g.exec(
        "luaeval('(function() local b = vim.api.nvim_create_buf(false, true) " ++
            "vim.api.nvim_buf_set_lines(b, 0, -1, true, {\"one\", \"two\", \"three\"}) " ++
            "vim.api.nvim_open_win(b, false, {external=true, width=40, height=12}) return 1 end)()')",
    );
    const win = try driver.waitNewWindow(g.app_pid, before.slice(), 100);
    try app_log.waitFramesAfter(alloc, log_path, app_log.any_external_surface, 2, mark, 10_000);

    var img = try driver.captureWindowStable(alloc, win.number, 8000);
    defer img.deinit(alloc);
    const n = greenPixels(img);
    const area = (img.h - img.h / 8) * img.w;
    std.debug.print("[gui] external window: green={d} of {d}\n", .{ n, area });
    if (n * 2 < area) return error.ExternalWindowMissedActiveChain;
}
