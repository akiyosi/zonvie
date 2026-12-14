const std = @import("std");
const frontend_rules = @import("frontend_rules.zig");

pub const max_chains = 16;
pub const max_passes = 8;
pub const max_source_bytes = 1 << 20;
pub const max_name_bytes = 63;
pub const max_window_chains = 16;

pub const DefineError = error{
    InvalidName, // empty, longer than max_name_bytes, or contains a NUL
    TooManyChains,
    TooManyPasses, // 0 passes or more than max_passes
    SourceTooLarge,
    HlGroupsFull, // no contiguous free bit range of the declared size
    OutOfMemory,
};

pub const PreserveAlpha = enum(u8) { off = 0, on = 1, from_config = 2 };
pub const CompileState = enum(u8) { pending = 0, ok = 1, failed = 2 };
pub const Active = union(enum) { default, none, named: []const u8 };

/// Invariant: good_sources is null exactly when good_generation is 0 or equals
/// generation (the current sources are then the good ones).
pub const Chain = struct {
    name: []u8,
    generation: u32,
    sources: [][]u8,
    preserve_alpha: PreserveAlpha,
    state: CompileState, // of `generation`
    good_generation: u32,
    good_sources: ?[][]u8,
    good_preserve_alpha: PreserveAlpha,
    hl_shift: u8,
    hl_names: [][]u8,
    input_flags: u32,
    /// Selected as the whole-surface chain or assigned to a window at least
    /// once since the name was defined; a redefinition keeps it. Only a used
    /// chain's inputs are produced (inputFlags). It never goes back to
    /// false, so switching between chains does not switch inputs off and on.
    used: bool = false,
};

pub const DefineOutcome = enum { unchanged, changed };

/// .unchanged: the window already had that name (or had none to remove).
pub const WindowUse = enum { unchanged, changed, unknown_name, full };

pub const WindowChain = struct { win: i64, name: []const u8 }; // name borrows from the registry

