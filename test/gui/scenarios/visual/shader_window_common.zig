// Shared steps and pixel measures of the visual/shader_window_* scenarios:
// a shader chain assigned to one Neovim window with
// `zonvie.shader.use(name, { win = winid })`.
//
// The app logs one `[WindowChain] grid=<g> chain='<name>' gen=<n> attached`
// line when a window starts drawing through its chain, `detached` when it
// stops, and `textures <w>x<h>` each time it makes that window's textures.
// The scenarios wait on those lines instead of sleeping, and read the
// window's pixel size from the last one.

const std = @import("std");
const builtin = @import("builtin");
const fixture = @import("fixture.zig");
const driver = @import("../../driver.zig");
const app_log = @import("../../app_log.zig");
const gui_io = @import("../../gui_io.zig");

pub const Image = driver.capture.Image;

const config_dir = "test/gui/fixtures/config_dynamic_shader_init";
const chain_marker = "[WindowChain]";

/// Launch against the dynamic-shader fixture with nothing drawn through a
/// whole-surface chain (the fixture's init.lua selects one), and with every
/// part of the screen that follows the cursor switched off.
pub fn open(alloc: std.mem.Allocator, log_path: []const u8) !*driver.Gui {
    return openWithEnv(alloc, log_path, &.{});
}

/// open(), with `app_env` added to the app's environment.
pub fn openWithEnv(alloc: std.mem.Allocator, log_path: []const u8, app_env: []const [2][]const u8) !*driver.Gui {
    std.Io.Dir.cwd().createDirPath(gui_io.io(), "tmp") catch {};
    std.Io.Dir.cwd().deleteFile(gui_io.io(), log_path) catch {};
    var g = try fixture.openWithLogConfigAndEnv(alloc, log_path, config_dir, app_env);
    errdefer g.deinit();
    // A frontend whose launch already settled on no chain (no [shaders] chain
    // to fall back to) logs nothing for this use(false).
    const already_none = blk: {
        const last = lastLine(alloc, log_path, "[CustomShader] active chain -> ") catch break :blk false;
        defer alloc.free(last);
        break :blk std.mem.endsWith(u8, std.mem.trimEnd(u8, last, "\r"), "-> none");
    };
    const mark = try app_log.lineMark(alloc, log_path);
    try g.exec("execute('lua zonvie.shader.use(false)')");
    if (!already_none) try app_log.waitAfter(alloc, log_path, "[CustomShader] active chain -> none", mark, 10_000);
    try g.exec("execute('set nocursorline noruler noshowcmd guicursor+=a:blinkon0 scrolloff=0 nowrap noswapfile')");
    return g;
}

/// Define chain `name` from one fixture shader, and wait for its compile.
pub fn define(g: *driver.Gui, alloc: std.mem.Allocator, name: []const u8) !void {
    const path = try std.fmt.allocPrint(alloc, "test/gui/fixtures/shaders/{s}.glsl", .{name});
    defer alloc.free(path);
    try defineFrom(g, alloc, name, path, "");
}

/// Define chain `name` from the shader at `path`, with extra fields of the
/// definition table in `opts` (Lua, each ending in a comma; may be empty),
/// and wait for the compile to end, in success or failure.
///
/// A frontend may compile on the thread that draws and present nothing
/// until it is done: a capture taken meanwhile is a frame from before the
/// define, however long it has stood still.
pub fn defineFrom(g: *driver.Gui, alloc: std.mem.Allocator, name: []const u8, path: []const u8, opts: []const u8) !void {
    const results = "get(g:, 'zv_define_results', 0)";
    const before = try g.evalInt(results);
    const expr = try std.fmt.allocPrint(
        alloc,
        "execute('lua zonvie.shader.define(\"{s}\", {{ {s} paths = {{ \"{s}\" }}, " ++
            "on_result = function(ok) vim.g.zv_define_ok = ok and 1 or 0 " ++
            "vim.g.zv_define_results = (vim.g.zv_define_results or 0) + 1 end }})')",
        .{ name, opts, path },
    );
    defer alloc.free(expr);
    try g.exec(expr);
    var timer = gui_io.Timer.start();
    while (try g.evalInt(results) == before) {
        if (timer.read() / std.time.ns_per_ms >= 20_000) {
            std.debug.print("[gui] chain '{s}' never reported a compile result\n", .{name});
            return error.Timeout;
        }
        gui_io.sleepNs(20 * std.time.ns_per_ms);
    }
    // Not an error: a scenario may define a shader that must not compile.
    if (try g.evalInt("get(g:, 'zv_define_ok', 1)") != 1) {
        std.debug.print("[gui] chain '{s}' was not accepted; the app log's \"[CustomShader] chain '{s}'\" line says why\n", .{ name, name });
    }
}

