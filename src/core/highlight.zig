const std = @import("std");

pub const Attr = struct {
    fg: ?u32 = null,
    bg: ?u32 = null,
    sp: ?u32 = null, // "special" color (underline/undercurl/etc)
    reverse: bool = false,
    blend: u8 = 0,

    italic: bool = false,
    bold: bool = false,
    strikethrough: bool = false,
    underline: bool = false,
    undercurl: bool = false,
    underdouble: bool = false,
    underdotted: bool = false,
    underdashed: bool = false,
    overline: bool = false,
    has_url: bool = false,
};

pub const Styles = struct {
    italic: bool = false,
    bold: bool = false,
    strikethrough: bool = false,
    underline: bool = false,
    undercurl: bool = false,
    underdouble: bool = false,
    underdotted: bool = false,
    underdashed: bool = false,
    overline: bool = false,
};

pub const ResolvedAttr = struct {
    fg: u32,
    bg: u32,
};

pub const ResolvedAttrWithStyles = struct {
    fg: u32,
    bg: u32,
    /// The background a float layer draws: the low 24 bits are the colour
    /// before any blend, the top byte is the blend percentage (0 = opaque,
    /// and then this equals `bg`). `bg` stays the colour mixed with the
    /// default background, for a grid with nothing beneath it to show.
    bg_layer: u32,
    sp: u32,
    bold: bool,
    italic: bool,
    strikethrough: bool,
    underline: bool,
    undercurl: bool,
    underdouble: bool,
    underdotted: bool,
    underdashed: bool,
    overline: bool,
    style_flags: u8, // Pre-packed style flags for fast access
};

/// Style bit positions for the packed `style_flags` byte.
///
/// This is the wire encoding: getWithStyles packs it, flush.zig re-exports
/// these names, and the frontends decode the same bits. Definitions live here
/// because highlight.zig is the only module both the packer and flush.zig can
/// import -- flush imports highlight, not the other way round.
///
/// Overline is deliberately absent. There are nine style booleans and eight
/// bits; overline travels as its own byte in the SoA row buffer.
pub const STYLE_BOLD: u8 = 1 << 0;
pub const STYLE_ITALIC: u8 = 1 << 1;
pub const STYLE_STRIKETHROUGH: u8 = 1 << 2;
pub const STYLE_UNDERLINE: u8 = 1 << 3;
pub const STYLE_UNDERCURL: u8 = 1 << 4;
pub const STYLE_UNDERDOUBLE: u8 = 1 << 5;
pub const STYLE_UNDERDOTTED: u8 = 1 << 6;
pub const STYLE_UNDERDASHED: u8 = 1 << 7;

fn blendRgb(base: u32, top: u32, transparency: u8) u32 {
    // transparency: 0 => opaque(top), 100 => fully transparent(use base)
    std.debug.assert(transparency <= 100);
    const t: u32 = @as(u32, transparency);
    const inv: u32 = 100 - t;

    const br: u32 = (base >> 16) & 0xFF;
    const bg: u32 = (base >> 8) & 0xFF;
    const bb: u32 = base & 0xFF;

    const tr: u32 = (top >> 16) & 0xFF;
    const tg: u32 = (top >> 8) & 0xFF;
    const tb: u32 = top & 0xFF;

    const r: u32 = (br * t + tr * inv + 50) / 100;
    const g: u32 = (bg * t + tg * inv + 50) / 100;
    const b: u32 = (bb * t + tb * inv + 50) / 100;

    return (r << 16) | (g << 8) | b;
}

/// The opaque colour a `ResolvedAttrWithStyles.bg_layer` value stands for
/// where nothing can show through: its blend mixed against `default_bg`.
pub fn flatBg(default_bg: u32, layered: u32) u32 {
    const blend: u8 = @intCast(layered >> 24);
    if (blend == 0) return layered;
    return blendRgb(default_bg, layered & 0xFFFFFF, blend);
}

