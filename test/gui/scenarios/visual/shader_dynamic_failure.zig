// visual/shader_dynamic_failure — redefining the active chain with a source
// that does not compile keeps the chain on screen and reports the error.
//
// The frontend compiles the new generation, fails, reports it to the core
// (which hands it to the define's `on_result`), and keeps the cached
// pipelines of the last good generation as the active chain.

const std = @import("std");
const fixture = @import("fixture.zig");
const driver = @import("../../driver.zig");
const app_log = @import("../../app_log.zig");
const gui_io = @import("../../gui_io.zig");

const log_path = "tmp/gui_shader_dynamic_failure.log";
const config_dir = "test/gui/fixtures/config_dynamic_shader_init";

fn greenPixels(img: driver.capture.Image) usize {
    var n: usize = 0;
    var i: usize = (img.h / 8) * img.w * 4;
    while (i + 3 < img.rgba.len) : (i += 4) {
        if (img.rgba[i] < 40 and img.rgba[i + 1] > 215 and img.rgba[i + 2] < 40) n += 1;
    }
    return n;
}

fn requireGreen(g: *driver.Gui, alloc: std.mem.Allocator, label: []const u8) !void {
    var img = try g.captureStable(null, 8000);
    defer img.deinit(alloc);
    const n = greenPixels(img);
    const area = (img.h - img.h / 8) * img.w;
    std.debug.print("[gui] {s}: green={d} of {d}\n", .{ label, n, area });
    if (n * 2 < area) return error.ChainNotDrawn;
}

pub fn run(alloc: std.mem.Allocator) !void {
    std.Io.Dir.cwd().createDirPath(gui_io.io(), "tmp") catch {};
    std.Io.Dir.cwd().deleteFile(gui_io.io(), log_path) catch {};
    var g = try fixture.openWithLogAndConfig(alloc, log_path, config_dir);
    defer g.deinit();

    var mark = try app_log.lineMark(alloc, log_path);
    try g.exec("execute('lua zonvie.shader.define(\"green\", { paths = { \"test/gui/fixtures/shaders/solid_green.glsl\" } })')");
    try g.exec("execute('lua zonvie.shader.use(\"green\")')");
    try app_log.waitAfter(alloc, log_path, "[CustomShader] active chain -> 'green'", mark, 10_000);
    try requireGreen(g, alloc, "before broken define");

    mark = try app_log.lineMark(alloc, log_path);
    try g.exec("execute('lua zonvie.shader.define(\"green\", { paths = { \"test/gui/fixtures/shaders/broken.glsl\" }, " ++
        "on_result = function(ok, err) vim.g.green_ok = ok; vim.g.green_err = err end })')");
    try app_log.waitAfter(alloc, log_path, "[CustomShader] chain 'green' gen 2 failed: ", mark, 10_000);

    // The result reaches Lua on the next RPC turn after the app reports it.
    var timer = gui_io.Timer.start();
    while (try g.evalInt("exists('g:green_ok')") == 0) {
        if (timer.read() / std.time.ns_per_ms >= 10_000) return error.OnResultNeverCalled;
        gui_io.sleepNs(100 * std.time.ns_per_ms);
    }
    const ok = try g.evalInt("g:green_ok ? 1 : 0");
    const err_len = try g.evalInt("len(g:green_err)");
    std.debug.print("[gui] on_result: ok={d} len(err)={d}\n", .{ ok, err_len });
    if (ok != 0) return error.BrokenChainReportedOk;
    if (err_len == 0) return error.EmptyErrorMessage;

    try requireGreen(g, alloc, "after broken define");
}
