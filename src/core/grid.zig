const std = @import("std");
const Highlights = @import("highlight.zig").Highlights;
const hscroll_ease = @import("hscroll_ease.zig");

/// Reserved grid ID for ext_cmdline (displayed as external window).
/// Using a large negative value to avoid collision with Neovim's grid IDs.
pub const CMDLINE_GRID_ID: i64 = -100;

/// Reserved grid ID for ext_popupmenu (displayed as external window).
pub const POPUPMENU_GRID_ID: i64 = -101;

pub const Cell = struct {
    cp: u32,
    hl: u32,
};

/// Overflow map key: grid_id (full i64) combined with row and col.
/// Uses a struct key with AutoHashMap's default hashing to avoid
/// bit-packing collisions between negative reserved grid IDs and
/// positive Neovim grid IDs.
pub const OverflowKey = struct {
    grid_id: i64,
    row: u32,
    col: u32,
};

/// An overflow entry re-keyed by scrollOverflow after every source key has
/// been staged. Values are inline, so this owns no per-entry allocation.
const OverflowMoved = struct {
    new_key: OverflowKey,
    value: OverflowExtras,
};

/// Per-grid sparse index for `cell_overflow`. The global map remains the
/// value store, while this index makes grid-local probes and scroll/lifecycle
/// operations independent of overflow entries owned by unrelated grids.
const OverflowGridIndex = struct {
    keys: std.ArrayListUnmanaged(OverflowKey) = .empty,
    positions: std.AutoHashMapUnmanaged(OverflowKey, usize) = .{},

    fn deinit(self: *OverflowGridIndex, alloc: std.mem.Allocator) void {
        self.keys.deinit(alloc);
        self.positions.deinit(alloc);
    }

    fn clearRetainingCapacity(self: *OverflowGridIndex) void {
        self.keys.clearRetainingCapacity();
        self.positions.clearRetainingCapacity();
    }
};

/// Inline storage for extra codepoints (after the first) in a multi-codepoint cell.
/// Fixed-size to eliminate per-cell heap allocation on the redraw hot path.
/// 15 elements matches scanEmojiCluster extras and emoji_cluster_buf capacity,
/// covering the longest ZWJ sequences (e.g., kiss with skin tones = 9 extras).
pub const OverflowExtras = struct {
    pub const capacity = 15;
    buf: [capacity]u32 = undefined,
    len: u8 = 0,

    pub fn slice(self: *const OverflowExtras) []const u32 {
        return self.buf[0..self.len];
    }

    pub fn fromSlice(src: []const u32) !OverflowExtras {
        var e = OverflowExtras{};
        if (src.len > e.buf.len) return error.CellClusterTooLong;
        const n: u8 = @intCast(src.len);
        for (0..n) |i| e.buf[i] = src[i];
        e.len = n;
        return e;
    }
};

pub const CursorShape = enum(u8) { block, vertical, horizontal };

// ext_cmdline types

/// A single highlighted chunk in cmdline content (Zig-managed, not C ABI).
pub const CmdlineChunk = struct {
    hl_id: u32,
    text: []const u8,
};

/// State for a single cmdline level.
pub const CmdlineState = struct {
    content: std.ArrayListUnmanaged(CmdlineChunk) = .empty,
    pos: u32 = 0, // cursor position
    firstc: u8 = 0, // ':' '/' '?' etc.
    prompt: []const u8 = "",
    indent: u32 = 0,
    level: u32 = 1,
    prompt_hl_id: u32 = 0,
    // Fixed buffer for special_char (copied from arena memory)
    special_char_buf: [8]u8 = .{0} ** 8,
    special_char_len: u8 = 0,
    special_shift: bool = false,
    visible: bool = false,
    scroll_offset: u32 = 0, // horizontal scroll for cursor-tracking

    pub fn deinit(self: *CmdlineState, alloc: std.mem.Allocator) void {
        // Free all duped text in chunks
        for (self.content.items) |chunk| {
            if (chunk.text.len > 0) {
                alloc.free(chunk.text);
            }
        }
        self.content.deinit(alloc);
        self.content = .empty;
        // Free duped prompt
        if (self.prompt.len > 0) {
            alloc.free(self.prompt);
            self.prompt = "";
        }
    }

    pub fn clear(self: *CmdlineState, alloc: std.mem.Allocator) void {
        // Free all duped text in chunks
        for (self.content.items) |chunk| {
            if (chunk.text.len > 0) {
                alloc.free(chunk.text);
            }
        }
        self.content.clearRetainingCapacity();
        // Free duped prompt
        if (self.prompt.len > 0) {
            alloc.free(self.prompt);
        }
        self.pos = 0;
        self.firstc = 0;
        self.prompt = "";
        self.indent = 0;
        self.prompt_hl_id = 0;
        self.special_char_len = 0;
        self.special_shift = false;
        self.visible = false;
    }

    pub fn getSpecialChar(self: *const CmdlineState) []const u8 {
        return self.special_char_buf[0..self.special_char_len];
    }

    pub fn setSpecialChar(self: *CmdlineState, c: []const u8) void {
        const len = @min(c.len, self.special_char_buf.len);
        @memcpy(self.special_char_buf[0..len], c[0..len]);
        self.special_char_len = @intCast(len);
    }
};

/// State for cmdline block (multi-line input).
pub const CmdlineBlock = struct {
    /// Each line is an array of chunks
    lines: std.ArrayListUnmanaged(std.ArrayListUnmanaged(CmdlineChunk)) = .empty,
    visible: bool = false,

    pub fn deinit(self: *CmdlineBlock, alloc: std.mem.Allocator) void {
        for (self.lines.items) |*line| {
            // Free duped text in each chunk
            for (line.items) |chunk| {
                if (chunk.text.len > 0) {
                    alloc.free(chunk.text);
                }
            }
            line.deinit(alloc);
        }
        self.lines.deinit(alloc);
        self.lines = .empty;
    }

    pub fn clear(self: *CmdlineBlock, alloc: std.mem.Allocator) void {
        for (self.lines.items) |*line| {
            // Free duped text in each chunk
            for (line.items) |chunk| {
                if (chunk.text.len > 0) {
                    alloc.free(chunk.text);
                }
            }
            line.deinit(alloc);
        }
        self.lines.clearRetainingCapacity();
        self.visible = false;
    }
};

fn cmdlineContentByteLen(content: []const CmdlineChunk) u32 {
    var total: usize = 0;
    for (content) |chunk| total +|= chunk.text.len;
    return std.math.cast(u32, total) orelse std.math.maxInt(u32);
}

// ext_messages types

/// Reserved grid ID for ext_messages (displayed as external window).
pub const MESSAGE_GRID_ID: i64 = -102;

/// Reserved grid ID for msg_history_show (displayed as external window).
pub const MSG_HISTORY_GRID_ID: i64 = -103;

/// Reserved grid ID for the msgsep line drawn above a scrolled message grid
/// (msg_set_pos `scrolled`). A one-row layer on grid 1, never a mouse target.
pub const MSG_SEP_GRID_ID: i64 = -104;

// Neovim supplies grid dimensions over RPC. Bound them before multiplying or
// allocating so a malformed/hostile peer cannot request multi-gigabyte grids.
// The row/column caps match the frontend row-storage safety limit; the cell cap
// still permits far more than any practical terminal (for example 4096x1024).
pub const MAX_GRID_ROWS: u32 = 20_000;
pub const MAX_GRID_COLS: u32 = 20_000;
pub const MAX_GRID_CELLS: usize = 4 * 1024 * 1024;
pub const MAX_TOTAL_GRID_CELLS: usize = 16 * 1024 * 1024;
// Sub-grid map entries retain independent metadata even when either dimension
// is zero and no cells are allocated. Bound that storage separately from the
// cell and placement budgets.
pub const MAX_SUBGRIDS: usize = 32 * 1024;
const MAX_SUBGRID_METADATA_BYTES: usize = 16 * 1024 * 1024;
// Window placements have independent storage even when the peer never creates
// a backing sub-grid (or creates a zero-cell grid). Bound their maps separately
// from MAX_TOTAL_GRID_CELLS so hostile win_pos/win_float_pos streams cannot
// grow placement and external-float scratch state until allocator exhaustion.
// flush.zig comptime-asserts this cap against its fixed external-float scratch
// partitions (3 MiB anchor entries, 2 MiB grid entries).
pub const MAX_WINDOW_PLACEMENTS: usize = 64 * 1024;
// Overflow values are inline 15-scalar clusters stored in a hash map. Bound
// their independent memory footprint even when a hostile peer fills every
// otherwise-valid grid cell with a multi-scalar sequence. At current key/value
// sizes this keeps the map in the tens-of-megabytes range, including load-factor
// overhead, while allowing far more clusters than a practical visible surface.
pub const MAX_CELL_OVERFLOW_ENTRIES: usize = 128 * 1024;

pub fn windowPlacementInsertFits(current_count: usize, inserts_new_key: bool) bool {
    return !inserts_new_key or current_count < MAX_WINDOW_PLACEMENTS;
}

fn subgridInsertFits(current_count: usize, inserts_new_key: bool) bool {
    return !inserts_new_key or current_count < MAX_SUBGRIDS;
}

/// Frontend ABI placement fields are i32. Keep every read-side conversion
/// defined even if a caller bypasses the normal validated redraw ingestion.
pub fn saturatingI32FromU32(v: u32) i32 {
    return @intCast(@min(v, @as(u32, std.math.maxInt(i32))));
}

fn gridCoordFitsFrontend(v: u32) bool {
    return v <= @as(u32, std.math.maxInt(i32));
}

fn checkedGridCellCount(rows: u32, cols: u32) !usize {
    if (rows > MAX_GRID_ROWS or cols > MAX_GRID_COLS) return error.GridTooLarge;
    const count = std.math.mul(usize, @as(usize, rows), @as(usize, cols)) catch
        return error.GridTooLarge;
    if (count > MAX_GRID_CELLS) return error.GridTooLarge;
    return count;
}

fn cellOverflowInsertFits(current_count: usize, inserts_new_key: bool) bool {
    return !inserts_new_key or current_count < MAX_CELL_OVERFLOW_ENTRIES;
}

fn scrollChangesCells(
    grid_rows: u32,
    grid_cols: u32,
    top: u32,
    bot: u32,
    left: u32,
    right: u32,
    rows_delta: i32,
) bool {
    if (rows_delta == 0 or grid_rows == 0 or grid_cols == 0) return false;
    return @min(top, grid_rows) < @min(bot, grid_rows) and
        @min(left, grid_cols) < @min(right, grid_cols);
}

/// A single highlighted chunk in message content (same structure as CmdlineChunk).
pub const MsgChunk = struct {
    hl_id: u32,
    text: []const u8,
};

// A single displayed message is retained as a bounded logical tail. This
// covers :echon's append stream without letting one Message bypass the
// message-count cap indefinitely. The limits are intentionally fixed: there
// is no second caller that needs configurability, and frontend callbacks
// already consume message chunks as a finite snapshot.
const MAX_MESSAGE_BYTES: usize = 64 * 1024;
const MAX_MESSAGE_CHUNKS: usize = 256;

// cmdline_show carries a peer-supplied nesting level that keys a map with no
// other bound. Real nesting is a handful deep; this only stops a malformed or
// hostile stream from growing the map without limit.
const MAX_CMDLINE_LEVELS: usize = 64;

const MessageTailRef = struct {
    hl_id: u32,
    text: []const u8,
    old_index: ?usize,
};

fn utf8TailStart(text: []const u8, requested_start: usize) usize {
    var start = requested_start;
    while (start < text.len and text[start] & 0xC0 == 0x80) : (start += 1) {}
    return start;
}

pub const utf8PrefixLen = @import("frontend_rules.zig").utf8PrefixLen;

fn collectMessageTailRef(
    refs_reversed: *[MAX_MESSAGE_CHUNKS]MessageTailRef,
    ref_count: *usize,
    bytes_remaining: *usize,
    chunk: MsgChunk,
    old_index: ?usize,
) bool {
    if (chunk.text.len == 0) return true;
    if (ref_count.* >= refs_reversed.len or bytes_remaining.* == 0) return false;

    const requested_start = chunk.text.len - @min(chunk.text.len, bytes_remaining.*);
    const start = utf8TailStart(chunk.text, requested_start);
    if (start == chunk.text.len) return false;
    const retained = chunk.text[start..];
    refs_reversed[ref_count.*] = .{
        .hl_id = chunk.hl_id,
        .text = retained,
        .old_index = if (start == 0) old_index else null,
    };
    ref_count.* += 1;
    bytes_remaining.* -= retained.len;

    // A partial chunk is the oldest retained byte range. Even if advancing to
    // a UTF-8 boundary left a few spare bytes, taking older content would no
    // longer produce a suffix of the logical message.
    return start == 0;
}

fn setMessageContentBounded(
    msg: *Message,
    alloc: std.mem.Allocator,
    incoming: []const MsgChunk,
    append: bool,
) !void {
    var refs_reversed: [MAX_MESSAGE_CHUNKS]MessageTailRef = undefined;
    var ref_count: usize = 0;
    var bytes_remaining = MAX_MESSAGE_BYTES;

    var i = incoming.len;
    while (i > 0) {
        i -= 1;
        if (!collectMessageTailRef(
            &refs_reversed,
            &ref_count,
            &bytes_remaining,
            incoming[i],
            null,
        )) break;
    }
    if (append and ref_count < refs_reversed.len and bytes_remaining != 0) {
        i = msg.content.items.len;
        while (i > 0) {
            i -= 1;
            if (!collectMessageTailRef(
                &refs_reversed,
                &ref_count,
                &bytes_remaining,
                msg.content.items[i],
                i,
            )) break;
        }
    }

    // Capacity growth and every required text duplication happen before any
    // owned old chunk is freed or the logical length changes. A failure may
    // increase spare capacity, but the observable Message remains unchanged.
    try msg.content.ensureTotalCapacity(alloc, ref_count);
    var final_chunks: [MAX_MESSAGE_CHUNKS]MsgChunk = undefined;
    var final_owned: [MAX_MESSAGE_CHUNKS]bool = .{false} ** MAX_MESSAGE_CHUNKS;
    var min_reused_old_index = msg.content.items.len;
    var final_count: usize = 0;
    while (final_count < ref_count) : (final_count += 1) {
        const ref = refs_reversed[ref_count - 1 - final_count];
        if (ref.old_index) |old_index| {
            final_chunks[final_count] = .{ .hl_id = ref.hl_id, .text = ref.text };
            min_reused_old_index = @min(min_reused_old_index, old_index);
        } else {
            const duped = alloc.dupe(u8, ref.text) catch |err| {
                for (final_chunks[0..final_count], final_owned[0..final_count]) |built, owned| {
                    if (owned and built.text.len != 0) alloc.free(built.text);
                }
                return err;
            };
            final_chunks[final_count] = .{ .hl_id = ref.hl_id, .text = duped };
            final_owned[final_count] = true;
        }
    }

    for (msg.content.items[0..min_reused_old_index]) |old| {
        if (old.text.len != 0) alloc.free(old.text);
    }
    msg.content.items.len = final_count;
    @memcpy(msg.content.items[0..final_count], final_chunks[0..final_count]);
}

fn messageRetainedBytes(msg: *const Message) usize {
    var total: usize = 0;
    for (msg.content.items) |chunk| total += chunk.text.len;
    return total;
}

/// A single message from Neovim's ext_messages.
pub const Message = struct {
    id: i64 = 0, // msg_id from Neovim
    kind: []const u8 = "", // "emsg", "echo", etc.
    content: std.ArrayListUnmanaged(MsgChunk) = .empty,
    history: bool = false, // added to :messages
    append: bool = false, // append to previous
    replace_last: bool = false, // replace last message

    pub fn deinit(self: *Message, alloc: std.mem.Allocator) void {
        // Free duped text in chunks
        for (self.content.items) |chunk| {
            if (chunk.text.len > 0) {
                alloc.free(chunk.text);
            }
        }
        self.content.deinit(alloc);
        self.content = .empty;
        // Free duped kind
        if (self.kind.len > 0) {
            alloc.free(self.kind);
            self.kind = "";
        }
    }

    pub fn clear(self: *Message, alloc: std.mem.Allocator) void {
        // Free duped text in chunks
        for (self.content.items) |chunk| {
            if (chunk.text.len > 0) {
                alloc.free(chunk.text);
            }
        }
        self.content.clearRetainingCapacity();
        // Free duped kind
        if (self.kind.len > 0) {
            alloc.free(self.kind);
            self.kind = "";
        }
        self.id = 0;
        self.history = false;
        self.append = false;
    }
};

/// Singleton confirm message (noice.nvim pattern: confirm lifecycle = cmdline lifecycle).
/// Zero-alloc: fixed-size buffers.
pub const ConfirmMessage = struct {
    kind: [32]u8 = undefined,
    kind_len: usize = 0,
    text: [4096]u8 = undefined,
    text_len: usize = 0,
    hl_id: u32 = 0,
    id: i64 = 0,
    active: bool = false,
    /// A character did not fit: later text must not land after the gap.
    text_full: bool = false,
    /// A cmdline_hide arrived while this confirm was showing, so the flush
    /// that sends the hide dismisses it. A confirm shown after the hide, in
    /// the same batch, is the next prompt's and must survive that flush.
    hide_seen: bool = false,

    pub fn clear(self: *ConfirmMessage) void {
        self.active = false;
        self.hide_seen = false;
        self.kind_len = 0;
        self.text_len = 0;
        self.text_full = false;
        self.hl_id = 0;
        self.id = 0;
    }

    /// Append text to existing confirm message (for append semantics).
    pub fn appendText(self: *ConfirmMessage, text: []const u8) void {
        if (self.text_full) return;
        const copy_len = utf8PrefixLen(text, self.text.len - self.text_len);
        @memcpy(self.text[self.text_len..][0..copy_len], text[0..copy_len]);
        self.text_len += copy_len;
        if (copy_len < text.len) self.text_full = true;
    }
};

/// The three single-line status messages nvim maintains alongside the message
/// stream. Every layer treats them identically -- same storage shape, same
/// redraw decoding, same send path -- so they are indexed rather than spelled
/// out three times. What differs is only which callback each one reaches.
pub const StatusChannel = enum(u2) {
    showmode,
    showcmd,
    ruler,

    pub const all = [_]StatusChannel{ .showmode, .showcmd, .ruler };

    pub fn index(self: StatusChannel) usize {
        return @intFromEnum(self);
    }
};

/// Shift a rectangle of cells vertically and blank the rows it vacates.
///
/// `cells` is row-major with stride `stride`; the rectangle is rows
/// `[top, bot)` by columns `[left, right)`. Positive `rows` moves content up,
/// negative moves it down, and a shift at or past the region height blanks the
/// whole rectangle. Callers pre-clamp the bounds and mark dirty rows.
fn scrollCells(
    cells: []Cell,
    stride: u32,
    top: u32,
    bot: u32,
    left: u32,
    right: u32,
    rows: i32,
    blank: Cell,
) void {
    const height: u32 = bot - top;
    const width: u32 = right - left;
    const shift: u32 = scrollShift(rows, height);

    const rowSlice = struct {
        fn f(buf: []Cell, s: u32, r: u32, l: u32, w: u32) []Cell {
            const off: usize = @as(usize, r) * @as(usize, s) + @as(usize, l);
            return buf[off .. off + @as(usize, w)];
        }
    }.f;

    if (shift >= height) {
        var rr: u32 = top;
        while (rr < bot) : (rr += 1) {
            @memset(rowSlice(cells, stride, rr, left, width), blank);
        }
        return;
    }

    if (rows > 0) {
        // Move up by 'shift'
        var r: u32 = 0;
        while (r < height - shift) : (r += 1) {
            std.mem.copyForwards(
                Cell,
                rowSlice(cells, stride, top + r, left, width),
                rowSlice(cells, stride, top + shift + r, left, width),
            );
        }
        var rr: u32 = bot - shift;
        while (rr < bot) : (rr += 1) {
            @memset(rowSlice(cells, stride, rr, left, width), blank);
        }
    } else {
        // Move down by 'shift' (bottom-up so overlapping rows survive)
        var r: u32 = height - shift;
        while (r > 0) {
            r -= 1;
            std.mem.copyForwards(
                Cell,
                rowSlice(cells, stride, top + shift + r, left, width),
                rowSlice(cells, stride, top + r, left, width),
            );
        }
        var rr: u32 = top;
        while (rr < top + shift) : (rr += 1) {
            @memset(rowSlice(cells, stride, rr, left, width), blank);
        }
    }
}

/// Magnitude of a scroll, as the three shift sites need it.
///
/// `rows` is negated when negative, except that `minInt(i32)` has no positive
/// counterpart -- negating it overflows -- so it reports `height`, the
/// smallest value that still satisfies every caller's `shift >= height` test
/// and sends them down the clear-the-whole-region path. scrollGrid clamps the
/// delta to the region height first, so the redraw path never reaches that arm.
fn scrollShift(rows: i32, height: u32) u32 {
    if (rows == std.math.minInt(i32)) return height;
    const a: i32 = if (rows < 0) -rows else rows;
    return @as(u32, @intCast(a));
}

pub const MessageState = struct {
    messages: std.ArrayListUnmanaged(Message) = .empty,
    /// Indexed by StatusChannel.
    status_content: [StatusChannel.all.len]std.ArrayListUnmanaged(MsgChunk) = @splat(.empty),
    /// Dirty flag for msg_show/msg_clear changes
    msg_dirty: bool = false,
    /// Singleton confirm message (separated from messages list per noice.nvim pattern)
    confirm_msg: ConfirmMessage = .{},
    /// Dirty flag for confirm message changes
    confirm_dirty: bool = false,
    /// Set by setMsgClear within an RPC batch. Ensures on_msg_clear is sent to the
    /// frontend even when new msg_show events follow in the same batch.
    /// Reset by notifyMessageChanges after processing.
    msg_cleared_in_batch: bool = false,
    /// Dirty flags for the status channels, indexed by StatusChannel.
    status_dirty: [StatusChannel.all.len]bool = @splat(false),

    pub fn deinit(self: *MessageState, alloc: std.mem.Allocator) void {
        for (self.messages.items) |*msg| {
            msg.deinit(alloc);
        }
        self.messages.deinit(alloc);
        self.messages = .empty;

        // Free the status channels' chunks
        for (&self.status_content) |*content| {
            for (content.items) |chunk| {
                if (chunk.text.len > 0) alloc.free(chunk.text);
            }
            content.deinit(alloc);
        }
    }

    /// Clear msg_show messages only. Does NOT clear showmode/showcmd/ruler
    /// (per Neovim docs: msg_clear only clears msg_show content).
    pub fn clearMessages(self: *MessageState, alloc: std.mem.Allocator) void {
        for (self.messages.items) |*msg| {
            msg.deinit(alloc);
        }
        self.messages.clearRetainingCapacity();
    }

    fn evictOldestMessages(self: *MessageState, alloc: std.mem.Allocator, requested: usize) void {
        const drop_count = @min(requested, self.messages.items.len);
        if (drop_count == 0) return;
        for (self.messages.items[0..drop_count]) |*msg| msg.deinit(alloc);

        const remain = self.messages.items.len - drop_count;
        std.mem.copyForwards(
            Message,
            self.messages.items[0..remain],
            self.messages.items[drop_count..],
        );
        self.messages.items.len = remain;
    }

    pub fn clear(self: *MessageState, alloc: std.mem.Allocator) void {
        for (self.messages.items) |*msg| {
            msg.deinit(alloc);
        }
        self.messages.clearRetainingCapacity();

        // Free the status channels' chunks
        for (&self.status_content) |*content| {
            for (content.items) |chunk| {
                if (chunk.text.len > 0) alloc.free(chunk.text);
            }
            content.clearRetainingCapacity();
        }

        self.confirm_msg.clear();
        self.msg_dirty = false;
        self.status_dirty = @splat(false);
    }
};

/// A single entry in message history (for msg_history_show).
pub const MsgHistoryEntry = struct {
    kind: []const u8 = "",
    content: std.ArrayListUnmanaged(MsgChunk) = .empty,
    append: bool = false,

    pub fn deinit(self: *MsgHistoryEntry, alloc: std.mem.Allocator) void {
        for (self.content.items) |chunk| {
            if (chunk.text.len > 0) alloc.free(chunk.text);
        }
        self.content.deinit(alloc);
        if (self.kind.len > 0) alloc.free(self.kind);
    }
};

/// State for msg_history_show event.
pub const MsgHistoryState = struct {
    entries: std.ArrayListUnmanaged(MsgHistoryEntry) = .empty,
    prev_cmd: bool = false,
    dirty: bool = false,

    pub fn deinit(self: *MsgHistoryState, alloc: std.mem.Allocator) void {
        for (self.entries.items) |*entry| {
            entry.deinit(alloc);
        }
        self.entries.deinit(alloc);
    }

    pub fn clear(self: *MsgHistoryState, alloc: std.mem.Allocator) void {
        for (self.entries.items) |*entry| {
            entry.deinit(alloc);
        }
        self.entries.clearRetainingCapacity();
        self.prev_cmd = false;
        self.dirty = false;
    }
};

// ext_popupmenu types

/// A single item in the popup menu.
pub const PopupmenuItem = struct {
    word: []const u8 = "",
    kind: []const u8 = "",
    menu: []const u8 = "",
    info: []const u8 = "",
};

/// State for popup menu.
pub const PopupmenuState = struct {
    items: std.ArrayListUnmanaged(PopupmenuItem) = .empty,
    selected: i32 = -1,
    /// First item shown; kept across selections like Neovim's pum_first.
    first: u32 = 0,
    row: i32 = 0,
    col: i32 = 0,
    grid_id: i64 = 1,
    visible: bool = false,
    changed: bool = false, // Flag to trigger Lua API call

    pub fn deinit(self: *PopupmenuState, alloc: std.mem.Allocator) void {
        for (self.items.items) |item| {
            if (item.word.len > 0) alloc.free(item.word);
            if (item.kind.len > 0) alloc.free(item.kind);
            if (item.menu.len > 0) alloc.free(item.menu);
            if (item.info.len > 0) alloc.free(item.info);
        }
        self.items.deinit(alloc);
        self.items = .empty;
    }

    pub fn clear(self: *PopupmenuState, alloc: std.mem.Allocator) void {
        for (self.items.items) |item| {
            if (item.word.len > 0) alloc.free(item.word);
            if (item.kind.len > 0) alloc.free(item.kind);
            if (item.menu.len > 0) alloc.free(item.menu);
            if (item.info.len > 0) alloc.free(item.info);
        }
        self.items.clearRetainingCapacity();
        self.selected = -1;
        self.first = 0;
        self.row = 0;
        self.col = 0;
        self.grid_id = 1;
        self.visible = false;
        self.changed = false;
    }
};

// ext_tabline types

/// A single tab entry from Neovim.
pub const TabEntry = struct {
    tab_handle: i64,
    name: []const u8,
    /// Styled pieces of `name` from 'guitablabel'; empty when absent.
    chunks: []const TabChunk = &.{},
};

/// One styled piece of a tab label. `text` may contain "\n".
pub const TabChunk = struct {
    attr_id: u32,
    text: []const u8,
};

/// Frees the name and chunk storage a TablineState-owned tab holds.
fn freeTabEntry(alloc: std.mem.Allocator, tab: TabEntry) void {
    if (tab.name.len > 0) alloc.free(tab.name);
    for (tab.chunks) |c| {
        if (c.text.len > 0) alloc.free(c.text);
    }
    if (tab.chunks.len > 0) alloc.free(tab.chunks);
}

/// A single buffer entry from Neovim.
pub const BufferEntry = struct {
    buffer_handle: i64,
    name: []const u8,
};

/// State for tabline (Chrome-style tabs).
pub const TablineState = struct {
    tabs: std.ArrayListUnmanaged(TabEntry) = .empty,
    buffers: std.ArrayListUnmanaged(BufferEntry) = .empty,
    current_tab: i64 = 0,
    current_buffer: i64 = 0,
    visible: bool = false,
    dirty: bool = false,

    pub fn deinit(self: *TablineState, alloc: std.mem.Allocator) void {
        for (self.tabs.items) |tab| freeTabEntry(alloc, tab);
        self.tabs.deinit(alloc);
        self.tabs = .empty;
        for (self.buffers.items) |buf| {
            if (buf.name.len > 0) alloc.free(buf.name);
        }
        self.buffers.deinit(alloc);
        self.buffers = .empty;
    }

    pub fn clear(self: *TablineState, alloc: std.mem.Allocator) void {
        for (self.tabs.items) |tab| freeTabEntry(alloc, tab);
        self.tabs.clearRetainingCapacity();
        for (self.buffers.items) |buf| {
            if (buf.name.len > 0) alloc.free(buf.name);
        }
        self.buffers.clearRetainingCapacity();
        self.current_tab = 0;
        self.current_buffer = 0;
        self.visible = false;
        self.dirty = false;
    }
};

pub const ModeInfo = struct {
    shape: CursorShape = .block,
    cell_percentage: u8 = 100,
    attr_id: u32 = 0,
    blink_wait_ms: u32 = 0, // wait time before blink starts (ms), 0=no blink
    blink_on_ms: u32 = 0, // on time for blink cycle (ms)
    blink_off_ms: u32 = 0, // off time for blink cycle (ms)
};

pub const ScrollDelta = struct {
    top: u32,
    bot: u32,
    left: u32,
    right: u32,
    rows: i32,
    cols: i32,
};

