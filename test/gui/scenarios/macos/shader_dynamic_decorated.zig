// shader_dynamic_decorated — the ext-cmdline keeps a correct panel while the
// chain is switched on and off under it.
//
// Whether a chain is active changes how a decorated surface's background is
// prepared (ZonvieCore prepareExternalVertexArray and the decorated window's
// margin): raw and transparent under a chain, lightened and premultiplied
// without one. A switch made while the cmdline is open has to redo that, or
// the panel keeps the convention of the state it was opened in. The oracle
// is visual/decorated_surface_background_alpha's: no glyph-edge overshoot
// without a chain, no black panel rows in either state.
//
// The chain is a passthrough rather than solid green: a chain that paints
// the panel over leaves no text to measure.
//
// macOS-only: enumerates the app's windows to find the ext-cmdline.

const std = @import("std");
const driver = @import("../../driver.zig");
const platform = driver.platform;
const Gui = driver.Gui;
const gui_io = @import("../../gui_io.zig");
const app_log = @import("../../app_log.zig");
const deco = @import("../visual/decorated_surface_background_alpha.zig");

const log_path = "tmp/gui_shader_dynamic_decorated.log";
const home_dir = "tmp/gui_home_shader_dynamic_decorated";

fn measure(g: *Gui, alloc: std.mem.Allocator, cmd_win: platform.MainWindow, tag: []const u8) !deco.Profile {
    const path = try std.fmt.allocPrint(alloc, "tmp/shader_dynamic_decorated_{s}.png", .{tag});
    defer alloc.free(path);
    _ = g;
    var img = try deco.shootRegion(alloc, cmd_win.bounds, path);
    defer img.deinit(alloc);
    const p = deco.profile(img);
    p.report(tag);
    if (p.fg == p.bg) return error.NoTextRendered;
    const scale = @as(f64, @floatFromInt(img.w)) / cmd_win.bounds.w;
    const min_fg_px: u32 = @intFromFloat(deco.min_fg_px_2x * scale * scale / 4);
    if (p.fg_px < min_fg_px) return error.TooLittleTextRendered;
    if (p.min_row_bg < deco.min_panel_lum) {
        std.debug.print("[gui] {s}: cmdline row y={d} has panel luminance {d}\n", .{ tag, p.min_row_y, p.min_row_bg });
        return error.PanelLostColor;
    }
    return p;
}

fn switchTo(g: *Gui, alloc: std.mem.Allocator, expr: []const u8, marker: []const u8) !void {
    const mark = try app_log.lineMark(alloc, log_path);
    try g.exec(expr);
    try app_log.waitAfter(alloc, log_path, marker, mark, 10_000);
    try app_log.waitFramesAfter(alloc, log_path, app_log.any_external_surface, 2, mark, 10_000);
    gui_io.sleepNs(300 * std.time.ns_per_ms);
}

pub fn run(alloc: std.mem.Allocator) !void {
    std.Io.Dir.cwd().createDirPath(gui_io.io(), "tmp") catch {};
    std.Io.Dir.cwd().deleteFile(gui_io.io(), log_path) catch {};
    std.Io.Dir.cwd().deleteTree(gui_io.io(), home_dir) catch {};
    std.Io.Dir.cwd().createDirPath(gui_io.io(), home_dir) catch {};

    var g = try Gui.init(alloc, .{
        .app_args = &.{ "--extcmdline", "--log", log_path },
        .home_dir = home_dir,
        .config_dir = "test/gui/fixtures/config_decorated_alpha",
    });
    defer g.deinit();
    platform.pinWindow(g.app_pid, 80, 80);
    g.activateApp();

    try g.exec("execute('set guicursor+=a:blinkon0')");
    try g.exec("execute('set guifont=Menlo:h13')");
    try g.exec("execute('set laststatus=0 noruler nonumber')");
    const size = try std.fmt.allocPrint(alloc, "execute('set columns={d} lines={d}')", .{ deco.grid_cols, deco.grid_lines });
    defer alloc.free(size);
    // Same settle as decorated_surface_background_alpha: the startup font
    // relayout can put the old size back after the first `set`.
    try g.exec(size);
    var size_timer = gui_io.Timer.start();
    var held_timer = gui_io.Timer.start();
    while (true) {
        const applied = try g.evalInt("&columns") == deco.grid_cols and
            try g.evalInt("&lines") == deco.grid_lines;
        if (!applied) {
            if (size_timer.read() / std.time.ns_per_ms >= 5000) return error.GridSizeNotApplied;
            try g.exec(size);
            held_timer = gui_io.Timer.start();
        } else if (held_timer.read() / std.time.ns_per_ms >= 600) break;
        gui_io.sleepNs(50 * std.time.ns_per_ms);
    }
    const hl = try std.fmt.allocPrint(
        alloc,
        "execute('hi Normal guibg={s} guifg={s} | hi MsgArea guibg={s} guifg={s} | hi NormalFloat guibg={s} guifg={s}')",
        .{ deco.guibg, deco.guifg, deco.guibg, deco.guifg, deco.guibg, deco.guifg },
    );
    defer alloc.free(hl);
    try g.exec(hl);

    var mark = try app_log.lineMark(alloc, log_path);
    try g.exec("execute('lua zonvie.shader.define(\"pass\", { paths = { \"test/gui/fixtures/shaders/static_probe.glsl\" } })')");
    try app_log.waitAfter(alloc, log_path, "[CustomShader] chain 'pass' gen 1 compiled", mark, 10_000);

    const before = driver.snapshotWindows(g.app_pid);
    if (before.len == 0) return error.MainWindowNotFound;
    try g.remoteSend(":");
    gui_io.sleepNs(700 * std.time.ns_per_ms);
    mark = try app_log.lineMark(alloc, log_path);
    try g.remoteSend(deco.stems);
    try app_log.waitFramesAfter(alloc, log_path, app_log.any_external_surface, 2, mark, 10_000);
    const cmd_win = driver.newWindow(g.app_pid, before.slice(), 0) orelse return error.CmdlineWindowNotFound;
    if (cmd_win.bounds.w < @as(f64, @floatFromInt(deco.x_lo + deco.x_trailing_inset)) or cmd_win.bounds.h < 10) {
        return error.CmdlineWindowNotOnScreen;
    }

    // Plain, then the chain, then plain again, all on the one open cmdline.
    const plain1 = try measure(g, alloc, cmd_win, "plain_before");
    try switchTo(g, alloc, "execute('lua zonvie.shader.use(\"pass\")')", "[CustomShader] active chain -> 'pass'");
    _ = try measure(g, alloc, cmd_win, "chain");
    try switchTo(g, alloc, "execute('lua zonvie.shader.use(false)')", "[CustomShader] active chain -> none");
    const plain2 = try measure(g, alloc, cmd_win, "plain_after");
    try g.remoteSend("<Esc>");

    for ([_]deco.Profile{ plain1, plain2 }) |p| {
        if (p.overshoot_px != 0) {
            std.debug.print("[gui] FAIL: {d} cmdline pixels overshoot the panel without a chain\n", .{p.overshoot_px});
            return error.GlyphEdgeHalo;
        }
    }
}