const WindowEntry = struct {
    win: i64,
    name_buf: [max_name_bytes]u8,
    name_len: u8,

    fn name(self: *const WindowEntry) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

const Kind = enum { default, none, named };

pub const Registry = struct {
    alloc: std.mem.Allocator,
    chains: std.ArrayListUnmanaged(Chain) = .empty,
    default_shift: u8 = 0,
    default_names: [][]u8 = &.{},
    active_kind: Kind = .default,
    active_name: ?[]u8 = null,
    rev: u32 = 0,
    // The last generation handed out. Frontends key their compiled-chain
    // caches by (name, generation), so a generation is never reused within
    // this registry's lifetime: not after undefine, clear or resetSession.
    last_generation: u32 = 0,
    // Window assignments in insertion order; entries [0, window_count) are live.
    // Every live entry names a defined chain.
    windows: [max_window_chains]WindowEntry = undefined,
    window_count: u8 = 0,

    pub fn init(alloc: std.mem.Allocator) Registry {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Registry) void {
        self.dropAll();
        self.chains.deinit(self.alloc);
    }

    /// Identical sources and preserve_alpha as the current definition: .unchanged, nothing touched.
    pub fn define(self: *Registry, name: []const u8, sources: []const []const u8, preserve_alpha: PreserveAlpha) DefineError!DefineOutcome {
        if (name.len == 0 or name.len > max_name_bytes or std.mem.indexOfScalar(u8, name, 0) != null) return error.InvalidName;
        if (sources.len == 0 or sources.len > max_passes) return error.TooManyPasses;
        for (sources) |s| {
            if (s.len > max_source_bytes) return error.SourceTooLarge;
        }

        const existing = self.find(name);
        if (existing) |c| {
            if (c.preserve_alpha == preserve_alpha and sourcesEqual(c.sources, sources)) return .unchanged;
        } else {
            if (self.chains.items.len >= max_chains) return error.TooManyChains;
            try self.chains.ensureUnusedCapacity(self.alloc, 1);
        }

        const joined = try joinSources(self.alloc, sources);
        defer self.alloc.free(joined);
        const new_names = try self.declaredNames(joined);
        errdefer freeList(self.alloc, new_names);

        // A redefinition searches with its own old range counted as free, and
        // keeps the range when the declaration is unchanged.
        const shift: u8 = blk: {
            if (existing) |c| {
                if (namesEqual(c.hl_names, new_names)) break :blk c.hl_shift;
            }
            break :blk self.findRange(new_names.len, existing, false) orelse return error.HlGroupsFull;
        };

        const new_sources = try dupList(self.alloc, sources);
        errdefer freeList(self.alloc, new_sources);

        var flags: u32 = 0;
        for (sources) |s| {
            if (frontend_rules.shaderUsesEditInputs(s)) flags |= frontend_rules.SHADER_INPUT_CELL_AGE;
            if (frontend_rules.shaderUsesCellText(s)) flags |= frontend_rules.SHADER_INPUT_CELL_TEXT;
        }

        if (existing) |c| {
            if (c.state == .ok) {
                c.good_sources = c.sources;
            } else {
                freeList(self.alloc, c.sources);
            }
            freeList(self.alloc, c.hl_names);
            c.sources = new_sources;
            c.preserve_alpha = preserve_alpha;
            c.generation = self.nextGeneration();
            c.state = .pending;
            c.hl_shift = shift;
            c.hl_names = new_names;
            c.input_flags = flags;
        } else {
            const owned_name = try self.alloc.dupe(u8, name);
            self.chains.appendAssumeCapacity(.{
                .name = owned_name,
                .generation = self.nextGeneration(),
                .sources = new_sources,
                .preserve_alpha = preserve_alpha,
                .state = .pending,
                .good_generation = 0,
                .good_sources = null,
                .good_preserve_alpha = preserve_alpha,
                .hl_shift = shift,
                .hl_names = new_names,
                .input_flags = flags,
            });
        }
        self.rev +%= 1;
        return .changed;
    }

    /// False when no chain has that name. An active chain being removed makes `active` .default.
    pub fn undefine(self: *Registry, name: []const u8) bool {
        for (self.chains.items, 0..) |*c, i| {
            if (!std.mem.eql(u8, c.name, name)) continue;
            if (self.active_kind == .named and std.mem.eql(u8, self.active_name.?, name)) {
                self.alloc.free(self.active_name.?);
                self.active_name = null;
                self.active_kind = .default;
            }
            var w: usize = 0;
            while (w < self.window_count) {
                if (std.mem.eql(u8, self.windows[w].name(), name)) {
                    self.removeWindowAt(w);
                } else {
                    w += 1;
                }
            }
            self.freeChain(c);
            _ = self.chains.orderedRemove(i);
            self.rev +%= 1;
            return true;
        }
        return false;
    }

    /// `name == null` removes the assignment of `win`. A name no chain has is
    /// .unknown_name; a 17th window is .full; both change nothing. Assigning the
    /// name a window already has, or removing from a window that has none, is
    /// .unchanged. `rev` moves exactly when the result is .changed.
    pub fn setWindowChain(self: *Registry, win: i64, name: ?[]const u8) WindowUse {
        const index: ?usize = for (self.windows[0..self.window_count], 0..) |e, i| {
            if (e.win == win) break i;
        } else null;
        const n = name orelse {
            const i = index orelse return .unchanged;
            self.removeWindowAt(i);
            self.rev +%= 1;
            return .changed;
        };
        const chain = self.find(n) orelse return .unknown_name;
        if (index) |i| {
            if (std.mem.eql(u8, self.windows[i].name(), chain.name)) return .unchanged;
            setEntryName(&self.windows[i], chain.name);
            chain.used = true;
            self.rev +%= 1;
            return .changed;
        }
        if (self.window_count >= max_window_chains) return .full;
        chain.used = true;
        const e = &self.windows[self.window_count];
        e.win = win;
        setEntryName(e, chain.name);
        self.window_count += 1;
        self.rev +%= 1;
        return .changed;
    }

    pub fn windowChain(self: *const Registry, win: i64) ?[]const u8 {
        for (self.windows[0..self.window_count]) |*e| {
            if (e.win == win) return e.name();
        }
        return null;
    }

    pub fn windowChainCount(self: *const Registry) usize {
        return self.window_count;
    }

    pub fn windowChainAt(self: *const Registry, index: usize) ?WindowChain {
        if (index >= self.window_count) return null;
        const e = &self.windows[index];
        return .{ .win = e.win, .name = e.name() };
    }

    /// The config chain's declaration. Returns whether its range changed.
    /// error.HlGroupsFull leaves the default chain with no range.
    pub fn setDefaultDecl(self: *Registry, source: []const u8) DefineError!bool {
        const new_names = try self.declaredNames(source);
        if (namesEqual(self.default_names, new_names)) {
            freeList(self.alloc, new_names);
            return false;
        }
        const shift = self.findRange(new_names.len, null, true) orelse {
            freeList(self.alloc, new_names);
            freeList(self.alloc, self.default_names);
            self.default_names = &.{};
            self.default_shift = 0;
            self.rev +%= 1;
            return error.HlGroupsFull;
        };
        freeList(self.alloc, self.default_names);
        self.default_names = new_names;
        self.default_shift = shift;
        self.rev +%= 1;
        return true;
    }

    pub fn find(self: *Registry, name: []const u8) ?*Chain {
        for (self.chains.items) |*c| {
            if (std.mem.eql(u8, c.name, name)) return c;
        }
        return null;
    }

    /// .named with an unknown name returns false and changes nothing.
    pub fn setActive(self: *Registry, active: Active) bool {
        switch (active) {
            .default, .none => {
                const kind: Kind = if (active == .default) .default else .none;
                if (self.active_kind == kind) return true;
                self.clearActiveName();
                self.active_kind = kind;
            },
            .named => |name| {
                const chain = self.find(name) orelse return false;
                if (self.active_kind == .named and std.mem.eql(u8, self.active_name.?, name)) return true;
                // Copy from the chain's name: `name` may alias the old active_name, which is freed below.
                const copy = self.alloc.dupe(u8, chain.name) catch return false;
                chain.used = true;
                self.clearActiveName();
                self.active_name = copy;
                self.active_kind = .named;
            },
        }
        self.rev +%= 1;
        return true;
    }

    pub fn activeNow(self: *const Registry) Active {
        return switch (self.active_kind) {
            .default => .default,
            .none => .none,
            .named => .{ .named = self.active_name.? },
        };
    }

    /// Record a compile result. Returns false (and changes nothing) when
    /// `generation` is not that chain's current generation, or when that
    /// generation already has a result: a later report flipping ok to failed
    /// would leave good_generation naming sources a redefine frees.
    pub fn recordResult(self: *Registry, name: []const u8, generation: u32, ok: bool) bool {
        const c = self.find(name) orelse return false;
        if (c.generation != generation or c.state != .pending) return false;
        c.state = if (ok) .ok else .failed;
        if (ok) {
            if (c.good_sources) |g| freeList(self.alloc, g);
            c.good_sources = null;
            c.good_generation = generation;
            c.good_preserve_alpha = c.preserve_alpha;
        }
        self.rev +%= 1;
        return true;
    }

    /// Bit i -> the name that owns it, "" for a free bit. Slices borrow from the registry.
    pub fn hlBitNames(self: *const Registry, out: *[32][]const u8) void {
        for (out) |*o| o.* = "";
        for (self.default_names, 0..) |n, i| out[self.default_shift + i] = n;
        for (self.chains.items) |c| {
            for (c.hl_names, 0..) |n, i| out[c.hl_shift + i] = n;
        }
    }

    pub fn defaultHlShift(self: *const Registry) u8 {
        return self.default_shift;
    }

    pub fn defaultHlCount(self: *const Registry) u8 {
        return @intCast(self.default_names.len);
    }

    /// OR of input_flags over every chain that has been used (Chain.used); the
    /// default chain's flags are the frontend's. A chain that is only defined
    /// costs no input.
    pub fn inputFlags(self: *const Registry) u32 {
        var flags: u32 = 0;
        for (self.chains.items) |c| {
            if (c.used) flags |= c.input_flags;
        }
        return flags;
    }

    /// Removes every chain and the default declaration; active becomes .default.
    pub fn clear(self: *Registry) void {
        const had = self.chains.items.len != 0 or self.default_names.len != 0 or self.active_kind != .default or self.window_count != 0;
        self.dropAll();
        self.chains.clearRetainingCapacity();
        if (had) self.rev +%= 1;
    }

    /// Removes every chain and the selection; active becomes .default. The
    /// default declaration keeps its range: frontends compiled the config
    /// chain with that shift and do not recompile it.
    pub fn resetSession(self: *Registry) void {
        const had = self.chains.items.len != 0 or self.active_kind != .default or self.window_count != 0;
        self.window_count = 0;
        for (self.chains.items) |*c| self.freeChain(c);
        self.chains.clearRetainingCapacity();
        self.clearActiveName();
        self.active_kind = .default;
        if (had) self.rev +%= 1;
    }

    pub fn count(self: *const Registry) usize {
        return self.chains.items.len;
    }

    pub fn at(self: *Registry, index: usize) ?*Chain {
        if (index >= self.chains.items.len) return null;
        return &self.chains.items[index];
    }

    /// +1 on every define/undefine/setDefaultDecl/setActive/recordResult/setWindowChain/clear/resetSession that changed something.
    pub fn revision(self: *const Registry) u32 {
        return self.rev;
    }

    // Frees every chain, the default declaration and the active name, leaving
    // the chain list's items stale: callers clear or deinit it right after.
    fn dropAll(self: *Registry) void {
        self.window_count = 0;
        for (self.chains.items) |*c| self.freeChain(c);
        freeList(self.alloc, self.default_names);
        self.default_names = &.{};
        self.default_shift = 0;
        self.clearActiveName();
        self.active_kind = .default;
    }

    // Generation 0 means "rejected" to Neovim, so it is skipped on wrap.
    fn nextGeneration(self: *Registry) u32 {
        self.last_generation +%= 1;
        if (self.last_generation == 0) self.last_generation = 1;
        return self.last_generation;
    }

    fn removeWindowAt(self: *Registry, index: usize) void {
        std.mem.copyForwards(WindowEntry, self.windows[index .. self.window_count - 1], self.windows[index + 1 .. self.window_count]);
        self.window_count -= 1;
    }

    fn setEntryName(e: *WindowEntry, name: []const u8) void {
        @memcpy(e.name_buf[0..name.len], name);
        e.name_len = @intCast(name.len);
    }

    fn clearActiveName(self: *Registry) void {
        if (self.active_name) |n| self.alloc.free(n);
        self.active_name = null;
    }

    fn freeChain(self: *Registry, c: *Chain) void {
        self.alloc.free(c.name);
        freeList(self.alloc, c.sources);
        if (c.good_sources) |g| freeList(self.alloc, g);
        freeList(self.alloc, c.hl_names);
    }

    // Owned copies of the names declared in `source`, in declaration order.
    fn declaredNames(self: *Registry, source: []const u8) ![][]u8 {
        var parsed: [frontend_rules.max_hl_groups][]const u8 = undefined;
        const n = frontend_rules.parseHlGroups(source, &parsed);
        return dupList(self.alloc, parsed[0..n]);
    }

    // First fit among the bits not owned by any chain other than `skip` (and
    // not by the default declaration when `skip_default`). No compaction.
    fn findRange(self: *const Registry, size: usize, skip: ?*const Chain, skip_default: bool) ?u8 {
        var used: u64 = 0;
        if (!skip_default) used |= rangeMask(self.default_shift, self.default_names.len);
        for (self.chains.items) |*c| {
            if (skip != null and c == skip.?) continue;
            used |= rangeMask(c.hl_shift, c.hl_names.len);
        }
        var s: usize = 0;
        while (s + size <= frontend_rules.max_hl_groups) : (s += 1) {
            if (used & rangeMask(s, size) == 0) return @intCast(s);
        }
        return null;
    }
};

fn rangeMask(shift: usize, size: usize) u64 {
    return ((@as(u64, 1) << @intCast(size)) - 1) << @intCast(shift);
}

fn sourcesEqual(a: []const []u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!std.mem.eql(u8, x, y)) return false;
    }
    return true;
}

