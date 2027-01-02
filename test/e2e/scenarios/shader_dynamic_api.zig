// shader_dynamic_api — zonvie.shader.* defined from Neovim Lua reaches the
// core's registry through a real Neovim.
//
// The API is sent before nvim_ui_attach, so it exists while init.lua runs;
// the scenarios that need that give the harness an init file, the others
// call the API from a command. The registry is read directly, and values
// Neovim holds are read back through Harness.waitLua.
// Exercises: shader_api.lua, handleRpcNotification (zonvie_shader_*),
// shaderChainResult, resetShaderChainsForSession, rebuildShaderHlMasks.

const std = @import("std");
const zc = @import("zonvie_core");
const harness = @import("../harness.zig");
const Harness = harness.Harness;
const Event = harness.MsgShowEvent;

const trivial_src = "void mainImage(out vec4 c, in vec2 p){ c = vec4(1.0); }";
const define_a = "lua zonvie.shader.define('a', { sources = { '" ++ trivial_src ++ "' } })";

// ---- registry readers ----

const Named = struct { name: []const u8, generation: u32 };

fn waitChain(h: *Harness, name: []const u8, generation: u32) !void {
    h.waitUntil(Named{ .name = name, .generation = generation }, struct {
        fn check(n: Named, hh: *Harness) bool {
            hh.core.shader_registry_mu.lockUncancelable(zc.clock.io());
            defer hh.core.shader_registry_mu.unlock(zc.clock.io());
            const c = hh.core.shader_registry.find(n.name) orelse return false;
            return c.generation == n.generation;
        }
    }.check, h.opts.timeout_ms) catch |e| {
        std.debug.print("[e2e] chain '{s}' generation {d} never reached the registry\n", .{ name, generation });
        return e;
    };
}

const Kind = enum { default, none, named };
const Want = struct { kind: Kind, name: []const u8 = "" };

fn waitActive(h: *Harness, want: Want) !void {
    h.waitUntil(want, struct {
        fn check(w: Want, hh: *Harness) bool {
            hh.core.shader_registry_mu.lockUncancelable(zc.clock.io());
            defer hh.core.shader_registry_mu.unlock(zc.clock.io());
            const a = hh.core.shader_registry.activeNow();
            return switch (w.kind) {
                .default => a == .default,
                .none => a == .none,
                .named => a == .named and std.mem.eql(u8, a.named, w.name),
            };
        }
    }.check, h.opts.timeout_ms) catch |e| {
        std.debug.print("[e2e] active chain never became {s} '{s}'\n", .{ @tagName(want.kind), want.name });
        return e;
    };
}

fn waitCount(h: *Harness, want: usize) !void {
    h.waitUntil(want, struct {
        fn check(n: usize, hh: *Harness) bool {
            hh.core.shader_registry_mu.lockUncancelable(zc.clock.io());
            defer hh.core.shader_registry_mu.unlock(zc.clock.io());
            return hh.core.shader_registry.count() == n;
        }
    }.check, h.opts.timeout_ms) catch |e| {
        std.debug.print("[e2e] registry count never became {d}\n", .{want});
        return e;
    };
}

fn registryCount(h: *Harness) usize {
    h.core.shader_registry_mu.lockUncancelable(zc.clock.io());
    defer h.core.shader_registry_mu.unlock(zc.clock.io());
    return h.core.shader_registry.count();
}

fn waitWindows(h: *Harness, want: usize) !void {
    h.waitUntil(want, struct {
        fn check(n: usize, hh: *Harness) bool {
            hh.core.shader_registry_mu.lockUncancelable(zc.clock.io());
            defer hh.core.shader_registry_mu.unlock(zc.clock.io());
            return hh.core.shader_registry.windowChainCount() == n;
        }
    }.check, h.opts.timeout_ms) catch |e| {
        std.debug.print("[e2e] window assignment count never became {d}\n", .{want});
        return e;
    };
}

fn windowCount(h: *Harness) usize {
    h.core.shader_registry_mu.lockUncancelable(zc.clock.io());
    defer h.core.shader_registry_mu.unlock(zc.clock.io());
    return h.core.shader_registry.windowChainCount();
}

/// The window of the first table entry. Pre: the table is not empty.
fn firstWindow(h: *Harness) i64 {
    h.core.shader_registry_mu.lockUncancelable(zc.clock.io());
    defer h.core.shader_registry_mu.unlock(zc.clock.io());
    return h.core.shader_registry.windowChainAt(0).?.win;
}