pub const GridBuf = struct {
    rows: u32 = 0,
    cols: u32 = 0,
    cells: []Cell = &[_]Cell{},
    // Set whenever dirty_all or a dirty_rows bit is set (and also by a
    // zero-cell resize, which sets no bit); anyDirty() is the row test.
    dirty: bool = true,
    dirty_rows: std.DynamicBitSetUnmanaged = .{}, // Row-level dirty tracking for partial updates
    // Dominates dirty_rows: when set, every row in [0, rows) is dirty and the
    // per-row bits are not maintained. Only clearDirtyContent() clears it.
    dirty_all: bool = true,
    // What the open flush consumed from this grid. A refusal hands it back
    // (returnOwed), a commit drops it (commitOwed). Sized with dirty_rows so
    // folding it in never allocates.
    owed_rows: std.DynamicBitSetUnmanaged = .{},
    owed_all: bool = false,
    owed: bool = false,
    last_scroll_op: ?ScrollDelta = null, // Per-GridBuf scroll tracking for on_grid_row_scroll
    /// For a surface root: whether the last flush generated its rows with
    /// the default-background runs dropped (blur + the surface hosting a
    /// layer). See regenerateRootsWhoseDefaultBgRuleFlipped.
    skip_default_bg_last: bool = false,
    /// For a sub-grid: whether the last flush generated its rows as a float
    /// layer that composites blended backgrounds. See
    /// regenerateLayersWhoseBlendRuleFlipped.
    layer_blend_last: bool = false,
    scroll_notify_pending: bool = false, // Independent of row-shift provenance; survives a pre-dispatch flush abort
    scroll_notify_rows: i32 = 0, // Signed rows accumulated for the pending notification; one event can cover several scrolls
    row_scroll_notify_pending: bool = false, // Consumed separately from on_grid_scroll notification delivery
    scroll_fast_path_blocked: bool = false, // True when multiple scrolls in same batch
    /// The frontend was sent this scroll's row shift (dispatchGridRowScroll),
    /// so it holds the surviving rows and needs only the vacated ones.
    row_shift_sent: bool = false,
    // Last submitted main-layer vertex count per row. Rendering uses this to
    // enforce actual-output budgets without rescanning every retained row.
    vertex_row_counts: []usize = &[_]usize{},
    surface_vertex_count: usize = 0,
    vertex_row_ledger_valid: bool = true,
    vertex_budget_touched: bool = false,
    vertex_budget_touched_next: ?i64 = null,
    /// Reshaped since the open vertex-budget transaction began, and the
    /// vertex count the frontend's committed frame still holds for it. A
    /// refusal restores that count; the rows no longer line up, so the ledger
    /// is invalid and the grid is resent whole.
    reshaped_in_txn: bool = false,
    reshaped_from_vertex_count: usize = 0,

    fn deinit(self: *GridBuf, alloc: std.mem.Allocator) void {
        self.dirty_rows.deinit(alloc);
        self.owed_rows.deinit(alloc);
        if (self.cells.len != 0) alloc.free(self.cells);
        if (self.vertex_row_counts.len != 0) alloc.free(self.vertex_row_counts);
        self.cells = &[_]Cell{};
        self.vertex_row_counts = &[_]usize{};
        self.surface_vertex_count = 0;
        self.vertex_row_ledger_valid = true;
        self.vertex_budget_touched = false;
        self.vertex_budget_touched_next = null;
        self.rows = 0;
        self.cols = 0;
        self.dirty_all = true;
    }

    fn resize(self: *GridBuf, alloc: std.mem.Allocator, rows: u32, cols: u32) !void {
        const new_len = try checkedGridCellCount(rows, cols);
        const new_cells: []Cell = if (new_len == 0)
            &[_]Cell{}
        else
            try alloc.alloc(Cell, new_len);
        errdefer if (new_cells.len != 0) alloc.free(new_cells);
        if (new_cells.len != 0) @memset(new_cells, .{ .cp = ' ', .hl = 0 });
        // A zero-column grid cannot submit row vertices. Keep its ledger lazy
        // so repeated tall, zero-cell subgrids cannot bypass the cell budget
        // with rows * sizeof(usize) allocations.
        const new_vertex_row_counts: []usize = if (cols == 0 or rows == 0)
            &[_]usize{}
        else
            try alloc.alloc(usize, rows);
        errdefer if (new_vertex_row_counts.len != 0) alloc.free(new_vertex_row_counts);
        if (new_vertex_row_counts.len != 0) @memset(new_vertex_row_counts, 0);

        // Keep row metadata lazy for every zero-cell shape. Allocate a fresh
        // bitset before publishing any part of the resize so OOM preserves the
        // previous GridBuf in full.
        //
        // Note this leaves `bit_length` at 0 while `rows` is whatever was
        // asked for, so `bit_length >= rows` is NOT an invariant. Never index
        // `dirty_rows` directly: isRowDirty / markDirtyRow / markDirtyRect
        // bounds-check against `bit_length`.
        var new_dirty_rows: std.DynamicBitSetUnmanaged = .{};
        errdefer new_dirty_rows.deinit(alloc);
        if (new_len != 0) try new_dirty_rows.resize(alloc, rows, true);
        var new_owed_rows: std.DynamicBitSetUnmanaged = .{};
        errdefer new_owed_rows.deinit(alloc);
        if (new_len != 0) try new_owed_rows.resize(alloc, rows, false);

        const min_rows = @min(self.rows, rows);
        const min_cols = @min(self.cols, cols);

        if (self.cells.len != 0) {
            // Row-level @memcpy instead of per-cell copy
            var r: u32 = 0;
            while (r < min_rows) : (r += 1) {
                const old_start: usize = @as(usize, r) * @as(usize, self.cols);
                const new_start: usize = @as(usize, r) * @as(usize, cols);
                @memcpy(new_cells[new_start .. new_start + min_cols], self.cells[old_start .. old_start + min_cols]);
            }
        }

        if (!self.reshaped_in_txn) {
            self.reshaped_in_txn = true;
            self.reshaped_from_vertex_count = self.surface_vertex_count;
        }
        if (self.cells.len != 0) alloc.free(self.cells);
        if (self.vertex_row_counts.len != 0) alloc.free(self.vertex_row_counts);
        self.dirty_rows.deinit(alloc);
        self.owed_rows.deinit(alloc);
        self.cells = new_cells;
        self.vertex_row_counts = new_vertex_row_counts;
        self.dirty_rows = new_dirty_rows;
        // Rows owed under the old shape do not line up with the new one; the
        // whole grid is dirty now, so a refusal owes it whole.
        self.owed_rows = new_owed_rows;
        if (self.owed) self.owed_all = true;
        self.surface_vertex_count = 0;
        self.vertex_row_ledger_valid = true;
        self.vertex_budget_touched = false;
        self.vertex_budget_touched_next = null;
        self.rows = rows;
        self.cols = cols;
        self.dirty = true;
        // dirty_all covers rows the fresh bitset may not: a zero-cell shape
        // allocates none.
        self.dirty_all = true;
        // Every row is resent, so a shift in the same batch saves nothing, and
        // a frontend that has not grown its row slots yet cannot stage it.
        self.scroll_fast_path_blocked = true;
    }

    fn clear(self: *GridBuf) void {
        @memset(self.cells, .{ .cp = ' ', .hl = 0 });
        self.dirty = true;
        self.dirty_all = true;
    }

    /// Returns true if the cell was actually changed. Outside
    /// [0, rows) x [0, cols) it writes nothing and returns false; never clamps.
    fn putCell(self: *GridBuf, row: u32, col: u32, cp: u32, hl: u32) bool {
        if (row >= self.rows or col >= self.cols) return false;
        const idx: usize = @as(usize, row) * @as(usize, self.cols) + @as(usize, col);

        const old = self.cells[idx];
        if (old.cp == cp and old.hl == hl) return false;

        self.cells[idx] = .{ .cp = cp, .hl = hl };
        self.dirty = true;
        self.markDirtyRow(row);
        return true;
    }

    /// Outside [0, rows) x [0, cols) returns `{cp=0, hl=0}`, which is
    /// indistinguishable from a stored U+0000; bounds-check first when that
    /// matters.
    pub fn getCell(self: *const GridBuf, row: u32, col: u32) Cell {
        if (row >= self.rows or col >= self.cols) return .{ .cp = 0, .hl = 0 };
        const idx: usize = @as(usize, row) * @as(usize, self.cols) + @as(usize, col);
        return self.cells[idx];
    }

    /// Which rows a scroll leaves dirty. `vacated_band`: the frontend's row
    /// slot remap moves the surviving rows, so only the rows the shift blanked
    /// are regenerated. `whole_region`: no shift is sent, every row of the
    /// region is regenerated, and the shifted ledger is rewritten with it.
    pub const ScrollDirty = enum { vacated_band, whole_region };

    /// Implements the "grid_scroll" UI event on this buffer's cells.
    /// Note: 'cols' is reserved (currently always 0 in Nvim) and is ignored.
    /// Precondition: the region and delta are normalised (scrollGrid), and no
    /// flush bracket is open, so `owed_rows` need not move with the cells.
    fn scroll(
        self: *GridBuf,
        top: u32,
        bot: u32,
        left: u32,
        right: u32,
        rows: i32,
        cols: i32,
        dirty: ScrollDirty,
    ) void {
        _ = cols;
        std.debug.assert(!self.owed);
        std.debug.assert(rows != 0);
        std.debug.assert(top < bot);
        std.debug.assert(bot <= self.rows);
        std.debug.assert(left < right);
        std.debug.assert(right <= self.cols);
        std.debug.assert(self.cells.len == @as(usize, self.rows) * @as(usize, self.cols));

        const height: u32 = bot - top;
        const shift: u32 = scrollShift(rows, height);

        // The ledger follows the core's cells, not the frontend's row slots:
        // a scroll the frontend does not shift (partial width, more than half
        // the region) makes the flush regenerate every row, which rewrites it.
        if (self.vertex_row_ledger_valid and self.vertex_row_counts.len >= self.rows) {
            if (shift >= height) {
                for (top..bot) |row| {
                    self.surface_vertex_count -|= self.vertex_row_counts[row];
                    self.vertex_row_counts[row] = 0;
                }
            } else if (rows > 0) {
                for (top..top + shift) |row| {
                    self.surface_vertex_count -|= self.vertex_row_counts[row];
                }
                var row = top;
                while (row + shift < bot) : (row += 1) {
                    self.vertex_row_counts[row] = self.vertex_row_counts[row + shift];
                }
                for (bot - shift..bot) |vacated| self.vertex_row_counts[vacated] = 0;
            } else {
                for (bot - shift..bot) |row| {
                    self.surface_vertex_count -|= self.vertex_row_counts[row];
                }
                var row = bot;
                while (row > top + shift) {
                    row -= 1;
                    self.vertex_row_counts[row] = self.vertex_row_counts[row - shift];
                }
                for (top..top + shift) |vacated| self.vertex_row_counts[vacated] = 0;
            }
        }

        if (shift >= height) {
            scrollCells(self.cells, self.cols, top, bot, left, right, rows, .{ .cp = ' ', .hl = 0 });
            // The entire scrolled region is vacated (no surviving shifted
            // content), unlike the shift < height case below — mark every
            // row dirty here too, or these blanked cells never reach the
            // frontend and the GPU-side region keeps its stale pre-scroll
            // content forever (core and GPU permanently disagree).
            self.markDirtyRect(top, bot);
            self.dirty = true;
            return;
        }

        scrollCells(self.cells, self.cols, top, bot, left, right, rows, .{ .cp = ' ', .hl = 0 });

        // Move the dirty marks with the cells they describe: a mark left behind
        // regenerates the wrong row once two scrolls accumulate in one batch.
        if (!self.dirty_all and self.dirty_rows.bit_length > 0) {
            const bits = self.dirty_rows.bit_length;
            if (rows > 0) {
                var r: u32 = top;
                while (r + shift < bot) : (r += 1) {
                    if (r >= bits) break;
                    const src = r + shift;
                    if (src < bits and self.dirty_rows.isSet(src)) {
                        self.dirty_rows.set(r);
                    } else {
                        self.dirty_rows.unset(r);
                    }
                }
            } else {
                var r: u32 = bot;
                while (r > top + shift) {
                    r -= 1;
                    if (r >= bits) continue;
                    const src = r - shift;
                    if (src < bits and self.dirty_rows.isSet(src)) {
                        self.dirty_rows.set(r);
                    } else {
                        self.dirty_rows.unset(r);
                    }
                }
            }
        }

        switch (dirty) {
            .whole_region => self.markDirtyRect(top, bot),
            .vacated_band => if (rows > 0) {
                self.markDirtyRect(bot - shift, bot);
            } else {
                self.markDirtyRect(top, top + shift);
            },
        }
        self.dirty = true;
    }

    /// Clear content dirty flags after vertex generation. Scroll provenance is
    /// committed separately after on_flush_end accepts the whole transaction.
    pub fn clearDirtyContent(self: *GridBuf) void {
        self.dirty = false;
        self.dirty_all = false;
        if (self.dirty_rows.bit_length > 0) {
            self.dirty_rows.setRangeValue(.{ .start = 0, .end = self.dirty_rows.bit_length }, false);
        }
    }

    /// Clear the dirty state a flush is sending, remembering it as owed until
    /// the bracket commits. `sent_all`: the pass regenerated every row
    /// regardless of the bits (a scroll it could not shift, an atlas retry).
    pub fn consumeDirtyForSend(self: *GridBuf, sent_all: bool) void {
        if (self.dirty) self.owed = true;
        if (self.dirty_all or sent_all) {
            self.owed = true;
            self.owed_all = true;
        } else {
            // resize sizes both bitsets together.
            std.debug.assert(self.owed_rows.bit_length == self.dirty_rows.bit_length);
            self.owed_rows.setUnion(self.dirty_rows);
        }
        self.clearDirtyContent();
    }

    /// The bracket committed: what it sent is on screen.
    pub fn commitOwed(self: *GridBuf) void {
        if (!self.owed) return;
        self.owed = false;
        self.owed_all = false;
        if (self.owed_rows.bit_length > 0) self.owed_rows.unsetAll();
    }

    /// The bracket was refused: everything it sent is dirty again, on top of
    /// whatever changed after it was sent.
    pub fn returnOwed(self: *GridBuf) void {
        if (!self.owed) return;
        self.dirty = true;
        if (self.owed_all) {
            self.dirty_all = true;
        } else {
            std.debug.assert(self.owed_rows.bit_length == self.dirty_rows.bit_length);
            self.dirty_rows.setUnion(self.owed_rows);
        }
        self.commitOwed();
    }

    pub fn clearScrollState(self: *GridBuf) void {
        self.last_scroll_op = null;
        self.row_scroll_notify_pending = false;
        self.scroll_fast_path_blocked = false;
        self.row_shift_sent = false;
    }

    /// Clear all state after a non-transactional caller has consumed it.
    /// Precondition: no flush bracket is open, or its owed rows would be lost.
    pub fn clearDirty(self: *GridBuf) void {
        std.debug.assert(!self.owed);
        self.clearDirtyContent();
        self.clearScrollState();
    }

    /// Mark every row dirty without touching cell contents. Used by atlas-reset
    /// recovery, where per-row UV invalidation cannot be attributed to rows.
    /// O(1): dirty_all dominates, so the bitset is left alone.
    pub fn markAllDirty(self: *GridBuf) void {
        self.dirty = true;
        self.dirty_all = true;
    }

    /// True when `row` must be regenerated. This is the ONLY supported way to
    /// read per-row dirtiness off a GridBuf: dirty_all dominates, and the
    /// bitset may be shorter than `rows` (or absent) for a zero-cell shape.
    pub fn isRowDirty(self: *const GridBuf, row: u32) bool {
        if (row >= self.rows) return false;
        if (self.dirty_all) return true;
        const r: usize = @as(usize, row);
        if (r >= self.dirty_rows.bit_length) return false;
        return self.dirty_rows.isSet(r);
    }

    pub fn anyDirty(self: *const GridBuf) bool {
        if (self.dirty_all) return self.rows != 0;
        if (self.dirty_rows.bit_length == 0) return false;
        return self.dirty_rows.count() != 0;
    }

    pub fn markDirtyRow(self: *GridBuf, row: u32) void {
        if (row >= self.rows) return;
        if (self.dirty_all) return;
        const r: usize = @as(usize, row);
        if (r >= self.dirty_rows.bit_length) return;
        self.dirty = true;
        self.dirty_rows.set(r);
    }

    /// Mark [top, bot) dirty, clamped to `rows` and to the bitset length.
    pub fn markDirtyRect(self: *GridBuf, top: u32, bot: u32) void {
        if (self.dirty_all) return;
        const start: usize = @as(usize, top);
        const end: usize = @min(@as(usize, @min(bot, self.rows)), self.dirty_rows.bit_length);
        if (start >= end) return;
        self.dirty = true;
        self.dirty_rows.setRangeValue(.{ .start = start, .end = end }, true);
    }
};

// AutoHashMap's current maximum load is comfortably above 50%; charging two
// complete key/value/control slots per live entry is a conservative bound for
// both supported 64-bit frontends. Keep the fixed count cap within its private
// aggregate metadata budget as GridBuf evolves.
const SUBGRID_HASH_ENTRY_WORST_CASE_BYTES: usize = 2 * (@sizeOf(i64) + @sizeOf(GridBuf) + 1);
comptime {
    if (MAX_SUBGRIDS * SUBGRID_HASH_ENTRY_WORST_CASE_BYTES > MAX_SUBGRID_METADATA_BYTES) {
        @compileError("MAX_SUBGRIDS exceeds the aggregate sub-grid metadata budget");
    }
}

pub const GridPos = struct {
    /// In the cells of the surface that places this grid (surfaceForGrid of
    /// its anchor): grid 1's for the main window, the root's own for an
    /// external window.
    row: u32,
    col: u32,
    anchor_grid: i64 = 1, // which grid this float is anchored to (1 = global grid)
    /// Whether this float tracks the buffer, so a frontend may shift its pixels
    /// with the parent's smooth scroll: relative='win' with a bufpos, as
    /// nvim_win_get_config reports it (float_follows). False until the answer
    /// arrives, which never drags a float that does not follow.
    follows_scroll: bool = false,
    /// win_float_pos' mouse_enabled. A float that refuses mouse input must not
    /// win a frontend hit test: Neovim rejects an event addressed to it and
    /// does NOT retry against what is behind it, so picking it swallows the
    /// click instead of passing it through. Splits are always true.
    mouse_enabled: bool = true,
    /// Set for a float placed from its anchor in an external window's cells
    /// (resolveAnchoredFloat). Neovim does not resend win_float_pos when the
    /// window it is anchored in resizes, so the position is resolved again
    /// from this against the window's new size.
    anchor: ?FloatAnchor = null,
    /// win_float_pos anchored NE or SE: a float in a view mode keeps its right edge.
    anchor_east: bool = false,
};

/// win_float_pos' anchor corner and offset, in the anchor grid's cells.
pub const FloatAnchor = struct {
    south: bool,
    east: bool,
    row: i64,
    col: i64,
    /// The popupmenu: its first column is a pad of its own cells and its
    /// text starts on anchor column + 1 (popupmenu.c pum_redraw col_off).
    pum_pad: bool = false,
};

pub const grid_font = @import("grid_font.zig");
pub const FontMode = grid_font.FontMode;
pub const GridFont = grid_font.GridFont;
pub const WinFrame = grid_font.WinFrame;

/// Info for an external grid (displayed in a separate window).
pub const ExternalGridInfo = struct {
    win: i64,
    start_row: i32, // -1 if no position info available
    start_col: i32,
};

pub const SurfacePlacement = struct { surface: i64, row: i64, col: i64 };

/// Pending grid resize request from ext_windows win_resize event.
pub const PendingGridResize = struct {
    grid_id: i64,
    width: u32,
    height: u32,
};

/// ext_windows layout operation type.
pub const WinOpType = enum { move, exchange, rotate, resize_equal };

/// Pending ext_windows layout operation (win_move, win_exchange, win_rotate, win_resize_equal).
pub const PendingWinOp = struct {
    op: WinOpType,
    win: i64 = 0,
    grid_id: i64 = 0,
    flags_or_direction: i32 = 0, // win_move: flags, win_rotate: direction
    count: i32 = 0, // win_exchange: count, win_rotate: count
};

/// Target (desired) grid dimensions for external windows.
/// Updated by grid_resize events so NDC viewport always matches the actual grid.
pub const GridSize = struct {
    rows: u32,
    cols: u32,
};

pub const WinLayer = struct {
    zindex: i64 = 0,
    compindex: i64 = 0,

    // Tie-breaker when zindex/compindex are equal.
    // Larger order means "draw later" (= front).
    order: u64 = 0,
};

/// Viewport margins from win_viewport_margins event.
/// These rows/cols are NOT part of the scrollable viewport (e.g., winbar, borders).
pub const ViewportMargins = struct {
    top: u32 = 0,
    bottom: u32 = 0,
    left: u32 = 0,
    right: u32 = 0,
};

/// Viewport info from win_viewport event.
pub const Viewport = struct {
    /// Neovim window handle this grid belongs to, from win_viewport. 0 until a
    /// win_viewport has been seen. Needed to address window-local options.
    win: i64 = 0,
    topline: i64 = 0,
    botline: i64 = 0,
    curline: i64 = 0,
    curcol: i64 = 0,
    line_count: i64 = 0,
    scroll_delta: i64 = 0,
    /// Screen rows the view moved that no grid_scroll accounted for, summed
    /// until the flush delivers them through on_grid_scroll and clears this.
    /// (The frontend used to poll for them; it no longer can, since a poll
    /// from inside a flush bracket would find grid_mu already held.)
    /// win_viewport's scroll_delta counts
    /// screen rows, so under 'smoothscroll' — where Neovim repaints instead of
    /// emitting grid_scroll — this is the only signal that content moved.
    /// Normal scrolling makes the two agree and this stays at 0.
    uncovered_scroll_rows: i64 = 0,
    /// A grid_scroll described this batch's movement. Set independently of the
    /// accumulator above because Neovim's ordering of grid_scroll against
    /// win_viewport within a batch is not fixed, and doing this with arithmetic
    /// made the result depend on which arrived first.
    scroll_covered: bool = false,
    /// A win_viewport of the batch being flushed carried a nonzero
    /// scroll_delta: the view itself moved. A grid_scroll without it is an
    /// edit moving rows (a line deleted or opened), not a scroll. Held until
    /// the flush commits, so a retried row shift still reads it.
    view_moved: bool = false,
};

/// A window's sideways view, from the "zonvie_hscroll" reporter
/// (rpc_session.setupHorizontalScrollReporter). All in display columns.
pub const HorizontalView = struct {
    /// First text column shown, 0-based ('leftcol').
    leftcol: i64 = 0,
    /// Columns of the window that show text: its width less the gutter.
    text_cols: i64 = 0,
    /// Display width of the longest line the window shows; 0 under 'wrap',
    /// where nothing scrolls sideways.
    content_cols: i64 = 0,
    /// The gutter (number, sign and fold columns) left of the text.
    textoff_cols: i64 = 0,
    /// The text area in the window's grid: its first row (below a winbar and
    /// a float's top border), its rows, and its first column (right of the
    /// gutter and a float's left border). Its width is `text_cols`.
    text_row: i64 = 0,
    text_rows: i64 = 0,
    text_col: i64 = 0,
    /// Columns 'leftcol' moved by since the last committed flush, the text
    /// area staying as it is: what that flush's rows are shifted by.
    shift_cols: i64 = 0,
};

/// Distinct rows one flush may stamp before the whole cell-age texture is
/// cleared instead. Two covers the cursor row plus one wrapped continuation;
/// anything wider is a bulk update whose ghosts would be misplaced. A core
/// constant on purpose — no config key until a second caller needs one.
pub const max_stamped_rows: usize = 2;

/// Upper bound on stamp runs per flush. Each grid_line tuple contributes at
/// most one run; a flush producing more than this is bulk by definition, so
/// overflow takes the clear path.
pub const cell_stamp_capacity: usize = 64;
/// Distinct cell-age textures one flush can invalidate before it escalates
/// to a full clear.
pub const max_stamp_clear_grids: usize = 8;
/// Entries buildCellStampDelivery can write: every stamp, a clear marker per
/// invalidated texture, and one more per grid with a shader chain (its own
/// texture is cleared with its surface's).
pub const cell_stamp_delivery_capacity: usize = cell_stamp_capacity + max_stamp_clear_grids + shader_registry.max_window_chains;
const shader_registry = @import("shader_registry.zig");

/// One contiguous run of just-edited cells. Layout matches
/// `zonvie_cell_stamp` in `include/zonvie_core.h`; the C API hands the array
/// straight to the frontend, so field order is load-bearing.
pub const CellStamp = extern struct {
    row: u16,
    col: u16,
    count: u16,
    /// 1 = the main window's screen-space cell grid (composited floats are
    /// stamped there at their win_pos). Any other value is the Neovim grid
    /// id of an EXTERNAL window (win_external_pos, or CMDLINE_GRID_ID for
    /// the ext-cmdline surface), with row/col local to that grid.
    grid: i16 = 1,
};

/// One row that received stamps this flush, for the bulk guard. Keyed by
/// (grid, row): the same row index on two different grids is two rows.
pub const StampRow = struct {
    grid: i64,
    row: u32,
};

