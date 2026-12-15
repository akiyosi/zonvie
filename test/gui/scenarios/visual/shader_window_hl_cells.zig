// visual/shader_window_hl_cells — the cell helpers of a window chain name
// the window's own cells: its text and highlight groups, under a float, and
// while the window scrolls.
//
// Part one runs contrib/shaders/ts_spotlight.glsl, which frames the function
// under the cursor from the highlight groups of each cell. Two splits show
// the same buffer. As the whole-surface chain it marks both; assigned to the
// right window alone it must mark that window where the surface chain did
// and leave the left one unmarked. A float opened over the marked rows keeps
// its own pixels, and the marks around it do not move: the cells under the
// float are still the window's.
//
// Part two scrolls an assigned window and captures it while the rows are
// still easing. The probe paints magenta over every cell whose background is
// green, so green shows wherever the cell the helpers name is not the cell
// drawn at that pixel.

const std = @import("std");
const driver = @import("../../driver.zig");
const gui_io = @import("../../gui_io.zig");
const fixture = @import("fixture.zig");
const common = @import("shader_window_common.zig");

const Image = common.Image;

const spot_log = "tmp/gui_shader_window_hl_cells.log";
const scroll_log = "tmp/gui_shader_window_hl_cells_scroll.log";
const right_win = "vim.fn.win_getid(2)";

/// ts_spotlight animates when the cursor enters a function and then rests.
const settle_ms: u64 = 2600;
const settle_plain_ms: u64 = 700;
/// A channel sum past the breath the frame's light keeps at rest.
const mark_threshold: u32 = 24;

// Across the top edge of the function the cursor is in (line 11).
const float_row = 8;
const float_col = 6;
// Short of the cursor's column: a cursor under a float is drawn with its
// window, under the float, and would count as a change of the float.
const float_w = 16;
const float_h = 5;

fn shoot(g: *driver.Gui, alloc: std.mem.Allocator, wait_ms: u64) !Image {
    gui_io.sleepNs(wait_ms * std.time.ns_per_ms);
    return driver.capture.captureMainWindow(alloc, g.app_pid, null);
}

fn near(a: usize, b: usize, tol: usize) bool {
    return (if (a > b) a - b else b - a) <= tol;
}

/// `changed` over `rect` without the pixels of `hole`.
fn changedOutside(a: Image, b: Image, rect: common.Rect, hole: common.Rect) usize {
    return common.changed(a, b, rect, mark_threshold).n - common.changed(a, b, hole, mark_threshold).n;
}