fn windowChainIs(h: *Harness, win: i64, name: ?[]const u8) bool {
    h.core.shader_registry_mu.lockUncancelable(zc.clock.io());
    defer h.core.shader_registry_mu.unlock(zc.clock.io());
    const have = h.core.shader_registry.windowChain(win);
    if (name) |n| return have != null and std.mem.eql(u8, have.?, n);
    return have == null;
}

// ---- scenarios ----

pub fn runApiExistsInInit(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{
        .init_lua = "vim.g.zonvie_shader_seen = (type(_G.zonvie) == 'table' and type(zonvie.shader) == 'table') and 1 or 0",
    });
    defer h.deinit();
    try h.waitLua("vim.g.zonvie_shader_seen", "1", h.opts.timeout_ms);
}

pub fn runDefineAndUseFromInit(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{
        .init_lua = "zonvie.shader.define('a', { sources = { '" ++ trivial_src ++ "' } })\n" ++
            "zonvie.shader.use('a')",
    });
    defer h.deinit();
    try waitChain(h, "a", 1);
    try waitActive(h, .{ .kind = .named, .name = "a" });
}

pub fn runDefinePaths(alloc: std.mem.Allocator) !void {
    const cwd = try std.process.currentPathAlloc(zc.clock.io(), alloc);
    defer alloc.free(cwd);

    // CRLF and a non-ASCII byte: the file must arrive unchanged ('rb').
    const bytes = trivial_src ++ "\r\n// \xc3\xa9\n";
    try std.Io.Dir.cwd().createDirPath(zc.clock.io(), "tmp");
    try std.Io.Dir.cwd().writeFile(zc.clock.io(), .{ .sub_path = "tmp/e2e_shader_a.glsl", .data = bytes });
    defer std.Io.Dir.cwd().deleteFile(zc.clock.io(), "tmp/e2e_shader_a.glsl") catch {};

    var h = try Harness.init(alloc, .{});
    defer h.deinit();

    // Neovim starts in the home directory: a relative path only resolves
    // through its own current directory.
    const cd = try std.fmt.allocPrint(alloc, "cd {s}", .{cwd});
    defer alloc.free(cd);
    try h.command(cd);
    try h.command("lua zonvie.shader.define('p', { paths = { 'tmp/e2e_shader_a.glsl' } })");
    try waitChain(h, "p", 1);

    h.core.shader_registry_mu.lockUncancelable(zc.clock.io());
    defer h.core.shader_registry_mu.unlock(zc.clock.io());
    const c = h.core.shader_registry.find("p").?;
    try std.testing.expectEqual(@as(usize, 1), c.sources.len);
    try std.testing.expectEqualStrings(bytes, c.sources[0]);
}

pub fn runUseNilAndFalse(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{});
    defer h.deinit();
    try h.command(define_a);
    try h.command("lua zonvie.shader.use('a')");
    try waitActive(h, .{ .kind = .named, .name = "a" });
    try h.command("lua zonvie.shader.use(false)");
    try waitActive(h, .{ .kind = .none });
    try h.command("lua zonvie.shader.use('a')");
    try waitActive(h, .{ .kind = .named, .name = "a" });
    try h.command("lua zonvie.shader.use(nil)");
    try waitActive(h, .{ .kind = .default });
}

pub fn runUndefine(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{});
    defer h.deinit();
    try h.command(define_a);
    try h.command("lua zonvie.shader.use('a')");
    try waitActive(h, .{ .kind = .named, .name = "a" });
    try h.command("lua zonvie.shader.undefine('a')");
    try waitCount(h, 0);
    try waitActive(h, .{ .kind = .default });
    // Lua forgot the name too.
    try h.waitLua("pcall(zonvie.shader.use, 'a')", "false", h.opts.timeout_ms);
}

pub fn runCompileFailureReachesOnResult(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{});
    defer h.deinit();
    try h.command("lua zonvie.shader.define('a', { sources = { '" ++ trivial_src ++ "' }, " ++
        "on_result = function(ok, err) vim.g.r_ok = ok and 1 or 0; vim.g.r_err = err end })");
    try waitChain(h, "a", 1);
    h.core.shaderChainResult("a", 1, false, "boom");
    try h.waitLua("tostring(vim.g.r_ok) .. '/' .. tostring(vim.g.r_err)", "0/boom", h.opts.timeout_ms);
}

// The default routes decide per message kind; one catch-all keeps this
// scenario independent of the kind vim.notify happens to produce.
var all_to_mini = [_]zc.config.MsgRoute{
    .{ .filter = .{ .event = .msg_show }, .view = .mini },
};