fn namesEqual(a: []const []u8, b: []const []u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!std.mem.eql(u8, x, y)) return false;
    }
    return true;
}

// Pass sources joined with "\n": the text the highlight declaration is read from.
fn joinSources(alloc: std.mem.Allocator, sources: []const []const u8) ![]u8 {
    var total: usize = sources.len -| 1;
    for (sources) |s| total += s.len;
    const buf = try alloc.alloc(u8, total);
    var pos: usize = 0;
    for (sources, 0..) |s, i| {
        if (i != 0) {
            buf[pos] = '\n';
            pos += 1;
        }
        @memcpy(buf[pos..][0..s.len], s);
        pos += s.len;
    }
    return buf[0..pos];
}

fn dupList(alloc: std.mem.Allocator, items: []const []const u8) ![][]u8 {
    const out = try alloc.alloc([]u8, items.len);
    var done: usize = 0;
    errdefer {
        for (out[0..done]) |s| alloc.free(s);
        alloc.free(out);
    }
    while (done < items.len) : (done += 1) out[done] = try alloc.dupe(u8, items[done]);
    return out;
}

fn freeList(alloc: std.mem.Allocator, list: [][]u8) void {
    if (list.len == 0) return;
    for (list) |s| alloc.free(s);
    alloc.free(list);
}