pub const Grid = struct {
    alloc: std.mem.Allocator,

    // Completed vertex count across standalone subgrid surfaces. Membership,
    // resize, and row replacement update this incrementally so flush begin
    // never rescans every external grid after a layout change.
    subgrid_surface_vertex_count: usize = 0,
    // Monotonic revision of the visible glyph working set across every
    // surface, external-only grids included. It is
    // used only to retry atlas-capacity negative entries after content or
    // visibility really changes; dirty invalidation itself must not bump it.
    glyph_working_set_rev: u64 = 0,
    cursor_rev: u64 = 0, // cursor position/shape/attr/visibility

    // IME off request (set by mode_change, cleared after callback is called)
    ime_off_requested: bool = false,

    rows: u32 = 0,
    cols: u32 = 0,

    // Screen width in cells (for cmdline max width). Set by frontend.
    screen_cols: u32 = 0,
    // Cmdline width in cells before its content needs more (for cmdline min
    // width). Only the frontend knows how much window chrome sits beside the
    // cmdline grid, so it derives this from the main window width. 0 = fall
    // back to the main grid's cols.
    cmdline_default_cols: u32 = 0,
    /// Grid 1's cells, dirty state and vertex ledger, in the same container
    /// every sub-grid uses. `rows`/`cols` above mirror it, and Grid.resize is
    /// the only writer of either.
    main_buf: GridBuf = .{},

    /// Grids Neovim destroyed since the last successful flush, drained into
    /// on_grid_destroy. Best effort: on allocation failure the id is dropped
    /// and the frontend just keeps the buffers.
    destroyed_pending: std.ArrayListUnmanaged(i64) = .empty,

    /// The message grid whose msgsep line MSG_SEP_GRID_ID currently shows,
    /// or 0 when the separator is hidden.
    msg_sep_owner: i64 = 0,

    /// Neovim's 'mousemoveevent', from option_set. Written by the redraw
    /// thread under grid_mu; read lock-free by the input path
    /// (Core.sendMouseMove), which must not wait on a flush.
    mouse_move_event: std.atomic.Value(bool) = .init(false),

    // O(1) aggregate allocation budget accounting for cells plus every
    // sub-grid. Updated only after a resize/destroy transaction commits.
    total_grid_cells: usize = 0,

    /// Extra codepoints for cells with multi-codepoint sequences (e.g., U+26A0 + U+FE0F).
    /// Key: OverflowKey{grid_id, row, col}. Value: heap-allocated slice of extra codepoints
    /// (codepoints after the first, which is stored in Cell.cp).
    /// Only populated for the rare cells where Neovim sends >1 codepoint per cell.
    cell_overflow: std.AutoHashMapUnmanaged(OverflowKey, OverflowExtras) = .{},

    /// Sparse keys partitioned by source grid. Child buffers retain capacity
    /// across cell redraw removals so scrolling stays allocation-free, but are
    /// released with their grid on clear/destroy/session reset.
    overflow_by_grid: std.AutoHashMapUnmanaged(i64, OverflowGridIndex) = .{},

    /// Bounded high-water scratch for sparse overflow scrolling. Capacity is
    /// reserved before each new map entry is published, making scroll itself
    /// allocation-free. MAX_CELL_OVERFLOW_ENTRIES bounds the combined scratch
    /// to roughly 15 MiB with the current Zig ArrayList growth policy and
    /// inline value layout.
    overflow_key_scratch: std.ArrayListUnmanaged(OverflowKey) = .empty,
    overflow_moved_scratch: std.ArrayListUnmanaged(OverflowMoved) = .empty,

    // ext_multigrid: sub-grids and their positions
    sub_grids: std.AutoHashMapUnmanaged(i64, GridBuf) = .{},
    win_pos: std.AutoHashMapUnmanaged(i64, GridPos) = .{},

    // grid_id -> Neovim window handle (from win_pos/win_float_pos/win_external_pos events)
    grid_win_ids: std.AutoHashMapUnmanaged(i64, i64) = .{},

    // The windows that have a shader chain, mirrored from the shader registry
    // (guarded by grid_mu) so the flush never takes shader_registry_mu.
    shader_chain_wins: [shader_registry.max_window_chains]i64 = undefined,
    shader_chain_win_count: u8 = 0,

    // Window handle -> whether that float follows the buffer (see
    // GridPos.follows_scroll). The UI protocol does not say; the core asks
    // Neovim once per window, for the windows queued in float_config_wanted.
    float_follows: std.AutoHashMapUnmanaged(i64, bool) = .{},
    float_config_wanted: std.ArrayListUnmanaged(i64) = .empty,

    grid_metrics: std.AutoHashMapUnmanaged(i64, CellMetricsPx) = .{},
    grid_fonts: std.AutoHashMapUnmanaged(i64, GridFont) = .{},
    // Splits Neovim holds a w_height_request/w_width_request for. A float
    // cannot release it (try_resize_grid rewrites a float's config), so it
    // is released with 0x0 once the window is a split again.
    split_request_held: std.AutoHashMapUnmanaged(i64, void) = .{},
    win_frames: std.AutoHashMapUnmanaged(i64, WinFrame) = .{},
    // Window handles whose font variables the core should read; drained
    // after the redraw batch like float_config_wanted.
    font_query_wanted: std.ArrayListUnmanaged(i64) = .empty,
    // Slots whose grid was destroyed; the core releases them after the batch.
    font_releases_pending: std.ArrayListUnmanaged(u32) = .empty,
    // Font grids a grid_resize reached during the batch; the core decides
    // what the size they ended at means (Core.settleFontGridResizesLocked).
    font_grids_resized: std.ArrayListUnmanaged(i64) = .empty,

    // Viewport info per grid (from win_viewport / win_viewport_margins)
    viewport: std.AutoHashMapUnmanaged(i64, Viewport) = .{},
    /// Keyed by Neovim window handle, not grid: the reporter knows windows.
    horizontal_views: std.AutoHashMapUnmanaged(i64, HorizontalView) = .{},
    viewport_margins: std.AutoHashMapUnmanaged(i64, ViewportMargins) = .{},

    // cursor state (grid-relative)
    cursor_grid: i64 = 1,
    cursor_row: u32 = 0,
    cursor_col: u32 = 0,
    cursor_valid: bool = false,

    cursor_visible: bool = true,
    cursor_shape: CursorShape = .block,
    cursor_cell_percentage: u8 = 100,
    cursor_attr_id: u32 = 0,
    cursor_blink_wait_ms: u32 = 0, // wait time before blink starts (ms), 0=no blink
    cursor_blink_on_ms: u32 = 0, // on time for blink cycle (ms)
    cursor_blink_off_ms: u32 = 0, // off time for blink cycle (ms)

    cursor_style_enabled: bool = false,
    mode_infos: std.ArrayListUnmanaged(ModeInfo) = .empty,
    current_mode_idx: usize = 0,
    /// Current mode name (e.g., "normal", "insert", "terminal")
    /// Fixed-size buffer to avoid allocation; null-terminated.
    current_mode_name: [16]u8 = [_]u8{0} ** 16,
    /// A msg_showmode arrived since the last flush event (mode_change clears
    /// showmode on leaving insert only when none did).
    showmode_set_since_flush: bool = false,

    // --- Cell-age stamps for the iCellAge custom-shader input ---
    //
    // Disabled unless a frontend shader actually reads the edit inputs, so
    // the default path builds nothing and fires no callback. Core-thread
    // only: written while handling redraw events, drained during flush.
    shader_inputs_enabled: bool = false,
    /// iCellText rows (on_cell_text_row) and their bookkeeping; independent of the
    /// cell-age flag above, so a shader reading only iCellAge pays nothing for it.
    cell_text_enabled: bool = false,
    /// Runs of cells edited during the current flush.
    cell_stamps: [cell_stamp_capacity]CellStamp = undefined,
    cell_stamp_count: usize = 0,
    /// Distinct rows stamped this flush, for the bulk guard.
    cell_stamp_rows: [max_stamped_rows]StampRow = undefined,
    cell_stamp_row_count: usize = 0,
    /// Set when this flush must zero the whole cell-age texture instead of
    /// stamping: a bulk update (scroll, paste, redraw) whose ghosts would
    /// otherwise linger at the wrong screen position.
    cell_stamp_clear: bool = false,
    /// Cell-age textures an event other than a small grid_line invalidated
    /// this flush (see noteNonEditRedraw): 1 for the main window's, else an
    /// external grid's id. Each is cleared at flush and its stamps dropped;
    /// stamps on other textures still go out. Overflow escalates to a full
    /// clear (cell_stamp_clear).
    cell_stamp_clear_grids: [max_stamp_clear_grids]i64 = undefined,
    cell_stamp_clear_grid_count: usize = 0,

    win_layer: std.AutoHashMapUnmanaged(i64, WinLayer) = .{},

    // Monotonic counter for WinLayer.order (used to emulate goneovim's "last grid_line wins").
    layer_order_counter: u64 = 0,

    // ext_multigrid: external grids (displayed in separate top-level windows)
    // Maps grid_id -> win handle (Neovim window handle, for reference)
    external_grids: std.AutoHashMapUnmanaged(i64, ExternalGridInfo) = .{},

    // ext_windows: pending grid resize requests (processed by core after redraw)
    pending_grid_resizes: std.ArrayListUnmanaged(PendingGridResize) = .empty,

    // Last grid_resize seen for the global grid (id=1) in the current redraw
    // batch. Core compares it against the layout it last requested to detect
    // a Neovim-initiated resize (`:set columns=` / `:set lines=`).
    pending_main_grid_size: ?GridSize = null,

    // ext_windows: pending layout operations (win_move, win_exchange, etc.)
    pending_win_ops: std.ArrayListUnmanaged(PendingWinOp) = .empty,

    // ext_windows: grids awaiting initial resize response from Neovim.
    // Window creation is deferred until grid_resize provides adequate dimensions.
    pending_ext_window_grids: std.AutoHashMapUnmanaged(i64, PendingGridResize) = .{},

    // ext_windows: grids that were created by win_split (persistently tracked).
    // Survives win_hide (tab switch) so win_pos can re-register them as external.
    // Only removed on win_close (permanent close).
    ext_windows_grids: std.AutoHashMapUnmanaged(i64, i64) = .{}, // grid_id -> win_id

    // ext_windows: set during handleRedraw when a composited (non-external,
    // non-float) editor window receives win_close. Used by the promotion
    // logic in rpc_session.zig to detect that Neovim may have re-composited
    // grid 2 as a fallback, which should not block promotion.
    // Cleared after the promotion check.
    composited_win_closed: bool = false,

    // ext_cmdline state
    cmdline_states: std.AutoHashMapUnmanaged(u32, CmdlineState) = .{}, // level -> state
    cmdline_block: CmdlineBlock = .{},
    cmdline_dirty: bool = false,

    // ext_popupmenu state
    popupmenu: PopupmenuState = .{},

    // ext_tabline state
    tabline_state: TablineState = .{},

    // ext_messages state
    message_state: MessageState = .{},
    msg_history_state: MsgHistoryState = .{},

    // Track grid_ids that received grid_scroll events (for frontend pixel offset clearing)
    scrolled_grid_ids: [16]i64 = [_]i64{0} ** 16,
    scrolled_grid_count: u8 = 0,
    // More than 16 distinct grids can scroll in one redraw batch (many
    // external windows/floats). In that case flush derives the complete set
    // from the allocation-free per-grid scroll_notify_pending bits instead of
    // silently dropping callbacks.
    scrolled_grid_overflow: bool = false,

    // Input trace markers for end-to-end perf logging.
    input_trace_seq: u64 = 0,
    input_trace_sent_ns: i64 = 0,
    input_trace_first_grid_event_logged_seq: u64 = 0,
    input_trace_flush_logged_seq: u64 = 0,

    pub fn init(alloc: std.mem.Allocator) Grid {
        return .{ .alloc = alloc };
    }

    fn invalidateSubgridVertexSurface(self: *Grid, grid_id: i64) void {
        const sg = self.sub_grids.getPtr(grid_id) orelse return;
        self.subgrid_surface_vertex_count -|= sg.surface_vertex_count;
        sg.surface_vertex_count = 0;
        sg.vertex_row_ledger_valid = false;
        // The rows go to another surface now, generated afresh. A grid that
        // leaves an external root keeps its GridBuf, and the row loops read
        // this as the rule: left set, a former root drew as a layer with the
        // default background dropped. One that becomes a root starts from
        // false, so the flush-start check sees the flip and regenerates.
        sg.skip_default_bg_last = false;
    }

    fn checkedAggregateCellCount(self: *const Grid, old_len: usize, new_len: usize) !usize {
        if (old_len > self.total_grid_cells) return error.GridTooLarge;
        var total = self.total_grid_cells - old_len;
        total = std.math.add(usize, total, new_len) catch return error.GridTooLarge;
        if (total > MAX_TOTAL_GRID_CELLS) return error.GridTooLarge;
        return total;
    }

    pub fn noteInputTrace(self: *Grid, seq: u64, sent_ns: i64) void {
        self.input_trace_seq = seq;
        self.input_trace_sent_ns = sent_ns;
        self.input_trace_first_grid_event_logged_seq = 0;
        self.input_trace_flush_logged_seq = 0;
    }

    pub fn deinit(self: *Grid) void {
        // global grid
        self.main_buf.deinit(self.alloc);
        self.destroyed_pending.deinit(self.alloc);
        self.rows = 0;
        self.cols = 0;
        self.total_grid_cells = 0;

        var it = self.sub_grids.iterator();
        while (it.next()) |e| {
            e.value_ptr.deinit(self.alloc);
        }
        self.sub_grids.deinit(self.alloc);
        self.win_pos.deinit(self.alloc);
        self.grid_win_ids.deinit(self.alloc);
        self.float_follows.deinit(self.alloc);
        self.float_config_wanted.deinit(self.alloc);
        self.win_layer.deinit(self.alloc);
        self.external_grids.deinit(self.alloc);
        self.pending_grid_resizes.deinit(self.alloc);
        self.pending_win_ops.deinit(self.alloc);
        self.pending_ext_window_grids.deinit(self.alloc);
        self.ext_windows_grids.deinit(self.alloc);
        self.grid_metrics.deinit(self.alloc);
        self.grid_fonts.deinit(self.alloc);
        self.win_frames.deinit(self.alloc);
        self.split_request_held.deinit(self.alloc);
        self.font_query_wanted.deinit(self.alloc);
        self.font_releases_pending.deinit(self.alloc);
        self.font_grids_resized.deinit(self.alloc);
        self.viewport.deinit(self.alloc);
        self.horizontal_views.deinit(self.alloc);
        self.viewport_margins.deinit(self.alloc);

        self.cursor_valid = false;
        self.cursor_grid = 1;
        self.cursor_row = 0;
        self.cursor_col = 0;

        // ext_cmdline
        var cmdline_it = self.cmdline_states.iterator();
        while (cmdline_it.next()) |e| {
            e.value_ptr.deinit(self.alloc);
        }
        self.cmdline_states.deinit(self.alloc);
        self.cmdline_block.deinit(self.alloc);

        // ext_popupmenu
        self.popupmenu.deinit(self.alloc);

        // ext_tabline
        self.tabline_state.deinit(self.alloc);

        // ext_messages
        self.message_state.deinit(self.alloc);
        self.msg_history_state.deinit(self.alloc);

        // mode info
        self.mode_infos.deinit(self.alloc);

        // cell overflow (values are inline, no per-entry free needed)
        self.cell_overflow.deinit(self.alloc);
        var overflow_grid_it = self.overflow_by_grid.valueIterator();
        while (overflow_grid_it.next()) |index| index.deinit(self.alloc);
        self.overflow_by_grid.deinit(self.alloc);
        self.overflow_key_scratch.deinit(self.alloc);
        self.overflow_moved_scratch.deinit(self.alloc);
    }

    /// Reset all channel-bound state for a new RPC session (`:restart`,
    /// `:connect`, hot-swap connect, etc.).
    ///
    /// The new server uses a fresh grid_id space and never sends
    /// `grid_destroy` / `cmdline_hide` / `popupmenu_hide` / `tabline_hide`
    /// / `msg_clear` for the previous session's UI overlays. Without an
    /// explicit teardown, any leftover entry in `sub_grids` / `win_pos` /
    /// `win_layer` is rendered as a stale composited float by
    /// flush.zig's main rebuild and reported as a visible grid by
    /// nvim_core.zig:getVisibleGridsSnapshotLocked (hit-testing). The same logic
    /// applies to ext UI state that survives across the channel close.
    ///
    /// Preserves intentionally:
    ///   - global grid (id=1) cells / dimensions: the new session's
    ///     `grid_resize 1` + `grid_line` overwrite progressively, and the
    ///     frontend's last committed frame keeps the screen stable
    ///     between sessions (no flush runs in the gap).
    ///   - `hl` highlight table: owned outside this struct and reset by the
    ///     caller; the new session redefines hl_ids via hl_attr_define.
    ///   - mode info / cursor shape: redefined by the new session's
    ///     `mode_info_set` + `mode_change`.
    ///   - dirty bitmap state: `markAllDirty()` is invoked so the first
    ///     post-attach flush of the new session unconditionally rebuilds.
    ///
    /// Most clears retain capacity so the next session does not pay
    /// reallocation cost for typical workloads. Placement maps are released:
    /// their independent hostile-input limit is intentionally large, and a
    /// previous session's high-water allocation must not remain resident.
    pub fn resetForNewSession(self: *Grid) void {
        // Composited / multigrid layout: stale entries here would be
        // emitted as floats by flush.zig's main rebuild (iterating win_pos)
        // and counted as visible by getVisibleGridsSnapshotLocked.
        var sg_it = self.sub_grids.iterator();
        while (sg_it.next()) |e| {
            e.value_ptr.deinit(self.alloc);
        }
        self.sub_grids.deinit(self.alloc);
        self.sub_grids = .{};
        self.total_grid_cells = self.main_buf.cells.len;
        // A destroy owed to the old attachment can name a grid the new one has live.
        self.destroyed_pending.clearRetainingCapacity();
        self.win_pos.deinit(self.alloc);
        self.win_pos = .{};
        self.grid_win_ids.deinit(self.alloc);
        self.grid_win_ids = .{};
        self.win_layer.deinit(self.alloc);
        self.win_layer = .{};
        self.viewport.clearRetainingCapacity();
        self.horizontal_views.clearRetainingCapacity();
        self.viewport_margins.clearRetainingCapacity();
        self.grid_metrics.clearRetainingCapacity();
        // Slot references are dropped by Core.resetFontSlotsForNewSession.
        self.grid_fonts.clearRetainingCapacity();
        self.win_frames.clearRetainingCapacity();
        self.split_request_held.clearRetainingCapacity();
        self.font_query_wanted.clearRetainingCapacity();
        self.font_releases_pending.clearRetainingCapacity();
        self.font_grids_resized.clearRetainingCapacity();
        self.clearAllOverflow();
        self.layer_order_counter = 0;
        self.subgrid_surface_vertex_count = 0;
        self.composited_win_closed = false;

        // Cursor: a stale `cursor_grid` pointing at a now-deleted sub_grid
        // would briefly drive cursor rendering at a stale offset before
        // the new session's first grid_cursor_goto arrives.
        self.cursor_grid = 1;
        self.cursor_row = 0;
        self.cursor_col = 0;
        self.cursor_valid = false;
        // busy_start/busy_stop are its only writers, and a fresh attach
        // never sends busy_stop: a busy_stop lost with the old session would
        // hide the cursor until the next unrelated busy pair.
        self.cursor_visible = true;

        // ext_cmdline: the new server has no notion of these levels.
        // Mark dirty so the next flush re-emits hide based on absence
        // of any visible level.
        var cm_it = self.cmdline_states.iterator();
        while (cm_it.next()) |e| {
            e.value_ptr.deinit(self.alloc);
        }
        self.cmdline_states.clearRetainingCapacity();
        self.cmdline_block.clear(self.alloc);
        self.cmdline_dirty = true;

        // ext_popupmenu / ext_tabline / ext_messages.
        self.popupmenu.clear(self.alloc);
        self.tabline_state.clear(self.alloc);
        self.message_state.clear(self.alloc);
        self.msg_history_state.clear(self.alloc);

        // Scroll bookkeeping: a pending op refers to the old session's
        // grid_id and would apply to an unrelated grid in the new
        // session if grid_ids overlap.
        self.scrolled_grid_count = 0;
        self.scrolled_grid_overflow = false;
        self.main_buf.scroll_notify_pending = false;
        self.main_buf.scroll_notify_rows = 0;

        // Bump revs so any rev-equality short-circuit (e.g. last_sent_*
        // tracking on the Core side) cannot match the new session's
        // first frame against the old session's last frame.
        self.glyph_working_set_rev +%= 1;
        self.cursor_rev +%= 1;

        // Force the first flush of the new session to redraw grid 1.
        // grid_resize will markAllDirty too, but this is the no-op-resize
        // case (same dimensions) where redraw_handler doesn't reach
        // resizeGrid.
        self.main_buf.markAllDirty();
    }

    // ── Cell overflow helpers ────────────────────────────────────────

    /// Get extra codepoints for a cell, or null if it has only one codepoint.
    pub fn getOverflow(self: *const Grid, grid_id: i64, row: u32, col: u32) ?[]const u32 {
        // Do not let an overflow cluster in another grid force a per-cell
        // lookup in this grid.
        if (self.overflowCountForGrid(grid_id) == 0) return null;
        if (self.cell_overflow.getPtr(.{ .grid_id = grid_id, .row = row, .col = col })) |v| {
            return v.slice();
        }
        return null;
    }

    pub fn overflowCountForGrid(self: *const Grid, grid_id: i64) usize {
        const index = self.overflow_by_grid.get(grid_id) orelse return 0;
        return index.keys.items.len;
    }

    fn ensureOverflowGridIndexCapacity(self: *Grid, key: OverflowKey) !void {
        const gop = try self.overflow_by_grid.getOrPut(self.alloc, key.grid_id);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        errdefer if (!gop.found_existing) self.releaseOverflowIndexForGrid(key.grid_id);
        try gop.value_ptr.keys.ensureUnusedCapacity(self.alloc, 1);
        try gop.value_ptr.positions.ensureUnusedCapacity(self.alloc, 1);
    }

    fn addOverflowIndexAssumeCapacity(self: *Grid, key: OverflowKey) void {
        const index = self.overflow_by_grid.getPtr(key.grid_id).?;
        std.debug.assert(!index.positions.contains(key));
        const pos = index.keys.items.len;
        index.keys.appendAssumeCapacity(key);
        index.positions.putAssumeCapacity(key, pos);
    }

    fn removeOverflowIndex(self: *Grid, key: OverflowKey) void {
        const index = self.overflow_by_grid.getPtr(key.grid_id) orelse return;
        const pos = index.positions.get(key) orelse return;
        const last_pos = index.keys.items.len - 1;
        const last_key = index.keys.items[last_pos];
        _ = index.positions.remove(key);
        index.keys.items.len = last_pos;
        if (pos != last_pos) {
            index.keys.items[pos] = last_key;
            index.positions.getPtr(last_key).?.* = pos;
        }
    }

    fn removeOverflowKey(self: *Grid, key: OverflowKey) bool {
        if (!self.cell_overflow.remove(key)) return false;
        self.removeOverflowIndex(key);
        return true;
    }

    fn releaseOverflowIndexForGrid(self: *Grid, grid_id: i64) void {
        if (self.overflow_by_grid.fetchRemove(grid_id)) |removed| {
            var index = removed.value;
            index.deinit(self.alloc);
        }
    }

    /// Remove overflow entry for a single cell.
    pub fn removeOverflow(self: *Grid, grid_id: i64, row: u32, col: u32) void {
        if (self.overflowCountForGrid(grid_id) == 0) return;
        _ = self.removeOverflowKey(.{ .grid_id = grid_id, .row = row, .col = col });
    }

    /// Remove all overflow entries.
    pub fn clearAllOverflow(self: *Grid) void {
        self.cell_overflow.clearRetainingCapacity();
        var it = self.overflow_by_grid.valueIterator();
        while (it.next()) |index| index.deinit(self.alloc);
        self.overflow_by_grid.deinit(self.alloc);
        self.overflow_by_grid = .{};
    }

    fn ensureOverflowScratchCapacity(self: *Grid, entry_count: usize) !void {
        try self.overflow_key_scratch.ensureTotalCapacity(self.alloc, entry_count);
        try self.overflow_moved_scratch.ensureTotalCapacity(self.alloc, entry_count);
    }

    /// Remove matching entries in one allocation-free map pass. Removing the
    /// iterator's current entry only marks that slot as a tombstone; the
    /// iterator's metadata storage and next index remain valid.
    fn removeOverflowMatching(self: *Grid, grid_id: i64, ctx: anytype, comptime match: fn (@TypeOf(ctx), OverflowKey) bool) void {
        const index = self.overflow_by_grid.getPtr(grid_id) orelse return;
        var i: usize = 0;
        while (i < index.keys.items.len) {
            const key = index.keys.items[i];
            if (match(ctx, key)) {
                _ = self.removeOverflowKey(key);
            } else {
                i += 1;
            }
        }
    }

    /// Remove all overflow entries for a specific grid_id.
    pub fn clearOverflowForGrid(self: *Grid, grid_id: i64) void {
        if (self.overflowCountForGrid(grid_id) != 0) {
            const Ctx = struct {
                grid_id: i64,
                fn match(c: @This(), k: OverflowKey) bool {
                    return k.grid_id == c.grid_id;
                }
            };
            self.removeOverflowMatching(grid_id, Ctx{ .grid_id = grid_id }, Ctx.match);
        }
        // Unlike per-cell removal, grid lifecycle operations must release the
        // child allocations and parent entry. Otherwise a stream of distinct
        // destroyed grid IDs retains every historical high-water capacity.
        self.releaseOverflowIndexForGrid(grid_id);
    }

    /// Remove overflow entries for a grid that fall outside [0, rows) x [0, cols).
    /// Entries within the overlap region are preserved (matching resize cell copy).
    pub fn trimOverflowForGrid(self: *Grid, grid_id: i64, rows: u32, cols: u32) void {
        if (self.overflowCountForGrid(grid_id) == 0) return;
        const Ctx = struct {
            grid_id: i64,
            rows: u32,
            cols: u32,
            fn match(c: @This(), k: OverflowKey) bool {
                return k.grid_id == c.grid_id and (k.row >= c.rows or k.col >= c.cols);
            }
        };
        self.removeOverflowMatching(grid_id, Ctx{ .grid_id = grid_id, .rows = rows, .cols = cols }, Ctx.match);
    }

    /// Move overflow entries during a scroll operation.
    /// Entries in the scroll region are shifted by `shift_rows`, entries in the
    /// vacated band are removed.
    ///
    /// Relies on the Grid invariant that both overflow scratch buffers hold
    /// at least `cell_overflow.count()` entries, which putCellGridCluster
    /// upholds via ensureOverflowScratchCapacity before every insert; callers
    /// owe nothing, and no allocation happens after the base cells moved.
    pub fn scrollOverflow(self: *Grid, grid_id: i64, top: u32, bot: u32, left: u32, right: u32, rows_delta: i32) void {
        const grid_overflow_count = self.overflowCountForGrid(grid_id);
        if (grid_overflow_count == 0) return;
        if (rows_delta == 0 or top >= bot or left >= right) return;

        const height = bot - top;
        const shift: u32 = scrollShift(rows_delta, height);
        if (shift >= height) {
            self.clearOverflowRect(grid_id, top, bot, left, right);
            return;
        }

        // Collect only sparse overflow entries, not every cell in the scroll
        // rectangle.
        std.debug.assert(self.overflow_key_scratch.capacity >= grid_overflow_count);
        std.debug.assert(self.overflow_moved_scratch.capacity >= grid_overflow_count);
        self.overflow_key_scratch.clearRetainingCapacity();
        self.overflow_moved_scratch.clearRetainingCapacity();
        const index = self.overflow_by_grid.getPtr(grid_id).?;
        for (index.keys.items) |key| {
            if (key.row < top or key.row >= bot or
                key.col < left or key.col >= right) continue;
            self.overflow_key_scratch.appendAssumeCapacity(key);

            const survives = if (rows_delta > 0)
                key.row >= top + shift
            else
                key.row < bot - shift;
            if (!survives) continue;
            self.overflow_moved_scratch.appendAssumeCapacity(.{
                .new_key = .{
                    .grid_id = grid_id,
                    .row = if (rows_delta > 0) key.row - shift else key.row + shift,
                    .col = key.col,
                },
                .value = self.cell_overflow.get(key).?,
            });
        }

        // Remove every original in the rectangle before re-inserting moved
        // values. The final count cannot exceed the pre-scroll count, so each
        // putAssumeCapacity is infallible even with tombstones.
        for (self.overflow_key_scratch.items) |key| {
            _ = self.removeOverflowKey(key);
        }
        for (self.overflow_moved_scratch.items) |moved| {
            self.cell_overflow.putAssumeCapacity(moved.new_key, moved.value);
            self.addOverflowIndexAssumeCapacity(moved.new_key);
        }
        self.overflow_moved_scratch.clearRetainingCapacity();
    }

    /// Remove overflow entries in a rectangular cell region.
    pub fn clearOverflowRect(self: *Grid, grid_id: i64, row_start: u32, row_end: u32, col_start: u32, col_end: u32) void {
        if (self.overflowCountForGrid(grid_id) == 0) return;
        const Ctx = struct {
            grid_id: i64,
            row_start: u32,
            row_end: u32,
            col_start: u32,
            col_end: u32,
            fn match(c: @This(), k: OverflowKey) bool {
                return k.grid_id == c.grid_id and
                    k.row >= c.row_start and k.row < c.row_end and
                    k.col >= c.col_start and k.col < c.col_end;
            }
        };
        self.removeOverflowMatching(grid_id, Ctx{
            .grid_id = grid_id,
            .row_start = row_start,
            .row_end = row_end,
            .col_start = col_start,
            .col_end = col_end,
        }, Ctx.match);
    }

    // ── End cell overflow helpers ────────────────────────────────────

    // Per-grid cell metrics in drawable pixels (for goneovim-like float positioning).
    pub const CellMetricsPx = struct {
        cell_w_px: u32,
        cell_h_px: u32,
    };

    pub fn setGridMetricsPx(self: *Grid, grid_id: i64, cell_w_px: u32, cell_h_px: u32) !void {
        // Placement divides by the cell size; the layout path maps 0 to 1 px.
        std.debug.assert(cell_w_px != 0);
        std.debug.assert(cell_h_px != 0);
        try self.grid_metrics.put(self.alloc, grid_id, .{ .cell_w_px = cell_w_px, .cell_h_px = cell_h_px });
    }

    pub fn getGridMetricsPx(self: *const Grid, grid_id: i64) CellMetricsPx {
        if (self.grid_metrics.get(grid_id)) |m| return m;
        // Fallback to global grid metrics; if not set, assume 1 to avoid div-by-zero.
        if (self.grid_metrics.get(1)) |m1| return m1;
        return .{ .cell_w_px = 1, .cell_h_px = 1 };
    }

    pub fn getCellHL(self: *const Grid, row: u32, col: u32) u32 {
        return self.main_buf.getCell(row, col).hl;
    }

    /// Record a run of cells edited by a keystroke, for the iCellAge shader
    /// input. No-op unless a frontend shader asked for the data.
    ///
    /// Caller has already applied the per-event gates (Insert-like mode,
    /// grid_line on the main grid, not a full-row rewrite); this applies the
    /// flush-level bulk guard: once more than `max_stamped_rows` distinct
    /// rows have been touched, the flush switches to clearing the whole
    /// texture. A scroll that arrives as row-by-row grid_line with ragged
    /// right edges slips past the per-event width check but not this one.
    pub fn stampEditedCells(self: *Grid, stamp_grid: i64, row: u32, col: u32, count: u32) void {
        if (!self.shader_inputs_enabled) return;
        if (self.cell_stamp_clear) return; // already bulk; nothing to add
        if (count == 0) return;
        const grid_i16 = std.math.cast(i16, stamp_grid) orelse return;

        // New row? Apply the bulk guard before recording it.
        var seen = false;
        for (self.cell_stamp_rows[0..self.cell_stamp_row_count]) |r| {
            if (r.grid == stamp_grid and r.row == row) {
                seen = true;
                break;
            }
        }
        if (!seen) {
            if (self.cell_stamp_row_count >= max_stamped_rows) {
                self.markCellStampBulk();
                return;
            }
            self.cell_stamp_rows[self.cell_stamp_row_count] = .{ .grid = stamp_grid, .row = row };
            self.cell_stamp_row_count += 1;
        }

        if (self.cell_stamp_count >= cell_stamp_capacity) {
            // More runs than a keystroke edit can plausibly produce.
            self.markCellStampBulk();
            return;
        }
        self.cell_stamps[self.cell_stamp_count] = .{
            .row = std.math.cast(u16, row) orelse return,
            .col = std.math.cast(u16, col) orelse return,
            .count = std.math.cast(u16, count) orelse return,
            .grid = grid_i16,
        };
        self.cell_stamp_count += 1;
    }

    /// Record again, under `grid_id` and in that grid's own cells, a run
    /// stampEditedCells just recorded for the surface `grid_id` is composited
    /// on: a window with a shader chain has a cell-age texture of its own.
    /// Takes no row of the bulk guard (the surface stamp passed it).
    pub fn stampShaderChainGridCells(self: *Grid, grid_id: i64, row: u32, col: u32, count: u32) void {
        if (self.cell_stamp_clear) return;
        if (self.cell_stamp_count >= cell_stamp_capacity) {
            self.markCellStampBulk();
            return;
        }
        self.cell_stamps[self.cell_stamp_count] = .{
            .row = std.math.cast(u16, row) orelse return,
            .col = std.math.cast(u16, col) orelse return,
            .count = std.math.cast(u16, count) orelse return,
            .grid = std.math.cast(i16, grid_id) orelse return,
        };
        self.cell_stamp_count += 1;
    }

    /// Switch this flush to "clear the whole cell-age texture". Used for bulk
    /// updates, where keeping in-flight ghosts would leave them at a screen
    /// position their text no longer occupies.
    pub fn markCellStampBulk(self: *Grid) void {
        if (!self.shader_inputs_enabled) return;
        self.cell_stamp_clear = true;
        self.cell_stamp_count = 0;
        self.cell_stamp_row_count = 0;
    }

    /// Which cell-age texture a grid's cells live on: the main window's (1)
    /// for grid 1 and every composited sub-grid, an external window's own
    /// for a grid shown in a separate OS window.
    pub fn stampTargetForGrid(self: *const Grid, grid_id: i64) i64 {
        if (grid_id != 1 and self.external_grids.contains(grid_id)) return grid_id;
        return 1;
    }

    /// Note that an event OTHER than a small `grid_line` changed what this
    /// flush draws on `grid_id` — a scroll, a clear, a resize, a window
    /// move. Such a flush is not a keystroke edit on that grid's texture,
    /// whatever the mode: its stamps there must not be delivered and any
    /// ghost still on that texture must be dropped (its text is no longer
    /// where the ghost is). Other textures are untouched: the main window
    /// repainting its ruler must not erase the smoke in an external float
    /// that was typed into a frame earlier. The decision is made per texture
    /// at flush time by buildCellStampDelivery.
    ///
    /// Mode is deliberately not consulted. It looked like a good proxy but
    /// it is wrong in both directions: Normal-mode `x` is an edit, and a
    /// `mode_change` can trail the first typed character's `grid_line`
    /// inside one batch.
    pub fn noteNonEditRedraw(self: *Grid, grid_id: i64) void {
        if (!self.shader_inputs_enabled) return;
        if (self.cell_stamp_clear) return;
        const target = self.stampTargetForGrid(grid_id);
        for (self.cell_stamp_clear_grids[0..self.cell_stamp_clear_grid_count]) |g| {
            if (g == target) return;
        }
        if (self.cell_stamp_clear_grid_count >= max_stamp_clear_grids) {
            self.markCellStampBulk();
            return;
        }
        self.cell_stamp_clear_grids[self.cell_stamp_clear_grid_count] = target;
        self.cell_stamp_clear_grid_count += 1;
    }

    /// True when this flush invalidated the texture `target` (1 = main).
    pub fn cellStampGridCleared(self: *const Grid, target: i64) bool {
        if (self.cell_stamp_clear) return true;
        for (self.cell_stamp_clear_grids[0..self.cell_stamp_clear_grid_count]) |g| {
            if (g == target) return true;
        }
        return false;
    }

    /// Assemble what on_cell_age_stamps delivers for this flush: one
    /// `count == 0` marker per invalidated texture (the frontend zeroes that
    /// texture), then every stamp whose texture was NOT invalidated. A grid
    /// with a shader chain shares its surface's fate: its texture is cleared
    /// with the surface's and its stamps dropped with them. Returns the
    /// number of entries written. Not used when cell_stamp_clear is set —
    /// that is the `clear` argument's job.
    pub fn buildCellStampDelivery(self: *const Grid, out: *[cell_stamp_delivery_capacity]CellStamp) usize {
        var n: usize = 0;
        for (self.cell_stamp_clear_grids[0..self.cell_stamp_clear_grid_count]) |g| {
            out[n] = .{ .row = 0, .col = 0, .count = 0, .grid = std.math.cast(i16, g) orelse continue };
            n += 1;
        }
        if (self.shader_chain_win_count != 0 and self.cell_stamp_clear_grid_count != 0) {
            // Capped at max_window_chains, the room out has for these.
            const cap = n + shader_registry.max_window_chains;
            var it = self.grid_win_ids.keyIterator();
            while (it.next()) |id| {
                if (n == cap) break;
                if (self.isSurfaceRoot(id.*) or !self.hasShaderChain(id.*)) continue;
                if (!self.cellStampGridCleared(self.stampTargetForGrid(id.*))) continue;
                out[n] = .{ .row = 0, .col = 0, .count = 0, .grid = std.math.cast(i16, id.*) orelse continue };
                n += 1;
            }
        }
        for (self.cell_stamps[0..self.cell_stamp_count]) |st| {
            if (self.cellStampGridCleared(st.grid)) continue;
            if (self.shader_chain_win_count != 0 and self.cellStampGridCleared(self.stampTargetForGrid(st.grid))) continue;
            out[n] = st;
            n += 1;
        }
        return n;
    }

    /// Drop everything recorded for the flush that just ended.
    pub fn resetCellStamps(self: *Grid) void {
        self.cell_stamp_count = 0;
        self.cell_stamp_row_count = 0;
        self.cell_stamp_clear = false;
        self.cell_stamp_clear_grid_count = 0;
    }

    pub fn getCellHLGrid(self: *const Grid, grid_id: i64, row: u32, col: u32) u32 {
        return self.getCellGrid(grid_id, row, col).hl;
    }

    /// Get cell at (row, col) for global grid
    pub fn getCell(self: *const Grid, row: u32, col: u32) Cell {
        return self.main_buf.getCell(row, col);
    }

    /// Get cell at (row, col) for any grid
    pub fn getCellGrid(self: *const Grid, grid_id: i64, row: u32, col: u32) Cell {
        const buf = self.bufForConst(grid_id) orelse return .{ .cp = 0, .hl = 0 };
        return buf.getCell(row, col);
    }

    pub fn isRowDirty(self: *const Grid, row: u32) bool {
        return self.main_buf.isRowDirty(row);
    }

    pub fn markDirtyRow(self: *Grid, row: u32) void {
        self.main_buf.markDirtyRow(row);
    }

    pub fn markDirtyRect(self: *Grid, top: u32, bot: u32) void {
        self.main_buf.markDirtyRect(top, bot);
    }

    pub fn markAllDirty(self: *Grid) void {
        self.main_buf.markAllDirty();
    }

    /// Grid 1 and every sub-grid: the whole display is owed again.
    pub fn markEverySurfaceDirty(self: *Grid) void {
        self.main_buf.markAllDirty();
        var sg_it = self.sub_grids.valueIterator();
        while (sg_it.next()) |sg| sg.markAllDirty();
    }

    /// Mark the grids surface `root` composites dirty: the root and every
    /// grid whose anchor chain resolves to it. Other surfaces keep their state.
    pub fn markSurfaceDirty(self: *Grid, root: i64) void {
        if (root == 1) self.main_buf.markAllDirty();
        var sg_it = self.sub_grids.iterator();
        while (sg_it.next()) |e| {
            if (self.surfaceForGrid(e.key_ptr.*) == root) e.value_ptr.markAllDirty();
        }
    }

    pub fn clearDirty(self: *Grid) void {
        self.main_buf.clearDirtyContent();
    }

    /// The bracket committed: drop what every grid owed for it.
    pub fn commitOwed(self: *Grid) void {
        self.main_buf.commitOwed();
        var sg_it = self.sub_grids.valueIterator();
        while (sg_it.next()) |sg| sg.commitOwed();
    }

    /// The bracket was refused: every grid owes again what it sent. A grid
    /// created inside the flush owes its rows like any other.
    pub fn returnOwed(self: *Grid) void {
        self.main_buf.returnOwed();
        var sg_it = self.sub_grids.valueIterator();
        while (sg_it.next()) |sg| sg.returnOwed();
    }

    /// Debug check of the `rows`/`cols` mirror of `main_buf`; for flush entry.
    pub fn assertMainShapeMirrored(self: *const Grid) void {
        std.debug.assert(self.rows == self.main_buf.rows);
        std.debug.assert(self.cols == self.main_buf.cols);
    }

    pub fn resize(self: *Grid, rows: u32, cols: u32) !void {
        const new_len = try checkedGridCellCount(rows, cols);
        const new_total = try self.checkedAggregateCellCount(self.main_buf.cells.len, new_len);
        // GridBuf.resize is transactional: on OOM the previous buffer is left
        // intact and rows/cols/total below still describe the old shape.
        try self.main_buf.resize(self.alloc, rows, cols);
        self.rows = rows;
        self.cols = cols;
        self.total_grid_cells = new_total;
        // GridBuf.resize already marked everything dirty via dirty_all.
    }

    /// The render buffer for `grid_id`. Grid 1 lives in `main_buf`, never in
    /// `sub_grids`.
    pub fn bufFor(self: *Grid, grid_id: i64) ?*GridBuf {
        if (grid_id == 1) return &self.main_buf;
        return self.sub_grids.getPtr(grid_id);
    }

    pub fn bufForConst(self: *const Grid, grid_id: i64) ?*const GridBuf {
        if (grid_id == 1) return &self.main_buf;
        return self.sub_grids.getPtr(grid_id);
    }

    /// Whether a grid's cells reach a surface: grid 1 always, a sub-grid once
    /// placed or made an external root. Grid 1 short-circuits so grid_line on
    /// it does no hash lookup.
    pub fn gridShown(self: *const Grid, grid_id: i64) bool {
        return self.isSurfaceRoot(grid_id) or self.win_pos.contains(grid_id);
    }

    pub fn putCell(self: *Grid, row: u32, col: u32, cp: u32, hl: u32) void {
        self.putCellBuf(&self.main_buf, 1, row, col, cp, hl);
    }

    pub fn resizeGrid(self: *Grid, grid_id: i64, rows: u32, cols: u32) !void {
        // Validate before creating the sub-grid so an invalid request cannot
        // leave a phantom empty sub-grid behind.
        _ = try checkedGridCellCount(rows, cols);
        if (grid_id == 1) {
            const shape_changed = self.rows != rows or self.cols != cols;
            try self.resize(rows, cols);
            if (shape_changed) self.glyph_working_set_rev +%= 1;
            // Grid 1's cursor layer is gated on cursor_rev alone (the main
            // pass has already cleared the rows by then), so a shrink under
            // the cursor must bump it to reach the out-of-grid empty set.
            if (shape_changed and self.cursor_grid == 1 and self.cursor_valid) self.cursor_rev +%= 1;
            self.invalidateCursorOutside(grid_id, rows, cols);
            // Remove overflow entries that fall outside the new dimensions.
            // Entries within [0, rows) x [0, cols) are preserved (matching
            // the cell copy behavior of resize()).
            self.trimOverflowForGrid(grid_id, rows, cols);
            self.markAllDirty();
            return;
        }
        if (self.sub_grids.getPtr(grid_id)) |sg| {
            const shape_changed = sg.rows != rows or sg.cols != cols;
            const new_len = try checkedGridCellCount(rows, cols);
            const new_total = try self.checkedAggregateCellCount(sg.cells.len, new_len);
            const old_surface_vertex_count = sg.surface_vertex_count;
            if (shape_changed) self.noteLayerCoverageLeaving(grid_id);
            try sg.resize(self.alloc, rows, cols);
            self.subgrid_surface_vertex_count -|= old_surface_vertex_count;
            if (shape_changed and self.gridShown(grid_id)) self.glyph_working_set_rev +%= 1;
            self.total_grid_cells = new_total;
            self.trimOverflowForGrid(grid_id, rows, cols);
            // What the size means to the grid's font is the core's to decide
            // (Core.settleFontGridResizesLocked).
            if (self.grid_fonts.contains(grid_id) and
                std.mem.indexOfScalar(i64, self.font_grids_resized.items, grid_id) == null)
            {
                self.font_grids_resized.append(self.alloc, grid_id) catch {
                    std.log.warn("per-grid font: resize of grid={d} dropped", .{grid_id});
                };
            }
            self.invalidateCursorOutside(grid_id, rows, cols);

            // The pixels the resize exposes are the frontend's, from the
            // layout it publishes. A resize to or from a zero dimension also
            // changes whether the grid counts as a layer, and with it every
            // root row's `skip_default_bg`; the flush regenerates those
            // (regenerateRootsWhoseDefaultBgRuleFlipped).
            if (shape_changed and self.external_grids.contains(grid_id)) self.reresolveAnchoredFloats(grid_id);
            return;
        }

        const new_len = try checkedGridCellCount(rows, cols);
        const new_total = try self.checkedAggregateCellCount(0, new_len);
        if (!subgridInsertFits(self.sub_grids.count(), true)) return error.TooManySubgrids;
        const sg = blk: {
            var new_grid: GridBuf = .{};
            errdefer new_grid.deinit(self.alloc);
            try new_grid.resize(self.alloc, rows, cols);
            try self.sub_grids.put(self.alloc, grid_id, new_grid);
            break :blk self.sub_grids.getPtr(grid_id).?;
        };
        _ = sg;
        self.total_grid_cells = new_total;
        if (self.gridShown(grid_id)) self.glyph_working_set_rev +%= 1;
        self.trimOverflowForGrid(grid_id, rows, cols);
        // A grid appearing as grid 1's FIRST layer flips `skip_default_bg`
        // for every root row; the flush regenerates those
        // (regenerateRootsWhoseDefaultBgRuleFlipped).
    }

    /// Keeps `cursor_valid => cursor inside cursor_grid` across a shrink.
    /// Neovim's own cursor never leaves its grid, so a shrink past it is
    /// followed by a grid_cursor_goto to a different cell; until then nothing
    /// is drawn, as the consumers' bounds checks already did. Clamping instead
    /// would draw a cursor on a cell Neovim never named.
    fn invalidateCursorOutside(self: *Grid, grid_id: i64, rows: u32, cols: u32) void {
        if (!self.cursor_valid or self.cursor_grid != grid_id) return;
        if (self.cursor_row < rows and self.cursor_col < cols) return;
        self.cursor_valid = false;
        self.cursor_rev +%= 1;
    }

    pub fn clearGrid(self: *Grid, grid_id: i64) void {
        if (grid_id == 1) {
            self.glyph_working_set_rev +%= 1;
            self.main_buf.clear();
            self.clearOverflowForGrid(1);
            // The cursor cell's glyph is gone; see resizeGrid.
            if (self.cursor_grid == 1 and self.cursor_valid) self.cursor_rev +%= 1;
            return;
        }
        if (self.sub_grids.getPtr(grid_id)) |sg| {
            sg.clear();
            if (self.gridShown(grid_id)) self.glyph_working_set_rev +%= 1;
        }
        self.clearOverflowForGrid(grid_id);

        // Only a placed grid has a band, on the surface that composites it.
        if (self.win_pos.get(grid_id)) |p| self.dirtyLayerBand(p, self.layerRows(grid_id));
    }

    /// Resolve the owning surface through the complete anchor chain without
    /// allocating or guessing a main surface for missing/cyclic placement.
    pub fn surfaceForGrid(self: *const Grid, grid_id: i64) ?i64 {
        var id = grid_id;
        var remaining = self.win_pos.count() + 1;
        while (remaining > 0) : (remaining -= 1) {
            if (self.isSurfaceRoot(id)) return id;
            const pos = self.win_pos.get(id) orelse return null;
            id = pos.anchor_grid;
        }
        return null;
    }

    /// iCellText: a surface row's text is sent without the cells a higher
    /// layer covers (flush.sendCellTextRowAt), and Neovim does not redraw
    /// grid 1 under a float. So when `grid_id` is about to stop covering its
    /// rect (hidden, closed, moved, resized, re-stacked, sent external), the
    /// rows beneath it on the same surface, the root's and every other
    /// layer's, are owed their text again. Call before the placement or
    /// size changes. Only while a shader reads the inputs.
    pub fn noteLayerCoverageLeaving(self: *Grid, grid_id: i64) void {
        if (!self.cell_text_enabled or self.isSurfaceRoot(grid_id) or self.hasTextBand(grid_id)) return;
        const pos = self.win_pos.get(grid_id) orelse return;
        const rows = (self.sub_grids.getPtr(grid_id) orelse return).rows;
        const placed = self.surfacePlacement(pos) orelse return;
        const top = placed.row;
        const bot = placed.row + rows;
        if (self.bufFor(placed.surface)) |root| {
            root.markDirtyRect(std.math.cast(u32, @max(top, 0)) orelse return, std.math.cast(u32, @max(bot, 0)) orelse return);
        }
        var it = self.win_pos.iterator();
        while (it.next()) |e| {
            const id = e.key_ptr.*;
            if (id == grid_id or self.isSurfaceRoot(id)) continue;
            const p = self.surfacePlacement(e.value_ptr.*) orelse continue;
            if (p.surface != placed.surface) continue;
            const sg = self.sub_grids.getPtr(id) orelse continue;
            const lt = @max(top - p.row, 0);
            const lb = @min(bot - p.row, @as(i64, sg.rows));
            if (lt >= lb) continue;
            sg.markDirtyRect(@intCast(lt), @intCast(lb));
        }
    }

    /// The other half of noteLayerCoverageLeaving: a layer that lands on a
    /// new rect or stacking resends its own text there. Call after the
    /// placement changes.
    pub fn noteLayerCoverageArrived(self: *Grid, grid_id: i64) void {
        if (!self.cell_text_enabled or self.isSurfaceRoot(grid_id) or self.hasTextBand(grid_id)) return;
        if (!self.win_pos.contains(grid_id)) return;
        if (self.sub_grids.getPtr(grid_id)) |sg| sg.markAllDirty();
    }

    /// A layer whose iCellText rows go to a band of their own (one in its
    /// own font, on a root in its own font, or whose window has a shader
    /// chain; flush.isFontLayerOf). Its band does not depend on where it is
    /// placed, and it covers nothing.
    fn hasTextBand(self: *const Grid, grid_id: i64) bool {
        if (self.grid_fonts.count() == 0 and self.shader_chain_win_count == 0) return false;
        if (self.grid_fonts.contains(grid_id) or self.hasShaderChain(grid_id)) return true;
        const surface = self.surfaceForGrid(grid_id) orelse return false;
        return self.grid_fonts.contains(surface);
    }

    /// Where a placed grid sits on the surface that composites it, in that
    /// surface's cells (GridPos is stored in them). Null when the anchor chain
    /// does not resolve.
    pub fn surfacePlacement(self: *const Grid, p: GridPos) ?SurfacePlacement {
        const surface = self.surfaceForGrid(p.anchor_grid) orelse return null;
        return .{ .surface = surface, .row = p.row, .col = p.col };
    }

    /// Place float `grid_id` from its anchor, in the cells of the surface that
    /// places `anchor_grid`, clamped to that surface the way Neovim clamps to
    /// the main grid (window.c win_float_pos). Null when a step overflows.
    pub fn resolveAnchoredFloat(self: *const Grid, grid_id: i64, anchor_grid: i64, a: FloatAnchor) ?struct { row: u32, col: u32 } {
        // The anchor's position in the surface that places it; an external
        // root is that surface's origin.
        var base_row: i64 = 0;
        var base_col: i64 = 0;
        if (anchor_grid != 1) {
            if (self.win_pos.get(anchor_grid)) |p| {
                base_row = p.row;
                base_col = p.col;
            }
        }

        // Cells of the anchor and of the float, in cells of grid 1.
        const main_m = self.getGridMetricsPx(1);
        const anchor_m = self.getGridMetricsPx(anchor_grid);
        const float_m = self.getGridMetricsPx(grid_id);
        const scale = struct {
            fn cells(n: i64, from_px: u32, to_px: u32, round_up: bool) ?i64 {
                const v = @as(f64, @floatFromInt(n)) * @as(f64, @floatFromInt(from_px)) / @as(f64, @floatFromInt(to_px));
                const r = if (round_up) @ceil(v) else v;
                if (!std.math.isFinite(r) or @abs(r) > @as(f64, @floatFromInt(std.math.maxInt(i32)))) return null;
                return @intFromFloat(r);
            }
        };
        // A float below its anchor starts on the main row holding the anchor's
        // px edge, one above it ends there, so neither covers the anchor row.
        var row = std.math.add(i64, base_row, scale.cells(a.row, anchor_m.cell_h_px, main_m.cell_h_px, !a.south) orelse return null) catch return null;
        // The popupmenu's pad is one of its own cells, not the anchor's: its
        // text lands on the anchor's column, the pad one main cell before.
        const pad: i64 = @intFromBool(a.pum_pad);
        var col = std.math.add(i64, base_col, scale.cells(a.col + pad, anchor_m.cell_w_px, main_m.cell_w_px, false) orelse return null) catch return null;
        col -= pad;

        if (self.sub_grids.get(grid_id)) |sg| {
            const rows_main = scale.cells(sg.rows, float_m.cell_h_px, main_m.cell_h_px, true) orelse return null;
            const cols_main = scale.cells(sg.cols, float_m.cell_w_px, main_m.cell_w_px, false) orelse return null;
            if (a.south) row -= rows_main;
            if (a.east) col -= cols_main;
            const surface = self.surfaceForGrid(anchor_grid);
            if (surface != null and surface.? != 1) {
                if (self.sub_grids.get(surface.?)) |root| {
                    row = @min(row, @as(i64, root.rows) - rows_main);
                    col = @min(col, @as(i64, root.cols) - cols_main);
                }
            } else {
                row = @min(row, @as(i64, self.rows) - rows_main);
                col = @min(col, @as(i64, self.cols) - cols_main);
            }
        }
        return .{ .row = std.math.lossyCast(u32, @max(row, 0)), .col = std.math.lossyCast(u32, @max(col, 0)) };
    }

    /// Keep the anchor a float on an external window was placed from
    /// (resolveAnchoredFloat), after setWinFloatPos stored its position.
    pub fn setWinFloatAnchor(self: *Grid, grid_id: i64, anchor: FloatAnchor) void {
        if (self.win_pos.getPtr(grid_id)) |p| p.anchor = anchor;
    }

    /// Resolve again every anchored float an external root places, after
    /// that root resized: Neovim does not resend their positions for it.
    fn reresolveAnchoredFloats(self: *Grid, surface_grid: i64) void {
        var it = self.win_pos.iterator();
        while (it.next()) |e| {
            const p = e.value_ptr;
            const a = p.anchor orelse continue;
            if (self.surfaceForGrid(p.anchor_grid) != surface_grid) continue;
            const at = self.resolveAnchoredFloat(e.key_ptr.*, p.anchor_grid, a) orelse continue;
            p.row = at.row;
            p.col = at.col;
        }
    }

    /// Rows a placed grid covers: its buffer's, or one for a grid with none.
    fn layerRows(self: *const Grid, grid_id: i64) u32 {
        return if (self.sub_grids.getPtr(grid_id)) |sg| sg.rows else 1;
    }

    /// Dirty the band a layer at `p`, `h` rows tall, covers on the surface
    /// that composites it: grid 1's rows, or the external root's own rows. An anchor chain that
    /// does not resolve dirties nothing: the layer is on no surface, and
    /// dirtying grid 1 for it rebuilt a surface that never held it.
    fn dirtyLayerBand(self: *Grid, p: GridPos, h: u32) void {
        if (self.surfaceForGrid(p.anchor_grid) == 1) {
            self.markDirtyRect(p.row, p.row +| h);
            return;
        }
        var r: u32 = 0;
        while (r < h) : (r += 1) self.dirtyCompositedRow(p, r);
    }

    /// Dirty the owning root's old pixel coverage, not an intermediate float
    /// or an unrelated main-surface row. Grid-local contents remain separate.
    fn dirtyCompositedRow(self: *Grid, p: GridPos, row: u32) void {
        const placed = self.surfacePlacement(p) orelse return;
        if (placed.surface != 1) {
            // The root's damage is in its own rows (surfacePlacement).
            if (self.sub_grids.getPtr(placed.surface)) |asg| {
                const local: i64 = placed.row + @as(i64, row);
                if (local >= 0 and local <= std.math.maxInt(u32)) asg.markDirtyRow(@intCast(local));
            }
            return;
        }
        // Saturating: markDirtyRow clamps against self.rows, so a saturated
        // value is simply ignored instead of overflow-panicking or wrapping
        // into an in-range row.
        //
        // A main-surface window grid is its own layer, so grid 1 holds none of
        // its cells. The root row is dirtied anyway because a layer that
        // shrinks, clears or closes leaves its old pixels in the frontend's
        // back buffer, and grid 1 is what repaints underneath.
        self.markDirtyRow(p.row +| row);
    }

    /// Force-mark a cell's row dirty (for overflow-only changes where putCellGrid
    /// would no-op because cp+hl are unchanged).
    /// Also advances cursor_rev when the cursor is on this cell.
    /// A layer repaints its own band on both frontends and its root holds
    /// none of its cells, so a cell change dirties nothing under it; shrink,
    /// clear and close dirty the band themselves.
    pub fn markDirtyCellGrid(self: *Grid, grid_id: i64, row: u32, col: u32) void {
        const buf = self.bufFor(grid_id) orelse return;
        if (self.gridShown(grid_id)) self.glyph_working_set_rev +%= 1;
        buf.markDirtyRow(row);
        if (self.cursor_grid == grid_id and self.cursor_row == row and self.cursor_col == col) {
            self.cursor_rev +%= 1;
        }
    }

    pub fn putCellGrid(self: *Grid, grid_id: i64, row: u32, col: u32, cp: u32, hl: u32) void {
        const buf = self.bufFor(grid_id) orelse return;
        self.putCellBuf(buf, grid_id, row, col, cp, hl);
    }

    fn putCellBuf(self: *Grid, buf: *GridBuf, grid_id: i64, row: u32, col: u32, cp: u32, hl: u32) void {
        if (!buf.putCell(row, col, cp, hl)) return;
        if (self.gridShown(grid_id)) self.glyph_working_set_rev +%= 1;
        if (self.cursor_grid == grid_id and self.cursor_row == row and
            col >= self.cursor_col and col - self.cursor_col <= cursor_glyph_reach_cols)
        {
            self.cursor_rev +%= 1;
        }
    }

    /// putCellGrid for a caller that resolved `buf` (bufFor) and `shown`
    /// (gridShown) once for a run of cells of `grid_id`, so a
    /// grid_line tuple pays the grid lookups once instead of per cell.
    /// Precondition: the grid holds no overflow cluster the write could
    /// replace; such cells go through putCellGridCluster.
    pub fn putCellResolved(self: *Grid, buf: *GridBuf, grid_id: i64, shown: bool, row: u32, col: u32, cp: u32, hl: u32) void {
        if (!buf.putCell(row, col, cp, hl)) return;
        if (shown) self.glyph_working_set_rev +%= 1;
        if (self.cursor_grid == grid_id and self.cursor_row == row and
            col >= self.cursor_col and col - self.cursor_col <= cursor_glyph_reach_cols)
        {
            self.cursor_rev +%= 1;
        }
    }

    /// Cells after the cursor's own whose text its drawing depends on: the
    /// continuation that makes its character double-width, then the cell
    /// after the character, whose being blank lets an icon be drawn over it
    /// (glyph_fit.fitFor). A change to any of them redraws the cursor.
    const cursor_glyph_reach_cols: u32 = 2;

    /// Atomically update a cell and its trailing cluster codepoints.
    /// Scratch/map growth happens before the base cell changes, so OOM cannot
    /// pair a new base scalar with stale/missing variation selectors, combining
    /// marks, or ZWJ components. At the bounded overflow limit, a new cluster
    /// degrades visibly to U+FFFD without aborting the surrounding redraw batch.
    /// An unknown grid or a cell outside it is ignored; never clamps.
    pub fn putCellGridCluster(
        self: *Grid,
        grid_id: i64,
        row: u32,
        col: u32,
        cp: u32,
        hl: u32,
        extras: []const u32,
    ) !void {
        const buf = self.bufFor(grid_id) orelse return;
        if (row >= buf.rows or col >= buf.cols) return;

        const key = OverflowKey{ .grid_id = grid_id, .row = row, .col = col };
        var overflow_changed = false;
        if (extras.len != 0) {
            const old = self.cell_overflow.getPtr(key);
            const is_new = old == null;
            if (!cellOverflowInsertFits(self.cell_overflow.count(), is_new)) {
                self.putCellBuf(buf, grid_id, row, col, 0xFFFD, hl);
                return;
            }
            // Reject at the storage boundary too: callers other than redraw
            // decoding must never be able to reintroduce silent truncation.
            const value = try OverflowExtras.fromSlice(extras);
            overflow_changed = if (old) |old_value|
                !std.mem.eql(u32, old_value.slice(), value.slice())
            else
                true;
            // scrollOverflow must stay allocation-free after cells move. Grow
            // its bounded sparse scratch before publishing a new map entry.
            try self.ensureOverflowScratchCapacity(self.cell_overflow.count() + @intFromBool(is_new));
            // Every fallible step precedes the first publish, so OOM leaves
            // neither a map entry nor an empty per-grid index behind.
            if (is_new) {
                try self.cell_overflow.ensureUnusedCapacity(self.alloc, 1);
                try self.ensureOverflowGridIndexCapacity(key);
            }
            self.cell_overflow.putAssumeCapacity(key, value);
            if (is_new) self.addOverflowIndexAssumeCapacity(key);
        } else if (self.overflowCountForGrid(grid_id) != 0) {
            // Single-scalar cells dominate grid_line. Preserve the empty-map
            // fast path: no hash at all, and only one lookup when non-empty.
            overflow_changed = self.removeOverflowKey(key);
        }

        self.putCellBuf(buf, grid_id, row, col, cp, hl);
        if (overflow_changed) self.markDirtyCellGrid(grid_id, row, col);
    }

    pub fn scrollGrid(
        self: *Grid,
        grid_id: i64,
        top_in: u32,
        bot_in: u32,
        left_in: u32,
        right_in: u32,
        rows_in: i32,
        cols: i32,
    ) void {
        const target = self.bufForConst(grid_id) orelse return;
        const target_rows = target.rows;
        const target_cols = target.cols;
        if (target_rows == 0 or target_cols == 0 or rows_in == 0) return;

        // Establish one normalized region/delta used by cells, overflow
        // clusters, dirty tracking, and pending-scroll provenance. Previously
        // each layer clamped independently, so a full clear could leave stale
        // overflow entries or record impossible fast-path coordinates.
        const top = @min(top_in, target_rows);
        const bot = @min(bot_in, target_rows);
        const left = @min(left_in, target_cols);
        const right = @min(right_in, target_cols);
        if (top >= bot or left >= right) return;

        const height_i32: i32 = @intCast(bot - top);
        var rows = rows_in;
        if (rows > height_i32) rows = height_i32;
        if (rows < -height_i32) rows = -height_i32;

        if (self.gridShown(grid_id) and scrollChangesCells(target_rows, target_cols, top, bot, left, right, rows)) {
            self.glyph_working_set_rev +%= 1;
        }

        // Advance cursor_rev if the region moves a cell the cursor draws
        // from: its own, or one within cursor_glyph_reach_cols after it.
        if (self.cursor_grid == grid_id and
            self.cursor_row >= top and self.cursor_row < bot and
            self.cursor_col +| cursor_glyph_reach_cols >= left and self.cursor_col < right)
        {
            self.cursor_rev +%= 1;
        }

        // Grid 1 has no row-shift fast path: the whole region is regenerated.
        const buf = self.bufFor(grid_id).?;
        const old_surface_vertex_count = buf.surface_vertex_count;
        buf.scroll(top, bot, left, right, rows, cols, if (grid_id == 1) .whole_region else .vacated_band);
        self.scrollOverflow(grid_id, top, bot, left, right, rows);
        if (grid_id == 1) {
            self.recordScrolledGrid(grid_id, rows);
            return;
        }
        if (self.sub_grids.getPtr(grid_id)) |sg| {
            self.subgrid_surface_vertex_count -|=
                old_surface_vertex_count -| sg.surface_vertex_count;
            // A second scroll of the SAME region in one batch accumulates: the
            // frontend shifts once by the total. Only a different region
            // blocks, since one shift cannot describe two. Composition used to
            // make blocking free; now it regenerates the whole grid.
            var accumulated = false;
            if (sg.last_scroll_op) |*prev| {
                if (prev.top == top and prev.bot == bot and
                    prev.left == left and prev.right == right and cols == 0)
                {
                    if (std.math.add(i32, prev.rows, rows)) |sum| {
                        prev.rows = sum;
                        accumulated = true;
                    } else |_| {
                        sg.scroll_fast_path_blocked = true;
                        accumulated = true;
                    }
                } else {
                    sg.scroll_fast_path_blocked = true;
                }
            }
            if (!accumulated) {
                sg.last_scroll_op = .{
                    .top = top,
                    .bot = bot,
                    .left = left,
                    .right = right,
                    .rows = rows,
                    .cols = cols,
                };
            }
            // A window grid is its own layer on either surface: its root's
            // cells under it are untouched, so nothing on the root is dirtied
            // or scheduled for a shift here.

            // A float anchored to an EXTERNAL grid lives in that grid's own
            // rows, and sg.scroll just moved this grid's dirty marks with the
            // content — unsetting every band row whose source was clean. The
            // band must be re-marked AFTER the shift, or the frontend drags
            // the float's pixels along and nothing repaints them. Neovim
            // usually re-announces the float after the grid_scroll, but not on
            // the first shift of a gesture, so the core cannot depend on it.
            // Bitset sets only; the scan is over composited windows, of which
            // the ones anchored here are the floats this grid carries.
            if (self.external_grids.contains(grid_id)) {
                var float_it = self.win_pos.iterator();
                while (float_it.next()) |fe| {
                    const fp = fe.value_ptr.*;
                    if (fp.anchor_grid != grid_id) continue;
                    const fsg = self.sub_grids.get(fe.key_ptr.*) orelse continue;
                    self.dirtyLayerBand(fp, fsg.rows);
                }
            }

            self.recordScrolledGrid(grid_id, rows);
        }
    }

    /// Record that a grid received a scroll event (for frontend pixel offset clearing).
    /// Avoids duplicates within the same flush batch: several scrolls of the
    /// same grid produce one notification, so the rows they moved are summed
    /// into it. A frontend holding a sub-cell scroll offset has to give back
    /// exactly the distance the content travelled, which the notification alone
    /// could not tell it.
    fn recordScrolledGrid(self: *Grid, grid_id: i64, rows_delta: i32) void {
        if (self.bufFor(grid_id)) |buf| {
            buf.scroll_notify_pending = true;
            buf.scroll_notify_rows +|= rows_delta;
            // Grid 1 has no row-shift path.
            if (grid_id != 1) buf.row_scroll_notify_pending = true;
        }

        // Check if already recorded
        for (self.scrolled_grid_ids[0..self.scrolled_grid_count]) |id| {
            if (id == grid_id) return;
        }
        // Add if space available. Once full, the flush path scans authoritative
        // per-grid notification bits and ignores this partial prefix, avoiding both
        // dropped and duplicate notifications.
        if (self.scrolled_grid_count < self.scrolled_grid_ids.len) {
            self.scrolled_grid_ids[self.scrolled_grid_count] = grid_id;
            self.scrolled_grid_count += 1;
        } else {
            self.scrolled_grid_overflow = true;
        }
    }

    /// Signed rows accumulated for a grid's pending scroll notification.
    /// Zero for a grid with nothing pending, which is also what a caller that
    /// asks about an unknown grid gets.
    pub fn scrolledGridNotifyRows(self: *const Grid, grid_id: i64) i32 {
        const buf = self.bufForConst(grid_id) orelse return 0;
        return buf.scroll_notify_rows;
    }

    /// Whether this redraw batch carried a scroll on any grid.
    pub fn batchScrolled(self: *const Grid) bool {
        return self.main_buf.scroll_notify_pending or
            self.scrolled_grid_count != 0 or
            self.scrolled_grid_overflow;
    }

    /// Record Neovim's answer for window `win_id` and apply it to the float
    /// that shows it.
    pub fn setFloatFollows(self: *Grid, win_id: i64, follows: bool) void {
        self.float_follows.put(self.alloc, win_id, follows) catch return;
        var it = self.grid_win_ids.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.* != win_id) continue;
            if (!self.win_layer.contains(e.key_ptr.*)) continue;
            if (self.win_pos.getPtr(e.key_ptr.*)) |pos| pos.follows_scroll = follows;
        }
    }

    /// Queue `win_id` for a follows-scroll query unless it is answered or
    /// already queued. OOM leaves it unasked, which reads as not following.
    fn wantFloatConfig(self: *Grid, win_id: i64) void {
        if (win_id <= 0 or self.float_follows.contains(win_id)) return;
        for (self.float_config_wanted.items) |w| if (w == win_id) return;
        self.float_config_wanted.append(self.alloc, win_id) catch {};
    }

    /// Queue `win_id` for a font-variable read. OOM leaves it unasked; the
    /// next trigger asks again.
    pub fn wantFontQuery(self: *Grid, win_id: i64) void {
        if (win_id <= 0) return;
        for (self.font_query_wanted.items) |w| if (w == win_id) return;
        self.font_query_wanted.append(self.alloc, win_id) catch {};
    }

    /// Record a split's frame from win_pos; a changed frame re-reads its font.
    pub fn noteWinFrame(self: *Grid, grid_id: i64, win_id: i64, rows: u32, cols: u32) void {
        const prev = self.win_frames.get(grid_id);
        if (prev != null and prev.?.rows == rows and prev.?.cols == cols) return;
        self.win_frames.put(self.alloc, grid_id, .{ .rows = rows, .cols = cols }) catch return;
        self.wantFontQuery(win_id);
    }

    pub fn setWinFloatEast(self: *Grid, grid_id: i64, east: bool) void {
        if (self.win_pos.getPtr(grid_id)) |p| p.anchor_east = east;
    }

    /// Clear scrolled grid tracking (called after flush notification).
    pub fn clearScrolledGrids(self: *Grid) void {
        self.scrolled_grid_count = 0;
        self.scrolled_grid_overflow = false;
        self.main_buf.scroll_notify_pending = false;
        self.main_buf.scroll_notify_rows = 0;
        var sg_it = self.sub_grids.valueIterator();
        while (sg_it.next()) |sg| {
            sg.scroll_notify_pending = false;
            sg.scroll_notify_rows = 0;
            sg.row_scroll_notify_pending = false;
        }
    }

    /// Consume one successfully-invoked on_grid_scroll notification. Compact
    /// the fixed prefix so a mid-dispatch abort retries only IDs whose callback
    /// was not reached. In overflow mode the authoritative per-grid bits remain
    /// the source of truth; compacting still keeps diagnostics consistent.
    pub fn consumeScrolledGridNotification(self: *Grid, grid_id: i64) void {
        if (self.bufFor(grid_id)) |buf| {
            buf.scroll_notify_pending = false;
            buf.scroll_notify_rows = 0;
        }

        var index: usize = 0;
        while (index < self.scrolled_grid_count) : (index += 1) {
            if (self.scrolled_grid_ids[index] != grid_id) continue;
            var shift = index;
            while (shift + 1 < self.scrolled_grid_count) : (shift += 1) {
                self.scrolled_grid_ids[shift] = self.scrolled_grid_ids[shift + 1];
            }
            self.scrolled_grid_count -= 1;
            return;
        }
    }

    pub fn noteGridLine(self: *Grid, grid_id: i64) void {
        if (grid_id == 1) return;

        if (self.win_layer.getPtr(grid_id)) |layer| {
            self.layer_order_counter +%= 1;
            layer.order = self.layer_order_counter;
            self.glyph_working_set_rev +%= 1;
            // A tie-break order that changes the paint order changes the
            // published layout, and the frontend repaints what that exposes.
        }
    }

    /// Record a destroyed grid for the next flush's on_grid_destroy. The
    /// caller reserved the slot: there is no other path that tells the
    /// frontend to release the grid's rows.
    fn recordDestroyedGrid(self: *Grid, grid_id: i64) void {
        for (self.destroyed_pending.items) |id| {
            if (id == grid_id) return;
        }
        self.destroyed_pending.appendAssumeCapacity(grid_id);
    }

    pub fn destroyGrid(self: *Grid, grid_id: i64) !void {
        if (grid_id == 1) {
            // Neovim's UI protocol never destroys the main grid (grid_id=1);
            // only a malformed/malicious server would send this. Calling
            // deinit() here would free all grid state without resetting it
            // to a safe empty value, so any later redraw event (or the
            // Core.stop() shutdown path, which also calls grid.deinit()
            // unconditionally) would operate on freed hashmap/array
            // metadata. Reject instead of destroying.
            return;
        }
        // Before anything is removed, so a failure keeps the grid whole.
        try self.destroyed_pending.ensureUnusedCapacity(self.alloc, 1);
        self.noteLayerCoverageLeaving(grid_id);
        const was_external = self.external_grids.contains(grid_id);
        const was_visible = self.win_pos.contains(grid_id) or was_external;

        // Neovim never reuses a window handle.
        if (self.grid_win_ids.get(grid_id)) |win_id| _ = self.float_follows.remove(win_id);

        if (self.sub_grids.fetchRemove(grid_id)) |kv| {
            var buf = kv.value;
            std.debug.assert(self.total_grid_cells >= buf.cells.len);
            self.total_grid_cells -= buf.cells.len;
            self.subgrid_surface_vertex_count -|= buf.surface_vertex_count;
            buf.deinit(self.alloc);
        }
        self.recordDestroyedGrid(grid_id);
        // A scroll earlier in this batch must not reach the frontend as an
        // on_grid_scroll for a grid that no longer exists.
        self.consumeScrolledGridNotification(grid_id);
        self.clearOverflowForGrid(grid_id);
        // Neovim sends no win_float_pos for a float anchored to a closed
        // float (window.c win_close skips win_comp_pos for it) and keeps it
        // where it was. GridPos is already in the surface's cells, so naming
        // the surface keeps the float in place; it follows no parent scroll.
        if (self.surfaceForGrid(grid_id)) |surface| {
            var it = self.win_pos.valueIterator();
            while (it.next()) |p| {
                if (p.anchor_grid != grid_id) continue;
                p.anchor_grid = surface;
                p.follows_scroll = false;
            }
        }
        _ = self.win_pos.remove(grid_id);
        _ = self.grid_win_ids.remove(grid_id);
        _ = self.win_layer.remove(grid_id);
        // Clean up per-grid metadata that was previously leaked on destroy.
        _ = self.grid_metrics.remove(grid_id);
        if (self.grid_fonts.fetchRemove(grid_id)) |kv| {
            self.font_releases_pending.append(self.alloc, kv.value.font_id) catch {};
        }
        _ = self.win_frames.remove(grid_id);
        _ = self.split_request_held.remove(grid_id);
        _ = self.viewport.remove(grid_id);
        _ = self.viewport_margins.remove(grid_id);
        self.invalidateSubgridVertexSurface(grid_id);
        _ = self.external_grids.remove(grid_id);
        _ = self.pending_ext_window_grids.remove(grid_id);
        _ = self.ext_windows_grids.remove(grid_id);

        // The pixels the layer covered are the frontend's to repaint, from the
        // layout it publishes. The last layer going away also flips every root
        // row's `skip_default_bg`; the flush regenerates those
        // (regenerateRootsWhoseDefaultBgRuleFlipped).

        if (self.cursor_grid == grid_id) {
            self.cursor_valid = false;
            self.cursor_rev +%= 1;
        }
        if (was_visible) self.glyph_working_set_rev +%= 1;
    }

    pub fn setWinPos(self: *Grid, grid_id: i64, win_id: i64, row: u32, col: u32) !void {
        // Positions are only meaningful for sub-grids (windows)
        if (grid_id == 1) return;
        if (!gridCoordFitsFrontend(row) or !gridCoordFitsFrontend(col)) return;

        const is_external = self.external_grids.contains(grid_id);
        const grid_win_is_new = !self.grid_win_ids.contains(grid_id);
        const win_pos_is_new = !is_external and !self.win_pos.contains(grid_id);
        if (!windowPlacementInsertFits(self.grid_win_ids.count(), grid_win_is_new) or
            !windowPlacementInsertFits(self.win_pos.count(), win_pos_is_new))
        {
            return error.TooManyWindowPlacements;
        }

        // Reserve every fallible insertion before changing composition. An
        // allocation failure must not remove a float layer or dirty its old
        // coverage while leaving the replacement position unrecorded.
        if (grid_win_is_new) try self.grid_win_ids.ensureUnusedCapacity(self.alloc, 1);
        if (win_pos_is_new) try self.win_pos.ensureUnusedCapacity(self.alloc, 1);

        // win_pos is only ever sent for non-floating positioning (floats use
        // win_float_pos). If this grid_id is currently tracked as a float
        // (present in win_layer), this event means Neovim just converted it
        // into a normal split (e.g. `:wincmd J` on a floating picker) with no
        // intervening win_close/grid_destroy. Remove the stale float-layer
        // entry so composition z-ordering (flush.zig), external-window
        // promotion (rpc_session.zig), and composited_win_closed detection
        // (redraw_handler.zig) stop treating this grid as a float.
        const was_float = self.win_layer.contains(grid_id);
        const old_pos_before = self.win_pos.get(grid_id);
        const new_pos = GridPos{ .row = row, .col = col };

        // Store grid_id -> winid mapping
        if (grid_win_is_new) {
            self.grid_win_ids.putAssumeCapacityNoClobber(grid_id, win_id);
        } else if (self.grid_win_ids.getPtr(grid_id)) |win_id_ptr| {
            win_id_ptr.* = win_id;
        }

        _ = self.win_layer.remove(grid_id);

        // If this grid is external (ext_windows split), keep it external.
        // win_pos events still arrive for external grids but should not
        // pull them back into the composited layout.
        if (is_external) return;

        const old_pos_opt = old_pos_before;
        if (old_pos_opt) |old_pos| {
            // If no actual change, do nothing (avoid increasing dirty state)
            if (old_pos.row == row and old_pos.col == col and !was_float) return;
        }

        // The pixels the move exposes and covers are the frontend's to
        // repaint, from the layout it publishes.
        self.noteLayerCoverageLeaving(grid_id);
        if (win_pos_is_new) {
            self.win_pos.putAssumeCapacityNoClobber(grid_id, new_pos);
        } else if (self.win_pos.getPtr(grid_id)) |pos_ptr| {
            pos_ptr.* = new_pos;
        }
        self.noteLayerCoverageArrived(grid_id);
        self.glyph_working_set_rev +%= 1;

        // Only advance cursor_rev if cursor is on this grid
        if (self.cursor_grid == grid_id and self.cursor_valid) {
            self.cursor_rev +%= 1;
        }

        // NOTE: Do not call markAllDirty here
    }

    /// Transactionally move an external grid back into the main composite.
    /// Ordinary win_pos events intentionally keep external grids external;
    /// ext_windows promotion is the explicit exception.
    pub fn promoteExternalToWinPos(self: *Grid, grid_id: i64, win_id: i64, row: u32, col: u32) !void {
        if (!gridCoordFitsFrontend(row) or !gridCoordFitsFrontend(col)) return;
        if (!self.external_grids.contains(grid_id)) {
            return self.setWinPos(grid_id, win_id, row, col);
        }

        // setWinPos becomes infallible once both possible insertions have
        // capacity. Reserve before removing external visibility so OOM leaves
        // the old surface and all placement metadata untouched.
        if (!self.grid_win_ids.contains(grid_id)) {
            if (!windowPlacementInsertFits(self.grid_win_ids.count(), true)) {
                return error.TooManyWindowPlacements;
            }
            try self.grid_win_ids.ensureUnusedCapacity(self.alloc, 1);
        }
        if (!self.win_pos.contains(grid_id)) {
            if (!windowPlacementInsertFits(self.win_pos.count(), true)) {
                return error.TooManyWindowPlacements;
            }
            try self.win_pos.ensureUnusedCapacity(self.alloc, 1);
        }

        // Floats it carries move from its own cells into main cells.
        self.rebaseFloatsOnSurface(grid_id, row, col);
        self.invalidateSubgridVertexSurface(grid_id);
        _ = self.external_grids.remove(grid_id);
        try self.setWinPos(grid_id, win_id, row, col);
        // The external close dropped every row the frontend held for it.
        if (self.sub_grids.getPtr(grid_id)) |sg| sg.markAllDirty();
    }

    /// Shift every float the surface rooted at `surface_grid` places by
    /// (`d_row`, `d_col`), for a root whose cells change meaning.
    fn rebaseFloatsOnSurface(self: *Grid, surface_grid: i64, d_row: i64, d_col: i64) void {
        var it = self.win_pos.iterator();
        while (it.next()) |e| {
            if (e.key_ptr.* == surface_grid or !self.win_layer.contains(e.key_ptr.*)) continue;
            if (self.surfaceForGrid(e.value_ptr.anchor_grid) != surface_grid) continue;
            const p = e.value_ptr;
            p.row = std.math.lossyCast(u32, std.math.clamp(@as(i64, p.row) + d_row, 0, std.math.maxInt(i32)));
            p.col = std.math.lossyCast(u32, std.math.clamp(@as(i64, p.col) + d_col, 0, std.math.maxInt(i32)));
        }
    }

    pub fn setWinFloatPos(
        self: *Grid,
        grid_id: i64,
        win_id: i64,
        row: u32,
        col: u32,
        zindex: i64,
        compindex: i64,
        anchor_grid: i64,
        mouse_enabled: bool,
    ) !void {
        if (grid_id == 1) return;
        if (!gridCoordFitsFrontend(row) or !gridCoordFitsFrontend(col)) return;
        // win_frames holds split frames only; a split shown again must see
        // its frame as new and re-read its font.
        _ = self.win_frames.remove(grid_id);

        const was_external = self.external_grids.contains(grid_id);
        const old_pos_before = self.win_pos.get(grid_id);
        const old_layer_before = self.win_layer.get(grid_id);
        const working_set_changed = was_external or old_pos_before == null or
            old_pos_before.?.row != row or old_pos_before.?.col != col or
            old_pos_before.?.anchor_grid != anchor_grid or old_layer_before == null or
            old_layer_before.?.zindex != zindex or old_layer_before.?.compindex != compindex;

        const follows_scroll = if (win_id > 0) self.float_follows.get(win_id) orelse false else false;
        if (win_id > 0) self.wantFloatConfig(win_id);
        const prospective_pos = GridPos{
            .row = row,
            .col = col,
            .anchor_grid = anchor_grid,
            .follows_scroll = follows_scroll,
            .mouse_enabled = mouse_enabled,
        };

        const grid_win_is_new = win_id > 0 and !self.grid_win_ids.contains(grid_id);
        const win_pos_is_new = old_pos_before == null;
        const win_layer_is_new = old_layer_before == null;

        if (!windowPlacementInsertFits(self.grid_win_ids.count(), grid_win_is_new) or
            !windowPlacementInsertFits(self.win_pos.count(), win_pos_is_new) or
            !windowPlacementInsertFits(self.win_layer.count(), win_layer_is_new))
        {
            return error.TooManyWindowPlacements;
        }

        // The three maps form one logical placement update. Grow all of them
        // before removing an external registration or dirtying either the old
        // or new coverage, so OOM leaves the previous placement intact.
        if (grid_win_is_new) try self.grid_win_ids.ensureUnusedCapacity(self.alloc, 1);
        if (win_pos_is_new) try self.win_pos.ensureUnusedCapacity(self.alloc, 1);
        if (win_layer_is_new) try self.win_layer.ensureUnusedCapacity(self.alloc, 1);

        // Store grid_id -> winid mapping (skip for grids without a real window, e.g. msg_set_pos)
        if (win_id > 0) {
            if (grid_win_is_new) {
                self.grid_win_ids.putAssumeCapacityNoClobber(grid_id, win_id);
            } else if (self.grid_win_ids.getPtr(grid_id)) |win_id_ptr| {
                win_id_ptr.* = win_id;
            }
        }

        // If this grid was external, remove it from external_grids.
        // This allows a grid to transition from external back to float.
        // Only that transition drops the ledger: a float repositioned on its
        // surface keeps its rows on the frontend, as a moved split does
        // (setWinPos), and a surface change resends every row anyway.
        if (was_external) self.invalidateSubgridVertexSurface(grid_id);
        _ = self.external_grids.remove(grid_id);

        // Sticky "buffer-tracking" flag: a float that is repositioned to a new
        // row after creation (e.g. to track a buffer line as the window scrolls)
        // may pixel-follow smooth scroll. A truly fixed float never changes row
        // and so must not pixel-shift. Only set on an actual reposition (old_pos
        // exists), never on the initial placement.
        // The old coverage and the new one are the frontend's to repaint, from
        // the layout it publishes.
        const new_pos = prospective_pos;
        if (working_set_changed) self.noteLayerCoverageLeaving(grid_id);
        if (win_pos_is_new) {
            self.win_pos.putAssumeCapacityNoClobber(grid_id, new_pos);
        } else if (self.win_pos.getPtr(grid_id)) |pos_ptr| {
            pos_ptr.* = new_pos;
        }

        // Preserve existing order if present.
        const new_layer = WinLayer{
            .zindex = zindex,
            .compindex = compindex,
            .order = if (old_layer_before) |old| old.order else 0,
        };
        if (win_layer_is_new) {
            self.win_layer.putAssumeCapacityNoClobber(grid_id, new_layer);
        } else if (self.win_layer.getPtr(grid_id)) |layer_ptr| {
            layer_ptr.* = new_layer;
        }
        if (working_set_changed) {
            self.noteLayerCoverageArrived(grid_id);
            self.glyph_working_set_rev +%= 1;
        }
        if (self.cursor_grid == grid_id and self.cursor_valid) {
            self.cursor_rev +%= 1;
        }
    }

    pub fn hideWin(self: *Grid, grid_id: i64) !void {
        // Placement is only meaningful for sub-grids, as every sibling mutator
        // states (setWinPos, setWinFloatPos, setWinExternalPos, destroyGrid).
        // This one lacked the guard, and a malformed `win_hide [1]` fell all
        // the way through to the cursor invalidation at the end, blanking the
        // main cursor until the next grid_cursor_goto.
        if (grid_id == 1) return;
        const was_visible = self.win_pos.contains(grid_id) or self.external_grids.contains(grid_id);
        // The rows this grid covered are the frontend's to repaint, from the
        // layout it publishes.
        self.noteLayerCoverageLeaving(grid_id);
        _ = self.win_pos.remove(grid_id);
        // The window id is unreachable once grid_win_ids drops it, so a later
        // win_close could no longer release the answer; a re-show asks again.
        if (self.grid_win_ids.get(grid_id)) |win_id| _ = self.float_follows.remove(win_id);
        _ = self.grid_win_ids.remove(grid_id);
        _ = self.win_layer.remove(grid_id);
        // A font answer for a hidden window has no grid to land on, and the
        // re-show's win_pos repeats the frame: forgetting it makes that
        // win_pos re-read the font.
        _ = self.win_frames.remove(grid_id);
        self.invalidateSubgridVertexSurface(grid_id);
        _ = self.external_grids.remove(grid_id);
        // The gate entry belongs to the hidden placement; a re-show that needs
        // the initial size gets a new entry from its win_resize.
        _ = self.pending_ext_window_grids.remove(grid_id);
        if (self.cursor_grid == grid_id) {
            self.cursor_valid = false;
            self.cursor_rev +%= 1;
        }
        if (was_visible) self.glyph_working_set_rev +%= 1;
    }

    /// Show the msgsep line for message grid `owner` on grid 1's row
    /// `row`, as Neovim's compositor does for a scrolled message grid
    /// (ui_compositor.c: a full-width line of `sep_char` in MsgSeparator,
    /// at the message grid's own z-order). Cells are rewritten only when
    /// they differ, so a repeated msg_set_pos dirties nothing.
    pub fn showMsgSeparator(self: *Grid, owner: i64, row: u32, cp: u32, hl: u32, zindex: i64, compindex: i64) !void {
        const id = MSG_SEP_GRID_ID;
        const cols = self.cols;
        const fits = if (self.sub_grids.getPtr(id)) |sg| sg.rows == 1 and sg.cols == cols else false;
        if (!fits) try self.resizeGrid(id, 1, cols);
        var c: u32 = 0;
        while (c < cols) : (c += 1) self.putCellGrid(id, 0, c, cp, hl);
        try self.setWinFloatPos(id, 0, row, 0, zindex, compindex, 1, false);
        self.msg_sep_owner = owner;
    }

    /// Hide the msgsep line, if shown. The one-row buffer is kept for reuse.
    pub fn hideMsgSeparator(self: *Grid) !void {
        if (self.msg_sep_owner == 0) return;
        self.msg_sep_owner = 0;
        try self.hideWin(MSG_SEP_GRID_ID);
    }

    /// Mark a grid as external (displayed in a separate top-level window).
    /// Returns true if this is a new external grid, false if it was already external.
    pub fn setWinExternalPos(self: *Grid, grid_id: i64, win: i64) !bool {
        if (grid_id == 1) return false; // Global grid cannot be external
        _ = self.win_frames.remove(grid_id); // split frames only, as in setWinFloatPos

        // Reserve every fallible map insertion before changing composition.
        // In particular, an external_grids OOM must not leave win_pos removed
        // while the grid is absent from the external registry.
        const grid_win_is_new = !self.grid_win_ids.contains(grid_id);
        if (!windowPlacementInsertFits(self.grid_win_ids.count(), grid_win_is_new) or
            !windowPlacementInsertFits(self.external_grids.count(), !self.external_grids.contains(grid_id)))
        {
            return error.TooManyWindowPlacements;
        }
        if (grid_win_is_new) try self.grid_win_ids.ensureUnusedCapacity(self.alloc, 1);

        // Check if already external
        if (self.external_grids.contains(grid_id)) {
            if (grid_win_is_new) {
                self.grid_win_ids.putAssumeCapacityNoClobber(grid_id, win);
            } else if (self.grid_win_ids.getPtr(grid_id)) |win_ptr| {
                win_ptr.* = win;
            }
            // Update the win handle (might be different window), preserve position
            if (self.external_grids.getPtr(grid_id)) |info| {
                info.win = win;
            }
            return false;
        }
        try self.external_grids.ensureUnusedCapacity(self.alloc, 1);

        if (grid_win_is_new) {
            self.grid_win_ids.putAssumeCapacityNoClobber(grid_id, win);
        } else if (self.grid_win_ids.getPtr(grid_id)) |win_ptr| {
            win_ptr.* = win;
        }

        // Save position before removal. The rows it covered are the
        // frontend's to repaint, from the layout it publishes.
        var start_row: i32 = -1;
        var start_col: i32 = -1;
        if (self.win_pos.get(grid_id)) |pos| {
            start_row = saturatingI32FromU32(pos.row);
            start_col = saturatingI32FromU32(pos.col);
        }

        // Remove from regular win_pos/win_layer (external grids are not composited)
        self.noteLayerCoverageLeaving(grid_id);
        _ = self.win_pos.remove(grid_id);
        _ = self.win_layer.remove(grid_id);

        // Mark as external with position info
        self.invalidateSubgridVertexSurface(grid_id);
        self.external_grids.putAssumeCapacityNoClobber(grid_id, .{
            .win = win,
            .start_row = start_row,
            .start_col = start_col,
        });
        self.glyph_working_set_rev +%= 1;
        // Floats it carries were placed in main cells; they are in its own now.
        self.rebaseFloatsOnSurface(grid_id, -@as(i64, @max(start_row, 0)), -@as(i64, @max(start_col, 0)));

        // A newly registered frontend surface has no reusable vertex state,
        // even when the GridBuf stayed clean across win_hide (tab switch).
        // Regenerate every row in this flush so the new top-level window is
        // never left blank waiting for an unrelated Neovim update.
        if (self.sub_grids.getPtr(grid_id)) |sg| sg.markAllDirty();

        // If cursor is on this grid, increment cursor_rev to trigger global grid cursor clear
        if (self.cursor_grid == grid_id) {
            self.cursor_rev +%= 1;
        }

        return true;
    }

    /// Register an ext_windows grid and publish the position carried by the
    /// same win_pos event without inserting a transient composited placement.
    pub fn setWinExternalPosAt(self: *Grid, grid_id: i64, win: i64, row: u32, col: u32) !bool {
        if (!gridCoordFitsFrontend(row) or !gridCoordFitsFrontend(col)) return false;
        const is_new = try self.setWinExternalPos(grid_id, win);
        self.updateExternalGridPos(grid_id, row, col);
        return is_new;
    }

    /// Register/update a Core-owned synthetic external surface (cmdline,
    /// popupmenu, or message UI). Position-only updates keep the same visible
    /// glyph working set; first publication advances the atlas-recovery input.
    pub fn putSyntheticExternal(self: *Grid, grid_id: i64, info: ExternalGridInfo) !void {
        const is_new = !self.external_grids.contains(grid_id);
        if (!windowPlacementInsertFits(self.external_grids.count(), is_new)) {
            return error.TooManyWindowPlacements;
        }
        if (is_new) self.invalidateSubgridVertexSurface(grid_id);
        try self.external_grids.put(self.alloc, grid_id, info);
        if (is_new) {
            self.glyph_working_set_rev +%= 1;
        }
    }

    /// Hide a Core-owned synthetic external surface. Returns whether it was
    /// visible, and advances the atlas-recovery input only on a real removal.
    /// True when the grid was external and is no longer. Cannot fail: no
    /// allocation or callback is involved.
    pub fn removeSyntheticExternal(self: *Grid, grid_id: i64) bool {
        if (!self.external_grids.contains(grid_id)) return false;
        self.invalidateSubgridVertexSurface(grid_id);
        if (self.external_grids.fetchRemove(grid_id) == null) return false;
        self.glyph_working_set_rev +%= 1;
        return true;
    }

    /// Update position for a grid that is already external.
    /// Called when win_pos arrives after the grid was registered by win_split.
    pub fn updateExternalGridPos(self: *Grid, grid_id: i64, row: u32, col: u32) void {
        if (!gridCoordFitsFrontend(row) or !gridCoordFitsFrontend(col)) return;
        if (self.external_grids.getPtr(grid_id)) |info| {
            info.start_row = saturatingI32FromU32(row);
            info.start_col = saturatingI32FromU32(col);
        }
    }

    pub fn isExternalGrid(self: *const Grid, grid_id: i64) bool {
        return self.external_grids.contains(grid_id);
    }

    /// Whether `grid_id` is the root of a surface: grid 1 (the main window)
    /// or an external grid. Every other grid is a layer of some root. The
    /// one definition the layout, anchor and placement code share.
    pub fn isSurfaceRoot(self: *const Grid, grid_id: i64) bool {
        return grid_id == 1 or self.external_grids.contains(grid_id);
    }

    /// Ignores an unknown grid or a cell outside it, leaving the previous
    /// cursor in place; never clamps.
    pub fn setCursor(self: *Grid, grid_id: i64, row: u32, col: u32) void {
        const buf = self.bufForConst(grid_id) orelse return;
        if (row >= buf.rows or col >= buf.cols) return;

        const changed =
            (!self.cursor_valid) or
            (self.cursor_grid != grid_id) or
            (self.cursor_row != row) or
            (self.cursor_col != col);

        self.cursor_grid = grid_id;
        self.cursor_row = row;
        self.cursor_col = col;
        self.cursor_valid = true;

        if (changed) self.cursor_rev +%= 1;
    }

    /// Set viewport info from win_viewport event.
    pub fn setViewport(
        self: *Grid,
        grid_id: i64,
        win: i64,
        topline: i64,
        botline: i64,
        curline: i64,
        curcol: i64,
        line_count: i64,
        scroll_delta: i64,
    ) !void {
        // Neovim emits viewport metadata for a live grid. Ignore malformed
        // unknown IDs instead of creating an independently unbounded map that
        // bypasses the subgrid count and metadata budgets.
        const buf = self.bufForConst(grid_id) orelse return;
        // A movement larger than the window is a jump (gg, G, a tag jump), not
        // a scroll: Neovim documents scroll_delta as approximate past a screen,
        // nothing scrolled off the edge to retain, and a sub-cell offset cannot
        // smooth it anyway. Such a jump also invalidates any remainder still
        // waiting, so the running total restarts from it rather than carrying
        // a stale one that would later be reported as movement.
        const window_rows: i64 = buf.rows;
        const is_jump = window_rows > 0 and (scroll_delta > window_rows or scroll_delta < -window_rows);
        const previous = self.viewport.get(grid_id);
        const carried: i64 = if (is_jump)
            0
        else if (previous) |vp| vp.uncovered_scroll_rows else 0;
        const carried_covered = !is_jump and if (previous) |vp| vp.scroll_covered else false;
        try self.viewport.put(self.alloc, grid_id, .{
            .win = win,
            .topline = topline,
            .botline = botline,
            .curline = curline,
            .curcol = curcol,
            .line_count = line_count,
            .scroll_delta = scroll_delta,
            .uncovered_scroll_rows = if (is_jump) 0 else carried +| scroll_delta,
            .scroll_covered = carried_covered,
            .view_moved = scroll_delta != 0 or (if (previous) |vp| vp.view_moved else false),
        });
    }

    /// Whether the view of `grid_id` moved in the batch being flushed.
    pub fn viewMoved(self: *const Grid, grid_id: i64) bool {
        return if (self.viewport.get(grid_id)) |vp| vp.view_moved else false;
    }

    /// A grid_scroll describes this batch's movement, so it is the authority
    /// for it and nothing is left over.
    ///
    /// Deliberately not `-= rows`: win_viewport's scroll_delta is documented as
    /// approximate once the movement passes a screen, and measured at 21 for a
    /// 24-row scroll of a 24-row window. Subtracting one from the other then
    /// leaves a phantom remainder that would be reported as movement of its
    /// own. Only a batch where grid_scroll said nothing at all — Neovim
    /// repainting a 'smoothscroll' window instead of shifting rows — leaves the
    /// viewport report as the sole description.
    pub fn creditScrollCoverage(self: *Grid, grid_id: i64, rows: i64) void {
        _ = rows;
        if (self.viewport.getPtr(grid_id)) |vp| {
            vp.scroll_covered = true;
        }
    }

    /// Take the leftover uncovered movement for a grid, clearing it.
    pub fn takeUncoveredScrollRows(self: *Grid, grid_id: i64) i64 {
        if (self.viewport.getPtr(grid_id)) |vp| {
            const rows = vp.uncovered_scroll_rows;
            vp.uncovered_scroll_rows = 0;
            return rows;
        }
        return 0;
    }

    /// Set viewport margins from win_viewport_margins event.
    pub fn setViewportMargins(
        self: *Grid,
        grid_id: i64,
        top: u32,
        bottom: u32,
        left: u32,
        right: u32,
    ) !void {
        // Kept even for a grid that does not exist yet. Neovim announces a new
        // window's margins BEFORE the grid_resize that creates it — measured,
        // 2.6 ms before — and only resends them when they change, so dropping
        // them here left that window's winbar row inside the scrollable area
        // for the rest of the session. Bounded by the same budget as the
        // sub-grid metadata it accompanies.
        if (self.bufForConst(grid_id) == null) {
            const inserts_new = !self.viewport_margins.contains(grid_id);
            if (!subgridInsertFits(self.viewport_margins.count(), inserts_new)) return;
            try self.viewport_margins.put(self.alloc, grid_id, .{
                .top = top,
                .bottom = bottom,
                .left = left,
                .right = right,
            });
            return;
        }
        // Stored as reported; getViewportMargins clamps against the grid's
        // current size. Clamping here instead would bake in whatever size the
        // grid happened to have when the margins arrived, and Neovim does not
        // resend them when the window is merely resized.
        const new_margins = ViewportMargins{
            .top = top,
            .bottom = bottom,
            .left = left,
            .right = right,
        };
        const old_margins = self.viewport_margins.get(grid_id) orelse ViewportMargins{};
        if (std.meta.eql(old_margins, new_margins)) return;

        // Publish the metadata before dirtying its consumers. If the map grows
        // and allocation fails, the previous margins and vertex state remain a
        // consistent pair and the redraw batch can be retried safely.
        try self.viewport_margins.put(self.alloc, grid_id, new_margins);

        if (grid_id == 1) {
            self.markAllDirty();
            return;
        }

        const sg = self.sub_grids.getPtr(grid_id) orelse return;
        // Standalone external grids consume this bitmap directly. It is also
        // harmless for composited grids, whose containing rows are dirtied
        // below so retained main/external-anchor row buffers are replaced.
        sg.markAllDirty();
        if (self.win_pos.get(grid_id)) |p| self.dirtyLayerBand(p, sg.rows);
    }

    /// Get viewport margins for a grid. Returns default (all zeros) if not set.
    pub fn getViewportMargins(self: *const Grid, grid_id: i64) ViewportMargins {
        const stored = self.viewport_margins.get(grid_id) orelse return .{};
        // Clamped on the way out, not on the way in: margins can be kept for a
        // grid whose size has not arrived yet, and clamping them against a size
        // of zero would erase them permanently.
        const buf = self.bufForConst(grid_id) orelse return .{};
        return .{
            .top = @min(stored.top, buf.rows),
            .bottom = @min(stored.bottom, buf.rows),
            .left = @min(stored.left, buf.cols),
            .right = @min(stored.right, buf.cols),
        };
    }

    /// Get viewport for a grid. Returns null if not set.
    /// If grid_id is -1, returns viewport for the cursor's current grid.
    pub fn getViewport(self: *const Grid, grid_id: i64) ?Viewport {
        const effective_id = if (grid_id == -1) self.cursor_grid else grid_id;
        return self.viewport.get(effective_id);
    }

    /// Record window `win`'s sideways view, or forget it (null: the window
    /// closed). Negative fields are stored as 0. A 'leftcol' that moved
    /// while the text area stayed, sideways scrolling on both sides, adds to
    /// the shift the next committed flush carries; `view.shift_cols` is
    /// ignored.
    pub fn setHorizontalView(self: *Grid, win: i64, view: ?HorizontalView) !void {
        const v = view orelse {
            _ = self.horizontal_views.remove(win);
            return;
        };
        var next: HorizontalView = .{
            .leftcol = @max(0, v.leftcol),
            .text_cols = @max(0, v.text_cols),
            .content_cols = @max(0, v.content_cols),
            .textoff_cols = @max(0, v.textoff_cols),
            .text_row = @max(0, v.text_row),
            .text_rows = @max(0, v.text_rows),
            .text_col = @max(0, v.text_col),
        };
        if (self.horizontal_views.get(win)) |prev| {
            const same_area = prev.text_cols == next.text_cols and prev.text_row == next.text_row and
                prev.text_rows == next.text_rows and prev.text_col == next.text_col;
            if (same_area and prev.content_cols > 0 and next.content_cols > 0) {
                next.shift_cols = prev.shift_cols +| (next.leftcol -| prev.leftcol);
            }
        }
        try self.horizontal_views.put(self.alloc, win, next);
    }

    /// What the flush being committed shifted `grid_id`'s text area by, or
    /// null when its 'leftcol' did not move.
    pub fn horizontalShift(self: *const Grid, grid_id: i64) ?hscroll_ease.Shift {
        const v = self.getHorizontalView(grid_id) orelse return null;
        if (v.shift_cols == 0) return null;
        const max = std.math.maxInt(i32);
        const shift: hscroll_ease.Shift = .{
            .cols_delta = @intCast(std.math.clamp(v.shift_cols, -max, max)),
            .region = .{
                .row = @intCast(@min(v.text_row, max)),
                .rows = @intCast(@min(v.text_rows, max)),
                .col = @intCast(@min(v.text_col, max)),
                .cols = @intCast(@min(v.text_cols, max)),
            },
        };
        return if (shift.region.empty()) null else shift;
    }

    /// A flush committed: the shifts it carried are spent.
    pub fn clearHorizontalShifts(self: *Grid) void {
        var it = self.horizontal_views.valueIterator();
        while (it.next()) |v| v.shift_cols = 0;
    }

    /// The sideways view of `grid_id`'s window (-1: the cursor's grid). Null
    /// for a grid with no window or one the reporter has not described.
    pub fn getHorizontalView(self: *const Grid, grid_id: i64) ?HorizontalView {
        const win = self.getWinId(grid_id) orelse return null;
        return self.horizontal_views.get(win);
    }

    /// Get Neovim window handle (winid) for a grid.
    /// If grid_id is -1, returns winid for the cursor's current grid.
    /// Returns null if the mapping is not available.
    pub fn getWinId(self: *const Grid, grid_id: i64) ?i64 {
        const effective_id = if (grid_id == -1) self.cursor_grid else grid_id;
        return self.grid_win_ids.get(effective_id);
    }

    /// Whether `grid_id`'s window has a shader chain. False while nothing is
    /// assigned, without touching grid_win_ids: the flush asks this per layer.
    pub fn hasShaderChain(self: *const Grid, grid_id: i64) bool {
        if (self.shader_chain_win_count == 0) return false;
        const win = self.grid_win_ids.get(grid_id) orelse return false;
        for (self.shader_chain_wins[0..self.shader_chain_win_count]) |w| {
            if (w == win) return true;
        }
        return false;
    }

    // =========================================================================
    // ext_cmdline methods
    // =========================================================================

    /// Widest the cmdline may grow: screen_cols, else the main grid's cols;
    /// 0 while neither is known.
    pub fn cmdlineMaxCols(self: *const Grid) u32 {
        return if (self.screen_cols != 0) self.screen_cols else self.cols;
    }

    /// Handle cmdline_show event.
    pub fn setCmdlineShow(
        self: *Grid,
        content: []const CmdlineChunk,
        pos: u32,
        firstc: u8,
        prompt: []const u8,
        indent: u32,
        level: u32,
        prompt_hl_id: u32,
    ) !void {
        if (!self.cmdline_states.contains(level) and
            self.cmdline_states.count() >= MAX_CMDLINE_LEVELS)
        {
            // Dropped, not raised as an error: an error here propagates out of
            // handleRedraw and, not being classified as a hard render failure,
            // drives a detach/reattach cycle that ends in session termination
            // after two attempts. The sibling caps in this file (message bytes
            // and chunks) drop or truncate for the same reason.
            self.cmdline_dirty = true;
            return;
        }
        const gop = try self.cmdline_states.getOrPut(self.alloc, level);
        if (!gop.found_existing) {
            gop.value_ptr.* = CmdlineState{};
        }

        const state = gop.value_ptr;

        // Free previous content text before clearing
        for (state.content.items) |chunk| {
            if (chunk.text.len > 0) {
                self.alloc.free(chunk.text);
            }
        }
        state.content.clearRetainingCapacity();

        // Dup and append each chunk's text (arena memory may be freed later)
        for (content) |chunk| {
            const duped_text = try self.alloc.dupe(u8, chunk.text);
            errdefer self.alloc.free(duped_text);
            try state.content.append(self.alloc, CmdlineChunk{
                .hl_id = chunk.hl_id,
                .text = duped_text,
            });
        }

        state.pos = @min(pos, cmdlineContentByteLen(state.content.items));
        state.firstc = firstc;

        // Dupe new prompt first, then free old one (avoid dangling on OOM)
        const new_prompt = if (prompt.len > 0) try self.alloc.dupe(u8, prompt) else "";
        if (state.prompt.len > 0) {
            self.alloc.free(state.prompt);
        }
        state.prompt = new_prompt;

        const max_cols = self.cmdlineMaxCols();
        const indent_limit = if (max_cols != 0) @min(max_cols, MAX_GRID_COLS) else MAX_GRID_COLS;
        state.indent = @min(indent, indent_limit);
        state.level = level;
        state.prompt_hl_id = prompt_hl_id;
        state.visible = true;
        // Per Neovim UI protocol (:help ui-cmdline), cmdline_special_char
        // "should be hidden at next cmdline_show". Clear on every show event.
        state.special_char_len = 0;

        self.cmdline_dirty = true;
    }

    /// Handle cmdline_hide event.
    pub fn setCmdlineHide(self: *Grid, level: u32) void {
        if (self.cmdline_states.getPtr(level)) |state| {
            state.visible = false;
            state.special_char_len = 0;
            state.special_shift = false;
            state.scroll_offset = 0;
            // Release the duped text too: the entry itself is kept so lookups
            // still see a hidden level, but a hidden cmdline held its content
            // and prompt until the next cmdline_show for the same level, which
            // for a level that never returns is never.
            for (state.content.items) |chunk| {
                if (chunk.text.len > 0) self.alloc.free(chunk.text);
            }
            state.content.clearRetainingCapacity();
            state.pos = 0;
            if (state.prompt.len > 0) {
                self.alloc.free(state.prompt);
                state.prompt = "";
            }
        }
        if (self.message_state.confirm_msg.active) self.message_state.confirm_msg.hide_seen = true;
        self.cmdline_dirty = true;
    }

    /// Handle cmdline_pos event.
    pub fn setCmdlinePos(self: *Grid, pos: u32, level: u32) void {
        if (self.cmdline_states.getPtr(level)) |state| {
            state.pos = @min(pos, cmdlineContentByteLen(state.content.items));
        }
        self.cmdline_dirty = true;
    }

    /// Handle cmdline_special_char event.
    pub fn setCmdlineSpecialChar(self: *Grid, c: []const u8, shift: bool, level: u32) void {
        if (self.cmdline_states.getPtr(level)) |state| {
            state.setSpecialChar(c);
            state.special_shift = shift;
        }
        self.cmdline_dirty = true;
    }

    /// Handle cmdline_block_show event.
    /// Replace the block with `lines`. Each line goes through
    /// `appendCmdlineBlock`, whose body this used to repeat: the same dup of
    /// every chunk's text out of arena memory, under the same errdefer that
    /// frees the line being built and leaves the lines already appended — a
    /// partial block, which is what the caller saw on failure either way.
    pub fn setCmdlineBlockShow(self: *Grid, lines: []const []const CmdlineChunk) !void {
        self.cmdline_block.clear(self.alloc);
        for (lines) |line| try self.appendCmdlineBlock(line);
        self.cmdline_block.visible = true;
        self.cmdline_dirty = true;
    }

    /// Handle cmdline_block_append event.
    pub fn appendCmdlineBlock(self: *Grid, line: []const CmdlineChunk) !void {
        var line_chunks: std.ArrayListUnmanaged(CmdlineChunk) = .empty;
        errdefer {
            for (line_chunks.items) |chunk| {
                if (chunk.text.len > 0) self.alloc.free(chunk.text);
            }
            line_chunks.deinit(self.alloc);
        }
        // Dup each chunk's text (arena memory may be freed later)
        for (line) |chunk| {
            const duped_text = try self.alloc.dupe(u8, chunk.text);
            errdefer self.alloc.free(duped_text);
            try line_chunks.append(self.alloc, CmdlineChunk{
                .hl_id = chunk.hl_id,
                .text = duped_text,
            });
        }
        try self.cmdline_block.lines.append(self.alloc, line_chunks);
        self.cmdline_dirty = true;
    }

    /// Handle cmdline_block_hide event.
    pub fn hideCmdlineBlock(self: *Grid) void {
        self.cmdline_block.visible = false;
        self.cmdline_dirty = true;
    }

    pub fn getCmdlineState(self: *const Grid, level: u32) ?*const CmdlineState {
        return self.cmdline_states.getPtr(level);
    }


    pub fn clearCmdlineDirty(self: *Grid) void {
        self.cmdline_dirty = false;
    }

    // --- ext_popupmenu functions ---

    /// Handle popupmenu_show event.
    pub fn setPopupmenuShow(
        self: *Grid,
        items: []const PopupmenuItem,
        selected: i32,
        row: i32,
        col: i32,
        grid_id: i64,
    ) !void {
        // Clear previous items
        self.popupmenu.clear(self.alloc);

        // Copy items (dup strings from arena memory)
        for (items) |item| {
            const duped_word = if (item.word.len > 0) try self.alloc.dupe(u8, item.word) else "";
            errdefer if (duped_word.len > 0) self.alloc.free(duped_word);
            const duped_kind = if (item.kind.len > 0) try self.alloc.dupe(u8, item.kind) else "";
            errdefer if (duped_kind.len > 0) self.alloc.free(duped_kind);
            const duped_menu = if (item.menu.len > 0) try self.alloc.dupe(u8, item.menu) else "";
            errdefer if (duped_menu.len > 0) self.alloc.free(duped_menu);
            const duped_info = if (item.info.len > 0) try self.alloc.dupe(u8, item.info) else "";
            errdefer if (duped_info.len > 0) self.alloc.free(duped_info);
            try self.popupmenu.items.append(self.alloc, PopupmenuItem{
                .word = duped_word,
                .kind = duped_kind,
                .menu = duped_menu,
                .info = duped_info,
            });
        }

        self.popupmenu.selected = selected;
        self.popupmenu.row = row;
        self.popupmenu.col = col;
        self.popupmenu.grid_id = grid_id;
        self.popupmenu.visible = true;
        self.popupmenu.changed = true;
    }

    /// Handle popupmenu_hide event.
    pub fn setPopupmenuHide(self: *Grid) void {
        self.popupmenu.visible = false;
        self.popupmenu.changed = true;
    }

    /// Handle popupmenu_select event.
    pub fn setPopupmenuSelect(self: *Grid, selected: i32) void {
        self.popupmenu.selected = selected;
        self.popupmenu.changed = true;
    }

    pub fn clearPopupmenuChanged(self: *Grid) void {
        self.popupmenu.changed = false;
    }

    // --- ext_tabline methods ---

    /// Handle tabline_update event.
    /// Uses build-then-swap: new data is fully constructed before touching
    /// old state. On allocation failure the old state and dirty flag are
    /// preserved unchanged so the frontend keeps the previous (correct) view.
    pub fn setTablineUpdate(
        self: *Grid,
        curtab: i64,
        tabs: []const TabEntry,
        curbuf: i64,
        buffers: []const BufferEntry,
    ) !void {
        // --- Phase 1: build new tab list (old state untouched on error) ---
        var new_tabs: std.ArrayListUnmanaged(TabEntry) = .empty;
        errdefer {
            for (new_tabs.items) |t| freeTabEntry(self.alloc, t);
            new_tabs.deinit(self.alloc);
        }
        for (tabs) |tab| {
            const duped_name = if (tab.name.len > 0) try self.alloc.dupe(u8, tab.name) else "";
            var entry = TabEntry{ .tab_handle = tab.tab_handle, .name = duped_name };
            errdefer freeTabEntry(self.alloc, entry);
            if (tab.chunks.len > 0) {
                const duped_chunks = try self.alloc.alloc(TabChunk, tab.chunks.len);
                // Unfilled texts stay "" so freeTabEntry skips them if a dupe fails midway.
                for (duped_chunks) |*c| c.* = .{ .attr_id = 0, .text = "" };
                entry.chunks = duped_chunks;
                for (tab.chunks, duped_chunks) |src, *dst| {
                    dst.attr_id = src.attr_id;
                    if (src.text.len > 0) dst.text = try self.alloc.dupe(u8, src.text);
                }
            }
            try new_tabs.append(self.alloc, entry);
        }

        // --- Phase 2: build new buffer list (old state untouched on error) ---
        var new_bufs: std.ArrayListUnmanaged(BufferEntry) = .empty;
        errdefer {
            for (new_bufs.items) |b| {
                if (b.name.len > 0) self.alloc.free(b.name);
            }
            new_bufs.deinit(self.alloc);
        }
        for (buffers) |buf| {
            const duped_name = if (buf.name.len > 0) try self.alloc.dupe(u8, buf.name) else "";
            new_bufs.append(self.alloc, BufferEntry{
                .buffer_handle = buf.buffer_handle,
                .name = duped_name,
            }) catch |e| {
                if (duped_name.len > 0) self.alloc.free(duped_name);
                return e;
            };
        }

        // --- Phase 3: all allocations succeeded → free old state, install new ---
        for (self.tabline_state.tabs.items) |t| freeTabEntry(self.alloc, t);
        self.tabline_state.tabs.deinit(self.alloc);
        for (self.tabline_state.buffers.items) |b| {
            if (b.name.len > 0) self.alloc.free(b.name);
        }
        self.tabline_state.buffers.deinit(self.alloc);

        self.tabline_state.tabs = new_tabs;
        self.tabline_state.buffers = new_bufs;
        self.tabline_state.current_tab = curtab;
        self.tabline_state.current_buffer = curbuf;
        self.tabline_state.visible = tabs.len > 0;
        self.tabline_state.dirty = true;
    }

    pub fn clearTablineDirty(self: *Grid) void {
        self.tabline_state.dirty = false;
    }

    // --- ext_messages methods ---

    /// Handle msg_show event.
    /// content: array of [attr_id, text_chunk, hl_id] tuples
    pub fn setMsgShow(
        self: *Grid,
        kind: []const u8,
        content: []const MsgChunk,
        replace_last: bool,
        history: bool,
        append: bool,
        msg_id: i64,
    ) !void {
        // `:echo ""` arrives as kind "empty" with no content and clears the
        // message line (ui2/messages.lua: "A sole empty message clears the
        // cmdline"), not a prompt, which ui2 keeps in its dialog.
        if (std.mem.eql(u8, kind, "empty")) {
            self.clearShownMessages();
            return;
        }
        // Any other content-less event creates no visible display.
        if (content.len == 0) return;

        // Route confirm/confirm_sub to singleton ConfirmMessage (noice.nvim pattern:
        // confirm lifecycle = cmdline lifecycle, stored separately from messages list).
        const is_confirm = std.mem.eql(u8, kind, "confirm") or
            std.mem.eql(u8, kind, "confirm_sub");
        if (is_confirm) {
            var cm = &self.message_state.confirm_msg;

            if (append and cm.active) {
                // Append to existing confirm (e.g., confirm_sub continuation)
                for (content) |chunk| {
                    cm.appendText(chunk.text);
                }
                if (msg_id != 0) cm.id = msg_id;
            } else {
                // New or replace confirm message
                if (!replace_last) cm.clear();
                // Copy kind
                const klen = @min(kind.len, cm.kind.len);
                @memcpy(cm.kind[0..klen], kind[0..klen]);
                cm.kind_len = klen;
                // Copy text from chunks
                if (replace_last) {
                    cm.text_len = 0; // Reset text for replace
                    cm.text_full = false;
                }
                var primary_hl: u32 = cm.hl_id;
                for (content) |chunk| {
                    if (primary_hl == 0) primary_hl = chunk.hl_id;
                    cm.appendText(chunk.text);
                    if (cm.text_full) break;
                }
                cm.hl_id = primary_hl;
                cm.id = msg_id;
                cm.active = true;
                cm.hide_seen = false;
            }

            self.message_state.confirm_dirty = true;
            return; // Do NOT add to messages list
        }

        // Singleton display for non-accumulating message kinds.
        // Neovim sends consecutive msg_show (e.g., undo) without msg_clear,
        // expecting the UI to show only the latest (like terminal command line behavior).
        // Shell output, list_cmd, and return_prompt accumulate by design.
        const is_accumulating =
            std.mem.eql(u8, kind, "shell_out") or
            std.mem.eql(u8, kind, "shell_err") or
            std.mem.eql(u8, kind, "list_cmd") or
            std.mem.eql(u8, kind, "return_prompt");
        const clear_existing = !append and !replace_last and !is_accumulating;

        // A visible message with the same id is updated whatever replace_last
        // says (api-ui-events msg_show): replaced, or appended to when append
        // is set (ui2/messages.lua writes at the id's row). Neovim gives each
        // emitted message a fresh id (message.c msg_ext_ui_flush), so a match
        // is an update of that message.
        const by_id: ?*Message = if (msg_id != 0) for (self.message_state.messages.items) |*msg| {
            if (msg.id == msg_id) break msg;
        } else null else null;

        if (self.message_state.messages.items.len > 0) {
            const last = &self.message_state.messages.items[self.message_state.messages.items.len - 1];
            const msg_to_replace: ?*Message = if (replace_last) by_id orelse last else if (!append) by_id else null;

            if (msg_to_replace) |msg| {
                // The replacement is routed by its own kind: a search_count
                // replacing its search_cmd went to the search_cmd's view.
                const new_kind: ?[]const u8 = if (std.mem.eql(u8, msg.kind, kind))
                    null
                else if (kind.len > 0) try self.alloc.dupe(u8, kind) else "";
                errdefer if (new_kind) |k| if (k.len > 0) self.alloc.free(k);
                try setMessageContentBounded(msg, self.alloc, content, false);
                if (new_kind) |k| {
                    if (msg.kind.len > 0) self.alloc.free(msg.kind);
                    msg.kind = k;
                }
                msg.replace_last = replace_last;
                msg.history = history;
                msg.append = append;
                self.message_state.msg_dirty = true;
                return;
            }
        }

        // Append to the message with this id, else to the last one.
        if (append and self.message_state.messages.items.len > 0) {
            const target = by_id orelse &self.message_state.messages.items[self.message_state.messages.items.len - 1];
            try setMessageContentBounded(target, self.alloc, content, true);
            self.message_state.msg_dirty = true;
            return;
        }

        // Cap accumulating messages to prevent unbounded memory growth.
        // Only evict when actually creating a new message (not on append/replace_last
        // which reuse existing entries and don't increase count).
        const max_messages = 1000;
        const eviction_chunk = 256;
        const eviction_count = if (!clear_existing and self.message_state.messages.items.len >= max_messages) blk: {
            const required_drop = self.message_state.messages.items.len - (max_messages - 1);
            break :blk @min(
                @max(eviction_chunk, required_drop),
                self.message_state.messages.items.len,
            );
        } else 0;

        var new_msg = Message{
            .id = msg_id,
            .kind = if (kind.len > 0) try self.alloc.dupe(u8, kind) else "",
            .history = history,
            .append = append,
            .replace_last = replace_last,
        };
        errdefer new_msg.deinit(self.alloc);

        try setMessageContentBounded(&new_msg, self.alloc, content, false);

        // Complete every fallible operation before changing the visible list.
        // This keeps both singleton replacement and accumulating eviction
        // transactional under allocator failure.
        const retained_count = if (clear_existing)
            0
        else
            self.message_state.messages.items.len - eviction_count;
        try self.message_state.messages.ensureTotalCapacity(self.alloc, retained_count + 1);
        if (clear_existing) {
            self.message_state.clearMessages(self.alloc);
        } else if (eviction_count != 0) {
            self.message_state.evictOldestMessages(self.alloc, eviction_count);
        }
        self.message_state.messages.appendAssumeCapacity(new_msg);
        self.message_state.msg_dirty = true;
    }

    /// Handle msg_clear event.
    /// Per Neovim docs, msg_clear only clears msg_show content (not showmode/showcmd/ruler).
    fn clearShownMessages(self: *Grid) void {
        self.message_state.clearMessages(self.alloc);
        self.message_state.msg_dirty = true;
        self.message_state.msg_cleared_in_batch = true;
    }

    pub fn setMsgClear(self: *Grid) void {
        self.clearShownMessages();
        if (self.message_state.confirm_msg.active) {
            self.message_state.confirm_msg.clear();
            self.message_state.confirm_dirty = true;
        }
    }

    /// Replace a status channel's content. Showmode, showcmd and ruler are
    /// stored and refreshed identically; only the slot differs.
    pub fn setMsgStatus(self: *Grid, channel: StatusChannel, content: []const MsgChunk) !void {
        const slot = &self.message_state.status_content[channel.index()];

        // Clear existing content
        for (slot.items) |chunk| {
            if (chunk.text.len > 0) self.alloc.free(chunk.text);
        }
        slot.clearRetainingCapacity();

        // Copy new content
        for (content) |chunk| {
            const duped_text = try self.alloc.dupe(u8, chunk.text);
            errdefer self.alloc.free(duped_text);
            try slot.append(self.alloc, MsgChunk{
                .hl_id = chunk.hl_id,
                .text = duped_text,
            });
        }

        self.message_state.status_dirty[channel.index()] = true;
    }

    /// Handle msg_history_show event.
    pub fn setMsgHistoryShow(self: *Grid, entries: []const MsgHistoryEntry, prev_cmd: bool) !void {
        self.msg_history_state.clear(self.alloc);

        // Copy entries
        for (entries) |entry| {
            var new_entry = MsgHistoryEntry{
                .kind = if (entry.kind.len > 0) try self.alloc.dupe(u8, entry.kind) else "",
                .append = entry.append,
            };
            errdefer new_entry.deinit(self.alloc);
            for (entry.content.items) |chunk| {
                const duped_text = try self.alloc.dupe(u8, chunk.text);
                errdefer self.alloc.free(duped_text);
                try new_entry.content.append(self.alloc, MsgChunk{
                    .hl_id = chunk.hl_id,
                    .text = duped_text,
                });
            }
            try self.msg_history_state.entries.append(self.alloc, new_entry);
        }

        self.msg_history_state.prev_cmd = prev_cmd;
        self.msg_history_state.dirty = true;
    }

    pub fn clearMsgHistoryDirty(self: *Grid) void {
        self.msg_history_state.dirty = false;
    }

    /// Handle msg_history_clear event - clears history and marks dirty for UI update.
    pub fn setMsgHistoryClear(self: *Grid) void {
        self.msg_history_state.clear(self.alloc);
        self.msg_history_state.dirty = true; // Mark dirty so sendMsgHistoryShow gets called
    }
};