fn isShaderWarning(e: Event) bool {
    return std.mem.indexOf(u8, e.content, "zonvie: shader 'a': boom") != null;
}

pub fn runCompileFailureWarns(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{ .ext_messages = true, .msg_routes = &all_to_mini });
    defer h.deinit();
    try h.command(define_a);
    try waitChain(h, "a", 1);
    h.core.shaderChainResult("a", 1, false, "boom");
    h.waitMsgShow(isShaderWarning, h.opts.timeout_ms) catch |e| {
        h.dumpMsgShows();
        return e;
    };
}

fn isFailedUseWarning(e: Event) bool {
    return std.mem.indexOf(u8, e.content, "zonvie: shader 'a': shader chain failed to compile; keeping the current chain") != null;
}

// use() of a chain whose only compile failed keeps the current chain and
// says so.
pub fn runUseOfFailedChainWarns(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{ .ext_messages = true, .msg_routes = &all_to_mini });
    defer h.deinit();
    try h.command(define_a);
    try waitChain(h, "a", 1);
    h.core.shaderChainResult("a", 1, false, "boom");
    try h.command("lua zonvie.shader.use('a')");
    h.waitMsgShow(isFailedUseWarning, h.opts.timeout_ms) catch |e| {
        h.dumpMsgShows();
        return e;
    };
}

// An identical define replaces on_result; the new callback hears the known
// result.
pub fn runIdenticalDefineCallsNewOnResult(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{});
    defer h.deinit();
    const spec = "lua zonvie.shader.define('a', { sources = { '" ++ trivial_src ++ "' }, on_result = function(ok) vim.g.";
    try h.command(spec ++ "r1 = tostring(ok) end })");
    try waitChain(h, "a", 1);
    h.core.shaderChainResult("a", 1, true, null);
    try h.waitLua("tostring(vim.g.r1)", "true", h.opts.timeout_ms);
    try h.command(spec ++ "r2 = tostring(ok) end })");
    try h.waitLua("tostring(vim.g.r2)", "true", h.opts.timeout_ms);
    try waitChain(h, "a", 1);
}

fn generationOf(h: *Harness, name: []const u8) u32 {
    h.core.shader_registry_mu.lockUncancelable(zc.clock.io());
    defer h.core.shader_registry_mu.unlock(zc.clock.io());
    const c = h.core.shader_registry.find(name) orelse return 0;
    return c.generation;
}

// Frontends cache compiled chains by (name, generation): a name defined
// again after undefine must not get a generation it had before.
pub fn runUndefineThenDefineGetsNewGeneration(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{});
    defer h.deinit();
    try h.command("lua zonvie.shader.define('x', { sources = { '" ++ trivial_src ++ "' } })");
    try waitChain(h, "x", 1);
    try h.command("lua zonvie.shader.undefine('x') zonvie.shader.define('x', { sources = { '// other\\n" ++ trivial_src ++ "' } })");
    h.waitUntil({}, struct {
        fn check(_: void, hh: *Harness) bool {
            return generationOf(hh, "x") > 1;
        }
    }.check, h.opts.timeout_ms) catch |e| {
        std.debug.print("[e2e] chain 'x' stayed at generation {d}\n", .{generationOf(h, "x")});
        return e;
    };
}

/// `false <prefix>` when `code` raises an error whose text starts with `prefix`.
fn expectLuaError(h: *Harness, alloc: std.mem.Allocator, code: []const u8, prefix: []const u8) !void {
    const expr = try std.fmt.allocPrint(
        alloc,
        "(function() local ok, e = pcall(function() {s} end) return tostring(ok) .. ' ' .. tostring(e):sub(1, {d}) end)()",
        .{ code, prefix.len },
    );
    defer alloc.free(expr);
    const want = try std.fmt.allocPrint(alloc, "false {s}", .{prefix});
    defer alloc.free(want);
    try h.waitLua(expr, want, h.opts.timeout_ms);
}

