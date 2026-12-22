const std = @import("std");
const mp = @import("msgpack.zig");
const grid_mod = @import("grid.zig");
const Grid = grid_mod.Grid;
const ModeInfo = grid_mod.ModeInfo;
const CmdlineChunk = grid_mod.CmdlineChunk;
const PopupmenuItem = grid_mod.PopupmenuItem;
const MsgChunk = grid_mod.MsgChunk;
const TabEntry = grid_mod.TabEntry;
const BufferEntry = grid_mod.BufferEntry;
const hlmod = @import("highlight.zig");
const Highlights = hlmod.Highlights;
const Logger = @import("log.zig").Logger;
const clock = @import("clock.zig");

/// All redraw events handled by `handleRedraw`. Most events are order-independent,
/// but the following ordering MUST be preserved:
///   - mode_info_set MUST come before grid_line in the same batch
///     (Neovim may omit mode_change; mode_info_set updates the mode table)
///   - hl_attr_define MUST come before grid_line (grid_line references highlight IDs)
///
/// `std.meta.stringToEnum` is used for perfect-hash-style dispatch.
/// Unknown event names (e.g., future Neovim additions) return null and are skipped.
pub const RedrawEvent = enum {
    grid_resize,
    grid_clear,
    grid_cursor_goto,
    grid_destroy,
    win_split,
    win_resize,
    win_move,
    win_exchange,
    win_rotate,
    win_resize_equal,
    win_pos,
    win_hide,
    win_close,
    win_viewport,
    win_viewport_margins,
    win_float_pos,
    win_external_pos,
    msg_set_pos,
    grid_scroll,
    hl_attr_define,
    hl_group_set,
    default_colors_set,
    option_set,
    mode_info_set,
    mode_change,
    busy_start,
    busy_stop,
    grid_line,
    cmdline_show,
    cmdline_hide,
    cmdline_pos,
    cmdline_special_char,
    cmdline_block_show,
    cmdline_block_append,
    cmdline_block_hide,
    popupmenu_show,
    popupmenu_hide,
    popupmenu_select,
    tabline_update,
    msg_show,
    msg_clear,
    msg_showmode,
    msg_showcmd,
    msg_ruler,
    msg_history_show,
    msg_history_clear,
    set_title,
    restart,
    connect,
    error_exit,
    flush,
};

/// Parse Neovim ext type handle (tab, buffer, window handles).
/// Neovim sends handles as ext types with data containing big-endian integer.
/// Parse a Neovim handle (window/tab/buffer ID) from MessagePack EXT.
/// Returns 0 if EXT is empty, malformed, or decode fails.
/// NOTE: Handle 0 is invalid in Neovim's RPC protocol. Caller must treat 0 as:
/// - "parse error" in guard conditions (e.g., grid creation fallback to main window)
/// - "unknown handle" in UI state update (e.g., skip if handle unrecognized)
/// Returning 0 on all error paths ensures caller has a safe default; do not silently
/// accept 0 as a valid grid ID without explicit handle validation.
fn parseExtHandle(ext: mp.Ext) i64 {
    // Neovim encodes window/tab/buffer handles as MessagePack EXT with the
    // payload itself a nested MessagePack integer (e.g. handle 128 is the
    // 2-byte payload \xcc\x80: uint8 tag + value 128) — NOT a raw
    // big-endian integer.
    // This path is normally unreachable in practice: mp.decode's own `ext`
    // branch already pre-unwraps well-formed integer payloads into `.int`
    // before this function ever sees a `.ext` Value, so this only runs on
    // malformed/edge-case payloads mp.decode itself failed to unwrap.
    if (ext.data.len == 0) return 0; // Empty EXT → invalid handle
    var sr = mp.SliceReader{ .data = ext.data };
    const ib0 = sr.readByte() catch return 0; // Read error → invalid handle
    const v = mp.decodeInt(&sr, ib0) catch return 0; // Decode error → invalid handle
    return v;
}

/// Extract all codepoints from a UTF-8 cell string into a stack buffer.
/// Returns the number of codepoints written (including the first).
/// If the string exceeds the lossless inline cell representation, fail before
/// mutating the grid instead of silently publishing a truncated cluster.
/// Extract codepoints: caller-side check — buf must be [16]u32
fn extractAllCodepoints(utf8: []const u8, buf: *[16]u32) !u32 {
    if (utf8.len == 0) {
        buf[0] = 0;
        return 1;
    }

    // Cell text arrives as unvalidated wire bytes, so the sequence length is
    // probed before the cursor advances: Utf8Iterator.nextCodepointSlice traps
    // on an invalid start byte and slices out of bounds on a truncated tail.
    var i: usize = 0;
    var count: u32 = 0;

    while (count < buf.len and i < utf8.len) {
        const cp_len = std.unicode.utf8ByteSequenceLength(utf8[i]) catch {
            buf[count] = 0xFFFD;
            count += 1;
            i += 1;
            continue;
        };
        if (i + cp_len > utf8.len) {
            buf[count] = 0xFFFD;
            count += 1;
            i = utf8.len;
            continue;
        }
        const cp = std.unicode.utf8Decode(utf8[i .. i + cp_len]) catch {
            buf[count] = 0xFFFD;
            count += 1;
            i += cp_len;
            continue;
        };
        buf[count] = @as(u32, cp);
        count += 1;
        i += cp_len;
    }

    if (count == buf.len and i < utf8.len) {
        return error.CellClusterTooLong;
    }

    // The empty-input case returned at the top, so the loop above ran at
    // least once and every one of its paths increments count. Asserted rather
    // than branched: callers read buf[0..count], and this is what says buf[0]
    // is initialized.
    std.debug.assert(count > 0);
    return count;
}

const ExtractedCellCodepoints = struct {
    count: u32,
    replaced_oversized: bool,
};

/// Preserve redraw-stream alignment when a malformed cell exceeds the inline
/// cluster representation. The low-level extractor remains lossless-or-error;
/// the wire handler substitutes one visible replacement glyph instead of
/// truncating the cluster or aborting the rest of the redraw batch (including
/// its flush event).
/// Tier A2: caller-side buf pointer validation
fn extractCellCodepoints(utf8: []const u8, buf: *[16]u32) ExtractedCellCodepoints {
    const count = extractAllCodepoints(utf8, buf) catch {
        buf[0] = 0xFFFD;
        return .{ .count = 1, .replaced_oversized = true };
    };
    return .{ .count = count, .replaced_oversized = false };
}

/// Map lookup: return i64 value iff key exists and value is int.
/// Precondition: m is valid Pair array, key is UTF-8 string.
/// Postcondition: returns i64 iff key matches and value is int, else null.
fn mapGetInt(m: []mp.Pair, key: []const u8) ?i64 {
    for (m) |p| {
        if (p.key == .str and std.mem.eql(u8, p.key.str, key) and p.val == .int) {
            return p.val.int;
        }
    }
    return null;
}

/// Map lookup: return string value iff key exists and value is string.
/// Precondition: m is valid Pair array, key is UTF-8 string.
/// Postcondition: returns string iff key matches and value is string, else null.
fn mapGetStr(m: []mp.Pair, key: []const u8) ?[]const u8 {
    for (m) |p| {
        if (p.key == .str and std.mem.eql(u8, p.key.str, key) and p.val == .str) {
            return p.val.str;
        }
    }
    return null;
}

/// Upper bound on the mode_info_set table, well above Neovim's 18 modes so a
/// later Neovim's extra modes still fit. A mode_change past it keeps the
/// current style, as for any index the table lacks.
const max_mode_infos = 256;

/// Decode one mode_info map. Absent or ill-typed keys keep the ModeInfo
/// default. A cell_percentage of 0 is what Neovim sends for a block entry
/// (cursor_shape.c never sets it), so it, and anything outside (0,100], means
/// a full cell.
fn decodeModeInfo(m: []mp.Pair) ModeInfo {
    var mi: ModeInfo = .{};
    if (mapGetStr(m, "cursor_shape")) |s| {
        if (std.mem.eql(u8, s, "block")) mi.shape = .block else if (std.mem.eql(u8, s, "vertical")) mi.shape = .vertical else if (std.mem.eql(u8, s, "horizontal")) mi.shape = .horizontal;
    }
    if (mapGetInt(m, "cell_percentage")) |p| {
        if (p > 0 and p <= 100) mi.cell_percentage = @intCast(p);
    }
    if (mapGetInt(m, "attr_id")) |a| mi.attr_id = checkedU32(a) orelse 0;
    if (mapGetInt(m, "blinkwait")) |v| mi.blink_wait_ms = checkedU32(v) orelse 0;
    if (mapGetInt(m, "blinkon")) |v| mi.blink_on_ms = checkedU32(v) orelse 0;
    if (mapGetInt(m, "blinkoff")) |v| mi.blink_off_ms = checkedU32(v) orelse 0;
    return mi;
}

/// Apply mode_infos[idx] to the grid's live cursor style fields.
/// Postcondition: with cursor_style_enabled false, the UI default style is
/// applied whatever idx is; otherwise an idx inside the table applies that
/// entry, and one past it leaves every field untouched.
///
/// Both mode_info_set and mode_change need this. The live fields are a
/// snapshot of a table entry, so a table rebuilt by `:set guicursor` must be
/// re-applied to the CURRENT mode right away: Neovim does not re-send
/// mode_change after mode_info_set, so resolving the style only on
/// mode_change leaves the previous shape on screen until the user happens to
/// switch modes.
///
/// With cursor_style_enabled false (`:set guicursor=`) the UI picks the style:
/// the default block with no blink, not whatever the last mode left.
/// Tier A2: grid pointer + idx bounds validation
fn applyModeInfo(grid: *Grid, idx: usize) void {
    const mi: ModeInfo = if (!grid.cursor_style_enabled)
        .{}
    else if (idx < grid.mode_infos.items.len)
        grid.mode_infos.items[idx]
    else
        return;
    grid.cursor_shape = mi.shape;
    grid.cursor_cell_percentage = mi.cell_percentage;
    grid.cursor_attr_id = mi.attr_id;
    grid.cursor_blink_wait_ms = mi.blink_wait_ms;
    grid.cursor_blink_on_ms = mi.blink_on_ms;
    grid.cursor_blink_off_ms = mi.blink_off_ms;
}

/// Modes whose exit may leave a stale showmode, by the first byte of the
/// mode_change name ("insert", "replace", "terminal").
/// Precondition: first is a single u8 byte (invariant: always true).
/// Postcondition: returns true iff mode name starts with 'i', 'r', or 't'.
fn showmodeModeKeepsStatus(first: u8) bool {
    return first == 'i' or first == 'r' or first == 't';
}

/// Map lookup: return bool value iff key exists and value is bool.
/// Precondition: m is valid Pair array, key is UTF-8 string.
/// Postcondition: returns bool iff key matches and value is bool, else null.
fn mapGetBool(m: []mp.Pair, key: []const u8) ?bool {
    for (m) |p| {
        if (p.key == .str and std.mem.eql(u8, p.key.str, key) and p.val == .bool) {
            return p.val.bool;
        }
    }
    return null;
}

/// Convert signed 64-bit msgpack integer to u32, rejecting out-of-range values.
/// Precondition: v is signed 64-bit msgpack integer (unbounded).
/// Postcondition: returns @intCast(v) iff 0 ≤ v ≤ maxInt(u32), else null.
/// Note: Zig @intCast panics on out-of-range in Debug/ReleaseSafe, UB in ReleaseFast.
/// Callers treat null as "skip event/tuple" (e.g., grid_resize, grid_cursor_goto).
fn checkedU32(v: i64) ?u32 {
    if (v < 0 or v > std.math.maxInt(u32)) return null;
    return @as(u32, @intCast(v));
}

/// Pass a checked* result through, logging the drop when it is null: a value
/// Neovim sent outside the range the grid can address is the server's fault
/// and must leave a trace, like the other rejected tuples do.
fn loggedRange(log: *Logger, comptime event: []const u8, raw: i64, checked: anytype) @TypeOf(checked) {
    if (checked == null and log.cb != null) log.write("[redraw] " ++ event ++ " tuple dropped: {d} out of range\n", .{raw});
    return checked;
}

/// Decode a msgpack `[attr_id, text]` content array, appending one chunk per
/// well-formed element.
///
/// `require_two` picks the guard dialect and must keep each call site's
/// current value. True for the three cmdline events and for
/// `msg_history_show`, which drop a chunk with fewer than two elements; false
/// for the live message events (`msg_show` and the showmode/showcmd/ruler
/// arm), which append it with the missing fields defaulted. The split is not
/// cmdline-versus-msg — `msg_history_show` is on the dropping side. That
/// difference is observable, not cosmetic: `Grid.setMsgShow` discards a
/// message whose content array is empty, so dropping a malformed chunk rather
/// than defaulting it decides whether a malformed `msg_show` becomes a
/// visible message at all.
///
/// `hl_id` comes from `chunk[0]`, the attr_id — the same namespace
/// `hl_attr_define` populates, which is what the highlight table is keyed by.
/// `chunk[2]`, the raw syntax hl_id, is deliberately not read.
///
/// `text` is borrowed from `arena`. The grid dupes it into its own allocator
/// when it stores it; duping here would put an allocation on a redraw path.
/// Tier A2: grid pointer validation for chunk append
fn appendContentChunks(
    comptime T: type,
    arena: std.mem.Allocator,
    list: *std.ArrayListUnmanaged(T),
    values: []const mp.Value,
    comptime require_two: bool,
) !void {
    for (values) |chunk_v| {
        if (chunk_v != .arr) continue;
        const chunk = chunk_v.arr;
        if (require_two and chunk.len < 2) continue;
        const hl_id: u32 = if (chunk.len > 0 and chunk[0] == .int) (checkedU32(chunk[0].int) orelse 0) else 0;
        const text: []const u8 = if (chunk.len > 1 and chunk[1] == .str) chunk[1].str else "";
        try list.append(arena, T{ .hl_id = hl_id, .text = text });
    }
}

/// Neovim allocates grid handles from a positive signed-int domain. Metal's
/// vertex input and scroll-offset ABI consume the low signed 32 bits, so reject
/// values outside that producer domain before they can enter shared grid state.
/// Precondition: v is a signed 64-bit integer (always true per Neovim RPC).
/// Postcondition: returns v iff 0 < v <= i32.max, else null (producer domain enforcement).
fn checkedGridId(v: i64) ?i64 {
    if (v <= 0 or v > std.math.maxInt(i32)) return null;
    return v;
}

/// Convert a signed 64-bit msgpack integer to i32, rejecting values outside
/// the i32 range. Exposed as `pub` because `rpc_session.zig`'s
/// `handleWinMoveCursor` — a directly reachable RPC *request* handler, not
/// just a redraw event — needs the identical guard.
/// Precondition: v is a signed 64-bit integer (always true per Neovim RPC).
/// Postcondition: returns v as i32 iff i32.min <= v <= i32.max, else null.
pub fn checkedI32(v: i64) ?i32 {
    if (v < std.math.minInt(i32) or v > std.math.maxInt(i32)) return null;
    return @as(i32, @intCast(v));
}

/// An optional integer event argument: `default` unless it is an int in range.
/// Extract u32 from msgpack value, coercing via checkedU32 with fallback.
/// Precondition: v is any msgpack value; default is u32 fallback on type mismatch or range error.
/// Postcondition: returns checkedU32(v.int) iff v is .int and in u32 range, else default.
fn argU32(v: mp.Value, default: u32) u32 {
    return if (v == .int) (checkedU32(v.int) orelse default) else default;
}

/// Extract i32 from msgpack value, coercing via checkedI32 with fallback.
/// Precondition: v is any msgpack value; default is i32 fallback on type mismatch or range error.
/// Postcondition: returns checkedI32(v.int) iff v is .int and in i32 range, else default.
fn argI32(v: mp.Value, default: i32) i32 {
    return if (v == .int) (checkedI32(v.int) orelse default) else default;
}

/// Extract cmdline nesting level: 1 unless an int of at least 1.
/// Precondition: v is any msgpack value.
/// Postcondition: returns checkedU32(v.int) iff v is .int ≥ 1 and fits u32, else 1 (default level).
fn cmdlineLevel(v: mp.Value) u32 {
    return if (v == .int and v.int >= 1) (checkedU32(v.int) orelse 1) else 1;
}

/// Truncate one finite Msgpack float to i64 without letting @intFromFloat
/// assert on NaN, infinity, or a value outside the integer domain.
/// Precondition: v is a MessagePack float value (range unbounded per spec).
/// Postcondition: returns @intFromFloat(v) iff finite and in i64 range, else null.
fn checkedFloatToI64(v: f64) ?i64 {
    if (!std.math.isFinite(v)) return null;
    const min_i64_f: f64 = @floatFromInt(std.math.minInt(i64));
    const max_i64_exclusive_f: f64 = 0x1p63;
    if (v < min_i64_f or v >= max_i64_exclusive_f) return null;
    return @intFromFloat(v);
}

/// Grid positions cross i32 frontend ABI fields. Reject, rather than wrap or
/// clamp, an event which cannot be represented consistently by every consumer.
/// Precondition: v is a signed 64-bit integer representing a grid position.
/// Postcondition: returns v as u32 iff 0 <= v <= i32.max, else null (ABI safety).
fn checkedGridCoord(v: i64) ?u32 {
    if (v < 0 or v > std.math.maxInt(i32)) return null;
    return @intCast(v);
}

/// msg_show's id is an Integer or, for nvim_echo({id = "..."}), a String
/// (api-ui-events: "It can either be an integer or string"). The message
/// model and the frontend ABI carry an i64, so a String maps to a stable
/// negative i64: Neovim's own Integer ids are positive (message.c
/// msg_id_next starts at 1), and -1 belongs to kind "empty". 0 means no id.
fn msgIdFromValue(v: mp.Value) i64 {
    return switch (v) {
        .int => |i| i,
        .str => |s| blk: {
            const h: u64 = std.hash.Wyhash.hash(0, s) | (1 << 63);
            const id: i64 = @bitCast(h);
            break :blk if (id == -1) -2 else id;
        },
        else => 0,
    };
}

test "a String msg_show id maps to a stable negative id distinct from Neovim's" {
    const a = msgIdFromValue(.{ .str = "my-progress" });
    try std.testing.expect(a < -1);
    try std.testing.expectEqual(a, msgIdFromValue(.{ .str = "my-progress" }));
    try std.testing.expect(a != msgIdFromValue(.{ .str = "other" }));
    try std.testing.expectEqual(@as(i64, 7), msgIdFromValue(.{ .int = 7 }));
    try std.testing.expectEqual(@as(i64, 0), msgIdFromValue(.nil));
}

test "a disabled cursor style returns the cursor to the UI default" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();

    grid.cursor_style_enabled = true;
    try grid.mode_infos.append(grid.alloc, .{
        .shape = .vertical,
        .cell_percentage = 25,
        .attr_id = 7,
        .blink_wait_ms = 500,
        .blink_on_ms = 500,
        .blink_off_ms = 500,
    });
    applyModeInfo(&grid, 0);
    try std.testing.expectEqual(grid_mod.CursorShape.vertical, grid.cursor_shape);

    // `:set guicursor=`
    grid.cursor_style_enabled = false;
    applyModeInfo(&grid, 0);
    try std.testing.expectEqual(grid_mod.CursorShape.block, grid.cursor_shape);
    try std.testing.expectEqual(@as(u8, 100), grid.cursor_cell_percentage);
    try std.testing.expectEqual(@as(u32, 0), grid.cursor_attr_id);
    try std.testing.expectEqual(@as(u32, 0), grid.cursor_blink_on_ms);
}

test "checked float and grid coordinates reject hostile numeric bounds" {
    try std.testing.expectEqual(@as(?i64, -3), checkedFloatToI64(-3.75));
    try std.testing.expectEqual(@as(?i64, null), checkedFloatToI64(std.math.nan(f64)));
    try std.testing.expectEqual(@as(?i64, null), checkedFloatToI64(std.math.inf(f64)));
    try std.testing.expectEqual(@as(?i64, null), checkedFloatToI64(0x1p63));
    try std.testing.expectEqual(@as(?u32, null), checkedGridCoord(std.math.maxInt(i64)));
    try std.testing.expectEqual(@as(?i64, 1), checkedGridId(1));
    try std.testing.expectEqual(@as(?i64, std.math.maxInt(i32)), checkedGridId(std.math.maxInt(i32)));
    try std.testing.expectEqual(@as(?i64, null), checkedGridId(0));
    try std.testing.expectEqual(@as(?i64, null), checkedGridId(@as(i64, std.math.maxInt(i32)) + 1));
}

fn toRgbOpt(v: ?i64) ?u32 {
    if (v == null) return null;
    return checkedU32(v.?);
}

fn tupleIter(a: []mp.Value) []mp.Value {
    if (a.len <= 1) return &[_]mp.Value{};
    return a[1..];
}

const GuiFontList = struct {
    items: [][]const u8,
};

fn isSpaceAfterComma(c: u8) bool {
    return c == ' ' or c == '\t';
}

fn isWinGuiFontSpec(s: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, s, ':') orelse return false;
    const opts = s[colon + 1 ..];

    var i: usize = 0;
    var saw_any = false;

    while (i < opts.len) {
        var j = i;
        while (j < opts.len and opts[j] != ':') : (j += 1) {}
        const tok = opts[i..j];
        if (tok.len != 0) {
            saw_any = true;
            const c0 = tok[0];
            if (c0 == 'h' or c0 == 'w' or c0 == 'c') return true;
            if (tok.len == 1 and (c0 == 'b' or c0 == 'i' or c0 == 'u' or c0 == 's')) return true;
        }
        i = if (j < opts.len) j + 1 else j;
    }

    return saw_any;
}

fn dupeAndMaybeUnderscoreToSpace(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (!isWinGuiFontSpec(raw)) return try arena.dupe(u8, raw);

    const colon = std.mem.indexOfScalar(u8, raw, ':') orelse return try arena.dupe(u8, raw);
    const base = raw[0..colon];
    const rest = raw[colon..];

    if (std.mem.indexOfScalar(u8, base, '_') == null) return try arena.dupe(u8, raw);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(arena);

    try out.appendSlice(arena, base);
    for (out.items[0..base.len]) |*ch| {
        if (ch.* == '_') ch.* = ' ';
    }
    try out.appendSlice(arena, rest);

    return try arena.dupe(u8, out.items);
}

/// Parse Vim/Neovim 'guifont' list (comma-separated, with escaping).
fn parseGuiFontList(arena: std.mem.Allocator, s: []const u8) !GuiFontList {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    var cur: std.ArrayListUnmanaged(u8) = .empty;

    var skip_ws = false;
    var bs_count: usize = 0;

    const flushCandidate = struct {
        fn f(arena2: std.mem.Allocator, out2: *std.ArrayListUnmanaged([]const u8), cur2: *std.ArrayListUnmanaged(u8)) !void {
            if (cur2.items.len == 0) return;

            const norm = try dupeAndMaybeUnderscoreToSpace(arena2, cur2.items);
            try out2.append(arena2, norm);

            cur2.items.len = 0;
        }
    }.f;

    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const ch = s[i];

        if (skip_ws and bs_count == 0 and isSpaceAfterComma(ch)) {
            continue;
        }
        skip_ws = false;

        if (ch == '\\') {
            bs_count += 1;
            continue;
        }

        if (bs_count != 0) {
            const pairs = bs_count / 2;
            var p: usize = 0;
            while (p < pairs) : (p += 1) try cur.append(arena, '\\');

            const odd = (bs_count % 2) == 1;
            bs_count = 0;

            if (odd) {
                if (ch == ',' or ch == ' ' or ch == '\\') {
                    try cur.append(arena, ch);
                    continue;
                } else {
                    try cur.append(arena, '\\');
                }
            }
        }

        if (ch == ',') {
            try flushCandidate(arena, &out, &cur);
            skip_ws = true;
            continue;
        }

        try cur.append(arena, ch);
    }

    if (bs_count != 0) {
        var p: usize = 0;
        while (p < bs_count) : (p += 1) try cur.append(arena, '\\');
    }

    try flushCandidate(arena, &out, &cur);

    return .{ .items = out.items };
}

// ---- guifont "candidate" parse (Zig-side: name + pointSize + features) ----

pub const FontFeature = struct {
    tag: [4]u8,
    value: i32,
};

const MAX_FONT_FEATURES = 32;

pub const GuiFontResolved = struct {
    name: []const u8,
    point_size: f64,
    features: []const FontFeature,
};

/// Try to parse a colon-separated token as an OpenType feature.
/// Accepted formats: "+liga", "-dlig", "ss01=2", "zero" (4-char tag = enable).
pub fn parseFontFeatureToken(tok: []const u8) ?FontFeature {
    if (tok.len == 0) return null;

    var tag_str: []const u8 = undefined;
    var value: i32 = 1;

    if (tok[0] == '+' or tok[0] == '-') {
        tag_str = tok[1..];
        value = if (tok[0] == '+') 1 else 0;
    } else if (std.mem.indexOfScalar(u8, tok, '=')) |eq| {
        tag_str = tok[0..eq];
        value = std.fmt.parseInt(i32, tok[eq + 1 ..], 10) catch return null;
    } else {
        // Bare 4-char tag → enable
        tag_str = tok;
    }

    if (tag_str.len != 4) return null;
    // Reject tags that look like size options (e.g. bare "h140" or "p120")
    if (tag_str[0] == 'h' or tag_str[0] == 'p') {
        if (std.fmt.parseFloat(f64, tag_str[1..])) |_| return null else |_| {}
    }

    return FontFeature{
        .tag = .{ tag_str[0], tag_str[1], tag_str[2], tag_str[3] },
        .value = value,
    };
}

/// Parse a comma-separated OpenType feature list ("+liga,-calt,ss01=2,zero")
/// into `out`; tokens that are not a feature are skipped, whitespace around a
/// token is ignored. Returns how many were written (at most `out.len`). The
/// one reading of a candidate line's feature field for every frontend.
pub fn parseFontFeatureList(list: []const u8, out: []FontFeature) usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |raw| {
        if (n == out.len) break;
        const tok = std.mem.trim(u8, raw, " \t");
        if (parseFontFeatureToken(tok)) |f| {
            out[n] = f;
            n += 1;
        }
    }
    return n;
}

/// The newline-separated "<name>\t<size>[...]" list on_guifont receives, for
/// a raw 'guifont' value. Shared by the global option and zonvie_guifont.
pub fn resolveGuiFontList(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const list = try parseGuiFontList(arena, raw);
    var combined: std.ArrayListUnmanaged(u8) = .empty;
    for (list.items, 0..) |cand, idx| {
        const resolved = try parseGuiFontCandidate(arena, cand);
        const msg = try formatResolvedGuiFont(arena, resolved);
        if (idx > 0) try combined.append(arena, '\n');
        try combined.appendSlice(arena, msg);
    }
    return combined.items;
}

/// The size of a guifont entry that names none (no `:hN`), as Neovim's own
/// default guifont does. [font] size defaults to the same (config.zig), so a
/// start with no font configured loads the font that default then asks for.
pub const guifont_default_pt: f64 = 14.0;

pub fn parseGuiFontCandidate(arena: std.mem.Allocator, cand: []const u8) !GuiFontResolved {
    // Format: "Name:h14:+ss01:-liga:cv02=3" etc.
    // We keep name as-is (already unescaped by parseGuiFontList).
    var name_part: []const u8 = cand;
    var point: f64 = guifont_default_pt;
    var features: std.ArrayListUnmanaged(FontFeature) = .empty;

    if (std.mem.indexOfScalar(u8, cand, ':')) |colon| {
        name_part = cand[0..colon];
        const opts = cand[colon + 1 ..];

        var i: usize = 0;
        while (i < opts.len) {
            var j = i;
            while (j < opts.len and opts[j] != ':') : (j += 1) {}
            const tok = opts[i..j];

            if (tok.len >= 2) {
                const c0 = tok[0];
                if (c0 == 'h' or c0 == 'p') {
                    if (std.fmt.parseFloat(f64, tok[1..])) |v| {
                        point = v;
                        i = if (j < opts.len) j + 1 else j;
                        continue;
                    } else |_| {}
                }
            }

            // Try as OpenType feature
            if (parseFontFeatureToken(tok)) |feat| {
                if (features.items.len < MAX_FONT_FEATURES) {
                    try features.append(arena, feat);
                }
            }

            i = if (j < opts.len) j + 1 else j;
        }
    }

    // Trim whitespace around name.
    // If name is empty, return empty string - frontend will use config/OS default.
    const trimmed = std.mem.trim(u8, name_part, " \t\r\n");

    return .{
        .name = try arena.dupe(u8, trimmed),
        .point_size = point,
        .features = features.items,
    };
}

pub fn formatResolvedGuiFont(arena: std.mem.Allocator, r: GuiFontResolved) ![]const u8 {
    // "<name>\t<size>" or "<name>\t<size>\t<features>"
    if (r.features.len == 0) {
        return try std.fmt.allocPrint(arena, "{s}\t{d}", .{ r.name, r.point_size });
    }

    // Build features string: "+liga,-dlig,ss01=2"
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    const prefix = try std.fmt.allocPrint(arena, "{s}\t{d}\t", .{ r.name, r.point_size });
    try buf.appendSlice(arena, prefix);

    for (r.features, 0..) |f, idx| {
        if (idx > 0) try buf.append(arena, ',');
        if (f.value == 1) {
            try buf.append(arena, '+');
            try buf.appendSlice(arena, &f.tag);
        } else if (f.value == 0) {
            try buf.append(arena, '-');
            try buf.appendSlice(arena, &f.tag);
        } else {
            try buf.appendSlice(arena, &f.tag);
            try buf.append(arena, '=');
            const val_str = try std.fmt.allocPrint(arena, "{d}", .{f.value});
            try buf.appendSlice(arena, val_str);
        }
    }

    return buf.items;
}

fn logValue(log: *Logger, v: mp.Value, indent: usize, depth: u32) void {
    const max_depth: u32 = 4;
    const max_items: usize = 8;
    const max_str: usize = 160;

    const pad = "                                ";
    const pad_len = if (indent > pad.len) pad.len else indent;
    const p = pad[0..pad_len];

    if (depth >= max_depth) {
        log.write("{s}<depth limit>\n", .{p});
        return;
    }

    switch (v) {
        .nil => log.write("{s}nil\n", .{p}),
        .bool => |b| log.write("{s}bool:{any}\n", .{ p, b }),
        .int => |i| log.write("{s}int:{d}\n", .{ p, i }),
        .float => |f| log.write("{s}float:{d}\n", .{ p, f }),
        .str => |s| {
            const n = if (s.len > max_str) max_str else s.len;
            log.write("{s}str:\"{s}\"{s}\n", .{ p, s[0..n], if (s.len > max_str) "..." else "" });
        },
        .arr => |a| {
            log.write("{s}arr(len={d})\n", .{ p, a.len });
            const n = if (a.len > max_items) max_items else a.len;
            var i: usize = 0;
            while (i < n) : (i += 1) {
                log.write("{s}  [{d}]\n", .{ p, i });
                logValue(log, a[i], indent + 4, depth + 1);
            }
            if (a.len > n) {
                log.write("{s}  ... ({d} more)\n", .{ p, a.len - n });
            }
        },
        .map => |m| {
            log.write("{s}map(len={d})\n", .{ p, m.len });
            const n = if (m.len > max_items) max_items else m.len;
            var i: usize = 0;
            while (i < n) : (i += 1) {
                log.write("{s}  key[{d}]\n", .{ p, i });
                logValue(log, m[i].key, indent + 4, depth + 1);
                log.write("{s}  val[{d}]\n", .{ p, i });
                logValue(log, m[i].val, indent + 4, depth + 1);
            }
            if (m.len > n) {
                log.write("{s}  ... ({d} more)\n", .{ p, m.len - n });
            }
        },
        .ext => |e| {
            log.write("{s}ext:type={d} len={d}\n", .{ p, e.type_code, e.data.len });
        },
    }
}