test "the global grid and a sub-grid answer dirtiness identically" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();

    // Guards the indexing hazard the old bit_length invariant used to cover,
    // now that only isRowDirty / markDirtyRow / markDirtyRect bounds-check.
    try grid.resize(24, 80);
    grid.clearDirty();
    grid.markDirtyRow(23);
    try std.testing.expect(grid.isRowDirty(23));
    try std.testing.expect(!grid.isRowDirty(0));
    try std.testing.expect(!grid.isRowDirty(24));

    try grid.resize(50, 80); // grow: resize marks everything dirty again
    try std.testing.expect(grid.isRowDirty(49));
    try std.testing.expect(!grid.isRowDirty(50));

    try grid.resize(10, 80); // shrink
    try std.testing.expect(grid.isRowDirty(9));
    try std.testing.expect(!grid.isRowDirty(10));

    // The zero-cell shape needs its own grid: reached after a larger resize, a
    // stale bitset would satisfy the assertions on its own.
    var zero_cols = Grid.init(std.testing.allocator);
    defer zero_cols.deinit();
    try zero_cols.resize(30, 0);
    try std.testing.expectEqual(@as(u32, 30), zero_cols.rows);
    try std.testing.expectEqual(@as(usize, 0), zero_cols.main_buf.dirty_rows.bit_length);
    try std.testing.expect(zero_cols.isRowDirty(0)); // via dirty_all
    zero_cols.clearDirty();
    zero_cols.markDirtyRow(0); // must not index the empty bitset
    try std.testing.expect(!zero_cols.isRowDirty(0));

    try grid.resizeGrid(2, 8, 0);
    const sub = grid.sub_grids.getPtr(2).?;
    try std.testing.expectEqual(@as(u32, 8), sub.rows);
    try std.testing.expectEqual(@as(usize, 0), sub.dirty_rows.bit_length);
    try std.testing.expect(sub.isRowDirty(0));
    sub.clearDirtyContent();
    sub.markDirtyRow(0);
    try std.testing.expect(!sub.isRowDirty(0));
}