fn runSpotlight(alloc: std.mem.Allocator) !void {
    std.Io.Dir.cwd().createDirPath(gui_io.io(), "tmp") catch {};
    std.Io.Dir.cwd().deleteFile(gui_io.io(), spot_log) catch {};
    var g = try fixture.openWithLogAndConfig(alloc, spot_log, "test/gui/fixtures/config_ts_spotlight");
    defer g.deinit();
    g.activateApp();
    try g.exec("execute('set noruler noshowcmd nowrap signcolumn=yes nocursorline scrolloff=0 noswapfile')");
    try g.exec("execute('edit! test/gui/fixtures/ts_shader_sample.lua')");
    try g.exec("execute('set background=dark')");
    try g.exec("execute('vsplit')");
    try g.exec("execute('wincmd l')");
    // From the first line, so the cursor arrives in its function from outside.
    try g.exec("execute('normal! gg')");
    try g.exec("execute('normal! 12G25|')");

    // The config's chain is ts_spotlight over the whole surface.
    var surface = try shoot(g, alloc, settle_ms);
    defer surface.deinit(alloc);

    try common.useNone(g, alloc, spot_log);
    var plain = try shoot(g, alloc, settle_plain_ms);
    defer plain.deinit(alloc);

    try common.defineFrom(g, alloc, "spot", "contrib/shaders/ts_spotlight.glsl", "");
    try common.assign(g, alloc, spot_log, "spot", right_win);
    var window = try shoot(g, alloc, settle_ms);
    defer window.deinit(alloc);

    const geo = try common.geometry(alloc, spot_log, window, try g.evalInt("winwidth(2)"), try g.evalInt("winheight(2)"));
    const left = try common.winRect(g, geo, 1);
    const right = try common.winRect(g, geo, 2);

    const left_surface = common.changed(plain, surface, left, mark_threshold);
    const left_window = common.changed(plain, window, left, mark_threshold);
    const right_surface = common.changed(plain, surface, right, mark_threshold);
    const right_window = common.changed(plain, window, right, mark_threshold);
    std.debug.print(
        "[gui] ts_spotlight marks: surface chain left={d} right={d}; window chain left={d} right={d}\n",
        .{ left_surface.n, right_surface.n, left_window.n, right_window.n },
    );
    std.debug.print(
        "[gui] marked box in the right window: surface chain ({d},{d})-({d},{d}), window chain ({d},{d})-({d},{d})\n",
        .{ right_surface.x0, right_surface.y0, right_surface.x1, right_surface.y1, right_window.x0, right_window.y0, right_window.x1, right_window.y1 },
    );
    // Gates: the surface chain has to have marked both windows, or the
    // comparisons below have nothing to hold the window chain to.
    if (left_surface.n < 400 or right_surface.n < 400) return error.SurfaceChainDrewNoMarkers;
    if (left_window.n != 0) return error.WindowChainMarkedOtherWindow;
    if (right_window.n < 400) return error.WindowChainDrewNoMarkers;
    if (!near(right_window.x0, right_surface.x0, 1) or !near(right_window.x1, right_surface.x1, 1) or
        !near(right_window.y0, right_surface.y0, 1) or !near(right_window.y1, right_surface.y1, 1))
    {
        return error.WindowChainMarkedOtherCells;
    }
    if (right_window.n * 100 < right_surface.n * 85 or right_window.n * 100 > right_surface.n * 115) {
        return error.WindowChainMarkedOtherCells;
    }

    // A float over the framed rows, with text of its own.
    try g.exec(std.fmt.comptimePrint(
        \\luaeval('(function() local b = vim.api.nvim_create_buf(false, true) vim.api.nvim_buf_set_lines(b, 0, -1, false, {{"function FLOAT(a)", "  local x = a + 1", "  return x", "end", "FLOAT(1)"}}) vim.api.nvim_open_win(b, false, {{relative="win", win=vim.fn.win_getid(2), row={d}, col={d}, width={d}, height={d}, style="minimal", focusable=false}}) return 1 end)()')
    , .{ float_row, float_col, float_w, float_h }));
    // The Tree-sitter layer reads the cursor's function from whichever
    // window is current when an autocmd runs, and a float's BufWinEnter runs
    // in the float: have it read the cursor again from the window it is in.
    try g.exec("execute('doautocmd <nomodeline> CursorMoved')");
    var window_float = try shoot(g, alloc, settle_ms);
    defer window_float.deinit(alloc);
    try common.unassign(g, alloc, spot_log, right_win);
    var plain_float = try shoot(g, alloc, settle_plain_ms);
    defer plain_float.deinit(alloc);

    const float_rect: common.Rect = .{
        .x0 = right.x0 + geo.widthPx(float_col),
        .y0 = right.y0 + @as(usize, @intFromFloat(@round(@as(f64, float_row) * geo.cell_h))),
        .x1 = right.x0 + geo.widthPx(float_col + float_w),
        .y1 = right.y0 + @as(usize, @intFromFloat(@round(@as(f64, float_row + float_h) * geo.cell_h))),
    };
    // The float has to be drawn, and has to cover marks.
    const float_ink = common.changed(plain, plain_float, float_rect, mark_threshold).n;
    const covered = common.changed(plain, window, float_rect, mark_threshold).n;
    const float_diff = try common.regionDiff(plain_float, window_float, float_rect.x0 + 1, float_rect.y0 + 1, float_rect.x1 - 1, float_rect.y1 - 1);
    // The pixel rows just under the float, inside the function: cells read
    // from the float's text would end the frame at the float's edge and draw
    // its hairline here.
    const cell_w: usize = @intFromFloat(@round(geo.cell_w));
    const under: common.Rect = .{ .x0 = float_rect.x0 + cell_w, .y0 = float_rect.y1 + 1, .x1 = float_rect.x1 - cell_w, .y1 = float_rect.y1 + 9 };
    const under_marks = common.changed(plain, window, under, mark_threshold).n;
    const under_marks_float = common.changed(plain_float, window_float, under, mark_threshold).n;
    const around = changedOutside(plain, window, right, float_rect);
    const around_float = changedOutside(plain_float, window_float, right, float_rect);
    std.debug.print(
        "[gui] float over the marks: float ink {d} px, marks it covers {d} px, its rect differs by {d} px with the chain; marks under its edge {d} px, {d} px with the float open (around it {d} and {d})\n",
        .{ float_ink, covered, float_diff, under_marks, under_marks_float, around, around_float },
    );
    if (float_ink == 0) return error.FloatNotDrawn;
    if (covered < 100) return error.FloatCoversNoMarkers;
    if (float_diff != 0) return error.FloatChangedUnderWindowChain;
    if (under_marks != 0) return error.ProbeStripAlreadyMarked;
    if (under_marks_float != 0) return error.CellsUnderFloatReadFromFloat;
    // The marks left visible are the ones drawn without the float, give or
    // take the breath of the frame's light.
    if (!near(around, around_float, around / 5)) return error.MarkersChangedWithFloat;
}