/// Bound one grid_line cell tuple to the destination row. This is applied
/// even when `repeat` was omitted or malformed (defaulting to one), so a
/// hostile starting column can neither wrap u32 nor turn no-op writes beyond
/// the grid into unbounded work.
fn clampGridLineRepeat(col: u32, cols: u32, repeat: u32) u32 {
    if (col >= cols) return 0;
    return @min(repeat, cols - col);
}

/// Narrow Neovim's 'linespace' to the width the callback carries. Negative
/// values are legal and must survive: Neovim documents them for fonts that
/// leave too much room between lines (options.txt 'linespace'). The frontends
/// floor the row height that results, so nothing downstream needs a zero here.
fn linespacePxFromWire(v: i64) i32 {
    return @intCast(std.math.clamp(v, std.math.minInt(i32), std.math.maxInt(i32)));
}

test "linespace keeps negative values coming off the wire" {
    try std.testing.expectEqual(@as(i32, 0), linespacePxFromWire(0));
    try std.testing.expectEqual(@as(i32, 4), linespacePxFromWire(4));
    // Clamping this to zero silently discards the setting: the value reaches
    // the frontend unchanged and the row simply gets shorter.
    try std.testing.expectEqual(@as(i32, -5), linespacePxFromWire(-5));
    try std.testing.expectEqual(@as(i32, std.math.minInt(i32)), linespacePxFromWire(std.math.minInt(i64)));
    try std.testing.expectEqual(@as(i32, std.math.maxInt(i32)), linespacePxFromWire(std.math.maxInt(i64)));
}

test "grid_line repeat clamp handles untrusted u32 bounds" {
    try std.testing.expectEqual(@as(u32, 2), clampGridLineRepeat(2, 4, std.math.maxInt(u32)));
    try std.testing.expectEqual(@as(u32, 0), clampGridLineRepeat(4, 4, 1));
    try std.testing.expectEqual(@as(u32, 0), clampGridLineRepeat(std.math.maxInt(u32), 4, std.math.maxInt(u32)));
}

const ExtWindowEvent = enum { win_split, win_resize, win_pos };
const ExtWindowSurfaceAction = enum { track_and_register, register_at, update_pos, composite, keep };

/// Which surface an ext_windows grid belongs to. `tracked`: named as win2 by a
/// win_split (kept across win_hide). `registered`: currently in external_grids.
/// win_resize never decides: window.c sends it for any non-floating window.
fn reconcileExtWindowSurface(ev: ExtWindowEvent, tracked: bool, registered: bool) ExtWindowSurfaceAction {
    return switch (ev) {
        .win_split => .track_and_register,
        .win_resize => .keep,
        .win_pos => if (!tracked) .composite else if (registered) .update_pos else .register_at,
    };
}

fn applyExtWindowSurface(grid: *Grid, log: *Logger, comptime ev: ExtWindowEvent, grid_id: i64, win: i64, row: u32, col: u32) !void {
    switch (reconcileExtWindowSurface(ev, grid.ext_windows_grids.contains(grid_id), grid.external_grids.contains(grid_id))) {
        .keep => {},
        .update_pos => grid.updateExternalGridPos(grid_id, row, col),
        .track_and_register => {
            _ = grid.setWinExternalPos(grid_id, win) catch |err| return logRejected(log, ev, grid_id, err);
            try grid.ext_windows_grids.put(grid.alloc, grid_id, win);
        },
        .register_at => _ = grid.setWinExternalPosAt(grid_id, win, row, col) catch |err| return logRejected(log, ev, grid_id, err),
        .composite => grid.setWinPos(grid_id, win, row, col) catch |err| return logRejected(log, ev, grid_id, err),
    }
}

fn logRejected(log: *Logger, comptime ev: ExtWindowEvent, grid_id: i64, err: anytype) @TypeOf(err) {
    if (err == error.TooManyWindowPlacements) {
        log.write("[" ++ @tagName(ev) ++ "] rejected grid={d}: TooManyWindowPlacements\n", .{grid_id});
    }
    return err;
}

test "reconcileExtWindowSurface: every ext_windows event x grid state" {
    const Row = struct { ev: ExtWindowEvent, tracked: bool, registered: bool, want: ExtWindowSurfaceAction };
    const rows = [_]Row{
        .{ .ev = .win_split, .tracked = false, .registered = false, .want = .track_and_register },
        .{ .ev = .win_split, .tracked = false, .registered = true, .want = .track_and_register },
        .{ .ev = .win_split, .tracked = true, .registered = false, .want = .track_and_register },
        .{ .ev = .win_split, .tracked = true, .registered = true, .want = .track_and_register },
        // `:resize` on the first window names a grid no win_split named.
        .{ .ev = .win_resize, .tracked = false, .registered = false, .want = .keep },
        .{ .ev = .win_resize, .tracked = false, .registered = true, .want = .keep },
        .{ .ev = .win_resize, .tracked = true, .registered = false, .want = .keep },
        .{ .ev = .win_resize, .tracked = true, .registered = true, .want = .keep },
        .{ .ev = .win_pos, .tracked = false, .registered = false, .want = .composite },
        // A win_external_pos grid: setWinPos keeps it external.
        .{ .ev = .win_pos, .tracked = false, .registered = true, .want = .composite },
        // Tab re-entry: win_hide dropped the surface, win_pos brings it back.
        .{ .ev = .win_pos, .tracked = true, .registered = false, .want = .register_at },
        .{ .ev = .win_pos, .tracked = true, .registered = true, .want = .update_pos },
    };
    for (rows) |r| {
        try std.testing.expectEqual(r.want, reconcileExtWindowSurface(r.ev, r.tracked, r.registered));
    }
}

// ---------------------------------------------------------------------------
// grid_line semantics
//
// These drive the real `handleRedraw` with hand-built event trees and assert
// the resulting grid state. They replace the parity suite that used to pin
// this behaviour by diffing two decoder implementations against each other:
// once the streaming decoder was removed there was no second implementation
// left to compare against, and the per-cell rules below — sticky hl, the
// `-1` left-inherit, `repeat == 0` writing nothing — are subtle enough that
// they need pinning on their own terms rather than by mutual agreement.
// ---------------------------------------------------------------------------

/// One `grid_line` cell: `[text]`, `[text, hl]` or `[text, hl, repeat]`.
/// `hl`/`repeat` of null omit that field, which is how Neovim asks for
/// "keep the previous hl" and "write once".
fn testCell(arena: std.mem.Allocator, text: []const u8, hl: ?i64, repeat: ?i64) !mp.Value {
    // `repeat` occupies field 2, so asking for it without an `hl` still has to
    // put something in field 1. Neovim itself never sends that shape; a nil
    // there keeps the array well-formed rather than leaving it uninitialised.
    const n: usize = if (repeat != null) 3 else if (hl != null) 2 else 1;
    const fields = try arena.alloc(mp.Value, n);
    fields[0] = .{ .str = text };
    if (n >= 2) fields[1] = if (hl) |h| .{ .int = h } else .nil;
    if (repeat) |r| fields[2] = .{ .int = r };
    return .{ .arr = fields };
}

/// One `grid_line` tuple, built with all five fields Neovim actually sends
/// (`[grid, row, col_start, cells, wrap]`). A four-field tuple is silently
/// discarded by the `t.len < 5` guard, so building one by accident would make
/// a test assert against a grid nothing was ever written to.
fn testGridLineTuple(
    arena: std.mem.Allocator,
    grid_id: i64,
    row: i64,
    col: i64,
    cells: []const mp.Value,
) !mp.Value {
    const cells_copy = try arena.dupe(mp.Value, cells);
    const tuple = try arena.alloc(mp.Value, 5);
    tuple[0] = .{ .int = grid_id };
    tuple[1] = .{ .int = row };
    tuple[2] = .{ .int = col };
    tuple[3] = .{ .arr = cells_copy };
    tuple[4] = .{ .bool = false }; // wrap
    return .{ .arr = tuple };
}

/// A `grid_line` event carrying the given tuples, in order.
fn testGridLineEventOf(arena: std.mem.Allocator, tuples: []const mp.Value) !mp.Value {
    const ev = try arena.alloc(mp.Value, 1 + tuples.len);
    ev[0] = .{ .str = "grid_line" };
    for (tuples, 0..) |t, i| ev[1 + i] = t;
    return .{ .arr = ev };
}

/// The common case: one `grid_line` event carrying one tuple.
fn testGridLineEvent(
    arena: std.mem.Allocator,
    grid_id: i64,
    row: i64,
    col: i64,
    cells: []const mp.Value,
) !mp.Value {
    const t = try testGridLineTuple(arena, grid_id, row, col, cells);
    return testGridLineEventOf(arena, &[_]mp.Value{t});
}

fn runRedrawEvents(grid: *Grid, hl: *Highlights, arena: std.mem.Allocator, events: []mp.Value) !void {
    var log = Logger{};
    try runRedrawEventsLogged(grid, hl, arena, events, &log);
}

/// runRedrawEvents with a caller-owned Logger, for tests that assert on what
/// the handler logs.
fn runRedrawEventsLogged(grid: *Grid, hl: *Highlights, arena: std.mem.Allocator, events: []mp.Value, log: *Logger) !void {
    const noop = struct {
        fn preFlush(_: *u8) anyerror!void {}
        fn flush(_: *u8, _: u32, _: u32) anyerror!void {}
        fn guifont(_: *u8, _: []const u8) anyerror!void {}
        fn linespace(_: *u8, _: i32) anyerror!void {}
    };
    var ctx: u8 = 0;
    try handleRedraw(
        grid,
        hl,
        arena,
        events,
        log,
        &ctx,
        noop.preFlush,
        noop.flush,
        &ctx,
        noop.guifont,
        &ctx,
        noop.linespace,
        null,
        null,
        null,
        null,
        null,
    );
}

/// A seeded PRNG with the subset of std.testing.Smith's interface the
/// generators below use, so the same generator runs under `zig build test`
/// for many inputs and under `--fuzz` with coverage guidance.
pub const PrngSource = struct {
    rand: std.Random,

    pub fn value(self: *PrngSource, comptime T: type) T {
        return if (T == bool) self.rand.boolean() else self.rand.int(T);
    }
    pub fn valueRangeAtMost(self: *PrngSource, comptime T: type, lo: T, hi: T) T {
        return self.rand.intRangeAtMost(T, lo, hi);
    }
    pub fn slice(self: *PrngSource, buf: []u8) u32 {
        const n = self.rand.uintAtMost(usize, buf.len);
        self.rand.bytes(buf[0..n]);
        return @intCast(n);
    }
    pub fn index(self: *PrngSource, n: usize) usize {
        return self.rand.uintLessThan(usize, n);
    }
};

/// One generated msgpack value. Integers lean on the boundaries the checked*
/// helpers guard (negatives, i32/u32 edges, i64 extremes).
/// Most event arguments are integers, so most values are.
fn fuzzValue(src: anytype, arena: std.mem.Allocator, depth: u8) !mp.Value {
    switch (src.valueRangeAtMost(u8, 0, if (depth == 0) 10 else 11)) {
        0...6 => return .{ .int = switch (src.valueRangeAtMost(u8, 0, 9)) {
            0 => src.value(i64),
            1 => std.math.maxInt(i64),
            2 => std.math.minInt(i64),
            3 => std.math.maxInt(i32),
            4 => @as(i64, std.math.maxInt(u32)) + 1,
            else => src.valueRangeAtMost(i64, -3, 90),
        } },
        7 => {
            var buf: [24]u8 = undefined;
            const len = src.slice(&buf);
            return .{ .str = try arena.dupe(u8, buf[0..len]) };
        },
        8 => return .{ .bool = src.value(bool) },
        9 => return .{ .float = @bitCast(src.value(u64)) },
        10 => return .nil,
        else => return fuzzArray(src, arena, depth - 1),
    }
}

fn fuzzArray(src: anytype, arena: std.mem.Allocator, depth: u8) anyerror!mp.Value {
    const items = try arena.alloc(mp.Value, src.valueRangeAtMost(u8, 0, 8));
    for (items) |*it| it.* = try fuzzValue(src, arena, depth);
    return .{ .arr = items };
}

/// One batch of known event names with generated argument tuples, applied to
/// a fresh grid. Errors are an accepted outcome; a trap or a leak is not.
fn fuzzRedrawOnce(src: anytype) !void {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();

    const names = comptime std.meta.fieldNames(RedrawEvent);
    const events = try arena.alloc(mp.Value, src.valueRangeAtMost(u8, 1, 8));
    for (events) |*ev| {
        const items = try arena.alloc(mp.Value, 1 + @as(usize, src.valueRangeAtMost(u8, 0, 4)));
        items[0] = .{ .str = names[src.index(names.len)] };
        for (items[1..]) |*t| t.* = try fuzzArray(src, arena, 2);
        ev.* = .{ .arr = items };
    }
    runRedrawEvents(&grid, &hl, arena, events) catch return;
}

// Redraw events come from the peer and are untrusted: any batch must apply
// or fail with an error, never trap or leak. Explored here with fixed seeds;
// `--fuzz` drives the same generator with coverage guidance.
test "random redraw batches never trap or leak" {
    for (0..4000) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        var src = PrngSource{ .rand = prng.random() };
        fuzzRedrawOnce(&src) catch |err| {
            std.debug.print("redraw fuzz: seed={d}\n", .{seed});
            return err;
        };
    }
}

test "fuzz: handleRedraw never traps on arbitrary event arguments" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, smith: *std.testing.Smith) anyerror!void {
            try fuzzRedrawOnce(smith);
        }
    }.one, .{});
}

/// Like runRedrawEvents, but counts the flush callbacks. The parity suite
/// deleted in "chore(core): drop the unwired streaming redraw decoder"
/// asserted on these counts; the tests below need them to pin that a
/// poisoned batch never reaches flush.
const FlushCounts = struct {
    pre_flush: u32 = 0,
    flush: u32 = 0,
};

fn runRedrawEventsCounting(
    grid: *Grid,
    hl: *Highlights,
    arena: std.mem.Allocator,
    events: []mp.Value,
    counts: *FlushCounts,
) !void {
    var log = Logger{};
    const cb = struct {
        fn preFlush(c: *FlushCounts) anyerror!void {
            c.pre_flush += 1;
        }
        fn flush(c: *FlushCounts, _: u32, _: u32) anyerror!void {
            c.flush += 1;
        }
        fn guifont(_: *FlushCounts, _: []const u8) anyerror!void {}
        fn linespace(_: *FlushCounts, _: i32) anyerror!void {}
    };
    try handleRedraw(
        grid,
        hl,
        arena,
        events,
        &log,
        counts,
        cb.preFlush,
        cb.flush,
        counts,
        cb.guifont,
        counts,
        cb.linespace,
        null,
        null,
        null,
        null,
        null,
    );
}

// The three tests below restore assertions the parity suite carried before
// "chore(core): drop the unwired streaming redraw decoder" removed it. They
// drove the same Value-tree path production uses, so dropping the second
// decoder did not make them redundant.

test "hostile redraw numerics normalize instead of trapping" {
    // Values past u32 arrive from a hostile or buggy peer. Each must clamp or
    // fall back, never trap, and a cursor row past the grid must not move the
    // cursor off the last valid row.
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(4, 4);

    const beyond_u32: i64 = @as(i64, std.math.maxInt(u32)) + 1;

    // cmdline_show with every numeric field past u32: pos, indent and
    // prompt_hl_id all normalize, and the content chunk's attr_id falls back
    // to the default highlight.
    {
        const chunk = try arena.alloc(mp.Value, 2);
        chunk[0] = .{ .int = beyond_u32 };
        chunk[1] = .{ .str = "abc" };
        const content = try arena.alloc(mp.Value, 1);
        content[0] = .{ .arr = chunk };

        const t = try arena.alloc(mp.Value, 7);
        t[0] = .{ .arr = content };
        t[1] = .{ .int = beyond_u32 }; // pos
        t[2] = .{ .str = "" }; // firstc
        t[3] = .{ .str = "" }; // prompt
        t[4] = .{ .int = std.math.maxInt(u32) }; // indent
        t[5] = .{ .int = beyond_u32 }; // level
        t[6] = .{ .int = beyond_u32 }; // hl_id
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "cmdline_show", t));
    }

    const cmdline = grid.cmdline_states.getPtr(1).?;
    try std.testing.expectEqual(@as(u32, 0), cmdline.pos);
    try std.testing.expectEqual(@as(u32, 0), cmdline.prompt_hl_id);
    try std.testing.expectEqual(@as(u32, 0), cmdline.content.items[0].hl_id);

    // A valid cursor move, then one whose row is maxInt(u32): the second must
    // be rejected outright rather than clamped onto a different row.
    {
        const t = try arena.alloc(mp.Value, 3);
        t[0] = .{ .int = 1 };
        t[1] = .{ .int = 1 };
        t[2] = .{ .int = 1 };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "grid_cursor_goto", t));
    }
    try std.testing.expectEqual(@as(u32, 1), grid.cursor_row);
    try std.testing.expectEqual(@as(u32, 1), grid.cursor_col);

    {
        const t = try arena.alloc(mp.Value, 3);
        t[0] = .{ .int = 1 };
        t[1] = .{ .int = std.math.maxInt(u32) };
        t[2] = .{ .int = 0 };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "grid_cursor_goto", t));
    }
    try std.testing.expectEqual(@as(u32, 1), grid.cursor_row);
    try std.testing.expectEqual(@as(u32, 1), grid.cursor_col);
}

test "hostile win_float_pos coordinates create no placement" {
    // NaN and infinity in the anchor coordinates, and an out-of-range screen
    // coordinate in the 11-field form, must leave the grid with no float
    // placement rather than producing one at a garbage position. Grid 2 is
    // resized first so its sub-grid exists: setWinFloatPos never creates a
    // sub-grid, it records the placement in win_pos / win_layer, so those
    // are the maps that prove rejection.
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(4, 4);
    try grid.resizeGrid(2, 2, 2);
    try std.testing.expect(grid.sub_grids.contains(2));

    // 8-field manual-anchor form with a hostile float anchor_row / anchor_col.
    const bad = [_]f64{
        std.math.nan(f64),
        std.math.inf(f64),
        -std.math.inf(f64),
    };
    for (bad) |v| {
        const t = try arena.alloc(mp.Value, 8);
        t[0] = .{ .int = 2 }; // grid
        t[1] = .{ .int = 42 }; // win
        t[2] = .{ .str = "NW" }; // anchor
        t[3] = .{ .int = 1 }; // anchor_grid
        t[4] = .{ .float = v }; // anchor_row
        t[5] = .{ .float = v }; // anchor_col
        t[6] = .{ .bool = false }; // mouse_enabled
        t[7] = .{ .int = 50 }; // zindex
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "win_float_pos", t));
        try std.testing.expect(!grid.win_pos.contains(2));
        try std.testing.expect(!grid.win_layer.contains(2));
    }

    // 11-field form with a screen_row past any grid coordinate.
    {
        const t = try arena.alloc(mp.Value, 11);
        t[0] = .{ .int = 2 }; // grid
        t[1] = .{ .int = 42 }; // win
        t[2] = .{ .str = "NW" }; // anchor
        t[3] = .{ .int = 1 }; // anchor_grid
        t[4] = .{ .int = 0 }; // anchor_row
        t[5] = .{ .int = 0 }; // anchor_col
        t[6] = .{ .bool = false }; // mouse_enabled
        t[7] = .{ .int = 50 }; // zindex
        t[8] = .{ .int = 0 }; // compindex
        t[9] = .{ .int = std.math.maxInt(i64) }; // screen_row
        t[10] = .{ .int = 0 }; // screen_col
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "win_float_pos", t));
        try std.testing.expect(!grid.win_pos.contains(2));
        try std.testing.expect(!grid.win_layer.contains(2));
    }

    // 11-field form whose anchor_grid is not an Integer: the spec types it as
    // one, so the tuple is malformed and dropped even with a usable screen
    // position.
    {
        const t = try arena.alloc(mp.Value, 11);
        t[0] = .{ .int = 2 }; // grid
        t[1] = .{ .int = 42 }; // win
        t[2] = .{ .str = "NW" }; // anchor
        t[3] = .nil; // anchor_grid
        t[4] = .{ .int = 0 }; // anchor_row
        t[5] = .{ .int = 0 }; // anchor_col
        t[6] = .{ .bool = false }; // mouse_enabled
        t[7] = .{ .int = 50 }; // zindex
        t[8] = .{ .int = 0 }; // compindex
        t[9] = .{ .int = 1 }; // screen_row
        t[10] = .{ .int = 1 }; // screen_col
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "win_float_pos", t));
        try std.testing.expect(!grid.win_pos.contains(2));
        try std.testing.expect(!grid.win_layer.contains(2));
    }

    // Control: a sane placement on the same grid does register, so the
    // negative assertions above are not passing for lack of any effect.
    {
        const t = try arena.alloc(mp.Value, 8);
        t[0] = .{ .int = 2 }; // grid
        t[1] = .{ .int = 42 }; // win
        t[2] = .{ .str = "NW" }; // anchor
        t[3] = .{ .int = 1 }; // anchor_grid
        t[4] = .{ .int = 1 }; // anchor_row
        t[5] = .{ .int = 1 }; // anchor_col
        t[6] = .{ .bool = false }; // mouse_enabled
        t[7] = .{ .int = 50 }; // zindex
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "win_float_pos", t));
        try std.testing.expect(grid.win_pos.contains(2));
        try std.testing.expect(grid.win_layer.contains(2));
    }
}

test "an oversized grid_resize poisons its batch before the tail and never flushes" {
    // The batch is abandoned at the bad resize: the grid_line and
    // hl_attr_define behind it must not apply, and flush must not run --
    // flush may only clear dirty state after a batch it actually delivered.
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(2, 4);

    const events = try arena.alloc(mp.Value, 5);

    // 1. A good cell that must survive.
    events[0] = try testGridLineEvent(arena, 1, 0, 0, &.{try testCell(arena, "A", 1, null)});
    // 2. The poison.
    {
        const t = try arena.alloc(mp.Value, 3);
        t[0] = .{ .int = 1 };
        t[1] = .{ .int = @as(i64, grid_mod.MAX_GRID_COLS) + 1 };
        t[2] = .{ .int = 1 };
        const ev = try arena.alloc(mp.Value, 2);
        ev[0] = .{ .str = "grid_resize" };
        ev[1] = .{ .arr = t };
        events[1] = .{ .arr = ev };
    }
    // 3. A cell behind the poison that must NOT apply.
    events[2] = try testGridLineEvent(arena, 1, 0, 1, &.{try testCell(arena, "B", 42, null)});
    // 4. A highlight behind the poison that must NOT register.
    {
        const attrs = try arena.alloc(mp.Value, 0);
        const t = try arena.alloc(mp.Value, 4);
        t[0] = .{ .int = 42 };
        t[1] = .{ .map = &[_]mp.Pair{} };
        t[2] = .{ .map = &[_]mp.Pair{} };
        t[3] = .{ .arr = attrs };
        const ev = try arena.alloc(mp.Value, 2);
        ev[0] = .{ .str = "hl_attr_define" };
        ev[1] = .{ .arr = t };
        events[3] = .{ .arr = ev };
    }
    // 5. The flush that must never run.
    {
        const ev = try arena.alloc(mp.Value, 2);
        ev[0] = .{ .str = "flush" };
        ev[1] = .{ .arr = try arena.alloc(mp.Value, 0) };
        events[4] = .{ .arr = ev };
    }

    var counts = FlushCounts{};
    try std.testing.expectError(
        error.GridTooLarge,
        runRedrawEventsCounting(&grid, &hl, arena, events, &counts),
    );

    try std.testing.expectEqual(@as(u32, 'A'), grid.getCell(0, 0).cp);
    try std.testing.expectEqual(@as(u32, ' '), grid.getCell(0, 1).cp);
    try std.testing.expect(!hl.map.contains(42));
    try std.testing.expectEqual(@as(u32, 0), counts.flush);
}

test "grid_line keeps hl sticky across cells and inherits leftwards on -1" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(1, 8); // rows, cols

    const cells = [_]mp.Value{
        // hl 5 is given once and must stick to the next cell, which omits it.
        try testCell(arena, "a", 5, null),
        try testCell(arena, "b", null, null),
        // -1 past column 0 inherits whatever the left neighbour resolved to.
        try testCell(arena, "c", -1, null),
        // A fresh id ends the inheritance.
        try testCell(arena, "d", 9, null),
    };
    var events = [_]mp.Value{try testGridLineEvent(arena, 1, 0, 0, &cells)};
    try runRedrawEvents(&grid, &hl, arena, &events);

    try std.testing.expectEqual(@as(u32, 'a'), grid.getCell(0, 0).cp);
    try std.testing.expectEqual(@as(u32, 5), grid.getCellHL(0, 0));
    try std.testing.expectEqual(@as(u32, 5), grid.getCellHL(0, 1)); // sticky
    try std.testing.expectEqual(@as(u32, 5), grid.getCellHL(0, 2)); // inherited
    try std.testing.expectEqual(@as(u32, 9), grid.getCellHL(0, 3));
}

test "grid_line -1 at column 0 falls back to the default highlight" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(1, 4);

    // There is no left neighbour to inherit from, so this must resolve to 0
    // rather than reading the cell at col - 1 and underflowing.
    const cells = [_]mp.Value{try testCell(arena, "x", -1, null)};
    var events = [_]mp.Value{try testGridLineEvent(arena, 1, 0, 0, &cells)};
    try runRedrawEvents(&grid, &hl, arena, &events);

    try std.testing.expectEqual(@as(u32, 'x'), grid.getCell(0, 0).cp);
    try std.testing.expectEqual(@as(u32, 0), grid.getCellHL(0, 0));
}

test "grid_line repeat writes that many cells and zero writes none" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(1, 8);

    const cells = [_]mp.Value{
        try testCell(arena, "-", 3, 3), // columns 0..2
        // repeat 0 must write NOTHING and must not advance the column, so the
        // next cell lands on column 3. Treating it as 1 would shift the rest
        // of the row right by one.
        try testCell(arena, "Z", 4, 0),
        try testCell(arena, "e", 7, null), // column 3
    };
    var events = [_]mp.Value{try testGridLineEvent(arena, 1, 0, 0, &cells)};
    try runRedrawEvents(&grid, &hl, arena, &events);

    for (0..3) |c| {
        try std.testing.expectEqual(@as(u32, '-'), grid.getCell(0, @intCast(c)).cp);
        try std.testing.expectEqual(@as(u32, 3), grid.getCellHL(0, @intCast(c)));
    }
    try std.testing.expectEqual(@as(u32, 'e'), grid.getCell(0, 3).cp);
    try std.testing.expectEqual(@as(u32, 7), grid.getCellHL(0, 3));
}

test "grid_line clamps a repeat that would run past the last column" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(1, 4);

    // A hostile repeat must stop at the row edge instead of wrapping the
    // column counter or looping billions of times.
    const cells = [_]mp.Value{try testCell(arena, "#", 2, std.math.maxInt(u32))};
    var events = [_]mp.Value{try testGridLineEvent(arena, 1, 0, 1, &cells)};
    try runRedrawEvents(&grid, &hl, arena, &events);

    try std.testing.expectEqual(@as(u32, ' '), grid.getCell(0, 0).cp); // untouched
    for (1..4) |c| {
        try std.testing.expectEqual(@as(u32, '#'), grid.getCell(0, @intCast(c)).cp);
    }
}

test "grid_line keeps a multi-codepoint cluster addressable from its base cell" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(1, 4);

    // U+26A0 U+FE0F — the variation selector must reach the overflow map
    // rather than being dropped or occupying a cell of its own.
    const cells = [_]mp.Value{try testCell(arena, "\u{26A0}\u{FE0F}", 1, null)};
    var events = [_]mp.Value{try testGridLineEvent(arena, 1, 0, 0, &cells)};
    try runRedrawEvents(&grid, &hl, arena, &events);

    try std.testing.expectEqual(@as(u32, 0x26A0), grid.getCell(0, 0).cp);
    const extras = grid.getOverflow(1, 0, 0);
    try std.testing.expect(extras != null);
    try std.testing.expectEqual(@as(usize, 1), extras.?.len);
    try std.testing.expectEqual(@as(u32, 0xFE0F), extras.?[0]);
}

test "grid_line ignores a tuple that is missing the wrap field" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(1, 4);

    // Four-field tuples are discarded by the `t.len < 5` guard. This is
    // pinned deliberately: a benchmark once built its payload this way and
    // silently measured a decode path that never wrote a single cell.
    const cell = try testCell(arena, "q", 1, null);
    const cells_copy = try arena.dupe(mp.Value, &[_]mp.Value{cell});
    const short = try arena.alloc(mp.Value, 4);
    short[0] = .{ .int = 1 };
    short[1] = .{ .int = 0 };
    short[2] = .{ .int = 0 };
    short[3] = .{ .arr = cells_copy };

    // A well-formed tuple rides along so the assertion below distinguishes
    // "the short tuple was dropped" from "the event was never processed".
    const good_cells = [_]mp.Value{try testCell(arena, "r", 2, null)};
    const good = try testGridLineTuple(arena, 1, 0, 1, &good_cells);

    var events = [_]mp.Value{try testGridLineEventOf(arena, &[_]mp.Value{ .{ .arr = short }, good })};
    try runRedrawEvents(&grid, &hl, arena, &events);

    try std.testing.expectEqual(@as(u32, ' '), grid.getCell(0, 0).cp);
    try std.testing.expectEqual(@as(u32, 'r'), grid.getCell(0, 1).cp);
}

test "grid_line maps an hl_id beyond u32 to the default highlight" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(1, 4);

    // The hl table is u32-keyed. A raw @intCast of an out-of-range id would
    // panic the redraw thread, so it has to fall back to the default style.
    const cells = [_]mp.Value{try testCell(arena, "x", @as(i64, 1) << 32, null)};
    var events = [_]mp.Value{try testGridLineEvent(arena, 1, 0, 0, &cells)};
    try runRedrawEvents(&grid, &hl, arena, &events);

    try std.testing.expectEqual(@as(u32, 'x'), grid.getCell(0, 0).cp);
    try std.testing.expectEqual(@as(u32, 0), grid.getCellHL(0, 0));
}

test "grid_line drops a tuple whose col_start is out of range" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(1, 4);

    // Both the omitted-repeat and explicit-repeat shapes must be rejected by
    // the clamp rather than wrapping the column counter.
    const plain = [_]mp.Value{try testCell(arena, "a", 1, null)};
    const huge = [_]mp.Value{try testCell(arena, "b", 1, std.math.maxInt(u32))};
    var events = [_]mp.Value{
        try testGridLineEvent(arena, 1, 0, std.math.maxInt(u32), &plain),
        try testGridLineEvent(arena, 1, 0, std.math.maxInt(u32), &huge),
    };
    try runRedrawEvents(&grid, &hl, arena, &events);

    for (0..4) |c| {
        try std.testing.expectEqual(@as(u32, ' '), grid.getCell(0, @intCast(c)).cp);
        try std.testing.expectEqual(@as(u32, 0), grid.getCellHL(0, @intCast(c)));
    }
}