// ---- tests ----

// "// @zonvie-hl-groups: <prefix>0 <prefix>1 ..." with n names; caller frees.
fn declSrc(prefix: []const u8, n: usize) ![]u8 {
    var list: std.ArrayListUnmanaged(u8) = .empty;
    errdefer list.deinit(std.testing.allocator);
    try list.appendSlice(std.testing.allocator, "// @zonvie-hl-groups:");
    for (0..n) |i| {
        const piece = try std.fmt.allocPrint(std.testing.allocator, " {s}{d}", .{ prefix, i });
        defer std.testing.allocator.free(piece);
        try list.appendSlice(std.testing.allocator, piece);
    }
    try list.appendSlice(std.testing.allocator, "\nvoid mainImage(){}");
    return list.toOwnedSlice(std.testing.allocator);
}

fn defineDecl(r: *Registry, name: []const u8, prefix: []const u8, n: usize) !DefineOutcome {
    const s = try declSrc(prefix, n);
    defer std.testing.allocator.free(s);
    return r.define(name, &.{s}, .from_config);
}

test "shader_registry: define then find reports generation 1, pending, declared range at bit 0" {
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    try std.testing.expectEqual(DefineOutcome.changed, try r.define("a", &.{"// @zonvie-hl-groups: X Y\nvoid mainImage(){}"}, .from_config));
    const c = r.find("a").?;
    try std.testing.expectEqual(@as(u32, 1), c.generation);
    try std.testing.expectEqual(CompileState.pending, c.state);
    try std.testing.expectEqual(@as(u8, 0), c.hl_shift);
    try std.testing.expectEqual(@as(usize, 2), c.hl_names.len);
}

test "shader_registry: an identical define is unchanged and keeps the generation" {
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    const s: []const []const u8 = &.{"void mainImage(){}"};
    try std.testing.expectEqual(DefineOutcome.changed, try r.define("a", s, .on));
    const rev = r.revision();
    try std.testing.expectEqual(DefineOutcome.unchanged, try r.define("a", s, .on));
    try std.testing.expectEqual(@as(u32, 1), r.find("a").?.generation);
    try std.testing.expectEqual(rev, r.revision());
    // A different preserve_alpha is a change.
    try std.testing.expectEqual(DefineOutcome.changed, try r.define("a", s, .off));
    try std.testing.expectEqual(@as(u32, 2), r.find("a").?.generation);
}