pub fn runLuaErrors(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{});
    defer h.deinit();
    const define_prefix = "zonvie.shader.define: ";
    try expectLuaError(h, alloc, "zonvie.shader.define(1, {})", define_prefix);
    try expectLuaError(h, alloc, "zonvie.shader.define('a', {})", define_prefix);
    try expectLuaError(h, alloc, "zonvie.shader.define('a', { paths = {}, sources = {} })", define_prefix);
    try expectLuaError(h, alloc, "zonvie.shader.define('a', { sources = { 1 } })", define_prefix);
    try expectLuaError(h, alloc, "zonvie.shader.define('a', { sources = {} })", "zonvie.shader.define: sources must be a non-empty list of strings");
    try expectLuaError(h, alloc, "zonvie.shader.define('a', { paths = { a = 'x' } })", "zonvie.shader.define: paths must be a non-empty list of strings");
    try expectLuaError(h, alloc, "zonvie.shader.define('a', { paths = { '/nonexistent/none.glsl' } })", define_prefix);
    try expectLuaError(h, alloc, "zonvie.shader.define('a', { paths = { '.' } })", "zonvie.shader.define: cannot read '.'");
    try expectLuaError(h, alloc, "zonvie.shader.use('never-defined')", "zonvie.shader.use: 'never-defined' is not defined");
    try expectLuaError(h, alloc, "zonvie.shader.use('a', { win = 0 })", "zonvie.shader.use: 'a' is not defined");
    // None of those reached the core.
    try std.testing.expectEqual(@as(usize, 0), registryCount(h));
}

fn maskAt(h: *Harness, grid: i64, row: u32, col: u32) u32 {
    const cell = h.cellAt(grid, row, col);
    h.core.grid_mu.lockUncancelable(zc.clock.io());
    defer h.core.grid_mu.unlock(zc.clock.io());
    const masks = h.core.shader_hl_masks.items;
    return if (cell.hl < masks.len) masks[cell.hl] else 0;
}

const Probe = struct { grid: i64, row: u32, col: u32, want: u32 };

fn waitMask(h: *Harness, grid: i64, row: u32, col: u32, want: u32) !void {
    h.waitUntil(Probe{ .grid = grid, .row = row, .col = col, .want = want }, struct {
        fn check(p: Probe, hh: *Harness) bool {
            return maskAt(hh, p.grid, p.row, p.col) == p.want;
        }
    }.check, h.opts.timeout_ms) catch |e| {
        std.debug.print("[e2e] row {d} col {d}: mask {b}, waited for {b}\n", .{ row, col, maskAt(h, grid, row, col), want });
        return e;
    };
}

pub fn runTwoChainsDifferentGroups(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{});
    defer h.deinit();

    // Masks exist only while cell text is on.
    h.core.grid_mu.lockUncancelable(zc.clock.io());
    h.core.setShaderInputsEnabledLocked(zc.SHADER_INPUT_CELL_TEXT);
    h.core.grid_mu.unlock(zc.clock.io());

    // a owns bit 0; b follows with String at bit 1 and Comment at bit 2.
    try h.command("lua zonvie.shader.define('a', { sources = { '// @zonvie-hl-groups: Comment\\n" ++ trivial_src ++ "' } })");
    try h.command("lua zonvie.shader.define('b', { sources = { '// @zonvie-hl-groups: String Comment\\n" ++ trivial_src ++ "' } })");
    try waitChain(h, "a", 1);
    // Generations are registry-wide.
    try waitChain(h, "b", 2);

    // Extmark highlights name the groups directly, whatever the syntax or
    // Tree-sitter setup is.
    try h.command(
        \\lua vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'cc ss' }) local ns = vim.api.nvim_create_namespace('e2e') vim.api.nvim_buf_set_extmark(0, ns, 0, 0, { end_col = 2, hl_group = 'Comment' }) vim.api.nvim_buf_set_extmark(0, ns, 0, 3, { end_col = 5, hl_group = 'String' })
    );
    const g = h.winGrid();
    try waitMask(h, g, 0, 0, 0b101);
    try waitMask(h, g, 0, 1, 0b101);
    try waitMask(h, g, 0, 3, 0b010);
    try waitMask(h, g, 0, 4, 0b010);
    // Neither group: no bit.
    try waitMask(h, g, 0, 2, 0);
}

/// Define `name` with a declaration of `n` groups, G01 G02 ...; `tail` is
/// extra spec fields.
fn defineGroups(h: *Harness, alloc: std.mem.Allocator, name: []const u8, n: usize, tail: []const u8) !void {
    var groups: std.ArrayListUnmanaged(u8) = .empty;
    defer groups.deinit(alloc);
    for (1..n + 1) |i| try groups.print(alloc, " G{d:0>2}", .{i});
    const cmd = try std.fmt.allocPrint(
        alloc,
        "lua zonvie.shader.define('{s}', {{ sources = {{ '// @zonvie-hl-groups:{s}\\n{s}' }}{s} }})",
        .{ name, groups.items, trivial_src, tail },
    );
    defer alloc.free(cmd);
    try h.command(cmd);
}