test "grid_line writes an oversized cluster as one replacement glyph" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(1, 4);

    // 17 codepoints exceed the 16-slot cluster buffer. The cell collapses to
    // U+FFFD with no overflow entry, and must not consume extra columns.
    const cells = [_]mp.Value{
        try testCell(arena, "abcdefghijklmnopq", 1, null),
        try testCell(arena, "x", 1, null),
    };
    var events = [_]mp.Value{try testGridLineEvent(arena, 1, 0, 0, &cells)};
    try runRedrawEvents(&grid, &hl, arena, &events);

    try std.testing.expectEqual(@as(u32, 0xFFFD), grid.getCell(0, 0).cp);
    try std.testing.expect(grid.getOverflow(1, 0, 0) == null);
    try std.testing.expectEqual(@as(u32, 'x'), grid.getCell(0, 1).cp);
}

test "grid_line skips a malformed tuple but keeps the rest of the event" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(1, 4);

    // A tuple that is not an array at all must cost only itself. Aborting the
    // whole batch here would leave the grid half-applied relative to Neovim.
    const cells = [_]mp.Value{try testCell(arena, "a", 1, null)};
    const good = try testGridLineTuple(arena, 1, 0, 0, &cells);
    var events = [_]mp.Value{try testGridLineEventOf(arena, &[_]mp.Value{ .{ .bool = false }, good })};
    try runRedrawEvents(&grid, &hl, arena, &events);

    try std.testing.expectEqual(@as(u32, 'a'), grid.getCell(0, 0).cp);
}

test "grid_line starts each tuple with a fresh highlight state" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(2, 4);

    // hl is sticky *within* a tuple only. A second tuple that omits hl must
    // start from the default, not inherit 5 from the tuple before it.
    const first = [_]mp.Value{try testCell(arena, "a", 5, null)};
    const second = [_]mp.Value{try testCell(arena, "b", null, null)};
    var events = [_]mp.Value{try testGridLineEventOf(arena, &[_]mp.Value{
        try testGridLineTuple(arena, 1, 0, 0, &first),
        try testGridLineTuple(arena, 1, 1, 0, &second),
    })};
    try runRedrawEvents(&grid, &hl, arena, &events);

    try std.testing.expectEqual(@as(u32, 5), grid.getCellHL(0, 0));
    try std.testing.expectEqual(@as(u32, 'b'), grid.getCell(1, 0).cp);
    try std.testing.expectEqual(@as(u32, 0), grid.getCellHL(1, 0));
}

test "cell cluster extraction rejects rather than truncates codepoint 17" {
    var buf: [16]u32 = undefined;
    try std.testing.expectEqual(@as(u32, 16), try extractAllCodepoints("abcdefghijklmnop", &buf));
    try std.testing.expectError(error.CellClusterTooLong, extractAllCodepoints("abcdefghijklmnopq", &buf));
    const wire_result = extractCellCodepoints("abcdefghijklmnopq", &buf);
    try std.testing.expect(wire_result.replaced_oversized);
    try std.testing.expectEqual(@as(u32, 1), wire_result.count);
    try std.testing.expectEqual(@as(u32, 0xFFFD), buf[0]);
}

/// Apply one Neovim `redraw` notification to grid and hl, called under grid_mu.
/// params may be empty and comes from the server, so it is untrusted.
///
/// Events are applied in order, each seeing the state the previous ones left:
/// `grid_resize` reshapes a grid mid-batch, and `flush` hands the grid's
/// current rows/cols to flush_fn. Unknown events are skipped.
///
/// A malformed tuple or event is skipped and the rest of the batch still
/// applies. Resource exhaustion (OOM, a rejected `grid_resize`, too many
/// window placements) and callback errors return the error at once, leaving
/// earlier events applied; the caller then abandons the batch.
pub fn handleRedraw(
    grid: *Grid,
    hl: *Highlights,
    arena: std.mem.Allocator,
    params: []mp.Value,
    log: *Logger,
    flush_ctx: anytype,
    pre_flush_fn: *const fn (ctx: @TypeOf(flush_ctx)) anyerror!void,
    flush_fn: *const fn (ctx: @TypeOf(flush_ctx), rows: u32, cols: u32) anyerror!void,
    opt_ctx: anytype,
    guifont_fn: *const fn (ctx: @TypeOf(opt_ctx), font: []const u8) anyerror!void,
    linespace_ctx: anytype,
    linespace_fn: *const fn (ctx: @TypeOf(linespace_ctx), px: i32) anyerror!void,
    set_title_fn: ?*const fn (ctx: @TypeOf(opt_ctx), title: []const u8) anyerror!void,
    default_colors_fn: ?*const fn (ctx: @TypeOf(opt_ctx), fg: u32, bg: u32) anyerror!void,
    restart_fn: ?*const fn (ctx: @TypeOf(opt_ctx), listen_addr: []const u8, detach: ?bool) anyerror!void,
    connect_fn: ?*const fn (ctx: @TypeOf(opt_ctx), server_addr: []const u8) anyerror!void,
    error_exit_fn: ?*const fn (ctx: @TypeOf(opt_ctx), status: i64) anyerror!void,
) !void {
    // Per-handleRedraw aggregate. Each "redraw" notification batches many
    // events (grid_line, grid_scroll, hl_attr_define, ...). The [perf_input]
    // grid_line / flush_start lines already mark dispatch latency; this gives
    // a single batch-level [perf] line so a profiler can see total wall time
    // and event count without scraping per-event lines.
    const log_on_batch = log.cb != null;
    const t_batch_start: i128 = if (log_on_batch) clock.nowNs() else 0;
    var ev_count: u32 = 0;
    var tuple_count: u32 = 0;
    // grid_line cell-write counter (after repeat expansion). Quantifies the
    // "type B" terminal-buffer scroll cost: tig/less/lazygit produce no
    // grid_scroll, but rewrite affected rows via grid_line — so a single
    // PageDown can write rows*cols cells per batch. Compare against
    // grid_scroll batches where dirty rows are minimal.
    var grid_line_cells_total: u64 = 0;
    var grid_line_tuple_total: u32 = 0;

    // Per-event-tag dispatch time (ns) and call count, indexed by
    // @intFromEnum(RedrawEvent). Stack-allocated, zero-init. Dumped once at
    // batch end as a single [perf] redraw_events line, sorted client-side.
    @setEvalBranchQuota(4000);
    const N_EVENTS = @typeInfo(RedrawEvent).@"enum".fields.len;
    var per_event_ns: [N_EVENTS]u64 = .{0} ** N_EVENTS;
    var per_event_cnt: [N_EVENTS]u32 = .{0} ** N_EVENTS;

    defer {
        if (log_on_batch) {
            const batch_us: i64 = @intCast(@divTrunc(@max(0, clock.nowNs() - t_batch_start), 1000));
            log.write(
                "[perf] redraw_batch events={d} tuples={d} us={d}\n",
                .{ ev_count, tuple_count, batch_us },
            );
            // Always emit even when zero, so a downstream analyzer can pair
            // it 1:1 with redraw_batch and detect zero-grid_line batches.
            log.write(
                "[perf] grid_line_stats tuples={d} cells={d}\n",
                .{ grid_line_tuple_total, grid_line_cells_total },
            );
            // One [perf] redraw_event line per nonzero tag. Verbose tier:
            // several lines per batch add up during scroll bursts (measured
            // ~2.7k lines in a 30s tig session) and the batch-level
            // redraw_batch/grid_line_stats aggregates above stay available.
            if (log.verbose) {
                inline for (@typeInfo(RedrawEvent).@"enum".fields, 0..) |f, i| {
                    if (per_event_cnt[i] != 0) {
                        log.write(
                            "[perf] redraw_event name={s} count={d} ns={d}\n",
                            .{ f.name, per_event_cnt[i], per_event_ns[i] },
                        );
                    }
                }
            }
        }
    }

    for (params) |ev| {
        if (ev != .arr) continue;
        const a = ev.arr;
        if (a.len == 0 or a[0] != .str) continue;

        const name = a[0].str;
        const tuples = tupleIter(a);
        if (log_on_batch) {
            ev_count +%= 1;
            tuple_count +%= @intCast(tuples.len);
        }

        // Raw tuple dumps recursively traverse every value. Keep that work out
        // of normal/perf/scroll logging; it is an explicit verbose diagnostic.
        if (log.cb != null and log.verbose and !log.perf_only and !log.scroll_only) {
            log.write("ui_ev {s} tuples={d}\n", .{ name, tuples.len });
            if (tuples.len != 0) {
                var ti: usize = 0;
                while (ti < tuples.len) : (ti += 1) {
                    log.write("ui_ev tuple[{d}]\n", .{ti});
                    logValue(log, tuples[ti], 2, 0);
                }
            }
        }

        const ev_tag = std.meta.stringToEnum(RedrawEvent, name) orelse continue;
        // Per-event timing. defer fires at end of each loop iteration even
        // when the switch case path uses `try` to surface an error, since
        // defer runs on scope exit including through error returns.
        const t_ev_start: i128 = if (log_on_batch) clock.nowNs() else 0;
        defer if (log_on_batch) {
            const dt_ns: i128 = clock.nowNs() - t_ev_start;
            const idx = @intFromEnum(ev_tag);
            per_event_ns[idx] +|= @as(u64, @intCast(@max(@as(i128, 0), dt_ns)));
            per_event_cnt[idx] +|= 1;
        };
        switch (ev_tag) {
            .grid_resize => try onGridResize(grid, log, tuples),
            .grid_clear => try onGridClear(grid, tuples),
            .grid_cursor_goto => try onGridCursorGoto(grid, log, tuples),
            .grid_destroy => try onGridDestroy(grid, log, tuples),
            .win_split => try onWinSplit(grid, log, tuples),
            .win_resize => try onWinResize(grid, log, tuples),
            .win_move, .win_exchange, .win_rotate => try onWinOp(grid, log, tuples, ev_tag),
            .win_resize_equal => {
                // win_resize_equal (ext_windows): no parameters
                log.write("[win_resize_equal]\n", .{});

                try grid.pending_win_ops.append(grid.alloc, .{
                    .op = .resize_equal,
                });
            },
            .win_pos => try onWinPos(grid, log, tuples),
            .win_hide, .win_close => try onWinHideClose(grid, tuples, ev_tag),
            .win_viewport => try onWinViewport(grid, log, tuples),
            .win_viewport_margins => try onWinViewportMargins(grid, log, tuples),
            .win_float_pos => try onWinFloatPos(grid, log, tuples),
            .win_external_pos => try onWinExternalPos(grid, log, tuples),
            .msg_set_pos => try onMsgSetPos(grid, hl, log, tuples),
            .grid_scroll => try onGridScroll(grid, log, tuples),
            .hl_attr_define => try onHlAttrDefine(hl, arena, tuples),
            .hl_group_set => try onHlGroupSet(hl, tuples),
            .default_colors_set => {
                // Not a keystroke edit anywhere: every texture's ghosts were
                // drawn against the old colours.
                grid.markCellStampBulk();
                try onDefaultColorsSet(hl, tuples, opt_ctx, default_colors_fn);
            },
            .option_set => try onOptionSet(grid, arena, log, tuples, opt_ctx, guifont_fn, linespace_ctx, linespace_fn),
            .mode_info_set => try onModeInfoSet(grid, log, tuples),
            .mode_change => try onModeChange(grid, log, tuples),
            .busy_start => {
                grid.cursor_visible = false;
                grid.cursor_rev +%= 1;
            },
            .busy_stop => {
                grid.cursor_visible = true;
                grid.cursor_rev +%= 1;
            },
            .grid_line => try onGridLine(grid, log, tuples, log_on_batch, &grid_line_tuple_total, &grid_line_cells_total),
            .cmdline_show => try onCmdlineShow(grid, arena, log, tuples),
            .cmdline_hide => try onCmdlineHide(grid, log, tuples),
            .cmdline_pos => try onCmdlinePos(grid, log, tuples),
            .cmdline_special_char => try onCmdlineSpecialChar(grid, log, tuples),
            .cmdline_block_show => try onCmdlineBlockShow(grid, arena, log, tuples),
            .cmdline_block_append => try onCmdlineBlockAppend(grid, arena, log, tuples),
            .cmdline_block_hide => {
                // cmdline_block_hide: []
                grid.hideCmdlineBlock();
                if (log.cb != null) log.write("cmdline_block_hide\n", .{});
            },
            .popupmenu_show => try onPopupmenuShow(grid, arena, log, tuples),
            .popupmenu_hide => {
                // popupmenu_hide: []
                grid.setPopupmenuHide();
                if (log.cb != null) log.write("popupmenu_hide\n", .{});
            },
            .popupmenu_select => try onPopupmenuSelect(grid, log, tuples),
            .tabline_update => try onTablineUpdate(grid, arena, log, tuples),
            .msg_show => try onMsgShow(grid, arena, log, tuples),
            .msg_clear => {
                // msg_clear: []
                grid.setMsgClear();
                if (log.cb != null) log.write("msg_clear\n", .{});
            },
            .msg_showmode, .msg_showcmd, .msg_ruler => try onMsgStatus(grid, arena, log, tuples, ev_tag),
            .msg_history_show => try onMsgHistoryShow(grid, arena, log, tuples),
            .msg_history_clear => {
                // msg_history_clear: []
                grid.setMsgHistoryClear();
                if (log.cb != null) log.write("msg_history_clear\n", .{});
            },
            .set_title => try onSetTitle(log, tuples, opt_ctx, set_title_fn),
            .restart => try onRestart(log, tuples, opt_ctx, restart_fn),
            .connect => try onConnect(log, tuples, opt_ctx, connect_fn),
            .error_exit => try onErrorExit(log, tuples, opt_ctx, error_exit_fn),
            .flush => try onFlush(grid, log, flush_ctx, pre_flush_fn, flush_fn),
        }
    }
}

fn onGridResize(
    grid: *Grid,
    log: *Logger,
    tuples: []mp.Value,
) !void {
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < 3) continue;
        if (t[0] != .int or t[1] != .int or t[2] != .int) continue;

        const grid_id = checkedGridId(t[0].int) orelse continue;
        // Not a keystroke edit: this grid's texture is stale. A float
        // (or a grid not shown yet) only overlays the main window, so
        // resizing it moves none of the text a ghost sits on.
        const overlay = isOverlayGrid(grid, grid_id) and
            (grid.win_layer.contains(grid_id) or grid.bufForConst(grid_id) == null);
        if (!overlay) grid.noteNonEditRedraw(grid_id);

        const width = checkedU32(t[1].int) orelse continue;
        const height = checkedU32(t[2].int) orelse continue;
        grid.resizeGrid(grid_id, height, width) catch |err| {
            log.write("grid_resize rejected grid={d} cols={d} rows={d}: {any}\n", .{ grid_id, width, height, err });
            return err;
        };

        // Record the global grid size so core can detect a
        // Neovim-initiated resize (`:set columns=` / `:set lines=`)
        // after the batch completes.
        if (grid_id == 1) {
            grid.pending_main_grid_size = .{ .rows = height, .cols = width };
        }

        if (log.cb != null) log.write("grid_resize grid={d} cols={d} rows={d}\n", .{ grid_id, width, height });
    }
}

fn onGridClear(
    grid: *Grid,
    tuples: []mp.Value,
) !void {
    // Spec always sends [grid]; an empty tuple array is malformed
    // input. Skip instead of silently defaulting to grid 1 — the
    // loop below is already a no-op when `tuples` is empty.
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;

        // grid_clear: [grid]
        if (t.len < 1 or t[0] != .int) continue;
        const grid_id = checkedGridId(t[0].int) orelse continue;
        // Not a keystroke edit: this grid's texture is stale.
        grid.noteNonEditRedraw(grid_id);
        grid.clearGrid(grid_id);
    }
}

fn onGridCursorGoto(
    grid: *Grid,
    log: *Logger,
    tuples: []mp.Value,
) !void {
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < 3) continue;
        if (t[0] != .int or t[1] != .int or t[2] != .int) continue;

        const grid_id = checkedGridId(t[0].int) orelse continue;
        const row = loggedRange(log, "grid_cursor_goto", t[1].int, checkedU32(t[1].int)) orelse continue;
        const col = loggedRange(log, "grid_cursor_goto", t[2].int, checkedU32(t[2].int)) orelse continue;
        grid.setCursor(grid_id, row, col);
    }
}

fn onGridDestroy(
    grid: *Grid,
    log: *Logger,
    tuples: []mp.Value,
) !void {
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < 1 or t[0] != .int) continue;

        const grid_id = checkedGridId(t[0].int) orelse continue;
        if (grid_id == 1) {
            log.write("grid_destroy: rejected attempt to destroy main grid (grid_id=1)\n", .{});
            continue;
        }
        if (grid.msg_sep_owner == grid_id) try grid.hideMsgSeparator();
        // Not a keystroke edit: this grid's texture is stale. A float's
        // text was only drawn over the main window; whether the main
        // window's own text moved is told by win_pos, not by this.
        if (!isOverlayGrid(grid, grid_id) or grid.external_grids.contains(grid_id))
            grid.noteNonEditRedraw(grid_id);
        try grid.destroyGrid(grid_id);
    }
}

fn onWinSplit(
    grid: *Grid,
    log: *Logger,
    tuples: []mp.Value,
) !void {
    // win_split (ext_windows): [win1, grid1, win2, grid2, flags]
    // win1/grid1 = source window, win2/grid2 = new window
    // flags: 0=below, 1=above, 2=right, 3=left
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < 5) continue;
        if (t[0] != .int or t[1] != .int or t[2] != .int or t[3] != .int or t[4] != .int) continue;

        const win1 = t[0].int;
        const grid1 = checkedGridId(t[1].int) orelse continue;
        const win2 = t[2].int;
        const grid2 = checkedGridId(t[3].int) orelse continue;
        const flags = t[4].int;
        log.write("[win_split] win1={d} grid1={d} win2={d} grid2={d} flags={d}\n", .{ win1, grid1, win2, grid2, flags });

        // Only the new window (grid2) becomes external; grid1 may be
        // the main editor grid, which stays composited.
        try applyExtWindowSurface(grid, log, .win_split, grid2, win2, 0, 0);
    }
}

fn onWinResize(
    grid: *Grid,
    log: *Logger,
    tuples: []mp.Value,
) !void {
    // win_resize (ext_windows): [win, grid, width, height]
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < 4) continue;
        if (t[0] != .int or t[1] != .int or t[2] != .int or t[3] != .int) continue;

        const win_id = t[0].int;
        const grid_id = checkedGridId(t[1].int) orelse continue;
        const width = checkedU32(t[2].int) orelse continue;
        const height = checkedU32(t[3].int) orelse continue;
        log.write("[win_resize] win={d} grid={d} width={d} height={d}\n", .{ win_id, grid_id, width, height });

        try applyExtWindowSurface(grid, log, .win_resize, grid_id, win_id, 0, 0);

        // Queue a grid resize request for core to send after redraw
        try grid.pending_grid_resizes.append(grid.alloc, .{
            .grid_id = grid_id,
            .width = width,
            .height = height,
        });
    }
}

fn onWinOp(
    grid: *Grid,
    log: *Logger,
    tuples: []mp.Value,
    ev_tag: RedrawEvent,
) !void {
    // ext_windows:
    //   win_move     [win, grid, flags]  0=below, 1=above, 2=right, 3=left
    //   win_exchange [win, grid, count]
    //   win_rotate   [win, grid, direction, count]  0=downward, 1=upward
    const arity: usize = if (ev_tag == .win_rotate) 4 else 3;
    tuple: for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < arity) continue;
        for (t[0..arity]) |arg| if (arg != .int) continue :tuple;

        const win_id = t[0].int;
        const grid_id = checkedGridId(t[1].int) orelse continue;
        const arg2 = checkedI32(t[2].int) orelse continue;
        const arg3: i32 = if (arity == 4) checkedI32(t[3].int) orelse continue else 0;
        log.write("[{s}] win={d} grid={d} args=({d},{d})\n", .{ @tagName(ev_tag), win_id, grid_id, arg2, arg3 });

        try grid.pending_win_ops.append(grid.alloc, switch (ev_tag) {
            .win_move => .{ .op = .move, .win = win_id, .grid_id = grid_id, .flags_or_direction = arg2 },
            .win_exchange => .{ .op = .exchange, .win = win_id, .grid_id = grid_id, .count = arg2 },
            else => .{ .op = .rotate, .win = win_id, .grid_id = grid_id, .flags_or_direction = arg2, .count = arg3 },
        });
    }
}

fn onWinPos(
    grid: *Grid,
    log: *Logger,
    tuples: []mp.Value,
) !void {
    // Not a keystroke edit: the main window's composited layout
    // moved, so its texture is stale. (Only its texture: an
    // external window's is indexed by its own grid.)
    grid.noteNonEditRedraw(1);
    // win_pos: [grid, win, startrow, startcol, width, height]
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < 6) continue;
        if (t[0] != .int or t[1] != .int or t[2] != .int or t[3] != .int) continue;

        const grid_id = checkedGridId(t[0].int) orelse continue;
        const win_id = t[1].int;
        const startrow = loggedRange(log, "win_pos", t[2].int, checkedGridCoord(t[2].int)) orelse continue;
        const startcol = loggedRange(log, "win_pos", t[3].int, checkedGridCoord(t[3].int)) orelse continue;
        log.write("[win_pos] grid_id={d} win={d} startrow={d} startcol={d}\n", .{ grid_id, win_id, startrow, startcol });
        if (log.cb != null and grid.bufForConst(grid_id) == null) log.write("[win_pos] grid {d} before its grid_resize\n", .{grid_id});

        try applyExtWindowSurface(grid, log, .win_pos, grid_id, win_id, startrow, startcol);
        if (t[4] == .int and t[5] == .int and t[4].int > 0 and t[5].int > 0) {
            const width = checkedGridCoord(t[4].int) orelse continue;
            const height = checkedGridCoord(t[5].int) orelse continue;
            grid.noteWinFrame(grid_id, win_id, height, width);
        }
    }
}

/// A grid other than the main one that the cursor is not on: its
/// placement can change what is drawn over the main window, never where
/// the main window's own text sits.
fn isOverlayGrid(grid: *const Grid, grid_id: i64) bool {
    return grid_id != 1 and grid_id != grid.cursor_grid;
}

fn onWinHideClose(
    grid: *Grid,
    tuples: []mp.Value,
    ev_tag: RedrawEvent,
) !void {
    // win_hide/win_close: [grid]
    const is_close = ev_tag == .win_close;
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < 1 or t[0] != .int) continue;
        const grid_id = checkedGridId(t[0].int) orelse continue;
        // Not a keystroke edit: a window left the composited layout. A
        // float going away uncovers text that never moved.
        if (!(isOverlayGrid(grid, grid_id) and grid.win_layer.contains(grid_id)))
            grid.noteNonEditRedraw(1);
        // Track if a composited (non-external, non-float) editor window
        // is being closed. The promotion logic uses this to detect when
        // Neovim re-composites grid 2 as a fallback in the same batch.
        if (is_close and grid.win_pos.contains(grid_id) and !grid.win_layer.contains(grid_id) and grid_id != 1) {
            grid.composited_win_closed = true;
        }
        try grid.hideWin(grid_id);
        // On permanent close, remove from ext_windows tracking.
        // On hide (tab switch), keep tracking so win_pos can restore.
        if (is_close) {
            _ = grid.ext_windows_grids.remove(grid_id);
        }
    }
}

fn onWinViewport(
    grid: *Grid,
    log: *Logger,
    tuples: []mp.Value,
) !void {
    // win_viewport: [grid, win, topline, botline, curline, curcol, line_count, scroll_delta]
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < 8) continue;
        if (t[0] != .int or t[1] != .int or t[2] != .int or t[3] != .int or
            t[4] != .int or t[5] != .int or t[6] != .int or t[7] != .int) continue;

        const grid_id = checkedGridId(t[0].int) orelse continue;
        // t[1] is the window handle. Kept so window-local options
        // can be addressed from a grid id.
        const win = t[1].int;
        const topline = t[2].int;
        const botline = t[3].int;
        const curline = t[4].int;
        const curcol = t[5].int;
        const line_count = t[6].int;
        const scroll_delta = t[7].int;
        // A viewport that scrolled is a repaint even when it
        // arrives as grid_line rows (smoothscroll, wrapped lines)
        // rather than grid_scroll.
        if (scroll_delta != 0) grid.noteNonEditRedraw(grid_id);

        log.write("[win_viewport] grid_id={d} topline={d} line_count={d}\n", .{ grid_id, topline, line_count });
        try grid.setViewport(grid_id, win, topline, botline, curline, curcol, line_count, scroll_delta);
    }
}

fn onWinViewportMargins(
    grid: *Grid,
    log: *Logger,
    tuples: []mp.Value,
) !void {
    // win_viewport_margins: [grid, win, top, bottom, left, right]
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < 6) continue;
        if (t[0] != .int) continue;

        const grid_id = checkedGridId(t[0].int) orelse continue;
        // t[1] is win (window handle), not used here
        const top = argU32(t[2], 0);
        const bottom = argU32(t[3], 0);
        const left = argU32(t[4], 0);
        const right = argU32(t[5], 0);

        log.write("[win_viewport_margins] grid_id={d} top={d} bottom={d} left={d} right={d}\n", .{ grid_id, top, bottom, left, right });
        try grid.setViewportMargins(grid_id, top, bottom, left, right);
    }
}

fn onWinFloatPos(
    grid: *Grid,
    log: *Logger,
    tuples: []mp.Value,
) !void {
    // Observed (older nvim): [grid, win, anchor, anchor_grid, anchor_row, anchor_col, mouse_enabled, zindex]
    // Docs (newer nvim):     [grid, win, anchor, anchor_grid, anchor_row, anchor_col, mouse_enabled,
    //                         zindex, compindex, screen_row, screen_col]
    for (tuples) |tv| {

        // log.write("win_float_pos:", .{});
        if (tv != .arr) continue;
        const t = tv.arr;

        // Need at least: grid..zindex (len >= 8)
        if (t.len < 8) continue;

        // grid_id, win, and zindex are required for both forms.
        if (t[0] != .int or t[1] != .int or t[7] != .int) continue;

        const grid_id = checkedGridId(t[0].int) orelse continue;
        const win_id = t[1].int;
        const zindex = t[7].int;
        // A float overlays the main window without moving its text, so
        // placing one (a completion popup, every few keystrokes) keeps the
        // smoke. Only a float holding the cursor carries ghosts of its own.
        if (!isOverlayGrid(grid, grid_id)) grid.noteNonEditRedraw(1);

        // Optional fields (newer form)
        var compindex: i64 = 0;
        var screen_row_i: i64 = -1;
        var screen_col_i: i64 = -1;

        if (t.len >= 11) {
            if (t[8] != .int or t[9] != .int or t[10] != .int) continue;
            compindex = t[8].int;
            screen_row_i = t[9].int;
            screen_col_i = t[10].int;
        }

        var row_i64: i64 = 0;
        var col_i64: i64 = 0;

        // The spec types anchor_grid as an Integer in both forms; any other
        // tag is a malformed tuple, not grid 1.
        if (t[3] != .int) {
            if (log.cb != null) log.write("[win_float_pos] anchor_grid is not an integer, tuple dropped grid={d}\n", .{grid_id});
            continue;
        }
        const anchor_grid = checkedGridId(t[3].int) orelse continue;

        // Neovim's screen_row/col is the anchor grid's comp_row plus
        // the offset, clamped to the main grid (window.c
        // win_float_pos). An external window is never composited,
        // so for a float it hosts that number is stale: such a
        // float is placed from its anchor instead, in that
        // window's own cells. So is a float anchored in a grid
        // with its own font, whose cells Neovim counts as main
        // cells.
        const placing_surface = grid.surfaceForGrid(anchor_grid);
        const on_external_surface = placing_surface != null and placing_surface.? != 1;
        var float_anchor: ?grid_mod.FloatAnchor = null;

        if (screen_row_i >= 0 and screen_col_i >= 0 and !on_external_surface and !grid.grid_fonts.contains(anchor_grid)) {
            // Let nvim take care of positioning.
            row_i64 = screen_row_i;
            col_i64 = screen_col_i;
        } else {
            // Manual anchor mode: [anchor, anchor_grid, anchor_row, anchor_col]
            // anchor_row/col may be int or float depending on nvim version.
            if (t[2] != .str) continue;

            // Need indices [4], [5] to exist
            if (t.len < 6) continue;

            const anchor = t[2].str;

            var anchor_row_i: i64 = 0;
            var anchor_col_i: i64 = 0;

            if (t[4] == .int) {
                anchor_row_i = t[4].int;
            } else if (t[4] == .float) {
                anchor_row_i = checkedFloatToI64(t[4].float) orelse continue;
            } else {
                continue;
            }

            if (t[5] == .int) {
                anchor_col_i = t[5].int;
            } else if (t[5] == .float) {
                anchor_col_i = checkedFloatToI64(t[5].float) orelse continue;
            } else {
                continue;
            }

            const parsed_anchor: grid_mod.FloatAnchor = .{
                .south = std.mem.indexOfScalar(u8, anchor, 'S') != null,
                .east = std.mem.indexOfScalar(u8, anchor, 'E') != null,
                .row = anchor_row_i,
                .col = anchor_col_i,
                // win -1 is the popupmenu. It has a pad only right of
                // column 0; at column 0 the two cases are not told apart.
                .pum_pad = win_id == -1 and anchor_col_i > 0,
            };
            const at = grid.resolveAnchoredFloat(grid_id, anchor_grid, parsed_anchor) orelse continue;
            row_i64 = at.row;
            col_i64 = at.col;
            float_anchor = parsed_anchor;
        }

        if (row_i64 < 0) row_i64 = 0;
        if (col_i64 < 0) col_i64 = 0;

        const row = checkedGridCoord(row_i64) orelse continue;
        const col = checkedGridCoord(col_i64) orelse continue;

        grid.setWinFloatPos(
            grid_id,
            win_id,
            row,
            col,
            zindex,
            compindex,
            anchor_grid,
            // t[6] is mouse_enabled in every observed form. A float
            // that refuses the mouse must not win a hit test.
            if (t[6] == .bool) t[6].bool else true,
        ) catch |err| switch (err) {
            error.TooManyWindowPlacements => {
                log.write("[win_float_pos] rejected grid={d}: TooManyWindowPlacements\n", .{grid_id});
                return error.TooManyWindowPlacements;
            },
            else => return err,
        };
        if (on_external_surface) {
            if (float_anchor) |fa| grid.setWinFloatAnchor(grid_id, fa);
        }
        if (t[2] == .str) grid.setWinFloatEast(grid_id, t[2].str.len == 2 and t[2].str[1] == 'E');
        grid.wantFontQuery(win_id);
    }
}