test "shader_registry: two chains get adjacent ranges and a shared name sets a bit in each" {
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    _ = try r.define("a", &.{"// @zonvie-hl-groups: X Y\n"}, .from_config);
    _ = try r.define("b", &.{"// @zonvie-hl-groups: Y Z\n"}, .from_config);
    try std.testing.expectEqual(@as(u8, 0), r.find("a").?.hl_shift);
    try std.testing.expectEqual(@as(u8, 2), r.find("b").?.hl_shift);
    var bits: [32][]const u8 = undefined;
    r.hlBitNames(&bits);
    try std.testing.expectEqualStrings("X", bits[0]);
    try std.testing.expectEqualStrings("Y", bits[1]);
    try std.testing.expectEqualStrings("Y", bits[2]);
    try std.testing.expectEqualStrings("Z", bits[3]);
    for (bits[4..]) |b| try std.testing.expectEqualStrings("", b);
}

test "shader_registry: undefine frees the range and the next define reuses it" {
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    _ = try defineDecl(&r, "a", "a", 2);
    _ = try defineDecl(&r, "b", "b", 2);
    try std.testing.expect(r.undefine("a"));
    try std.testing.expect(!r.undefine("a"));
    _ = try defineDecl(&r, "c", "c", 2);
    try std.testing.expectEqual(@as(u8, 0), r.find("c").?.hl_shift);
    try std.testing.expectEqual(@as(u8, 2), r.find("b").?.hl_shift);
}

test "shader_registry: a declaration that does not fit fails and leaves the registry as it was" {
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    _ = try defineDecl(&r, "a", "a", 20);
    const rev = r.revision();
    try std.testing.expectError(error.HlGroupsFull, defineDecl(&r, "b", "b", 13));
    try std.testing.expectEqual(@as(usize, 1), r.count());
    try std.testing.expectEqual(rev, r.revision());
    try std.testing.expect(r.find("b") == null);
}

test "shader_registry: a redefinition whose new declaration does not fit keeps the old definition" {
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    _ = try defineDecl(&r, "a", "a", 10);
    _ = try defineDecl(&r, "b", "b", 20);
    const rev = r.revision();
    try std.testing.expectError(error.HlGroupsFull, defineDecl(&r, "a", "n", 14));
    const a = r.find("a").?;
    try std.testing.expectEqual(@as(u32, 1), a.generation);
    try std.testing.expectEqual(@as(usize, 10), a.hl_names.len);
    try std.testing.expectEqualStrings("a0", a.hl_names[0]);
    try std.testing.expectEqual(rev, r.revision());
    // Growing into its own old range is allowed.
    _ = try defineDecl(&r, "a", "n", 10);
    try std.testing.expectEqual(@as(u8, 0), r.find("a").?.hl_shift);
}

test "shader_registry: a fragmented space refuses a range larger than any gap" {
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    _ = try defineDecl(&r, "a", "a", 10);
    _ = try defineDecl(&r, "b", "b", 10);
    _ = try defineDecl(&r, "c", "c", 10);
    try std.testing.expect(r.undefine("a"));
    try std.testing.expect(r.undefine("c"));
    try std.testing.expectError(error.HlGroupsFull, defineDecl(&r, "d", "d", 13));
    _ = try defineDecl(&r, "d", "d", 12);
    try std.testing.expectEqual(@as(u8, 20), r.find("d").?.hl_shift);
}

test "shader_registry: a redefinition with an unchanged declaration keeps its range" {
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    _ = try defineDecl(&r, "a", "a", 2);
    _ = try defineDecl(&r, "b", "b", 2);
    try std.testing.expect(r.undefine("a"));
    try std.testing.expectEqual(@as(u8, 2), r.find("b").?.hl_shift);
    // Same declaration, different source text: first fit would give 0.
    try std.testing.expectEqual(DefineOutcome.changed, try r.define("b", &.{"// @zonvie-hl-groups: b0 b1\nvoid mainImage(){ /* v2 */ }"}, .from_config));
    const b = r.find("b").?;
    try std.testing.expectEqual(@as(u8, 2), b.hl_shift);
    // Generations are registry-wide: a took 1, b 2, this redefine 3.
    try std.testing.expectEqual(@as(u32, 3), b.generation);
}

test "shader_registry: limits" {
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    const ok_src: []const []const u8 = &.{"x"};
    try std.testing.expectError(error.InvalidName, r.define("", ok_src, .on));
    const long_name = "a" ** (max_name_bytes + 1);
    try std.testing.expectError(error.InvalidName, r.define(long_name, ok_src, .on));
    try std.testing.expectError(error.InvalidName, r.define("a\x00b", ok_src, .on));
    _ = try r.define("a" ** max_name_bytes, ok_src, .on);

    try std.testing.expectError(error.TooManyPasses, r.define("p", &.{}, .on));
    const nine: []const []const u8 = &.{ "x", "x", "x", "x", "x", "x", "x", "x", "x" };
    try std.testing.expectError(error.TooManyPasses, r.define("p", nine, .on));
    _ = try r.define("p", nine[0..max_passes], .on);

    const big = try std.testing.allocator.alloc(u8, max_source_bytes + 1);
    defer std.testing.allocator.free(big);
    @memset(big, ' ');
    try std.testing.expectError(error.SourceTooLarge, r.define("big", &.{big}, .on));
    _ = try r.define("big", &.{big[0..max_source_bytes]}, .on);

    // 3 chains so far; fill up to max_chains, then one more fails.
    var i: usize = r.count();
    while (i < max_chains) : (i += 1) {
        var buf: [8]u8 = undefined;
        const n = try std.fmt.bufPrint(&buf, "c{d}", .{i});
        _ = try r.define(n, ok_src, .on);
    }
    try std.testing.expectEqual(@as(usize, max_chains), r.count());
    try std.testing.expectError(error.TooManyChains, r.define("overflow", ok_src, .on));
    // Redefining an existing chain at the limit is still allowed.
    _ = try r.define("p", ok_src, .on);
}