pub const Highlights = struct {
    alloc: std.mem.Allocator,
    map: std.AutoHashMap(u32, Attr),

    // Changes only when the bold/italic rasterization inputs for an hl_id
    // change. Atlas-capacity recovery uses this to distinguish a genuinely
    // new glyph working set from color-only highlight updates.
    glyph_style_rev: u64 = 0,

    // For "hl_group_set"
    groups: std.StringHashMap(u32),

    /// Every source group name an attribute id was composed from, from
    /// `hl_attr_define`'s `info` under ext_hlstate.
    ///
    /// `groups` cannot answer this. Neovim announces a name through
    /// `hl_group_set` only for the handful of groups the UI styles its own
    /// chrome with, and a cell's `hl_id` is an *attribute* id -- one entry of
    /// the table `hl_attr_define` builds, composed from however many groups
    /// applied to that cell. Matching a syntax group by name therefore needs
    /// the other direction: attribute id -> the names it came from.
    attr_names: std.AutoHashMap(u32, [][]u8),

    default_fg: u32 = 0x00FFFFFF,
    default_bg: u32 = 0x00000000,
    default_sp: u32 = 0x00000000,

    // Flags set by setGroup/setDefaults, consumed by rpc_session post-handleRedraw
    groups_changed: bool = false,
    /// Set with `groups_changed` when the change can reach a cell already on
    /// a grid: an `hl_group_set`, or new groups for an id that was defined
    /// before. A first definition cannot: Neovim defines an id before any
    /// grid_line uses it, so no row sent so far carries it, and the rows that
    /// will are sent dirty.
    defined_ids_regrouped: bool = false,
    /// Lowest id that got names with its first definition since this was
    /// last reset (maxInt = none). A table indexed by id that is already
    /// longer than this cannot be brought up to date by appending.
    first_named_min: u32 = std.math.maxInt(u32),
    default_colors_changed: bool = false,

    /// How many defined attributes carry a blend. Zero means no row of any
    /// grid can hold a blended background.
    blend_attr_count: u32 = 0,

    pub fn hasBlend(self: *const Highlights) bool {
        return self.blend_attr_count != 0;
    }

    /// Whether attribute `id` carries a blend.
    pub fn blends(self: *const Highlights, id: u32) bool {
        const a = self.map.get(id) orelse return false;
        return a.blend != 0;
    }

    pub fn init(alloc: std.mem.Allocator) Highlights {
        return .{
            .alloc = alloc,
            .map = std.AutoHashMap(u32, Attr).init(alloc),
            .groups = std.StringHashMap(u32).init(alloc),
            .attr_names = std.AutoHashMap(u32, [][]u8).init(alloc),
        };
    }

    pub fn deinit(self: *Highlights) void {
        // Free duplicated group-name keys.
        var it = self.groups.iterator();
        while (it.next()) |e| {
            self.alloc.free(@constCast(e.key_ptr.*));
        }
        self.groups.deinit();

        self.freeAttrNames();
        self.attr_names.deinit();

        self.map.deinit();
    }

    fn freeAttrNames(self: *Highlights) void {
        var it = self.attr_names.iterator();
        while (it.next()) |e| {
            for (e.value_ptr.*) |n| self.alloc.free(n);
            self.alloc.free(e.value_ptr.*);
        }
    }

    /// Drop all state owned by one Neovim UI attachment while retaining map
    /// capacity. The next ui_attach sends the complete highlight table again.
    pub fn reset(self: *Highlights) void {
        var it = self.groups.iterator();
        while (it.next()) |e| {
            self.alloc.free(@constCast(e.key_ptr.*));
        }
        self.groups.clearRetainingCapacity();
        self.freeAttrNames();
        self.attr_names.clearRetainingCapacity();
        self.map.clearRetainingCapacity();
        self.blend_attr_count = 0;
        self.glyph_style_rev +%= 1;
        self.default_fg = 0x00FFFFFF;
        self.default_bg = 0x00000000;
        self.default_sp = 0x00000000;
        self.groups_changed = false;
        self.defined_ids_regrouped = false;
        self.default_colors_changed = false;
    }

    pub fn setDefaults(self: *Highlights, fg: ?u32, bg: ?u32, sp: ?u32) void {
        if (fg) |v| self.default_fg = v;
        if (bg) |v| self.default_bg = v;
        if (sp) |v| self.default_sp = v;
        self.default_colors_changed = true;
    }

    pub fn setGroup(self: *Highlights, name: []const u8, hl_id: u32) !void {
        if (self.groups.getEntry(name)) |e| {
            e.value_ptr.* = hl_id;
            self.groups_changed = true;
            self.defined_ids_regrouped = true;
            return;
        }
        const k = try self.alloc.dupe(u8, name);
        errdefer self.alloc.free(k);
        try self.groups.put(k, hl_id);
        self.groups_changed = true;
        self.defined_ids_regrouped = true;
    }

    /// One hl_attr_define: the attribute plus the ext_hlstate group names it
    /// was composed from. Every allocation happens before either becomes
    /// visible, so an OOM leaves both at their prior state (absent for a new
    /// id) and the abandoned batch replays cleanly.
    ///
    /// A redefinition replaces the id's names: after `:colorscheme` or
    /// `:hi link` an id belongs only to the groups its latest definition
    /// names. Duplicates are stored once. A different name set sets
    /// `groups_changed`, which re-resolves the glow set and the shader
    /// group masks; the same set allocates nothing.
    pub fn defineWithNames(self: *Highlights, id: u32, a: Attr, names: []const []const u8) !void {
        try self.map.ensureUnusedCapacity(1);
        const old: []const []u8 = self.attr_names.get(id) orelse &.{};
        if (!sameNameSet(old, names)) {
            try self.attr_names.ensureUnusedCapacity(1);
            var unique: usize = 0;
            for (names, 0..) |name, i| {
                if (!hasName(names[0..i], name)) unique += 1;
            }
            const fresh = try self.alloc.alloc([]u8, unique);
            var n: usize = 0;
            errdefer {
                for (fresh[0..n]) |s| self.alloc.free(s);
                self.alloc.free(fresh);
            }
            for (names, 0..) |name, i| {
                if (hasName(names[0..i], name)) continue;
                fresh[n] = try self.alloc.dupe(u8, name);
                n += 1;
            }
            for (old) |s| self.alloc.free(s);
            self.alloc.free(old);
            self.attr_names.putAssumeCapacity(id, fresh);
            self.groups_changed = true;
            if (self.map.contains(id)) {
                self.defined_ids_regrouped = true;
            } else {
                self.first_named_min = @min(self.first_named_min, id);
            }
        }

        self.publish(id, a);
    }

    fn hasName(list: anytype, name: []const u8) bool {
        for (list) |s| if (std.mem.eql(u8, s, name)) return true;
        return false;
    }

    fn sameNameSet(old: []const []u8, names: []const []const u8) bool {
        for (names) |n| if (!hasName(old, n)) return false;
        for (old) |s| if (!hasName(names, s)) return false;
        return true;
    }

    /// Requires `map` to have capacity for one more entry.
    fn publish(self: *Highlights, id: u32, a: Attr) void {
        const old = self.map.get(id);
        self.map.putAssumeCapacity(id, a);
        if (old) |o| self.blend_attr_count -= @intFromBool(o.blend != 0);
        self.blend_attr_count += @intFromBool(a.blend != 0);
        if (old == null or old.?.bold != a.bold or old.?.italic != a.italic) {
            self.glyph_style_rev +%= 1;
        }
    }

    pub fn define(
        self: *Highlights,
        id: u32,
        fg: ?u32,
        bg: ?u32,
        sp: ?u32,
        reverse: bool,
        blend: u8,
        styles: Styles,
        has_url: bool,
    ) !void {
        // blendRgb reads blend as a percentage; the parser clamps it.
        std.debug.assert(blend <= 100);
        const a: Attr = .{
            .fg = fg,
            .bg = bg,
            .sp = sp,
            .reverse = reverse,
            .blend = blend,

            .italic = styles.italic,
            .bold = styles.bold,
            .strikethrough = styles.strikethrough,
            .underline = styles.underline,
            .undercurl = styles.undercurl,
            .underdouble = styles.underdouble,
            .underdotted = styles.underdotted,
            .underdashed = styles.underdashed,
            .overline = styles.overline,
            .has_url = has_url,
        };
        try self.map.ensureUnusedCapacity(1);
        self.publish(id, a);
    }

    /// Resolve a raw attribute's foreground and background.
    ///
    /// Shared by get() and getWithStyles(), which carried byte-identical
    /// copies of this. The order matters and is pinned by a test: blend mixes
    /// the background toward the default first, and only then does reverse
    /// swap the pair. Reversing first would blend the foreground instead.
    ///
    /// Blend applies only when bg was set explicitly -- blending the default
    /// against itself is a no-op that would still cost the arithmetic.
    ///
    /// `inline` because getWithStyles is per-cell on the hl-cache overflow
    /// path; the body is branch-and-shift with no allocation.
    inline fn resolveFgBg(self: *const Highlights, raw: Attr) ResolvedAttr {
        var fg: u32 = raw.fg orelse self.default_fg;
        var bg: u32 = raw.bg orelse self.default_bg;

        if (raw.blend != 0 and raw.bg != null) {
            bg = blendRgb(self.default_bg, bg, raw.blend);
        }

        if (raw.reverse) {
            const tmp = fg;
            fg = bg;
            bg = tmp;
        }

        return .{ .fg = fg, .bg = bg };
    }

    // NOTE: get() remains unchanged (returns fg/bg only) because the current
    // binary frame format only transports fg/bg. This keeps unrelated parts intact.
    pub fn get(self: *const Highlights, id: u32) ResolvedAttr {
        return self.resolveFgBg(self.map.get(id) orelse Attr{});
    }

    // Sentinel value indicating "special color not set" (0xFFFFFFFF is outside valid RGB range 0x000000-0xFFFFFF)
    pub const SP_NOT_SET: u32 = 0xFFFFFFFF;

    pub fn getWithStyles(self: *const Highlights, id: u32) ResolvedAttrWithStyles {
        const raw = self.map.get(id) orelse Attr{};
        const base = self.resolveFgBg(raw);
        const fg = base.fg;
        const bg = base.bg;
        // Use SP_NOT_SET sentinel for "not set" - decoration code will fall back to fg
        // This correctly handles the case where special is explicitly set to black (0x000000)
        const sp: u32 = raw.sp orelse SP_NOT_SET;
        // Reverse draws the raw foreground as the background, and the blend
        // belongs to the colour that moved to the foreground.
        const bg_layer: u32 = if (raw.reverse or raw.blend == 0)
            bg & 0xFFFFFF
        else
            ((raw.bg orelse self.default_bg) & 0xFFFFFF) | (@as(u32, raw.blend) << 24);

        // Pre-compute style_flags. The constants are declared above; the
        // comment here used to point at nvim_core.zig, which only aliases two
        // of them.
        var style_flags: u8 = 0;
        if (raw.bold) style_flags |= STYLE_BOLD;
        if (raw.italic) style_flags |= STYLE_ITALIC;
        if (raw.strikethrough) style_flags |= STYLE_STRIKETHROUGH;
        if (raw.underline) style_flags |= STYLE_UNDERLINE;
        if (raw.undercurl) style_flags |= STYLE_UNDERCURL;
        if (raw.underdouble) style_flags |= STYLE_UNDERDOUBLE;
        if (raw.underdotted) style_flags |= STYLE_UNDERDOTTED;
        if (raw.underdashed) style_flags |= STYLE_UNDERDASHED;

        return .{
            .fg = fg,
            .bg = bg,
            .bg_layer = bg_layer,
            .sp = sp,
            .bold = raw.bold,
            .italic = raw.italic,
            .strikethrough = raw.strikethrough,
            .underline = raw.underline,
            .undercurl = raw.undercurl,
            .underdouble = raw.underdouble,
            .underdotted = raw.underdotted,
            .underdashed = raw.underdashed,
            .overline = raw.overline,
            .style_flags = style_flags,
        };
    }

    /// Resolves a tabline chunk attr from the raw Attr, without substituting
    /// default colours: a colour the attr does not set stays unset so the
    /// frontend's own card colours apply. Unknown ids resolve to no colours
    /// and no style.
    pub fn resolveTabChunk(self: *const Highlights, id: u32) TabChunkColors {
        const raw = self.map.get(id) orelse Attr{};
        var fg_rgb: u32 = raw.fg orelse 0;
        var bg_rgb: u32 = raw.bg orelse 0;
        var flags: u32 = 0;
        if (raw.fg != null) flags |= TAB_CHUNK_HAS_FG;
        if (raw.bg != null) flags |= TAB_CHUNK_HAS_BG;
        if (raw.reverse) {
            // Swap the colours and their HAS bits together.
            std.mem.swap(u32, &fg_rgb, &bg_rgb);
            const has_fg = flags & TAB_CHUNK_HAS_FG != 0;
            const has_bg = flags & TAB_CHUNK_HAS_BG != 0;
            flags &= ~(TAB_CHUNK_HAS_FG | TAB_CHUNK_HAS_BG);
            if (has_bg) flags |= TAB_CHUNK_HAS_FG;
            if (has_fg) flags |= TAB_CHUNK_HAS_BG;
        }
        if (raw.bold) flags |= TAB_CHUNK_BOLD;
        if (raw.italic) flags |= TAB_CHUNK_ITALIC;
        if (raw.underline) flags |= TAB_CHUNK_UNDERLINE;
        if (raw.strikethrough) flags |= TAB_CHUNK_STRIKETHROUGH;
        return .{ .fg_rgb = fg_rgb, .bg_rgb = bg_rgb, .flags = flags };
    }
};