fn onWinExternalPos(
    grid: *Grid,
    log: *Logger,
    tuples: []mp.Value,
) !void {
    // win_external_pos: [grid, win]
    // Marks a grid as "external" - to be displayed in a separate top-level window.
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;

        // Need at least: grid, win
        if (t.len < 2) continue;
        if (t[0] != .int or t[1] != .int) continue;

        const grid_id = checkedGridId(t[0].int) orelse continue;
        const win = t[1].int;

        // Mark this grid as external
        const is_new = grid.setWinExternalPos(grid_id, win) catch |err| switch (err) {
            error.TooManyWindowPlacements => {
                log.write("[win_external_pos] rejected grid={d}: TooManyWindowPlacements\n", .{grid_id});
                return error.TooManyWindowPlacements;
            },
            else => return err,
        };
        // Callback notification is handled by nvim_core after redraw processing.
        // A grid that just left the main window takes whatever it had
        // composited there with it, so the main texture is stale. Neovim also
        // resends this event for a window that is already external, in
        // nearly every flush while one exists; that changes nothing on the
        // main window and must not erase the smoke of a keystroke typed there.
        // The external window's own texture is in its own coordinates and
        // keeps its stamps either way.
        if (is_new) grid.noteNonEditRedraw(1);
        grid.wantFontQuery(win);
    }
}

fn onMsgSetPos(
    grid: *Grid,
    hl: *const Highlights,
    log: *Logger,
    tuples: []mp.Value,
) !void {
    // msg_set_pos: [grid, row, scrolled, sep_char, zindex, compindex]
    // The message grid is positioned on the default grid (grid=1) at the given row,
    // covering the full width. Treat it like an overlay layer (zindex is typically 200).
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;

        // log.write("msg_set_pos:\n", .{});

        // Accept old/new msg_set_pos:
        // old: [grid, row, scrolled, sep_char]
        // new: [grid, row, scrolled, sep_char, zindex, compindex]
        if (t.len < 4) continue;
        if (t[0] != .int or t[1] != .int) continue;

        const grid_id = checkedGridId(t[0].int) orelse continue;
        const row_i = t[1].int;

        var zindex: i64 = 200;
        var compindex: i64 = 0;
        if (t.len >= 6) {
            if (t[4] != .int or t[5] != .int) continue;
            zindex = t[4].int;
            compindex = t[5].int;
        }

        const row = checkedGridCoord(row_i) orelse continue;
        const col: u32 = 0;
        // msg_set_pos has no win handle; pass 0 (no window mapping stored)
        grid.setWinFloatPos(grid_id, 0, row, col, zindex, compindex, 1, true) catch |err| switch (err) {
            error.TooManyWindowPlacements => {
                log.write("msg_set_pos rejected grid={d}: TooManyWindowPlacements\n", .{grid_id});
                return error.TooManyWindowPlacements;
            },
            else => return err,
        };

        // A message grid scrolled over other grids gets a separator on the
        // row above it, as Neovim's compositor draws it (ui_comp_msg_set_pos:
        // only when scrolled and row > 0): `sep_char` across the full width
        // in hl-MsgSeparator, which hl_group_set names.
        const scrolled = t[2] == .bool and t[2].bool;
        if (scrolled and row > 0) {
            const sep_cp: u32 = blk: {
                if (t[3] != .str or t[3].str.len == 0) break :blk ' ';
                const s = t[3].str;
                const n = std.unicode.utf8ByteSequenceLength(s[0]) catch break :blk ' ';
                if (n > s.len) break :blk ' ';
                break :blk std.unicode.utf8Decode(s[0..n]) catch ' ';
            };
            const sep_hl: u32 = hl.groups.get("MsgSeparator") orelse 0;
            try grid.showMsgSeparator(grid_id, row - 1, sep_cp, sep_hl, zindex, compindex);
        } else if (grid.msg_sep_owner == grid_id) {
            try grid.hideMsgSeparator();
        }
    }
}

fn onGridScroll(
    grid: *Grid,
    log: *Logger,
    tuples: []mp.Value,
) !void {
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < 7) continue;
        if (t[0] != .int or t[1] != .int or t[2] != .int or t[3] != .int or t[4] != .int or t[5] != .int or t[6] != .int) continue;

        const grid_id = checkedGridId(t[0].int) orelse continue;
        // Not a keystroke edit: this grid's content moved.
        grid.noteNonEditRedraw(grid_id);

        const top = loggedRange(log, "grid_scroll", t[1].int, checkedU32(t[1].int)) orelse continue;
        const bot = loggedRange(log, "grid_scroll", t[2].int, checkedU32(t[2].int)) orelse continue;
        const left = loggedRange(log, "grid_scroll", t[3].int, checkedU32(t[3].int)) orelse continue;
        const right = loggedRange(log, "grid_scroll", t[4].int, checkedU32(t[4].int)) orelse continue;
        const rows = loggedRange(log, "grid_scroll", t[5].int, checkedI32(t[5].int)) orelse continue;
        const cols = loggedRange(log, "grid_scroll", t[6].int, checkedI32(t[6].int)) orelse continue;

        // No-op scroll: avoid touching dirty state for nothing.
        // Neovim's spec reserves `cols` for future use (always 0
        // today), so `rows == 0` alone is the authoritative signal
        // that nothing visually changes — treat it as a no-op
        // regardless of `cols`.
        if (rows == 0) continue;

        if (log.cb != null) {
            if (grid.bufForConst(grid_id) == null) log.write("grid_scroll to grid {d} before its grid_resize\n", .{grid_id});
            const target = grid.bufForConst(grid_id) orelse &grid.main_buf;
            log.write("[scroll_debug] grid_scroll grid={d} top={d} bot={d} left={d} right={d} rows={d} cols={d} target_rows={d} target_cols={d}\n", .{
                grid_id, top, bot, left, right, rows, cols, target.rows, target.cols,
            });
            if (grid.input_trace_seq != 0 and grid.input_trace_first_grid_event_logged_seq != grid.input_trace_seq) {
                const now_ns = clock.nowNs();
                const delta_us: i64 = @intCast(@divTrunc(@max(@as(i128, 0), now_ns - @as(i128, grid.input_trace_sent_ns)), 1000));
                log.write("[perf_input] seq={d} stage=grid_scroll delta_us={d} grid={d}\n", .{
                    grid.input_trace_seq, delta_us, grid_id,
                });
                grid.input_trace_first_grid_event_logged_seq = grid.input_trace_seq;
            }
        }

        // Apply scroll to the target grid under ext_multigrid.
        grid.scrollGrid(grid_id, top, bot, left, right, rows, cols);
        grid.creditScrollCoverage(grid_id, rows);
    }
}

fn onHlAttrDefine(
    hl: *Highlights,
    arena: std.mem.Allocator,
    tuples: []mp.Value,
) !void {
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < 2) continue;
        if (t[0] != .int) continue;

        const id_u32: u32 = checkedU32(t[0].int) orelse continue;

        var attr: hlmod.Attr = .{};
        if (t[1] == .map) {
            const m = t[1].map;

            var blend_u8: u8 = 0;
            if (mapGetInt(m, "blend")) |b64| {
                var b = b64;
                if (b < 0) b = 0;
                if (b > 100) b = 100;
                blend_u8 = @as(u8, @intCast(b));
            }

            attr = .{
                .fg = toRgbOpt(mapGetInt(m, "foreground")),
                .bg = toRgbOpt(mapGetInt(m, "background")),
                .sp = toRgbOpt(mapGetInt(m, "special")),
                .reverse = mapGetBool(m, "reverse") orelse false,
                .blend = blend_u8,
                .italic = mapGetBool(m, "italic") orelse false,
                .bold = mapGetBool(m, "bold") orelse false,
                .strikethrough = mapGetBool(m, "strikethrough") orelse false,
                .underline = mapGetBool(m, "underline") orelse false,
                .undercurl = mapGetBool(m, "undercurl") orelse false,
                .underdouble = mapGetBool(m, "underdouble") orelse false,
                .underdotted = mapGetBool(m, "underdotted") orelse false,
                .underdashed = mapGetBool(m, "underdashed") orelse false,
                .overline = mapGetBool(m, "overline") orelse false,
                .has_url = (mapGetStr(m, "url") != null),
            };
        }

        // ext_hlstate's fourth element: the groups this attribute
        // id was composed from, innermost last. `hi_name` is the
        // syntax group, `ui_name` the builtin the UI knows it by;
        // record both, because a user names either one. Decoded
        // into the batch arena first so the attribute and its
        // names are published as one step.
        var names: []const []const u8 = &.{};
        if (t.len >= 4 and t[3] == .arr) {
            const buf = try arena.alloc([]const u8, 2 * t[3].arr.len);
            var n: usize = 0;
            for (t[3].arr) |iv| {
                if (iv != .map) continue;
                if (mapGetStr(iv.map, "hi_name")) |s| {
                    buf[n] = s;
                    n += 1;
                }
                if (mapGetStr(iv.map, "ui_name")) |s| {
                    buf[n] = s;
                    n += 1;
                }
            }
            names = buf[0..n];
        }

        try hl.defineWithNames(id_u32, attr, names);
    }
}

fn onHlGroupSet(
    hl: *Highlights,
    tuples: []mp.Value,
) !void {
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < 2) continue;
        if (t[0] != .str or t[1] != .int) continue;

        const group_name = t[0].str;
        const hl_id_u32: u32 = checkedU32(t[1].int) orelse continue;
        try hl.setGroup(group_name, hl_id_u32);
    }
}

fn onDefaultColorsSet(
    hl: *Highlights,
    tuples: []mp.Value,
    opt_ctx: anytype,
    default_colors_fn: ?*const fn (ctx: @TypeOf(opt_ctx), fg: u32, bg: u32) anyerror!void,
) !void {
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < 2) continue;

        const fg = if (t[0] == .int) toRgbOpt(t[0].int) else null;
        const bg = if (t[1] == .int) toRgbOpt(t[1].int) else null;
        const sp = if (t.len >= 3 and t[2] == .int) toRgbOpt(t[2].int) else null;
        hl.setDefaults(fg, bg, sp);

        if (default_colors_fn) |dcf| {
            try dcf(opt_ctx, fg orelse 0xFFFFFFFF, bg orelse 0xFFFFFFFF);
        }
    }
}

fn onOptionSet(
    grid: *Grid,
    arena: std.mem.Allocator,
    log: *Logger,
    tuples: []mp.Value,
    opt_ctx: anytype,
    guifont_fn: *const fn (ctx: @TypeOf(opt_ctx), font: []const u8) anyerror!void,
    linespace_ctx: anytype,
    linespace_fn: *const fn (ctx: @TypeOf(linespace_ctx), px: i32) anyerror!void,
) !void {
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < 2) continue;
        if (t[0] != .str) continue;

        const opt_name = t[0].str;
        // Per-option timing. option_set fires rarely (startup + :set)
        // so per-call logging is acceptable. The aggregate redraw_event
        // line shows option_set as a 57ms outlier; this breakdown
        // points at the specific option doing the heavy lifting
        // (typically guifont triggers atlas reset + font rebuild).
        const log_on_opt = log.cb != null;
        const t_opt_start: i128 = if (log_on_opt) clock.nowNs() else 0;
        defer if (log_on_opt) {
            const dt_us: i64 = @intCast(@divTrunc(@max(0, clock.nowNs() - t_opt_start), 1000));
            log.write("[perf] option_set name={s} us={d}\n", .{ opt_name, dt_us });
        };

        // switch (t[1]) {
        //     .str => {
        //         const v = t[1].str;
        //         const n = @min(v.len, 120);
        //         log.write("option_set {s} = '{s}' (len={d})\n", .{ opt_name, v[0..n], v.len });
        //     },
        //     .int => log.write("option_set {s} = {d}\n", .{ opt_name, t[1].int }),
        //     .bool => log.write("option_set {s} = {any}\n", .{ opt_name, t[1].bool }),
        //     .nil => log.write("option_set {s} = nil\n", .{ opt_name }),
        //     else => log.write("option_set {s} = <{s}>\n", .{ opt_name, @tagName(t[1]) }),
        // }

        if (std.mem.eql(u8, opt_name, "guifont")) {
            if (t[1] != .str) {
                if (log.cb != null) log.write("guifont option_set had non-string value tag={s}\n", .{@tagName(t[1])});
                continue;
            }

            const raw = t[1].str;

            if (std.mem.eql(u8, raw, "*")) {
                if (log.cb != null) log.write("guifont: request picker '*'\n", .{});
                try guifont_fn(opt_ctx, raw);
                continue;
            }

            if (raw.len == 0) {
                if (log.cb != null) log.write("guifont: empty -> notify frontend\n", .{});
                // Notify frontend with empty name and size 0 - it will use config/OS default for both.
                const msg = try std.fmt.allocPrint(arena, "\t0", .{});
                try guifont_fn(opt_ctx, msg);
                continue;
            }

            const list = try parseGuiFontList(arena, raw);
            if (log.cb != null) log.write("guifont: {d} candidate(s)\n", .{list.items.len});

            // The frontend tries each entry in order and uses the first
            // loadable font.
            const combined = try resolveGuiFontList(arena, raw);
            if (log.cb != null) log.write("guifont resolved: '{s}'\n", .{combined});
            try guifont_fn(opt_ctx, combined);
        }

        if (std.mem.eql(u8, opt_name, "mousemoveevent")) {
            // A UI option (options.lua redraw 'ui_option'), so every change
            // reaches the UI here; a non-Boolean value is malformed.
            if (t[1] != .bool) continue;
            grid.mouse_move_event.store(t[1].bool, .release);
            continue;
        }

        if (std.mem.eql(u8, opt_name, "linespace")) {
            // Neovim sends integer pixels.
            // Default is 0 (no extra leading).
            var px_i32: i32 = 0;

            switch (t[1]) {
                .int => {
                    px_i32 = linespacePxFromWire(t[1].int);
                },
                .nil => {
                    px_i32 = 0;
                },
                else => {
                    if (log.cb != null) log.write("linespace option_set had non-int value tag={s}\n", .{@tagName(t[1])});
                    continue;
                },
            }

            try linespace_fn(linespace_ctx, px_i32);
        }
    }
}

fn onModeInfoSet(
    grid: *Grid,
    log: *Logger,
    tuples: []mp.Value,
) !void {
    // ["mode_info_set", cursor_style_enabled, mode_info]
    var table_applied = false;
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < 2 or t[1] != .arr) continue;
        // The spec types cursor_style_enabled as a Boolean; a
        // tuple that breaks that is malformed, not "false".
        if (t[0] != .bool) {
            if (log.cb != null) log.write("mode_info_set: cursor_style_enabled is not a bool, tuple dropped\n", .{});
            continue;
        }
        const arr = t[1].arr;

        // Neovim sends SHAPE_IDX_COUNT (18) entries; the cap only
        // keeps a broken server from sizing a long-lived table.
        const modes = arr[0..@min(arr.len, max_mode_infos)];
        try grid.mode_infos.ensureTotalCapacity(grid.alloc, modes.len);

        grid.cursor_style_enabled = t[0].bool;
        grid.mode_infos.clearRetainingCapacity();

        for (modes, 0..) |mv, mode_idx| {
            if (mv != .map and log.cb != null) {
                log.write("  parse mode[{d}]: NOT a map!\n", .{mode_idx});
            }
            grid.mode_infos.appendAssumeCapacity(if (mv == .map) decodeModeInfo(mv.map) else .{});
        }
        table_applied = true;

        // Debug log: mode_info_set processed
        if (log.cb != null) {
            log.write("mode_info_set: enabled={} mode_count={d}\n", .{
                grid.cursor_style_enabled,
                grid.mode_infos.items.len,
            });
            for (grid.mode_infos.items, 0..) |mi2, i| {
                log.write("  mode[{d}]: shape={s} cell_pct={d} attr_id={d}\n", .{
                    i,
                    @tagName(mi2.shape),
                    mi2.cell_percentage,
                    mi2.attr_id,
                });
            }
        }
    }
    // The table just changed under the current mode (`:set guicursor`).
    // Neovim sends no mode_change for it, so re-resolve the live style
    // here or the cursor keeps its old shape until the mode changes.
    if (table_applied) {
        applyModeInfo(grid, grid.current_mode_idx);
        grid.cursor_rev +%= 1;
    }
}

fn onModeChange(
    grid: *Grid,
    log: *Logger,
    tuples: []mp.Value,
) !void {
    // ["mode_change", mode, mode_idx]
    var mode_applied = false;
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < 2) continue;
        if (t[1] != .int) continue;

        const idx64 = t[1].int;
        if (idx64 < 0) continue;
        const idx = std.math.cast(usize, idx64) orelse continue;

        grid.current_mode_idx = idx;
        mode_applied = true;

        applyModeInfo(grid, idx);

        // Debug log: mode_change processed
        if (log.cb != null) {
            log.write("mode_change: idx={d} cursor_style_enabled={} shape={s} cell_pct={d} blink=({d},{d},{d})\n", .{
                idx,
                grid.cursor_style_enabled,
                @tagName(grid.cursor_shape),
                grid.cursor_cell_percentage,
                grid.cursor_blink_wait_ms,
                grid.cursor_blink_on_ms,
                grid.cursor_blink_off_ms,
            });
        }

        // Whether the mode being left is insert-like, read before
        // the name is overwritten below.
        const was_insert_mode = showmodeModeKeepsStatus(grid.current_mode_name[0]);

        // Store mode name for external queries (e.g., terminal mode detection)
        if (t[0] == .str) {
            const mode_str = t[0].str;
            // Copy mode name to fixed buffer (null-terminated)
            const copy_len = @min(mode_str.len, grid.current_mode_name.len - 1);
            @memcpy(grid.current_mode_name[0..copy_len], mode_str[0..copy_len]);
            grid.current_mode_name[copy_len] = 0; // null terminate
        }

        // Clear showmode when exiting insert/replace mode:
        // Neovim doesn't always send an empty msg_showmode then.
        // Only on that exit, and only when this batch sent no
        // msg_showmode of its own: every other mode change cleared
        // it, which wiped "-- VISUAL --" and "recording @q" that
        // arrived just before in the same batch.
        if (t[0] == .str) {
            const mode_str = t[0].str;
            const is_insert_mode = mode_str.len > 0 and showmodeModeKeepsStatus(mode_str[0]);
            const showmode = &grid.message_state.status_content[grid_mod.StatusChannel.showmode.index()];
            if (was_insert_mode and !is_insert_mode and !grid.showmode_set_since_flush and showmode.items.len > 0) {
                // Clear showmode content
                try grid.setMsgStatus(.showmode, &.{});
                if (log.cb != null) log.write("mode_change: cleared showmode (mode={s})\n", .{mode_str});
            }
        }
    }
    // Request IME off on any mode change (config check done by nvim_core).
    // A batch with no well-formed tuple changed no mode.
    if (mode_applied) {
        grid.ime_off_requested = true;
        grid.cursor_rev +%= 1;
    }
}

fn onGridLine(
    grid: *Grid,
    log: *Logger,
    tuples: []mp.Value,
    log_on_batch: bool,
    grid_line_tuple_total: *u32,
    grid_line_cells_total: *u64,
) !void {
    if (log_on_batch) grid_line_tuple_total.* +%= @intCast(tuples.len);
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < 5) continue;
        if (t[0] != .int or t[1] != .int or t[2] != .int) continue;
        if (t[3] != .arr) continue;

        const grid_id = checkedGridId(t[0].int) orelse continue;

        if (log.cb != null and grid.input_trace_seq != 0 and grid.input_trace_first_grid_event_logged_seq != grid.input_trace_seq) {
            const now_ns = clock.nowNs();
            const delta_us: i64 = @intCast(@divTrunc(@max(@as(i128, 0), now_ns - @as(i128, grid.input_trace_sent_ns)), 1000));
            log.write("[perf_input] seq={d} stage=grid_line delta_us={d} grid={d} row={d}\n", .{
                grid.input_trace_seq, delta_us, grid_id, t[1].int,
            });
            grid.input_trace_first_grid_event_logged_seq = grid.input_trace_seq;
        }

        const row = checkedU32(t[1].int) orelse continue;
        var col = checkedU32(t[2].int) orelse continue;
        // Start of the span this tuple writes, for the cell-age
        // stamp below (col advances as cells are written), and
        // the bounds of the cells whose CONTENT actually changed
        // within it. Neovim rewrites cells it did not change —
        // a backspace at end of line can resend the whole tail
        // — and only real changes are edits.
        const stamp_col_start = col;
        var changed_lo: u32 = std.math.maxInt(u32);
        var changed_hi: u32 = 0;

        // Update order (existing behavior)
        grid.noteGridLine(grid_id);

        const cells = t[3].arr;

        // Resolved once per grid_line tuple (grid_id is constant within
        // it); used by the repeat clamp below. A per-cell sub_grids
        // lookup here would be a hash probe on the grid_line hot path.
        const tuple_buf = grid.bufFor(grid_id);
        const grid_cols: u32 = if (tuple_buf) |buf| buf.cols else blk: {
            // Neovim always sends grid_resize first; every cell is dropped.
            if (log.cb != null) log.write("grid_line to grid {d} before its grid_resize\n", .{grid_id});
            break :blk 0;
        };
        // Also per tuple: whether the grid reaches a surface, and whether it
        // holds overflow clusters a plain cell write could have to replace.
        const grid_shown = grid.gridShown(grid_id);
        var grid_has_overflow = grid.overflowCountForGrid(grid_id) != 0;

        // "hl" is a state that persists across cell tuples within THIS grid_line event.
        // - If hl is omitted, keep previous hl value.
        // - If hl == -1, inherit from left cell at write time (except col==0).
        //
        // NOTE:
        // Neovim help says the first cell in the event always includes hl_id, but we still
        // implement the state machine safely.
        var hl_state: i64 = 0;

        for (cells) |cellv| {
            if (cellv != .arr) continue;
            const c = cellv.arr;
            if (c.len < 1 or c[0] != .str) continue;

            // Extract all codepoints from the cell string.
            // If >1 codepoint (e.g., U+26A0 + U+FE0F), extras go to overflow map.
            var cp_buf: [16]u32 = undefined;
            const extracted = extractCellCodepoints(c[0].str, &cp_buf);
            const cp_count = extracted.count;
            if (extracted.replaced_oversized) {
                log.write("[redraw] oversized grid_line cluster grid={d} row={d} col={d} bytes={d}; using U+FFFD\n", .{
                    grid_id, row, col, c[0].str.len,
                });
            }
            const cp = cp_buf[0];
            const has_overflow = cp_count > 1;

            // Update hl_state only when provided.
            if (c.len >= 2 and c[1] == .int) {
                hl_state = c[1].int; // may be -1
            }

            // repeat:
            // - If not present: 1
            // - If present and == 0: write NOTHING (this is important; do not treat as 1)
            // - If present and > 0: repeat times
            var repeat: u32 = 1;
            if (c.len >= 3 and c[2] == .int) {
                const r64 = c[2].int;
                if (r64 <= 0) {
                    // repeat==0 => no-op; repeat<0 => treat as no-op as well
                    continue;
                }
                repeat = checkedU32(r64) orelse continue;
            }

            // Always clamp, including an omitted or malformed
            // repeat which defaults to one. Keeping this outside
            // the optional repeat branch also rejects col >= cols
            // before col += 1 can overflow.
            repeat = clampGridLineRepeat(col, grid_cols, repeat);
            if (repeat == 0) continue;

            if (log_on_batch) grid_line_cells_total.* +%= repeat;
            var i: u32 = 0;
            while (i < repeat) : (i += 1) {
                var hl_to_use: u32 = 0;

                // goneovim-compatible behavior:
                // if hl != -1 OR col == 0 -> use hl
                // else -> inherit from left cell
                if (hl_state != -1 or col == 0) {
                    if (hl_state >= 0) {
                        // A malformed/malicious redraw event can carry an
                        // hl_id beyond u32; a raw @intCast would panic the
                        // render thread. Out-of-range ids fall back to 0
                        // (default hl) — the hl table is u32-keyed anyway.
                        hl_to_use = std.math.cast(u32, hl_state) orelse 0;
                    } else {
                        // hl_state can be -1 here only when col==0; treat as 0.
                        hl_to_use = 0;
                    }
                } else {
                    // hl_state == -1 and col > 0 -> inherit from left cell
                    // repeat was clamped against grid_cols, so the buffer exists.
                    hl_to_use = tuple_buf.?.getCell(row, col - 1).hl;
                }

                if (grid.shader_inputs_enabled) {
                    // Glyph identity only, not the highlight: a
                    // cell that keeps its character but changes
                    // attributes is the same glyph re-styled —
                    // an IME preedit committed with Enter swaps
                    // the underlined preedit hl for the normal
                    // one, and that must not read as typing the
                    // text a second time.
                    const was = tuple_buf.?.getCell(row, col);
                    if (was.cp != cp) {
                        changed_lo = @min(changed_lo, col);
                        changed_hi = @max(changed_hi, col + 1);
                    }
                }

                if (has_overflow or grid_has_overflow) {
                    try grid.putCellGridCluster(
                        grid_id,
                        row,
                        col,
                        cp,
                        hl_to_use,
                        if (has_overflow) cp_buf[1..cp_count] else &.{},
                    );
                    grid_has_overflow = grid.overflowCountForGrid(grid_id) != 0;
                } else {
                    grid.putCellResolved(tuple_buf.?, grid_id, grid_shown, row, col, cp, hl_to_use);
                }

                col += 1;
            }
        }

        // Cell-age stamp for the iCellAge shader input. Gates, in
        // order: the frontend asked for the data; this is a grid
        // with a known screen position; and the tuple did not
        // rewrite the whole row. The MODE gate is not applied:
        // Neovim may order the `mode_change` to Insert AFTER the
        // `grid_line` carrying the first typed character in the
        // same batch, and gating on the mode here silently dropped
        // that first keystroke.
        //
        // The full-row check is what keeps wrap reflow, `:s`, and
        // scrolls that arrive as grid_line (smoothscroll, wrapped
        // lines) from stamping — those rewrite every column, while
        // typing touches a handful. Grid.stampEditedCells applies
        // the remaining flush-level bulk guard.
        if (grid.shader_inputs_enabled) {
            // Where this grid's cells live. Grid 1 IS the main
            // window's screen; under ext_multigrid a composited
            // float is a sub-grid whose screen origin comes from
            // win_pos, and it stamps the main window's texture at
            // that offset. An EXTERNAL window (win_external_pos)
            // has its own cell-age texture, indexed by its own
            // grid coordinates, so it stamps under its grid id
            // with a zero origin. A sub-grid with neither is not
            // on any screen and stamps nothing.
            const is_external = grid_id != 1 and grid.external_grids.contains(grid_id);
            const stamp_grid: i64 = if (is_external) grid_id else 1;
            // A composited grid in its own font has cells off the global
            // lattice the main texture is indexed by: no screen cell.
            const origin: ?grid_mod.GridPos = if (grid_id == 1 or is_external)
                grid_mod.GridPos{ .row = 0, .col = 0 }
            else if (grid.grid_fonts.contains(grid_id))
                null
            else
                grid.win_pos.get(grid_id);

            if (origin) |o| {
                // Saturating adds throughout. `row` only passed
                // checkedU32 (it is bounds-checked against the
                // grid where cells are WRITTEN, not here), and a
                // win_pos origin is equally unvalidated, so a
                // wrapping `row + o.row` would land a hostile row
                // on top of a real one — and panic in a safe
                // build before it got the chance. Saturation puts
                // the value nowhere near a cursor row, so the
                // guard below rejects it.
                const screen_row = row +| o.row;
                const written = col - stamp_col_start;
                const changed: u32 = if (changed_hi > changed_lo) changed_hi - changed_lo else 0;
                // The cursor's row in the same coordinate space
                // as screen_row: an external grid's cursor counts
                // only when the cursor is ON that grid; on the
                // main screen a cursor inside a composited float
                // is offset by that float's win_pos.
                const cursor_row_here: ?u32 = if (is_external)
                    (if (grid.cursor_grid == grid_id) grid.cursor_row else null)
                else if (grid.cursor_grid == 1)
                    grid.cursor_row
                else if (grid.win_pos.get(grid.cursor_grid)) |cp|
                    grid.cursor_row +| cp.row
                else
                    null;
                // Only the cursor's row and its neighbours are an
                // edit. Everything else a keystroke repaints —
                // the showmode line, the ruler, a statusline —
                // is bookkeeping: it neither stamps nor turns
                // the flush into a bulk repaint. Without this a
                // plain `a` produced three touched rows (edit,
                // showmode, ruler) and the row guard cleared the
                // very keystroke that entered Insert mode.
                const near_cursor = if (cursor_row_here) |cr|
                    screen_row +| 1 >= cr and screen_row <= cr +| 1
                else
                    false;
                if (written > 0 and near_cursor) {
                    // "Full-row rewrite" is judged by what CHANGED,
                    // not by what was sent: Neovim resends the
                    // whole row for an insert at column 0 or on a
                    // short line (every line of a small float),
                    // and judging by `written` there turned one
                    // typed glyph into a bulk repaint with no
                    // smoke. A span of changed glyphs wider than
                    // half the row is a reflow/scroll/substitute.
                    if (grid_cols > 0 and changed *| 2 > grid_cols) {
                        grid.markCellStampBulk();
                    } else if (changed > 0) {
                        // Stamp only the cells that changed, so
                        // untouched glyphs in a resent tail get
                        // no halo — the demo shows none on
                        // standing text.
                        const stamped_before = grid.cell_stamp_count;
                        grid.stampEditedCells(
                            stamp_grid,
                            screen_row,
                            changed_lo +| o.col,
                            changed,
                        );
                        // A window with a shader chain has its own
                        // cell-age texture, in its own cells.
                        if (grid.shader_chain_win_count != 0 and
                            grid.cell_stamp_count > stamped_before and
                            !grid.isSurfaceRoot(grid_id) and
                            grid.hasShaderChain(grid_id))
                        {
                            grid.stampShaderChainGridCells(grid_id, row, changed_lo, changed);
                        }
                    }
                }
            }
        }
    }
}

fn onCmdlineShow(
    grid: *Grid,
    arena: std.mem.Allocator,
    log: *Logger,
    tuples: []mp.Value,
) !void {
    // cmdline_show: [[content, pos, firstc, prompt, indent, level, hl_id], ...]
    // content is array of [attr, text, hl_id] tuples
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < 5) continue;

        // Parse content (array of [attrs, text] or [attrs, text, hl_id])
        var chunks: std.ArrayListUnmanaged(CmdlineChunk) = .empty;
        if (t[0] == .arr) {
            try appendContentChunks(CmdlineChunk, arena, &chunks, t[0].arr, true);
        }

        const pos = argU32(t[1], 0);
        const firstc: u8 = if (t[2] == .str and t[2].str.len > 0) t[2].str[0] else 0;
        const prompt: []const u8 = if (t[3] == .str) t[3].str else "";
        const indent = argU32(t[4], 0);
        const level: u32 = if (t.len > 5) cmdlineLevel(t[5]) else 1;
        const prompt_hl_id: u32 = if (t.len > 6) argU32(t[6], 0) else 0;

        try grid.setCmdlineShow(chunks.items, pos, firstc, prompt, indent, level, prompt_hl_id);
        if (log.cb != null) log.write("cmdline_show pos={d} firstc={c} level={d}\n", .{ pos, firstc, level });
    }
}

fn onCmdlineHide(
    grid: *Grid,
    log: *Logger,
    tuples: []mp.Value,
) !void {
    // cmdline_hide: [[level], ...] or [level, abort]
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;

        const level: u32 = if (t.len >= 1) cmdlineLevel(t[0]) else 1;

        grid.setCmdlineHide(level);
        if (log.cb != null) log.write("cmdline_hide level={d}\n", .{level});
    }
}

fn onCmdlinePos(
    grid: *Grid,
    log: *Logger,
    tuples: []mp.Value,
) !void {
    // cmdline_pos: [[pos, level], ...]
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < 2) continue;
        if (t[0] != .int or t[1] != .int) continue;

        const pos: u32 = checkedU32(t[0].int) orelse 0;
        const level = cmdlineLevel(t[1]);

        grid.setCmdlinePos(pos, level);
        if (log.cb != null) log.write("cmdline_pos pos={d} level={d}\n", .{ pos, level });
    }
}