test "shader_registry: recordResult ignores a stale generation" {
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    _ = try r.define("a", &.{"one"}, .on);
    _ = try r.define("a", &.{"two"}, .on);
    try std.testing.expectEqual(@as(u32, 2), r.find("a").?.generation);
    try std.testing.expect(!r.recordResult("a", 1, true));
    try std.testing.expectEqual(CompileState.pending, r.find("a").?.state);
    try std.testing.expect(!r.recordResult("missing", 1, true));
    try std.testing.expect(r.recordResult("a", 2, true));
    const c = r.find("a").?;
    try std.testing.expectEqual(CompileState.ok, c.state);
    try std.testing.expectEqual(@as(u32, 2), c.good_generation);
    try std.testing.expect(c.good_sources == null);
}

test "shader_registry: a failed redefinition keeps the last good sources" {
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    _ = try r.define("a", &.{"S1"}, .on);
    try std.testing.expect(r.recordResult("a", 1, true));
    _ = try r.define("a", &.{"S2"}, .off);
    try std.testing.expect(r.recordResult("a", 2, false));
    const c = r.find("a").?;
    try std.testing.expectEqual(CompileState.failed, c.state);
    try std.testing.expectEqual(@as(u32, 1), c.good_generation);
    try std.testing.expectEqualStrings("S1", c.good_sources.?[0]);
    try std.testing.expectEqual(PreserveAlpha.on, c.good_preserve_alpha);
    try std.testing.expectEqualStrings("S2", c.sources[0]);
    // A third define while failed keeps the older good sources.
    _ = try r.define("a", &.{"S3"}, .off);
    try std.testing.expectEqualStrings("S1", r.find("a").?.good_sources.?[0]);
}

test "shader_registry: setActive refuses an unknown name; undefine of the active chain falls back to default" {
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    try std.testing.expect(!r.setActive(.{ .named = "nope" }));
    try std.testing.expect(r.activeNow() == .default);
    _ = try r.define("a", &.{"x"}, .on);
    try std.testing.expect(r.setActive(.{ .named = "a" }));
    try std.testing.expectEqualStrings("a", r.activeNow().named);
    try std.testing.expect(r.setActive(.none));
    try std.testing.expect(r.activeNow() == .none);
    try std.testing.expect(r.setActive(.{ .named = "a" }));
    try std.testing.expect(r.undefine("a"));
    try std.testing.expect(r.activeNow() == .default);
}

test "shader_registry: inputFlags is the union over the chains that were used" {
    const age = frontend_rules.SHADER_INPUT_CELL_AGE;
    const text = frontend_rules.SHADER_INPUT_CELL_TEXT;
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    try std.testing.expectEqual(@as(u32, 0), r.inputFlags());
    _ = try r.define("a", &.{"void mainImage(){ float t = iCellAge; }"}, .on);
    _ = try r.define("b", &.{"void mainImage(){ uint t = zonvieCellText; }"}, .on);
    // Defined only: nothing is produced for them.
    try std.testing.expectEqual(@as(u32, 0), r.inputFlags());
    try std.testing.expect(r.setActive(.{ .named = "a" }));
    try std.testing.expectEqual(age, r.inputFlags());
    try std.testing.expectEqual(WindowUse.changed, r.setWindowChain(7, "b"));
    const both = r.inputFlags();
    try std.testing.expect(both & text != 0 and both & age != 0);
    // Leaving a chain keeps its inputs on: a switch back costs no resend.
    try std.testing.expect(r.setActive(.none));
    try std.testing.expectEqual(WindowUse.changed, r.setWindowChain(7, null));
    try std.testing.expectEqual(both, r.inputFlags());
    // A redefinition is still the used chain, with its new inputs.
    try std.testing.expect(r.undefine("b"));
    try std.testing.expectEqual(age, r.inputFlags());
    _ = try r.define("a", &.{"void mainImage(){}"}, .on);
    try std.testing.expectEqual(@as(u32, 0), r.inputFlags());
    try std.testing.expect(r.undefine("a"));
    // Defined again, the name starts unused.
    _ = try r.define("a", &.{"void mainImage(){ float t = iCellAge; }"}, .on);
    try std.testing.expectEqual(@as(u32, 0), r.inputFlags());
}

test "shader_registry: a refused assignment does not mark its chain used" {
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    _ = try r.define("a", &.{"x"}, .on);
    _ = try r.define("b", &.{"void mainImage(){ float t = iCellAge; }"}, .on);
    var w: i64 = 1;
    while (w <= max_window_chains) : (w += 1) _ = r.setWindowChain(w, "a");
    try std.testing.expectEqual(WindowUse.full, r.setWindowChain(99, "b"));
    try std.testing.expectEqual(@as(u32, 0), r.inputFlags());
}