/// `zonvie.shader.use(name)`: the whole-surface chain, then wait until the
/// app draws through it.
pub fn useWhole(g: *driver.Gui, alloc: std.mem.Allocator, log_path: []const u8, name: []const u8) !void {
    const mark = try app_log.lineMark(alloc, log_path);
    const expr = try std.fmt.allocPrint(alloc, "execute('lua zonvie.shader.use(\"{s}\")')", .{name});
    defer alloc.free(expr);
    try g.exec(expr);
    const line = try std.fmt.allocPrint(alloc, "[CustomShader] active chain -> '{s}'", .{name});
    defer alloc.free(line);
    try app_log.waitAfter(alloc, log_path, line, mark, 10_000);
}

/// `zonvie.shader.use(false)`: no whole-surface chain.
pub fn useNone(g: *driver.Gui, alloc: std.mem.Allocator, log_path: []const u8) !void {
    const mark = try app_log.lineMark(alloc, log_path);
    try g.exec("execute('lua zonvie.shader.use(false)')");
    try app_log.waitAfter(alloc, log_path, "[CustomShader] active chain -> none", mark, 10_000);
}

/// Wait for a `[WindowChain]` line holding both `a` and `b` past `after_line`.
pub fn waitChain(alloc: std.mem.Allocator, log_path: []const u8, a: []const u8, b: []const u8, after_line: usize) !void {
    return waitChainLines(alloc, log_path, a, b, after_line, 1);
}

/// Wait for `n` such lines: one per window when several change together.
pub fn waitChainLines(alloc: std.mem.Allocator, log_path: []const u8, a: []const u8, b: []const u8, after_line: usize, n: usize) !void {
    var timer = gui_io.Timer.start();
    while (true) {
        const have = chainLines(alloc, log_path, a, b, after_line) catch 0;
        if (have >= n) return;
        if (timer.read() / std.time.ns_per_ms >= 10_000) {
            std.debug.print("[gui] app log held {d} of {d} {s} lines with \"{s}\" and \"{s}\" past line {d}\n", .{ have, n, chain_marker, a, b, after_line });
            return error.Timeout;
        }
        gui_io.sleepNs(20 * std.time.ns_per_ms);
    }
}

/// Lines both `a` and `b` occur on, among the `[WindowChain]` lines past
/// `after_line`.
fn chainLines(alloc: std.mem.Allocator, log_path: []const u8, a: []const u8, b: []const u8, after_line: usize) !usize {
    const lines = try app_log.linesAfter(alloc, log_path, chain_marker, after_line);
    defer alloc.free(lines);
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, lines, '\n');
    while (it.next()) |line| {
        if (std.mem.indexOf(u8, line, a) != null and std.mem.indexOf(u8, line, b) != null) n += 1;
    }
    return n;
}

fn waitChainLine(alloc: std.mem.Allocator, log_path: []const u8, a: []const u8, b: []const u8, after_line: usize) !void {
    var timer = gui_io.Timer.start();
    while (true) {
        if ((chainLines(alloc, log_path, a, b, after_line) catch 0) > 0) return;
        if (timer.read() / std.time.ns_per_ms >= 10_000) {
            std.debug.print("[gui] app log never held a {s} line with \"{s}\" and \"{s}\" past line {d}\n", .{ chain_marker, a, b, after_line });
            return error.Timeout;
        }
        gui_io.sleepNs(20 * std.time.ns_per_ms);
    }
}