/// Runs of pixel rows in [y0, y1) that are mostly one colour over the
/// columns [x0, x1).
const Runs = struct {
    count: usize = 0,
    longest: usize = 0,
    /// Among runs touching neither end of the range.
    inner_count: usize = 0,
    inner_min: usize = std.math.maxInt(usize),
    inner_max: usize = 0,
    /// First row of the first inner run.
    first_inner_y: usize = 0,
    /// First row of the longest run.
    longest_y: usize = 0,
};

fn rowRuns(img: Image, x0: usize, x1: usize, y0: usize, y1: usize, comptime pred: fn (r: u8, g: u8, b: u8) bool) Runs {
    var out: Runs = .{};
    var run_start: ?usize = null;
    var y = y0;
    while (y <= y1) : (y += 1) {
        var hit = false;
        if (y < y1) {
            const n = common.find(img, .{ .x0 = x0, .y0 = y, .x1 = x1, .y1 = y + 1 }, pred).n;
            hit = n * 2 > (x1 - x0);
        }
        if (hit) {
            if (run_start == null) run_start = y;
            continue;
        }
        const start = run_start orelse continue;
        run_start = null;
        const len = y - start;
        out.count += 1;
        if (len > out.longest) out.longest_y = start;
        out.longest = @max(out.longest, len);
        if (start > y0 and y < y1) {
            if (out.inner_count == 0) out.first_inner_y = start;
            out.inner_count += 1;
            out.inner_min = @min(out.inner_min, len);
            out.inner_max = @max(out.inner_max, len);
        }
    }
    return out;
}