test "reopening a clean external grid regenerates every row" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();

    try grid.resizeGrid(2, 4, 8);
    try std.testing.expect(try grid.setWinExternalPos(2, 42));

    const sub_grid = grid.sub_grids.getPtr(2).?;
    sub_grid.clearDirty();
    try std.testing.expect(!sub_grid.dirty);

    try grid.hideWin(2);
    try std.testing.expect(try grid.setWinExternalPos(2, 42));
    try std.testing.expect(sub_grid.dirty);
    // markAllDirty is O(1) via dirty_all, so assert isRowDirty, not the bits.
    try std.testing.expect(sub_grid.anyDirty());
    var r: u32 = 0;
    while (r < sub_grid.rows) : (r += 1) {
        try std.testing.expect(sub_grid.isRowDirty(r));
    }
    try std.testing.expectEqual(@as(u32, 4), sub_grid.rows);
}

fn checkExternalRegistrationAllocationFailure(alloc: std.mem.Allocator) !void {
    var grid = Grid.init(alloc);
    defer grid.deinit();

    try grid.resizeGrid(1, 8, 16);
    try grid.resizeGrid(2, 3, 5);
    try grid.setWinPos(2, 42, 2, 4);
    // Exercise both map reservations in setWinExternalPos while preserving the
    // composited position whose transactional removal is under test.
    _ = grid.grid_win_ids.remove(2);
    const old_pos = grid.win_pos.get(2).?;
    grid.clearDirty();

    _ = grid.setWinExternalPos(2, 42) catch |err| {
        try std.testing.expect(!grid.external_grids.contains(2));
        try std.testing.expect(!grid.grid_win_ids.contains(2));
        try std.testing.expectEqual(old_pos, grid.win_pos.get(2).?);
        try std.testing.expect(!grid.main_buf.anyDirty());
        return err;
    };
}