/// Per-chunk colours and style for tabline labels. Flag values cross the C ABI.
pub const TabChunkColors = struct { fg_rgb: u32, bg_rgb: u32, flags: u32 };
pub const TAB_CHUNK_HAS_FG: u32 = 1 << 0;
pub const TAB_CHUNK_HAS_BG: u32 = 1 << 1;
pub const TAB_CHUNK_BOLD: u32 = 1 << 2;
pub const TAB_CHUNK_ITALIC: u32 = 1 << 3;
pub const TAB_CHUNK_UNDERLINE: u32 = 1 << 4;
pub const TAB_CHUNK_STRIKETHROUGH: u32 = 1 << 5;

test "colour resolution blends before it reverses, and both paths agree" {
    // highlight.zig had no tests at all, and get() and getWithStyles()
    // carried byte-identical copies of this arithmetic. Pin the order and the
    // agreement before either is shared, because nothing else would catch a
    // blend applied after the swap or a divergence between the two.
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    hl.setDefaults(0x111111, 0x222222, null);

    // blend=50 mixes bg toward default_bg; reverse then swaps the result into
    // fg. Applying reverse first would blend the FOREGROUND instead, so the
    // two orders give different answers and this pins which one runs.
    try hl.define(1, 0xFF0000, 0x00FF00, null, true, 50, .{}, false);
    const blended_bg = blendRgb(0x222222, 0x00FF00, 50);

    const a = hl.get(1);
    try std.testing.expectEqual(blended_bg, a.fg);
    try std.testing.expectEqual(@as(u32, 0xFF0000), a.bg);

    // getWithStyles must resolve fg/bg identically -- that agreement is the
    // whole reason the two bodies can share one implementation.
    const b = hl.getWithStyles(1);
    try std.testing.expectEqual(a.fg, b.fg);
    try std.testing.expectEqual(a.bg, b.bg);

    // blend applies only when bg was explicitly set: a null bg keeps the
    // default untouched even with a non-zero blend.
    //
    // Note this assertion cannot distinguish the guard being present from it
    // being absent, because blending the default against itself is the
    // identity for any transparency. It pins the resulting value, not the
    // guard. The guard's own effect is pinned by the explicit-bg case above,
    // where blending moves the value away from what a missing blend would
    // leave.
    try hl.define(2, 0xFF0000, null, null, false, 50, .{}, false);
    try std.testing.expectEqual(@as(u32, 0x222222), hl.get(2).bg);
    try std.testing.expectEqual(hl.get(2).bg, hl.getWithStyles(2).bg);

    // An unknown id resolves to the defaults through both entry points.
    try std.testing.expectEqual(@as(u32, 0x111111), hl.get(999).fg);
    try std.testing.expectEqual(@as(u32, 0x222222), hl.get(999).bg);
    try std.testing.expectEqual(@as(u32, 0x111111), hl.getWithStyles(999).fg);
}