test "shader_registry: the default declaration takes a range like any chain and fails when none fits" {
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    _ = try defineDecl(&r, "a", "a", 30);
    const d5 = try declSrc("d", 5);
    defer std.testing.allocator.free(d5);
    try std.testing.expectError(error.HlGroupsFull, r.setDefaultDecl(d5));
    try std.testing.expectEqual(@as(u8, 0), r.defaultHlCount());

    // With room, the default range sits after the chain and a chain defined
    // later avoids it.
    const d2 = try declSrc("d", 2);
    defer std.testing.allocator.free(d2);
    try std.testing.expect(try r.setDefaultDecl(d2));
    try std.testing.expectEqual(@as(u8, 30), r.defaultHlShift());
    try std.testing.expectEqual(@as(u8, 2), r.defaultHlCount());
    try std.testing.expect(!(try r.setDefaultDecl(d2)));
    try std.testing.expectError(error.HlGroupsFull, defineDecl(&r, "b", "b", 1));
}

test "shader_registry: clear empties everything and makes default active" {
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    _ = try defineDecl(&r, "a", "a", 3);
    _ = try defineDecl(&r, "b", "b", 3);
    const d = try declSrc("d", 2);
    defer std.testing.allocator.free(d);
    _ = try r.setDefaultDecl(d);
    try std.testing.expect(r.setActive(.{ .named = "b" }));
    const rev = r.revision();
    r.clear();
    try std.testing.expectEqual(@as(usize, 0), r.count());
    try std.testing.expect(r.activeNow() == .default);
    try std.testing.expectEqual(@as(u8, 0), r.defaultHlCount());
    try std.testing.expectEqual(@as(u32, 0), r.inputFlags());
    try std.testing.expect(r.find("a") == null);
    try std.testing.expect(r.revision() != rev);
    var bits: [32][]const u8 = undefined;
    r.hlBitNames(&bits);
    for (bits) |b| try std.testing.expectEqualStrings("", b);
    const rev2 = r.revision();
    r.clear();
    try std.testing.expectEqual(rev2, r.revision());
}

test "shader_registry: a name defined again after undefine gets a generation never used before" {
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    _ = try r.define("x", &.{"one"}, .on);
    _ = try r.define("x", &.{"two"}, .on);
    _ = try r.define("y", &.{"y"}, .on);
    const y_gen = r.find("y").?.generation;
    try std.testing.expect(r.undefine("x"));
    _ = try r.define("x", &.{"three"}, .on);
    const g = r.find("x").?.generation;
    try std.testing.expect(g != 1 and g != 2 and g != y_gen);
}

test "shader_registry: generations keep growing across resetSession" {
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    _ = try r.define("x", &.{"one"}, .on);
    const before = r.find("x").?.generation;
    r.resetSession();
    _ = try r.define("x", &.{"two"}, .on);
    try std.testing.expect(r.find("x").?.generation > before);
}

test "shader_registry: resetSession drops chains and the selection but keeps the default range" {
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    _ = try defineDecl(&r, "a", "a", 3);
    const d = try declSrc("d", 2);
    defer std.testing.allocator.free(d);
    _ = try r.setDefaultDecl(d);
    try std.testing.expectEqual(@as(u8, 3), r.defaultHlShift());
    try std.testing.expect(r.setActive(.{ .named = "a" }));
    r.resetSession();
    try std.testing.expectEqual(@as(usize, 0), r.count());
    try std.testing.expect(r.activeNow() == .default);
    try std.testing.expectEqual(@as(u8, 3), r.defaultHlShift());
    try std.testing.expectEqual(@as(u8, 2), r.defaultHlCount());
}

test "shader_registry: a window assignment is stored, replaced and removed" {
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    _ = try r.define("a", &.{"x"}, .on);
    _ = try r.define("b", &.{"y"}, .on);
    try std.testing.expectEqual(WindowUse.changed, r.setWindowChain(1000, "a"));
    try std.testing.expectEqualStrings("a", r.windowChain(1000).?);
    try std.testing.expectEqual(@as(usize, 1), r.windowChainCount());
    try std.testing.expectEqual(WindowUse.changed, r.setWindowChain(1000, "b"));
    try std.testing.expectEqualStrings("b", r.windowChain(1000).?);
    try std.testing.expectEqual(@as(usize, 1), r.windowChainCount());
    const e = r.windowChainAt(0).?;
    try std.testing.expectEqual(@as(i64, 1000), e.win);
    try std.testing.expectEqualStrings("b", e.name);
    try std.testing.expect(r.windowChainAt(1) == null);
    try std.testing.expectEqual(WindowUse.changed, r.setWindowChain(1000, null));
    try std.testing.expect(r.windowChain(1000) == null);
    try std.testing.expectEqual(@as(usize, 0), r.windowChainCount());
}

test "shader_registry: repeating an assignment or removing a missing one changes nothing" {
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    _ = try r.define("a", &.{"x"}, .on);
    try std.testing.expectEqual(WindowUse.changed, r.setWindowChain(1000, "a"));
    const rev = r.revision();
    try std.testing.expectEqual(WindowUse.unchanged, r.setWindowChain(1000, "a"));
    try std.testing.expectEqual(rev, r.revision());
    try std.testing.expectEqual(WindowUse.unchanged, r.setWindowChain(2000, null));
    try std.testing.expectEqual(rev, r.revision());
    try std.testing.expectEqual(@as(usize, 1), r.windowChainCount());
}