/// `zonvie.shader.use(name, { win = <win_expr> })`, then wait until the app
/// draws that window through the chain. `win_expr` is a Lua expression.
pub fn assign(g: *driver.Gui, alloc: std.mem.Allocator, log_path: []const u8, name: []const u8, win_expr: []const u8) !void {
    const mark = try app_log.lineMark(alloc, log_path);
    const expr = try std.fmt.allocPrint(
        alloc,
        "execute('lua zonvie.shader.use(\"{s}\", {{ win = {s} }})')",
        .{ name, win_expr },
    );
    defer alloc.free(expr);
    try g.exec(expr);
    const chain = try std.fmt.allocPrint(alloc, "chain='{s}'", .{name});
    defer alloc.free(chain);
    try waitChainLine(alloc, log_path, chain, " attached", mark);
}

/// `zonvie.shader.use(nil, { win = <win_expr> })`, then wait until the app
/// stops drawing that window through a chain.
pub fn unassign(g: *driver.Gui, alloc: std.mem.Allocator, log_path: []const u8, win_expr: []const u8) !void {
    const mark = try app_log.lineMark(alloc, log_path);
    const expr = try std.fmt.allocPrint(alloc, "execute('lua zonvie.shader.use(nil, {{ win = {s} }})')", .{win_expr});
    defer alloc.free(expr);
    try g.exec(expr);
    try waitChainLine(alloc, log_path, "grid=", " detached", mark);
}

/// `[WindowChain]` lines holding `what`, over the whole log.
pub fn countChainLines(alloc: std.mem.Allocator, log_path: []const u8, what: []const u8) !usize {
    return chainLines(alloc, log_path, chain_marker, what, 0);
}

/// Where an assigned window sits in a capture, in capture pixels. The
/// capture is the whole OS window at drawable resolution with the editor
/// view at its bottom, so a drawable row is `top` rows down the capture.
pub const Geometry = struct {
    /// Capture column of the editor view's first pixel column.
    left: usize = 0,
    /// Capture row of the editor view's first pixel row.
    top: usize,
    /// The assigned window's size.
    win_w: usize,
    win_h: usize,
    cell_w: f64,
    cell_h: f64,

    /// Capture column of cell column `c` of a window at the view's left edge.
    pub fn col(self: Geometry, c: f64) usize {
        return self.left + self.widthPx(c);
    }

    /// The width of `c` cell columns.
    pub fn widthPx(self: Geometry, c: f64) usize {
        return @intFromFloat(@round(c * self.cell_w));
    }

    pub fn row(self: Geometry, r: f64) usize {
        return self.top + @as(usize, @intFromFloat(@round(r * self.cell_h)));
    }
};

fn lastLine(alloc: std.mem.Allocator, log_path: []const u8, marker: []const u8) ![]u8 {
    const lines = try app_log.linesAfter(alloc, log_path, marker, 0);
    defer alloc.free(lines);
    var it = std.mem.splitBackwardsScalar(u8, std.mem.trimEnd(u8, lines, "\n"), '\n');
    const line = it.next() orelse return error.LogLineMissing;
    if (line.len == 0) return error.LogLineMissing;
    return alloc.dupe(u8, line);
}

/// The two numbers after `key`, separated by `sep`.
fn pairAfter(line: []const u8, key: []const u8, sep: []const u8) ?[2]f64 {
    const at = std.mem.indexOf(u8, line, key) orelse return null;
    const rest = line[at + key.len ..];
    const mid = std.mem.indexOf(u8, rest, sep) orelse return null;
    var end = mid + sep.len;
    while (end < rest.len and (std.ascii.isDigit(rest[end]) or rest[end] == '.')) : (end += 1) {}
    const a = std.fmt.parseFloat(f64, rest[0..mid]) catch return null;
    const b = std.fmt.parseFloat(f64, rest[mid + sep.len .. end]) catch return null;
    return .{ a, b };
}