test "redefining an id with disjoint groups drops the old ones" {
    var h = Highlights.init(std.testing.allocator);
    defer h.deinit();
    try h.defineWithNames(5, .{}, &.{ "Comment", "Comment", "@comment" });
    try std.testing.expect(h.groups_changed);
    // A first definition is on no row yet.
    try std.testing.expect(!h.defined_ids_regrouped);
    try std.testing.expectEqual(@as(usize, 2), h.attr_names.get(5).?.len);
    h.groups_changed = false;
    // The same set in another order is no change.
    try h.defineWithNames(5, .{}, &.{ "@comment", "Comment" });
    try std.testing.expect(!h.groups_changed);
    try h.defineWithNames(5, .{}, &.{"@markup.quote"});
    try std.testing.expect(h.groups_changed);
    // An id that rows may already carry now belongs to other groups.
    try std.testing.expect(h.defined_ids_regrouped);
    const names = h.attr_names.get(5).?;
    try std.testing.expectEqual(@as(usize, 1), names.len);
    try std.testing.expectEqualStrings("@markup.quote", names[0]);
}

test "the packed style byte keeps its wire values" {
    // These bits cross the C ABI and are decoded by both frontends, one of
    // which (dwrite_d2d_renderer.zig) keeps its own hand-written copy of the
    // low two, held in sync by a comment. Pin the numbering as literals so
    // moving the definitions cannot renumber them silently.
    try std.testing.expectEqual(@as(u8, 0x01), STYLE_BOLD);
    try std.testing.expectEqual(@as(u8, 0x02), STYLE_ITALIC);
    try std.testing.expectEqual(@as(u8, 0x04), STYLE_STRIKETHROUGH);
    try std.testing.expectEqual(@as(u8, 0x08), STYLE_UNDERLINE);
    try std.testing.expectEqual(@as(u8, 0x10), STYLE_UNDERCURL);
    try std.testing.expectEqual(@as(u8, 0x20), STYLE_UNDERDOUBLE);
    try std.testing.expectEqual(@as(u8, 0x40), STYLE_UNDERDOTTED);
    try std.testing.expectEqual(@as(u8, 0x80), STYLE_UNDERDASHED);

    // And that getWithStyles actually packs them, rather than the constants
    // merely existing with the right values.
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try hl.define(1, null, null, null, false, 0, .{
        .bold = true,
        .strikethrough = true,
        .underdashed = true,
        .overline = true,
    }, false);
    const a = hl.getWithStyles(1);
    try std.testing.expectEqual(
        @as(u8, STYLE_BOLD | STYLE_STRIKETHROUGH | STYLE_UNDERDASHED),
        a.style_flags,
    );
    // Overline has no bit -- nine booleans, eight bits -- and travels
    // separately. Its presence must not have set one.
    try std.testing.expect(a.overline);
}

