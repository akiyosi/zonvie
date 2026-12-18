// visual/shader_dynamic_switch — a chain defined from Lua is drawn after
// `use`, dropped by `use(false)`, and drawn again by a second `use` without
// being compiled again.
//
// A switch only repoints the frontend's arrays at a chain it already holds;
// compiling on every switch would stall the UI thread for each `use`. The
// app logs one `compiled` line per (name, generation), so the count of those
// lines is the oracle for "no recompile".
//
// Then the active chain goes away (`undefine`, and `:restart` where the
// server has it): the frontend must drop the cached chain and go back to the
// default chain, not keep drawing a chain the core no longer knows.

const std = @import("std");
const builtin = @import("builtin");
const fixture = @import("fixture.zig");
const driver = @import("../../driver.zig");
const app_log = @import("../../app_log.zig");
const gui_io = @import("../../gui_io.zig");

const log_path = "tmp/gui_shader_dynamic_switch.log";
const config_dir = "test/gui/fixtures/config_dynamic_shader_init";

const define_green =
    "execute('lua zonvie.shader.define(\"green\", { paths = { \"test/gui/fixtures/shaders/solid_green.glsl\" } })')";

/// Pure-green pixels below the title bar.
fn greenPixels(img: driver.capture.Image) usize {
    var n: usize = 0;
    var i: usize = (img.h / 8) * img.w * 4;
    while (i + 3 < img.rgba.len) : (i += 4) {
        if (img.rgba[i] < 40 and img.rgba[i + 1] > 215 and img.rgba[i + 2] < 40) n += 1;
    }
    return n;
}

fn areaBelowTitle(img: driver.capture.Image) usize {
    return (img.h - img.h / 8) * img.w;
}

fn shoot(g: *driver.Gui, alloc: std.mem.Allocator, label: []const u8) !usize {
    var img = try g.captureStable(null, 8000);
    defer img.deinit(alloc);
    const n = greenPixels(img);
    std.debug.print("[gui] {s}: green={d} of {d}\n", .{ label, n, areaBelowTitle(img) });
    if (n * 2 < areaBelowTitle(img) and !std.mem.startsWith(u8, label, "off")) return error.ChainNotDrawn;
    if (n != 0 and std.mem.startsWith(u8, label, "off")) return error.ChainStillDrawn;
    return n;
}

fn useAndWait(g: *driver.Gui, alloc: std.mem.Allocator, expr: []const u8, marker: []const u8) !void {
    const mark = try app_log.lineMark(alloc, log_path);
    try g.exec(expr);
    try app_log.waitAfter(alloc, log_path, marker, mark, 10_000);
}

pub fn run(alloc: std.mem.Allocator) !void {
    std.Io.Dir.cwd().createDirPath(gui_io.io(), "tmp") catch {};
    std.Io.Dir.cwd().deleteFile(gui_io.io(), log_path) catch {};
    var g = try fixture.openWithLogAndConfig(alloc, log_path, config_dir);
    defer g.deinit();

    try g.exec(define_green);
    try useAndWait(g, alloc, "execute('lua zonvie.shader.use(\"green\")')", "[CustomShader] active chain -> 'green'");
    _ = try shoot(g, alloc, "on 1");
    try useAndWait(g, alloc, "execute('lua zonvie.shader.use(false)')", "[CustomShader] active chain -> none");
    _ = try shoot(g, alloc, "off");
    try useAndWait(g, alloc, "execute('lua zonvie.shader.use(\"green\")')", "[CustomShader] active chain -> 'green'");
    _ = try shoot(g, alloc, "on 2");

    const compiled = try app_log.countLinesSince(alloc, log_path, "[CustomShader] chain 'green' gen 1 compiled", 0);
    std.debug.print("[gui] compiled lines for 'green': {d}\n", .{compiled});
    if (compiled != 1) return error.RecompiledOnSwitch;

    // Undefining the active chain: the core falls back to the default chain
    // (none in this config) and the app must stop drawing green.
    try useAndWait(g, alloc, "execute('lua zonvie.shader.undefine(\"green\")')", "[CustomShader] chain 'green' dropped");
    _ = try shoot(g, alloc, "off after undefine");

    // A server restart empties the registry the same way. Only where the
    // server has `:restart`.
    if (try g.evalInt("exists(':restart')") != 2) {
        std.debug.print("[gui] :restart not available; restart arm skipped\n", .{});
        return;
    }
    try g.exec(define_green);
    try useAndWait(g, alloc, "execute('lua zonvie.shader.use(\"green\")')", "[CustomShader] active chain -> 'green'");
    _ = try shoot(g, alloc, "on before restart");
    const old_pid = try g.evalInt("getpid()");
    const mark = try app_log.lineMark(alloc, log_path);
    try g.remoteSend(":restart<CR>");
    try app_log.waitAfter(alloc, log_path, "[CustomShader] chain 'green' dropped", mark, 15_000);
    // The new server is nobody's child; end it here.
    var timer = gui_io.Timer.start();
    var new_pid: i64 = old_pid;
    while (timer.read() / std.time.ns_per_ms < 15_000) : (gui_io.sleepNs(100 * std.time.ns_per_ms)) {
        new_pid = g.evalInt("getpid()") catch continue;
        if (new_pid != old_pid) break;
    }
    defer if (new_pid != old_pid) killPid(alloc, new_pid);
    _ = try shoot(g, alloc, "off after restart");
}

fn killPid(alloc: std.mem.Allocator, pid: i64) void {
    var buf: [24]u8 = undefined;
    const pid_str = std.fmt.bufPrint(&buf, "{d}", .{pid}) catch return;
    // A Windows pid is not one `kill` knows. The server must not outlive the
    // scenario: it holds the handles it inherited from the test process, the
    // build runner's pipes among them, and the runner waits on those.
    const argv: []const []const u8 = if (builtin.os.tag == .windows) &.{ "taskkill", "/F", "/PID", pid_str } else &.{ "kill", "-9", pid_str };
    const result = std.process.run(alloc, gui_io.io(), .{ .argv = argv }) catch return;
    alloc.free(result.stdout);
    alloc.free(result.stderr);
}