const record_rejection = ", on_result = function(ok, err) vim.g.rej = ok and 'ok' or 'rejected' end";

// A redefine the core rejects leaves the old chain in the registry, so the
// name must stay usable.
pub fn runRejectedRedefineKeepsName(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{});
    defer h.deinit();

    try defineGroups(h, alloc, "a", 1, "");
    try waitChain(h, "a", 1);
    // big takes 30 bits; with a's one, one bit is left. Generations are
    // registry-wide, so big's first is 2.
    try defineGroups(h, alloc, "big", 30, "");
    try waitChain(h, "big", 2);

    try defineGroups(h, alloc, "a", 4, record_rejection);
    try h.waitLua("tostring(vim.g.rej)", "rejected", h.opts.timeout_ms);

    try h.waitLua("tostring(pcall(zonvie.shader.use, 'a'))", "true", h.opts.timeout_ms);
    try waitActive(h, .{ .kind = .named, .name = "a" });
    // The core still holds a's first definition.
    try waitChain(h, "a", 1);
}

// A first define that is rejected leaves nothing in the registry, so Lua
// forgets the name.
pub fn runRejectedFirstDefineForgetsName(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{});
    defer h.deinit();

    try defineGroups(h, alloc, "big", 30, "");
    try waitChain(h, "big", 1);
    try defineGroups(h, alloc, "c", 4, record_rejection);
    try h.waitLua("tostring(vim.g.rej)", "rejected", h.opts.timeout_ms);
    try expectLuaError(h, alloc, "zonvie.shader.use('c')", "zonvie.shader.use: 'c' is not defined");
    try std.testing.expectEqual(@as(usize, 1), registryCount(h));
}

// A window assigned in the same chunk as a first define the core rejects is
// not in the core's table, so Lua must forget it too: a kept entry would make
// the same assignment a no-op once the name is defined for real.
pub fn runRejectedFirstDefineForgetsWindow(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{});
    defer h.deinit();

    try defineGroups(h, alloc, "big", 30, "");
    try waitChain(h, "big", 1);
    const cmd = try std.fmt.allocPrint(
        alloc,
        "lua zonvie.shader.define('c', {{ sources = {{ '// @zonvie-hl-groups: G01 G02 G03 G04\\n{s}' }}" ++
            record_rejection ++ " }}) zonvie.shader.use('c', {{ win = 0 }})",
        .{trivial_src},
    );
    defer alloc.free(cmd);
    try h.command(cmd);
    try h.waitLua("tostring(vim.g.rej)", "rejected", h.opts.timeout_ms);
    try h.waitLua("next(zonvie.shader._win)", "nil", h.opts.timeout_ms);
    try std.testing.expectEqual(@as(usize, 0), windowCount(h));

    try h.command("lua zonvie.shader.undefine('big')");
    try waitCount(h, 0);
    try defineGroups(h, alloc, "c", 4, "");
    try waitCount(h, 1);
    try h.command("lua zonvie.shader.use('c', { win = 0 })");
    try waitWindows(h, 1);
}

pub fn runRestartEmptiesRegistry(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{});
    defer h.deinit();

    try h.command(define_a);
    try h.command("lua zonvie.shader.use('a')");
    try waitChain(h, "a", 1);
    try waitActive(h, .{ .kind = .named, .name = "a" });

    // :restart quits with :qall, which a modified buffer would refuse.
    try h.command("set nomodified");
    const flush_before = h.flush_seq.load(.seq_cst);
    try h.command("restart");
    try h.waitUntil(flush_before, struct {
        fn check(before: u64, hh: *Harness) bool {
            return hh.core.transport_kind == .socket and hh.flush_seq.load(.seq_cst) > before;
        }
    }.check, h.opts.timeout_ms);

    try waitCount(h, 0);
    try waitActive(h, .{ .kind = .default });
    // The restarted Neovim got the API again, and it knows no names.
    try h.waitLua("type(zonvie.shader.define) .. '/' .. tostring(pcall(zonvie.shader.use, 'a'))", "function/false", h.opts.timeout_ms);
}

fn switchCounters(h: *Harness) struct { unlink_sends: u32, input_resets: u32 } {
    h.core.grid_mu.lockUncancelable(zc.clock.io());
    defer h.core.grid_mu.unlock(zc.clock.io());
    return .{ .unlink_sends = h.core.shader_hl_unlink_sends.load(.monotonic), .input_resets = h.core.shader_input_resets };
}