test "resolveTabChunk reports fg and bg only when the attr sets them" {
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    hl.setDefaults(0x111111, 0x222222, null);
    try hl.define(5, 0xff0000, null, null, false, 0, .{}, false);

    const c = hl.resolveTabChunk(5);
    try std.testing.expect(c.flags & TAB_CHUNK_HAS_FG != 0);
    try std.testing.expect(c.flags & TAB_CHUNK_HAS_BG == 0);
    try std.testing.expectEqual(@as(u32, 0xff0000), c.fg_rgb);
}

test "resolveTabChunk honours reverse by swapping the set colours" {
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    hl.setDefaults(0x111111, 0x222222, null);
    try hl.define(6, 0x111111, 0x222222, null, true, 0, .{}, false);
    try hl.define(7, 0xabcdef, null, null, true, 0, .{}, false);

    const c = hl.resolveTabChunk(6);
    try std.testing.expectEqual(@as(u32, 0x222222), c.fg_rgb);
    try std.testing.expectEqual(@as(u32, 0x111111), c.bg_rgb);
    try std.testing.expect(c.flags & TAB_CHUNK_HAS_FG != 0);
    try std.testing.expect(c.flags & TAB_CHUNK_HAS_BG != 0);

    // Only fg set: reverse moves it to bg and the HAS bits move with it.
    const d = hl.resolveTabChunk(7);
    try std.testing.expect(d.flags & TAB_CHUNK_HAS_FG == 0);
    try std.testing.expect(d.flags & TAB_CHUNK_HAS_BG != 0);
    try std.testing.expectEqual(@as(u32, 0xabcdef), d.bg_rgb);
}