/// Where the editor view sits in a capture, in capture pixels: the part the
/// grid is drawn in, without the margins the app keeps around it (a card
/// layout's insets, a title bar). A chain draws nothing outside it.
pub fn view(alloc: std.mem.Allocator, log_path: []const u8, img: Image) !Rect {
    const r: Rect = if (builtin.os.tag == .windows) blk: {
        // The Windows capture is the client area and the app logs the
        // grid's place in it, in physical px.
        const insets = try lastLine(alloc, log_path, "[grid_insets]");
        defer alloc.free(insets);
        const l: usize = @intFromFloat(app_log.field(insets, "left") orelse return error.NoGridInsets);
        const t: usize = @intFromFloat(app_log.field(insets, "top") orelse return error.NoGridInsets);
        const rt: usize = @intFromFloat(app_log.field(insets, "right") orelse return error.NoGridInsets);
        const b: usize = @intFromFloat(app_log.field(insets, "bottom") orelse return error.NoGridInsets);
        break :blk .{ .x0 = l, .y0 = t, .x1 = img.w -| rt, .y1 = img.h -| b };
    } else if (builtin.os.tag == .linux) blk: {
        // The Linux app logs the view's place in the window instead of a
        // drawable size; viewInsets returns logical px.
        const v = try app_log.viewInsets(alloc, log_path);
        const px = struct {
            fn f(logical: f64, scale: f64) usize {
                return @intFromFloat(@round(logical * scale));
            }
        }.f;
        break :blk .{
            .x0 = px(v.left, v.scale),
            .y0 = px(v.top, v.scale),
            .x1 = img.w -| px(v.right, v.scale),
            .y1 = img.h -| px(v.bottom, v.scale),
        };
    } else blk: {
        // The macOS capture is the whole window with the drawable at its
        // bottom left.
        const fetch = try lastLine(alloc, log_path, "drawableSize=(");
        defer alloc.free(fetch);
        const drawable = pairAfter(fetch, "drawableSize=(", ", ") orelse return error.DrawableSizeUnparsable;
        const drawable_w: usize = @intFromFloat(drawable[0]);
        const drawable_h: usize = @intFromFloat(drawable[1]);
        if (drawable_h > img.h) return error.GeometryUnusable;
        break :blk .{ .x0 = 0, .y0 = img.h - drawable_h, .x1 = @min(drawable_w, img.w), .y1 = img.h };
    };
    if (r.x1 <= r.x0 or r.y1 <= r.y0) return error.GeometryUnusable;
    return r;
}

/// The geometry of the window the app last made chain textures for, which
/// has `win_cols` x `win_rows` cells (`winwidth()`, `winheight()`).
pub fn geometry(alloc: std.mem.Allocator, log_path: []const u8, img: Image, win_cols: i64, win_rows: i64) !Geometry {
    const textures = try lastLine(alloc, log_path, " textures ");
    defer alloc.free(textures);
    const tex = pairAfter(textures, " textures ", "x") orelse return error.TexturesLineUnparsable;
    const v = try view(alloc, log_path, img);
    if (win_cols <= 0 or win_rows <= 0) return error.GeometryUnusable;
    const geo: Geometry = .{
        .left = v.x0,
        .top = v.y0,
        .win_w = @intFromFloat(tex[0]),
        .win_h = @intFromFloat(tex[1]),
        .cell_w = tex[0] / @as(f64, @floatFromInt(win_cols)),
        .cell_h = tex[1] / @as(f64, @floatFromInt(win_rows)),
    };
    std.debug.print(
        "[gui] window chain geometry: capture {d}x{d}, view ({d},{d})-({d},{d}), window {d}x{d} px, cell {d:.1}x{d:.1}\n",
        .{ img.w, img.h, v.x0, v.y0, v.x1, v.y1, geo.win_w, geo.win_h, geo.cell_w, geo.cell_h },
    );
    return geo;
}

/// Pixels of [x0, x1) x [y0, y1) with any channel differing by more than 2.
/// Captures of different sizes differ everywhere. An empty region, or one
/// not inside `a`, is an error: a count of 0 over it would prove nothing.
pub fn regionDiff(a: Image, b: Image, x0: usize, y0: usize, x1: usize, y1: usize) !usize {
    try checkRegion(a, x0, y0, x1, y1);
    const xe = x1;
    const ye = y1;
    if (a.w != b.w or a.h != b.h) return (xe - x0) * (ye - y0);
    var n: usize = 0;
    var y = y0;
    while (y < ye) : (y += 1) {
        var x = x0;
        while (x < xe) : (x += 1) {
            const i = (y * a.w + x) * 4;
            var c: usize = 0;
            while (c < 3) : (c += 1) {
                const d = @as(i32, a.rgba[i + c]) - @as(i32, b.rgba[i + c]);
                if (@abs(d) > 2) {
                    n += 1;
                    break;
                }
            }
        }
    }
    return n;
}