fn runScroll(alloc: std.mem.Allocator) !void {
    var g = try common.open(alloc, scroll_log);
    defer g.deinit();

    // Every fourth line is one green bar across the window.
    try g.exec("setline(1, map(range(1, 900), {_, i -> i % 4 == 0 ? repeat('M', 300) : printf('%4d %s', i, repeat(nr2char(97 + i % 26), 40))}))");
    try g.exec("execute('hi Normal guibg=#000000 guifg=#808080')");
    try g.exec("execute('hi ZvProbeRow guibg=#00ff00 guifg=#00ff00')");
    try g.exec("execute('syntax match ZvProbeRow /^M\\+$/')");
    try g.exec("execute('vsplit')");
    try g.exec("execute('wincmd l')");
    try common.define(g, alloc, "win_cell_rows");
    try common.assign(g, alloc, scroll_log, "win_cell_rows", right_win);

    var rest = try g.captureStable(null, 8000);
    defer rest.deinit(alloc);
    const geo = try common.geometry(alloc, scroll_log, rest, try g.evalInt("winwidth(2)"), try g.evalInt("winheight(2)"));
    const left = try common.winRect(g, geo, 1);
    const right = try common.winRect(g, geo, 2);
    const cell_h: usize = @intFromFloat(@round(geo.cell_h));
    // Columns well inside each window. Rows clear of the window's ends: a
    // row easing in from past the top is a row the window no longer holds,
    // so it has no cell for the helpers to name.
    const lx0 = left.x0 + geo.widthPx(8);
    const lx1 = left.x0 + geo.widthPx(20);
    const rx0 = right.x0 + geo.widthPx(8);
    const rx1 = right.x0 + geo.widthPx(20);
    const y0 = right.y0 + 3 * cell_h;
    const y1 = right.y1 - cell_h;

    const rest_left_green = rowRuns(rest, lx0, lx1, y0, y1, common.isGreen);
    const rest_green = rowRuns(rest, rx0, rx1, y0, y1, common.isGreen);
    const rest_magenta = rowRuns(rest, rx0, rx1, y0, y1, common.isMagenta);
    std.debug.print(
        "[gui] cell rows at rest: {d} green bars in the plain window; in the chained one {d} green rows, {d} magenta bars of {d}..{d} px (cell {d} px)\n",
        .{ rest_left_green.count, rest_green.longest, rest_magenta.inner_count, rest_magenta.inner_min, rest_magenta.inner_max, cell_h },
    );
    if (rest_left_green.inner_count < 3) return error.ProbeRowsNotDrawn;
    if (rest_magenta.inner_count < 3) return error.ChainMarkedNoRows;
    if (rest_green.longest != 0) return error.MarkersOffTextRowsAtRest;
    if (!near(rest_magenta.inner_min, cell_h, 1) or !near(rest_magenta.inner_max, cell_h, 1)) return error.MarkersOffTextRowsAtRest;
    const rest_phase = (rest_magenta.first_inner_y - right.y0) % cell_h;

    // One row every 120 ms, each eased over about that long: the window is
    // between rows for most of the time the timer runs, and never more than
    // a row or so from rest. The captures go on by the clock, not by count:
    // the first row moves 120 ms in, and how many captures fit before that
    // is the machine's speed.
    const top_before = try g.evalInt("line('w0')");
    try g.exec("timer_start(120, {-> execute(\"normal! \\<C-e>\")}, {'repeat': 40})");
    var mid_ease: usize = 0;
    var worst_green: usize = 0;
    var shot: usize = 0;
    var shooting = gui_io.Timer.start();
    while (mid_ease < 5 and shooting.read() / std.time.ns_per_ms < 3_000) : (shot += 1) {
        var img = try driver.capture.captureMainWindow(alloc, g.app_pid, null);
        defer img.deinit(alloc);
        const green = rowRuns(img, rx0, rx1, y0, y1, common.isGreen);
        const magenta = rowRuns(img, rx0, rx1, y0, y1, common.isMagenta);
        if (magenta.inner_count == 0 and green.count == 0) continue;
        // Between rows: a bar starts off the lattice the rows rest on, or
        // green is showing at all.
        var between = green.count != 0;
        if (magenta.inner_count != 0) {
            const phase = (magenta.first_inner_y - right.y0 + cell_h - rest_phase) % cell_h;
            if (phase >= 2 and phase + 2 <= cell_h) between = true;
        }
        if (!between) continue;
        mid_ease += 1;
        worst_green = @max(worst_green, green.longest);
        std.debug.print(
            "[gui] mid-scroll capture {d}: green rows up to {d} px (window y={d}), {d} magenta bars of {d}..{d} px, the first at window y={d}\n",
            .{ shot, green.longest, green.longest_y -| right.y0, magenta.inner_count, magenta.inner_min, magenta.inner_max, magenta.first_inner_y -| right.y0 },
        );
        if (green.longest > 1) return error.MarkersOffTextRowsMidScroll;
        if (magenta.inner_count != 0 and (!near(magenta.inner_min, cell_h, 1) or !near(magenta.inner_max, cell_h, 1))) {
            return error.MarkersOffTextRowsMidScroll;
        }
    }
    // The timer outlasts the captures.
    var top_after = try g.evalInt("line('w0')");
    var waited = gui_io.Timer.start();
    while (top_after - top_before < 10 and waited.read() / std.time.ns_per_ms < 8_000) {
        gui_io.sleepNs(200 * std.time.ns_per_ms);
        top_after = try g.evalInt("line('w0')");
    }
    std.debug.print(
        "[gui] scrolled {d} rows; {d} of {d} captures caught the window between rows, green rows at most {d} px\n",
        .{ top_after - top_before, mid_ease, shot, worst_green },
    );
    if (top_after - top_before < 10) return error.WindowDidNotScroll;
    if (mid_ease == 0) return error.NeverCapturedMidScroll;
}

pub fn run(alloc: std.mem.Allocator) !void {
    try runSpotlight(alloc);
    try runScroll(alloc);
}