test "resolveTabChunk of an unknown or zero id has no colours and no style" {
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    hl.setDefaults(0x111111, 0x222222, null);

    try std.testing.expectEqual(@as(u32, 0), hl.resolveTabChunk(0).flags);
    try std.testing.expectEqual(@as(u32, 0), hl.resolveTabChunk(999).flags);
}

test "resolveTabChunk carries bold italic underline strikethrough" {
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try hl.define(8, null, null, null, false, 0, .{ .bold = true, .italic = true, .underline = true, .strikethrough = true }, false);
    try hl.define(9, null, null, null, false, 0, .{ .italic = true }, false);

    const all = TAB_CHUNK_BOLD | TAB_CHUNK_ITALIC | TAB_CHUNK_UNDERLINE | TAB_CHUNK_STRIKETHROUGH;
    try std.testing.expectEqual(all, hl.resolveTabChunk(8).flags);
    try std.testing.expectEqual(TAB_CHUNK_ITALIC, hl.resolveTabChunk(9).flags);
}

test "bg_layer carries the raw background and the blend; bg keeps the pre-blend" {
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    hl.setDefaults(0xFFFFFF, 0x222222, null);
    try hl.define(1, 0xAAAAAA, 0x00FF00, null, false, 50, .{}, false);
    try hl.define(2, null, null, null, false, 30, .{}, false);
    try hl.define(3, 0x123456, 0x00FF00, null, true, 50, .{}, false);
    try hl.define(4, null, 0x00FF00, null, false, 0, .{}, false);

    const a1 = hl.getWithStyles(1);
    try std.testing.expectEqual(blendRgb(0x222222, 0x00FF00, 50), a1.bg);
    try std.testing.expectEqual(@as(u32, 0x00FF00 | (50 << 24)), a1.bg_layer);
    try std.testing.expectEqual(a1.bg, flatBg(0x222222, a1.bg_layer));

    // No explicit bg: the layer value still carries the blend.
    const a2 = hl.getWithStyles(2);
    try std.testing.expectEqual(@as(u32, 0x222222), a2.bg);
    try std.testing.expectEqual(@as(u32, 0x222222 | (30 << 24)), a2.bg_layer);
    try std.testing.expectEqual(a2.bg, flatBg(0x222222, a2.bg_layer));

    // Reverse: the drawn background is the raw fg, opaque.
    const a3 = hl.getWithStyles(3);
    try std.testing.expectEqual(@as(u32, 0x123456), a3.bg);
    try std.testing.expectEqual(a3.bg, a3.bg_layer);

    const a4 = hl.getWithStyles(4);
    try std.testing.expectEqual(a4.bg, a4.bg_layer);

    try std.testing.expect(hl.hasBlend());
}

test "hasBlend follows redefinition and reset" {
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try std.testing.expect(!hl.hasBlend());
    try hl.define(1, null, 0x00FF00, null, false, 50, .{}, false);
    try std.testing.expect(hl.hasBlend());
    try hl.define(1, null, 0x00FF00, null, false, 0, .{}, false);
    try std.testing.expect(!hl.hasBlend());
    try hl.define(2, null, null, null, false, 10, .{}, false);
    hl.reset();
    try std.testing.expect(!hl.hasBlend());
}