test "external registration OOM preserves composited state" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkExternalRegistrationAllocationFailure, .{});
}

fn checkExternalPromotionAllocationFailure(alloc: std.mem.Allocator) !void {
    var grid = Grid.init(alloc);
    defer grid.deinit();

    try grid.resizeGrid(1, 8, 16);
    try grid.resizeGrid(2, 3, 5);
    try std.testing.expect(try grid.setWinExternalPos(2, 42));
    _ = grid.grid_win_ids.remove(2);
    const old_external = grid.external_grids.get(2).?;
    const old_rev = grid.glyph_working_set_rev;

    grid.promoteExternalToWinPos(2, 42, 1, 2) catch |err| {
        try std.testing.expectEqual(old_external, grid.external_grids.get(2).?);
        try std.testing.expect(!grid.win_pos.contains(2));
        try std.testing.expect(!grid.grid_win_ids.contains(2));
        try std.testing.expectEqual(old_rev, grid.glyph_working_set_rev);
        return err;
    };
}

test "a grid that stops being an external root forgets its default-background rule" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resize(8, 16);
    try grid.resizeGrid(2, 3, 5);
    try grid.resizeGrid(3, 2, 4);

    // Under blur, an external root hosting a float had its rows generated
    // with the default background dropped. As a layer on the main surface it
    // must paint it again; the row loop reads this flag as the rule.
    try std.testing.expect(try grid.setWinExternalPos(2, 42));
    grid.sub_grids.getPtr(2).?.skip_default_bg_last = true;
    try grid.promoteExternalToWinPos(2, 42, 1, 2);
    try std.testing.expect(!grid.sub_grids.get(2).?.skip_default_bg_last);

    try std.testing.expect(try grid.setWinExternalPos(3, 43));
    grid.sub_grids.getPtr(3).?.skip_default_bg_last = true;
    try grid.setWinFloatPos(3, 43, 0, 0, 50, 0, 1, true);
    try std.testing.expect(!grid.sub_grids.get(3).?.skip_default_bg_last);
}

test "external promotion OOM preserves external state" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkExternalPromotionAllocationFailure, .{});
}

test "message eviction compacts a chunk while preserving order" {
    var state: MessageState = .{};
    defer state.deinit(std.testing.allocator);

    for (0..10) |id| {
        try state.messages.append(std.testing.allocator, .{ .id = @intCast(id) });
    }
    state.evictOldestMessages(std.testing.allocator, 4);

    try std.testing.expectEqual(@as(usize, 6), state.messages.items.len);
    for (state.messages.items, 4..) |msg, expected_id| {
        try std.testing.expectEqual(@as(i64, @intCast(expected_id)), msg.id);
    }
}

test "message append keeps a bounded highlighted tail" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();

    const initial = [_]MsgChunk{.{ .hl_id = 1, .text = "old-prefix" }};
    try grid.setMsgShow("echo", &initial, false, false, false, 1);

    const oversized_len = MAX_MESSAGE_BYTES + 16;
    const oversized = try std.testing.allocator.alloc(u8, oversized_len);
    defer std.testing.allocator.free(oversized);
    @memset(oversized, 'a');
    @memcpy(oversized[oversized.len - 8 ..], "TAILMARK");
    const oversized_append = [_]MsgChunk{.{ .hl_id = 7, .text = oversized }};
    try grid.setMsgShow("echo", &oversized_append, false, false, true, 1);

    const msg = &grid.message_state.messages.items[0];
    try std.testing.expectEqual(@as(usize, MAX_MESSAGE_BYTES), messageRetainedBytes(msg));
    try std.testing.expectEqual(@as(usize, 1), msg.content.items.len);
    try std.testing.expectEqual(@as(u32, 7), msg.content.items[0].hl_id);
    try std.testing.expectEqualSlices(u8, "TAILMARK", msg.content.items[0].text[msg.content.items[0].text.len - 8 ..]);
    try std.testing.expectEqualSlices(u8, oversized[16..], msg.content.items[0].text);

    // Chunk count is independently bounded. The newest highlighted chunks
    // survive in their original order when the byte limit is not involved.
    const reset = [_]MsgChunk{.{ .hl_id = 0, .text = "reset" }};
    try grid.setMsgShow("echo", &reset, false, false, false, 2);
    var many: [MAX_MESSAGE_CHUNKS + 44]MsgChunk = undefined;
    for (&many, 0..) |*chunk, index| {
        chunk.* = .{ .hl_id = @intCast(index), .text = "x" };
    }
    try grid.setMsgShow("echo", &many, false, false, true, 2);
    const bounded = &grid.message_state.messages.items[0];
    try std.testing.expectEqual(@as(usize, MAX_MESSAGE_CHUNKS), bounded.content.items.len);
    try std.testing.expectEqual(@as(u32, 44), bounded.content.items[0].hl_id);
    try std.testing.expectEqual(@as(u32, MAX_MESSAGE_CHUNKS + 43), bounded.content.items[bounded.content.items.len - 1].hl_id);
}

fn checkMessageAppendAllocationFailure(alloc: std.mem.Allocator) !void {
    var grid = Grid.init(alloc);
    defer grid.deinit();

    const initial = [_]MsgChunk{.{ .hl_id = 1, .text = "base" }};
    try grid.setMsgShow("echo", &initial, false, false, false, 1);
    const before = grid.message_state.messages.items[0].content.items[0];
    const appended = [_]MsgChunk{
        .{ .hl_id = 2, .text = "first" },
        .{ .hl_id = 3, .text = "second" },
    };

    grid.setMsgShow("echo", &appended, false, false, true, 1) catch |err| {
        const msg = &grid.message_state.messages.items[0];
        try std.testing.expectEqual(@as(usize, 1), msg.content.items.len);
        try std.testing.expectEqual(before.text.ptr, msg.content.items[0].text.ptr);
        try std.testing.expectEqualSlices(u8, "base", msg.content.items[0].text);
        return err;
    };

    const msg = &grid.message_state.messages.items[0];
    try std.testing.expectEqual(@as(usize, 3), msg.content.items.len);
    try std.testing.expectEqualSlices(u8, "base", msg.content.items[0].text);
    try std.testing.expectEqualSlices(u8, "first", msg.content.items[1].text);
    try std.testing.expectEqualSlices(u8, "second", msg.content.items[2].text);
}

test "message append OOM preserves the previous logical content" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkMessageAppendAllocationFailure,
        .{},
    );
}

fn checkMessageSingletonReplacementAllocationFailure(alloc: std.mem.Allocator) !void {
    var grid = Grid.init(alloc);
    defer grid.deinit();

    const initial = [_]MsgChunk{.{ .hl_id = 1, .text = "old-visible" }};
    try grid.setMsgShow("echo", &initial, false, false, false, 11);
    grid.message_state.msg_dirty = false;
    const before = grid.message_state.messages.items[0].content.items[0];
    const replacement = [_]MsgChunk{.{ .hl_id = 2, .text = "new-visible" }};

    grid.setMsgShow("echo", &replacement, false, false, false, 12) catch |err| {
        try std.testing.expectEqual(@as(usize, 1), grid.message_state.messages.items.len);
        const msg = &grid.message_state.messages.items[0];
        try std.testing.expectEqual(@as(i64, 11), msg.id);
        try std.testing.expectEqualSlices(u8, "echo", msg.kind);
        try std.testing.expectEqual(@as(usize, 1), msg.content.items.len);
        try std.testing.expectEqual(before.text.ptr, msg.content.items[0].text.ptr);
        try std.testing.expectEqualSlices(u8, "old-visible", msg.content.items[0].text);
        try std.testing.expect(!grid.message_state.msg_dirty);
        return err;
    };

    try std.testing.expectEqual(@as(usize, 1), grid.message_state.messages.items.len);
    try std.testing.expectEqual(@as(i64, 12), grid.message_state.messages.items[0].id);
    try std.testing.expectEqualSlices(u8, "new-visible", grid.message_state.messages.items[0].content.items[0].text);
}

test "message singleton replacement OOM preserves the previous visible message" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkMessageSingletonReplacementAllocationFailure,
        .{},
    );
}

fn checkReplaceLastTakesItsKind(alloc: std.mem.Allocator) !void {
    var grid = Grid.init(alloc);
    defer grid.deinit();
    try grid.setMsgShow("search_cmd", &.{.{ .hl_id = 0, .text = "/zonvie" }}, false, false, false, 1);
    grid.setMsgShow("search_count", &.{.{ .hl_id = 0, .text = "[1/2]" }}, true, false, false, 2) catch |err| {
        try std.testing.expectEqualStrings("search_cmd", grid.message_state.messages.items[0].kind);
        return err;
    };
    try std.testing.expectEqual(@as(usize, 1), grid.message_state.messages.items.len);
    try std.testing.expectEqualStrings("search_count", grid.message_state.messages.items[0].kind);
}

test "a replace_last message is routed by its own kind, and OOM keeps the old one" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkReplaceLastTakesItsKind, .{});
}

test "a msg_show whose id matches a visible message replaces it without replace_last" {
    // api-ui-events msg_show: "Update (replace) any existing message matching
    // `id`" -- unconditionally; replace_last is a separate flag.
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();

    try grid.setMsgShow("shell_out", &.{.{ .hl_id = 0, .text = "first" }}, false, false, false, 5);
    try grid.setMsgShow("shell_out", &.{.{ .hl_id = 0, .text = "second" }}, false, false, false, 6);
    try grid.setMsgShow("shell_out", &.{.{ .hl_id = 0, .text = "first, updated" }}, false, false, false, 5);

    const msgs = grid.message_state.messages.items;
    try std.testing.expectEqual(@as(usize, 2), msgs.len);
    try std.testing.expectEqualStrings("first, updated", msgs[0].content.items[0].text);
    try std.testing.expectEqualStrings("second", msgs[1].content.items[0].text);
}

test "an appended msg_show whose id matches extends that message, not the last" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();

    try grid.setMsgShow("shell_out", &.{.{ .hl_id = 0, .text = "a" }}, false, false, false, 5);
    try grid.setMsgShow("shell_out", &.{.{ .hl_id = 0, .text = "b" }}, false, false, false, 6);
    try grid.setMsgShow("shell_out", &.{.{ .hl_id = 0, .text = "+" }}, false, false, true, 5);

    const msgs = grid.message_state.messages.items;
    try std.testing.expectEqual(@as(usize, 2), msgs.len);
    try std.testing.expectEqual(@as(usize, 2), msgs[0].content.items.len);
    try std.testing.expectEqualStrings("+", msgs[0].content.items[1].text);
    try std.testing.expectEqual(@as(usize, 1), msgs[1].content.items.len);
}

test "kind empty clears the visible messages" {
    // Neovim emits msg_show("empty", [], ..., id=-1) for `:echo ""`
    // (message.c msg_puts_display); ui2 clears the cmdline for it
    // (ui2/messages.lua, kind == 'empty').
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();

    try grid.setMsgShow("echo", &.{.{ .hl_id = 0, .text = "old" }}, false, false, false, 1);
    grid.message_state.msg_dirty = false;
    try grid.setMsgShow("empty", &.{}, false, false, false, -1);

    try std.testing.expectEqual(@as(usize, 0), grid.message_state.messages.items.len);
    try std.testing.expect(grid.message_state.msg_dirty);
    try std.testing.expect(grid.message_state.msg_cleared_in_batch);
}

fn checkMessageEvictionAllocationFailure(alloc: std.mem.Allocator) !void {
    var grid = Grid.init(alloc);
    defer grid.deinit();

    try grid.message_state.messages.ensureTotalCapacity(alloc, 1000);
    for (0..1000) |id| {
        grid.message_state.messages.appendAssumeCapacity(.{ .id = @intCast(id) });
    }
    const incoming = [_]MsgChunk{.{ .hl_id = 3, .text = "new-tail" }};

    grid.setMsgShow("shell_out", &incoming, false, false, false, 1000) catch |err| {
        try std.testing.expectEqual(@as(usize, 1000), grid.message_state.messages.items.len);
        try std.testing.expectEqual(@as(i64, 0), grid.message_state.messages.items[0].id);
        try std.testing.expectEqual(@as(i64, 999), grid.message_state.messages.items[999].id);
        return err;
    };

    try std.testing.expectEqual(@as(usize, 745), grid.message_state.messages.items.len);
    try std.testing.expectEqual(@as(i64, 256), grid.message_state.messages.items[0].id);
    try std.testing.expectEqual(@as(i64, 1000), grid.message_state.messages.items[744].id);
}

test "message max-count eviction OOM preserves every previous message" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkMessageEvictionAllocationFailure,
        .{},
    );
}

test "subgrid clear dirties every covered main row" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();

    try grid.resizeGrid(1, 6, 8);
    try grid.resizeGrid(2, 2, 3);
    try grid.setWinPos(2, 42, 2, 1);
    grid.clearDirty();
    grid.sub_grids.getPtr(2).?.clearDirty();

    grid.clearGrid(2);

    try std.testing.expect(!grid.main_buf.dirty_rows.isSet(0));
    try std.testing.expect(!grid.main_buf.dirty_rows.isSet(1));
    try std.testing.expect(grid.main_buf.dirty_rows.isSet(2));
    try std.testing.expect(grid.main_buf.dirty_rows.isSet(3));
    try std.testing.expect(!grid.main_buf.dirty_rows.isSet(4));
    try std.testing.expect(!grid.main_buf.dirty_rows.isSet(5));
}

test "a grid line advances the float's paint order and leaves the root rows alone" {
    // A new paint order changes the published layout, and the frontend
    // repaints what that exposes; regenerating the root rows under the float
    // would only rebuild vertices that did not change.
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();

    try grid.resizeGrid(1, 6, 8);
    try grid.resizeGrid(2, 2, 3);
    try grid.setWinFloatPos(2, 42, 2, 1, 10, 0, 1, true);
    grid.clearDirty();

    const order_before = grid.win_layer.get(2).?.order;
    grid.noteGridLine(2);
    try std.testing.expect(grid.win_layer.get(2).?.order != order_before);
    try std.testing.expect(!grid.main_buf.dirty_rows.isSet(2));
    try std.testing.expect(!grid.main_buf.dirty_rows.isSet(3));
}

test "viewport margin changes invalidate their vertex consumers" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();

    try grid.resizeGrid(1, 6, 8);
    grid.clearDirty();
    try grid.setViewportMargins(1, 1, 1, 1, 1);
    try std.testing.expect(grid.main_buf.dirty_all);

    grid.clearDirty();
    try grid.setViewportMargins(1, 1, 1, 1, 1);
    try std.testing.expect(!grid.main_buf.dirty_all);

    try grid.resizeGrid(2, 2, 3);
    try grid.setWinPos(2, 42, 2, 1);
    grid.clearDirty();
    grid.sub_grids.getPtr(2).?.clearDirty();
    try grid.setViewportMargins(2, 0, 0, 1, 1);
    try std.testing.expect(grid.main_buf.dirty_rows.isSet(2));
    try std.testing.expect(grid.main_buf.dirty_rows.isSet(3));
    try std.testing.expect(grid.sub_grids.get(2).?.dirty);
}

test "grid resize rejects oversized and aggregate dimensions transactionally" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();

    try grid.resizeGrid(1, 2, 3);
    const old_cells = grid.main_buf.cells.ptr;
    const old_total = grid.total_grid_cells;
    try std.testing.expectError(error.GridTooLarge, grid.resizeGrid(1, MAX_GRID_ROWS + 1, 1));
    try std.testing.expectEqual(@as(u32, 2), grid.rows);
    try std.testing.expectEqual(@as(u32, 3), grid.cols);
    try std.testing.expectEqual(old_cells, grid.main_buf.cells.ptr);
    try std.testing.expectEqual(old_total, grid.total_grid_cells);
    try std.testing.expectError(error.GridTooLarge, grid.checkedAggregateCellCount(0, MAX_TOTAL_GRID_CELLS + 1));
}

test "window placements are bounded independently of grid cells" {
    try std.testing.expect(windowPlacementInsertFits(MAX_WINDOW_PLACEMENTS - 1, true));
    try std.testing.expect(!windowPlacementInsertFits(MAX_WINDOW_PLACEMENTS, true));
    try std.testing.expect(windowPlacementInsertFits(MAX_WINDOW_PLACEMENTS, false));

    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resizeGrid(1, 1, 1);
    // A placement with no corresponding sub-grid still consumes the bounded
    // placement maps; it must not be coupled to aggregate cell accounting.
    try grid.setWinFloatPos(2, 0, 0, 0, 10, 0, 1, true);
    try std.testing.expectEqual(@as(usize, 1), grid.win_pos.count());
    try std.testing.expectEqual(@as(usize, 1), grid.win_layer.count());
    try std.testing.expectEqual(@as(usize, 1), grid.total_grid_cells);
}

test "subgrid count is bounded independently of cells and placements" {
    try std.testing.expect(subgridInsertFits(MAX_SUBGRIDS - 1, true));
    try std.testing.expect(!subgridInsertFits(MAX_SUBGRIDS, true));
    try std.testing.expect(subgridInsertFits(MAX_SUBGRIDS, false));
    try std.testing.expect(MAX_SUBGRIDS * SUBGRID_HASH_ENTRY_WORST_CASE_BYTES <= MAX_SUBGRID_METADATA_BYTES);
}

fn checkResizeAllocationFailure(alloc: std.mem.Allocator) !void {
    var grid = Grid.init(alloc);
    defer grid.deinit();
    try grid.resizeGrid(1, 2, 3);
    const old_cells = grid.main_buf.cells.ptr;
    const old_total = grid.total_grid_cells;

    grid.resizeGrid(1, 100, 100) catch |err| {
        try std.testing.expectEqual(@as(u32, 2), grid.rows);
        try std.testing.expectEqual(@as(u32, 3), grid.cols);
        try std.testing.expectEqual(old_cells, grid.main_buf.cells.ptr);
        try std.testing.expectEqual(old_total, grid.total_grid_cells);
        return err;
    };
}

test "grid resize OOM preserves old shape and cells" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkResizeAllocationFailure, .{});
}

fn checkSubgridResizeAllocationFailure(alloc: std.mem.Allocator) !void {
    var grid_buf: GridBuf = .{};
    defer grid_buf.deinit(alloc);
    try grid_buf.resize(alloc, 2, 3);
    const old_cells = grid_buf.cells.ptr;
    const old_dirty_words = grid_buf.dirty_rows.masks;
    const old_counts = grid_buf.vertex_row_counts.ptr;

    grid_buf.resize(alloc, 100, 100) catch |err| {
        try std.testing.expectEqual(@as(u32, 2), grid_buf.rows);
        try std.testing.expectEqual(@as(u32, 3), grid_buf.cols);
        try std.testing.expectEqual(old_cells, grid_buf.cells.ptr);
        try std.testing.expectEqual(old_dirty_words, grid_buf.dirty_rows.masks);
        try std.testing.expectEqual(old_counts, grid_buf.vertex_row_counts.ptr);
        return err;
    };
}

test "subgrid resize OOM preserves cells and row metadata" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkSubgridResizeAllocationFailure, .{});
}

test "cursor_rev advances when a cell the cursor's glyph depends on changes" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resizeGrid(1, 3, 8);
    grid.cursor_grid = 1;
    grid.cursor_row = 1;
    grid.cursor_col = 2;

    // The cursor's own cell, a double-width continuation at +1, and the
    // cell after the character at +1 or +2, which an icon is drawn over.
    for ([_]u32{ 2, 3, 4 }) |col| {
        const before = grid.cursor_rev;
        grid.putCellGrid(1, 1, col, 'a' + col, 0);
        try std.testing.expect(grid.cursor_rev != before);
    }
    // The same through the grid_line path that resolved the grid once.
    const buf = grid.bufFor(1).?;
    for ([_]u32{ 2, 3, 4 }) |col| {
        const before = grid.cursor_rev;
        grid.putCellResolved(buf, 1, true, 1, col, 'A' + col, 0);
        try std.testing.expect(grid.cursor_rev != before);
    }
    // Further along the row, before the cursor, or on another row: not.
    const settled = grid.cursor_rev;
    grid.putCellGrid(1, 1, 5, 'x', 0);
    grid.putCellGrid(1, 1, 1, 'x', 0);
    grid.putCellGrid(1, 0, 3, 'x', 0);
    try std.testing.expectEqual(settled, grid.cursor_rev);

    // A scroll region that starts just after the cursor moves those cells.
    grid.scrollGrid(1, 0, 3, 3, 8, 1, 0);
    try std.testing.expect(grid.cursor_rev != settled);
    const after_scroll = grid.cursor_rev;
    grid.scrollGrid(1, 0, 3, 5, 8, 1, 0);
    try std.testing.expectEqual(after_scroll, grid.cursor_rev);
}

test "grid position setters reject frontend-unrepresentable coordinates" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();

    try grid.resizeGrid(1, 4, 4);
    try grid.resizeGrid(2, 2, 2);
    try grid.setWinPos(2, 42, std.math.maxInt(u32), 0);
    try std.testing.expect(!grid.win_pos.contains(2));
    try std.testing.expect(!grid.grid_win_ids.contains(2));

    try grid.setWinPos(2, 42, 1, 1);
    const old_pos = grid.win_pos.get(2).?;
    try grid.setWinFloatPos(2, 42, std.math.maxInt(u32), 1, 10, 0, 1, true);
    try std.testing.expectEqual(old_pos, grid.win_pos.get(2).?);
    try std.testing.expect(!grid.win_layer.contains(2));
}

test "grid cursor rejects coordinates outside its target dimensions" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();

    try grid.resizeGrid(1, 4, 4);
    try grid.resizeGrid(2, 2, 3);
    grid.setCursor(2, 1, 2);
    const old_rev = grid.cursor_rev;

    grid.setCursor(2, std.math.maxInt(u32), 0);
    grid.setCursor(2, 0, std.math.maxInt(u32));
    try std.testing.expectEqual(@as(i64, 2), grid.cursor_grid);
    try std.testing.expectEqual(@as(u32, 1), grid.cursor_row);
    try std.testing.expectEqual(@as(u32, 2), grid.cursor_col);
    try std.testing.expectEqual(old_rev, grid.cursor_rev);
}