fn onCmdlineSpecialChar(
    grid: *Grid,
    log: *Logger,
    tuples: []mp.Value,
) !void {
    // cmdline_special_char: [[c, shift, level], ...]
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < 3) continue;

        const c: []const u8 = if (t[0] == .str) t[0].str else "";
        const shift: bool = if (t[1] == .bool) t[1].bool else false;
        const level = cmdlineLevel(t[2]);

        grid.setCmdlineSpecialChar(c, shift, level);
        if (log.cb != null) {
            log.write("cmdline_special_char c=\"{s}\" len={d} shift={} level={d}\n", .{ c, c.len, shift, level });
            // Log bytes for debugging
            if (c.len > 0) {
                log.write("cmdline_special_char bytes: ", .{});
                for (c) |b| {
                    log.write("0x{x:0>2} ", .{b});
                }
                log.write("\n", .{});
            }
        }
    }
}

fn onCmdlineBlockShow(
    grid: *Grid,
    arena: std.mem.Allocator,
    log: *Logger,
    tuples: []mp.Value,
) !void {
    // cmdline_block_show: [[lines], ...]
    // lines is array of arrays of [attrs, text] tuples (same format as cmdline content)
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < 1) continue;
        if (t[0] != .arr) continue;

        var lines: std.ArrayListUnmanaged([]const CmdlineChunk) = .empty;
        for (t[0].arr) |line_v| {
            if (line_v != .arr) continue;
            var line_chunks: std.ArrayListUnmanaged(CmdlineChunk) = .empty;
            try appendContentChunks(CmdlineChunk, arena, &line_chunks, line_v.arr, true);
            try lines.append(arena, line_chunks.items);
        }

        try grid.setCmdlineBlockShow(lines.items);
        if (log.cb != null) log.write("cmdline_block_show lines={d}\n", .{lines.items.len});
    }
}

fn onCmdlineBlockAppend(
    grid: *Grid,
    arena: std.mem.Allocator,
    log: *Logger,
    tuples: []mp.Value,
) !void {
    // cmdline_block_append: [[line], ...]
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < 1) continue;
        if (t[0] != .arr) continue;

        var line_chunks: std.ArrayListUnmanaged(CmdlineChunk) = .empty;
        try appendContentChunks(CmdlineChunk, arena, &line_chunks, t[0].arr, true);

        try grid.appendCmdlineBlock(line_chunks.items);
        if (log.cb != null) log.write("cmdline_block_append\n", .{});
    }
}

fn onPopupmenuShow(
    grid: *Grid,
    arena: std.mem.Allocator,
    log: *Logger,
    tuples: []mp.Value,
) !void {
    // popupmenu_show: [[items, selected, row, col, grid], ...]
    // items: [[word, kind, menu, info], ...]
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < 5) continue;

        // Parse items array
        var items: std.ArrayListUnmanaged(PopupmenuItem) = .empty;
        if (t[0] == .arr) {
            for (t[0].arr) |item_v| {
                if (item_v != .arr) continue;
                const item = item_v.arr;
                // Each item is [word, kind, menu, info]
                const word: []const u8 = if (item.len > 0 and item[0] == .str) item[0].str else "";
                const kind: []const u8 = if (item.len > 1 and item[1] == .str) item[1].str else "";
                const menu: []const u8 = if (item.len > 2 and item[2] == .str) item[2].str else "";
                const info: []const u8 = if (item.len > 3 and item[3] == .str) item[3].str else "";

                try items.append(arena, PopupmenuItem{
                    .word = word,
                    .kind = kind,
                    .menu = menu,
                    .info = info,
                });
            }
        }

        const selected = argI32(t[1], -1);
        const row = argI32(t[2], 0);
        const col = argI32(t[3], 0);
        const raw_grid_id: i64 = if (t[4] == .int) t[4].int else 1;
        // -1 is the documented ext_cmdline anchor sentinel. All
        // real Neovim grid handles must fit the Metal i32 domain.
        const grid_id = if (raw_grid_id == -1)
            raw_grid_id
        else
            checkedGridId(raw_grid_id) orelse continue;

        try grid.setPopupmenuShow(items.items, selected, row, col, grid_id);
        if (log.cb != null) log.write("popupmenu_show items={d} selected={d} row={d} col={d} grid={d}\n", .{ items.items.len, selected, row, col, grid_id });
    }
}

fn onPopupmenuSelect(
    grid: *Grid,
    log: *Logger,
    tuples: []mp.Value,
) !void {
    // popupmenu_select: [[selected], ...]
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < 1) continue;

        const selected = argI32(t[0], -1);
        grid.setPopupmenuSelect(selected);
        if (log.cb != null) log.write("popupmenu_select selected={d}\n", .{selected});
    }
}

fn onTablineUpdate(
    grid: *Grid,
    arena: std.mem.Allocator,
    log: *Logger,
    tuples: []mp.Value,
) !void {
    // tabline_update: [[curtab, tabs, curbuf, buffers], ...]
    // tabs: [{tab: Integer, name: String}, ...]
    // buffers: [{buffer: Integer, name: String}, ...]
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < 4) continue;

        // curtab can be int or ext type
        const curtab: i64 = if (t[0] == .int) t[0].int else if (t[0] == .ext) parseExtHandle(t[0].ext) else 0;

        // Parse tabs array
        var tabs: std.ArrayListUnmanaged(TabEntry) = .empty;
        if (t[1] == .arr) {
            for (t[1].arr) |tab_v| {
                if (tab_v != .map) continue;
                const tab_map = tab_v.map;
                var tab_handle: i64 = 0;
                var tab_name: []const u8 = "";
                var tab_chunks: std.ArrayListUnmanaged(grid_mod.TabChunk) = .empty;
                for (tab_map) |pair| {
                    if (pair.key == .str) {
                        if (std.mem.eql(u8, pair.key.str, "tab")) {
                            tab_handle = if (pair.val == .int) pair.val.int else if (pair.val == .ext) parseExtHandle(pair.val.ext) else 0;
                        } else if (std.mem.eql(u8, pair.key.str, "name")) {
                            tab_name = if (pair.val == .str) pair.val.str else "";
                        } else if (std.mem.eql(u8, pair.key.str, "name_chunks") and pair.val == .arr) {
                            // [[attr_id, text, hl_id], ...]; hl_id (the raw syntax id) is not read.
                            // A chunk that is not [int, str, ...] is dropped, the rest kept.
                            for (pair.val.arr) |chunk_v| {
                                if (chunk_v != .arr) continue;
                                const chunk = chunk_v.arr;
                                if (chunk.len < 2 or chunk[0] != .int or chunk[1] != .str) continue;
                                const attr_id = checkedU32(chunk[0].int) orelse continue;
                                try tab_chunks.append(arena, .{ .attr_id = attr_id, .text = chunk[1].str });
                            }
                        }
                    }
                }
                try tabs.append(arena, TabEntry{
                    .tab_handle = tab_handle,
                    .name = tab_name,
                    .chunks = tab_chunks.items,
                });
            }
        }

        // curbuf can be int or ext type
        const curbuf: i64 = if (t[2] == .int) t[2].int else if (t[2] == .ext) parseExtHandle(t[2].ext) else 0;

        // Parse buffers array
        var buffers: std.ArrayListUnmanaged(BufferEntry) = .empty;
        if (t[3] == .arr) {
            for (t[3].arr) |buf_v| {
                if (buf_v != .map) continue;
                const buf_map = buf_v.map;
                var buffer_handle: i64 = 0;
                var buf_name: []const u8 = "";
                for (buf_map) |pair| {
                    if (pair.key == .str) {
                        if (std.mem.eql(u8, pair.key.str, "buffer")) {
                            buffer_handle = if (pair.val == .int) pair.val.int else if (pair.val == .ext) parseExtHandle(pair.val.ext) else 0;
                        } else if (std.mem.eql(u8, pair.key.str, "name")) {
                            buf_name = if (pair.val == .str) pair.val.str else "";
                        }
                    }
                }
                try buffers.append(arena, BufferEntry{
                    .buffer_handle = buffer_handle,
                    .name = buf_name,
                });
            }
        }

        try grid.setTablineUpdate(curtab, tabs.items, curbuf, buffers.items);
        if (log.cb != null) log.write("tabline_update curtab={d} tabs={d} curbuf={d} buffers={d}\n", .{ curtab, tabs.items.len, curbuf, buffers.items.len });
    }
}

fn onMsgShow(
    grid: *Grid,
    arena: std.mem.Allocator,
    log: *Logger,
    tuples: []mp.Value,
) !void {
    // msg_show: [[kind, content, replace_last, history, append, msg_id], ...]
    // content: [[attr_id, text_chunk, hl_id], ...]
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;
        if (t.len < 2) continue;

        const kind: []const u8 = if (t[0] == .str) t[0].str else "";

        // Parse content array
        var chunks: std.ArrayListUnmanaged(MsgChunk) = .empty;
        if (t[1] == .arr) {
            try appendContentChunks(MsgChunk, arena, &chunks, t[1].arr, false);
        }

        const replace_last: bool = if (t.len > 2 and t[2] == .bool) t[2].bool else false;
        const history: bool = if (t.len > 3 and t[3] == .bool) t[3].bool else false;
        const append_flag: bool = if (t.len > 4 and t[4] == .bool) t[4].bool else false;
        const msg_id: i64 = if (t.len > 5) msgIdFromValue(t[5]) else 0;

        try grid.setMsgShow(kind, chunks.items, replace_last, history, append_flag, msg_id);
        if (log.cb != null) log.write("msg_show kind={s} chunks={d} replace_last={} history={} append={} msg_id={d}\n", .{ kind, chunks.items.len, replace_last, history, append_flag, msg_id });
    }
}

fn onMsgStatus(
    grid: *Grid,
    arena: std.mem.Allocator,
    log: *Logger,
    tuples: []mp.Value,
    ev_tag: RedrawEvent,
) !void {
    // All three carry the same payload shape: [[content], ...]
    // Spelled out rather than defaulting the last one: a silent
    // misroute here would render the ruler as the mode indicator,
    // and nothing downstream could tell.
    const channel: grid_mod.StatusChannel = switch (ev_tag) {
        .msg_showmode => .showmode,
        .msg_showcmd => .showcmd,
        .msg_ruler => .ruler,
        else => unreachable, // the arm above admits only these three
    };
    for (tuples) |tv| {
        if (tv != .arr) continue;
        const t = tv.arr;

        var chunks: std.ArrayListUnmanaged(MsgChunk) = .empty;
        if (t.len > 0 and t[0] == .arr) {
            try appendContentChunks(MsgChunk, arena, &chunks, t[0].arr, false);
        }
        try grid.setMsgStatus(channel, chunks.items);
        if (channel == .showmode) grid.showmode_set_since_flush = true;
        if (log.cb != null) log.write("{s} chunks={d}\n", .{ @tagName(ev_tag), chunks.items.len });
    }
}

fn onMsgHistoryShow(
    grid: *Grid,
    arena: std.mem.Allocator,
    log: *Logger,
    tuples: []mp.Value,
) !void {
    // msg_history_show: [[entries, prev_cmd], ...]
    // entries: [[kind, content, append], ...]
    // content: [[hl_id, text], ...]
    if (log.cb != null) log.write("msg_history_show: tuples.len={d}\n", .{tuples.len});
    for (tuples, 0..) |tv, ti| {
        if (log.cb != null) log.write("  tuple[{d}] type={s}\n", .{ ti, @tagName(tv) });
        if (tv != .arr) continue;
        const t = tv.arr;
        if (log.cb != null) log.write("  tuple[{d}].len={d}\n", .{ ti, t.len });
        if (t.len < 1) continue;

        if (log.cb != null) log.write("  t[0] type={s}\n", .{@tagName(t[0])});

        // Parse entries array
        var entries: std.ArrayListUnmanaged(grid_mod.MsgHistoryEntry) = .empty;
        if (t[0] == .arr) {
            if (log.cb != null) log.write("  t[0].arr.len={d}\n", .{t[0].arr.len});
            for (t[0].arr, 0..) |entry_v, ei| {
                if (log.cb != null) log.write("    entry[{d}] type={s}\n", .{ ei, @tagName(entry_v) });
                if (entry_v != .arr) continue;
                const entry = entry_v.arr;
                if (log.cb != null) log.write("    entry[{d}].len={d}\n", .{ ei, entry.len });
                // entry: [kind, content] or [kind, content, append]
                if (entry.len < 2) {
                    if (log.cb != null) log.write("    entry[{d}] skipped (len < 2)\n", .{ei});
                    continue;
                }

                const kind: []const u8 = if (entry[0] == .str) entry[0].str else "";

                // Parse content array [[hl_id, text], ...]
                var chunks: std.ArrayListUnmanaged(MsgChunk) = .empty;
                if (entry[1] == .arr) {
                    try appendContentChunks(MsgChunk, arena, &chunks, entry[1].arr, true);
                }

                // append is optional (3rd element)
                const append_flag: bool = if (entry.len > 2 and entry[2] == .bool) entry[2].bool else false;

                try entries.append(arena, grid_mod.MsgHistoryEntry{
                    .kind = kind,
                    .content = chunks,
                    .append = append_flag,
                });
            }
        }

        const prev_cmd: bool = if (t.len > 1 and t[1] == .bool) t[1].bool else false;

        try grid.setMsgHistoryShow(entries.items, prev_cmd);
        if (log.cb != null) log.write("msg_history_show entries={d} prev_cmd={}\n", .{ entries.items.len, prev_cmd });
    }
}

fn onSetTitle(
    log: *Logger,
    tuples: []mp.Value,
    opt_ctx: anytype,
    set_title_fn: ?*const fn (ctx: @TypeOf(opt_ctx), title: []const u8) anyerror!void,
) !void {
    // set_title: [title]
    if (set_title_fn) |fn_ptr| {
        for (tuples) |tv| {
            if (tv != .arr) continue;
            const t = tv.arr;
            if (t.len < 1 or t[0] != .str) continue;

            const title = t[0].str;
            if (log.cb != null) log.write("set_title: {s}\n", .{title});
            try fn_ptr(opt_ctx, title);
        }
    }
}

fn onRestart(
    log: *Logger,
    tuples: []mp.Value,
    opt_ctx: anytype,
    restart_fn: ?*const fn (ctx: @TypeOf(opt_ctx), listen_addr: []const u8, detach: ?bool) anyerror!void,
) !void {
    // restart: [listen_addr, chan_config]
    // Nvim invoked :restart and started a new server. The current
    // channel is about to close; the UI should attach to the new
    // server at listen_addr after the close is observed. chan_config
    // (Neovim 0.12+) carries this channel's `detach`, which the new
    // socket channel does not inherit on its own. Older servers send
    // [listen_addr] alone.
    if (restart_fn) |fn_ptr| {
        for (tuples) |tv| {
            if (tv != .arr) continue;
            const t = tv.arr;
            if (t.len < 1 or t[0] != .str) continue;

            const listen_addr = t[0].str;
            const detach: ?bool = if (t.len > 1 and t[1] == .map) mapGetBool(t[1].map, "detach") else null;
            if (log.cb != null) log.write("restart: listen_addr={s} detach={?}\n", .{ listen_addr, detach });
            try fn_ptr(opt_ctx, listen_addr, detach);
        }
    }
}

fn onConnect(
    log: *Logger,
    tuples: []mp.Value,
    opt_ctx: anytype,
    connect_fn: ?*const fn (ctx: @TypeOf(opt_ctx), server_addr: []const u8) anyerror!void,
) !void {
    // connect: [server_addr]
    // Nvim invoked :connect and detached the current UI. Unlike
    // restart, the old server keeps running headless; the UI
    // should immediately attach to the new server at server_addr.
    // The core's reconnect machinery is identical for both events
    // (only the old-server fate differs, and the UI sees the same
    // channel-close handshake), but the dispatcher routes through
    // a distinct callback so the frontend can tell them apart for
    // logging / UI-hint purposes.
    if (connect_fn) |fn_ptr| {
        for (tuples) |tv| {
            if (tv != .arr) continue;
            const t = tv.arr;
            if (t.len < 1 or t[0] != .str) continue;

            const server_addr = t[0].str;
            if (log.cb != null) log.write("connect: server_addr={s}\n", .{server_addr});
            try fn_ptr(opt_ctx, server_addr);
        }
    }
}

fn onErrorExit(
    log: *Logger,
    tuples: []mp.Value,
    opt_ctx: anytype,
    error_exit_fn: ?*const fn (ctx: @TypeOf(opt_ctx), status: i64) anyerror!void,
) !void {
    // error_exit: [status, addr]
    // The last event on this channel before the server closes it. Status 0
    // is a detach (`:detach`, another UI's `:%detach`, the first half of
    // `:connect`): the server goes on running. A nonzero status precedes the
    // server's own exit. `addr` (where to attach again) is not sent by 0.12.
    if (error_exit_fn) |fn_ptr| {
        for (tuples) |tv| {
            if (tv != .arr) continue;
            const t = tv.arr;
            if (t.len < 1 or t[0] != .int) continue;
            if (log.cb != null) log.write("error_exit: status={d}\n", .{t[0].int});
            try fn_ptr(opt_ctx, t[0].int);
        }
    }
}

fn onFlush(
    grid: *Grid,
    log: *Logger,
    flush_ctx: anytype,
    pre_flush_fn: *const fn (ctx: @TypeOf(flush_ctx)) anyerror!void,
    flush_fn: *const fn (ctx: @TypeOf(flush_ctx), rows: u32, cols: u32) anyerror!void,
) !void {
    grid.showmode_set_since_flush = false;
    if (log.cb != null) log.write("flush rows={d} cols={d}\n", .{ grid.rows, grid.cols });
    if (log.cb != null and grid.input_trace_seq != 0 and grid.input_trace_flush_logged_seq != grid.input_trace_seq) {
        const now_ns = clock.nowNs();
        const delta_us: i64 = @intCast(@divTrunc(@max(@as(i128, 0), now_ns - @as(i128, grid.input_trace_sent_ns)), 1000));
        log.write("[perf_input] seq={d} stage=flush_start delta_us={d} rows={d} cols={d}\n", .{
            grid.input_trace_seq, delta_us, grid.rows, grid.cols,
        });
        grid.input_trace_flush_logged_seq = grid.input_trace_seq;
    }
    // Render-affecting state derived from the completed redraw batch
    // must be applied before the frontend transaction is committed.
    try pre_flush_fn(flush_ctx);
    try flush_fn(flush_ctx, grid.rows, grid.cols);
    // Dirty state (dirty_all, dirty_rows, scroll provenance) is cleared
    // inside onFlush on successful completion. On abort, all state is
    // preserved for the next flush attempt.
}

/// One content chunk. `len` picks how many of [attr_id, text, hl_id] are
/// present, so a caller can build the malformed short chunks the two guard
/// dialects disagree about.
fn testChunk(arena: std.mem.Allocator, attr_id: i64, text: []const u8, len: usize) !mp.Value {
    const chunk = try arena.alloc(mp.Value, len);
    if (len > 0) chunk[0] = .{ .int = attr_id };
    if (len > 1) chunk[1] = .{ .str = text };
    if (len > 2) chunk[2] = .{ .int = 999 }; // raw syntax hl_id; never read
    return .{ .arr = chunk };
}

/// A redraw event is [name, tuple, ...]; the tuples sit directly in the
/// event array, not inside a further array.
fn testEvent(arena: std.mem.Allocator, name: []const u8, tuple: []mp.Value) ![]mp.Value {
    const ev = try arena.alloc(mp.Value, 2);
    ev[0] = .{ .str = name };
    ev[1] = .{ .arr = tuple };
    const events = try arena.alloc(mp.Value, 1);
    events[0] = .{ .arr = ev };
    return events;
}

/// Runs one `restart` event through handleRedraw and reports what the
/// restart callback received.
const RestartProbe = struct {
    calls: u32 = 0,
    addr: []const u8 = "",
    detach: ?bool = null,

    fn onRestart(self: *RestartProbe, listen_addr: []const u8, detach: ?bool) anyerror!void {
        self.calls += 1;
        self.addr = listen_addr;
        self.detach = detach;
    }

    fn run(self: *RestartProbe, grid: *Grid, hl: *Highlights, arena: std.mem.Allocator, tuple: []mp.Value) !void {
        const noop = struct {
            fn preFlush(_: *RestartProbe) anyerror!void {}
            fn flush(_: *RestartProbe, _: u32, _: u32) anyerror!void {}
            fn guifont(_: *RestartProbe, _: []const u8) anyerror!void {}
            fn linespace(_: *RestartProbe, _: i32) anyerror!void {}
        };
        var log = Logger{};
        try handleRedraw(grid, hl, arena, try testEvent(arena, "restart", tuple), &log, self, noop.preFlush, noop.flush, self, noop.guifont, self, noop.linespace, null, null, RestartProbe.onRestart, null, null);
    }
};

// Neovim 0.12 broadcasts `restart` as [listen_addr, chan_config]; the dict
// carries the channel's `detach` so the UI can restore it on the new server
// (api/ui.c remote_ui_restart). Older servers send [listen_addr] alone.
test "a restart event passes the chan_config detach flag, or null without the dict" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var grid = Grid.init(alloc);
    defer grid.deinit();
    var hl = Highlights.init(alloc);
    defer hl.deinit();

    var probe = RestartProbe{};

    const cfg = try arena.alloc(mp.Pair, 1);
    cfg[0] = .{ .key = .{ .str = "detach" }, .val = .{ .bool = false } };
    const with_dict = try arena.alloc(mp.Value, 2);
    with_dict[0] = .{ .str = "/tmp/nvim.sock" };
    with_dict[1] = .{ .map = cfg };
    try probe.run(&grid, &hl, arena, with_dict);
    try std.testing.expectEqual(@as(u32, 1), probe.calls);
    try std.testing.expectEqualStrings("/tmp/nvim.sock", probe.addr);
    try std.testing.expectEqual(@as(?bool, false), probe.detach);

    const bare = try arena.alloc(mp.Value, 1);
    bare[0] = .{ .str = "/tmp/old.sock" };
    try probe.run(&grid, &hl, arena, bare);
    try std.testing.expectEqual(@as(u32, 2), probe.calls);
    try std.testing.expectEqualStrings("/tmp/old.sock", probe.addr);
    try std.testing.expectEqual(@as(?bool, null), probe.detach);

    // A dict without the key is the same as no dict.
    const empty_dict = try arena.alloc(mp.Value, 2);
    empty_dict[0] = .{ .str = "/tmp/x.sock" };
    empty_dict[1] = .{ .map = &[_]mp.Pair{} };
    probe.detach = true;
    try probe.run(&grid, &hl, arena, empty_dict);
    try std.testing.expectEqual(@as(?bool, null), probe.detach);
}

// `error_exit` is [status, addr] on 0.13 and [status] on 0.12; the status is
// what tells a detach (0, the server lives on) from the server's own exit.
test "an error_exit event passes its status with or without the address" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var grid = Grid.init(alloc);
    defer grid.deinit();
    var hl = Highlights.init(alloc);
    defer hl.deinit();

    const Probe = struct {
        calls: u32 = 0,
        status: i64 = -1,

        fn onErrorExit(self: *@This(), status: i64) anyerror!void {
            self.calls += 1;
            self.status = status;
        }
        fn preFlush(_: *@This()) anyerror!void {}
        fn flush(_: *@This(), _: u32, _: u32) anyerror!void {}
        fn guifont(_: *@This(), _: []const u8) anyerror!void {}
        fn linespace(_: *@This(), _: i32) anyerror!void {}
    };
    var probe = Probe{};
    var log = Logger{};

    const with_addr = try arena.alloc(mp.Value, 2);
    with_addr[0] = .{ .int = 0 };
    with_addr[1] = .{ .str = "/tmp/nvim.sock" };
    try handleRedraw(&grid, &hl, arena, try testEvent(arena, "error_exit", with_addr), &log, &probe, Probe.preFlush, Probe.flush, &probe, Probe.guifont, &probe, Probe.linespace, null, null, null, null, Probe.onErrorExit);
    try std.testing.expectEqual(@as(u32, 1), probe.calls);
    try std.testing.expectEqual(@as(i64, 0), probe.status);

    const bare = try arena.alloc(mp.Value, 1);
    bare[0] = .{ .int = 1 };
    try handleRedraw(&grid, &hl, arena, try testEvent(arena, "error_exit", bare), &log, &probe, Probe.preFlush, Probe.flush, &probe, Probe.guifont, &probe, Probe.linespace, null, null, null, null, Probe.onErrorExit);
    try std.testing.expectEqual(@as(u32, 2), probe.calls);
    try std.testing.expectEqual(@as(i64, 1), probe.status);
}

/// cmdline_show tuple: [content, pos, firstc, prompt, indent]
fn testCmdlineShowTuple(arena: std.mem.Allocator, content: []mp.Value) ![]mp.Value {
    const t = try arena.alloc(mp.Value, 5);
    t[0] = .{ .arr = content };
    t[1] = .{ .int = 0 };
    t[2] = .{ .str = ":" };
    t[3] = .{ .str = "" };
    t[4] = .{ .int = 0 };
    return t;
}

/// msg_show tuple: [kind, content]
fn testMsgShowTuple(arena: std.mem.Allocator, kind: []const u8, content: []mp.Value) ![]mp.Value {
    const t = try arena.alloc(mp.Value, 2);
    t[0] = .{ .str = kind };
    t[1] = .{ .arr = content };
    return t;
}

/// msg_history_show tuple: [[[kind, content]], prev_cmd]
fn testHistoryTuple(arena: std.mem.Allocator, content: []mp.Value) ![]mp.Value {
    const entry = try arena.alloc(mp.Value, 2);
    entry[0] = .{ .str = "echo" };
    entry[1] = .{ .arr = content };
    const entries = try arena.alloc(mp.Value, 1);
    entries[0] = .{ .arr = entry };
    const t = try arena.alloc(mp.Value, 2);
    t[0] = .{ .arr = entries };
    t[1] = .{ .bool = false };
    return t;
}

fn testContent(arena: std.mem.Allocator, chunk: mp.Value) ![]mp.Value {
    const content = try arena.alloc(mp.Value, 1);
    content[0] = chunk;
    return content;
}

test "every content-chunk site reads attr_id and text and ignores the third element" {
    // All six sites decode the same wire shape. The highlight comes from
    // chunk[0] (attr_id, the namespace hl_attr_define populates), never from
    // chunk[2] (the raw syntax hl_id), so a well-formed 3-element chunk must
    // land as hl_id 7 and not 999.
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();

    const chunk = try testChunk(arena, 7, "hi", 3);

    // A: cmdline_show
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "cmdline_show", try testCmdlineShowTuple(arena, try testContent(arena, chunk))));
    const cmdline = grid.cmdline_states.getPtr(1).?.content.items;
    try std.testing.expectEqual(@as(usize, 1), cmdline.len);
    try std.testing.expectEqual(@as(u32, 7), cmdline[0].hl_id);
    try std.testing.expectEqualStrings("hi", cmdline[0].text);

    // B: cmdline_block_show — content is one line inside a lines array
    {
        const lines = try arena.alloc(mp.Value, 1);
        lines[0] = .{ .arr = try testContent(arena, chunk) };
        const t = try arena.alloc(mp.Value, 1);
        t[0] = .{ .arr = lines };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "cmdline_block_show", t));
        const block = grid.cmdline_block.lines.items;
        try std.testing.expectEqual(@as(usize, 1), block.len);
        try std.testing.expectEqual(@as(usize, 1), block[0].items.len);
        try std.testing.expectEqual(@as(u32, 7), block[0].items[0].hl_id);
        try std.testing.expectEqualStrings("hi", block[0].items[0].text);
    }

    // C: cmdline_block_append appends a second line
    {
        const t = try arena.alloc(mp.Value, 1);
        t[0] = .{ .arr = try testContent(arena, chunk) };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "cmdline_block_append", t));
        const block = grid.cmdline_block.lines.items;
        try std.testing.expectEqual(@as(usize, 2), block.len);
        try std.testing.expectEqual(@as(u32, 7), block[1].items[0].hl_id);
        try std.testing.expectEqualStrings("hi", block[1].items[0].text);
    }

    // D: msg_show
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_show", try testMsgShowTuple(arena, "echo", try testContent(arena, chunk))));
    const messages = grid.message_state.messages.items;
    try std.testing.expectEqual(@as(usize, 1), messages.len);
    try std.testing.expectEqual(@as(usize, 1), messages[0].content.items.len);
    try std.testing.expectEqual(@as(u32, 7), messages[0].content.items[0].hl_id);
    try std.testing.expectEqualStrings("hi", messages[0].content.items[0].text);

    // E: the three status events share one arm
    {
        const t = try arena.alloc(mp.Value, 1);
        t[0] = .{ .arr = try testContent(arena, chunk) };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_showcmd", t));
        const slot = grid.message_state.status_content[grid_mod.StatusChannel.showcmd.index()];
        try std.testing.expectEqual(@as(usize, 1), slot.items.len);
        try std.testing.expectEqual(@as(u32, 7), slot.items[0].hl_id);
        try std.testing.expectEqualStrings("hi", slot.items[0].text);
    }

    // F: msg_history_show
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_history_show", try testHistoryTuple(arena, try testContent(arena, chunk))));
    const entries = grid.msg_history_state.entries.items;
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqual(@as(usize, 1), entries[0].content.items.len);
    try std.testing.expectEqual(@as(u32, 7), entries[0].content.items[0].hl_id);
    try std.testing.expectEqualStrings("hi", entries[0].content.items[0].text);
}

test "a one-element content chunk is dropped by the cmdline sites and kept by the msg sites" {
    // The two guard dialects disagree only here, and the disagreement is
    // observable: under the msg dialect a content array of one malformed chunk
    // is length 1, so Grid.setMsgShow does not take its "discard empty
    // message" early return and the message becomes visible. Under the cmdline
    // dialect the same input yields length 0 and the event is discarded.
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();

    const short = try testChunk(arena, 5, "", 1);

    // A: dropped
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "cmdline_show", try testCmdlineShowTuple(arena, try testContent(arena, short))));
    try std.testing.expectEqual(@as(usize, 0), grid.cmdline_states.getPtr(1).?.content.items.len);

    // B: the line survives, its chunk does not
    {
        const lines = try arena.alloc(mp.Value, 1);
        lines[0] = .{ .arr = try testContent(arena, short) };
        const t = try arena.alloc(mp.Value, 1);
        t[0] = .{ .arr = lines };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "cmdline_block_show", t));
        try std.testing.expectEqual(@as(usize, 1), grid.cmdline_block.lines.items.len);
        try std.testing.expectEqual(@as(usize, 0), grid.cmdline_block.lines.items[0].items.len);
    }

    // C: dropped
    {
        const t = try arena.alloc(mp.Value, 1);
        t[0] = .{ .arr = try testContent(arena, short) };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "cmdline_block_append", t));
        try std.testing.expectEqual(@as(usize, 0), grid.cmdline_block.lines.items[1].items.len);
    }

    // F: dropped, and the entry itself still lands
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_history_show", try testHistoryTuple(arena, try testContent(arena, short))));
    try std.testing.expectEqual(@as(usize, 1), grid.msg_history_state.entries.items.len);
    try std.testing.expectEqual(@as(usize, 0), grid.msg_history_state.entries.items[0].content.items.len);

    // D: kept — and this is the observable half of the divergence. The chunk
    // reaches setMsgShow as content.len 1, so its "discard empty message"
    // early return does not fire: a Message is created and the panel becomes
    // visible. The chunk itself is then dropped by collectMessageTailRef for
    // having no text, so the message shows up empty rather than absent. Under
    // the cmdline dialect the same input produces no message at all.
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_show", try testMsgShowTuple(arena, "echo", try testContent(arena, short))));
    const messages = grid.message_state.messages.items;
    try std.testing.expectEqual(@as(usize, 1), messages.len);
    try std.testing.expectEqual(@as(usize, 0), messages[0].content.items.len);
    try std.testing.expect(grid.message_state.msg_dirty);

    // E: kept
    {
        const t = try arena.alloc(mp.Value, 1);
        t[0] = .{ .arr = try testContent(arena, short) };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_ruler", t));
        const slot = grid.message_state.status_content[grid_mod.StatusChannel.ruler.index()];
        try std.testing.expectEqual(@as(usize, 1), slot.items.len);
        try std.testing.expectEqual(@as(u32, 5), slot.items[0].hl_id);
    }
}