test "shader_registry: an unknown name is refused" {
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    _ = try r.define("a", &.{"x"}, .on);
    const rev = r.revision();
    try std.testing.expectEqual(WindowUse.unknown_name, r.setWindowChain(1000, "nope"));
    try std.testing.expectEqual(@as(usize, 0), r.windowChainCount());
    try std.testing.expectEqual(rev, r.revision());
}

test "shader_registry: the 17th window is refused and the 16 stay" {
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    _ = try r.define("a", &.{"x"}, .on);
    _ = try r.define("b", &.{"y"}, .on);
    var w: i64 = 1;
    while (w <= max_window_chains) : (w += 1) {
        try std.testing.expectEqual(WindowUse.changed, r.setWindowChain(w, "a"));
    }
    const rev = r.revision();
    try std.testing.expectEqual(WindowUse.full, r.setWindowChain(17, "a"));
    try std.testing.expectEqual(@as(usize, max_window_chains), r.windowChainCount());
    try std.testing.expect(r.windowChain(17) == null);
    try std.testing.expectEqual(rev, r.revision());
    // A window that already has an entry is not a new window.
    try std.testing.expectEqual(WindowUse.changed, r.setWindowChain(3, "b"));
    try std.testing.expectEqualStrings("b", r.windowChain(3).?);
    try std.testing.expectEqual(@as(usize, max_window_chains), r.windowChainCount());
    // Removing frees a slot, and removal keeps the order of the rest.
    try std.testing.expectEqual(WindowUse.changed, r.setWindowChain(1, null));
    try std.testing.expectEqual(@as(i64, 2), r.windowChainAt(0).?.win);
    try std.testing.expectEqual(WindowUse.changed, r.setWindowChain(17, "a"));
    try std.testing.expectEqual(@as(i64, 17), r.windowChainAt(max_window_chains - 1).?.win);
}

test "shader_registry: undefine removes that chain from every window, once" {
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    _ = try r.define("a", &.{"x"}, .on);
    _ = try r.define("b", &.{"y"}, .on);
    _ = r.setWindowChain(1, "a");
    _ = r.setWindowChain(2, "a");
    _ = r.setWindowChain(3, "b");
    const rev0 = r.revision();
    try std.testing.expect(r.undefine("a"));
    try std.testing.expectEqual(@as(usize, 1), r.windowChainCount());
    try std.testing.expectEqual(@as(i64, 3), r.windowChainAt(0).?.win);
    try std.testing.expectEqualStrings("b", r.windowChainAt(0).?.name);
    try std.testing.expect(r.windowChain(1) == null);
    try std.testing.expect(r.windowChain(2) == null);
    try std.testing.expectEqual(rev0 +% 1, r.revision());
}

test "shader_registry: resetSession and clear empty the table and count it as a change" {
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    _ = try r.define("a", &.{"x"}, .on);
    _ = r.setWindowChain(1, "a");
    const rev0 = r.revision();
    r.resetSession();
    try std.testing.expectEqual(@as(usize, 0), r.windowChainCount());
    try std.testing.expect(r.windowChain(1) == null);
    try std.testing.expect(r.revision() != rev0);
    _ = try r.define("a", &.{"x"}, .on);
    _ = r.setWindowChain(1, "a");
    const rev = r.revision();
    r.clear();
    try std.testing.expect(r.windowChain(1) == null);
    try std.testing.expectEqual(@as(usize, 0), r.windowChainCount());
    try std.testing.expect(r.revision() != rev);
}

test "shader_registry: assignments leave the active selection alone" {
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    _ = try r.define("a", &.{"void mainImage(){ float t = iCellAge; }"}, .on);
    _ = try r.define("b", &.{"y"}, .on);
    try std.testing.expect(r.setActive(.{ .named = "b" }));
    _ = r.setWindowChain(1, "a");
    _ = r.setWindowChain(2, "b");
    try std.testing.expectEqualStrings("b", r.activeNow().named);
    _ = r.setWindowChain(1, null);
    try std.testing.expectEqualStrings("b", r.activeNow().named);
}

test "shader_registry: only the first report for a generation is recorded" {
    var r = Registry.init(std.testing.allocator);
    defer r.deinit();
    _ = try r.define("a", &.{"S1"}, .on);
    try std.testing.expect(r.recordResult("a", 1, true));
    const rev = r.revision();
    try std.testing.expect(!r.recordResult("a", 1, false));
    try std.testing.expect(!r.recordResult("a", 1, true));
    const c = r.find("a").?;
    try std.testing.expectEqual(CompileState.ok, c.state);
    try std.testing.expectEqual(rev, r.revision());
    // A redefine then keeps S1 as the good sources.
    _ = try r.define("a", &.{"S2"}, .on);
    try std.testing.expectEqualStrings("S1", r.find("a").?.good_sources.?[0]);
}