// use() switches between defined chains without a hl-unlink send to Neovim
// and without the full cell-text resend that setShaderInputsEnabledLocked
// causes.
pub fn runUseSwitchSendsNothing(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{});
    defer h.deinit();

    h.core.grid_mu.lockUncancelable(zc.clock.io());
    h.core.setShaderInputsEnabledLocked(zc.SHADER_INPUT_CELL_TEXT);
    h.core.grid_mu.unlock(zc.clock.io());

    try h.command("lua zonvie.shader.define('a', { sources = { '// @zonvie-hl-groups: Comment\\nuint t = zonvieCellText;\\n" ++ trivial_src ++ "' } })");
    try h.command("lua zonvie.shader.define('b', { sources = { '// @zonvie-hl-groups: String\\n" ++ trivial_src ++ "' } })");
    try waitChain(h, "a", 1);
    // Generations are registry-wide.
    try waitChain(h, "b", 2);
    // Each define of a group-declaring chain sends one unlink call; both are out before the baseline.
    try h.waitUntil({}, struct {
        fn check(_: void, hh: *Harness) bool {
            hh.core.grid_mu.lockUncancelable(zc.clock.io());
            defer hh.core.grid_mu.unlock(zc.clock.io());
            return !hh.core.shader_hl_unlink_pending and hh.core.shader_hl_unlink_sends.load(.monotonic) >= 2;
        }
    }.check, h.opts.timeout_ms);

    // A chain's first use turns its inputs on, once ('a' reads cell text and
    // so cell ages too); that is behind the baseline.
    const before_first_use = switchCounters(h);
    try h.command("lua zonvie.shader.use('a')");
    try waitActive(h, .{ .kind = .named, .name = "a" });
    try h.waitLua("1", "1", h.opts.timeout_ms);
    try std.testing.expectEqual(before_first_use.input_resets + 1, switchCounters(h).input_resets);

    const base = switchCounters(h);
    for (0..20) |_| {
        try h.command("lua zonvie.shader.use('a')");
        try h.command("lua zonvie.shader.use('b')");
    }
    try waitActive(h, .{ .kind = .named, .name = "b" });
    // use() runs on the RPC thread after the command returns; a round trip
    // through Neovim orders this read after the last one was sent.
    try h.waitLua("1", "1", h.opts.timeout_ms);

    const after = switchCounters(h);
    try std.testing.expectEqual(base.unlink_sends, after.unlink_sends);
    try std.testing.expectEqual(base.input_resets, after.input_resets);
}

// ---- per-window assignments ----

const open_float = "vim.api.nvim_open_win(0, false, { relative = 'editor', row = 0, col = 0, width = 1, height = 1 })";
const assign_16_floats = "lua for _ = 1, 16 do zonvie.shader.use('a', { win = " ++ open_float ++ " }) end";

fn winText(alloc: std.mem.Allocator, win: i64) ![]u8 {
    return std.fmt.allocPrint(alloc, "{d}", .{win});
}

pub fn runWindowUseReachesCore(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{});
    defer h.deinit();
    try h.command(define_a);
    try waitChain(h, "a", 1);
    try h.command("lua zonvie.shader.use('a', { win = 0 })");
    try waitWindows(h, 1);
    const win = firstWindow(h);
    try std.testing.expect(windowChainIs(h, win, "a"));
    const text = try winText(alloc, win);
    defer alloc.free(text);
    try h.waitLua("vim.api.nvim_get_current_win()", text, h.opts.timeout_ms);
    // A window use does not select the whole-surface chain.
    try waitActive(h, .{ .kind = .default });
}

pub fn runWindowUseExplicitId(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{});
    defer h.deinit();
    try h.command(define_a);
    try waitChain(h, "a", 1);
    try h.command("vsplit");
    try h.command("lua vim.g.other = vim.fn.win_getid(vim.fn.winnr('#'))");
    try h.command("lua zonvie.shader.use('a', { win = vim.g.other })");
    try waitWindows(h, 1);
    const win = firstWindow(h);
    const text = try winText(alloc, win);
    defer alloc.free(text);
    try h.waitLua("vim.g.other", text, h.opts.timeout_ms);
    // It is the window that is not current.
    try h.waitLua("vim.api.nvim_get_current_win() ~= vim.g.other", "true", h.opts.timeout_ms);
}