test "a zero-element content chunk follows the same split" {
    // Same divergence one step further down: with no elements at all the msg
    // dialect still appends a fully defaulted chunk.
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();

    const empty = try testChunk(arena, 0, "", 0);

    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "cmdline_show", try testCmdlineShowTuple(arena, try testContent(arena, empty))));
    try std.testing.expectEqual(@as(usize, 0), grid.cmdline_states.getPtr(1).?.content.items.len);

    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_show", try testMsgShowTuple(arena, "echo", try testContent(arena, empty))));
    try std.testing.expectEqual(@as(usize, 1), grid.message_state.messages.items.len);

    // B and C drop it too.
    {
        const lines = try arena.alloc(mp.Value, 1);
        lines[0] = .{ .arr = try testContent(arena, empty) };
        const t = try arena.alloc(mp.Value, 1);
        t[0] = .{ .arr = lines };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "cmdline_block_show", t));
        try std.testing.expectEqual(@as(usize, 0), grid.cmdline_block.lines.items[0].items.len);
    }
    {
        const t = try arena.alloc(mp.Value, 1);
        t[0] = .{ .arr = try testContent(arena, empty) };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "cmdline_block_append", t));
        try std.testing.expectEqual(@as(usize, 0), grid.cmdline_block.lines.items[1].items.len);
    }

    // F drops it; E keeps it. This is the case where the msg dialect's second
    // guard is the only thing standing between chunk[1] and an out-of-bounds
    // index.
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_history_show", try testHistoryTuple(arena, try testContent(arena, empty))));
    try std.testing.expectEqual(@as(usize, 0), grid.msg_history_state.entries.items[0].content.items.len);
    {
        const t = try arena.alloc(mp.Value, 1);
        t[0] = .{ .arr = try testContent(arena, empty) };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_ruler", t));
        const slot = grid.message_state.status_content[grid_mod.StatusChannel.ruler.index()];
        try std.testing.expectEqual(@as(usize, 1), slot.items.len);
        try std.testing.expectEqual(@as(u32, 0), slot.items[0].hl_id);
        try std.testing.expectEqualStrings("", slot.items[0].text);
    }
}

test "a non-array entry in a content array is skipped at every site" {
    // The `chunk_v != .arr` guard is common to all six sites and stays common.
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();

    // [not-an-array, well-formed] must yield exactly the well-formed one.
    const content = try arena.alloc(mp.Value, 2);
    content[0] = .{ .bool = true };
    content[1] = try testChunk(arena, 3, "ok", 2);

    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "cmdline_show", try testCmdlineShowTuple(arena, content)));
    const cmdline = grid.cmdline_states.getPtr(1).?.content.items;
    try std.testing.expectEqual(@as(usize, 1), cmdline.len);
    try std.testing.expectEqualStrings("ok", cmdline[0].text);

    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_show", try testMsgShowTuple(arena, "echo", content)));
    const messages = grid.message_state.messages.items;
    try std.testing.expectEqual(@as(usize, 1), messages[0].content.items.len);
    try std.testing.expectEqualStrings("ok", messages[0].content.items[0].text);

    // B: cmdline_block_show
    {
        const lines = try arena.alloc(mp.Value, 1);
        lines[0] = .{ .arr = content };
        const t = try arena.alloc(mp.Value, 1);
        t[0] = .{ .arr = lines };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "cmdline_block_show", t));
        const block = grid.cmdline_block.lines.items;
        try std.testing.expectEqual(@as(usize, 1), block[0].items.len);
        try std.testing.expectEqualStrings("ok", block[0].items[0].text);
    }

    // C: cmdline_block_append
    {
        const t = try arena.alloc(mp.Value, 1);
        t[0] = .{ .arr = content };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "cmdline_block_append", t));
        const block = grid.cmdline_block.lines.items;
        try std.testing.expectEqual(@as(usize, 1), block[1].items.len);
        try std.testing.expectEqualStrings("ok", block[1].items[0].text);
    }

    // E: the status arm
    {
        const t = try arena.alloc(mp.Value, 1);
        t[0] = .{ .arr = content };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_showmode", t));
        const slot = grid.message_state.status_content[grid_mod.StatusChannel.showmode.index()];
        try std.testing.expectEqual(@as(usize, 1), slot.items.len);
        try std.testing.expectEqualStrings("ok", slot.items[0].text);
    }

    // F: msg_history_show
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_history_show", try testHistoryTuple(arena, content)));
    const entries = grid.msg_history_state.entries.items;
    try std.testing.expectEqual(@as(usize, 1), entries[0].content.items.len);
    try std.testing.expectEqualStrings("ok", entries[0].content.items[0].text);
}

test "an out-of-range attr_id falls back to the default highlight at every site" {
    // checkedU32's `orelse 0` is part of the shared idiom.
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();

    // Not a round 2^32: truncating to u32 would yield 7 here, so a fallback
    // that truncates instead of rejecting is distinguishable from `orelse 0`.
    const huge = try testChunk(arena, (@as(i64, 1) << 32) + 7, "x", 2);

    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "cmdline_show", try testCmdlineShowTuple(arena, try testContent(arena, huge))));
    try std.testing.expectEqual(@as(u32, 0), grid.cmdline_states.getPtr(1).?.content.items[0].hl_id);

    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_show", try testMsgShowTuple(arena, "echo", try testContent(arena, huge))));
    try std.testing.expectEqual(@as(u32, 0), grid.message_state.messages.items[0].content.items[0].hl_id);

    {
        const lines = try arena.alloc(mp.Value, 1);
        lines[0] = .{ .arr = try testContent(arena, huge) };
        const t = try arena.alloc(mp.Value, 1);
        t[0] = .{ .arr = lines };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "cmdline_block_show", t));
        try std.testing.expectEqual(@as(u32, 0), grid.cmdline_block.lines.items[0].items[0].hl_id);
    }

    {
        const t = try arena.alloc(mp.Value, 1);
        t[0] = .{ .arr = try testContent(arena, huge) };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "cmdline_block_append", t));
        try std.testing.expectEqual(@as(u32, 0), grid.cmdline_block.lines.items[1].items[0].hl_id);
    }

    {
        const t = try arena.alloc(mp.Value, 1);
        t[0] = .{ .arr = try testContent(arena, huge) };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_showmode", t));
        const slot = grid.message_state.status_content[grid_mod.StatusChannel.showmode.index()];
        try std.testing.expectEqual(@as(u32, 0), slot.items[0].hl_id);
    }

    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_history_show", try testHistoryTuple(arena, try testContent(arena, huge))));
    try std.testing.expectEqual(@as(u32, 0), grid.msg_history_state.entries.items[0].content.items[0].hl_id);
}

/// A chunk whose attr_id is a map and whose text is an int — the shapes the
/// two element-type guards exist to reject. Neovim's cmdline `attrs` really
/// is a map in some payloads.
fn testWrongTypeChunk(arena: std.mem.Allocator) !mp.Value {
    const chunk = try arena.alloc(mp.Value, 2);
    chunk[0] = .{ .map = &[_]mp.Pair{} };
    chunk[1] = .{ .int = 1 };
    return .{ .arr = chunk };
}

test "a short chunk is skipped without abandoning the rest of the content" {
    // Every other short-chunk fixture is a lone chunk, which cannot tell
    // `continue` from `break`. Put the short chunk first and require the
    // well-formed one after it to survive.
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();

    const content = try arena.alloc(mp.Value, 2);
    content[0] = try testChunk(arena, 5, "", 1);
    content[1] = try testChunk(arena, 3, "ok", 2);

    // A: the short chunk is dropped, the well-formed one is kept.
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "cmdline_show", try testCmdlineShowTuple(arena, content)));
    const cmdline = grid.cmdline_states.getPtr(1).?.content.items;
    try std.testing.expectEqual(@as(usize, 1), cmdline.len);
    try std.testing.expectEqualStrings("ok", cmdline[0].text);

    // B
    {
        const lines = try arena.alloc(mp.Value, 1);
        lines[0] = .{ .arr = content };
        const t = try arena.alloc(mp.Value, 1);
        t[0] = .{ .arr = lines };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "cmdline_block_show", t));
        try std.testing.expectEqual(@as(usize, 1), grid.cmdline_block.lines.items[0].items.len);
        try std.testing.expectEqualStrings("ok", grid.cmdline_block.lines.items[0].items[0].text);
    }

    // C
    {
        const t = try arena.alloc(mp.Value, 1);
        t[0] = .{ .arr = content };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "cmdline_block_append", t));
        try std.testing.expectEqual(@as(usize, 1), grid.cmdline_block.lines.items[1].items.len);
        try std.testing.expectEqualStrings("ok", grid.cmdline_block.lines.items[1].items[0].text);
    }

    // F
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_history_show", try testHistoryTuple(arena, content)));
    const entries = grid.msg_history_state.entries.items;
    try std.testing.expectEqual(@as(usize, 1), entries[0].content.items.len);
    try std.testing.expectEqualStrings("ok", entries[0].content.items[0].text);

    // D keeps both, since the msg dialect defaults the short one instead of
    // dropping it — and the well-formed chunk still comes through.
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_show", try testMsgShowTuple(arena, "echo", content)));
    const messages = grid.message_state.messages.items;
    try std.testing.expectEqual(@as(usize, 1), messages[0].content.items.len);
    try std.testing.expectEqualStrings("ok", messages[0].content.items[0].text);

    // E likewise keeps both; the empty-text chunk is stored here.
    {
        const t = try arena.alloc(mp.Value, 1);
        t[0] = .{ .arr = content };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_showcmd", t));
        const slot = grid.message_state.status_content[grid_mod.StatusChannel.showcmd.index()];
        try std.testing.expectEqual(@as(usize, 2), slot.items.len);
        try std.testing.expectEqualStrings("", slot.items[0].text);
        try std.testing.expectEqualStrings("ok", slot.items[1].text);
    }
}

test "a chunk with the wrong element types decodes to the defaults" {
    // chunk[0] a map and chunk[1] an int: without the type guards these are
    // safety-checked panics on a tagged union, not silent misreads.
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();

    const bad = try testWrongTypeChunk(arena);

    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "cmdline_show", try testCmdlineShowTuple(arena, try testContent(arena, bad))));
    const cmdline = grid.cmdline_states.getPtr(1).?.content.items;
    try std.testing.expectEqual(@as(usize, 1), cmdline.len);
    try std.testing.expectEqual(@as(u32, 0), cmdline[0].hl_id);
    try std.testing.expectEqualStrings("", cmdline[0].text);

    {
        const lines = try arena.alloc(mp.Value, 1);
        lines[0] = .{ .arr = try testContent(arena, bad) };
        const t = try arena.alloc(mp.Value, 1);
        t[0] = .{ .arr = lines };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "cmdline_block_show", t));
        const line = grid.cmdline_block.lines.items[0].items;
        try std.testing.expectEqual(@as(u32, 0), line[0].hl_id);
        try std.testing.expectEqualStrings("", line[0].text);
    }

    {
        const t = try arena.alloc(mp.Value, 1);
        t[0] = .{ .arr = try testContent(arena, bad) };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "cmdline_block_append", t));
        const line = grid.cmdline_block.lines.items[1].items;
        try std.testing.expectEqual(@as(u32, 0), line[0].hl_id);
        try std.testing.expectEqualStrings("", line[0].text);
    }

    {
        const t = try arena.alloc(mp.Value, 1);
        t[0] = .{ .arr = try testContent(arena, bad) };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_ruler", t));
        const slot = grid.message_state.status_content[grid_mod.StatusChannel.ruler.index()];
        try std.testing.expectEqual(@as(usize, 1), slot.items.len);
        try std.testing.expectEqual(@as(u32, 0), slot.items[0].hl_id);
        try std.testing.expectEqualStrings("", slot.items[0].text);
    }

    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_history_show", try testHistoryTuple(arena, try testContent(arena, bad))));
    const entries = grid.msg_history_state.entries.items;
    try std.testing.expectEqual(@as(usize, 1), entries[0].content.items.len);
    try std.testing.expectEqual(@as(u32, 0), entries[0].content.items[0].hl_id);

    // D: the message exists but stores nothing, the empty text being dropped
    // downstream exactly as for a short chunk.
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_show", try testMsgShowTuple(arena, "echo", try testContent(arena, bad))));
    try std.testing.expectEqual(@as(usize, 1), grid.message_state.messages.items.len);
    try std.testing.expectEqual(@as(usize, 0), grid.message_state.messages.items[0].content.items.len);
}

test "several chunks decode in order at every site" {
    // Nothing else produces more than one surviving chunk, so an append that
    // kept only the first, or reversed them, would pass the rest of the suite.
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();

    const content = try arena.alloc(mp.Value, 2);
    content[0] = try testChunk(arena, 1, "a", 2);
    content[1] = try testChunk(arena, 2, "b", 2);

    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "cmdline_show", try testCmdlineShowTuple(arena, content)));
    const cmdline = grid.cmdline_states.getPtr(1).?.content.items;
    try std.testing.expectEqual(@as(usize, 2), cmdline.len);
    try std.testing.expectEqual(@as(u32, 1), cmdline[0].hl_id);
    try std.testing.expectEqualStrings("a", cmdline[0].text);
    try std.testing.expectEqual(@as(u32, 2), cmdline[1].hl_id);
    try std.testing.expectEqualStrings("b", cmdline[1].text);

    {
        const lines = try arena.alloc(mp.Value, 1);
        lines[0] = .{ .arr = content };
        const t = try arena.alloc(mp.Value, 1);
        t[0] = .{ .arr = lines };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "cmdline_block_show", t));
        const line = grid.cmdline_block.lines.items[0].items;
        try std.testing.expectEqual(@as(usize, 2), line.len);
        try std.testing.expectEqualStrings("a", line[0].text);
        try std.testing.expectEqualStrings("b", line[1].text);
    }

    {
        const t = try arena.alloc(mp.Value, 1);
        t[0] = .{ .arr = content };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "cmdline_block_append", t));
        const line = grid.cmdline_block.lines.items[1].items;
        try std.testing.expectEqual(@as(usize, 2), line.len);
        try std.testing.expectEqualStrings("a", line[0].text);
        try std.testing.expectEqualStrings("b", line[1].text);
    }

    {
        const t = try arena.alloc(mp.Value, 1);
        t[0] = .{ .arr = content };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_showmode", t));
        const slot = grid.message_state.status_content[grid_mod.StatusChannel.showmode.index()];
        try std.testing.expectEqual(@as(usize, 2), slot.items.len);
        try std.testing.expectEqual(@as(u32, 1), slot.items[0].hl_id);
        try std.testing.expectEqualStrings("a", slot.items[0].text);
        try std.testing.expectEqual(@as(u32, 2), slot.items[1].hl_id);
        try std.testing.expectEqualStrings("b", slot.items[1].text);
    }

    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_history_show", try testHistoryTuple(arena, content)));
    const entries = grid.msg_history_state.entries.items[0].content.items;
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("a", entries[0].text);
    try std.testing.expectEqualStrings("b", entries[1].text);

    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_show", try testMsgShowTuple(arena, "echo", content)));
    const msg = grid.message_state.messages.items[0].content.items;
    try std.testing.expectEqual(@as(usize, 2), msg.len);
    try std.testing.expectEqual(@as(u32, 1), msg[0].hl_id);
    try std.testing.expectEqualStrings("a", msg[0].text);
    try std.testing.expectEqual(@as(u32, 2), msg[1].hl_id);
    try std.testing.expectEqualStrings("b", msg[1].text);
}

test "each status event decodes into its own channel slot" {
    // The three arms were merged into one, so which slot an event lands in is
    // now decided by a switch instead of by which arm the compiler picked.
    // Drive all three through the real decoder and check they do not cross.
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();

    const cases = [_]struct { name: []const u8, text: []const u8, channel: grid_mod.StatusChannel }{
        .{ .name = "msg_showmode", .text = "-- INSERT --", .channel = .showmode },
        .{ .name = "msg_showcmd", .text = "3d", .channel = .showcmd },
        .{ .name = "msg_ruler", .text = "1,1 All", .channel = .ruler },
    };

    for (cases) |case| {
        // [[hl_id, text]] -> one content array -> one tuple -> one event
        const chunk = try arena.alloc(mp.Value, 2);
        chunk[0] = .{ .int = 0 };
        chunk[1] = .{ .str = case.text };
        const content = try arena.alloc(mp.Value, 1);
        content[0] = .{ .arr = chunk };
        const tuple = try arena.alloc(mp.Value, 1);
        tuple[0] = .{ .arr = content };
        const ev = try arena.alloc(mp.Value, 2);
        ev[0] = .{ .str = case.name };
        ev[1] = .{ .arr = tuple };
        var events = [_]mp.Value{.{ .arr = ev }};
        try runRedrawEvents(&grid, &hl, arena, &events);
    }

    // Every channel holds exactly its own text, and nothing bled across.
    for (cases) |case| {
        const slot = grid.message_state.status_content[case.channel.index()];
        try std.testing.expectEqual(@as(usize, 1), slot.items.len);
        try std.testing.expectEqualStrings(case.text, slot.items[0].text);
        try std.testing.expect(grid.message_state.status_dirty[case.channel.index()]);
    }
}

fn testModeChange(arena: std.mem.Allocator, mode: []const u8) ![]mp.Value {
    const t = try arena.alloc(mp.Value, 2);
    t[0] = .{ .str = mode };
    t[1] = .{ .int = 0 };
    return testEvent(arena, "mode_change", t);
}

test "a mode_change with no well-formed tuple neither requests IME off nor bumps the cursor" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();

    const bad = try arena.alloc(mp.Value, 2);
    bad[0] = .{ .str = "insert" };
    bad[1] = .{ .str = "not an index" };
    const rev = grid.cursor_rev;
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "mode_change", bad));
    try std.testing.expect(!grid.ime_off_requested);
    try std.testing.expectEqual(rev, grid.cursor_rev);

    try runRedrawEvents(&grid, &hl, arena, try testModeChange(arena, "insert"));
    try std.testing.expect(grid.ime_off_requested);
    try std.testing.expect(grid.cursor_rev != rev);
}

test "a mode_info_set with no well-formed tuple changes neither the flag, the table nor the cursor" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();

    grid.cursor_style_enabled = false;
    try grid.mode_infos.append(grid.alloc, .{ .shape = .vertical, .cell_percentage = 25 });
    const rev = grid.cursor_rev;

    const junk = try arena.alloc(mp.Value, 2);
    junk[0] = .{ .bool = true };
    junk[1] = .{ .str = "junk" };
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "mode_info_set", junk));
    try std.testing.expect(!grid.cursor_style_enabled);
    try std.testing.expectEqual(@as(usize, 1), grid.mode_infos.items.len);
    try std.testing.expectEqual(grid_mod.CursorShape.vertical, grid.mode_infos.items[0].shape);
    try std.testing.expectEqual(rev, grid.cursor_rev);

    const short = try arena.alloc(mp.Value, 1);
    short[0] = .{ .bool = true };
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "mode_info_set", short));
    try std.testing.expect(!grid.cursor_style_enabled);
    try std.testing.expectEqual(rev, grid.cursor_rev);
}

test "a mode_info_set that cannot size its table changes neither the flag nor the table" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var grid = Grid.init(failing.allocator());
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();

    grid.cursor_style_enabled = false;
    try grid.mode_infos.append(grid.alloc, .{ .shape = .vertical, .cell_percentage = 25 });
    const rev = grid.cursor_rev;

    const modes = try arena.alloc(mp.Value, 18);
    for (modes) |*m| m.* = .{ .int = 0 };
    const t = try arena.alloc(mp.Value, 2);
    t[0] = .{ .bool = true };
    t[1] = .{ .arr = modes };

    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "mode_info_set", t)));
    try std.testing.expect(!grid.cursor_style_enabled);
    try std.testing.expectEqual(@as(usize, 1), grid.mode_infos.items.len);
    try std.testing.expectEqual(grid_mod.CursorShape.vertical, grid.mode_infos.items[0].shape);
    try std.testing.expectEqual(rev, grid.cursor_rev);
}

test "a mode_change to an index past the table keeps the current style" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();

    grid.cursor_style_enabled = true;
    try grid.mode_infos.append(grid.alloc, .{ .shape = .vertical, .cell_percentage = 25, .blink_on_ms = 400 });
    applyModeInfo(&grid, 0);

    const t = try arena.alloc(mp.Value, 2);
    t[0] = .{ .str = "insert" };
    t[1] = .{ .int = 5 };
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "mode_change", t));
    try std.testing.expectEqual(grid_mod.CursorShape.vertical, grid.cursor_shape);
    try std.testing.expectEqual(@as(u8, 25), grid.cursor_cell_percentage);
    try std.testing.expectEqual(@as(u32, 400), grid.cursor_blink_on_ms);
}

test "decodeModeInfo follows the guicursor table Neovim sends" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    const pair = struct {
        fn int(k: []const u8, v: i64) mp.Pair {
            return .{ .key = .{ .str = k }, .val = .{ .int = v } };
        }
        fn str(k: []const u8, v: []const u8) mp.Pair {
            return .{ .key = .{ .str = k }, .val = .{ .str = v } };
        }
    };
    const Case = struct { pairs: []const mp.Pair, want: ModeInfo };
    // cursor_shape.c: a block entry keeps the table's initial percentage 0, so
    // 0 means a full cell. `ver150` passes Neovim's parser; a cursor cannot
    // exceed its cell. Neovim's parser never yields a negative.
    const cases = [_]Case{
        .{ .pairs = &.{ pair.str("cursor_shape", "block"), pair.int("cell_percentage", 0) }, .want = .{ .shape = .block, .cell_percentage = 100 } },
        .{ .pairs = &.{ pair.str("cursor_shape", "vertical"), pair.int("cell_percentage", 25) }, .want = .{ .shape = .vertical, .cell_percentage = 25 } },
        .{ .pairs = &.{ pair.str("cursor_shape", "horizontal"), pair.int("cell_percentage", 150) }, .want = .{ .shape = .horizontal, .cell_percentage = 100 } },
        .{ .pairs = &.{pair.int("cell_percentage", -3)}, .want = .{ .cell_percentage = 100 } },
        .{ .pairs = &.{pair.str("cursor_shape", "bogus")}, .want = .{} },
        .{ .pairs = &.{ pair.int("blinkwait", 700), pair.int("blinkon", 400), pair.int("blinkoff", 250), pair.int("attr_id", 9) }, .want = .{ .blink_wait_ms = 700, .blink_on_ms = 400, .blink_off_ms = 250, .attr_id = 9 } },
        .{ .pairs = &.{ pair.int("blinkon", -1), pair.int("attr_id", -1) }, .want = .{} },
    };
    for (cases) |c| {
        const m = try arena.dupe(mp.Pair, c.pairs);
        try std.testing.expectEqual(c.want, decodeModeInfo(m));
    }
}

test "mode_info_set keeps at most max_mode_infos entries of an oversized table" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();

    const modes = try arena.alloc(mp.Value, max_mode_infos + 50);
    for (modes) |*m| m.* = .{ .int = 0 };
    const t = try arena.alloc(mp.Value, 2);
    t[0] = .{ .bool = true };
    t[1] = .{ .arr = modes };
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "mode_info_set", t));
    try std.testing.expectEqual(@as(usize, max_mode_infos), grid.mode_infos.items.len);

    // Neovim's own 18-entry table is kept whole.
    const t18 = try arena.alloc(mp.Value, 2);
    t18[0] = .{ .bool = true };
    t18[1] = .{ .arr = modes[0..18] };
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "mode_info_set", t18));
    try std.testing.expectEqual(@as(usize, 18), grid.mode_infos.items.len);
}

test "win_move, win_exchange and win_rotate queue their own fields and drop a short tuple" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();

    const Case = struct { name: []const u8, args: []const i64 };
    const cases = [_]Case{
        .{ .name = "win_move", .args = &.{ 1000, 2, 3 } },
        .{ .name = "win_exchange", .args = &.{ 1001, 3, 2 } },
        .{ .name = "win_rotate", .args = &.{ 1002, 4, 1, 5 } },
        // win_rotate needs four arguments.
        .{ .name = "win_rotate", .args = &.{ 1003, 5, 1 } },
    };
    for (cases) |case| {
        const t = try arena.alloc(mp.Value, case.args.len);
        for (case.args, 0..) |a, i| t[i] = .{ .int = a };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, case.name, t));
    }

    const ops = grid.pending_win_ops.items;
    try std.testing.expectEqual(@as(usize, 3), ops.len);
    try std.testing.expectEqual(grid_mod.PendingWinOp{ .op = .move, .win = 1000, .grid_id = 2, .flags_or_direction = 3 }, ops[0]);
    try std.testing.expectEqual(grid_mod.PendingWinOp{ .op = .exchange, .win = 1001, .grid_id = 3, .count = 2 }, ops[1]);
    try std.testing.expectEqual(grid_mod.PendingWinOp{ .op = .rotate, .win = 1002, .grid_id = 4, .flags_or_direction = 1, .count = 5 }, ops[2]);
}

fn testShowmode(arena: std.mem.Allocator, text: []const u8) ![]mp.Value {
    const content = try arena.alloc(mp.Value, 1);
    content[0] = try testChunk(arena, 0, text, 2);
    const t = try arena.alloc(mp.Value, 1);
    t[0] = .{ .arr = content };
    return testEvent(arena, "msg_showmode", t);
}

test "mode_change keeps a showmode the same batch sent, and clears a stale one on leaving insert" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    const slot = &grid.message_state.status_content[grid_mod.StatusChannel.showmode.index()];

    // Entering visual: "-- VISUAL --" then mode_change in one batch.
    try runRedrawEvents(&grid, &hl, arena, try testShowmode(arena, "-- VISUAL --"));
    try runRedrawEvents(&grid, &hl, arena, try testModeChange(arena, "visual"));
    try std.testing.expectEqual(@as(usize, 1), slot.items.len);

    // Insert with its showmode, flushed; then leaving insert with no new
    // msg_showmode clears the stale "-- INSERT --".
    try runRedrawEvents(&grid, &hl, arena, try testModeChange(arena, "insert"));
    try runRedrawEvents(&grid, &hl, arena, try testShowmode(arena, "-- INSERT --"));
    grid.showmode_set_since_flush = false; // the batch's flush event
    try runRedrawEvents(&grid, &hl, arena, try testModeChange(arena, "normal"));
    try std.testing.expectEqual(@as(usize, 0), slot.items.len);

    // Replace and terminal leave the same way (mode names are lowercase).
    for ([_][]const u8{ "replace", "terminal" }) |mode| {
        try runRedrawEvents(&grid, &hl, arena, try testModeChange(arena, mode));
        try runRedrawEvents(&grid, &hl, arena, try testShowmode(arena, "-- MODE --"));
        grid.showmode_set_since_flush = false;
        try runRedrawEvents(&grid, &hl, arena, try testModeChange(arena, "normal"));
        try std.testing.expectEqual(@as(usize, 0), slot.items.len);
    }
}

test "a float anchored in an external window taller than the main grid is placed from its anchor" {
    // Neovim clamps screen_row against the main grid (window.c
    // win_float_pos); an external window is not composited, so that number
    // is wrong for a float it hosts near its bottom edge.
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(10, 40);
    try grid.resizeGrid(2, 30, 40);
    _ = try grid.setWinExternalPos(2, 1002);
    try grid.resizeGrid(3, 3, 10);

    const place = struct {
        fn run(g: *Grid, h: *Highlights, a: std.mem.Allocator, anchor: []const u8, row: i64, col: i64, screen_row: i64) !void {
            const t = try a.alloc(mp.Value, 11);
            t[0] = .{ .int = 3 };
            t[1] = .{ .int = 1003 };
            t[2] = .{ .str = anchor };
            t[3] = .{ .int = 2 };
            t[4] = .{ .int = row };
            t[5] = .{ .int = col };
            t[6] = .{ .bool = true };
            t[7] = .{ .int = 50 };
            t[8] = .{ .int = 1 };
            t[9] = .{ .int = screen_row };
            t[10] = .{ .int = col };
            try runRedrawEvents(g, h, a, try testEvent(a, "win_float_pos", t));
        }
    }.run;

    // Neovim reports screen_row 7: clamped to the 10-row main grid.
    try place(&grid, &hl, arena, "NW", 25, 5, 7);
    var p = grid.surfacePlacement(grid.win_pos.get(3).?).?;
    try std.testing.expectEqual(@as(i64, 2), p.surface);
    try std.testing.expectEqual(@as(i64, 25), p.row);
    try std.testing.expectEqual(@as(i64, 5), p.col);

    // Past the window's bottom: clamped to the window, as Neovim clamps to
    // the main grid.
    try place(&grid, &hl, arena, "NW", 29, 5, 7);
    p = grid.surfacePlacement(grid.win_pos.get(3).?).?;
    try std.testing.expectEqual(@as(i64, 27), p.row);

    // A south anchor hangs above its anchor row.
    try place(&grid, &hl, arena, "SW", 20, 5, 7);
    p = grid.surfacePlacement(grid.win_pos.get(3).?).?;
    try std.testing.expectEqual(@as(i64, 17), p.row);
}

/// One grid_scroll event, fields in the order :help ui-events gives them:
/// `["grid_scroll", grid, top, bot, left, right, rows, cols]`.
fn testGridScrollEvent(arena: std.mem.Allocator, top: i64, bot: i64, left: i64, right: i64, rows: i64, cols: i64) ![]mp.Value {
    const t = try arena.alloc(mp.Value, 7);
    t[0] = .{ .int = 1 };
    t[1] = .{ .int = top };
    t[2] = .{ .int = bot };
    t[3] = .{ .int = left };
    t[4] = .{ .int = right };
    t[5] = .{ .int = rows };
    t[6] = .{ .int = cols };
    return testEvent(arena, "grid_scroll", t);
}

/// Resize grid 1 to 4x4 through the handler and fill row r with four copies
/// of `"abcd"[r]`, so each row is distinguishable after a scroll.
fn testFillGrid4x4(grid: *Grid, hl: *Highlights, arena: std.mem.Allocator) !void {
    const t = try arena.alloc(mp.Value, 3);
    t[0] = .{ .int = 1 };
    t[1] = .{ .int = 4 }; // width
    t[2] = .{ .int = 4 }; // height
    try runRedrawEvents(grid, hl, arena, try testEvent(arena, "grid_resize", t));
    const text = [_][]const u8{ "a", "b", "c", "d" };
    for (text, 0..) |s, r| {
        const cells = [_]mp.Value{try testCell(arena, s, 0, 4)};
        var ev = [_]mp.Value{try testGridLineEvent(arena, 1, @intCast(r), 0, &cells)};
        try runRedrawEvents(grid, hl, arena, &ev);
    }
}