test "cmdline and viewport state normalize hostile dimensions" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();

    try grid.resizeGrid(1, 4, 5);
    const content = [_]CmdlineChunk{.{ .hl_id = 0, .text = "abc" }};
    try grid.setCmdlineShow(&content, std.math.maxInt(u32), 0, "", std.math.maxInt(u32), 1, 0);
    const state = grid.getCmdlineState(1).?;
    try std.testing.expectEqual(@as(u32, 3), state.pos);
    try std.testing.expectEqual(@as(u32, 5), state.indent);
    grid.setCmdlinePos(std.math.maxInt(u32), 1);
    try std.testing.expectEqual(@as(u32, 3), grid.getCmdlineState(1).?.pos);

    try grid.setViewportMargins(1, std.math.maxInt(u32), std.math.maxInt(u32), std.math.maxInt(u32), std.math.maxInt(u32));
    try std.testing.expectEqual(ViewportMargins{ .top = 4, .bottom = 4, .left = 5, .right = 5 }, grid.getViewportMargins(1));
}

fn checkClusterAllocationFailure(alloc: std.mem.Allocator) !void {
    var grid = Grid.init(alloc);
    defer grid.deinit();

    try grid.resizeGrid(1, 1, 1);
    grid.putCellGrid(1, 0, 0, 'A', 7);

    grid.putCellGridCluster(1, 0, 0, 0x26A0, 9, &.{0xFE0F}) catch |err| {
        // The base cell and overflow tail form one semantic glyph. Neither
        // side may publish if hash-map growth fails.
        try std.testing.expectEqual(Cell{ .cp = 'A', .hl = 7 }, grid.getCellGrid(1, 0, 0));
        try std.testing.expect(grid.getOverflow(1, 0, 0) == null);
        try std.testing.expect(!grid.overflow_by_grid.contains(1));
        return err;
    };

    try std.testing.expectEqual(Cell{ .cp = 0x26A0, .hl = 9 }, grid.getCellGrid(1, 0, 0));
    try std.testing.expectEqualSlices(u32, &.{0xFE0F}, grid.getOverflow(1, 0, 0).?);
}

test "cluster OOM preserves base cell and overflow atomically" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkClusterAllocationFailure, .{});
}

fn checkOverflowLifecycleAllocationFailure(alloc: std.mem.Allocator) !void {
    var grid = Grid.init(alloc);
    defer grid.deinit();

    try grid.resizeGrid(1, 3, 1);
    try grid.putCellGridCluster(1, 1, 0, 0x26A0, 7, &.{0xFE0F});
    try grid.putCellGridCluster(1, 2, 0, 'a', 8, &.{0x0301});

    // Once an overflow entry is published, scroll must be allocation-free:
    // allocator failure may not move the base cells while leaving tails at
    // their old keys.
    grid.scrollGrid(1, 0, 3, 0, 1, 1, 0);
    try std.testing.expectEqual(Cell{ .cp = 0x26A0, .hl = 7 }, grid.getCellGrid(1, 0, 0));
    try std.testing.expectEqualSlices(u32, &.{0xFE0F}, grid.getOverflow(1, 0, 0).?);
    try std.testing.expectEqual(Cell{ .cp = 'a', .hl = 8 }, grid.getCellGrid(1, 1, 0));
    try std.testing.expectEqualSlices(u32, &.{0x0301}, grid.getOverflow(1, 1, 0).?);
    try std.testing.expect(grid.getOverflow(1, 2, 0) == null);

    grid.clearGrid(1);
    try std.testing.expectEqual(@as(usize, 0), grid.cell_overflow.count());

    // Resize trimming and destroy also use the same allocation-free removal
    // invariant; a later reuse of the grid ID must not resurrect a stale tail.
    try grid.resizeGrid(2, 2, 1);
    try grid.putCellGridCluster(2, 1, 0, 'b', 9, &.{0x0302});
    try grid.resizeGrid(2, 1, 1);
    try std.testing.expect(grid.getOverflow(2, 1, 0) == null);
    try grid.resizeGrid(2, 2, 1);
    try std.testing.expect(grid.getOverflow(2, 1, 0) == null);

    try grid.putCellGridCluster(2, 0, 0, 0x2764, 10, &.{0xFE0F});
    try grid.destroyGrid(2);
    try std.testing.expect(grid.getOverflow(2, 0, 0) == null);
    try grid.resizeGrid(2, 1, 1);
    try std.testing.expect(grid.getOverflow(2, 0, 0) == null);
}

test "overflow scroll and lifecycle remain atomic under allocator failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkOverflowLifecycleAllocationFailure,
        .{},
    );
}

test "overflow index isolates unrelated grids during scroll and lookup" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();

    try grid.resizeGrid(1, 3, 1);
    try grid.resizeGrid(2, 3, 1);
    try grid.putCellGridCluster(1, 1, 0, 'a', 0, &.{0x0301});
    try grid.putCellGridCluster(2, 1, 0, 'b', 0, &.{0x0302});
    try std.testing.expectEqual(@as(usize, 1), grid.overflowCountForGrid(1));
    try std.testing.expectEqual(@as(usize, 1), grid.overflowCountForGrid(2));
    try std.testing.expectEqual(@as(usize, 0), grid.overflowCountForGrid(3));

    grid.scrollOverflow(1, 0, 3, 0, 1, 1);
    try std.testing.expectEqualSlices(u32, &.{0x0301}, grid.getOverflow(1, 0, 0).?);
    try std.testing.expectEqualSlices(u32, &.{0x0302}, grid.getOverflow(2, 1, 0).?);
    try std.testing.expect(grid.getOverflow(2, 0, 0) == null);

    grid.clearOverflowForGrid(1);
    try std.testing.expectEqual(@as(usize, 0), grid.overflowCountForGrid(1));
    try std.testing.expect(!grid.overflow_by_grid.contains(1));
    try std.testing.expectEqual(@as(usize, 1), grid.overflowCountForGrid(2));

    try grid.destroyGrid(2);
    try std.testing.expect(!grid.overflow_by_grid.contains(2));
}

test "subgrid scroll keeps submitted vertex counts aligned with row slots" {
    var grid_buf: GridBuf = .{};
    defer grid_buf.deinit(std.testing.allocator);
    try grid_buf.resize(std.testing.allocator, 4, 1);
    @memcpy(grid_buf.vertex_row_counts, &[_]usize{ 10, 20, 30, 40 });
    grid_buf.surface_vertex_count = 100;

    grid_buf.scroll(0, 4, 0, 1, 1, 0, .vacated_band);
    try std.testing.expectEqualSlices(usize, &.{ 20, 30, 40, 0 }, grid_buf.vertex_row_counts);
    try std.testing.expectEqual(@as(usize, 90), grid_buf.surface_vertex_count);

    grid_buf.scroll(0, 4, 0, 1, -1, 0, .vacated_band);
    try std.testing.expectEqualSlices(usize, &.{ 0, 20, 30, 40 }, grid_buf.vertex_row_counts);
    try std.testing.expectEqual(@as(usize, 90), grid_buf.surface_vertex_count);
}

test "partial-width subgrid scroll shifts the ledger with the core's cells" {
    // The ledger follows the cells even though the frontend will not shift a
    // partial-width region; the flush then regenerates every row and rewrites
    // it, so the sum invariant still holds.
    var grid_buf: GridBuf = .{};
    defer grid_buf.deinit(std.testing.allocator);
    try grid_buf.resize(std.testing.allocator, 4, 4);
    @memcpy(grid_buf.vertex_row_counts, &[_]usize{ 10, 20, 30, 40 });
    grid_buf.surface_vertex_count = 100;

    grid_buf.scroll(0, 4, 1, 3, 1, 0, .vacated_band);
    try std.testing.expectEqualSlices(usize, &.{ 20, 30, 40, 0 }, grid_buf.vertex_row_counts);
    try std.testing.expectEqual(@as(usize, 90), grid_buf.surface_vertex_count);
}

fn overflowScrollFixture(grid: *Grid) !void {
    try grid.resizeGrid(1, 4, 4);
    try grid.putCellGridCluster(1, 1, 0, 'a', 0, &.{0x0301});
    try grid.putCellGridCluster(1, 2, 3, 'b', 0, &.{0x0302});
}

test "scrollOverflow moves clusters down on a negative delta" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try overflowScrollFixture(&grid);

    grid.scrollOverflow(1, 0, 4, 0, 4, -1);
    try std.testing.expectEqualSlices(u32, &.{0x0301}, grid.getOverflow(1, 2, 0).?);
    try std.testing.expectEqualSlices(u32, &.{0x0302}, grid.getOverflow(1, 3, 3).?);
    try std.testing.expectEqual(@as(usize, 2), grid.overflowCountForGrid(1));
}

test "scrollOverflow leaves clusters outside the column range in place" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try overflowScrollFixture(&grid);

    grid.scrollOverflow(1, 0, 4, 0, 2, 1);
    try std.testing.expectEqualSlices(u32, &.{0x0301}, grid.getOverflow(1, 0, 0).?);
    try std.testing.expectEqualSlices(u32, &.{0x0302}, grid.getOverflow(1, 2, 3).?);
    try std.testing.expectEqual(@as(usize, 2), grid.overflowCountForGrid(1));
}

test "scrollOverflow by the region height clears every cluster in it" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try overflowScrollFixture(&grid);

    grid.scrollOverflow(1, 0, 4, 0, 4, 4);
    try std.testing.expectEqual(@as(usize, 0), grid.overflowCountForGrid(1));
    try std.testing.expectEqual(@as(usize, 0), grid.cell_overflow.count());
}

test "shrinking a grid under the cursor invalidates it" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resizeGrid(1, 4, 4);
    try grid.resizeGrid(2, 4, 4);

    // In bounds after the shrink: the cursor stays valid where it was.
    grid.setCursor(2, 1, 1);
    try grid.resizeGrid(2, 2, 2);
    try std.testing.expect(grid.cursor_valid);
    try std.testing.expectEqual(@as(u32, 1), grid.cursor_row);

    // Outside the new shape: Neovim keeps its cursor inside the grid, so a
    // grid_cursor_goto to a different cell follows; until then there is none.
    grid.setCursor(2, 1, 1);
    const rev = grid.cursor_rev;
    try grid.resizeGrid(2, 1, 2);
    try std.testing.expect(!grid.cursor_valid);
    try std.testing.expect(grid.cursor_rev != rev);

    grid.setCursor(1, 3, 3);
    try grid.resizeGrid(1, 4, 3);
    try std.testing.expect(!grid.cursor_valid);
}

test "viewport metadata ignores unknown grids, except margins" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();

    try grid.resizeGrid(1, 2, 2);
    try grid.setViewport(99, 7, 1, 2, 3, 4, 5, 6);
    try grid.setViewportMargins(99, 1, 1, 1, 1);
    try std.testing.expectEqual(@as(usize, 0), grid.viewport.count());
    // Margins are the exception: Neovim announces a window's margins before the
    // grid_resize that creates it, and never resends them, so they are kept
    // against the grid's arrival. They read as nothing until it does.
    try std.testing.expectEqual(@as(usize, 1), grid.viewport_margins.count());
    try std.testing.expectEqual(@as(u32, 0), grid.getViewportMargins(99).top);

    try grid.resizeGrid(99, 1, 1);
    // Now that the grid exists, what was announced earlier takes effect.
    try std.testing.expectEqual(@as(u32, 1), grid.getViewportMargins(99).top);
    try grid.setViewport(99, 7, 1, 2, 3, 4, 5, 6);
    try grid.setViewportMargins(99, 1, 1, 1, 1);
    try std.testing.expectEqual(@as(usize, 1), grid.viewport.count());
    try std.testing.expectEqual(@as(usize, 1), grid.viewport_margins.count());
}

test "zero-column subgrid defers submitted vertex row ledger" {
    var grid_buf: GridBuf = .{};
    defer grid_buf.deinit(std.testing.allocator);

    try grid_buf.resize(std.testing.allocator, MAX_GRID_ROWS, 0);
    try std.testing.expectEqual(@as(usize, 0), grid_buf.vertex_row_counts.len);
    try std.testing.expectEqual(@as(usize, 0), grid_buf.dirty_rows.bit_length);

    try grid_buf.resize(std.testing.allocator, 0, MAX_GRID_COLS);
    try std.testing.expectEqual(@as(usize, 0), grid_buf.vertex_row_counts.len);
    try std.testing.expectEqual(@as(usize, 0), grid_buf.dirty_rows.bit_length);

    try grid_buf.resize(std.testing.allocator, 4, 1);
    try std.testing.expectEqual(@as(usize, 4), grid_buf.vertex_row_counts.len);
    try std.testing.expectEqual(@as(usize, 4), grid_buf.dirty_rows.bit_length);
    try std.testing.expectEqualSlices(usize, &.{ 0, 0, 0, 0 }, grid_buf.vertex_row_counts);
}

test "cluster storage rejects more than fifteen trailing scalars atomically" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resizeGrid(1, 1, 1);
    grid.putCellGrid(1, 0, 0, 'A', 7);

    const extras = [_]u32{0x0300} ** 16;
    try std.testing.expectError(error.CellClusterTooLong, OverflowExtras.fromSlice(&extras));
    try std.testing.expectError(
        error.CellClusterTooLong,
        grid.putCellGridCluster(1, 0, 0, 'B', 9, &extras),
    );
    try std.testing.expectEqual(Cell{ .cp = 'A', .hl = 7 }, grid.getCellGrid(1, 0, 0));
    try std.testing.expect(grid.getOverflow(1, 0, 0) == null);

    try std.testing.expect(cellOverflowInsertFits(MAX_CELL_OVERFLOW_ENTRIES - 1, true));
    try std.testing.expect(!cellOverflowInsertFits(MAX_CELL_OVERFLOW_ENTRIES, true));
    // Replacing an existing key does not grow the bounded map.
    try std.testing.expect(cellOverflowInsertFits(MAX_CELL_OVERFLOW_ENTRIES, false));
}

test "synthetic external visibility advances glyph working set revision" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();

    const initial = grid.glyph_working_set_rev;
    try grid.putSyntheticExternal(POPUPMENU_GRID_ID, .{ .win = 1, .start_row = 2, .start_col = 3 });
    try std.testing.expectEqual(initial +% 1, grid.glyph_working_set_rev);

    // Position-only updates do not change which glyphs are visible.
    try grid.putSyntheticExternal(POPUPMENU_GRID_ID, .{ .win = 1, .start_row = 4, .start_col = 5 });
    try std.testing.expectEqual(initial +% 1, grid.glyph_working_set_rev);

    try std.testing.expect(grid.removeSyntheticExternal(POPUPMENU_GRID_ID));
    try std.testing.expectEqual(initial +% 2, grid.glyph_working_set_rev);
    try std.testing.expect(!grid.removeSyntheticExternal(POPUPMENU_GRID_ID));
    try std.testing.expectEqual(initial +% 2, grid.glyph_working_set_rev);
}

test "scroll notification overflow retains main provenance across pending overwrite" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();

    try grid.resizeGrid(1, 3, 3);
    var grid_id: i64 = 2;
    while (grid_id <= 18) : (grid_id += 1) {
        try grid.resizeGrid(grid_id, 3, 3);
        try grid.setWinPos(grid_id, grid_id, 0, 0);
    }

    // Fill the fixed prefix with sixteen subgrids, then place main beyond it.
    grid_id = 2;
    while (grid_id <= 17) : (grid_id += 1) {
        grid.scrollGrid(grid_id, 0, 3, 0, 3, 1, 0);
    }
    try std.testing.expectEqual(@as(u8, 16), grid.scrolled_grid_count);
    try std.testing.expect(!grid.scrolled_grid_overflow);

    grid.scrollGrid(1, 0, 3, 0, 3, 1, 0);
    grid.scrollGrid(18, 0, 3, 0, 3, 1, 0);
    try std.testing.expect(grid.scrolled_grid_overflow);
    try std.testing.expect(grid.main_buf.scroll_notify_pending);
    try std.testing.expect(grid.sub_grids.get(18).?.scroll_notify_pending);

    // A pre-dispatch retry discards row-shift state but must retain offset
    // notification provenance independently.
    var sg_it = grid.sub_grids.valueIterator();
    while (sg_it.next()) |sg| sg.clearScrollState();
    try std.testing.expect(grid.main_buf.scroll_notify_pending);
    try std.testing.expect(grid.sub_grids.get(18).?.scroll_notify_pending);

    grid.clearScrolledGrids();
    try std.testing.expect(!grid.main_buf.scroll_notify_pending);
    try std.testing.expect(!grid.sub_grids.get(18).?.scroll_notify_pending);
}

test "a grid destroyed after its scroll leaves no scroll notification" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();

    try grid.resizeGrid(1, 3, 3);
    try grid.resizeGrid(2, 3, 3);
    try grid.setWinPos(2, 1000, 0, 0);
    try grid.resizeGrid(3, 3, 3);
    try grid.setWinPos(3, 1001, 0, 0);
    grid.scrollGrid(2, 0, 3, 0, 3, 1, 0);
    grid.scrollGrid(3, 0, 3, 0, 3, 1, 0);

    try grid.destroyGrid(2);
    try std.testing.expectEqual(@as(u8, 1), grid.scrolled_grid_count);
    try std.testing.expectEqual(@as(i64, 3), grid.scrolled_grid_ids[0]);
}

test "a destroy that cannot queue its notification keeps the grid" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var grid = Grid.init(failing.allocator());
    defer grid.deinit();
    try grid.resizeGrid(1, 2, 2);
    try grid.resizeGrid(2, 2, 2);
    try grid.setWinPos(2, 1000, 0, 0);

    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, grid.destroyGrid(2));
    try std.testing.expect(grid.sub_grids.contains(2));
    try std.testing.expect(grid.win_pos.contains(2));

    failing.fail_index = std.math.maxInt(usize);
    try grid.destroyGrid(2);
    try std.testing.expect(!grid.sub_grids.contains(2));
    try std.testing.expectEqualSlices(i64, &.{2}, grid.destroyed_pending.items);
}

test "a refused send owes its rows back on top of later changes, a commit drops them" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resizeGrid(1, 4, 3);
    try grid.resizeGrid(2, 4, 3);
    grid.main_buf.clearDirtyContent();
    const sg = grid.sub_grids.getPtr(2).?;
    sg.clearDirtyContent();

    sg.markDirtyRow(1);
    sg.consumeDirtyForSend(false);
    try std.testing.expect(!sg.anyDirty());
    sg.markDirtyRow(3);
    grid.returnOwed();
    try std.testing.expect(sg.dirty);
    try std.testing.expect(sg.isRowDirty(1));
    try std.testing.expect(sg.isRowDirty(3));
    try std.testing.expect(!sg.isRowDirty(0));
    try std.testing.expect(!sg.dirty_all);

    sg.consumeDirtyForSend(false);
    grid.commitOwed();
    grid.returnOwed();
    try std.testing.expect(!sg.anyDirty());
    try std.testing.expect(!sg.dirty);

    // A pass that regenerated every row owes every row.
    sg.markDirtyRow(2);
    sg.consumeDirtyForSend(true);
    grid.returnOwed();
    try std.testing.expect(sg.dirty);
    try std.testing.expect(sg.dirty_all);

    // A resize inside the bracket: the owed rows no longer line up with the
    // new shape, so a refusal owes the whole grid, not the rebuilt-empty bits.
    sg.clearDirtyContent();
    sg.markDirtyRow(1);
    sg.consumeDirtyForSend(false);
    try grid.resizeGrid(2, 5, 3);
    try std.testing.expect(sg.owed_all);
    sg.clearDirtyContent();
    grid.returnOwed();
    try std.testing.expect(sg.dirty);
    try std.testing.expect(sg.dirty_all);
    sg.consumeDirtyForSend(false);
    try std.testing.expect(sg.owed_all);
    grid.commitOwed();
}

test "scrollOverflow drops the cluster a partial shift scrolls off the region" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try overflowScrollFixture(&grid);
    try grid.putCellGridCluster(1, 3, 2, 'c', 0, &.{0x0303});
    try std.testing.expectEqual(@as(usize, 3), grid.overflowCountForGrid(1));

    // Shift 1 of a 4-row region: row 3 leaves through the bottom edge.
    grid.scrollOverflow(1, 0, 4, 0, 4, -1);
    try std.testing.expectEqual(@as(usize, 2), grid.overflowCountForGrid(1));
    try std.testing.expect(grid.getOverflow(1, 3, 2) == null);
    try std.testing.expect(grid.getOverflow(1, 4, 2) == null);
    try std.testing.expectEqualSlices(u32, &.{0x0301}, grid.getOverflow(1, 2, 0).?);
    try std.testing.expectEqualSlices(u32, &.{0x0302}, grid.getOverflow(1, 3, 3).?);

    // Shift 3 on the opposite delta: row 2 leaves through the top edge.
    grid.scrollOverflow(1, 0, 4, 0, 4, 3);
    try std.testing.expectEqual(@as(usize, 1), grid.overflowCountForGrid(1));
    try std.testing.expect(grid.getOverflow(1, 2, 0) == null);
    try std.testing.expectEqualSlices(u32, &.{0x0302}, grid.getOverflow(1, 0, 3).?);
}

test "win_viewport: a delta of exactly the window height is a scroll, one more is a jump" {
    // :help ui-events, win_viewport: scroll_delta "contains how much the top
    // line of a window moved since win_viewport was last emitted ... When
    // scrolling more than a full screen it is an approximate value." Exactly
    // one screen is still an exact movement to smooth; past it is a jump that
    // restarts the running total.
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resizeGrid(1, 10, 8);

    try grid.setViewport(1, 1000, 0, 10, 0, 0, 100, 3);
    try grid.setViewport(1, 1000, 10, 20, 10, 0, 100, 10);
    try std.testing.expectEqual(@as(i64, 13), grid.viewport.get(1).?.uncovered_scroll_rows);

    try grid.setViewport(1, 1000, 21, 31, 21, 0, 100, 11);
    try std.testing.expectEqual(@as(i64, 0), grid.viewport.get(1).?.uncovered_scroll_rows);

    try grid.setViewport(1, 1000, 11, 21, 11, 0, 100, -10);
    try std.testing.expectEqual(@as(i64, -10), grid.takeUncoveredScrollRows(1));
    try grid.setViewport(1, 1000, 0, 10, 0, 0, 100, -11);
    try std.testing.expectEqual(@as(i64, 0), grid.takeUncoveredScrollRows(1));
}

test "every status channel stores, replaces and dirties independently" {
    // showmode, showcmd and ruler used to be three copies of the same code.
    // Now they share one path indexed by channel, so the thing worth pinning
    // is that they still do not bleed into each other.
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();

    for (StatusChannel.all) |channel| {
        try std.testing.expect(!grid.message_state.status_dirty[channel.index()]);
        try std.testing.expectEqual(@as(usize, 0), grid.message_state.status_content[channel.index()].items.len);
    }

    try grid.setMsgStatus(.showcmd, &.{.{ .hl_id = 7, .text = "3d" }});

    // Only the written channel is touched.
    for (StatusChannel.all) |channel| {
        const expected_len: usize = if (channel == .showcmd) 1 else 0;
        try std.testing.expectEqual(expected_len, grid.message_state.status_content[channel.index()].items.len);
        try std.testing.expectEqual(channel == .showcmd, grid.message_state.status_dirty[channel.index()]);
    }
    const stored = grid.message_state.status_content[StatusChannel.showcmd.index()].items[0];
    try std.testing.expectEqual(@as(u32, 7), stored.hl_id);
    try std.testing.expectEqualStrings("3d", stored.text);

    // The text is owned, not borrowed: a second write must free the first.
    try grid.setMsgStatus(.showcmd, &.{ .{ .hl_id = 1, .text = "-- INSERT --" }, .{ .hl_id = 2, .text = "!" } });
    try std.testing.expectEqual(@as(usize, 2), grid.message_state.status_content[StatusChannel.showcmd.index()].items.len);
    try std.testing.expectEqualStrings("-- INSERT --", grid.message_state.status_content[StatusChannel.showcmd.index()].items[0].text);

    // An empty write clears the channel, which is how mode-exit blanks showmode.
    try grid.setMsgStatus(.showcmd, &.{});
    try std.testing.expectEqual(@as(usize, 0), grid.message_state.status_content[StatusChannel.showcmd.index()].items.len);

    // Every channel is reachable and lands in its own slot.
    for (StatusChannel.all) |channel| {
        try grid.setMsgStatus(channel, &.{.{ .hl_id = 0, .text = @tagName(channel) }});
    }
    for (StatusChannel.all) |channel| {
        try std.testing.expectEqualStrings(@tagName(channel), grid.message_state.status_content[channel.index()].items[0].text);
    }
}

test "scrollShift takes the magnitude and treats minInt as clearing the region" {
    // Written out three times before: GridBuf.scroll, Grid.scroll and
    // Grid.scrollOverflow. The minInt arm is the reason it is not just @abs --
    // negating minInt overflows, so it saturates to the region height, which
    // every caller then reads as "shift >= height, clear the whole region".
    const height: u32 = 10;

    try std.testing.expectEqual(@as(u32, 3), scrollShift(3, height));
    try std.testing.expectEqual(@as(u32, 3), scrollShift(-3, height));
    try std.testing.expectEqual(@as(u32, 0), scrollShift(0, height));

    // At and beyond the height the callers take their clear-everything branch;
    // the magnitude is still reported faithfully rather than clamped.
    try std.testing.expectEqual(height, scrollShift(10, height));
    try std.testing.expectEqual(@as(u32, 11), scrollShift(11, height));
    try std.testing.expectEqual(@as(u32, 11), scrollShift(-11, height));

    // minInt cannot be negated, so it reports the height -- the smallest value
    // that still trips every caller's `shift >= height` test.
    try std.testing.expectEqual(height, scrollShift(std.math.minInt(i32), height));
    // maxInt is representable and must come back unchanged, not saturated.
    try std.testing.expectEqual(@as(u32, std.math.maxInt(i32)), scrollShift(std.math.maxInt(i32), height));
    // minInt + 1 is the largest negative that CAN be negated: it must not be
    // confused with minInt and collapsed to the height.
    try std.testing.expectEqual(@as(u32, std.math.maxInt(i32)), scrollShift(std.math.minInt(i32) + 1, height));

    // A zero-height region: minInt still reports the height, which is 0, and
    // `shift >= height` holds, so callers clear nothing and return.
    try std.testing.expectEqual(@as(u32, 0), scrollShift(std.math.minInt(i32), 0));
}

test "scrollCells shifts a rect and blanks what it vacates" {
    // The cell-shifting core was written out twice, in GridBuf.scroll and
    // Grid.scroll, character for character including the offset expression.
    // Only the cells are shared: dirty marking and the vertex-row ledger stay
    // with each caller because their contracts genuinely differ -- the main
    // grid is excluded from the frontend's row-slot remap and must repaint the
    // whole region, the sub-grid path is not and repaints only the vacated band.
    const cols: u32 = 4;
    const rows: u32 = 4;
    const blank: Cell = .{ .cp = ' ', .hl = 0 };

    // Distinct content per cell so a shifted row is traceable to its source.
    var cells: [16]Cell = undefined;
    const seed = struct {
        fn f(buf: []Cell) void {
            for (buf, 0..) |*c, i| c.* = .{ .cp = @intCast('a' + i), .hl = @intCast(i) };
        }
    }.f;

    // Scroll up by one over the whole grid: row r takes row r+1, last is blank.
    seed(&cells);
    scrollCells(&cells, cols, 0, rows, 0, cols, 1, blank);
    for (0..3) |r| {
        for (0..cols) |c| {
            try std.testing.expectEqual(@as(u32, @intCast('a' + (r + 1) * cols + c)), cells[r * cols + c].cp);
        }
    }
    for (0..cols) |c| try std.testing.expectEqual(blank, cells[3 * cols + c]);

    // Scroll down by one: row r takes row r-1, first is blank.
    seed(&cells);
    scrollCells(&cells, cols, 0, rows, 0, cols, -1, blank);
    for (1..4) |r| {
        for (0..cols) |c| {
            try std.testing.expectEqual(@as(u32, @intCast('a' + (r - 1) * cols + c)), cells[r * cols + c].cp);
        }
    }
    for (0..cols) |c| try std.testing.expectEqual(blank, cells[c]);

    // A shift at or past the region height blanks the region outright.
    seed(&cells);
    scrollCells(&cells, cols, 1, 3, 0, cols, 2, blank);
    for (0..cols) |c| {
        // Rows outside [1,3) are untouched.
        try std.testing.expectEqual(@as(u32, @intCast('a' + c)), cells[c].cp);
        try std.testing.expectEqual(@as(u32, @intCast('a' + 3 * cols + c)), cells[3 * cols + c].cp);
        try std.testing.expectEqual(blank, cells[1 * cols + c]);
        try std.testing.expectEqual(blank, cells[2 * cols + c]);
    }

    // A column sub-range must leave the columns outside it alone -- this is
    // what the `left`/`right` half of the offset expression is for.
    seed(&cells);
    scrollCells(&cells, cols, 0, rows, 1, 3, 1, blank);
    for (0..rows) |r| {
        try std.testing.expectEqual(@as(u32, @intCast('a' + r * cols)), cells[r * cols].cp);
        try std.testing.expectEqual(@as(u32, @intCast('a' + r * cols + 3)), cells[r * cols + 3].cp);
    }
    try std.testing.expectEqual(@as(u32, @intCast('a' + 1 * cols + 1)), cells[0 * cols + 1].cp);
    try std.testing.expectEqual(blank, cells[3 * cols + 1]);
    try std.testing.expectEqual(blank, cells[3 * cols + 2]);

    // minInt is the caller's "clear everything" signal and must not be negated.
    seed(&cells);
    scrollCells(&cells, cols, 0, rows, 0, cols, std.math.minInt(i32), blank);
    for (cells) |cell| try std.testing.expectEqual(blank, cell);
}

test "GridBuf markAllDirty reports every row dirty without setting bits" {
    const alloc = std.testing.allocator;
    var buf: GridBuf = .{};
    defer buf.deinit(alloc);
    try buf.resize(alloc, 4, 8);

    buf.clearDirtyContent();
    try std.testing.expect(!buf.isRowDirty(0));
    try std.testing.expect(!buf.anyDirty());

    buf.markAllDirty();
    try std.testing.expect(buf.dirty_all);
    // O(1): the bitset itself is not touched by markAllDirty.
    try std.testing.expectEqual(@as(usize, 0), buf.dirty_rows.count());
    var r: u32 = 0;
    while (r < buf.rows) : (r += 1) try std.testing.expect(buf.isRowDirty(r));
    try std.testing.expect(buf.anyDirty());
    try std.testing.expect(!buf.isRowDirty(buf.rows));
}

test "GridBuf markDirtyRow is a no-op while dirty_all dominates" {
    const alloc = std.testing.allocator;
    var buf: GridBuf = .{};
    defer buf.deinit(alloc);
    try buf.resize(alloc, 3, 3);

    buf.clearDirtyContent();
    buf.markAllDirty();
    buf.markDirtyRow(1);
    try std.testing.expectEqual(@as(usize, 0), buf.dirty_rows.count());

    buf.clearDirtyContent();
    buf.markDirtyRow(1);
    try std.testing.expect(!buf.isRowDirty(0));
    try std.testing.expect(buf.isRowDirty(1));
    try std.testing.expect(!buf.isRowDirty(2));
    try std.testing.expect(buf.anyDirty());
}

test "GridBuf markDirtyRect clamps to rows and respects dirty_all" {
    const alloc = std.testing.allocator;
    var buf: GridBuf = .{};
    defer buf.deinit(alloc);
    try buf.resize(alloc, 4, 4);

    buf.clearDirtyContent();
    buf.markDirtyRect(1, 99);
    try std.testing.expect(!buf.isRowDirty(0));
    try std.testing.expect(buf.isRowDirty(1));
    try std.testing.expect(buf.isRowDirty(3));

    buf.clearDirtyContent();
    buf.markDirtyRect(2, 2); // empty range
    try std.testing.expect(!buf.anyDirty());
}

test "GridBuf zero-cell shape has no bitset but still answers isRowDirty" {
    const alloc = std.testing.allocator;
    var buf: GridBuf = .{};
    defer buf.deinit(alloc);
    // cols == 0 keeps the bitset unallocated (see GridBuf.resize).
    try buf.resize(alloc, 5, 0);
    try std.testing.expectEqual(@as(usize, 0), buf.dirty_rows.bit_length);
    // resize() marks it dirty; with no bitset that can only be dirty_all.
    try std.testing.expect(buf.isRowDirty(0));
    buf.clearDirtyContent();
    try std.testing.expect(!buf.isRowDirty(0));
    buf.markDirtyRow(0); // must not crash on the empty bitset
    try std.testing.expect(!buf.isRowDirty(0));
}

test "bufFor returns the main buffer for grid 1 and the sub-grid otherwise" {
    const alloc = std.testing.allocator;
    var grid = Grid.init(alloc);
    defer grid.deinit();
    try grid.resize(4, 8);
    try grid.resizeGrid(2, 3, 5);

    const main = grid.bufFor(1).?;
    try std.testing.expectEqual(&grid.main_buf, main);
    try std.testing.expectEqual(@as(u32, 4), main.rows);
    try std.testing.expectEqual(@as(u32, 8), main.cols);
    try std.testing.expectEqual(grid.rows, main.rows);
    try std.testing.expectEqual(grid.cols, main.cols);

    const sub = grid.bufFor(2).?;
    try std.testing.expectEqual(@as(u32, 3), sub.rows);
    try std.testing.expectEqual(@as(u32, 5), sub.cols);
    try std.testing.expect(sub != main);

    try std.testing.expect(grid.sub_grids.getPtr(1) == null);
    try std.testing.expect(grid.bufFor(999) == null);
}

test "main grid cells and dirty state live in main_buf" {
    const alloc = std.testing.allocator;
    var grid = Grid.init(alloc);
    defer grid.deinit();
    try grid.resize(3, 3);

    grid.clearDirty();
    try std.testing.expect(!grid.main_buf.dirty_all);
    try std.testing.expect(!grid.main_buf.isRowDirty(1));

    grid.putCell(1, 2, 'X', 7);
    try std.testing.expect(grid.main_buf.isRowDirty(1));
    try std.testing.expect(!grid.main_buf.isRowDirty(0));
    try std.testing.expectEqual(@as(u32, 'X'), grid.getCell(1, 2).cp);
    try std.testing.expectEqual(@as(u32, 7), grid.getCell(1, 2).hl);
    try std.testing.expectEqual(@as(u32, 'X'), grid.main_buf.cells[1 * 3 + 2].cp);

    grid.markAllDirty();
    try std.testing.expect(grid.main_buf.dirty_all);
}