pub fn runWindowLuaErrors(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{});
    defer h.deinit();
    try h.command(define_a);
    try waitChain(h, "a", 1);
    const p = "zonvie.shader.use: ";
    try expectLuaError(h, alloc, "zonvie.shader.use('a', { win = 99999 })", p ++ "window 99999 is not valid");
    try expectLuaError(h, alloc, "zonvie.shader.use('never', { win = 0 })", p ++ "'never' is not defined");
    try expectLuaError(h, alloc, "zonvie.shader.use('a', { win = 'x' })", p ++ "win must be a window id");
    try expectLuaError(h, alloc, "zonvie.shader.use('a', { win = 1.5 })", p ++ "win must be a window id");
    try expectLuaError(h, alloc, "zonvie.shader.use(1, { win = 0 })", p ++ "name must be a string, nil or false");
    // A window id that is nil must not select the whole-surface chain.
    try expectLuaError(h, alloc, "zonvie.shader.use('a', { win = vim.g.no_such_window })", p ++ "opts needs 'win', a window id");
    try expectLuaError(h, alloc, "zonvie.shader.use('a', {})", p ++ "opts needs 'win', a window id");
    try expectLuaError(h, alloc, "zonvie.shader.use('a', 0)", p ++ "opts must be a table");
    try waitActive(h, .{ .kind = .default });
    // Lua raised before sending: the core's table stays empty.
    try std.testing.expectEqual(@as(usize, 0), windowCount(h));
}

pub fn runWindowLimit(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{});
    defer h.deinit();
    try h.command(define_a);
    try waitChain(h, "a", 1);
    try h.command(assign_16_floats);
    try waitWindows(h, 16);
    try expectLuaError(
        h,
        alloc,
        "zonvie.shader.use('a', { win = " ++ open_float ++ " })",
        "zonvie.shader.use: at most 16 windows can have a shader chain",
    );
    try std.testing.expectEqual(@as(usize, 16), windowCount(h));
}

pub fn runWindowLimitPrunesDeadWindows(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{});
    defer h.deinit();
    try h.command(define_a);
    try waitChain(h, "a", 1);
    try h.command(assign_16_floats);
    try waitWindows(h, 16);

    // A close the WinClosed autocmd never sees.
    const dead = firstWindow(h);
    const close_cmd = try std.fmt.allocPrint(alloc, "noautocmd call nvim_win_close({d}, v:true)", .{dead});
    defer alloc.free(close_cmd);
    try h.command(close_cmd);
    try std.testing.expect(windowChainIs(h, dead, "a"));

    try h.command("lua zonvie.shader.use('a', { win = " ++ open_float ++ " })");
    // The dead entry leaves before the new one arrives, so a full table
    // without it means the assignment went through.
    h.waitUntil(dead, struct {
        fn check(w: i64, hh: *Harness) bool {
            return windowChainIs(hh, w, null) and windowCount(hh) == 16;
        }
    }.check, h.opts.timeout_ms) catch |e| {
        std.debug.print("[e2e] dead window {d} stayed, count {d}\n", .{ dead, windowCount(h) });
        return e;
    };
}

pub fn runWindowCloseRemoves(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{});
    defer h.deinit();
    try h.command(define_a);
    try waitChain(h, "a", 1);
    try h.command("vsplit");
    try h.command("lua zonvie.shader.use('a', { win = 0 })");
    try waitWindows(h, 1);
    try h.command("close");
    try waitWindows(h, 0);
}

/// How many windows the core lists, and the first one's grid.
fn listedWindows(h: *Harness, first_grid: *i64) usize {
    var buf: [zc.SHADER_WINDOW_CHAINS_MAX]zc.zonvie_shader_window_chain = undefined;
    const n = h.core.shaderWindowChains(&buf);
    first_grid.* = if (n > 0) buf[0].grid_id else 0;
    return n;
}

pub fn runWindowChainListed(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{});
    defer h.deinit();
    try h.command(define_a);
    try waitChain(h, "a", 1);
    try h.command("vsplit");
    try h.command("lua zonvie.shader.use('a', { win = 0 })");
    h.waitUntil({}, struct {
        fn check(_: void, hh: *Harness) bool {
            var grid: i64 = 0;
            return listedWindows(hh, &grid) == 1 and grid > 1;
        }
    }.check, h.opts.timeout_ms) catch |e| {
        std.debug.print("[e2e] the assigned split never appeared in the window chain list\n", .{});
        return e;
    };
    try h.command("close");
    h.waitUntil({}, struct {
        fn check(_: void, hh: *Harness) bool {
            var grid: i64 = 0;
            return listedWindows(hh, &grid) == 0;
        }
    }.check, h.opts.timeout_ms) catch |e| {
        std.debug.print("[e2e] the closed window stayed in the window chain list\n", .{});
        return e;
    };
}