fn expectRow(grid: *const Grid, row: u32, cp: u32) !void {
    for (0..4) |c| try std.testing.expectEqual(cp, grid.getCell(row, @intCast(c)).cp);
}

test "grid_scroll through the handler moves rows by the spec's sign, within its region, whatever cols says" {
    // :help ui-events grid_scroll: "Scroll a region of grid. ... The
    // region is [top, bot) x [left, right); rows > 0 moves the content up
    // (row r receives what was at r + rows), rows < 0 moves it down; the
    // rows that content moved away from are filled by later grid_line
    // events and may be cleared meanwhile; `cols` is reserved for future
    // use and always zero" -- a UI must accept the field, not reject on it.
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();

    // Whole grid, rows = +1: every row takes the one below; the last is blank.
    try testFillGrid4x4(&grid, &hl, arena);
    try runRedrawEvents(&grid, &hl, arena, try testGridScrollEvent(arena, 0, 4, 0, 4, 1, 0));
    try expectRow(&grid, 0, 'b');
    try expectRow(&grid, 1, 'c');
    try expectRow(&grid, 2, 'd');
    try expectRow(&grid, 3, ' ');

    // Whole grid, rows = -1: the mirror image.
    try testFillGrid4x4(&grid, &hl, arena);
    try runRedrawEvents(&grid, &hl, arena, try testGridScrollEvent(arena, 0, 4, 0, 4, -1, 0));
    try expectRow(&grid, 0, ' ');
    try expectRow(&grid, 1, 'a');
    try expectRow(&grid, 2, 'b');
    try expectRow(&grid, 3, 'c');

    // Region [1, 3): rows 0 and 3 are outside it and keep their content.
    try testFillGrid4x4(&grid, &hl, arena);
    try runRedrawEvents(&grid, &hl, arena, try testGridScrollEvent(arena, 1, 3, 0, 4, 1, 0));
    try expectRow(&grid, 0, 'a');
    try expectRow(&grid, 1, 'c');
    try expectRow(&grid, 2, ' ');
    try expectRow(&grid, 3, 'd');

    // cols = 7 is still a scroll of rows; it must not be dropped.
    try testFillGrid4x4(&grid, &hl, arena);
    try runRedrawEvents(&grid, &hl, arena, try testGridScrollEvent(arena, 0, 4, 0, 4, 1, 7));
    try expectRow(&grid, 0, 'b');
    try expectRow(&grid, 3, ' ');
}

test "win_float_pos places each spec anchor corner at anchor_row/anchor_col" {
    // :help ui-events win_float_pos: "anchor" is one of NW, NE, SW, SE --
    // "which corner of the float to place at (anchor_row, anchor_col)"
    // (nvim_open_win `anchor`). So an E anchor puts the float's right edge
    // at anchor_col (top-left col = anchor_col - width) and an S anchor puts
    // its bottom edge at anchor_row (top-left row = anchor_row - height).
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(10, 20);
    try grid.resizeGrid(3, 2, 3); // float: 2 rows x 3 cols

    const cases = [_]struct { anchor: []const u8, row: u32, col: u32 }{
        .{ .anchor = "NW", .row = 5, .col = 6 },
        .{ .anchor = "NE", .row = 5, .col = 6 - 3 },
        .{ .anchor = "SW", .row = 5 - 2, .col = 6 },
        .{ .anchor = "SE", .row = 5 - 2, .col = 6 - 3 },
    };
    for (cases) |case| {
        // 8-field form: no screen_row/screen_col, so the UI resolves the anchor.
        const t = try arena.alloc(mp.Value, 8);
        t[0] = .{ .int = 3 }; // grid
        t[1] = .{ .int = 1003 }; // win
        t[2] = .{ .str = case.anchor };
        t[3] = .{ .int = 1 }; // anchor_grid
        t[4] = .{ .int = 5 }; // anchor_row
        t[5] = .{ .int = 6 }; // anchor_col
        t[6] = .{ .bool = true }; // mouse_enabled
        t[7] = .{ .int = 50 }; // zindex
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "win_float_pos", t));
        const p = grid.win_pos.get(3).?;
        try std.testing.expectEqual(case.row, p.row);
        try std.testing.expectEqual(case.col, p.col);
    }
}

test "win_float_pos anchored in a grid with its own font is placed from the anchor's cells" {
    // Neovim's screen_row/col counts the anchor's cells as main-grid cells
    // (window.c win_float_pos); a grid in its own font draws them larger.
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(20, 80);
    try grid.setGridMetricsPx(1, 10, 20);
    // A split at main row 2 (y 40 px) in a 15x30 px font.
    try grid.resizeGrid(2, 10, 40);
    try grid.win_pos.put(grid.alloc, 2, .{ .row = 2, .col = 0, .anchor_grid = 1 });
    try grid.grid_fonts.put(grid.alloc, 2, .{ .win_id = 1002, .font_id = 1, .mode = .resize, .cell_w_px = 15, .cell_h_px = 30, .frame_rows = 10, .frame_cols = 40 });
    try grid.setGridMetricsPx(2, 15, 30);

    // The popupmenu (popupmenu.c): below the cursor it is "NW" at the row
    // after the cursor, above it "SW" at the cursor row.
    const cases = [_]struct { anchor: []const u8, anchor_row: i64, pum_rows: u32, row: u32, col: u32 }{
        // Row 4 starts at y 40 + 120 = 160, main row 8; column 6 at x 90,
        // main column 9.
        .{ .anchor = "NW", .anchor_row = 4, .pum_rows = 3, .row = 8, .col = 9 },
        // Row 3 starts at y 130, inside main row 6: the popup starts on
        // row 7 so it leaves the cursor row (y 100..130) uncovered.
        .{ .anchor = "NW", .anchor_row = 3, .pum_rows = 3, .row = 7, .col = 9 },
        // Above cursor row 3 (y 130): the popup ends at main row 6 (y 120).
        .{ .anchor = "SW", .anchor_row = 3, .pum_rows = 3, .row = 6 - 3, .col = 9 },
        // Row 9 starts at y 310, main row 16; six rows would pass the
        // screen's 20, so it is kept on screen as Neovim keeps a float
        // (window.c win_float_pos).
        .{ .anchor = "NW", .anchor_row = 9, .pum_rows = 6, .row = 20 - 6, .col = 9 },
    };
    for (cases) |case| {
        try grid.resizeGrid(4, case.pum_rows, 8);
        const t = try arena.alloc(mp.Value, 11);
        t[0] = .{ .int = 4 };
        t[1] = .{ .int = -1 };
        t[2] = .{ .str = case.anchor };
        t[3] = .{ .int = 2 }; // anchor_grid
        t[4] = .{ .int = case.anchor_row };
        t[5] = .{ .int = 6 }; // anchor_col
        t[6] = .{ .bool = false };
        t[7] = .{ .int = 100 };
        t[8] = .{ .int = 5 };
        t[9] = .{ .int = 2 + case.anchor_row }; // screen_row in main-grid cells
        t[10] = .{ .int = 6 }; // screen_col
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "win_float_pos", t));
        const p = grid.win_pos.get(4).?;
        try std.testing.expectEqual(case.row, p.row);
        try std.testing.expectEqual(case.col, p.col);
    }
}

fn checkHlAttrDefineAllocationFailure(alloc: std.mem.Allocator) !void {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(alloc);
    defer hl.deinit();

    // ext_hlstate form: [id, rgb_attrs, cterm_attrs, info]
    const attrs = try arena.alloc(mp.Pair, 1);
    attrs[0] = .{ .key = .{ .str = "bold" }, .val = .{ .bool = true } };
    const info_fields = try arena.alloc(mp.Pair, 2);
    info_fields[0] = .{ .key = .{ .str = "hi_name" }, .val = .{ .str = "String" } };
    info_fields[1] = .{ .key = .{ .str = "ui_name" }, .val = .{ .str = "Normal" } };
    const info = try arena.alloc(mp.Value, 1);
    info[0] = .{ .map = info_fields };
    const t = try arena.alloc(mp.Value, 4);
    t[0] = .{ .int = 42 };
    t[1] = .{ .map = attrs };
    t[2] = .{ .map = &[_]mp.Pair{} };
    t[3] = .{ .arr = info };

    runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "hl_attr_define", t)) catch |err| {
        // The attribute and its names are one event: neither may be visible.
        try std.testing.expect(!hl.map.contains(42));
        try std.testing.expect(!hl.attr_names.contains(42));
        return err;
    };
    try std.testing.expect(hl.map.get(42).?.bold);
    const names = hl.attr_names.get(42).?;
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("String", names[0]);
    try std.testing.expectEqualStrings("Normal", names[1]);
}

test "hl_attr_define publishes the attribute and its names together or not at all" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkHlAttrDefineAllocationFailure, .{});
}

test "win_viewport with a non-integer field is skipped, not applied with zeros" {
    // :help ui-events win_viewport: every field after the grid is an
    // Integer (win is a Window handle). A tuple that breaks that is
    // malformed and must leave the viewport as it was.
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(4, 4);

    const t = try arena.alloc(mp.Value, 8);
    t[0] = .{ .int = 1 };
    t[1] = .{ .int = 1000 };
    t[2] = .{ .int = 10 }; // topline
    t[3] = .{ .int = 14 }; // botline
    t[4] = .{ .int = 12 }; // curline
    t[5] = .{ .int = 0 }; // curcol
    t[6] = .{ .int = 100 }; // line_count
    t[7] = .{ .int = 0 }; // scroll_delta
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "win_viewport", t));
    try std.testing.expectEqual(@as(i64, 10), grid.viewport.get(1).?.topline);

    // Each field in turn replaced by a string: none may apply.
    for (1..8) |i| {
        const bad = try arena.dupe(mp.Value, t);
        bad[2] = .{ .int = 20 }; // would show up as topline if the tuple applied
        bad[i] = .{ .str = "junk" };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "win_viewport", bad));
        try std.testing.expectEqual(@as(i64, 10), grid.viewport.get(1).?.topline);
    }
}

test "msg_set_pos places the message grid on grid 1 at its row, full width" {
    // :help ui-events msg_set_pos: "The grid will be displayed at `row` on
    // the default grid (grid=1), covering the full column width", and
    // "zindex ... always has a fixed value of 200".
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(10, 20);
    try grid.resizeGrid(3, 2, 20);

    const t = try arena.alloc(mp.Value, 6);
    t[0] = .{ .int = 3 };
    t[1] = .{ .int = 8 }; // row
    t[2] = .{ .bool = false }; // scrolled
    t[3] = .{ .str = "" }; // sep_char
    t[4] = .{ .int = 200 }; // zindex
    t[5] = .{ .int = 7 }; // compindex
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_set_pos", t));
    const pos = grid.win_pos.get(3).?;
    try std.testing.expectEqual(@as(u32, 8), pos.row);
    try std.testing.expectEqual(@as(u32, 0), pos.col);
    try std.testing.expectEqual(@as(i64, 1), pos.anchor_grid);
    const layer = grid.win_layer.get(3).?;
    try std.testing.expectEqual(@as(i64, 200), layer.zindex);
    try std.testing.expectEqual(@as(i64, 7), layer.compindex);
}

test "msg_set_pos in the four-field form still places the grid, at the spec's zindex" {
    // Zonvie rule: the four-field form ([grid, row, scrolled, sep_char]) an
    // older Neovim sent is still accepted. zindex is the value the spec fixes
    // (200); compindex, which that form lacks, is 0.
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(10, 20);
    try grid.resizeGrid(3, 2, 20);

    const t = try arena.alloc(mp.Value, 4);
    t[0] = .{ .int = 3 };
    t[1] = .{ .int = 5 };
    t[2] = .{ .bool = true };
    t[3] = .{ .str = "-" };
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_set_pos", t));
    try std.testing.expectEqual(@as(u32, 5), grid.win_pos.get(3).?.row);
    try std.testing.expectEqual(@as(i64, 200), grid.win_layer.get(3).?.zindex);
    try std.testing.expectEqual(@as(i64, 0), grid.win_layer.get(3).?.compindex);

    // A six-field tuple whose zindex is not an Integer is malformed: skipped.
    const bad = try arena.alloc(mp.Value, 6);
    @memcpy(bad[0..4], t);
    bad[1] = .{ .int = 9 };
    bad[4] = .{ .str = "junk" };
    bad[5] = .{ .int = 0 };
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_set_pos", bad));
    try std.testing.expectEqual(@as(u32, 5), grid.win_pos.get(3).?.row);
}

test "option_set mousemoveevent tracks the Boolean, ignores a malformed value" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try std.testing.expect(!grid.mouse_move_event.load(.acquire));

    const t = try arena.alloc(mp.Value, 2);
    t[0] = .{ .str = "mousemoveevent" };
    t[1] = .{ .bool = true };
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "option_set", t));
    try std.testing.expect(grid.mouse_move_event.load(.acquire));

    t[1] = .{ .int = 0 };
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "option_set", t));
    try std.testing.expect(grid.mouse_move_event.load(.acquire));

    t[1] = .{ .bool = false };
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "option_set", t));
    try std.testing.expect(!grid.mouse_move_event.load(.acquire));
}

test "msg_set_pos scrolled draws a full-width sep_char line in MsgSeparator on the row above" {
    // :help ui-events msg_set_pos: "`scrolled` indicates whether the message
    // area has been scrolled to cover other grids ... The Builtin TUI draws a
    // full line filled with `sep_char` and hl-MsgSeparator highlight."
    // Neovim's compositor draws it on row-1 only when scrolled and row > 0.
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(10, 6);
    try grid.resizeGrid(3, 10, 6);
    try hl.setGroup("MsgSeparator", 9);
    const sep_id = grid_mod.MSG_SEP_GRID_ID;

    const t = try arena.alloc(mp.Value, 6);
    t[0] = .{ .int = 3 };
    t[1] = .{ .int = 4 };
    t[2] = .{ .bool = true };
    t[3] = .{ .str = "\xe2\x94\x80" }; // U+2500
    t[4] = .{ .int = 200 };
    t[5] = .{ .int = 7 };
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_set_pos", t));

    const pos = grid.win_pos.get(sep_id).?;
    try std.testing.expectEqual(@as(u32, 3), pos.row);
    try std.testing.expectEqual(@as(u32, 0), pos.col);
    try std.testing.expectEqual(@as(i64, 1), pos.anchor_grid);
    try std.testing.expect(!pos.mouse_enabled);
    const layer = grid.win_layer.get(sep_id).?;
    try std.testing.expectEqual(@as(i64, 200), layer.zindex);
    try std.testing.expectEqual(@as(i64, 7), layer.compindex);
    const sg = grid.sub_grids.getPtr(sep_id).?;
    try std.testing.expectEqual(@as(u32, 1), sg.rows);
    try std.testing.expectEqual(@as(u32, 6), sg.cols);
    for (sg.cells[0..6]) |c| {
        try std.testing.expectEqual(@as(u32, 0x2500), c.cp);
        try std.testing.expectEqual(@as(u32, 9), c.hl);
    }
    try std.testing.expect(sg.isRowDirty(0));

    // Resent unchanged: the row keeps its contents and is not dirtied again.
    sg.clearDirty();
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_set_pos", t));
    try std.testing.expect(!grid.sub_grids.getPtr(sep_id).?.isRowDirty(0));

    // No longer scrolled: the separator goes away.
    t[2] = .{ .bool = false };
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_set_pos", t));
    try std.testing.expect(!grid.win_pos.contains(sep_id));
    try std.testing.expectEqual(@as(i64, 0), grid.msg_sep_owner);

    // Scrolled at row 0 has no row above it: no separator.
    t[1] = .{ .int = 0 };
    t[2] = .{ .bool = true };
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_set_pos", t));
    try std.testing.expect(!grid.win_pos.contains(sep_id));

    // Destroying the message grid takes its separator with it.
    t[1] = .{ .int = 5 };
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "msg_set_pos", t));
    try std.testing.expect(grid.win_pos.contains(sep_id));
    const d = try arena.alloc(mp.Value, 1);
    d[0] = .{ .int = 3 };
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "grid_destroy", d));
    try std.testing.expect(!grid.win_pos.contains(sep_id));
}

test "win_viewport_margins stores the four margins, clamped to the grid on read" {
    // :help ui-events win_viewport_margins: [grid, win, top, bottom, left,
    // right] are the rows/columns of the grid outside the viewport.
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(10, 20);
    try grid.resizeGrid(2, 6, 8);

    const t = try arena.alloc(mp.Value, 6);
    t[0] = .{ .int = 2 };
    t[1] = .{ .int = 1000 };
    t[2] = .{ .int = 1 }; // top (winbar)
    t[3] = .{ .int = 0 };
    t[4] = .{ .int = 0 };
    t[5] = .{ .int = 99 }; // larger than the grid
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "win_viewport_margins", t));
    const m = grid.getViewportMargins(2);
    try std.testing.expectEqual(@as(u32, 1), m.top);
    try std.testing.expectEqual(@as(u32, 0), m.bottom);
    try std.testing.expectEqual(@as(u32, 8), m.right);
}

test "win_viewport_margins sent before the grid exists is kept until it does" {
    // Zonvie rule (grid.zig setViewportMargins): Neovim announces a new
    // window's margins before the grid_resize that creates it and only
    // resends them on change, so they are kept for a grid not created yet.
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(10, 20);

    const t = try arena.alloc(mp.Value, 6);
    t[0] = .{ .int = 4 };
    t[1] = .{ .int = 1001 };
    t[2] = .{ .int = 1 };
    t[3] = .{ .int = 0 };
    t[4] = .{ .int = 0 };
    t[5] = .{ .int = 0 };
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "win_viewport_margins", t));
    // No grid yet: nothing to report.
    try std.testing.expectEqual(@as(u32, 0), grid.getViewportMargins(4).top);
    try grid.resizeGrid(4, 6, 8);
    try std.testing.expectEqual(@as(u32, 1), grid.getViewportMargins(4).top);
}

test "win_viewport_margins applies a non-integer margin as zero" {
    // The spec does not say what a malformed tuple means. Zonvie's current
    // rule, pinned here so a change to it is deliberate: the grid id must be
    // an Integer, and any margin that is not one is read as 0 and the tuple
    // applied (unlike win_viewport, which skips the whole tuple).
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(10, 20);
    try grid.resizeGrid(2, 6, 8);

    const t = try arena.alloc(mp.Value, 6);
    t[0] = .{ .int = 2 };
    t[1] = .{ .int = 1000 };
    t[2] = .{ .str = "junk" };
    t[3] = .{ .int = 2 };
    t[4] = .{ .int = 0 };
    t[5] = .{ .int = 0 };
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "win_viewport_margins", t));
    try std.testing.expectEqual(@as(u32, 0), grid.getViewportMargins(2).top);
    try std.testing.expectEqual(@as(u32, 2), grid.getViewportMargins(2).bottom);

    // A non-integer grid id is the one field that skips the tuple.
    const bad = try arena.dupe(mp.Value, t);
    bad[0] = .{ .str = "junk" };
    bad[3] = .{ .int = 5 };
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "win_viewport_margins", bad));
    try std.testing.expectEqual(@as(u32, 2), grid.getViewportMargins(2).bottom);
}

test "win_close stops tracking an ext_windows grid, win_hide keeps it for the re-show" {
    // :help ui-events: win_hide "can be shown again later"; win_close
    // "Close the window". Zonvie rule built on that: both stop placing the
    // grid, and only a close forgets the ext_windows mapping a later win_pos
    // restores the window from.
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(10, 20);
    try grid.resizeGrid(2, 4, 8);
    try grid.resizeGrid(3, 4, 8);
    try grid.setWinPos(2, 1000, 0, 0);
    try grid.setWinPos(3, 1001, 4, 0);
    try grid.ext_windows_grids.put(std.testing.allocator, 2, 1000);
    try grid.ext_windows_grids.put(std.testing.allocator, 3, 1001);

    const hide = try arena.alloc(mp.Value, 1);
    hide[0] = .{ .int = 2 };
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "win_hide", hide));
    try std.testing.expect(!grid.win_pos.contains(2));
    try std.testing.expect(grid.ext_windows_grids.contains(2));
    try std.testing.expect(!grid.composited_win_closed);

    const close = try arena.alloc(mp.Value, 1);
    close[0] = .{ .int = 3 };
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "win_close", close));
    try std.testing.expect(!grid.win_pos.contains(3));
    try std.testing.expect(!grid.ext_windows_grids.contains(3));
    // Grid 3 was a composited (split, non-float) window: the promotion step
    // in rpc_session reads this to drop Neovim's fallback grid 2.
    try std.testing.expect(grid.composited_win_closed);
}

test "win_close of a float does not count as closing a composited window" {
    // Zonvie rule: composited_win_closed means a split that drew on grid 1
    // went away; a float (win_layer) closing is not that.
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(10, 20);
    try grid.resizeGrid(5, 2, 4);
    try grid.setWinFloatPos(5, 1002, 1, 1, 50, 0, 1, true);

    const close = try arena.alloc(mp.Value, 1);
    close[0] = .{ .int = 5 };
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "win_close", close));
    try std.testing.expect(!grid.win_pos.contains(5));
    try std.testing.expect(!grid.composited_win_closed);
}

test "a mode_info_set whose cursor_style_enabled is not a Boolean is skipped" {
    // :help ui-events mode_info_set: "cursor_style_enabled is a boolean".
    // Anything else is a malformed tuple: neither the flag nor the table
    // may change, including an int that a lenient decoder would read as
    // true.
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();

    grid.cursor_style_enabled = false;
    try grid.mode_infos.append(grid.alloc, .{ .shape = .vertical, .cell_percentage = 25 });

    const modes = try arena.alloc(mp.Value, 2);
    for (modes) |*m| m.* = .{ .map = &[_]mp.Pair{} };
    const first = [_]mp.Value{ .{ .int = 1 }, .{ .str = "true" }, .nil };
    for (first) |f| {
        const t = try arena.alloc(mp.Value, 2);
        t[0] = f;
        t[1] = .{ .arr = modes };
        try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "mode_info_set", t));
        try std.testing.expect(!grid.cursor_style_enabled);
        try std.testing.expectEqual(@as(usize, 1), grid.mode_infos.items.len);
    }

    // Control: the Boolean form applies.
    const t = try arena.alloc(mp.Value, 2);
    t[0] = .{ .bool = true };
    t[1] = .{ .arr = modes };
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "mode_info_set", t));
    try std.testing.expect(grid.cursor_style_enabled);
    try std.testing.expectEqual(@as(usize, 2), grid.mode_infos.items.len);
}

test "an out-of-range coordinate in grid_cursor_goto, win_pos or grid_scroll is logged when it is dropped" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(4, 4);

    const Count = struct {
        n: u32 = 0,
        fn cb(ctx: ?*anyopaque, p: [*]const u8, len: usize) callconv(.c) void {
            if (std.mem.startsWith(u8, p[0..len], "[redraw] ")) @as(*@This(), @ptrCast(@alignCast(ctx.?))).n += 1;
        }
    };
    var count = Count{};
    var log = Logger{ .cb = Count.cb, .ctx = &count };
    const beyond_u32: i64 = @as(i64, std.math.maxInt(u32)) + 1;

    const goto = try arena.alloc(mp.Value, 3);
    goto[0] = .{ .int = 1 };
    goto[1] = .{ .int = beyond_u32 };
    goto[2] = .{ .int = 0 };
    try runRedrawEventsLogged(&grid, &hl, arena, try testEvent(arena, "grid_cursor_goto", goto), &log);
    try std.testing.expectEqual(@as(u32, 1), count.n);

    const pos = try arena.alloc(mp.Value, 6);
    pos[0] = .{ .int = 1 };
    pos[1] = .{ .int = 1000 };
    pos[2] = .{ .int = 0 };
    pos[3] = .{ .int = -1 };
    pos[4] = .{ .int = 4 };
    pos[5] = .{ .int = 4 };
    try runRedrawEventsLogged(&grid, &hl, arena, try testEvent(arena, "win_pos", pos), &log);
    try std.testing.expectEqual(@as(u32, 2), count.n);

    const scroll = try arena.alloc(mp.Value, 7);
    scroll[0] = .{ .int = 1 };
    scroll[1] = .{ .int = 0 };
    scroll[2] = .{ .int = 4 };
    scroll[3] = .{ .int = 0 };
    scroll[4] = .{ .int = 4 };
    scroll[5] = .{ .int = beyond_u32 };
    scroll[6] = .{ .int = 0 };
    try runRedrawEventsLogged(&grid, &hl, arena, try testEvent(arena, "grid_scroll", scroll), &log);
    try std.testing.expectEqual(@as(u32, 3), count.n);

    // Control: a well-formed scroll logs no drop.
    try runRedrawEventsLogged(&grid, &hl, arena, try testGridScrollEvent(arena, 0, 4, 0, 4, 1, 0), &log);
    try std.testing.expectEqual(@as(u32, 3), count.n);
}

fn testIntEvent(arena: std.mem.Allocator, name: []const u8, args: []const i64) ![]mp.Value {
    const t = try arena.alloc(mp.Value, args.len);
    for (args, t) |a, *v| v.* = .{ .int = a };
    return testEvent(arena, name, t);
}

test "win_pos records the split frame and queues a font query" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(20, 10);

    try runRedrawEvents(&grid, &hl, arena, try testIntEvent(arena, "grid_resize", &.{ 2, 20, 10 }));
    try runRedrawEvents(&grid, &hl, arena, try testIntEvent(arena, "win_pos", &.{ 2, 1000, 0, 0, 20, 10 }));
    try std.testing.expectEqual(@as(u32, 10), grid.win_frames.get(2).?.rows);
    try std.testing.expectEqual(@as(u32, 20), grid.win_frames.get(2).?.cols);
    try std.testing.expectEqualSlices(i64, &.{1000}, grid.font_query_wanted.items);
}

// window.c win_setheight_win/win_setwidth_win send win_resize for any
// non-floating window under ext_windows, including the first window, which
// no win_split ever named (`:resize`, CTRL-W _, 'winheight' on win_enter).
test "win_resize on a window no win_split named leaves it composited" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(20, 10);

    try runRedrawEvents(&grid, &hl, arena, try testIntEvent(arena, "grid_resize", &.{ 2, 20, 10 }));
    try runRedrawEvents(&grid, &hl, arena, try testIntEvent(arena, "win_pos", &.{ 2, 1000, 0, 0, 20, 10 }));
    try runRedrawEvents(&grid, &hl, arena, try testIntEvent(arena, "win_resize", &.{ 1000, 2, 20, 5 }));

    try std.testing.expect(!grid.isExternalGrid(2));
    try std.testing.expect(grid.win_pos.contains(2));
    try std.testing.expect(!grid.ext_windows_grids.contains(2));
    // The resize request reaches nvim_ui_try_resize_grid regardless.
    try std.testing.expectEqual(@as(usize, 1), grid.pending_grid_resizes.items.len);
}

// Tab re-entry: window.c sends win_hide for the leaving tab's windows and
// win_pos (ui_ext_win_position) for the entered tab's; no win_split repeats.
test "a split window hidden by a tab switch is external again on its next win_pos" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(20, 10);

    try runRedrawEvents(&grid, &hl, arena, try testIntEvent(arena, "grid_resize", &.{ 3, 20, 5 }));
    try runRedrawEvents(&grid, &hl, arena, try testIntEvent(arena, "win_split", &.{ 1000, 2, 1001, 3, 0 }));
    try std.testing.expect(grid.isExternalGrid(3));
    try std.testing.expect(!grid.isExternalGrid(2));

    try runRedrawEvents(&grid, &hl, arena, try testIntEvent(arena, "win_hide", &.{3}));
    try std.testing.expect(!grid.isExternalGrid(3));

    try runRedrawEvents(&grid, &hl, arena, try testIntEvent(arena, "win_pos", &.{ 3, 1001, 4, 2, 20, 5 }));
    try std.testing.expect(grid.isExternalGrid(3));
    try std.testing.expect(!grid.win_pos.contains(3));
    try std.testing.expectEqual(@as(i32, 4), grid.external_grids.get(3).?.start_row);
}

// ---------------------------------------------------------------------------
// Cell-age stamp tests
//
// These drive real `grid_line` events through handleRedraw so the gates are
// exercised where they actually run.
// ---------------------------------------------------------------------------

/// Arm stamping and set the mode, so each test can knock out one gate.
fn armCellStamps(grid: *Grid, mode: []const u8) void {
    grid.shader_inputs_enabled = true;
    grid.resetCellStamps();
    @memset(&grid.current_mode_name, 0);
    const n = @min(mode.len, grid.current_mode_name.len - 1);
    @memcpy(grid.current_mode_name[0..n], mode[0..n]);
}

test "cell stamps record the span a keystroke wrote in insert mode" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(2, 20);
    armCellStamps(&grid, "insert");

    const cells = [_]mp.Value{try testCell(arena, "a", 0, null)};
    var events = [_]mp.Value{try testGridLineEvent(arena, 1, 0, 3, &cells)};
    try runRedrawEvents(&grid, &hl, arena, &events);

    try std.testing.expect(!grid.cell_stamp_clear);
    try std.testing.expectEqual(@as(usize, 1), grid.cell_stamp_count);
    try std.testing.expectEqual(@as(u16, 0), grid.cell_stamps[0].row);
    try std.testing.expectEqual(@as(u16, 3), grid.cell_stamps[0].col);
    try std.testing.expectEqual(@as(u16, 1), grid.cell_stamps[0].count);
    try std.testing.expectEqual(@as(i16, 1), grid.cell_stamps[0].grid);
}

test "cell stamps count repeat-expanded cells, not tuple entries" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(2, 20);
    armCellStamps(&grid, "insert");

    grid.cursor_row = 1;
    const cells = [_]mp.Value{try testCell(arena, "x", 0, 4)};
    var events = [_]mp.Value{try testGridLineEvent(arena, 1, 1, 2, &cells)};
    try runRedrawEvents(&grid, &hl, arena, &events);

    try std.testing.expectEqual(@as(usize, 1), grid.cell_stamp_count);
    try std.testing.expectEqual(@as(u16, 1), grid.cell_stamps[0].row);
    try std.testing.expectEqual(@as(u16, 2), grid.cell_stamps[0].col);
    try std.testing.expectEqual(@as(u16, 4), grid.cell_stamps[0].count);
}

test "gate 1: a flush made only of small grid_line writes is deliverable in any mode" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(2, 20);
    // Normal mode: `x` is still a keystroke edit and gets its halo.
    armCellStamps(&grid, "normal");

    const cells = [_]mp.Value{try testCell(arena, "a", 0, null)};
    var events = [_]mp.Value{try testGridLineEvent(arena, 1, 0, 3, &cells)};
    try runRedrawEvents(&grid, &hl, arena, &events);

    try std.testing.expectEqual(@as(usize, 1), grid.cell_stamp_count);
    try std.testing.expect(!grid.cell_stamp_clear);
    try std.testing.expect(!grid.cellStampGridCleared(1));
}