fn checkRegion(img: Image, x0: usize, y0: usize, x1: usize, y1: usize) !void {
    if (x1 <= x0 or y1 <= y0 or x1 > img.w or y1 > img.h) {
        std.debug.print("[gui] region ({d},{d})-({d},{d}) is empty or outside the {d}x{d} capture\n", .{ x0, y0, x1, y1, img.w, img.h });
        return error.RegionUnusable;
    }
}

/// Print the bounding box of what regionDiff counts, for a failure report.
pub fn printDiffBox(label: []const u8, a: Image, b: Image, x0: usize, y0: usize, x1: usize, y1: usize) void {
    if (a.w != b.w or a.h != b.h) {
        std.debug.print("[gui] {s}: captures differ in size ({d}x{d} vs {d}x{d})\n", .{ label, a.w, a.h, b.w, b.h });
        return;
    }
    var min_x: usize = a.w;
    var min_y: usize = a.h;
    var max_x: usize = 0;
    var max_y: usize = 0;
    var y = y0;
    while (y < @min(y1, a.h)) : (y += 1) {
        var x = x0;
        while (x < @min(x1, a.w)) : (x += 1) {
            if ((regionDiff(a, b, x, y, x + 1, y + 1) catch 0) == 0) continue;
            min_x = @min(min_x, x);
            min_y = @min(min_y, y);
            max_x = @max(max_x, x);
            max_y = @max(max_y, y);
        }
    }
    std.debug.print("[gui] {s}: differing pixels lie in ({d},{d})-({d},{d})\n", .{ label, min_x, min_y, max_x, max_y });
}

fn fraction(img: Image, x0: usize, y0: usize, x1: usize, y1: usize, comptime pred: fn (r: u8, g: u8, b: u8) bool) !f64 {
    try checkRegion(img, x0, y0, x1, y1);
    const xe = x1;
    const ye = y1;
    var n: usize = 0;
    var y = y0;
    while (y < ye) : (y += 1) {
        var x = x0;
        while (x < xe) : (x += 1) {
            const i = (y * img.w + x) * 4;
            if (pred(img.rgba[i], img.rgba[i + 1], img.rgba[i + 2])) n += 1;
        }
    }
    return @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt((xe - x0) * (ye - y0)));
}

fn isPureRed(r: u8, g: u8, b: u8) bool {
    return r > 215 and g < 60 and b < 60;
}

fn isRedHeavy(r: u8, _: u8, _: u8) bool {
    return r > 215;
}

/// The share of [x0, x1) x [y0, y1) that is pure red (r > 215, g < 60, b < 60).
/// The region must be non-empty and inside the capture (regionDiff).
pub fn redFraction(img: Image, x0: usize, y0: usize, x1: usize, y1: usize) !f64 {
    return fraction(img, x0, y0, x1, y1, isPureRed);
}

/// The share of [x0, x1) x [y0, y1) whose red channel is above 215.
pub fn redChannelFraction(img: Image, x0: usize, y0: usize, x1: usize, y1: usize) !f64 {
    return fraction(img, x0, y0, x1, y1, isRedHeavy);
}

/// A rectangle of a capture, [x0, x1) x [y0, y1).
pub const Rect = struct {
    x0: usize,
    y0: usize,
    x1: usize,
    y1: usize,

    pub fn inset(self: Rect, px: usize) Rect {
        return .{ .x0 = self.x0 + px, .y0 = self.y0 + px, .x1 = self.x1 -| px, .y1 = self.y1 -| px };
    }
};

/// Where Neovim window `winnr` sits in a capture whose cells are `geo`'s,
/// from `win_screenpos()`, `winwidth()` and `winheight()`.
pub fn winRect(g: *driver.Gui, geo: Geometry, winnr: u32) !Rect {
    var buf: [64]u8 = undefined;
    const row = try g.evalInt(try std.fmt.bufPrint(&buf, "win_screenpos({d})[0]", .{winnr}));
    const col = try g.evalInt(try std.fmt.bufPrint(&buf, "win_screenpos({d})[1]", .{winnr}));
    const cols = try g.evalInt(try std.fmt.bufPrint(&buf, "winwidth({d})", .{winnr}));
    const rows = try g.evalInt(try std.fmt.bufPrint(&buf, "winheight({d})", .{winnr}));
    if (row < 1 or col < 1 or cols < 1 or rows < 1) return error.WindowNotOnScreen;
    return .{
        .x0 = geo.col(@floatFromInt(col - 1)),
        .y0 = geo.row(@floatFromInt(row - 1)),
        .x1 = geo.col(@floatFromInt(col - 1 + cols)),
        .y1 = geo.row(@floatFromInt(row - 1 + rows)),
    };
}