pub fn runWindowRepeatSendsNothing(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{});
    defer h.deinit();
    try h.command(define_a);
    try waitChain(h, "a", 1);
    try h.command("lua zonvie.shader.use('a', { win = 0 })");
    try waitWindows(h, 1);
    const win = firstWindow(h);

    h.core.shader_registry_mu.lockUncancelable(zc.clock.io());
    const rev = h.core.shader_registry.revision();
    h.core.shader_registry_mu.unlock(zc.clock.io());
    const base = switchCounters(h);

    // The Lua mirror swallows repeats; raw notifications put the same
    // assignment to the core itself.
    const raw = try std.fmt.allocPrint(
        alloc,
        "lua for _ = 1, 20 do zonvie.shader.use('a', {{ win = 0 }}) vim.rpcnotify(vim.g.zonvie_channel, 'zonvie_shader_use', 'a', {d}) end vim.g.done = 1",
        .{win},
    );
    defer alloc.free(raw);
    try h.command(raw);
    try h.waitLua("vim.g.done", "1", h.opts.timeout_ms);
    // A round trip orders the reads after the last notification.
    try h.waitLua("1", "1", h.opts.timeout_ms);

    h.core.shader_registry_mu.lockUncancelable(zc.clock.io());
    const rev_after = h.core.shader_registry.revision();
    h.core.shader_registry_mu.unlock(zc.clock.io());
    try std.testing.expectEqual(rev, rev_after);
    const after = switchCounters(h);
    try std.testing.expectEqual(base.unlink_sends, after.unlink_sends);
    try std.testing.expectEqual(base.input_resets, after.input_resets);
}

pub fn runWindowUndefineClears(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{});
    defer h.deinit();
    try h.command(define_a);
    try waitChain(h, "a", 1);
    try h.command("vsplit");
    try h.command("lua zonvie.shader.use('a', { win = 0 }) vim.cmd('wincmd w') zonvie.shader.use('a', { win = 0 })");
    try waitWindows(h, 2);
    try h.command("lua zonvie.shader.undefine('a')");
    try waitWindows(h, 0);
    try waitCount(h, 0);
    try h.waitLua("next(zonvie.shader._win)", "nil", h.opts.timeout_ms);
    try h.waitLua("pcall(zonvie.shader.use, nil, { win = 0 })", "true", h.opts.timeout_ms);
}

pub fn runWindowRestartClears(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{});
    defer h.deinit();
    try h.command(define_a);
    try waitChain(h, "a", 1);
    try h.command("lua zonvie.shader.use('a', { win = 0 })");
    try waitWindows(h, 1);

    try h.command("set nomodified");
    const flush_before = h.flush_seq.load(.seq_cst);
    try h.command("restart");
    try h.waitUntil(flush_before, struct {
        fn check(before: u64, hh: *Harness) bool {
            return hh.core.transport_kind == .socket and hh.flush_seq.load(.seq_cst) > before;
        }
    }.check, h.opts.timeout_ms);

    try waitWindows(h, 0);
    // The restarted Neovim's mirror is empty too.
    try h.waitLua("next(zonvie.shader._win)", "nil", h.opts.timeout_ms);
}

fn isFailedWindowWarning(e: Event) bool {
    return std.mem.indexOf(u8, e.content, "zonvie: shader 'a': shader chain failed to compile; the window is drawn without it") != null;
}

pub fn runWindowFailedChainWarns(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{ .ext_messages = true, .msg_routes = &all_to_mini });
    defer h.deinit();
    try h.command(define_a);
    try waitChain(h, "a", 1);
    h.core.shaderChainResult("a", 1, false, "boom");
    try h.command("lua zonvie.shader.use('a', { win = 0 })");
    h.waitMsgShow(isFailedWindowWarning, h.opts.timeout_ms) catch |e| {
        h.dumpMsgShows();
        return e;
    };
}

pub fn runGlobalUseUnchanged(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{});
    defer h.deinit();
    try h.command(define_a);
    try waitChain(h, "a", 1);
    try h.command("lua zonvie.shader.use('a')");
    try waitActive(h, .{ .kind = .named, .name = "a" });
    try h.command("lua zonvie.shader.use('a', { win = 0 })");
    try waitWindows(h, 1);
    try waitActive(h, .{ .kind = .named, .name = "a" });
    try h.command("lua zonvie.shader.use(nil)");
    try waitActive(h, .{ .kind = .default });
    try std.testing.expectEqual(@as(usize, 1), windowCount(h));
}