test "gate 1: a flush that also scrolled is not an edit and clears instead" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(4, 20);
    armCellStamps(&grid, "insert");

    // The same small grid_line as above, but the batch also carries a
    // grid_scroll: the screen content moved, so nothing may be stamped and
    // any existing ghost must be dropped.
    const cells = [_]mp.Value{try testCell(arena, "a", 0, null)};
    var events = [_]mp.Value{
        (try testGridScrollEvent(arena, 0, 2, 0, 20, 1, 0))[0],
        try testGridLineEvent(arena, 1, 0, 3, &cells),
    };
    try runRedrawEvents(&grid, &hl, arena, &events);

    try std.testing.expect(grid.cellStampGridCleared(1));
    var out: [grid_mod.cell_stamp_delivery_capacity]grid_mod.CellStamp = undefined;
    const n = grid.buildCellStampDelivery(&out);
    // One clear marker for the main texture, and the stamp is dropped.
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(u16, 0), out[0].count);
    try std.testing.expectEqual(@as(i16, 1), out[0].grid);
}

test "a non-edit on the main window does not clear an external grid's stamps" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(4, 20);
    try grid.resizeGrid(7, 3, 10);
    _ = try grid.setWinExternalPos(7, 1000);
    armCellStamps(&grid, "insert");
    grid.cursor_grid = 7;
    grid.cursor_row = 1;

    // The float is typed into, and the same batch scrolls the MAIN grid
    // (the ruler repaint that follows every keystroke, say).
    const cells = [_]mp.Value{try testCell(arena, "a", 0, null)};
    var events = [_]mp.Value{
        try testGridLineEvent(arena, 7, 1, 3, &cells),
        (try testGridScrollEvent(arena, 0, 2, 0, 20, 1, 0))[0],
    };
    try runRedrawEvents(&grid, &hl, arena, &events);

    try std.testing.expect(grid.cellStampGridCleared(1));
    try std.testing.expect(!grid.cellStampGridCleared(7));
    var out: [grid_mod.cell_stamp_delivery_capacity]grid_mod.CellStamp = undefined;
    const n = grid.buildCellStampDelivery(&out);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(@as(u16, 0), out[0].count); // clear main
    try std.testing.expectEqual(@as(i16, 1), out[0].grid);
    try std.testing.expectEqual(@as(i16, 7), out[1].grid); // the float's stamp survives
    try std.testing.expectEqual(@as(u16, 1), out[1].count);
    try std.testing.expectEqual(@as(u16, 3), out[1].col);
}

/// Root 10 x 20; grid 3 (3 x 8, win 1003) a split at row 5 col 10 with the
/// cursor on its row 1; stamping armed in insert mode.
fn setUpShaderWinStamps(grid: *Grid, assigned: bool) !void {
    try grid.resize(10, 20);
    try grid.resizeGrid(3, 3, 8);
    try grid.setWinPos(3, 1003, 5, 10);
    armCellStamps(grid, "insert");
    grid.cursor_grid = 3;
    grid.cursor_row = 1;
    grid.shader_chain_win_count = 0;
    if (assigned) {
        grid.shader_chain_wins[0] = 1003;
        grid.shader_chain_win_count = 1;
    }
}

test "shader win: an edit in an assigned split is stamped for the surface and for the grid" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try setUpShaderWinStamps(&grid, true);

    const cells = [_]mp.Value{try testCell(arena, "x", 0, 2)};
    var events = [_]mp.Value{try testGridLineEvent(arena, 3, 1, 2, &cells)};
    try runRedrawEvents(&grid, &hl, arena, &events);

    var out: [grid_mod.cell_stamp_delivery_capacity]grid_mod.CellStamp = undefined;
    const n = grid.buildCellStampDelivery(&out);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(grid_mod.CellStamp{ .grid = 1, .row = 6, .col = 12, .count = 2 }, out[0]);
    try std.testing.expectEqual(grid_mod.CellStamp{ .grid = 3, .row = 1, .col = 2, .count = 2 }, out[1]);
}

test "shader win: two edited rows in an assigned split still stamp" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try setUpShaderWinStamps(&grid, true);

    // max_stamped_rows (2) surface rows; the grid copies take no row slot.
    const a = [_]mp.Value{try testCell(arena, "x", 0, null)};
    const b = [_]mp.Value{try testCell(arena, "y", 0, null)};
    var events = [_]mp.Value{
        try testGridLineEvent(arena, 3, 1, 2, &a),
        try testGridLineEvent(arena, 3, 2, 3, &b),
    };
    try runRedrawEvents(&grid, &hl, arena, &events);

    try std.testing.expect(!grid.cell_stamp_clear);
    var out: [grid_mod.cell_stamp_delivery_capacity]grid_mod.CellStamp = undefined;
    const n = grid.buildCellStampDelivery(&out);
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expectEqual(grid_mod.CellStamp{ .grid = 1, .row = 6, .col = 12, .count = 1 }, out[0]);
    try std.testing.expectEqual(grid_mod.CellStamp{ .grid = 3, .row = 1, .col = 2, .count = 1 }, out[1]);
    try std.testing.expectEqual(grid_mod.CellStamp{ .grid = 1, .row = 7, .col = 13, .count = 1 }, out[2]);
    try std.testing.expectEqual(grid_mod.CellStamp{ .grid = 3, .row = 2, .col = 3, .count = 1 }, out[3]);
}

test "shader win: a bulk clear of the surface also clears the assigned grid's texture" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try setUpShaderWinStamps(&grid, true);

    // The edit in grid 3 shares its flush with a scroll of grid 1.
    const cells = [_]mp.Value{try testCell(arena, "x", 0, null)};
    var events = [_]mp.Value{
        try testGridLineEvent(arena, 3, 1, 2, &cells),
        (try testGridScrollEvent(arena, 0, 2, 0, 20, 1, 0))[0],
    };
    try runRedrawEvents(&grid, &hl, arena, &events);

    var out: [grid_mod.cell_stamp_delivery_capacity]grid_mod.CellStamp = undefined;
    const n = grid.buildCellStampDelivery(&out);
    // A clear marker for the surface and one for grid 3; both stamps dropped.
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(grid_mod.CellStamp{ .grid = 1, .row = 0, .col = 0, .count = 0 }, out[0]);
    try std.testing.expectEqual(grid_mod.CellStamp{ .grid = 3, .row = 0, .col = 0, .count = 0 }, out[1]);
}

test "shader win: no grid stamp is recorded while nothing is assigned" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try setUpShaderWinStamps(&grid, false);

    const cells = [_]mp.Value{try testCell(arena, "x", 0, 2)};
    var events = [_]mp.Value{
        try testGridLineEvent(arena, 3, 1, 2, &cells),
    };
    try runRedrawEvents(&grid, &hl, arena, &events);
    try std.testing.expectEqual(@as(usize, 1), grid.cell_stamp_count);
    try std.testing.expectEqual(grid_mod.CellStamp{ .grid = 1, .row = 6, .col = 12, .count = 2 }, grid.cell_stamps[0]);

    // A surface clear gives one marker only: no grid has a chain.
    grid.noteNonEditRedraw(1);
    var out: [grid_mod.cell_stamp_delivery_capacity]grid_mod.CellStamp = undefined;
    const n = grid.buildCellStampDelivery(&out);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(i16, 1), out[0].grid);
}

test "rows away from the cursor (showmode, ruler) neither stamp nor clear" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(6, 12);
    armCellStamps(&grid, "insert");
    grid.cursor_row = 0;

    // What a single `a` keystroke emits besides the edit: a full-width
    // "-- INSERT --" on the last row and a ruler update on the row above.
    // Neither is near the cursor, so the flush must stay a clean edit.
    const showmode = [_]mp.Value{try testCell(arena, "-", 0, 12)};
    const ruler = [_]mp.Value{try testCell(arena, "1", 0, 3)};
    const edit = [_]mp.Value{try testCell(arena, "Z", 0, null)};
    var events = [_]mp.Value{
        try testGridLineEvent(arena, 1, 5, 0, &showmode),
        try testGridLineEvent(arena, 1, 4, 8, &ruler),
        try testGridLineEvent(arena, 1, 0, 5, &edit),
    };
    try runRedrawEvents(&grid, &hl, arena, &events);

    try std.testing.expectEqual(@as(usize, 1), grid.cell_stamp_count);
    try std.testing.expectEqual(@as(u16, 0), grid.cell_stamps[0].row);
    try std.testing.expectEqual(@as(u16, 5), grid.cell_stamps[0].col);
    try std.testing.expect(!grid.cell_stamp_clear);
    try std.testing.expect(!grid.cellStampGridCleared(1));
}

test "only cells whose content changed are stamped, not the whole resent span" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(2, 20);
    grid.cursor_row = 0;

    // Seed "abcd" at cols 2..5 without stamping.
    grid.shader_inputs_enabled = false;
    const seed = [_]mp.Value{
        try testCell(arena, "a", 0, null), try testCell(arena, "b", 0, null),
        try testCell(arena, "c", 0, null), try testCell(arena, "d", 0, null),
    };
    var seed_ev = [_]mp.Value{try testGridLineEvent(arena, 1, 0, 2, &seed)};
    try runRedrawEvents(&grid, &hl, arena, &seed_ev);

    // Neovim resends "abc" unchanged and only the last cell differs ("X").
    armCellStamps(&grid, "insert");
    const resend = [_]mp.Value{
        try testCell(arena, "a", 0, null), try testCell(arena, "b", 0, null),
        try testCell(arena, "c", 0, null), try testCell(arena, "X", 0, null),
    };
    var ev = [_]mp.Value{try testGridLineEvent(arena, 1, 0, 2, &resend)};
    try runRedrawEvents(&grid, &hl, arena, &ev);

    try std.testing.expectEqual(@as(usize, 1), grid.cell_stamp_count);
    try std.testing.expectEqual(@as(u16, 5), grid.cell_stamps[0].col);
    try std.testing.expectEqual(@as(u16, 1), grid.cell_stamps[0].count);
}

test "a highlight-only change on an already-drawn glyph is not an edit (IME commit)" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(2, 20);
    grid.cursor_row = 0;

    // The preedit is drawn with hl 7 (underlined) — that IS typing, so it
    // stamps.
    armCellStamps(&grid, "insert");
    const preedit = [_]mp.Value{
        try testCell(arena, "\u{3042}", 7, null), try testCell(arena, "\u{3044}", 7, null),
    };
    var ev1 = [_]mp.Value{try testGridLineEvent(arena, 1, 0, 2, &preedit)};
    try runRedrawEvents(&grid, &hl, arena, &ev1);
    try std.testing.expectEqual(@as(usize, 1), grid.cell_stamp_count);
    try std.testing.expectEqual(@as(u16, 2), grid.cell_stamps[0].count);

    // Enter commits: the same glyphs come back with the normal hl 0. The
    // glyphs are already on screen, so nothing is stamped.
    grid.resetCellStamps();
    const commit = [_]mp.Value{
        try testCell(arena, "\u{3042}", 0, null), try testCell(arena, "\u{3044}", 0, null),
    };
    var ev2 = [_]mp.Value{try testGridLineEvent(arena, 1, 0, 2, &commit)};
    try runRedrawEvents(&grid, &hl, arena, &ev2);
    try std.testing.expectEqual(@as(usize, 0), grid.cell_stamp_count);

    // Sanity: a real change in the same span still stamps that cell only.
    const edit = [_]mp.Value{
        try testCell(arena, "\u{3042}", 0, null), try testCell(arena, "\u{3046}", 0, null),
    };
    var ev3 = [_]mp.Value{try testGridLineEvent(arena, 1, 0, 2, &edit)};
    try runRedrawEvents(&grid, &hl, arena, &ev3);
    try std.testing.expectEqual(@as(usize, 1), grid.cell_stamp_count);
    try std.testing.expectEqual(@as(u16, 3), grid.cell_stamps[0].col);
    try std.testing.expectEqual(@as(u16, 1), grid.cell_stamps[0].count);
}

test "an external grid stamps under its own id with grid-local coordinates" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(2, 20);
    try grid.resizeGrid(7, 3, 10);
    _ = try grid.setWinExternalPos(7, 1000);
    armCellStamps(&grid, "insert");

    // Cursor elsewhere (main grid): the external grid's row is not near it.
    grid.cursor_grid = 1;
    grid.cursor_row = 1;
    const cells = [_]mp.Value{try testCell(arena, "a", 0, null)};
    var ev1 = [_]mp.Value{try testGridLineEvent(arena, 7, 1, 3, &cells)};
    try runRedrawEvents(&grid, &hl, arena, &ev1);
    try std.testing.expectEqual(@as(usize, 0), grid.cell_stamp_count);

    // Cursor on the external grid, same row: stamped under grid 7, local
    // row/col, untouched by the main window's cursor row.
    grid.resetCellStamps();
    grid.cursor_grid = 7;
    grid.cursor_row = 1;
    const cells2 = [_]mp.Value{try testCell(arena, "b", 0, null)};
    var ev2 = [_]mp.Value{try testGridLineEvent(arena, 7, 1, 3, &cells2)};
    try runRedrawEvents(&grid, &hl, arena, &ev2);
    try std.testing.expectEqual(@as(usize, 1), grid.cell_stamp_count);
    try std.testing.expectEqual(@as(i16, 7), grid.cell_stamps[0].grid);
    try std.testing.expectEqual(@as(u16, 1), grid.cell_stamps[0].row);
    try std.testing.expectEqual(@as(u16, 3), grid.cell_stamps[0].col);
    try std.testing.expectEqual(@as(u16, 1), grid.cell_stamps[0].count);
}

test "a grid_line row that would overflow screen space neither panics nor stamps" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(4, 20);
    armCellStamps(&grid, "insert");
    grid.cursor_grid = 1;
    grid.cursor_row = 0;

    // maxInt(u32) passes checkedU32; the stamp block used to compute
    // `row + o.row` and `screen_row + 1` on it and trap in a safe build.
    const cells = [_]mp.Value{try testCell(arena, "a", 0, null)};
    var events = [_]mp.Value{try testGridLineEvent(arena, 1, std.math.maxInt(u32), 0, &cells)};
    try runRedrawEvents(&grid, &hl, arena, &events);

    try std.testing.expectEqual(@as(usize, 0), grid.cell_stamp_count);
    try std.testing.expect(!grid.cellStampGridCleared(1));
}

test "a composited float row that would overflow when offset by win_pos neither panics nor stamps" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(4, 20);
    // A composited float placed with a non-zero win_pos row: the stamp block
    // adds that origin to the event's row. maxInt(u32) + 2 wrapped.
    try grid.resizeGrid(3, 2, 10);
    try grid.setWinPos(3, 1000, 2, 0);
    armCellStamps(&grid, "insert");
    grid.cursor_grid = 1;
    grid.cursor_row = 2;

    const cells = [_]mp.Value{try testCell(arena, "a", 0, null)};
    var events = [_]mp.Value{try testGridLineEvent(arena, 3, std.math.maxInt(u32), 0, &cells)};
    try runRedrawEvents(&grid, &hl, arena, &events);

    try std.testing.expectEqual(@as(usize, 0), grid.cell_stamp_count);
    try std.testing.expect(!grid.cellStampGridCleared(1));
}

test "a cursor on a composited float at a hostile row neither panics nor stamps" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(4, 20);
    try grid.resizeGrid(3, 2, 10);
    try grid.setWinPos(3, 1000, 1, 0);
    armCellStamps(&grid, "insert");
    // The cursor sits on the float; the stamp block adds the float's
    // win_pos row to cursor_row to compare in screen space. setCursor
    // bounds-checks, so plant the hostile value directly, as a torn or
    // stale field would.
    grid.cursor_grid = 3;
    grid.cursor_row = std.math.maxInt(u32);

    const cells = [_]mp.Value{try testCell(arena, "a", 0, null)};
    var events = [_]mp.Value{try testGridLineEvent(arena, 1, 0, 3, &cells)};
    try runRedrawEvents(&grid, &hl, arena, &events);

    try std.testing.expectEqual(@as(usize, 0), grid.cell_stamp_count);
    try std.testing.expect(!grid.cellStampGridCleared(1));
}

test "gate 2: a sub-grid with no screen position stamps nothing" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(2, 20);
    armCellStamps(&grid, "insert");

    const cells = [_]mp.Value{try testCell(arena, "a", 0, null)};
    var events = [_]mp.Value{try testGridLineEvent(arena, 7, 0, 3, &cells)};
    try runRedrawEvents(&grid, &hl, arena, &events);

    try std.testing.expectEqual(@as(usize, 0), grid.cell_stamp_count);
}

test "a composited grid in its own font stamps nothing on the main texture" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(4, 20);
    try grid.resizeGrid(3, 2, 10);
    try grid.setWinPos(3, 1000, 1, 5);
    armCellStamps(&grid, "insert");
    grid.cursor_grid = 3;
    grid.cursor_row = 1;

    // In global cells it stamps the main texture at its win_pos offset.
    const cells = [_]mp.Value{try testCell(arena, "a", 0, null)};
    var ev1 = [_]mp.Value{try testGridLineEvent(arena, 3, 1, 3, &cells)};
    try runRedrawEvents(&grid, &hl, arena, &ev1);
    try std.testing.expectEqual(@as(usize, 1), grid.cell_stamp_count);

    // In its own font its cells are not on the lattice the main texture is
    // indexed by.
    grid.resetCellStamps();
    try grid.grid_fonts.put(grid.alloc, 3, .{ .win_id = 1000, .font_id = 2, .mode = .scale_view, .cell_w_px = 5, .cell_h_px = 10, .frame_rows = 1, .frame_cols = 5 });
    const cells2 = [_]mp.Value{try testCell(arena, "b", 0, null)};
    var ev2 = [_]mp.Value{try testGridLineEvent(arena, 3, 1, 3, &cells2)};
    try runRedrawEvents(&grid, &hl, arena, &ev2);
    try std.testing.expectEqual(@as(usize, 0), grid.cell_stamp_count);
    try std.testing.expect(!grid.cellStampGridCleared(1));
}

test "gate 3: a full-row rewrite clears instead of stamping" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(2, 8);
    armCellStamps(&grid, "insert");

    const cells = [_]mp.Value{try testCell(arena, "y", 0, 8)};
    var events = [_]mp.Value{try testGridLineEvent(arena, 1, 0, 0, &cells)};
    try runRedrawEvents(&grid, &hl, arena, &events);

    try std.testing.expect(grid.cell_stamp_clear);
    try std.testing.expectEqual(@as(usize, 0), grid.cell_stamp_count);
}

test "gate 3: a whole-row resend that changed a few cells stamps those cells (insert at column 0)" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(2, 8);
    grid.cursor_row = 0;

    // Seed "hello" at col 0 without stamping.
    grid.shader_inputs_enabled = false;
    const seed = [_]mp.Value{
        try testCell(arena, "h", 0, null), try testCell(arena, "e", 0, null),
        try testCell(arena, "l", 0, null), try testCell(arena, "l", 0, null),
        try testCell(arena, "o", 0, null), try testCell(arena, " ", 0, 3),
    };
    var seed_ev = [_]mp.Value{try testGridLineEvent(arena, 1, 0, 0, &seed)};
    try runRedrawEvents(&grid, &hl, arena, &seed_ev);

    // Typing "x" at column 0: Neovim resends all 8 cells ("xhello  "), but
    // only the span 0..6 shifted — that is 6 of 8, more than half, so this
    // particular insert is a reflow. Overwrite instead: `rx` at column 0
    // resends the row with exactly one changed cell.
    armCellStamps(&grid, "insert");
    const resend = [_]mp.Value{
        try testCell(arena, "x", 0, null), try testCell(arena, "e", 0, null),
        try testCell(arena, "l", 0, null), try testCell(arena, "l", 0, null),
        try testCell(arena, "o", 0, null), try testCell(arena, " ", 0, 3),
    };
    var ev = [_]mp.Value{try testGridLineEvent(arena, 1, 0, 0, &resend)};
    try runRedrawEvents(&grid, &hl, arena, &ev);

    try std.testing.expect(!grid.cell_stamp_clear);
    try std.testing.expectEqual(@as(usize, 1), grid.cell_stamp_count);
    try std.testing.expectEqual(@as(u16, 0), grid.cell_stamps[0].col);
    try std.testing.expectEqual(@as(u16, 1), grid.cell_stamps[0].count);

    // More than half the row changed: bulk.
    grid.resetCellStamps();
    const many = [_]mp.Value{
        try testCell(arena, "a", 0, null), try testCell(arena, "b", 0, null),
        try testCell(arena, "c", 0, null), try testCell(arena, "d", 0, null),
        try testCell(arena, "e", 0, null), try testCell(arena, " ", 0, 3),
    };
    var ev2 = [_]mp.Value{try testGridLineEvent(arena, 1, 0, 0, &many)};
    try runRedrawEvents(&grid, &hl, arena, &ev2);
    try std.testing.expect(grid.cell_stamp_clear);
}

test "gate 4: more rows than the bulk guard allows clears instead of stamping" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(8, 20);
    armCellStamps(&grid, "insert");
    // Rows 0..2 are all within one row of the cursor, so the row guard is
    // what decides, not the cursor-proximity rule.
    grid.cursor_row = 1;

    const n = grid_mod.max_stamped_rows + 1;
    var events: std.ArrayListUnmanaged(mp.Value) = .empty;
    defer events.deinit(arena);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const cells = try arena.alloc(mp.Value, 1);
        cells[0] = try testCell(arena, "z", 0, null);
        try events.append(arena, try testGridLineEvent(arena, 1, i, 0, cells));
    }
    try runRedrawEvents(&grid, &hl, arena, events.items);

    try std.testing.expect(grid.cell_stamp_clear);
    try std.testing.expectEqual(@as(usize, 0), grid.cell_stamp_count);
}

test "gate 4 boundary: exactly max_stamped_rows rows still stamp" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(8, 20);
    armCellStamps(&grid, "insert");
    // Rows 0..2 are all within one row of the cursor, so the row guard is
    // what decides, not the cursor-proximity rule.
    grid.cursor_row = 1;

    var events: std.ArrayListUnmanaged(mp.Value) = .empty;
    defer events.deinit(arena);
    var i: u32 = 0;
    while (i < grid_mod.max_stamped_rows) : (i += 1) {
        const cells = try arena.alloc(mp.Value, 1);
        cells[0] = try testCell(arena, "z", 0, null);
        try events.append(arena, try testGridLineEvent(arena, 1, i, 0, cells));
    }
    try runRedrawEvents(&grid, &hl, arena, events.items);

    try std.testing.expect(!grid.cell_stamp_clear);
    try std.testing.expectEqual(grid_mod.max_stamped_rows, grid.cell_stamp_count);
}

test "opt-out: nothing is recorded while shader inputs are disabled" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(2, 20);
    armCellStamps(&grid, "insert");
    grid.shader_inputs_enabled = false;

    const cells = [_]mp.Value{try testCell(arena, "a", 0, null)};
    var events = [_]mp.Value{try testGridLineEvent(arena, 1, 0, 3, &cells)};
    try runRedrawEvents(&grid, &hl, arena, &events);

    try std.testing.expectEqual(@as(usize, 0), grid.cell_stamp_count);
    try std.testing.expect(!grid.cell_stamp_clear);
}

test "a resent win_external_pos does not clear the main window's stamps" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(4, 20);
    try grid.resizeGrid(7, 3, 10);
    _ = try grid.setWinExternalPos(7, 1000);
    armCellStamps(&grid, "insert");
    grid.cursor_grid = 1;
    grid.cursor_row = 0;

    // Neovim resends win_external_pos for a window that is already external
    // in the flush that follows a keystroke in the main window. Nothing
    // moved on the main window, so the keystroke's stamp must survive.
    const cells = [_]mp.Value{try testCell(arena, "a", 0, null)};
    var events = [_]mp.Value{
        try testGridLineEvent(arena, 1, 0, 3, &cells),
        (try testIntEvent(arena, "win_external_pos", &.{ 7, 1000 }))[0],
    };
    try runRedrawEvents(&grid, &hl, arena, &events);

    try std.testing.expect(!grid.cellStampGridCleared(1));
    try std.testing.expectEqual(@as(usize, 1), grid.cell_stamp_count);
}

test "a window that newly becomes external clears the main window's stamps" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(4, 20);
    try grid.resizeGrid(7, 3, 10);
    armCellStamps(&grid, "insert");

    // Grid 7 leaves the main window: whatever it had composited there is gone.
    var events = [_]mp.Value{(try testIntEvent(arena, "win_external_pos", &.{ 7, 1000 }))[0]};
    try runRedrawEvents(&grid, &hl, arena, &events);

    try std.testing.expect(grid.cellStampGridCleared(1));
}

fn testFloatPosEvent(arena: std.mem.Allocator, grid_id: i64) ![]mp.Value {
    const t = try arena.alloc(mp.Value, 8);
    t[0] = .{ .int = grid_id };
    t[1] = .{ .int = 1000 + grid_id }; // win
    t[2] = .{ .str = "NW" };
    t[3] = .{ .int = 1 }; // anchor_grid
    t[4] = .{ .int = 1 }; // anchor_row
    t[5] = .{ .int = 2 }; // anchor_col
    t[6] = .{ .bool = true }; // mouse_enabled
    t[7] = .{ .int = 50 }; // zindex
    return testEvent(arena, "win_float_pos", t);
}

test "a popup float opening and closing keeps the main window's stamps" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(4, 20);
    armCellStamps(&grid, "insert");
    grid.cursor_grid = 1;
    grid.cursor_row = 0;

    // A completion popup opens with the keystroke: the float only overlays
    // the main window, so the typed cell's stamp must survive.
    const cells = [_]mp.Value{try testCell(arena, "a", 0, null)};
    var line = [_]mp.Value{try testGridLineEvent(arena, 1, 0, 3, &cells)};
    try runRedrawEvents(&grid, &hl, arena, &line);
    try runRedrawEvents(&grid, &hl, arena, try testIntEvent(arena, "grid_resize", &.{ 8, 10, 3 }));
    try runRedrawEvents(&grid, &hl, arena, try testFloatPosEvent(arena, 8));
    try std.testing.expect(!grid.cellStampGridCleared(1));
    try std.testing.expectEqual(@as(usize, 1), grid.cell_stamp_count);

    // The next keystroke closes it again.
    grid.resetCellStamps();
    const cells2 = [_]mp.Value{try testCell(arena, "b", 0, null)};
    var line2 = [_]mp.Value{try testGridLineEvent(arena, 1, 0, 4, &cells2)};
    try runRedrawEvents(&grid, &hl, arena, &line2);
    try runRedrawEvents(&grid, &hl, arena, try testIntEvent(arena, "grid_resize", &.{ 8, 12, 3 }));
    try runRedrawEvents(&grid, &hl, arena, try testIntEvent(arena, "win_close", &.{8}));
    try runRedrawEvents(&grid, &hl, arena, try testIntEvent(arena, "grid_destroy", &.{8}));
    try std.testing.expect(!grid.cellStampGridCleared(1));
    try std.testing.expectEqual(@as(usize, 1), grid.cell_stamp_count);
}

test "moving the float that holds the cursor clears the main window's stamps" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(4, 20);
    try grid.resizeGrid(8, 1, 10);
    try runRedrawEvents(&grid, &hl, arena, try testFloatPosEvent(arena, 8));
    armCellStamps(&grid, "insert");
    grid.cursor_grid = 8;

    // The ghosts typed into this float sit where the float was.
    try runRedrawEvents(&grid, &hl, arena, try testFloatPosEvent(arena, 8));
    try std.testing.expect(grid.cellStampGridCleared(1));
}

test "closing a split window clears the main window's stamps" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();
    try grid.resize(4, 20);
    try grid.resizeGrid(3, 2, 20);
    try runRedrawEvents(&grid, &hl, arena, try testIntEvent(arena, "win_pos", &.{ 3, 1003, 2, 0, 20, 2 }));
    armCellStamps(&grid, "insert");
    grid.cursor_grid = 1;

    // The windows left behind resize into the closed one's rows.
    try runRedrawEvents(&grid, &hl, arena, try testIntEvent(arena, "win_close", &.{3}));
    try std.testing.expect(grid.cellStampGridCleared(1));
}

/// tabline_update tuple with one tab: [curtab, [{tab, name, name_chunks?}], curbuf, []]
fn testTablineTuple(arena: std.mem.Allocator, name: []const u8, name_chunks: ?[]mp.Value) ![]mp.Value {
    const pairs = try arena.alloc(mp.Pair, if (name_chunks != null) 3 else 2);
    pairs[0] = .{ .key = .{ .str = "tab" }, .val = .{ .int = 5 } };
    pairs[1] = .{ .key = .{ .str = "name" }, .val = .{ .str = name } };
    if (name_chunks) |nc| pairs[2] = .{ .key = .{ .str = "name_chunks" }, .val = .{ .arr = nc } };
    const tabs = try arena.alloc(mp.Value, 1);
    tabs[0] = .{ .map = pairs };
    const t = try arena.alloc(mp.Value, 4);
    t[0] = .{ .int = 5 };
    t[1] = .{ .arr = tabs };
    t[2] = .{ .int = 1 };
    t[3] = .{ .arr = &[_]mp.Value{} };
    return t;
}

test "tabline_update keeps name_chunks in order with their attr ids" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();

    const chunks = try arena.alloc(mp.Value, 2);
    chunks[0] = try testChunk(arena, 7, "a\n", 3);
    chunks[1] = try testChunk(arena, 9, "b", 3);
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "tabline_update", try testTablineTuple(arena, "a\nb", chunks)));

    const tab = grid.tabline_state.tabs.items[0];
    try std.testing.expectEqualStrings("a\nb", tab.name);
    try std.testing.expectEqual(@as(usize, 2), tab.chunks.len);
    try std.testing.expectEqual(@as(u32, 7), tab.chunks[0].attr_id);
    try std.testing.expectEqualStrings("a\n", tab.chunks[0].text);
    try std.testing.expectEqual(@as(u32, 9), tab.chunks[1].attr_id);
    try std.testing.expectEqualStrings("b", tab.chunks[1].text);
}

test "tabline_update without name_chunks stores no chunks" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();

    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "tabline_update", try testTablineTuple(arena, "x", null)));
    try std.testing.expectEqual(@as(usize, 1), grid.tabline_state.tabs.items.len);
    try std.testing.expectEqual(@as(usize, 0), grid.tabline_state.tabs.items[0].chunks.len);
}

test "a malformed name_chunks entry is skipped, the rest kept" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    var hl = Highlights.init(std.testing.allocator);
    defer hl.deinit();

    const wrong_attr = try arena.alloc(mp.Value, 2);
    wrong_attr[0] = .{ .str = "7" };
    wrong_attr[1] = .{ .str = "bad-attr" };
    const wrong_text = try arena.alloc(mp.Value, 2);
    wrong_text[0] = .{ .int = 7 };
    wrong_text[1] = .{ .int = 1 };
    const chunks = try arena.alloc(mp.Value, 5);
    chunks[0] = .{ .str = "not-a-chunk" };
    chunks[1] = try testChunk(arena, 7, "short", 1);
    chunks[2] = .{ .arr = wrong_attr };
    chunks[3] = .{ .arr = wrong_text };
    chunks[4] = try testChunk(arena, 9, "ok", 3);
    try runRedrawEvents(&grid, &hl, arena, try testEvent(arena, "tabline_update", try testTablineTuple(arena, "ok", chunks)));

    const tab = grid.tabline_state.tabs.items[0];
    try std.testing.expectEqual(@as(usize, 1), tab.chunks.len);
    try std.testing.expectEqual(@as(u32, 9), tab.chunks[0].attr_id);
    try std.testing.expectEqualStrings("ok", tab.chunks[0].text);
}