test "a sub-grid accumulates same-region scrolls in one batch instead of blocking" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resize(20, 40);
    try grid.resizeGrid(2, 20, 40);
    try grid.setWinPos(2, 100, 0, 0);
    // Committed: a grid resized in the scrolling batch gets no shift.
    grid.sub_grids.getPtr(2).?.clearScrollState();

    // Two scrolls of the same region in one batch: the frontend shifts once by
    // the total, so blocking here would regenerate the whole grid — dozens of
    // times a second under a held key.
    grid.scrollGrid(2, 0, 20, 0, 40, 1, 0);
    grid.scrollGrid(2, 0, 20, 0, 40, 1, 0);
    const sg = grid.sub_grids.getPtr(2).?;
    try std.testing.expect(!sg.scroll_fast_path_blocked);
    try std.testing.expectEqual(@as(i32, 2), sg.last_scroll_op.?.rows);
    try std.testing.expectEqual(@as(u32, 0), sg.last_scroll_op.?.top);
    try std.testing.expectEqual(@as(u32, 20), sg.last_scroll_op.?.bot);

    // Opposite directions cancel the same way the frontend's shift would.
    grid.scrollGrid(2, 0, 20, 0, 40, -1, 0);
    try std.testing.expect(!sg.scroll_fast_path_blocked);
    try std.testing.expectEqual(@as(i32, 1), sg.last_scroll_op.?.rows);

    // A different region cannot be described by one shift, so it still blocks.
    grid.scrollGrid(2, 2, 10, 0, 40, 1, 0);
    try std.testing.expect(sg.scroll_fast_path_blocked);
}

test "an accumulated sub-grid scroll carries its dirty marks with the content" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resize(10, 8);
    try grid.resizeGrid(2, 10, 8);
    try grid.setWinPos(2, 100, 0, 0);
    const sg = grid.sub_grids.getPtr(2).?;
    sg.clearDirtyContent();

    // One row off the top: row 9 is vacated and owed a regeneration.
    grid.scrollGrid(2, 0, 10, 0, 8, 1, 0);
    try std.testing.expect(sg.isRowDirty(9));

    // A second scroll accumulates, and the first one's vacated mark has to move
    // up with the content or the now-blank row is never regenerated.
    grid.scrollGrid(2, 0, 10, 0, 8, 1, 0);
    try std.testing.expectEqual(@as(i32, 2), sg.last_scroll_op.?.rows);
    try std.testing.expect(sg.isRowDirty(8));
    try std.testing.expect(sg.isRowDirty(9));
    try std.testing.expect(!sg.isRowDirty(0));
    try std.testing.expect(!sg.isRowDirty(7));
}

test "a session reset drops the destroys owed to the old session" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resize(10, 8);
    try grid.resizeGrid(2, 4, 8);

    // Still owed, because the flush carrying it never committed.
    try grid.destroyGrid(2);
    try std.testing.expectEqualSlices(i64, &.{2}, grid.destroyed_pending.items);

    grid.resetForNewSession();
    try std.testing.expectEqual(@as(usize, 0), grid.destroyed_pending.items.len);
}

test "repositioning a float keeps its vertex ledger; leaving an external window drops it" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resize(10, 8);
    try grid.resizeGrid(2, 2, 4);
    try grid.setWinFloatPos(2, 1002, 0, 0, 50, 0, 1, true);
    const sg = grid.sub_grids.getPtr(2).?;
    sg.vertex_row_ledger_valid = true;
    sg.surface_vertex_count = 6;
    grid.subgrid_surface_vertex_count = 6;

    // Same surface: the frontend keeps the rows, so the ledger still counts them.
    try grid.setWinFloatPos(2, 1002, 3, 2, 50, 0, 1, true);
    try std.testing.expect(sg.vertex_row_ledger_valid);
    try std.testing.expectEqual(@as(usize, 6), sg.surface_vertex_count);
    try std.testing.expectEqual(@as(usize, 6), grid.subgrid_surface_vertex_count);

    try grid.putSyntheticExternal(2, .{ .win = 1002, .start_row = 0, .start_col = 0 });
    // As the external window's own rows would have re-validated it.
    sg.vertex_row_ledger_valid = true;
    sg.surface_vertex_count = 6;
    grid.subgrid_surface_vertex_count = 6;
    try grid.setWinFloatPos(2, 1002, 3, 2, 50, 0, 1, true);
    try std.testing.expect(!sg.vertex_row_ledger_valid);
    try std.testing.expectEqual(@as(usize, 0), grid.subgrid_surface_vertex_count);
}

test "a session reset shows a cursor the old session's busy_start hid" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    // What busy_start writes; its busy_stop was lost with the old session.
    grid.cursor_visible = false;
    try grid.resize(4, 4);
    grid.main_buf.clearDirtyContent();

    grid.resetForNewSession();
    try std.testing.expect(grid.cursor_visible);
    // dirty_all implies dirty: the first flush must see grid 1 as owing rows
    // through either predicate.
    try std.testing.expect(grid.main_buf.dirty_all);
    try std.testing.expect(grid.main_buf.dirty);
}

test "destroying an external grid owes the main viewport no repaint" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resize(10, 8);

    // A split the MAIN window places: the pixels its removal exposes are the
    // frontend's, from the layout it publishes, so the root rows stay clean.
    // (It was the last layer, which also flips every main row's
    // skip_default_bg; the flush regenerates those, see
    // regenerateRootsWhoseDefaultBgRuleFlipped.)
    try grid.resizeGrid(2, 4, 8);
    try grid.setWinPos(2, 101, 0, 0);
    grid.main_buf.dirty_all = false;
    if (grid.main_buf.dirty_rows.bit_length != 0) grid.main_buf.dirty_rows.unsetAll();
    try grid.destroyGrid(2);
    try std.testing.expect(!grid.main_buf.dirty_all);
    try std.testing.expect(!grid.main_buf.dirty_rows.isSet(0));
    try std.testing.expect(!grid.main_buf.dirty_rows.isSet(3));

    // An external grid is its own surface and was never placed in the main
    // viewport, so closing it owes nothing there.
    try grid.resizeGrid(3, 4, 8);
    try std.testing.expect(try grid.setWinExternalPos(3, 42));
    try std.testing.expect(!grid.win_pos.contains(3));
    grid.main_buf.dirty_all = false;
    try grid.destroyGrid(3);
    try std.testing.expect(!grid.main_buf.dirty_all);
}

test "a float whose float anchor closes stays where it was on the anchor's surface" {
    // Closing a floating window skips win_comp_pos (window.c win_close,
    // `if (!was_floating)`), so Neovim sends no win_float_pos for a float
    // anchored to it and keeps drawing it where it was. Its anchor_grid must
    // not keep naming the destroyed grid, or the chain stops resolving.
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resize(20, 40);
    try grid.resizeGrid(2, 6, 20);
    try grid.setWinFloatPos(2, 42, 3, 4, 50, 0, 1, true);
    try grid.resizeGrid(5, 2, 8);
    try grid.setWinFloatPos(5, 45, 4, 6, 60, 0, 2, true);

    try grid.destroyGrid(2);

    try std.testing.expectEqual(@as(?i64, 1), grid.surfaceForGrid(5));
    const p = grid.win_pos.get(5).?;
    try std.testing.expectEqual(@as(i64, 1), p.anchor_grid);
    try std.testing.expectEqual(@as(u32, 4), p.row);
    try std.testing.expectEqual(@as(u32, 6), p.col);
}

test "a float in an external window turned split owes no root rows anywhere" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resize(20, 40);
    // External window 3 (never placed, origin row 0) hosting float 4 on rows 2..4.
    try grid.resizeGrid(3, 10, 40);
    try std.testing.expect(try grid.setWinExternalPos(3, 43));
    try grid.resizeGrid(4, 3, 10);
    try grid.setWinFloatPos(4, 44, 2, 1, 50, 0, 3, true);

    grid.main_buf.dirty_all = false;
    grid.main_buf.dirty_rows.unsetAll();
    const ext = grid.sub_grids.getPtr(3).?;
    ext.dirty_all = false;
    ext.dirty_rows.unsetAll();

    // `:wincmd J` on the float: Neovim sends win_pos for it with no close.
    try grid.setWinPos(4, 44, 12, 0);

    // The pixels it left are on window 3, which repaints them from the
    // layout it publishes; window 3's rows did not change.
    try std.testing.expect(!ext.isRowDirty(2));
    try std.testing.expect(!ext.isRowDirty(4));
    // Grid 1's rows 2..4 never held it.
    try std.testing.expect(!grid.main_buf.isRowDirty(2));
}

test "markSurfaceDirty dirties one surface's grids and leaves the others" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resize(20, 40);
    // External window 3 hosting float 4; split 2 on the main surface.
    try grid.resizeGrid(3, 10, 40);
    try std.testing.expect(try grid.setWinExternalPos(3, 43));
    try grid.resizeGrid(4, 3, 10);
    try grid.setWinFloatPos(4, 44, 2, 1, 50, 0, 3, true);
    try grid.resizeGrid(2, 10, 40);
    try grid.setWinPos(2, 102, 0, 0);

    grid.main_buf.dirty_all = false;
    grid.main_buf.dirty_rows.unsetAll();
    var it = grid.sub_grids.valueIterator();
    while (it.next()) |sg| {
        sg.dirty_all = false;
        sg.dirty_rows.unsetAll();
    }

    grid.markSurfaceDirty(3);
    try std.testing.expect(grid.sub_grids.get(3).?.dirty_all);
    try std.testing.expect(grid.sub_grids.get(4).?.dirty_all);
    try std.testing.expect(!grid.sub_grids.get(2).?.dirty_all);
    try std.testing.expect(!grid.main_buf.dirty_all);

    grid.markSurfaceDirty(1);
    try std.testing.expect(grid.main_buf.dirty_all);
    try std.testing.expect(grid.sub_grids.get(2).?.dirty_all);
}

test "typing in a main-surface split leaves the root rows alone" {
    // A split is its own layer and repaints its own band on both frontends;
    // grid 1 holds none of its cells. Dirtying the root row under every
    // changed cell regenerated that row, and every layer crossing it, on each
    // keystroke. A clear still dirties the band itself.
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resize(20, 40);
    try grid.resizeGrid(2, 10, 40);
    try grid.setWinPos(2, 102, 0, 0);
    grid.main_buf.dirty_all = false;
    grid.main_buf.dirty_rows.unsetAll();

    grid.putCellGrid(2, 3, 5, 'x', 0);
    grid.markDirtyCellGrid(2, 4, 5);

    try std.testing.expect(!grid.main_buf.isRowDirty(3));
    try std.testing.expect(!grid.main_buf.isRowDirty(4));
    const sg = grid.sub_grids.get(2).?;
    try std.testing.expect(sg.isRowDirty(3));
    try std.testing.expect(sg.isRowDirty(4));
}

test "typing or scrolling in a float an external window hosts leaves its root rows alone" {
    // The external root is a surface like grid 1: the float is its own layer
    // there too, so its edits and scrolls owe the root's rows nothing.
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resize(20, 40);
    try grid.resizeGrid(3, 10, 40);
    try std.testing.expect(try grid.setWinExternalPos(3, 43));
    try grid.resizeGrid(4, 3, 10);
    try grid.setWinFloatPos(4, 44, 2, 1, 50, 0, 3, true);
    const ext = grid.sub_grids.getPtr(3).?;
    ext.dirty = false;
    ext.dirty_all = false;
    ext.dirty_rows.unsetAll();

    grid.putCellGrid(4, 1, 2, 'x', 0);
    grid.markDirtyCellGrid(4, 2, 2);
    grid.scrollGrid(4, 0, 3, 0, 10, 1, 0);

    try std.testing.expect(!ext.dirty);
    var r: u32 = 0;
    while (r < 10) : (r += 1) try std.testing.expect(!ext.isRowDirty(r));
    try std.testing.expect(grid.sub_grids.get(4).?.isRowDirty(1));
}

test "closing, resizing or placing a main-surface layer owes no root rows" {
    // The pixels a layer's placement change exposes are the frontend's: it
    // compares the layouts it publishes. Regenerating the root rows under the
    // layer would rebuild vertices that did not change.
    const ROWS: u32 = 20;
    const COLS: u32 = 40;
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resize(ROWS, COLS);

    const owed = struct {
        fn count(g: *Grid) u32 {
            if (g.main_buf.dirty_all) return ROWS;
            var n: u32 = 0;
            var it = g.main_buf.dirty_rows.iterator(.{});
            while (it.next()) |_| n += 1;
            return n;
        }
        fn settle(g: *Grid) void {
            g.main_buf.dirty_all = false;
            if (g.main_buf.dirty_rows.bit_length != 0) g.main_buf.dirty_rows.unsetAll();
        }
    };

    // Two splits, so removing one still leaves the surface with a layer.
    try grid.resizeGrid(2, 5, COLS);
    try grid.setWinPos(2, 102, 3, 0);
    try grid.resizeGrid(3, 5, COLS);
    try grid.setWinPos(3, 103, 10, 0);

    owed.settle(&grid);
    try grid.resizeGrid(2, 7, COLS);
    try std.testing.expectEqual(@as(u32, 0), owed.count(&grid));

    try grid.setWinPos(2, 102, 4, 0);
    try std.testing.expectEqual(@as(u32, 0), owed.count(&grid));

    try grid.destroyGrid(2);
    try std.testing.expectEqual(@as(u32, 0), owed.count(&grid));

    // Closing the LAST layer, and the first layer appearing again, flip every
    // main row's skip_default_bg. That whole-root regeneration is the flush's,
    // for every surface alike (flush.zig tests "... regenerates every row
    // when ..."); the mutators owe nothing.
    try grid.destroyGrid(3);
    try std.testing.expectEqual(@as(u32, 0), owed.count(&grid));

    try grid.resizeGrid(4, 5, COLS);
    try grid.setWinPos(4, 104, 2, 0);
    try std.testing.expectEqual(@as(u32, 0), owed.count(&grid));
}

test "grid 1 and a sub-grid take the same cell-write path" {
    // Grid 1 and a placed sub-grid write cells identically; an unplaced
    // sub-grid changes the same state minus the glyph working-set bump.
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resize(4, 4);
    try grid.resizeGrid(2, 4, 4);
    try grid.setWinPos(2, 102, 0, 0);
    try grid.resizeGrid(3, 4, 4);

    const Expect = struct {
        fn run(g: *Grid, gid: i64, shown: bool) !void {
            const buf = g.bufFor(gid).?;
            buf.clearDirtyContent();
            g.setCursor(gid, 1, 1);
            const rev0 = g.glyph_working_set_rev;
            const cur0 = g.cursor_rev;

            // A changed cell under the cursor: row dirty, both revs advance.
            g.putCellGrid(gid, 1, 1, 'A', 3);
            try std.testing.expectEqual(Cell{ .cp = 'A', .hl = 3 }, g.getCellGrid(gid, 1, 1));
            try std.testing.expect(buf.dirty);
            try std.testing.expect(buf.isRowDirty(1));
            try std.testing.expect(!buf.isRowDirty(2));
            try std.testing.expectEqual(rev0 +% @intFromBool(shown), g.glyph_working_set_rev);
            try std.testing.expectEqual(cur0 +% 1, g.cursor_rev);

            // The same cell again: nothing moves.
            buf.clearDirtyContent();
            g.putCellGrid(gid, 1, 1, 'A', 3);
            try std.testing.expect(!buf.dirty);
            try std.testing.expect(!buf.isRowDirty(1));
            try std.testing.expectEqual(rev0 +% @intFromBool(shown), g.glyph_working_set_rev);
            try std.testing.expectEqual(cur0 +% 1, g.cursor_rev);

            // Out of range: rejected silently.
            g.putCellGrid(gid, 4, 0, 'Z', 1);
            g.putCellGrid(gid, 0, 4, 'Z', 1);
            try std.testing.expect(!buf.dirty);
            try std.testing.expectEqual(rev0 +% @intFromBool(shown), g.glyph_working_set_rev);

            // Away from the cursor: no cursor_rev.
            g.putCellGrid(gid, 2, 0, 'B', 0);
            try std.testing.expect(buf.isRowDirty(2));
            try std.testing.expectEqual(rev0 +% (2 * @as(u64, @intFromBool(shown))), g.glyph_working_set_rev);
            try std.testing.expectEqual(cur0 +% 1, g.cursor_rev);

            // Overflow-only change under the cursor: row forced dirty, both revs.
            buf.clearDirtyContent();
            try g.putCellGridCluster(gid, 1, 1, 'A', 3, &.{0xFE0F});
            try std.testing.expectEqualSlices(u32, &.{0xFE0F}, g.getOverflow(gid, 1, 1).?);
            try std.testing.expect(buf.isRowDirty(1));
            try std.testing.expectEqual(rev0 +% (3 * @as(u64, @intFromBool(shown))), g.glyph_working_set_rev);
            try std.testing.expectEqual(cur0 +% 2, g.cursor_rev);

            // Cluster with a changed base and the same extras: one bump each.
            buf.clearDirtyContent();
            try g.putCellGridCluster(gid, 1, 1, 'C', 3, &.{0xFE0F});
            try std.testing.expectEqual(Cell{ .cp = 'C', .hl = 3 }, g.getCellGrid(gid, 1, 1));
            try std.testing.expect(buf.isRowDirty(1));
            try std.testing.expectEqual(rev0 +% (4 * @as(u64, @intFromBool(shown))), g.glyph_working_set_rev);
            try std.testing.expectEqual(cur0 +% 3, g.cursor_rev);

            // Cluster out of range: nothing stored.
            try g.putCellGridCluster(gid, 4, 4, 'D', 3, &.{0xFE0F});
            try std.testing.expect(g.getOverflow(gid, 4, 4) == null);
            try std.testing.expectEqual(rev0 +% (4 * @as(u64, @intFromBool(shown))), g.glyph_working_set_rev);

            // Dropping the extras dirties the row even with the base unchanged.
            buf.clearDirtyContent();
            try g.putCellGridCluster(gid, 1, 1, 'C', 3, &.{});
            try std.testing.expect(g.getOverflow(gid, 1, 1) == null);
            try std.testing.expect(buf.isRowDirty(1));
            try std.testing.expectEqual(cur0 +% 4, g.cursor_rev);
        }
    };
    try Expect.run(&grid, 1, true);
    try Expect.run(&grid, 2, true);
    try Expect.run(&grid, 3, false);
}

test "grid 1 and a sub-grid scroll identically when no row shift is sent" {
    // ui.txt grid_scroll: cells in [top,bot) x [left,right) move by `rows`
    // (positive up), the rows they vacate turn blank, and columns outside
    // [left,right) are untouched. With no frontend shift the whole region is
    // regenerated, so the ledger and dirty marks may move with the cells.
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resize(6, 4);
    try grid.resizeGrid(2, 6, 4);
    try grid.setWinPos(2, 100, 0, 0);

    for (0..6) |r| for (0..4) |c| {
        const cp: u32 = 'a' + @as(u32, @intCast(r * 4 + c));
        grid.putCellGrid(1, @intCast(r), @intCast(c), cp, @intCast(r));
        grid.putCellGrid(2, @intCast(r), @intCast(c), cp, @intCast(r));
    };
    try grid.putCellGridCluster(1, 3, 1, 'x', 3, &.{0x0301});
    try grid.putCellGridCluster(2, 3, 1, 'x', 3, &.{0x0301});
    const main = &grid.main_buf;
    const sub = grid.sub_grids.getPtr(2).?;
    main.clearDirtyContent();
    sub.clearDirtyContent();
    @memcpy(main.vertex_row_counts, &[_]usize{ 1, 2, 3, 4, 5, 6 });
    @memcpy(sub.vertex_row_counts, &[_]usize{ 1, 2, 3, 4, 5, 6 });
    main.surface_vertex_count = 21;
    sub.surface_vertex_count = 21;

    // Two up within rows [1,5) and columns [1,3), then one down.
    grid.scrollGrid(1, 1, 5, 1, 3, 2, 0);
    sub.scroll(1, 5, 1, 3, 2, 0, .whole_region);
    grid.scrollOverflow(2, 1, 5, 1, 3, 2);
    grid.scrollGrid(1, 1, 5, 1, 3, -1, 0);
    sub.scroll(1, 5, 1, 3, -1, 0, .whole_region);
    grid.scrollOverflow(2, 1, 5, 1, 3, -1);

    // Spec first. Up by two: rows 1,2 take rows 3,4 and rows 3,4 go blank.
    // Down by one: rows 2..4 take rows 1..3 and row 1 goes blank.
    try std.testing.expectEqual(Cell{ .cp = ' ', .hl = 0 }, grid.getCellGrid(1, 1, 1));
    try std.testing.expectEqual(Cell{ .cp = ' ', .hl = 0 }, grid.getCellGrid(1, 1, 2));
    try std.testing.expectEqual(Cell{ .cp = 'x', .hl = 3 }, grid.getCellGrid(1, 2, 1));
    try std.testing.expectEqual(Cell{ .cp = 'o', .hl = 3 }, grid.getCellGrid(1, 2, 2));
    try std.testing.expectEqual(Cell{ .cp = 'r', .hl = 4 }, grid.getCellGrid(1, 3, 1));
    try std.testing.expectEqual(Cell{ .cp = ' ', .hl = 0 }, grid.getCellGrid(1, 4, 2));
    try std.testing.expectEqual(Cell{ .cp = 'e', .hl = 1 }, grid.getCellGrid(1, 1, 0));
    try std.testing.expectEqual(Cell{ .cp = 'h', .hl = 1 }, grid.getCellGrid(1, 1, 3));
    try std.testing.expectEqual(Cell{ .cp = 'a', .hl = 0 }, grid.getCellGrid(1, 0, 0));
    try std.testing.expectEqualSlices(u32, &.{0x0301}, grid.getOverflow(1, 2, 1).?);
    try std.testing.expect(grid.getOverflow(1, 1, 1) == null);
    try std.testing.expect(grid.getOverflow(1, 3, 1) == null);

    // Then grid 1 against the sub-grid: cells, overflow, dirty marks, ledger.
    try std.testing.expectEqualSlices(Cell, main.cells, sub.cells);
    for (0..6) |r| for (0..4) |c| {
        const ov1 = grid.getOverflow(1, @intCast(r), @intCast(c));
        const ov2 = grid.getOverflow(2, @intCast(r), @intCast(c));
        try std.testing.expectEqual(ov1 == null, ov2 == null);
        if (ov1 != null) try std.testing.expectEqualSlices(u32, ov1.?, ov2.?);
    };
    try std.testing.expectEqual(main.dirty, sub.dirty);
    try std.testing.expectEqual(main.dirty_all, sub.dirty_all);
    for (0..6) |r| try std.testing.expectEqual(main.isRowDirty(@intCast(r)), sub.isRowDirty(@intCast(r)));
    try std.testing.expect(!main.isRowDirty(0));
    try std.testing.expect(main.isRowDirty(1));
    try std.testing.expect(main.isRowDirty(4));
    try std.testing.expect(!main.isRowDirty(5));
    try std.testing.expectEqualSlices(usize, main.vertex_row_counts, sub.vertex_row_counts);
    try std.testing.expectEqual(main.surface_vertex_count, sub.surface_vertex_count);
    try std.testing.expectEqualSlices(usize, &.{ 1, 0, 4, 5, 0, 6 }, main.vertex_row_counts);
    try std.testing.expectEqual(@as(usize, 16), main.surface_vertex_count);
}

test "a float follows the scroll only once Neovim says it is placed at a buffer position" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resizeGrid(1, 20, 40);
    try grid.resizeGrid(2, 20, 40);
    try grid.setWinPos(2, 1000, 0, 0);
    try grid.resizeGrid(5, 3, 10);

    // Unknown window: not following, and queued once for the question.
    try grid.setWinFloatPos(5, 1005, 4, 2, 50, 0, 2, true);
    try std.testing.expect(!grid.win_pos.get(5).?.follows_scroll);
    try grid.setWinFloatPos(5, 1005, 5, 2, 50, 0, 2, true);
    try std.testing.expectEqualSlices(i64, &.{1005}, grid.float_config_wanted.items);
    // Moving with a scroll is not evidence any more.
    try std.testing.expect(!grid.win_pos.get(5).?.follows_scroll);

    grid.float_config_wanted.clearRetainingCapacity();
    grid.setFloatFollows(1005, true);
    try std.testing.expect(grid.win_pos.get(5).?.follows_scroll);
    // Answered: a later placement keeps the answer and asks nothing.
    try grid.setWinFloatPos(5, 1005, 9, 2, 50, 0, 2, true);
    try std.testing.expect(grid.win_pos.get(5).?.follows_scroll);
    try std.testing.expectEqual(@as(usize, 0), grid.float_config_wanted.items.len);

    try grid.destroyGrid(5);
    try std.testing.expect(!grid.float_follows.contains(1005));
}

test "a hidden float's follows answer is dropped and asked again when it is shown" {
    // Neovim sends win_hide for every window of a tab that is left
    // (window.c win_ui_flush), then win_close/grid_destroy when the tab closes,
    // and re-sends win_float_pos when a hidden float is shown again.
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resizeGrid(1, 20, 40);
    try grid.resizeGrid(2, 20, 40);
    try grid.setWinPos(2, 1000, 0, 0);
    try grid.resizeGrid(5, 3, 10);
    try grid.setWinFloatPos(5, 1005, 4, 2, 50, 0, 2, true);
    grid.float_config_wanted.clearRetainingCapacity();
    grid.setFloatFollows(1005, true);
    try std.testing.expect(grid.float_follows.contains(1005));

    try grid.hideWin(5);
    try std.testing.expect(!grid.float_follows.contains(1005));

    try grid.setWinFloatPos(5, 1005, 4, 2, 50, 0, 2, true);
    try std.testing.expectEqualSlices(i64, &.{1005}, grid.float_config_wanted.items);
    try std.testing.expect(!grid.win_pos.get(5).?.follows_scroll);
    grid.setFloatFollows(1005, true);
    try std.testing.expect(grid.win_pos.get(5).?.follows_scroll);

    try grid.hideWin(5);
    try grid.destroyGrid(5);
    try std.testing.expectEqual(@as(usize, 0), grid.float_follows.count());
}

test "floats keep their place inside a window that is detached and brought back" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resizeGrid(1, 30, 80);
    try grid.resizeGrid(2, 10, 40);
    try grid.setWinPos(2, 1002, 5, 7);
    // A float anchored to the split, placed in main cells: (5+2, 7+3).
    try grid.resizeGrid(3, 2, 4);
    try grid.setWinFloatPos(3, 1003, 7, 10, 50, 0, 2, true);

    _ = try grid.setWinExternalPos(2, 1002);
    const local = grid.surfacePlacement(grid.win_pos.get(3).?).?;
    try std.testing.expectEqual(@as(i64, 2), local.surface);
    try std.testing.expectEqual(@as(i64, 2), local.row);
    try std.testing.expectEqual(@as(i64, 3), local.col);

    try grid.promoteExternalToWinPos(2, 1002, 1, 1);
    const back = grid.surfacePlacement(grid.win_pos.get(3).?).?;
    try std.testing.expectEqual(@as(i64, 1), back.surface);
    try std.testing.expectEqual(@as(i64, 3), back.row);
    try std.testing.expectEqual(@as(i64, 4), back.col);
}

test "a float anchored in an external window is clamped again when the window resizes" {
    // Neovim clamps a float to the main grid, and does not resend its
    // position when the window it is anchored in resizes: only move.c flags
    // anchored floats (winfloat.c win_check_anchored_floats). Placed from its
    // anchor in that window's own cells, the float has to follow the
    // window's new size here.
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resizeGrid(1, 10, 40);
    // An external window taller than the main grid.
    try grid.resizeGrid(2, 30, 40);
    _ = try grid.setWinExternalPos(2, 1002);
    try grid.resizeGrid(3, 4, 10);

    const anchor: FloatAnchor = .{ .south = false, .east = false, .row = 25, .col = 3 };
    const first = grid.resolveAnchoredFloat(3, 2, anchor).?;
    // Control: inside the 30-row window the float is not clamped.
    try std.testing.expectEqual(@as(u32, 25), first.row);
    try grid.setWinFloatPos(3, 1003, first.row, first.col, 50, 0, 2, true);
    grid.setWinFloatAnchor(3, anchor);

    try grid.resizeGrid(2, 20, 40);
    // Neovim's clamp, against the window: 20 rows less the float's 4.
    try std.testing.expectEqual(@as(u32, 16), grid.win_pos.get(3).?.row);
    try std.testing.expectEqual(@as(u32, 3), grid.win_pos.get(3).?.col);

    // A placement without an anchor is Neovim's own and stays where it is.
    try grid.setWinFloatPos(3, 1003, 25, 3, 50, 0, 2, true);
    try grid.resizeGrid(2, 18, 40);
    try std.testing.expectEqual(@as(u32, 25), grid.win_pos.get(3).?.row);
}

test "a grid 1 scroll is notified once with its summed rows and never takes the row-shift path" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resize(10, 8);
    grid.clearDirty();

    // Two different regions.
    grid.scrollGrid(1, 2, 6, 0, 8, 1, 0);
    grid.scrollGrid(1, 0, 10, 0, 8, -2, 0);

    const buf = &grid.main_buf;
    try std.testing.expect(buf.scroll_notify_pending);
    try std.testing.expectEqual(@as(i32, -1), buf.scroll_notify_rows);
    try std.testing.expectEqual(@as(u8, 1), grid.scrolled_grid_count);
    try std.testing.expectEqual(@as(i64, 1), grid.scrolled_grid_ids[0]);
    // Grid 1 has no on_grid_row_scroll: the whole region is regenerated.
    try std.testing.expect(!buf.row_scroll_notify_pending);
    for (0..10) |r| try std.testing.expect(grid.isRowDirty(@intCast(r)));
}

test "destroying a font grid queues its slot release and drops its state" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resizeGrid(1, 10, 40);
    try grid.resizeGrid(2, 5, 20);
    try grid.setWinPos(2, 1000, 0, 0);
    try grid.grid_fonts.put(grid.alloc, 2, .{ .win_id = 1000, .font_id = 3, .mode = .resize, .cell_w_px = 5, .cell_h_px = 10, .frame_rows = 5, .frame_cols = 20 });
    try grid.destroyGrid(2);
    try std.testing.expect(!grid.grid_fonts.contains(2));
    try std.testing.expectEqualSlices(u32, &.{3}, grid.font_releases_pending.items);
}

test "a grid_resize of a font grid is recorded once for the core, and of others not at all" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resizeGrid(1, 10, 40);
    try grid.resizeGrid(2, 5, 20);
    try grid.resizeGrid(3, 5, 20);
    try grid.grid_fonts.put(grid.alloc, 2, .{ .win_id = 1000, .font_id = 3, .mode = .resize, .cell_w_px = 5, .cell_h_px = 10, .frame_rows = 5, .frame_cols = 20, .req = .{ .rows = 10, .cols = 40 } });
    try grid.resizeGrid(2, 10, 40);
    try grid.resizeGrid(2, 9, 40);
    try grid.resizeGrid(3, 9, 40);
    try std.testing.expectEqualSlices(i64, &.{2}, grid.font_grids_resized.items);
    try std.testing.expectEqual(@as(usize, 0), grid.font_query_wanted.items.len);
}

test "a win_pos frame change queues one query and a session reset forgets font state" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    grid.noteWinFrame(2, 1000, 5, 20);
    grid.noteWinFrame(2, 1000, 5, 20);
    try std.testing.expectEqualSlices(i64, &.{1000}, grid.font_query_wanted.items);
    grid.font_query_wanted.clearRetainingCapacity();
    grid.noteWinFrame(2, 1000, 6, 20);
    try std.testing.expectEqualSlices(i64, &.{1000}, grid.font_query_wanted.items);
    try grid.grid_fonts.put(grid.alloc, 2, .{ .win_id = 1000, .font_id = 3, .mode = .resize, .cell_w_px = 5, .cell_h_px = 10, .frame_rows = 5, .frame_cols = 20 });
    grid.resetForNewSession();
    try std.testing.expectEqual(@as(usize, 0), grid.grid_fonts.count());
    try std.testing.expectEqual(@as(usize, 0), grid.win_frames.count());
    try std.testing.expectEqual(@as(usize, 0), grid.font_query_wanted.items.len);
}

test "a window shown again with the frame it was hidden with re-reads its font" {
    // :tabnext sends win_hide, then win_pos with the same w_height/w_width.
    // An answer that arrived while it was hidden had no grid to land on.
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.resizeGrid(1, 10, 40);
    try grid.resizeGrid(2, 5, 20);
    try grid.setWinPos(2, 1000, 0, 0);
    grid.noteWinFrame(2, 1000, 5, 20);
    grid.font_query_wanted.clearRetainingCapacity();
    try grid.hideWin(2);
    try grid.setWinPos(2, 1000, 0, 0);
    grid.noteWinFrame(2, 1000, 5, 20);
    try std.testing.expectEqualSlices(i64, &.{1000}, grid.font_query_wanted.items);
}

test "setTablineUpdate frees chunk text on replace and deinit" {
    var grid = Grid.init(std.testing.allocator);
    defer grid.deinit();

    const chunks = [_]TabChunk{
        .{ .attr_id = 7, .text = "a\n" },
        .{ .attr_id = 9, .text = "b" },
    };
    const tabs = [_]TabEntry{.{ .tab_handle = 1, .name = "a\nb", .chunks = &chunks }};
    try grid.setTablineUpdate(1, &tabs, 0, &.{});
    try std.testing.expectEqual(@as(usize, 2), grid.tabline_state.tabs.items[0].chunks.len);
    try std.testing.expectEqualStrings("a\n", grid.tabline_state.tabs.items[0].chunks[0].text);

    // Replace with a different chunk list; the old copies must be freed.
    const chunks2 = [_]TabChunk{.{ .attr_id = 3, .text = "c" }};
    const tabs2 = [_]TabEntry{.{ .tab_handle = 1, .name = "c", .chunks = &chunks2 }};
    try grid.setTablineUpdate(1, &tabs2, 0, &.{});
    try std.testing.expectEqual(@as(usize, 1), grid.tabline_state.tabs.items[0].chunks.len);
    try std.testing.expectEqual(@as(u32, 3), grid.tabline_state.tabs.items[0].chunks[0].attr_id);
    // grid.deinit (deferred) frees the second set; the testing allocator flags any leak.
}