/// How many pixels of a rectangle satisfy a predicate, and the box they span.
pub const Found = struct {
    n: usize = 0,
    x0: usize = std.math.maxInt(usize),
    y0: usize = std.math.maxInt(usize),
    x1: usize = 0,
    y1: usize = 0,

    pub fn width(self: Found) usize {
        return if (self.n == 0) 0 else self.x1 - self.x0;
    }

    pub fn height(self: Found) usize {
        return if (self.n == 0) 0 else self.y1 - self.y0;
    }

    fn add(self: *Found, x: usize, y: usize) void {
        self.n += 1;
        self.x0 = @min(self.x0, x);
        self.y0 = @min(self.y0, y);
        self.x1 = @max(self.x1, x + 1);
        self.y1 = @max(self.y1, y + 1);
    }
};

pub fn isRed(r: u8, g: u8, b: u8) bool {
    return r > 200 and g < 60 and b < 60;
}

pub fn isGreen(r: u8, g: u8, b: u8) bool {
    return g > 200 and r < 60 and b < 60;
}

pub fn isBlue(r: u8, g: u8, b: u8) bool {
    return b > 200 and r < 60 and g < 60;
}

pub fn isMagenta(r: u8, g: u8, b: u8) bool {
    return r > 200 and b > 200 and g < 60;
}

/// The pixels of `rect` with colour `pred`.
pub fn find(img: Image, rect: Rect, comptime pred: fn (r: u8, g: u8, b: u8) bool) Found {
    var out: Found = .{};
    var y = rect.y0;
    while (y < @min(rect.y1, img.h)) : (y += 1) {
        var x = rect.x0;
        while (x < @min(rect.x1, img.w)) : (x += 1) {
            const i = (y * img.w + x) * 4;
            if (pred(img.rgba[i], img.rgba[i + 1], img.rgba[i + 2])) out.add(x, y);
        }
    }
    return out;
}

/// The pixels of `rect` whose channels differ between `a` and `b` by more
/// than `threshold` in sum. Captures of different sizes differ everywhere.
pub fn changed(a: Image, b: Image, rect: Rect, threshold: u32) Found {
    var out: Found = .{};
    const same_size = a.w == b.w and a.h == b.h;
    var y = rect.y0;
    while (y < @min(rect.y1, a.h)) : (y += 1) {
        var x = rect.x0;
        while (x < @min(rect.x1, a.w)) : (x += 1) {
            if (!same_size) {
                out.add(x, y);
                continue;
            }
            const i = (y * a.w + x) * 4;
            var sum: u32 = 0;
            var c: usize = 0;
            while (c < 3) : (c += 1) sum += @abs(@as(i32, a.rgba[i + c]) - @as(i32, b.rgba[i + c]));
            if (sum > threshold) out.add(x, y);
        }
    }
    return out;
}

/// The view `v` below the title bar, left of the scrollbar strip. The
/// margins around the view are left out: no chain draws there.
pub fn frameRect(img: Image, v: Rect) Rect {
    return .{ .x0 = v.x0, .y0 = @max(v.y0, img.h / 8), .x1 = frameRight(img, v), .y1 = v.y1 };
}

/// The right edge of what a whole-frame comparison covers in view `v`. The
/// strip past it, at the view's right edge, holds the rightmost window's
/// scrollbar, which shows and hides on a timer of its own and is not drawn
/// by the pass under test.
pub fn frameRight(img: Image, v: Rect) usize {
    return v.x1 -| (img.w - fx(img, 0.97));
}

/// `frac` of the capture's width, in pixels.
pub fn fx(img: Image, frac: f64) usize {
    return @intFromFloat(@as(f64, @floatFromInt(img.w)) * frac);
}
