const c_api = @import("c_api.zig");
const hscroll_ease = c_api.hscroll_ease;
const std = @import("std");
const mp = @import("msgpack.zig");
const rpc = @import("rpc_encode.zig");
const grid_mod = @import("grid.zig");
const Grid = grid_mod.Grid;
const highlight = @import("highlight.zig");
const Highlights = highlight.Highlights;
const ResolvedAttrWithStyles = highlight.ResolvedAttrWithStyles;
pub const redraw = @import("redraw_handler.zig");
const log_mod = @import("log.zig");
const Logger = log_mod.Logger;
const config = @import("config.zig");
const msg_view = @import("msg_view.zig");
const flush = @import("flush.zig");
const rpc_session = @import("rpc_session.zig");
const rpc_transport = @import("rpc_transport.zig");
const shelf_packer = @import("shelf_packer.zig");
const vertexgen = @import("vertexgen.zig");
const pointer_target = @import("pointer_target.zig");
const font_slots = @import("font_slots.zig");
const glyph_fit = @import("glyph_fit.zig");
const clock = @import("clock.zig");
const frontend_rules = @import("frontend_rules.zig");
const shader_registry = @import("shader_registry.zig");
pub const split_islands = @import("split_islands.zig");

/// The frontend's split-island pixel sizes (zonvie_core_set_split_islands),
/// already scaled to device pixels.
pub const SplitIslandsConfig = struct {
    margin_px: i32,
    padding_px: i32,
    gap_px: i32,
};

/// A main grid size fitted to the split windows' cards, with all it was
/// fitted from: the drawable, the cell size and the card metrics. Two fits
/// are the same question to Neovim only when every field is equal.
pub const SplitFit = struct {
    rows: u32,
    cols: u32,
    drawable_w_px: u32,
    drawable_h_px: u32,
    cell_w_px: u32,
    cell_h_px: u32,
    cfg: SplitIslandsConfig,
};

/// Re-exported here so callers in this file can spell `Stream` without
/// reaching into `rpc_transport`.
pub const Stream = rpc_transport.Stream;

/// Position/size snapshot for a known external grid. Used to detect
/// changes in anchor position (e.g. popupmenu re-show) and re-fire
/// on_external_window so the frontend can update window position.
pub const KnownExtGridInfo = struct { win: i64, start_row: i32, start_col: i32, rows: u32, cols: u32 };

pub const GLYPH_CACHE_INVALID_KEY: u64 = std.math.maxInt(u64);

/// Flushes a shifted-out row stays in the reclamation liveness set. macOS shifts
/// its retained rows one flush at a time, and an expired shadow only ever delays
/// reclamation, so the extra flush of slack is the safe direction.
pub const retained_shadow_expiry: u8 = 3;

/// Vacated rows the shadow holds at once. macOS `ScrollRetention`
/// (macos/Sources/Rendering/MetalTypes.swift) can draw `maxDepthRows` (4)
/// retained rows for each of `maxRetainedGrids` (8) grids without this core's
/// mirror; holding fewer would let reclamation free a shelf still being drawn.
/// Windows retains nothing (`swapAndShiftRows` clears vacated rows outright).
pub const retained_shadow_slots: usize = 4 * 8;
const TRANSIENT_GLYPH_RETRY_INITIAL_NS: i128 = 250 * std.time.ns_per_ms;
const TRANSIENT_GLYPH_RETRY_MAX_NS: i128 = 4 * std.time.ns_per_s;
const TRANSIENT_GLYPH_RETRY_MAX_ATTEMPTS: u8 = 5;

pub const GlyphCacheProbe = struct {
    hit: ?usize,
    insert: usize,
};

/// The last few main grid sizes requested from Neovim and not yet answered.
/// Bounded: an answer Neovim coalesced away never arrives, so the oldest entry
/// is dropped to make room.
pub const LayoutRequestLog = struct {
    const capacity = 4;
    sizes: [capacity]grid_mod.GridSize = undefined,
    len: usize = 0,

    pub fn record(self: *LayoutRequestLog, rows: u32, cols: u32) void {
        if (self.len == capacity) {
            std.mem.copyForwards(grid_mod.GridSize, self.sizes[0 .. capacity - 1], self.sizes[1..capacity]);
            self.len -= 1;
        }
        self.sizes[self.len] = .{ .rows = rows, .cols = cols };
        self.len += 1;
    }

    /// Whether `rows x cols` answers a recorded request. The answer and every
    /// older request are retired: Neovim answers in request order.
    pub fn consumeAnswer(self: *LayoutRequestLog, rows: u32, cols: u32) bool {
        for (self.sizes[0..self.len], 0..) |s, i| {
            if (s.rows != rows or s.cols != cols) continue;
            const rest = self.len - (i + 1);
            std.mem.copyForwards(grid_mod.GridSize, self.sizes[0..rest], self.sizes[i + 1 .. self.len]);
            self.len = rest;
            return true;
        }
        return false;
    }

    /// Whether `rows x cols` is a recorded request still awaiting its answer.
    pub fn holds(self: *const LayoutRequestLog, rows: u32, cols: u32) bool {
        for (self.sizes[0..self.len]) |s| {
            if (s.rows == rows and s.cols == cols) return true;
        }
        return false;
    }

    pub fn clear(self: *LayoutRequestLog) void {
        self.len = 0;
    }
};

pub const AtlasFullState = struct {
    atlas_w: u32,
    atlas_h: u32,
    resets_this_flush: u8,
    has_capacity_negative: bool,
    negative_recovery_armed: bool,
};

pub const AtlasFullAction = enum { grow, reset_same_size, negative };

/// What to do when a glyph does not fit even after reclamation. A full atlas
/// grows geometrically up to the frontend-safe maximum. At the maximum, one
/// same-size reset per flush is allowed for a fresh capacity observation or an
/// armed delayed recovery. Once a capacity miss is negative-cached, ordinary
/// flushes wait for that episode's deadline instead of recreating the texture
/// for every new glyph; if an allowed repack also fills, later misses in the
/// flush become negative entries and the row retry converges.
pub fn atlasFullAction(s: AtlasFullState) AtlasFullAction {
    if (s.atlas_w < config.atlas_size_max or s.atlas_h < config.atlas_size_max) return .grow;
    if (s.resets_this_flush == 0 and (!s.has_capacity_negative or s.negative_recovery_armed)) {
        return .reset_same_size;
    }
    return .negative;
}

/// Whether a glyph whose packed box is `packed_w` x `packed_h` overflows the
/// current texture while a larger one may still hold it.
pub fn glyphNeedsGrow(packed_w: u32, packed_h: u32, atlas_w: u32, atlas_h: u32) bool {
    return (packed_w > atlas_w or packed_h > atlas_h) and
        (atlas_w < config.atlas_size_max or atlas_h < config.atlas_size_max);
}

pub const GlyphCacheSlotKey = struct {
    key: u64,
    hash: u32,
};

/// Key and probe hash of a glyph cache entry: a glyph id (by-id cache) or a
/// scalar (non-ASCII cache), a style index in 0..3, and the per-grid font
/// (0 = global). Every writer and reader of a cache must use this, or entries
/// silently miss or hit across styles or fonts. Font 0's key and hash are the
/// pre-font values, so a session without per-grid fonts sees no change.
pub fn glyphCacheSlotKey(code: u32, style_index: u32, font_id: u32) GlyphCacheSlotKey {
    std.debug.assert(style_index < 4);
    // font_id < max_slots (64) fits the 6 bits at 34..39 above the 32-bit code and 2-bit style.
    std.debug.assert(font_id < font_slots.max_slots);
    return .{
        .key = (@as(u64, font_id) << 34) | (@as(u64, code) << 2) | @as(u64, style_index),
        .hash = (code *% 2654435761) ^ style_index ^ (font_id *% 0x9E3779B1),
    };
}

/// Two-choice, allocation-free probe for the fixed-size glyph caches. Two
/// keys that collide at the primary index can coexist at independent secondary
/// indices; when both are occupied a stable hash bit selects the victim.
pub fn glyphCacheProbe(keys: []const u64, key: u64, hash: u64) GlyphCacheProbe {
    std.debug.assert(keys.len > 0);
    const primary: usize = @intCast(hash % keys.len);
    var mixed = hash ^ key ^ 0x9E3779B97F4A7C15;
    mixed ^= mixed >> 30;
    mixed *%= 0xBF58476D1CE4E5B9;
    mixed ^= mixed >> 27;
    mixed *%= 0x94D049BB133111EB;
    mixed ^= mixed >> 31;
    var secondary: usize = @intCast(mixed % keys.len);
    if (secondary == primary and keys.len > 1) secondary = (secondary + 1) % keys.len;

    if (keys[primary] == key) return .{ .hit = primary, .insert = primary };
    if (keys[secondary] == key) return .{ .hit = secondary, .insert = secondary };
    if (keys[primary] == GLYPH_CACHE_INVALID_KEY) return .{ .hit = null, .insert = primary };
    if (keys[secondary] == GLYPH_CACHE_INVALID_KEY) return .{ .hit = null, .insert = secondary };
    return .{ .hit = null, .insert = if ((mixed >> 63) == 0) primary else secondary };
}

/// Backing transport for the current RPC session.
pub const TransportKind = enum {
    /// Spawned nvim child process; stdin/stdout/stderr are 3 separate pipes.
    pipes,
    /// Connected to a running nvim server over TCP or unix socket.
    /// stdin_file and stdout_file alias the same fd; stderr_file is null.
    socket,
};

/// One grid's per-row glyph UVs, mirroring what the frontend is showing for
/// that grid. `valid` marks the rows this core can answer for; a row that is
/// neither valid nor dirty means reclamation must not run.
pub const GlyphMirror = struct {
    rows: std.ArrayListUnmanaged(std.ArrayListUnmanaged(f32)) = .empty,
    valid: std.DynamicBitSetUnmanaged = .{},

    pub fn deinit(self: *GlyphMirror, alloc: std.mem.Allocator) void {
        for (self.rows.items) |*row| row.deinit(alloc);
        self.rows.deinit(alloc);
        self.rows = .empty;
        self.valid.deinit(alloc);
        self.valid = .{};
    }
};

pub const Callbacks = struct {
    on_vertices_row: ?*const fn (
        ctx: ?*anyopaque,
        grid_id: i64,
        row_start: u32,
        row_count: u32,
        verts: ?[*]const c_api.Vertex,
        vert_count: usize,
        flags: u32,
        total_rows: u32,
        total_cols: u32,
    ) callconv(.c) void = null,

    on_atlas_ensure_glyph: ?c_api.AtlasEnsureGlyphFn = null,
    on_atlas_ensure_glyph_styled: ?c_api.AtlasEnsureGlyphStyledFn = null,

    on_log: ?*const fn (ctx: ?*anyopaque, p: [*]const u8, n: usize) callconv(.c) void = null,

    /// UTF-8 "<name>\t<size>"
    on_guifont: ?*const fn (ctx: ?*anyopaque, utf8: [*]const u8, len: usize) callconv(.c) void = null,

    /// Neovim 'linespace' (extra pixels between lines).
    on_linespace: ?*const fn (ctx: ?*anyopaque, linespace_px: i32) callconv(.c) void = null,

    /// Called when embedded nvim terminates (e.g. :q).
    /// exit_code: 0 = normal, 1+ = error (:cq), 128+N = signal N (Unix).
    on_exit: ?*const fn (ctx: ?*anyopaque, exit_code: i32) callconv(.c) void = null,

    /// Called when Neovim sets the window title (set_title UI event).
    on_set_title: ?*const fn (ctx: ?*anyopaque, title: [*]const u8, title_len: usize) callconv(.c) void = null,

    /// Called when Neovim sends the `restart` UI event (`:restart` command).
    /// listen_addr is the new server address that the core will attach to.
    /// Informational only — the core handles the actual reconnect; the
    /// frontend must NOT tear down its window or treat this as `on_exit`.
    on_restart: ?*const fn (ctx: ?*anyopaque, listen_addr: [*]const u8, listen_addr_len: usize) callconv(.c) void = null,

    /// Called when Neovim sends the `connect` UI event (`:connect <addr>`).
    /// server_addr is the server the UI is being hot-swapped to. Same
    /// reconnect machinery as `on_restart`; the only difference is that
    /// the previous server keeps running headless (it is not dying).
    on_connect: ?*const fn (ctx: ?*anyopaque, server_addr: [*]const u8, server_addr_len: usize) callconv(.c) void = null,

    /// Called when a grid should be displayed in an external window.
    on_external_window: ?*const fn (ctx: ?*anyopaque, grid_id: i64, win: i64, rows: u32, cols: u32, start_row: i32, start_col: i32) callconv(.c) void = null,

    /// Called when an external grid is closed.
    on_external_window_close: ?*const fn (ctx: ?*anyopaque, grid_id: i64) callconv(.c) void = null,

    /// Called when cursor moves to a different grid.
    on_cursor_grid_changed: ?*const fn (ctx: ?*anyopaque, grid_id: i64) callconv(.c) void = null,

    // ext_cmdline callbacks
    /// Called when cmdline should be shown.
    on_cmdline_show: ?*const fn (
        ctx: ?*anyopaque,
        content: [*]const c_api.CmdlineChunk,
        content_count: usize,
        pos: u32,
        firstc: u8,
        prompt: [*]const u8,
        prompt_len: usize,
        indent: u32,
        level: u32,
        prompt_hl_id: u32,
    ) callconv(.c) void = null,

    /// Called when cmdline should be hidden.
    on_cmdline_hide: ?*const fn (ctx: ?*anyopaque, level: u32) callconv(.c) void = null,

    /// Called when cmdline cursor position changes.
    on_cmdline_pos: ?*const fn (ctx: ?*anyopaque, pos: u32, level: u32) callconv(.c) void = null,

    /// Called when a special character is shown (e.g. after Ctrl-V).
    on_cmdline_special_char: ?*const fn (ctx: ?*anyopaque, c: [*]const u8, c_len: usize, shift: bool, level: u32) callconv(.c) void = null,

    /// Called when cmdline block (multi-line input) should be shown.
    on_cmdline_block_show: ?*const fn (
        ctx: ?*anyopaque,
        lines: [*]const c_api.CmdlineBlockLine,
        line_count: usize,
    ) callconv(.c) void = null,

    /// Called when a line is appended to cmdline block.
    on_cmdline_block_append: ?*const fn (
        ctx: ?*anyopaque,
        line: [*]const c_api.CmdlineChunk,
        chunk_count: usize,
    ) callconv(.c) void = null,

    /// Called when cmdline block should be hidden.
    on_cmdline_block_hide: ?*const fn (ctx: ?*anyopaque) callconv(.c) void = null,

    // ext_popupmenu callbacks
    on_popupmenu_show: ?*const fn (
        ctx: ?*anyopaque,
        items: ?*const anyopaque, // zonvie_popupmenu_item*
        item_count: usize,
        selected: i32,
        row: i32,
        col: i32,
        grid_id: i64,
        colors: ?*const c_api.PopupmenuColors,
    ) callconv(.c) void = null,

    on_popupmenu_hide: ?*const fn (ctx: ?*anyopaque) callconv(.c) void = null,

    on_popupmenu_select: ?*const fn (ctx: ?*anyopaque, selected: i32) callconv(.c) void = null,

    // ext_messages callbacks
    /// Called when a message should be shown.
    on_msg_show: ?*const fn (
        ctx: ?*anyopaque,
        view: c_api.zonvie_msg_view_type,
        kind: [*]const u8,
        kind_len: usize,
        chunks: [*]const c_api.MsgChunk,
        chunk_count: usize,
        replace_last: c_int,
        history: c_int,
        append: c_int,
        msg_id: i64,
        timeout_ms: u32,
    ) callconv(.c) void = null,

    /// Called when messages should be cleared.
    on_msg_clear: ?*const fn (ctx: ?*anyopaque) callconv(.c) void = null,

    /// Called when mode info should be shown (e.g., "-- INSERT --", recording).
    on_msg_showmode: ?*const fn (
        ctx: ?*anyopaque,
        view: c_api.zonvie_msg_view_type,
        chunks: [*]const c_api.MsgChunk,
        chunk_count: usize,
    ) callconv(.c) void = null,

    /// Called when showcmd info should be shown.
    on_msg_showcmd: ?*const fn (
        ctx: ?*anyopaque,
        view: c_api.zonvie_msg_view_type,
        chunks: [*]const c_api.MsgChunk,
        chunk_count: usize,
    ) callconv(.c) void = null,

    /// Called when ruler info should be shown.
    on_msg_ruler: ?*const fn (
        ctx: ?*anyopaque,
        view: c_api.zonvie_msg_view_type,
        chunks: [*]const c_api.MsgChunk,
        chunk_count: usize,
    ) callconv(.c) void = null,

    // Clipboard callbacks
    /// Called to get clipboard content.
    /// Returns 1 on success, 0 on failure.
    on_clipboard_get: ?*const fn (
        ctx: ?*anyopaque,
        register: [*]const u8,
        out_buf: [*]u8,
        out_len: *usize,
        max_len: usize,
    ) callconv(.c) c_int = null,

    /// Called to set clipboard content.
    /// Returns 1 on success, 0 on failure.
    on_clipboard_set: ?*const fn (
        ctx: ?*anyopaque,
        register: [*]const u8,
        data: [*]const u8,
        len: usize,
    ) callconv(.c) c_int = null,

    /// SSH authentication prompt callback.
    /// Called when SSH mode detects a password/passphrase prompt.
    on_ssh_auth_prompt: ?*const fn (
        ctx: ?*anyopaque,
        prompt: [*]const u8,
        prompt_len: usize,
    ) callconv(.c) void = null,

    // ext_tabline callbacks
    /// Called when tabline should be updated.
    on_tabline_update: ?*const fn (
        ctx: ?*anyopaque,
        curtab: i64,
        tabs: [*]const c_api.TabEntry,
        tab_count: usize,
        curbuf: i64,
        buffers: [*]const c_api.BufferEntry,
        buffer_count: usize,
    ) callconv(.c) void = null,

    /// Called when tabline should be hidden.
    on_tabline_hide: ?*const fn (ctx: ?*anyopaque) callconv(.c) void = null,

    /// AI-agent work status for a tabpage (from the zonvie_agent_status RPC
    /// notification). Low 7 bits of state: 0=none, 1=idle (agent present, done),
    /// 2=working/claude, 3=working/braille (codex & generic),
    /// 4=waiting for user input (a decision prompt is on screen). Bit 7 (0x80)
    /// is a "fire the OS notification now" flag (only combined with base 1 or
    /// 4). The frontend renders/animates the per-tab indicator from
    /// `state & 0x7F` and must not edge-detect notifications itself (a
    /// flagged report can target a tab not currently displaying the agent's
    /// terminal). Fired immediately on change (not coupled to redraw, so a
    /// background-tab agent still updates).
    on_agent_status: ?*const fn (ctx: ?*anyopaque, tab_handle: i64, state: u8, title: [*]const u8, title_len: usize) callconv(.c) void = null,

    /// Called when a grid receives a grid_scroll event. rows_delta is the
    /// signed distance the content moved, summed over every scroll of that grid
    /// in the batch this notification stands for — a frontend holding a
    /// sub-cell scroll offset has to give back exactly that distance, and one
    /// notification can stand for several scrolls.
    on_grid_scroll: ?*const fn (ctx: ?*anyopaque, grid_id: i64, rows_delta: i32) callconv(.c) void = null,

    /// Called when IME should be turned off (mode change with input.ime_disable_on_modechange,
    /// or RPC zonvie_ime_off notification).
    on_ime_off: ?*const fn (ctx: ?*anyopaque) callconv(.c) void = null,

    /// Called when user-initiated quit is requested (window close button).
    /// has_unsaved: non-zero if there are unsaved buffers.
    on_quit_requested: ?*const fn (ctx: ?*anyopaque, has_unsaved: c_int) callconv(.c) void = null,

    // Phase 2: Core-managed atlas callbacks
    on_rasterize_glyph: ?c_api.RasterizeGlyphFn = null,
    on_atlas_upload: ?c_api.AtlasUploadFn = null,
    on_atlas_create: ?c_api.AtlasCreateFn = null,

    // Flush bracketing (for GPU buffer management)
    on_flush_begin: ?*const fn (ctx: ?*anyopaque) callconv(.c) void = null,
    on_flush_end: ?*const fn (ctx: ?*anyopaque) callconv(.c) void = null,

    // Neovim default_colors_set notification (colorscheme change).
    // fg/bg are 24-bit RGB (0x00RRGGBB) or 0xFFFFFFFF if not set.
    on_default_colors_set: ?*const fn (ctx: ?*anyopaque, fg: u32, bg: u32) callconv(.c) void = null,

    // ext_windows layout operation callbacks
    on_win_move: ?*const fn (ctx: ?*anyopaque, grid_id: i64, win: i64, flags: i32) callconv(.c) void = null,
    on_win_exchange: ?*const fn (ctx: ?*anyopaque, grid_id: i64, win: i64, count: i32) callconv(.c) void = null,
    on_win_rotate: ?*const fn (ctx: ?*anyopaque, grid_id: i64, win: i64, direction: i32, count: i32) callconv(.c) void = null,
    on_win_resize_equal: ?*const fn (ctx: ?*anyopaque) callconv(.c) void = null,
    on_win_move_cursor: ?*const fn (ctx: ?*anyopaque, direction: i32, count: i32) callconv(.c) i64 = null,

    // Phase B: Text-run shaping (ligatures)
    on_shape_text_run: ?c_api.ShapeTextRunFn = null,
    on_rasterize_glyph_by_id: ?c_api.RasterizeGlyphByIdFn = null,

    // ASCII fast path table callback
    on_get_ascii_table: ?c_api.GetAsciiTableFn = null,

    // Informational; the core recovers on its own (zonvie_core.h).
    on_callback_error: ?*const fn (ctx: ?*anyopaque, code: u32, component: [*]const u8, component_len: usize) callconv(.c) void = null,

    // Main row-buffer scroll fast path notification

    // External grid (sub-grid) row-buffer scroll fast path notification
    on_grid_row_scroll: ?*const fn (
        ctx: ?*anyopaque,
        grid_id: i64,
        row_start: u32,
        row_end: u32,
        col_start: u32,
        col_end: u32,
        rows_delta: i32,
        total_rows: u32,
        total_cols: u32,
    ) callconv(.c) void = null,

    /// Neovim-initiated main grid resize (`:set columns=` / `:set lines=`).
    /// Fired only when grid 1's reported size differs from the size the
    /// frontend last supplied via updateLayoutPx, i.e. Neovim changed it
    /// rather than echoing the UI's own resize request.
    on_main_grid_size: ?*const fn (ctx: ?*anyopaque, rows: u32, cols: u32) callconv(.c) void = null,

    /// Per-surface layer placement: a full replacement of the layer list for
    /// one surface, fired only when the list changed.
    on_surface_layout: ?*const fn (
        ctx: ?*anyopaque,
        surface_id: i64,
        layers: [*]const c_api.Layer,
        count: usize,
        surface_rows: u32,
        surface_cols: u32,
    ) callconv(.c) void = null,
    /// Neovim destroyed the grid; the frontend may release its buffers.
    on_grid_destroy: ?*const fn (ctx: ?*anyopaque, grid_id: i64) callconv(.c) void = null,
    /// Cells stamped as "just edited" during this flush, for the iCellAge
    /// texture a custom shader samples. Fired at most once per flush, after
    /// vertices are submitted and before on_flush_end, and only while the
    /// frontend has opted in via zonvie_core_set_shader_inputs_enabled.
    /// `clear != 0` means "zero the whole texture"; `stamps` may be empty.
    on_cell_age_stamps: ?*const fn (
        ctx: ?*anyopaque,
        stamps: ?[*]const c_api.zonvie_cell_stamp,
        n: usize,
        clear: i32,
    ) callconv(.c) void = null,
    on_font_slot_load: ?c_api.FontSlotLoadFn = null,
    on_font_slot_release: ?c_api.FontSlotReleaseFn = null,
    on_grid_font: ?c_api.GridFontFn = null,
    on_shape_text_run_ex: ?c_api.ShapeTextRunExFn = null,
    on_rasterize_glyph_ex: ?c_api.RasterizeGlyphExFn = null,
    on_rasterize_glyph_by_id_ex: ?c_api.RasterizeGlyphExFn = null,
    /// The cell texels of a row the flush just sent (on_vertices_row), for
    /// the iCellText texture a custom shader samples. Only while the
    /// frontend has opted in via zonvie_core_set_shader_inputs_enabled.
    on_cell_text_row: ?*const fn (ctx: ?*anyopaque, row: *const c_api.zonvie_cell_text_row) callconv(.c) void = null,

    /// The shader chain registry or the active chain changed. Fired with no
    /// core lock held; the frontend reads zonvie_core_shader_state.
    on_shader_chains_changed: ?*const fn (ctx: ?*anyopaque) callconv(.c) void = null,

    /// Split islands: the main surface's cards and their extent
    /// (zonvie_core.h on_surface_cards). Core thread, grid_mu held.
    on_surface_cards: ?*const fn (ctx: ?*anyopaque, surface_id: i64, cards: [*]const c_api.Card, count: usize, extent_w_px: i32, extent_h_px: i32, map: ?*const c_api.SplitMap) callconv(.c) void = null,
};

const GridEntry = flush.GridEntry;
const STYLE_BOLD = flush.STYLE_BOLD;
const STYLE_ITALIC = flush.STYLE_ITALIC;
const RenderCells = flush.RenderCells;
const MsgCachedLine = flush.MsgCachedLine;

// Phase B: Shaping result cache (4-way set associative)
pub const SHAPE_CACHE_WAYS: usize = 4;
pub const SHAPE_CACHE_MAX_GLYPHS: usize = 64;

/// Round up to next power of 2 (for hash masking).
pub fn nextPow2(n: u32) u32 {
    if (n <= 1) return 1;
    var v: u32 = n - 1;
    v |= v >> 1;
    v |= v >> 2;
    v |= v >> 4;
    v |= v >> 8;
    v |= v >> 16;
    return v +% 1;
}

pub const ShapeCacheEntry = struct {
    key_hash: u64 = 0, // Primary hash (0 = empty)
    key_hash2: u64 = 0, // Secondary hash (different seed)
    font_gen: u64 = 0, // Font generation at time of caching
    scalar_count: u32 = 0,
    glyph_count: u32 = 0,
    glyph_ids: [SHAPE_CACHE_MAX_GLYPHS]u32 = undefined,
    clusters: [SHAPE_CACHE_MAX_GLYPHS]u32 = undefined,
    x_adv: [SHAPE_CACHE_MAX_GLYPHS]i32 = undefined,
    x_off: [SHAPE_CACHE_MAX_GLYPHS]i32 = undefined,
    y_off: [SHAPE_CACHE_MAX_GLYPHS]i32 = undefined,
};

/// Runs whose result exceeds SHAPE_CACHE_MAX_GLYPHS. `data` holds glyph_ids,
/// clusters, x_adv, x_off, y_off back to back, glyph_count each. The table is
/// SHAPE_CACHE_LONG_SETS sets (a power of 2) of two ways.
pub const SHAPE_CACHE_LONG_SETS: usize = 128;
pub const SHAPE_CACHE_LONG_ENTRIES: usize = SHAPE_CACHE_LONG_SETS * 2;
pub const ShapeCacheLongEntry = struct {
    /// Of its set's two ways, this one was hit or stored last.
    used_last: bool = false,
    key_hash: u64 = 0,
    key_hash2: u64 = 0,
    font_gen: u64 = 0,
    scalar_count: u32 = 0,
    glyph_count: u32 = 0,
    data: std.ArrayListUnmanaged(u32) = .empty,
};

/// Primary hash (FNV-1a, offset basis 0xcbf29ce484222325)
pub fn shapeCacheHash(scalars: []const u32, style_flags: u32) u64 {
    var h: u64 = 0xcbf29ce484222325;
    const prime: u64 = 0x100000001b3;
    h ^= @as(u64, style_flags);
    h *%= prime;
    for (scalars) |s| {
        h ^= @as(u64, s & 0xFFFF);
        h *%= prime;
        h ^= @as(u64, s >> 16);
        h *%= prime;
    }
    return if (h == 0) 1 else h;
}

/// Secondary hash (FNV-1a, different offset basis)
pub fn shapeCacheHash2(scalars: []const u32, style_flags: u32) u64 {
    var h: u64 = 0x9e3779b97f4a7c15;
    const prime: u64 = 0x100000001b3;
    h ^= @as(u64, style_flags);
    h *%= prime;
    for (scalars) |s| {
        h ^= @as(u64, s);
        h *%= prime;
    }
    return if (h == 0) 1 else h;
}

/// The command that closes Neovim window `win_id` on a user's request.
/// pcall: the window may already be gone, or be the last one (E444), and
/// neither should surface as an error. Null when there is no window.
pub fn formatWinCloseCommand(buf: []u8, win_id: i64) ?[]const u8 {
    if (win_id <= 0) return null;
    return std.fmt.bufPrint(buf, "lua pcall(vim.api.nvim_win_close, {d}, false)", .{win_id}) catch null;
}

/// Cumulative attempt/busy counters for a single grid_mu tryLock call site.
/// See the perf_lock_* fields on Core for why these must be atomic.
pub const LockContentionStat = struct {
    attempts: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    busy: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    pub fn record(self: *LockContentionStat, acquired: bool) void {
        _ = self.attempts.fetchAdd(1, .monotonic);
        if (!acquired) _ = self.busy.fetchAdd(1, .monotonic);
    }
};

pub const RedrawRecoveryState = enum {
    healthy,
    await_detach,
    await_attach,
};

/// One surface's vertex row ledger as it stood before a flush attempt first
/// wrote it. `live` is cleared at the start of every attempt, so only grids
/// this attempt touched are restored.
pub const SavedLedger = struct {
    counts: std.ArrayListUnmanaged(usize) = .empty,
    surface_vertex_count: usize = 0,
    /// An invalid ledger (a hidden grid, one just repositioned) is restored
    /// invalid; `counts` is not recorded for it.
    ledger_valid: bool = true,
    live: bool = false,
};

/// Seqlocked snapshot of the colours behind the Ghostty colour uniforms,
/// rgb24 each. One writer (grid_mu held), any number of lock-free readers;
/// a read returns one whole published snapshot, never a mix of two.
pub const ShaderColors = struct {
    pub const Snapshot = struct { default_fg: u32, default_bg: u32, cursor: u32, cursor_text: u32 };

    /// Odd while a write is in progress.
    seq: std.atomic.Value(u32) = .init(0),
    vals: [4]std.atomic.Value(u32) = .{ .init(0xFFFFFF), .init(0), .init(0xFFFFFF), .init(0) },

    pub fn write(self: *ShaderColors, s: Snapshot) void {
        const v = [4]u32{ s.default_fg, s.default_bg, s.cursor, s.cursor_text };
        const seq0 = self.seq.load(.monotonic);
        std.debug.assert(seq0 & 1 == 0);
        self.seq.store(seq0 +% 1, .monotonic);
        // Release on each value orders the odd seq before it, so a reader
        // that sees any new value also sees the write in progress.
        for (&self.vals, v) |*slot, x| slot.store(x, .release);
        self.seq.store(seq0 +% 2, .release);
    }

    pub fn read(self: *const ShaderColors) Snapshot {
        while (true) {
            const s1 = self.seq.load(.acquire);
            if (s1 & 1 != 0) {
                std.atomic.spinLoopHint();
                continue;
            }
            var v: [4]u32 = undefined;
            for (&v, &self.vals) |*x, *slot| x.* = slot.load(.acquire);
            const s2 = self.seq.load(.monotonic);
            if (s1 != s2) continue;
            std.debug.assert(s2 & 1 == 0);
            return .{ .default_fg = v[0], .default_bg = v[1], .cursor = v[2], .cursor_text = v[3] };
        }
    }
};

/// Admits a "move" mouse event only when it names a different cell than the
/// last one admitted, and none while 'mousemoveevent' is off. A motion
/// while it is off forgets the last cell, and so does a button event: Neovim
/// compares a move with the last button event or move (not the wheel), so after
/// a drag the cell last moved to is news again.
/// The cell is packed into one atomic word (grid, row and col truncated to
/// 32/16/16 bits): a collision only drops a duplicate-looking event.
pub const MouseMoveFilter = struct {
    const none: u64 = std.math.maxInt(u64);
    last: std.atomic.Value(u64) = .init(none),

    pub fn admit(self: *MouseMoveFilter, enabled: bool, grid_id: i64, row: i32, col: i32) bool {
        if (!enabled) {
            self.forget();
            return false;
        }
        const key: u64 = (@as(u64, @as(u32, @truncate(@as(u64, @bitCast(grid_id))))) << 32) |
            (@as(u64, @as(u16, @truncate(@as(u32, @bitCast(row))))) << 16) |
            @as(u64, @as(u16, @truncate(@as(u32, @bitCast(col)))));
        return self.last.swap(key, .monotonic) != key;
    }

    pub fn forget(self: *MouseMoveFilter) void {
        self.last.store(none, .monotonic);
    }
};

test "wantsMouseMove follows the option and forgets the cell while it is off" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try std.testing.expect(!core.wantsMouseMove());
    core.grid.mouse_move_event.store(true, .release);
    try std.testing.expect(core.wantsMouseMove());
    try std.testing.expect(core.mouse_move_filter.admit(true, 2, 3, 4));
    // On, asking leaves the cell alone; off, the motion forgets it.
    try std.testing.expect(core.wantsMouseMove());
    try std.testing.expect(!core.mouse_move_filter.admit(true, 2, 3, 4));
    core.grid.mouse_move_event.store(false, .release);
    try std.testing.expect(!core.wantsMouseMove());
    try std.testing.expect(core.mouse_move_filter.admit(true, 2, 3, 4));
}

test "MouseMoveFilter: off sends nothing, on sends once per cell" {
    var f: MouseMoveFilter = .{};
    try std.testing.expect(!f.admit(false, 2, 3, 4));
    try std.testing.expect(f.admit(true, 2, 3, 4));
    try std.testing.expect(!f.admit(true, 2, 3, 4)); // same cell: deduped
    try std.testing.expect(f.admit(true, 2, 3, 5)); // column changed
    try std.testing.expect(f.admit(true, 2, 4, 5)); // row changed
    try std.testing.expect(f.admit(true, 5, 4, 5)); // grid changed, same cell
    try std.testing.expect(f.admit(true, 2, 4, 5)); // and back
    // A motion while the option is off forgets the cell: the next one with it
    // on is reported even on the same cell.
    try std.testing.expect(!f.admit(false, 2, 4, 5));
    try std.testing.expect(f.admit(true, 2, 4, 5));
    // So does a button event.
    f.forget();
    try std.testing.expect(f.admit(true, 2, 4, 5));
}

/// What the "zonvie_hscroll" reporter (rpc_session) sends for a 'nowrap'
/// window. Values are the levels of zonvie_core_set_horizontal_scroll_report.
pub const HorizontalScrollReport = enum(u8) {
    off = 0,
    /// The whole view: `content_cols` is the longest shown line, measured
    /// on every scroll and text change. For a horizontal scrollbar.
    view = 1,
    /// The shift alone: nothing is measured and text changes are not
    /// followed; `content_cols` is only a lower bound (what the view shows).
    /// For easing a sideways scroll without the bar.
    shift = 2,

    /// Pre: none. Any level past the known ones reads as `view`, the level
    /// that leaves nothing out.
    pub fn fromLevel(level: i32) HorizontalScrollReport {
        return switch (level) {
            0 => .off,
            2 => .shift,
            else => .view,
        };
    }
};

pub const Core = struct {
    pub const MAX_WRITE_QUEUE_SIZE: usize = 4 * 1024 * 1024; // 4MB cap for write queue
    const UI_STATE_WRITE_RESERVE_SIZE: usize = 64 * 1024;
    const MAX_TOTAL_WRITE_QUEUE_SIZE: usize = MAX_WRITE_QUEUE_SIZE + UI_STATE_WRITE_RESERVE_SIZE;
    const UI_STATE_RPC_STACK_SIZE: usize = 256;
    const WriteClass = enum { normal, ui_state };

    alloc: std.mem.Allocator,
    cb: Callbacks,
    ctx: ?*anyopaque,

    /// Which grid the frontend last received the cursor on, grid 1 included.
    /// grid_mu.
    cursor_owner: flush.CursorOwnership = .{},
    /// The main window's scrollbar grid while the cursor is elsewhere (see
    /// tryScrollbarGridForSurface). grid_mu.
    main_scrollbar_grid: i64 = 1,
    pre_cmdline_cursor_grid: i64 = 1, // Cursor grid before cmdline was shown (for restoring after cmdline closes)
    pre_cmdline_cursor_row: u32 = 0,
    pre_cmdline_cursor_col: u32 = 0,

    log: Logger,
    grid: Grid,
    hl: Highlights,

    // Reusable vertex buffers (avoid alloc/free on every flush)
    cursor_verts: std.ArrayListUnmanaged(c_api.Vertex) = .empty,

    row_verts: std.ArrayListUnmanaged(c_api.Vertex) = .empty,

    /// Per-grid mirror of the atlas rows every grid is currently showing.
    /// Reclamation decides liveness from what the frontend holds, and every
    /// grid emits its own rows, so no single mirror can answer for the screen.
    /// Only the glyph UV is kept, not the vertices: that is all shelf
    /// resolution needs, and it is orders of magnitude smaller.
    glyph_mirror: std.AutoHashMapUnmanaged(i64, GlyphMirror) = .{},
    /// The row buffer currently being composed. A row reaches its grid's mirror
    /// only once finished, so without this the mid-flush collection would
    /// reclaim shelves the in-progress row already points into. A pointer, not
    /// a slice: the list grows as the row is built.
    inflight_row_verts: ?*const std.ArrayListUnmanaged(c_api.Vertex) = null,
    /// Set when the frontend declined to publish a frame this core had already
    /// regenerated rows for: the mirrors then describe the refused frame rather
    /// than the screen, so they cannot prove a shelf is unreferenced. Cleared
    /// by the next accepted publication.
    display_mirror_stale: bool = false,
    /// UVs of rows a row-shift hint vacated. macOS keeps drawing a retained
    /// copy of such a row out of its own buffer ring for a few frames after
    /// this core stopped mirroring it, so those shelves must stay live.
    retained_uv_shadow: [retained_shadow_slots]std.ArrayListUnmanaged(f32) = @splat(.empty),
    retained_shadow_age: [retained_shadow_slots]u8 = @splat(retained_shadow_expiry),
    retained_shadow_next: usize = 0,
    /// UVs a mirrored row showed before this flush rewrote it. The frontend
    /// keeps drawing them until the flush commits, so the mid-flush collection
    /// counts them live. Reset when the next flush starts.
    flush_replaced_uvs: std.ArrayListUnmanaged(f32) = .empty,
    /// A replaced row could not be recorded: liveness is incomplete until reset.
    flush_replaced_uvs_lost: bool = false,
    flush_vertex_count_aggregate: usize = 0,
    vertex_budget_transaction_active: bool = false,
    vertex_budget_touched_grid_head: ?i64 = null,

    // Reusable scratch buffers (zero-allocation hot path)
    row_cells: RenderCells = .{},
    grid_entries: c_api.render_layout.List(GridEntry) = .{},
    key_buf: std.ArrayListUnmanaged(u8) = .empty,
    /// The last guifont a redraw batch set, applied by the flush that follows
    /// (flush.FlushCtx.applyPendingGuifont). Redraw thread only.
    pending_guifont: std.ArrayListUnmanaged(u8) = .empty,
    pending_guifont_set: bool = false,
    // Guards key_buf: sendInput/sendKeyEvent may now be called from a
    // frontend-owned display-link thread (macOS key-repeat synthesis) as
    // well as the normal per-keystroke caller, so the shared scratch buffer
    // is no longer single-writer. nextMsgId() (atomic) and sendRaw()'s
    // write_queue_mu are already safe for concurrent callers.
    key_buf_mu: std.Io.Mutex = .init,

    msgid: std.atomic.Value(i64) = std.atomic.Value(i64).init(1),

    // Writer thread: non-blocking stdin writes via dedicated thread.
    // sendRaw() enqueues data here; writerThreadFn drains to stdin pipe.
    // Lock order: grid_mu must be acquired before write_queue_mu if both are needed.
    write_queue_mu: std.Io.Mutex = .init,
    write_queue_cond: std.Io.Condition = .init,
    write_queue: std.ArrayListUnmanaged(u8) = .empty,
    // The writer swaps the active FIFO with this spare and performs transport
    // I/O without holding write_queue_mu. Both buffers permanently reserve
    // UI_STATE_WRITE_RESERVE_SIZE bytes so focus/resize can join the same FIFO
    // without allocation even when normal traffic reaches its 4 MiB cap.
    write_spare_queue: std.ArrayListUnmanaged(u8) = .empty,
    write_queue_normal_bytes: usize = 0,
    write_queue_ui_state_bytes: usize = 0,
    write_queue_closed: bool = false,
    writer_failed: bool = false,
    writer_thread: ?std.Thread = null,
    writer_cancel_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    writer_exited: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),

    // Mutex to protect grid state access from concurrent RPC and UI threads.
    grid_mu: std.Io.Mutex = .init,

    // The message anchor each flush publishes (publishMsgAnchorLocked) for
    // the frontends' message placement. Its own lock, never held with any
    // other taken after it: a frontend reads it without grid_mu, which a
    // flush on another thread may hold. Null until the first flush.
    msg_anchor_mu: std.Io.Mutex = .init,
    msg_anchor: ?c_api.MsgAnchor = null,

    // Mutex to protect stdin_file close-and-null (POSIX socket transport
    // aliases stdin/stdout on one fd). Prevents race between stop() and
    // cleanupSession() closing the same fd. Both must serialize via this mutex.
    stdin_close_mu: std.Io.Mutex = .init,

    stop_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    // stop() owns all Core resource teardown, not just thread shutdown.  It can
    // therefore run exactly once even though the public C API permits the
    // common stop(); destroy(); sequence.  Values: 0 = active, 1 = teardown in
    // progress, 2 = teardown complete.
    stop_state: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),

    /// Set to true after nvim_ui_attach completes successfully.
    ui_attached: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// RPC-thread-owned redraw recovery state. A failed batch poisons the
    /// current UI attachment until a tracked detach/reset/attach cycle creates
    /// a fresh protocol epoch.
    redraw_recovery_state: RedrawRecoveryState = .healthy,
    redraw_recovery_msgid: i64 = 0,
    redraw_recovery_failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    redraw_recovery_attach_rows: u32 = 0,
    redraw_recovery_attach_cols: u32 = 0,
    redraw_recovery_attempts: u8 = 0,
    /// Stores pending focus state when setFocus is called before ui_attach.
    /// 0 = no pending, 1 = pending focus gained, 2 = pending focus lost.
    pending_focus: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    pending_focus_sequence: u64 = 0,
    thread: ?std.Thread = null,
    // Stable identity of the RPC run-loop thread. redraw_thread_id only covers
    // the intervals which hold grid_mu; callbacks such as on_exit run outside
    // those intervals and must still avoid joining their own thread in stop().
    rpc_thread_id: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    // Serializes publication, signaling, and withdrawal of child_handle.
    // cleanup claims the handle before Child.wait()/kill() can reap/close it,
    // so a concurrent stop can never signal a recycled PID/HANDLE.
    child_handle_mu: std.Io.Mutex = .init,
    child_handle: ?std.process.Child.Id = null,
    stdin_file: ?Stream = null,
    stdout_file: ?Stream = null,
    stderr_file: ?Stream = null,
    stderr_thread: ?std.Thread = null,
    /// Heap-allocated state shared with the stderr pump thread.
    /// Lifetime: created at session spawn, freed by the pump thread's
    /// run() defer block on exit. This back-pointer in Core is just a
    /// handle for cleanupSession to call detachFromCore() before the
    /// pump might outlive Core (`:connect` orphan path). Always null
    /// it after detach / join — the pump destroys the struct itself.
    stderr_pump: ?*rpc_session.StderrPump = null,
    /// POSIX-only wait service allocated and started with each spawned child.
    /// Preserved children transfer waitpid ownership here without allocating
    /// during cleanup or depending on stderr EOF.
    child_reaper: ?*rpc_session.ChildReaper = null,
    child_reaper_thread: ?std.Thread = null,

    /// Transport mode of the current session. Protected by stdin_close_mu;
    /// teardown must retain a snapshot before releasing that mutex.
    /// .pipes: spawned child + 3 pipes (stdin/stdout/stderr separate handles).
    /// .socket: connected to a running nvim via TCP/Unix socket. In this mode
    /// stdin_file and stdout_file alias the same fd; close() must run only
    /// once and stderr_file is null.
    transport_kind: TransportKind = .pipes,

    /// Owning pointer to the Windows named-pipe wrapper for the current
    /// session, when transport_kind == .socket and the platform is Windows.
    /// stdin_file / stdout_file's `Stream.close()` calls
    /// `WindowsOverlappedPipe.closeHandles()` which only fires
    /// `CancelIoEx` to abort pending overlapped I/O — neither the pipe
    /// HANDLE nor the event HANDLEs are closed there, because closing
    /// a HANDLE another thread is still using as the file argument to
    /// `GetOverlappedResult` (or as the wait HANDLE for an overlapped
    /// completion event) is undefined behavior per MSDN. The pipe
    /// HANDLE, the event HANDLEs, and the heap-allocated wrapper are
    /// all released exactly once via `session_pipe.destroy()` from
    /// cleanupSession, AFTER the writer / stderr threads have been
    /// joined. Without this separation, stop()/cleanupSession would
    /// close those HANDLEs and `alloc.destroy(self)` while the writer
    /// thread was still mid-writeAll(), corrupting kernel state and
    /// heap memory. Null on POSIX and on spawn-mode sessions.
    session_pipe: ?*rpc_transport.WindowsOverlappedPipe = null,

    /// Set by handleRestartEvent / handleConnectEvent to the next session's
    /// listen address (owned). Observed by the RPC run loop after the
    /// current session terminates; when non-null, the loop reconnects to
    /// this address instead of firing on_exit. Cleared once the next
    /// session is established.
    restart_pending_addr: ?[]u8 = null,

    /// Distinguishes how `restart_pending_addr` was queued:
    ///   - false (default): set by handleRestartEvent. The old nvim died
    ///     and a new instance came up at this address; if connecting back
    ///     fails, falling through to spawn the original argv is the
    ///     correct recovery (the user lost their session anyway).
    ///   - true: set by handleConnectEvent. `:connect` is a hot-swap that
    ///     orphans the old nvim (still alive headless on its own listen
    ///     socket); if connecting to the NEW server fails, spawning a
    ///     fresh local nvim would orphan the user's editing session in
    ///     the old nvim while opening a wholly different blank session.
    ///     Exit the run loop instead so the frontend can surface the
    ///     failure.
    /// Consumed (reset to false) by the run loop alongside
    /// restart_pending_addr.
    restart_pending_is_connect_hotswap: bool = false,

    /// The `detach` the `restart` event's chan_config broadcast for this
    /// channel, restored on the new socket session with nvim_chan_set before
    /// nvim_ui_attach (as Neovim's TUI does). Null when the server sent no
    /// dict (pre-0.12 event shape) or the pending reconnect is a `:connect`.
    /// Consumed by the run loop together with restart_pending_addr.
    restart_chan_detach: ?bool = null,

    /// Set by handleConnectEvent. When true, the run loop's cleanup must
    /// NOT wait on or kill the spawned child — `:connect` is a hot-swap
    /// where the old nvim stays alive headless and would otherwise make
    /// child.wait() block forever. The handle is dropped (orphaned).
    /// Consumed (reset to false) by the run loop before the next iteration.
    connect_keeps_child_alive: bool = false,

    /// Set by the `error_exit` event with status 0: the server detached this
    /// UI (`:detach`) and keeps running. The channel closes next, and the
    /// spawned child must then be handed off rather than waited for, or
    /// child.wait() blocks for as long as the server lives and on_exit never
    /// fires. Consumed by the run loop when the session ends.
    server_detached_ui: bool = false,

    drawable_w_px: u32 = 1,
    drawable_h_px: u32 = 1,
    cell_w_px: u32 = 1,
    cell_h_px: u32 = 1,

    /// Extra pixels between lines (Neovim 'linespace').
    linespace_px: i32 = 0,

    /// Set by zonvie_core_abort_flush() from on_flush_begin callback.
    /// When true, the flush pipeline skips vertex generation and atlas operations.
    /// Reset at the start of each flush cycle before on_flush_begin is called.
    flush_aborted: bool = false,
    /// Row ledgers as they stood before the current flush first wrote them,
    /// saved per grid on that first write (saveLedgerOnFirstWrite). Restoring
    /// them makes the core's accounting match the frame the frontend still has
    /// on screen after it declined to commit. Entries and their buffers are
    /// reused across flushes; a steady-state flush allocates nothing here.
    flush_main_ledger: SavedLedger = .{},
    flush_subgrid_ledgers: std.AutoHashMapUnmanaged(i64, SavedLedger) = .empty,
    /// A ledger could not be saved this attempt; a refusal then falls back to
    /// invalidating every ledger.
    flush_ledger_journal_failed: bool = false,
    /// False when aborting cannot be healed by retrying the same state (for
    /// example, a fixed resource budget was exceeded).
    flush_retryable: bool = true,

    /// Set when an atlas reset is detected during the DEFERRED external-grid
    /// pass (emitGrids, runs after on_flush_end's LIFO defer
    /// ordering puts it before the callback but after the main row-mode loop
    /// already dispatched this flush's main vertices with pre-reset UVs).
    /// markAllDirty() alone only schedules a correct resend for the NEXT
    /// flush — it cannot undo already-dispatched on_vertices_row calls for
    /// THIS flush, whose vertices would otherwise be committed alongside the
    /// just-reset (differently-packed) atlas texture: one frame of visible
    /// glyph corruption. Read by frontends via
    /// zonvie_core_flush_had_atlas_corruption() (while grid_mu is still
    /// held, from on_flush_end) to cancel the current flush's commit
    /// entirely instead of presenting it. Reset at the start of each flush
    /// cycle, same as flush_aborted.
    flush_atlas_corrupted: bool = false,

    init_rows: u32 = 24,
    init_cols: u32 = 80,

    // Synchronization for delaying nvim_ui_attach until actual layout is known.
    // The RPC thread waits on ui_attach_cond before sending nvim_ui_attach.
    // Call notifyLayoutReady() from the UI thread after renderer init.
    ui_attach_mutex: std.Io.Mutex = .init,
    ui_attach_cond: std.Io.Condition = .init,
    ui_attach_ready: bool = false,
    ui_attach_rows: u32 = 0,
    ui_attach_cols: u32 = 0,

    last_layout_rows: u32 = 0,
    last_layout_cols: u32 = 0,
    /// Main grid sizes this UI asked for that Neovim has not confirmed yet,
    /// oldest first. A grid_resize answering an older request can arrive after
    /// a newer one was sent (a font change re-requests the same window in new
    /// cells), and must not read as Neovim resizing the grid itself. Written
    /// under grid_mu, except by notifyLayoutReady before the attach handoff,
    /// like last_layout_rows/cols.
    requested_main_sizes: LayoutRequestLog = .{},
    // Serializes ui_attached publication and deferred focus/resize state.
    // Lock order when both are needed:
    // pending_resize_mu -> write_queue_mu.
    pending_resize_mu: std.Io.Mutex = .init,
    pending_resize_rows: u32 = 0,
    pending_resize_cols: u32 = 0,
    pending_resize_valid: bool = false,
    pending_resize_sequence: u64 = 0,
    pending_ui_state_sequence: u64 = 0,
    // Latest layout requested by the frontend, retained even after a resize
    // was successfully enqueued. A reconnect may discard the old session's
    // writer queue, so resetSessionState seeds the new attach from this value.
    desired_resize_rows: u32 = 0,
    desired_resize_cols: u32 = 0,
    missing_glyph_log_count: u32 = 0,

    // Per-flush atlas/callback aggregation (reset at flush start, dumped at flush end).
    // Per-glyph log lines would dominate the trace; aggregating here gives one
    // [perf] atlas line per flush with rasterize / upload / pack totals.
    perf_rasterize_ns_total: u64 = 0,
    perf_upload_ns_total: u64 = 0,
    perf_pack_ns_total: u64 = 0,
    perf_rasterize_calls: u32 = 0,
    perf_upload_calls: u32 = 0,
    perf_atlas_create_calls: u32 = 0,
    perf_atlas_create_ns_total: u64 = 0,
    // Cumulative (never reset per-flush, unlike the counters above) count of
    // atlas-full resets specifically -- i.e. packAndUploadBitmap's shelf
    // packer running out of room mid-flush, as opposed to a reset caused by
    // font/scale change. Incremented unconditionally (cheap integer add) so
    // it's accurate even if logging is later enabled after resets already
    // happened; only emitting it in the [perf] atlas line is log-gated.
    perf_atlas_full_reset_count: u64 = 0,
    // Runs whose shaping degraded to the per-scalar fallback (no shape callback,
    // callback failure, or an oversized cluster). A frontend shaper regression
    // silently drops every non-ASCII run onto that path, so it needs a signal.
    // Incremented unconditionally; only its [perf] line is log-gated.
    perf_shape_fallback_runs: u64 = 0,
    // Bumped by EVERY resetCoreAtlas() call, regardless of why (packer-full
    // during packAndUploadBitmap, explicit zonvie_core_invalidate_glyph_cache,
    // onGuifont, DPI/backing-scale change). perf_atlas_full_reset_count only
    // covers the packer-full case — callers that need to detect "did the
    // atlas get reset at all" (e.g. runMsgGridScrollFlush's abort check) must
    // use this instead, or they silently miss the other reset paths.
    atlas_reset_seq: u64 = 0,

    // Cumulative contention stats for the 5 grid_mu tryLock conversions on
    // the input path (mode/cursor-visible, cursor position, msg timeout,
    // note_input_trace, cursor blink). Atomic: these are updated from the
    // UI thread, including on the busy branch where grid_mu itself is NOT
    // held, so an unsynchronized field would race against the core thread's
    // periodic log read below. Read via .load(.monotonic) when emitting the
    // log line; never reset, so the log shows contention rate since app start.
    perf_lock_mode_state: LockContentionStat = .{},
    perf_lock_cursor_pos: LockContentionStat = .{},
    perf_lock_msg_timeout: LockContentionStat = .{},
    perf_lock_input_trace: LockContentionStat = .{},
    perf_lock_cursor_blink: LockContentionStat = .{},
    perf_lock_viewport: LockContentionStat = .{},
    perf_lock_layout: LockContentionStat = .{},
    // ensureGlyphPhase2 / ensureGlyphByID wall time, including dispatch
    // overhead, cache check, and the rasterize/upload/pack subset already
    // accounted for above. (atlas_total_ns - rasterize_ns - upload_ns -
    // pack_ns) reveals pure dispatch overhead — i.e. how much glyph_pass
    // time the atlas-resolve path consumes outside of GPU work.
    perf_atlas_total_ns_total: u64 = 0,
    perf_atlas_total_calls: u32 = 0,

    // Thread ID of the thread currently inside handleRedraw (grid_mu is already held).
    // When updateLayoutPx is called from the SAME thread, it skips locking since
    // that thread already holds grid_mu. Using thread ID instead of a bool prevents
    // the UI thread from incorrectly skipping the lock when the RPC thread is in redraw.
    redraw_thread_id: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    // Tracking for external windows (to detect new/closed external grids)
    known_external_grids: std.AutoHashMapUnmanaged(i64, KnownExtGridInfo) = .{},
    /// Last layer list published per surface, so on_surface_layout only fires
    /// when the list actually changed.
    last_surface_layout: std.AutoHashMapUnmanaged(i64, flush.SurfaceLayoutSig) = .{},
    /// Last iCellText plane layout per surface (flush.noteCellTextPlaneChanges).
    cell_text_plane_sig: std.AutoHashMapUnmanaged(i64, u64) = .{},
    /// Every defined shader chain and the config chain's declaration; the
    /// bit ranges of shader_hl_groups come from it. Guarded by
    /// shader_registry_mu; a write also holds grid_mu (taken first), since
    /// the highlight table must follow the registry within one grid_mu hold.
    shader_registry: shader_registry.Registry,
    /// Lock order: grid_mu, then shader_registry_mu. The C API readers take
    /// this one alone.
    shader_registry_mu: std.Io.Mutex = .init,
    /// grid_mu held. The source last passed to setShaderHlGroupsLocked, put
    /// back into the registry after a session reset clears it.
    shader_default_decl: std.ArrayListUnmanaged(u8) = .empty,
    /// shader_registry_mu held. zonvie.shader._result calls not yet sent:
    /// they wait here until the UI is attached (sendShaderResults).
    shader_nvim_out: rpc.Buf = .empty,
    /// The input flags the frontend last passed to set_shader_inputs_enabled
    /// (the config chain's); the registry's chains add theirs on top.
    shader_default_input_flags: u32 = 0,
    /// grid_mu held. The config chain's declaration did not fit the 32 bits
    /// the chains share; it owns no range until a later one fits.
    shader_default_hl_overflow: bool = false,
    /// Bit i of a cell texel's w -> the group name that owns it, owned copies
    /// (`@zonvie-hl-groups`, ranges assigned by shader_registry). A free bit
    /// is a zero-length name and two bits may share a name; trailing free
    /// bits are cut. At most frontend_rules.max_hl_groups entries.
    shader_hl_groups: std.ArrayListUnmanaged([]u8) = .empty,
    /// Per attr id, the shader_hl_groups bits that id was composed from.
    /// Empty whenever no group is declared, so the flush skips the lookup.
    /// Rebuilt with the glow set and on set_shader_hl_groups, never per flush.
    shader_hl_masks: std.ArrayListUnmanaged(u32) = .empty,
    /// grid_mu held. The declared set awaits its unlink call to Neovim
    /// (sent once attached), and whether one was ever sent, so an emptied
    /// declaration clears the ColorScheme augroup only where it exists.
    shader_hl_unlink_pending: bool = false,
    shader_hl_unlink_sent: bool = false,
    /// Counters the e2e tests read to show that switching chains sends
    /// nothing: unlink calls written to Neovim (sender thread), and calls to
    /// setShaderInputsEnabledLocked, each of which resends all cell text
    /// (grid_mu held).
    shader_hl_unlink_sends: std.atomic.Value(u32) = .init(0),
    shader_input_resets: u32 = 0,
    /// grid_mu held. Whether the last unlink call carried the Tree-sitter
    /// layer with a marker name, so a declaration without any tears it down.
    shader_ts_layer_sent: bool = false,
    /// The Ghostty colour uniforms' source, read by zonvie_shader_fill_colors
    /// from any thread. Written only with grid_mu held.
    shader_colors: ShaderColors = .{},
    /// One row of cell texels (4 u32 per cell) for on_cell_text_row; sized
    /// in onFlush while cell text is on, so the row loop never allocates.
    cell_texel_scratch: std.ArrayListUnmanaged(u32) = .empty,
    layout_budget: c_api.render_layout.Budget = .{},
    /// Persistent build buffer for one surface's layer list; grown on layout
    /// change only, never per flush.
    layout_scratch: c_api.render_layout.List(c_api.Layer) = .{},
    /// Persistent list of the grids that emit their own rows in a flush.
    emit_grid_ids: c_api.render_layout.List(i64) = .{},

    // ext_cmdline UI extension flag (set before start)
    ext_cmdline_enabled: bool = false,

    // ext_popupmenu UI extension flag (set before start)
    ext_popupmenu_enabled: bool = false,

    // ext_messages UI extension flag (set before start)
    ext_messages_enabled: bool = false,

    // ext_tabline UI extension flag (set before start)
    ext_tabline_enabled: bool = false,

    // ext_windows UI extension flag (set before start)
    ext_windows_enabled: bool = false,

    // Throttle for msg_show (noice.nvim-style): delay display to accumulate messages
    // noice.nvim uses 1000/30 = ~33ms throttle by default
    msg_show_pending_since: ?i128 = null, // nanos timestamp when first msg_dirty was set
    /// Whether this notifyMessageChanges cycle has sent on_msg_clear; null
    /// outside a cycle. sendMsgClear sends at most once per cycle.
    msg_clear_sent_in_cycle: ?bool = null,
    msg_show_throttle_ns: i128 = 33 * std.time.ns_per_ms, // 33ms default throttle (matches noice.nvim)
    // Allocation/render failures are retried by the frontend timer. Keep a
    // separate deadline so an already-expired throttle does not spin a full
    // flush at 0-1ms intervals under memory pressure.
    msg_show_retry_at: ?i128 = null,
    msg_show_retry_delay_ns: i128 = 16 * std.time.ns_per_ms,
    msg_history_retry_at: ?i128 = null,
    msg_history_retry_delay_ns: i128 = 16 * std.time.ns_per_ms,

    // Scratch buffer for split-view content. Persistent so repeated `:messages`
    // / `:history` dumps reuse capacity instead of reallocating, and so content
    // is never truncated to fit a fixed stack buffer.
    msg_split_buf: std.ArrayListUnmanaged(u8) = .empty,

    // Per-view lifecycle, one ViewSet per message channel (msg_show and
    // msg_history_show — each has its own grid and auto-hide slot). Routing
    // runs once per cycle and the result lives here; every consumer reads the
    // assignment instead of re-routing. See msg_view.zig.
    msg_views: msg_view.ViewSet = .{},
    history_views: msg_view.ViewSet = .{},

    // Auto-hide deadlines for ext_float grids (nanos timestamp)
    msg_show_auto_hide_at: ?i128 = null, // grid -102 auto-hide deadline
    msg_history_auto_hide_at: ?i128 = null, // grid -103 auto-hide deadline

    // Auto-hide length of the currently shown view (nanos), kept so a hover
    // pause can restart the countdown at full length instead of waiting for
    // the next show cycle. null mirrors "no auto-hide" (timeout=0).
    msg_show_auto_hide_ns: ?i128 = null,
    msg_history_auto_hide_ns: ?i128 = null,

    // Pointer resting on the channel's ext_float window. While set, the view
    // never arms an auto-hide deadline: the user is reading it, or reaching
    // for its copy button.
    msg_show_hovered: bool = false,
    msg_history_hovered: bool = false,

    // The msg_show close button was clicked and the float has not hidden yet.
    // Held apart from msg_show_auto_hide_at, which a show cycle, a scroll
    // pause and a flush abort all rewrite. Cleared only by hideChannelView.
    msg_show_dismiss_requested: bool = false,

    // Scroll state for msg_show ext-float (Zonvie's own grid)
    msg_scroll_offset: u32 = 0, // Current scroll offset (lines from top)
    msg_history_scroll_offset: u32 = 0, // The msg_history float's, likewise
    msg_total_lines: u32 = 0, // Total line count in current message content
    msg_cached_max_width: u32 = 0, // Cached max line width for grid sizing
    msg_scroll_pending: bool = false, // Pending scroll update (for throttling)
    // The cell the last "move" mouse event named (sendMouseMove).
    mouse_move_filter: MouseMoveFilter = .{},
    // The msg panel does not hold msg_scroll_offset's content whole; every
    // flush renders it before committing, and aborts if that fails.
    msg_scroll_render_owed: bool = false,
    msg_scroll_last_send: i128 = 0, // Last vertex send time (nanos)
    msg_scroll_retry_delay_ns: i128 = 16 * std.time.ns_per_ms, // Abort backoff
    // Allocation-free latency samples for the full message-scroll
    // transaction (core regeneration + all frontend flush callbacks).
    msg_scroll_perf_us: [256]u32 = .{0} ** 256,
    msg_scroll_perf_count: u16 = 0,
    msg_scroll_perf_aborted: u16 = 0,

    // Cached line data for msg_show scrolling (avoids re-parsing on every scroll)
    msg_line_cache: std.ArrayListUnmanaged(MsgCachedLine) = .empty,
    msg_line_cache_build: std.ArrayListUnmanaged(MsgCachedLine) = .empty,

    // Track last executed command. Recorded but not yet consumed: the
    // split-view label it was collected for was never wired up.
    last_cmd_buf: [256]u8 = .{0} ** 256,
    last_cmd_len: usize = 0,
    last_cmd_start_time: ?i128 = null, // nanos timestamp when command started

    // Message routing config (loaded from config.toml)
    msg_config: config.Config = .{},
    // Config error notification: true after first notification attempt (prevents retry)
    config_error_sent: bool = false,

    // Windows: config window.blur; macOS: always true. See zonvie_core_set_blur_enabled.
    blur_enabled: bool = false,

    // Inherit CWD from parent process (when true, don't set child cwd to $HOME)
    inherit_cwd: bool = false,

    // Which reporter feeds Grid.horizontal_views; see
    // zonvie_core_set_horizontal_scroll_report.
    horizontal_scroll_report: HorizontalScrollReport = .off,

    // Background opacity for transparency (0.0 = fully transparent, 1.0 = opaque)
    background_opacity: f32 = 1.0,

    // GlyphEntry cache configuration (settable via C API)
    // ASCII cache: 128 * 4 = 512 entries (codepoint 0-127 × 4 style combinations)
    // Non-ASCII cache: hash table for Unicode chars >= 128
    glyph_cache_ascii_size: u32 = 512, // default: 128 ASCII × 4 styles
    // Default sized for a full screen of distinct non-ASCII glyphs: a
    // 53x196 viewport of CJK holds ~5,200, and the 2-way probe needs the
    // table to stay well under half full to keep them. At 512 the working
    // set could not fit at all, so every regeneration re-rasterized the
    // whole screen. ~1.8MB across this and the same-sized by-ID table.
    glyph_cache_non_ascii_size: u32 = 16384,

    // Highlight cache size for flush vertex generation (configurable via [performance] in config.toml)
    hl_cache_size: u32 = 2048, // NOTE: default must match config.zig PerformanceConfig.hl_cache_size

    // Heap-allocated highlight cache buffers (sized by hl_cache_size, allocated on first flush)
    hl_cache_buf: ?[]highlight.ResolvedAttrWithStyles = null,
    hl_valid_buf: ?[]bool = null,
    /// Whether this flush has cleared hl_valid_buf. Its bits are keyed by
    /// Neovim's global hl_id and no hl_attr_define lands inside a flush, so
    /// one clear serves every grid; the first pass to resolve a highlight
    /// clears, and on_flush_end re-arms it.
    hl_valid_cleared_in_flush: bool = false,
    hl_cache_initialized: bool = false,

    // Dynamic glyph caches (allocated on first use, reallocated if size changes)
    glyph_cache_ascii: ?[]c_api.GlyphEntry = null,
    glyph_valid_ascii: ?[]bool = null,
    glyph_cache_non_ascii: ?[]c_api.GlyphEntry = null,
    glyph_keys_non_ascii: ?[]u64 = null,
    glyph_cache_initialized: bool = false,

    // Phase B: Glyph-ID cache (for shaped glyphs; keyed by (glyph_id << 2) | style_index)
    glyph_cache_by_id: ?[]c_api.GlyphEntry = null,
    glyph_keys_by_id: ?[]u64 = null,

    // Phase B: Persistent shaping buffers (reused across flushes, zero per-call alloc)
    shaping_bufs: vertexgen.ShapingBuffers = .{},
    shaping_scalars: std.ArrayListUnmanaged(u32) = .empty,
    shaping_col_widths: std.ArrayListUnmanaged(u32) = .empty,
    /// Maps each shaping_scalars entry back to its composited column index.
    shaping_src_cols: std.ArrayListUnmanaged(u32) = .empty,
    /// Pixels of the last glyph resampled to fit its cells (glyph_fit). Valid
    /// until the next fit; on_atlas_upload reads them synchronously.
    glyph_fit_buf: std.ArrayListUnmanaged(u8) = .empty,
    /// glyph_fit.downscale's intermediate pass; reused across fits.
    glyph_fit_scratch: std.ArrayListUnmanaged(u32) = .empty,

    /// Per-instance emoji cluster context for the current rasterize callback.
    /// Set during flush vertex generation, read by on_rasterize_glyph callbacks.
    emoji_cluster_buf: [16]u32 = undefined,
    emoji_cluster_len: u8 = 0,
    /// The cluster in emoji_cluster_buf is text (a base the primary font
    /// lacks, with combining marks), not emoji: the frontend shapes it with
    /// the font it picks for the base scalar.
    cluster_is_text: bool = false,

    // Phase B: Shaping result cache (4-way set associative, keyed by text content + style)
    shape_cache_size: u32 = 4096, // total entries (configurable via [performance] in config.toml)
    shape_cache_sets: u32 = 2048, // number of sets (power of 2, computed from shape_cache_size)
    shape_cache: ?[]ShapeCacheEntry = null,
    shape_cache_long: [SHAPE_CACHE_LONG_ENTRIES]ShapeCacheLongEntry = @splat(.{}),
    font_generation: u64 = 0,

    // ASCII fast path tables (4 style variants × 128 codepoints, no heap alloc)
    ascii_glyph_ids: [4][128]u32 = .{.{0} ** 128} ** 4,
    ascii_x_advances: [4][128]i32 = .{.{0} ** 128} ** 4,
    ascii_lig_triggers: [4][128]u8 = .{.{0} ** 128} ** 4,
    ascii_tables_valid: bool = false,

    // Phase 2: Core-managed atlas
    atlas_packer: ?shelf_packer.ShelfPacker = null,
    atlas_w: u32 = 2048,
    atlas_h: u32 = 2048,
    atlas_initialized: bool = false,
    atlas_reset_during_flush: bool = false,
    // At the maximum texture size, permit one same-size repack for a fresh
    // capacity observation or an armed delayed recovery. A second full
    // condition in the same transaction is negative-cached to converge.
    atlas_full_resets_this_flush: u8 = 0,
    // A blank GlyphEntry was cached because the maximum-size atlas could not
    // hold it. While that capacity-negative episode is pending, new glyph
    // misses must remain stable until its scheduled recovery deadline. Do not
    // reset eagerly from coarse content revisions: cursor movement, color-only
    // edits, and scrolls would otherwise recreate a maximum atlas every frame.
    atlas_has_capacity_negative: bool = false,
    atlas_negative_retry_grid_rev: u64 = 0,
    atlas_negative_retry_style_rev: u64 = 0,
    atlas_negative_retry_at: ?i128 = null,
    atlas_negative_retry_delay_ns: i128 = 250 * std.time.ns_per_ms,
    atlas_negative_recovery_armed: bool = false,
    // Rasterizer callback failures are independent from atlas capacity. They
    // receive a bounded sequence of idle retries so a temporarily busy
    // frontend recovers, while a permanently unsupported glyph converges.
    transient_glyph_has_negative: bool = false,
    transient_glyph_retry_grid_rev: u64 = 0,
    transient_glyph_retry_style_rev: u64 = 0,
    transient_glyph_retry_at: ?i128 = null,
    transient_glyph_retry_delay_ns: i128 = TRANSIENT_GLYPH_RETRY_INITIAL_NS,
    // Starting delay for the NEXT episode. Persists across episodes and grows
    // when one exhausts its attempts, so a permanently unrasterizable glyph
    // cannot be re-probed at the minimum delay forever. Only a genuine success
    // (finishTransientGlyphRetry) returns it to the initial value.
    transient_glyph_episode_delay_ns: i128 = TRANSIENT_GLYPH_RETRY_INITIAL_NS,
    transient_glyph_retry_attempts: u8 = 0,
    transient_glyph_recovery_armed: bool = false,

    // Set to true after successful start(); prevents post-start setter calls
    started: bool = false,

    // Owned copy of nvim path (kept alive for runLoop thread)
    nvim_path_owned: ?[]const u8 = null,

    is_ssh_mode: bool = false,
    ssh_auth_pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    ssh_auth_done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    // Option-as-Meta setting (0=both, 1=none, 2=only_left, 3=only_right).
    // Updated via RPC notification "zonvie_option_as_meta". Atomic for
    // cross-thread reads from the frontend UI thread.
    option_as_meta: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),

    // Rows one wheel event scrolls: the 'ver' component of Neovim's
    // 'mousescroll'. Seeded with Neovim's own default so the value is usable
    // before the reporter's first notification lands. Updated via RPC
    // notification "zonvie_mousescroll" (see setupMouseScrollReporter); read
    // from the frontend UI thread on every precise scroll event, hence atomic.
    // 'ver:0' disables mouse scrolling in Neovim and reports 0, which the
    // frontend treats as "no row count to reason with".
    mousescroll_ver: std.atomic.Value(u32) = std.atomic.Value(u32).init(3),
    // Columns one horizontal wheel event scrolls: the 'hor' component, from
    // the same reporter. Neovim's default is 6.
    mousescroll_hor: std.atomic.Value(u32) = std.atomic.Value(u32).init(6),
    // Neovim's 'laststatus', which decides whether a split window's statusline
    // goes into its card (split_islands.hasStatus). From the RPC notification
    // "zonvie_laststatus" (setupLastStatusReporter); Neovim's default until then.
    laststatus: std.atomic.Value(u8) = std.atomic.Value(u8).init(2),
    // Where the main surface draws the showing buffer-completion popup's
    // anchor under split islands (flush.popupmenuAnchorPx), x in the high
    // half and y in the low, or popupmenu_anchor_none. Written by the flush
    // that shows or hides the popup; atomic so a frontend reads it from any
    // thread without a lock (zonvie_core_popupmenu_anchor_px).
    popupmenu_anchor_px: std.atomic.Value(u64) = std.atomic.Value(u64).init(popupmenu_anchor_none),
    // Split islands (zonvie_core_set_split_islands); null while off. grid_mu.
    split_islands_cfg: ?SplitIslandsConfig = null,
    // The main surface's split layout the last layer list was placed with,
    // and the windows it was made from (same order as its cards). Null when
    // split islands are off or the layout fell back to one editor card.
    // Written only by flush.collectSurfaceLayers; grid_mu.
    split_layout: ?split_islands.Layout = null,
    split_rects: [split_islands.max_splits]split_islands.SplitRect = undefined,
    /// Why the split windows have the one editor card instead of their own
    /// (flush.updateSplitLayout logs a change of it); null while they have.
    split_refused: ?split_islands.Fallback = null,
    /// The cards' fit last asked of Neovim, until its answer is judged: by
    /// the first flush with grid 1 at that size (flush.updateSplitLayout), or
    /// by a grid 1 size that answers no request (mainGridAnswerLocked), which
    /// also drops a fit a later answer retired. grid_mu.
    split_fit_asked: ?SplitFit = null,
    /// A cards' fit Neovim did not hold: asked for it, the windows ran off
    /// the grid or Neovim gave another size. While a layout's fit is this
    /// one the surface has the editor card (wantedMainGrid). grid_mu.
    split_fit_refused: ?SplitFit = null,
    // The cards, extent, window cell rects and grid 1 size last published by
    // flush.emitSurfaceCards, so it fires only on a change. grid_mu.
    last_cards: [split_islands.max_splits]c_api.Card = undefined,
    last_cards_len: usize = 0,
    last_cards_extent: [2]i32 = .{ 0, 0 },
    last_cards_rects: [split_islands.max_splits]split_islands.SplitRect = undefined,
    last_cards_grid: [2]u32 = .{ 0, 0 },
    last_cards_valid: bool = false,
    // The ids of the function and of the scope holding the cursor, as the
    // Tree-sitter layer numbers them on its cells (shader_ts_layer.lua);
    // 0 = none. From the RPC notification "zonvie_ts_cursor"; read by
    // zonvie_shader_fill_colors on the frontend's render thread.
    ts_cursor_fn: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    ts_cursor_scope: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    // Ids of up to four functions nested in the cursor's function, six
    // bits each: 24 bits, which a float uniform holds exactly.
    ts_cursor_nested: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    // IME preedit-via-extmark state. Written from the frontend UI thread (IME
    // composition callbacks) and also from the RPC thread (resetSessionState
    // on :restart/:connect), so these are atomic.
    preedit_setup_done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false), // hl groups defined
    preedit_visible: std.atomic.Value(bool) = std.atomic.Value(bool).init(false), // an inline preedit extmark is set

    // Quit request msgid (for tracking nvim_exec_lua response)
    // Atomic to avoid data race between UI thread (requestQuit) and RPC thread (handleRpcResponse)
    // 0 means no pending request
    quit_request_msgid: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),

    // In-flight nvim_win_get_config requests for float follows-scroll, msgid
    // -> window handle, and the windows the last redraw batch queued for one.
    // RPC thread only: sent after a redraw batch, answered in
    // handleRpcResponse.
    float_config_requests: std.AutoHashMapUnmanaged(i64, i64) = .{},
    float_config_outbox: std.ArrayListUnmanaged(i64) = .empty,

    // Per-grid fonts. RPC thread only, under grid_mu except the outbox,
    // which sendFontQueries drains after grid_mu is released.
    font_slots: font_slots.Table = .{},
    font_query_msgid: i64 = 0,
    font_query_outbox: std.ArrayListUnmanaged(i64) = .empty,
    // Handles the helper notification named; they skip the throttle once.
    font_query_forced: std.ArrayListUnmanaged(i64) = .empty,
    // Last query time per window (1 s throttle for windows without a font).
    font_query_last_ns: std.AutoHashMapUnmanaged(i64, i128) = .{},
    // try_resize_grid requests sent for per-grid fonts (tests read it).
    font_resize_requests: u64 = 0,
    last_font_resize_rows: u32 = 0,
    last_font_resize_cols: u32 = 0,
    // try_resize_grid requests decided under grid_mu, sent after it is released.
    font_resize_outbox: std.ArrayListUnmanaged(FontResize) = .empty,
    // Held split requests to release on windows that became external,
    // decided under grid_mu, sent after it is released (sendSplitReleases).
    split_release_outbox: std.ArrayListUnmanaged(SplitRelease) = .empty,
    // External-window OS resizes recorded on the UI thread without grid_mu;
    // drainOsResizesLocked moves them into the font state on the RPC thread.
    os_resize_mu: std.Io.Mutex = .init,
    // External windows with an OS resize queued or unanswered
    // (requestTryResizeGrid). Under os_resize_mu.
    os_resizes: [8]OsResize = undefined,
    os_resizes_len: u8 = 0,
    os_resize_pending: [8]FontResize = undefined,
    os_resize_pending_len: u8 = 0,
    os_resize_overflow: bool = false,

    clipboard_setup_done: bool = false,

    // Neon glow configuration (read from vim.g.zonvie_glow)
    // glow_enabled, glow_intensity and glow_radius are atomic: written by RPC thread, read by frontend draw thread.
    glow_enabled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    glow_all: bool = false, // true = apply glow to all cells (groups = "all")
    glow_radius_px_bits: std.atomic.Value(u32) = std.atomic.Value(u32).init(@bitCast(@as(f32, 6.0))),
    glow_intensity_bits: std.atomic.Value(u32) = std.atomic.Value(u32).init(@bitCast(@as(f32, 0.8))),
    glow_hl_ids: ?std.AutoHashMap(u32, void) = null,
    /// Attribute ids already reported by `noteGlowMiss`, so a refusal is said
    /// once rather than per cell per frame.
    glow_miss_seen: std.AutoHashMap(u32, void) = undefined,
    // Owned strings — each element is alloc.dupe'd from RPC response
    glow_group_names: std.ArrayListUnmanaged([]const u8) = .empty,
    // Atomic msgid for tracking pending glow config RPC request (0 = no pending)
    glow_request_msgid: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    // Startup retry counter: decremented on nil response, not on each flush.
    // Needs enough retries for -c commands to execute after Neovim startup.
    glow_startup_retries: u8 = 30,

    pub fn getGlowIntensity(self: *const Core) f32 {
        return @bitCast(self.glow_intensity_bits.load(.acquire));
    }

    pub fn getGlowRadiusPx(self: *const Core) f32 {
        return @bitCast(self.glow_radius_px_bits.load(.acquire));
    }

    /// `radius` as a multiplier on the blur's tap offsets, which is the only
    /// form a Dual Kawase chain can take it in: the chain's depth is fixed, so
    /// what a radius buys is how far each tap reaches.
    ///
    /// The default radius maps to 1.0, so a config that never sets one keeps
    /// exactly the spread the chain had before this was wired up. A smaller
    /// radius concentrates the same light into fewer pixels, which is what
    /// makes it brighter; the clamp keeps the taps close enough together that
    /// the chain still reads as a blur rather than as rings.
    pub fn getGlowRadiusScale(self: *const Core) f32 {
        const default_radius_px: f32 = 6.0;
        return std.math.clamp(self.getGlowRadiusPx() / default_radius_px, 0.33, 2.0);
    }

    pub fn isHardRenderFailure(reason: anyerror) bool {
        return switch (reason) {
            // Reach this through rpc_session's redraw/stream failure handlers.
            error.GridTooLarge, // grid.zig resizeGrid / checkedAggregateCellCount
            error.TooManySubgrids, // grid.zig subgrid insertion
            error.TooManyWindowPlacements, // grid.zig window placement tables
            error.LayoutBudgetExceeded, // render_layout.zig Budget.reserve
            error.MessageTooLarge, // msgpack.zig decode budget
            error.FrameTooLarge, // rpc_session.zig frame buffer cap
            // Reach this from the flush path.
            error.VertexBudgetExceeded, // flush.zig surface/row vertex caps; c_api.zig failHardRender
            error.VertexBudgetExceededPerCallback, // flush.zig per-callback cap
            error.VertexBudgetExceededPerSurface, // flush.zig per-surface cap
            error.VertexBudgetExceededAggregate, // flush.zig aggregate cap
            error.VertexBudgetInvariantViolated, // flush.zig validateCompletedVertexBudget
            error.ShapeCallbackInvalidCount, // flush.zig shaping callback contract
            => true,
            else => false,
        };
    }

    /// Tell the frontend why a callback's work was replaced or dropped.
    pub fn reportCallbackError(self: *Core, code: c_api.CallbackErrorCode, component: []const u8) void {
        const f = self.cb.on_callback_error orelse return;
        f(self.ctx, @intFromEnum(code), component.ptr, component.len);
    }

    /// Record a fixed rendering/resource violation from any flush driver.
    /// The RPC loop observes redraw_recovery_failed and terminates this UI
    /// session instead of retrying state that cannot fit the configured cap.
    pub fn failHardRender(self: *Core, reason: anyerror) void {
        self.log.write("render hard failure: {any}\n", .{reason});
        self.redraw_recovery_failed.store(true, .seq_cst);
        self.ui_attached.store(false, .seq_cst);
    }

    /// Wake a FrameReader blocked after an asynchronous frontend hard failure
    /// without setting stop_flag. The RPC loop must retain ownership of normal
    /// session cleanup and on_exit delivery.
    pub fn wakeRpcReaderForHardFailure(self: *Core) void {
        // Spawn transport: terminating the peer closes its stdout pipe, which
        // is the only portable way to wake a concurrent blocking pipe read.
        self.requestChildTermination();

        // Connect transport: no child owns the peer endpoint, so cancel the
        // local blocking read directly. Keep the Stream published for the RPC
        // thread's cleanup; shutdown/CancelIoEx do not transfer ownership.
        self.stdin_close_mu.lockUncancelable(clock.io());
        defer self.stdin_close_mu.unlock(clock.io());
        if (self.transport_kind != .socket) return;
        if (self.stdin_file) |stream| {
            stream.shutdownIfSocket(true) catch |e| self.log.write(
                "hard-failure wake: socket shutdown failed: {any} (RPC reader stays blocked)\n",
                .{e},
            );
            switch (stream) {
                .win_pipe => stream.close(),
                .file => {},
            }
        }
    }

    pub fn setGlowIntensity(self: *Core, val: f32) void {
        self.glow_intensity_bits.store(@bitCast(val), .release);
    }

    pub fn setGlowRadiusPx(self: *Core, val: f32) void {
        self.glow_radius_px_bits.store(@bitCast(val), .release);
    }

    pub fn init(alloc: std.mem.Allocator, cb: Callbacks, ctx: ?*anyopaque) Core {
        const grid = Grid.init(alloc);
        return .{
            .alloc = alloc,
            .cb = cb,
            .ctx = ctx,
            .log = .{ .cb = cb.on_log, .ctx = ctx },
            .grid = grid,
            .hl = Highlights.init(alloc),
            .glow_miss_seen = std.AutoHashMap(u32, void).init(alloc),
            .shader_registry = shader_registry.Registry.init(alloc),
        };
    }

    /// Lightweight constructor for unit tests. No callbacks, no threads.
    pub fn initForTest(alloc: std.mem.Allocator) Core {
        return .{
            .alloc = alloc,
            .cb = .{},
            .ctx = null,
            .log = .{ .cb = null, .ctx = null },
            .grid = Grid.init(alloc),
            .hl = Highlights.init(alloc),
            .glow_miss_seen = std.AutoHashMap(u32, void).init(alloc),
            .shader_registry = shader_registry.Registry.init(alloc),
        };
    }

    /// Cleanup for test-created Core instances (no threads/processes to join).
    /// Release every heap allocation this Core owns, and reset the released
    /// fields so the Core is safe to reuse for another session.
    ///
    /// Both teardown paths call this. They used to carry separate copies of
    /// the list, and the copies had drifted: the session path also released
    /// nvim_path_owned, restart_pending_addr, known_external_grids and
    /// msg_config, while the test path did not. Nothing leaked, because each
    /// test that populated one of those carried its own release -- fourteen
    /// hand-written defers whose only job was to compensate for the drift.
    ///
    /// Every release here is safe on a Core that never populated the field:
    /// the optional slices are guarded, HashMapUnmanaged.deinit on an empty
    /// map is a no-op, and Config.deinit early-returns when its allocator is
    /// null, which is the case for every test-built config.
    ///
    /// Does NOT take grid_mu. The session path holds it across this call; the
    /// test path has no other threads and takes nothing.
    fn releaseOwnedBuffers(self: *Core) void {
        self.hl.deinit();
        self.grid.deinit();

        // Scratch buffers.
        self.cursor_verts.deinit(self.alloc);
        self.row_verts.deinit(self.alloc);
        self.flush_main_ledger.counts.deinit(self.alloc);
        var subgrid_ledger_it = self.flush_subgrid_ledgers.valueIterator();
        while (subgrid_ledger_it.next()) |entry| entry.counts.deinit(self.alloc);
        self.flush_subgrid_ledgers.deinit(self.alloc);
        self.float_config_requests.deinit(self.alloc);
        self.float_config_outbox.deinit(self.alloc);
        self.font_query_outbox.deinit(self.alloc);
        self.font_query_forced.deinit(self.alloc);
        self.font_query_last_ns.deinit(self.alloc);
        self.font_resize_outbox.deinit(self.alloc);
        self.split_release_outbox.deinit(self.alloc);
        for (&self.retained_uv_shadow) |*shadow| shadow.deinit(self.alloc);
        self.flush_replaced_uvs.deinit(self.alloc);
        self.row_cells.deinit(self.alloc);
        self.grid_entries.deinit();
        self.key_buf.deinit(self.alloc);
        self.pending_guifont.deinit(self.alloc);
        self.write_queue.deinit(self.alloc);
        self.write_spare_queue.deinit(self.alloc);

        // Spawn command copy.
        if (self.nvim_path_owned) |p| {
            self.alloc.free(p);
            self.nvim_path_owned = null;
        }

        // Any pending restart address (queued but never consumed because
        // stop() raced ahead of the run loop's restart handling). Reset the
        // companion hot-swap flag too — the run loop reads them as a pair.
        if (self.restart_pending_addr) |a| {
            self.alloc.free(a);
            self.restart_pending_addr = null;
        }
        self.restart_pending_is_connect_hotswap = false;
        self.restart_chan_detach = null;

        // Shaping buffers.
        self.shaping_bufs.deinit(self.alloc);
        self.shaping_scalars.deinit(self.alloc);
        self.shaping_col_widths.deinit(self.alloc);
        self.shaping_src_cols.deinit(self.alloc);
        self.glyph_fit_buf.deinit(self.alloc);
        self.glyph_fit_scratch.deinit(self.alloc);

        // Glow state.
        self.freeGlowGroupNames();
        self.glow_group_names.deinit(self.alloc);
        if (self.glow_hl_ids) |*m| m.deinit();
        self.glow_hl_ids = null;
        self.glow_miss_seen.deinit();

        // Session state.
        self.known_external_grids.deinit(self.alloc);
        self.known_external_grids = .{};
        {
            var mirror_it = self.glyph_mirror.valueIterator();
            while (mirror_it.next()) |m| m.deinit(self.alloc);
            self.glyph_mirror.deinit(self.alloc);
            self.glyph_mirror = .{};
        }
        flush.releaseSurfaceLayouts(self);
        self.last_surface_layout.deinit(self.alloc);
        self.last_surface_layout = .{};
        self.cell_text_plane_sig.deinit(self.alloc);
        self.cell_text_plane_sig = .{};
        self.freeShaderHlGroups();
        self.shader_hl_groups.deinit(self.alloc);
        self.shader_registry.deinit();
        self.shader_registry = shader_registry.Registry.init(self.alloc);
        self.shader_default_decl.deinit(self.alloc);
        self.shader_default_decl = .empty;
        self.shader_nvim_out.deinit(self.alloc);
        self.shader_nvim_out = .empty;
        self.shader_hl_masks.deinit(self.alloc);
        self.cell_texel_scratch.deinit(self.alloc);
        self.layout_scratch.deinit();
        self.emit_grid_ids.deinit();
        self.msg_line_cache.deinit(self.alloc);
        self.msg_line_cache = .empty;
        self.msg_line_cache_build.deinit(self.alloc);
        self.msg_line_cache_build = .empty;
        self.msg_split_buf.deinit(self.alloc);
        self.msg_split_buf = .empty;
        // Full reset, not just deinit: ViewSet.deinit frees the assignment
        // but keeps per-view state, and a stale `visible` flag would make the
        // next session's first empty cycle issue a spurious hide.
        self.msg_views.deinit(self.alloc);
        self.msg_views = .{};
        self.history_views.deinit(self.alloc);
        self.history_views = .{};
        self.msg_config.deinit();
        self.msg_config = .{};

        // Caches.
        self.deinitHlCache();
        self.deinitGlyphCache();
    }

    pub fn deinitForTest(self: *Core) void {
        self.releaseOwnedBuffers();
    }

    pub fn start(self: *Core, nvim_path: []const u8, rows: u32, cols: u32) !void {
        self.init_rows = rows;
        self.init_cols = cols;
        // Copy nvim_path so it outlives the caller's scope (thread safety)
        self.nvim_path_owned = self.alloc.dupe(u8, nvim_path) catch null;
        self.thread = try std.Thread.spawn(.{}, runLoop, .{self});
        self.started = true;
    }

    /// Start in connect mode: attach to a Neovim server already listening
    /// at `listen_addr` (TCP `host:port` or Unix socket path) instead of
    /// spawning a child. Used by both the future "connect to running
    /// nvim" CLI flag and as the initial entry that the runLoop already
    /// supports via the `:restart` machinery.
    ///
    /// nvim_path_owned is left empty so the connect-failure fall-through
    /// inside runLoop does NOT silently spawn a local nvim — that would
    /// surprise a caller who explicitly opted into connect mode.
    pub fn startConnect(self: *Core, listen_addr: []const u8, rows: u32, cols: u32) !void {
        self.init_rows = rows;
        self.init_cols = cols;
        self.nvim_path_owned = self.alloc.dupe(u8, "") catch null;
        // Pre-populate restart_pending_addr so the run loop's first
        // iteration takes the connect path. Same machinery as `:restart`.
        self.restart_pending_addr = try self.alloc.dupe(u8, listen_addr);
        self.thread = try std.Thread.spawn(.{}, runLoop, .{self});
        self.started = true;
    }

    /// Reset session-scoped state between RPC sessions (called by the run
    /// loop when transitioning to the next session for `:restart` /
    /// `:connect`). Clears transient flags, in-flight RPC msgids, and
    /// every piece of state tied to the previous server's grid_id space
    /// or UI overlays so the new session starts from a clean slate.
    ///
    /// Channel-bound state (cleared here):
    ///   - external windows + their grid registry (existing, see below)
    ///   - composited grid layout: sub_grids / win_pos / grid_win_ids /
    ///     win_layer / viewport(_margins) / cell_overflow / grid_metrics.
    ///     The new server never sends grid_destroy for grid_ids it does
    ///     not know about, so leftover entries would be rendered as
    ///     stale floats (flush.zig's main rebuild) and reported as visible
    ///     by getVisibleGridsSnapshotLocked (hit-testing).
    ///   - ext UI state: cmdline_states / cmdline_block / popupmenu /
    ///     tabline_state / message_state / msg_history_state. The new
    ///     server does not send hide events for overlays it never
    ///     created.
    ///   - cursor state: cursor_grid may point at a now-deleted sub_grid.
    ///   - Core-side flush bookkeeping: last_sent_*_rev, msg throttle
    ///     state, last_cmd snapshot, popupmenu Lua-mirror handles,
    ///     pre_cmdline cursor snapshot.
    ///
    /// Frontend overlay teardown:
    ///   - external_grids cleanup below already fires on_external_window_close
    ///     for cmdline / popupmenu / message / msg_history overlays
    ///     (those use external grid_ids -100..-103).
    ///   - tabline lives outside that path, so on_tabline_hide is fired
    ///     explicitly. on_popupmenu_hide / on_msg_clear are also fired
    ///     defensively in case the frontend tracks overlay state outside
    ///     the external-grid path.
    ///
    /// Preserved intentionally:
    ///   - global grid (id=1) cells/dimensions: the new server overwrites
    ///     them via grid_resize + grid_line right after attach. The
    ///     frontend's last committed frame keeps the screen visually
    ///     stable in the gap (no flush runs between sessions).
    ///   - atlas / glyph caches / shape cache: keyed by content + style
    ///     + font_generation; valid as long as font is unchanged.
    ///   - mode info / cursor shape: replaced by the new session's
    ///     mode_info_set + mode_change. (cursor_visible is NOT: only
    ///     busy_start/busy_stop write it, so Grid.resetForNewSession resets it.)
    ///   - layout dimensions (last_layout_rows/cols, init_rows/cols).
    ///
    /// EXCEPTION: external windows (multigrid windows mapped to OS-level
    /// windows by the frontend) ARE channel-bound. The new server uses a
    /// fresh grid_id space, so old grid_ids in known_external_grids /
    /// grid.external_grids would never receive grid_resize from the new
    /// server and never appear in the closed-detection diff at
    /// flush.notifyExternalWindowChanges. Without explicit teardown, the
    /// stale OS windows remain visible holding dead grid state. Fire
    /// on_external_window_close for each known grid_id and clear both
    /// maps before the next session.
    ///
    /// MUST be called only from the RPC thread, after the previous
    /// session's writer thread has been joined and pipes/sockets closed.
    pub fn resetSessionState(self: *Core) void {
        self.resetProtocolState(true);
    }

    /// Reset a poisoned redraw attachment without touching the live RPC
    /// transport or writer queue. Called only after nvim_ui_detach has replied,
    /// so no event from the old UI epoch can race this reset.
    pub fn resetRedrawProtocolState(self: *Core) void {
        self.resetProtocolState(false);
    }

    fn resetProtocolState(self: *Core, reset_transport: bool) void {
        // UI attachment must be re-issued after reconnect.
        self.pending_resize_mu.lockUncancelable(clock.io());
        self.ui_attached.store(false, .seq_cst);
        const desired_rows = if (self.desired_resize_rows != 0)
            self.desired_resize_rows
        else
            self.last_layout_rows;
        const desired_cols = if (self.desired_resize_cols != 0)
            self.desired_resize_cols
        else
            self.last_layout_cols;
        if (desired_rows != 0 and desired_cols != 0) {
            self.pending_resize_rows = desired_rows;
            self.pending_resize_cols = desired_cols;
            self.pending_resize_valid = true;
            self.pending_resize_sequence = self.nextPendingUiStateSequenceLocked();
        }
        if (reset_transport) {
            self.pending_focus.store(0, .seq_cst);
            self.pending_focus_sequence = 0;
        }
        self.pending_resize_mu.unlock(clock.io());

        // Preedit highlight groups and namespace live in the dead session;
        // re-define them and re-place the extmark on the next composition.
        self.preedit_setup_done.store(false, .monotonic);
        self.preedit_visible.store(false, .monotonic);

        // The next server has seen no pointer position yet. Its attach sends
        // the option again; until then a motion must not record a cell.
        self.grid.mouse_move_event.store(false, .release);
        self.mouse_move_filter.forget();

        if (reset_transport) {
            // Channel-bound state.
            self.clipboard_setup_done = false;
            self.redraw_recovery_state = .healthy;
            self.redraw_recovery_msgid = 0;
            self.redraw_recovery_failed.store(false, .seq_cst);
            self.redraw_recovery_attach_rows = 0;
            self.redraw_recovery_attach_cols = 0;
            self.redraw_recovery_attempts = 0;

            // In-flight RPC IDs from the dead channel — drop tracking so any
            // stale response from the new server cannot match.
            self.quit_request_msgid.store(0, .release);
            self.glow_request_msgid.store(0, .release);
            self.float_config_requests.clearRetainingCapacity();
            self.font_query_msgid = 0;

            self.glow_startup_retries = 30;
            self.ssh_auth_pending.store(false, .seq_cst);
            self.ssh_auth_done.store(false, .seq_cst);

            // Transport handles are already closed by cleanupSession.
            self.stdin_close_mu.lockUncancelable(clock.io());
            self.transport_kind = .pipes;
            self.stdin_close_mu.unlock(clock.io());

            // Re-arm the writer queue for the next session.
            self.write_queue_mu.lockUncancelable(clock.io());
            self.write_queue_closed = false;
            self.writer_failed = false;
            self.write_queue.clearRetainingCapacity();
            self.write_spare_queue.clearRetainingCapacity();
            self.write_queue_normal_bytes = 0;
            self.write_queue_ui_state_bytes = 0;
            self.write_queue_mu.unlock(clock.io());
        }

        // === Grid-protected critical section ===
        //
        // Everything below mutates state that the frontend reads under
        // grid_mu via the public C API (`zonvie_core_get_visible_grids`,
        // viewport / cursor lookups, message tick, etc.). Without this
        // lock, a frontend reader holding grid_mu could race with us
        // clear/deinit'ing AutoHashMap nodes or sub_grid cell buffers.
        //
        // Locking contract (matches handleRedraw at rpc_session.zig:849):
        // frontend callbacks (on_external_window_close, on_tabline_hide,
        // on_popupmenu_hide, on_msg_clear) execute while grid_mu is held.
        // Callbacks MUST NOT call zonvie_core_get_* or any other API that
        // re-acquires grid_mu, otherwise this thread will deadlock against
        // its own lock.
        //
        // The `defer unlock` covers every early return path here (none
        // exist today, but future edits stay safe).
        self.grid_mu.lockUncancelable(clock.io());
        defer self.grid_mu.unlock(clock.io());

        // Tear down channel-bound external-window state. See doc comment
        // above for the rationale (new server's grid_id space is fresh,
        // so any stale grid_id left in these maps can later be matched
        // against an unrelated win_pos / grid_resize from the new server
        // and silently re-promote a normal window to "external", or feed
        // a stale target size into the next win_external_pos diff).
        //
        // Fire close callbacks first so the frontend can dismiss its OS
        // windows; then clear every channel-bound map so the new session
        // starts with an empty external-grid registry.
        if (self.known_external_grids.count() > 0) {
            const closed_count = self.known_external_grids.count();
            if (self.cb.on_external_window_close) |cb| {
                var it = self.known_external_grids.keyIterator();
                while (it.next()) |grid_id_ptr| {
                    cb(self.ctx, grid_id_ptr.*);
                }
            }
            self.log.write("resetSessionState: closed {d} external windows from previous session\n", .{closed_count});
        }
        self.known_external_grids.deinit(self.alloc);
        self.known_external_grids = .{};
        {
            var mirror_it = self.glyph_mirror.valueIterator();
            while (mirror_it.next()) |m| m.deinit(self.alloc);
            self.glyph_mirror.deinit(self.alloc);
            self.glyph_mirror = .{};
        }
        flush.releaseSurfaceLayouts(self);
        self.last_surface_layout.deinit(self.alloc);
        self.last_surface_layout = .{};
        self.cell_text_plane_sig.deinit(self.alloc);
        self.cell_text_plane_sig = .{};
        // Attr ids belong to the old server; the new one's hl_attr_define
        // rebuilds the table.
        self.shader_hl_masks.clearRetainingCapacity();
        self.layout_scratch.deinit();
        self.emit_grid_ids.deinit();
        self.grid.external_grids.deinit(self.alloc);
        self.grid.external_grids = .{};
        // ext_windows_grids: grid_id -> win_id mapping. Without clearing,
        // a fresh win_pos for the same grid_id on the new server hits
        // the redraw_handler.zig stale-detection path that re-promotes
        // it to external (redraw_handler.zig:~1171).
        self.grid.ext_windows_grids.clearRetainingCapacity();
        // pending_ext_window_grids: grids waiting for their first
        // grid_resize before the frontend window is created.
        self.grid.pending_ext_window_grids.clearRetainingCapacity();
        // pending_grid_resizes / pending_win_ops: queued ops referring
        // to old-session grid_ids; carrying them across would apply to
        // unrelated grids in the new session.
        self.grid.pending_grid_resizes.clearRetainingCapacity();
        self.grid.pending_win_ops.clearRetainingCapacity();
        self.grid.pending_main_grid_size = null;
        self.requested_main_sizes.clear();
        // Another session's windows and options: nothing it refused holds.
        self.split_fit_asked = null;
        self.split_fit_refused = null;

        // The frontends key per-grid render storage by grid_id and release it
        // only on on_grid_destroy -- the ABI says a grid that merely leaves the
        // layout keeps its buffers. resetForNewSession frees the sub-grids
        // outright and drops destroyed_pending with them, so without this the
        // storage for every id the NEW session never reaches is stranded for
        // the life of the process, GPU buffers included. Neovim restarts its
        // grid_id counter per server, so a long session that ended high leaves
        // a tail no short session reclaims.
        //
        // Fired here, before the sub-grids go, for the same reason the external
        // windows above are closed here: this is the last moment the old ids
        // are still known, and the frontend must hear about them while its own
        // maps still match.
        // Fired outside a flush bracket on purpose: there is no transaction to
        // publish against here, and the frontends treat that form as "release
        // now" rather than staging it into a list the next flush would clear.
        // A grid already removed from sub_grids still owes its destroy, so the
        // pending list is drained here too -- resetForNewSession is about to
        // discard it.
        if (self.cb.on_grid_destroy) |cb| {
            var sg_it = self.grid.sub_grids.keyIterator();
            while (sg_it.next()) |grid_id_ptr| {
                cb(self.ctx, grid_id_ptr.*);
            }
            for (self.grid.destroyed_pending.items) |grid_id| {
                if (self.grid.sub_grids.contains(grid_id)) continue;
                cb(self.ctx, grid_id);
            }
        }

        // Neovim sends an empty status only after a non-empty one of its own,
        // so a new server would leave this session's showmode/showcmd/ruler up.
        var had_status: [grid_mod.StatusChannel.all.len]bool = undefined;
        for (grid_mod.StatusChannel.all, &had_status) |channel, *had| {
            had.* = self.grid.message_state.status_content[channel.index()].items.len > 0;
        }

        // Composited / multigrid layout, ext UI overlays, cursor state.
        // See doc comment on this function for the full rationale.
        self.resetFontSlotsForNewSession();
        self.grid.resetForNewSession();
        // The old session's windows are gone; its anchor with them.
        self.msg_anchor_mu.lockUncancelable(clock.io());
        self.msg_anchor = null;
        self.msg_anchor_mu.unlock(clock.io());
        self.hl.reset();

        // Frontend overlay teardown for paths not covered by the external
        // window cleanup above. The cmdline / popupmenu / message external
        // grids are torn down via on_external_window_close (fired by the
        // known_external_grids loop above), but:
        //   - tabline is rendered without an external grid; without an
        //     explicit hide the frontend keeps the old tabs on screen
        //     until the new session sends tabline_update.
        //   - on_popupmenu_hide / on_msg_clear are fired defensively in
        //     case the frontend tracks overlay state outside the
        //     external-grid path (e.g. an in-window popup overlay).
        if (self.cb.on_tabline_hide) |cb| cb(self.ctx);
        if (self.cb.on_popupmenu_hide) |cb| cb(self.ctx);
        if (self.cb.on_msg_clear) |cb| cb(self.ctx);
        for (grid_mod.StatusChannel.all, had_status) |channel, had| {
            if (had) flush.sendMsgStatus(self, channel);
        }

        // Core-side flush bookkeeping. Without resetting these, the next
        // flush could short-circuit on rev equality or use stale
        // window-handle references from the previous channel.
        // These fields are consulted from the flush path which already
        // runs under grid_mu (see handleRedraw); resetting them inside
        // this critical section keeps the flush invariants consistent.
        self.cursor_owner.grid = 1;
        self.main_scrollbar_grid = 1;
        self.cursor_owner.rev = 0;
        self.pre_cmdline_cursor_grid = 1;
        self.pre_cmdline_cursor_row = 0;
        self.pre_cmdline_cursor_col = 0;
        self.grid.main_buf.surface_vertex_count = 0;
        self.grid.main_buf.vertex_row_ledger_valid = false;
        self.flush_vertex_count_aggregate = 0;
        self.vertex_budget_transaction_active = false;
        self.grid.main_buf.vertex_budget_touched = false;
        self.vertex_budget_touched_grid_head = null;

        // ext_messages timing / scroll state was tied to the old session's
        // msg_show events; carrying it across would auto-hide the new
        // session's first message at the old deadline.
        self.msg_show_pending_since = null;
        self.msg_show_retry_at = null;
        self.msg_history_retry_at = null;
        self.msg_history_retry_delay_ns = 16 * std.time.ns_per_ms;
        self.msg_show_retry_delay_ns = 16 * std.time.ns_per_ms;
        self.msg_show_auto_hide_at = null;
        self.msg_history_auto_hide_at = null;
        self.msg_show_dismiss_requested = false;
        self.msg_scroll_offset = 0;
        self.msg_history_scroll_offset = 0;
        self.msg_total_lines = 0;
        self.msg_cached_max_width = 0;
        self.msg_scroll_pending = false;
        self.msg_scroll_render_owed = false;
        self.msg_scroll_last_send = 0;
        self.msg_scroll_retry_delay_ns = 16 * std.time.ns_per_ms;
        // MsgCachedLine has only fixed-size buffers (no heap-owned strings).
        self.msg_line_cache.clearRetainingCapacity();
        self.msg_line_cache_build.clearRetainingCapacity();
        self.resetAtlasMaintenanceBackoff();

        // Last command tracking was a snapshot of the old session's
        // :commands.
        self.last_cmd_len = 0;
        self.last_cmd_start_time = null;

        self.log.write("resetProtocolState: cleared UI protocol state (transport_reset={any})\n", .{reset_transport});
    }

    /// Signal the RPC thread that the actual layout is known and nvim_ui_attach
    /// can be sent with the correct dimensions. Must be called from the UI
    /// thread after the renderer is initialized and actual rows/cols are computed.
    /// Idempotent: subsequent calls after the first are no-ops.
    pub fn notifyLayoutReady(self: *Core, rows: u32, cols: u32) void {
        self.ui_attach_mutex.lockUncancelable(clock.io());
        defer self.ui_attach_mutex.unlock(clock.io());
        if (self.ui_attach_ready) return;
        self.pending_resize_mu.lockUncancelable(clock.io());
        self.desired_resize_rows = rows;
        self.desired_resize_cols = cols;
        self.pending_resize_mu.unlock(clock.io());
        self.ui_attach_rows = rows;
        self.ui_attach_cols = cols;
        // Pre-set last_layout to suppress a redundant resize after attach.
        self.last_layout_rows = rows;
        self.last_layout_cols = cols;
        self.requested_main_sizes.record(rows, cols);
        self.ui_attach_ready = true;
        self.ui_attach_cond.signal(clock.io());
        self.log.write("notifyLayoutReady: rows={d} cols={d}\n", .{ rows, cols });
    }

    /// No pixel anchor: x is a value no surface pixel has.
    const popupmenu_anchor_none: u64 = @as(u64, @as(u32, @bitCast(@as(i32, std.math.minInt(i32))))) << 32;

    pub fn setPopupmenuAnchorPx(self: *Core, px: ?[2]i32) void {
        const p = px orelse return self.popupmenu_anchor_px.store(popupmenu_anchor_none, .release);
        if (p[0] == std.math.minInt(i32)) return self.popupmenu_anchor_px.store(popupmenu_anchor_none, .release);
        self.popupmenu_anchor_px.store(@as(u64, @as(u32, @bitCast(p[0]))) << 32 | @as(u32, @bitCast(p[1])), .release);
    }

    /// The pixel setPopupmenuAnchorPx stored, null for none. Any thread.
    pub fn popupmenuAnchorPx(self: *const Core) ?[2]i32 {
        const v = self.popupmenu_anchor_px.load(.acquire);
        const x: i32 = @bitCast(@as(u32, @truncate(v >> 32)));
        if (x == std.math.minInt(i32)) return null;
        return .{ x, @bitCast(@as(u32, @truncate(v))) };
    }

    /// The main grid size an nvim_ui_attach goes out with is a size this UI
    /// asked for, as one sent by nvim_ui_try_resize is: Neovim's first
    /// grid_resize answers it. The attach takes the latest size the frontend
    /// laid out (a resize that came before the attach), which need not be the
    /// one notifyLayoutReady recorded; unrecorded, its answer read as Neovim
    /// resizing the grid itself (on_main_grid_size) once any other size had
    /// been requested in between, as split islands' first layout does.
    /// A size that already is the last requested one is on record, or needs
    /// none (a reconnect at the same size): nothing changes for it.
    /// Caller holds grid_mu.
    pub fn noteAttachSizeLocked(self: *Core, rows: u32, cols: u32) void {
        if (rows == self.last_layout_rows and cols == self.last_layout_cols) return;
        self.last_layout_rows = rows;
        self.last_layout_cols = cols;
        self.requested_main_sizes.record(rows, cols);
        self.split_fit_asked = null;
    }

    /// True when synchronous teardown would either join the caller itself or
    /// wait for an RPC thread which is blocked in a callback on the caller.
    pub fn isCurrentThreadUnsafeForTeardown(self: *const Core) bool {
        const current_tid: usize = @intCast(std.Thread.getCurrentId());
        return log_mod.isInCallback() or
            self.rpc_thread_id.load(.acquire) == current_tid or
            self.redraw_thread_id.load(.acquire) == current_tid;
    }

    pub fn stop(self: *Core) void {
        // A callback running on the RPC/redraw thread cannot synchronously
        // join its own stack. Request shutdown but leave teardown unclaimed so
        // a later safe-thread stop/destroy can own it synchronously.
        if (self.isCurrentThreadUnsafeForTeardown()) {
            self.requestStopWithoutJoining();
            return;
        }

        // Claim teardown ownership.  A concurrent/re-entrant caller must not
        // wait here: the owner may be joining a thread whose callback made the
        // re-entrant call.  zonvie_core_destroy uses waitUntilStopped() after
        // this returns so it still cannot release CoreBox/GPA early.
        if (self.stop_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) != null) return;
        self.stopTeardownOwned();
    }

    /// Best-effort, idempotent shutdown request for callback-thread stop.
    /// It intentionally does not wait for a mutex: a callback can originate
    /// while the lifecycle owner holds that mutex and joins this callback's
    /// worker. Raw resources remain owned until lifecycle-thread teardown.
    fn requestStopWithoutJoining(self: *Core) void {
        self.stop_flag.store(true, .seq_cst);

        // std.Io.Condition is atomic and permits signaling without its
        // associated mutex. The waiter rechecks stop_flag after every wake.
        self.ui_attach_cond.broadcast(clock.io());
        self.write_queue_cond.broadcast(clock.io());

        // A writer blocked on a POSIX/Windows spawn pipe owns a copy of the
        // raw descriptor/HANDLE. Terminate the peer first; never close that
        // raw resource until a lifecycle-thread teardown has joined writer.
        // A socket session has no published child, so this is a cheap no-op.
        // Avoid reading transport_kind outside stdin_close_mu while the RPC
        // thread may still be publishing a freshly-created transport.
        self.tryRequestChildTermination();

        // Do not wait behind cleanup/teardown: that owner may be joining the
        // worker currently executing this callback. If the locks are free,
        // publish queue closure and cancel socket I/O immediately. Otherwise
        // the lock owner is already transitioning the same resources.
        if (self.write_queue_mu.tryLock()) {
            self.write_queue_closed = true;
            self.write_queue_cond.broadcast(clock.io());
            self.write_queue_mu.unlock(clock.io());
        }
        if (self.stdin_close_mu.tryLock()) {
            if (self.stdin_file) |f| {
                if (self.transport_kind == .socket) {
                    f.shutdownIfSocket(true) catch |e| self.log.write(
                        "stop: socket shutdown failed: {any} (reader stays blocked)\n",
                        .{e},
                    );
                    switch (f) {
                        .win_pipe => f.close(), // CancelIoEx; no HANDLE close.
                        .file => {},
                    }
                }
            }
            self.stdin_close_mu.unlock(clock.io());
        }
    }

    /// Ask the spawned child to terminate without waiting or releasing its
    /// process handle. Safe to call before taking stdin_close_mu so it can wake
    /// another teardown owner which is joining a pipe-blocked writer.
    pub fn requestChildTermination(self: *Core) void {
        self.child_handle_mu.lockUncancelable(clock.io());
        defer self.child_handle_mu.unlock(clock.io());
        self.signalPublishedChildLocked();
    }

    fn tryRequestChildTermination(self: *Core) void {
        if (!self.child_handle_mu.tryLock()) return;
        defer self.child_handle_mu.unlock(clock.io());
        self.signalPublishedChildLocked();
    }

    fn signalPublishedChildLocked(self: *Core) void {
        if (self.child_handle) |child_id| {
            if (comptime @import("builtin").os.tag == .windows) {
                _ = std.os.windows.ntdll.NtTerminateProcess(child_id, @enumFromInt(1));
            } else {
                const pid: std.posix.pid_t = @intCast(child_id);
                _ = std.posix.kill(pid, std.posix.SIG.TERM) catch {};
            }
        }
    }

    /// Publish a newly spawned child for cancellation by stop().
    pub fn publishChildHandle(self: *Core, child_id: ?std.process.Child.Id) void {
        self.child_handle_mu.lockUncancelable(clock.io());
        defer self.child_handle_mu.unlock(clock.io());
        self.child_handle = child_id;
    }

    /// Withdraw the shared cancellation handle before Child.kill()/wait()
    /// reaps the PID or closes the Windows process HANDLE.
    pub fn claimChildHandleForCleanup(self: *Core) void {
        self.child_handle_mu.lockUncancelable(clock.io());
        defer self.child_handle_mu.unlock(clock.io());
        self.child_handle = null;
    }

    fn stopTeardownOwned(self: *Core) void {
        defer self.stop_state.store(2, .release);

        self.stop_flag.store(true, .seq_cst);

        // Unblock RPC thread if it is waiting on ui_attach_cond
        {
            self.ui_attach_mutex.lockUncancelable(clock.io());
            defer self.ui_attach_mutex.unlock(clock.io());
            self.ui_attach_ready = true;
            self.ui_attach_cond.signal(clock.io());
        }

        // A pipe writer owns a by-value copy of the raw fd/HANDLE. Closing the
        // Core's copy before join permits fd reuse while that thread is still
        // inside writeAll(). A published child always belongs to a pipe
        // session, so signal it without racing on transport_kind before
        // waiting for transport ownership.
        self.requestChildTermination();

        self.stdin_close_mu.lockUncancelable(clock.io());
        const transport_kind = self.transport_kind;
        // Close the narrow publication race where the RPC thread published a
        // child after the first signal but before we acquired stdin_close_mu.
        // This must precede writer join because that writer may be blocked in
        // the freshly-published child's pipe.
        self.requestChildTermination();
        var wt: ?std.Thread = null;
        self.write_queue_mu.lockUncancelable(clock.io());
        self.write_queue_closed = true;
        wt = self.writer_thread;
        self.writer_thread = null;
        self.write_queue_cond.signal(clock.io());
        self.write_queue_mu.unlock(clock.io());

        const stdin = self.stdin_file;
        const defer_posix_socket_close = if (stdin) |f|
            transport_kind == .socket and switch (f) {
                .file => true,
                .win_pipe => false,
            }
        else
            false;
        self.cancelWriterIo(wt, stdin, transport_kind);
        if (!defer_posix_socket_close) {
            if (stdin) |f| f.close();
            self.stdin_file = null;
            if (transport_kind == .socket) self.stdout_file = null;
        }
        self.stdin_close_mu.unlock(clock.io());

        if (self.thread) |t| t.join();
        self.thread = null;

        // The POSIX socket fd is also held by the RPC reader. shutdown above
        // wakes it, but raw close waits until that thread is joined so its
        // by-value Stream can never observe a recycled descriptor. Normally
        // cleanupSession already performed this close on the RPC thread.
        if (defer_posix_socket_close) {
            self.stdin_close_mu.lockUncancelable(clock.io());
            if (self.stdin_file) |f| f.close();
            self.stdin_file = null;
            self.stdout_file = null;
            self.stdin_close_mu.unlock(clock.io());
        }

        // Defensive: if a stderr pump is still pointing at Core (e.g., a
        // failure path bypassed cleanupSession), detach it now so its
        // run() loop stops dereferencing Core before we free Core's
        // storage below, then release Core's ref so the struct can be
        // freed when the pump thread releases its own. Normal flows
        // have cleanupSession already null both fields by this point.
        if (self.stderr_pump) |p| {
            p.finishCleanupDecision();
            p.detachFromCore();
            p.release();
            self.stderr_pump = null;
        }
        if (self.stderr_thread) |t2| t2.join();
        self.stderr_thread = null;

        if (self.child_reaper) |reaper| reaper.finishWithoutChild();
        if (self.child_reaper_thread) |reaper_thread| reaper_thread.join();
        self.child_reaper_thread = null;
        if (self.child_reaper) |reaper| reaper.release();
        self.child_reaper = null;

        if (self.stdout_file) |f| f.close();
        if (self.stderr_file) |f| f.close();
        self.stdout_file = null;
        self.stderr_file = null;

        self.claimChildHandleForCleanup();

        // Frontend retry workers serialize with grid mutation through this
        // mutex. Threads which can originate callbacks have already joined,
        // so taking it here cannot invert the RPC/grid lock order. stop_flag
        // was published before the joins, making late retries no-op before
        // they can observe the resources released below.
        self.grid_mu.lockUncancelable(clock.io());
        defer self.grid_mu.unlock(clock.io());

        self.releaseOwnedBuffers();
    }

    /// Wait until the single stop() owner has released every Core-owned
    /// allocation.  Only destruction needs this synchronization; ordinary
    /// duplicate stop calls remain non-blocking to avoid callback/join cycles.
    pub fn waitUntilStopped(self: *Core) bool {
        if (self.isCurrentThreadUnsafeForTeardown()) return false;
        while (true) {
            switch (self.stop_state.load(.acquire)) {
                2 => return true,
                else => {},
            }
            std.Io.sleep(clock.io(), .{ .nanoseconds = std.time.ns_per_ms }, .awake) catch {};
        }
    }

    /// Record the glyph UVs one grid's row is showing. Called with the row's
    /// freshly generated vertices, before they reach the frontend.
    pub fn recordGlyphMirrorRow(
        self: *Core,
        grid_id: i64,
        row: u32,
        rows_total: u32,
        verts: []const c_api.Vertex,
    ) void {
        const gop = self.glyph_mirror.getOrPut(self.alloc, grid_id) catch return;
        if (!gop.found_existing) gop.value_ptr.* = .{};
        const m = gop.value_ptr;
        if (m.rows.items.len != rows_total) {
            for (m.rows.items, 0..) |*r, i| {
                self.keepReplacedRowUvs(m, i, r);
                r.deinit(self.alloc);
            }
            // deinit leaves the lists undefined; drop them before the resize so
            // a failed grow cannot leave freed lists behind for a second free.
            m.rows.clearRetainingCapacity();
            m.rows.resize(self.alloc, rows_total) catch {
                m.valid.deinit(self.alloc);
                m.valid = .{};
                return;
            };
            for (m.rows.items) |*r| r.* = .empty;
            m.valid.deinit(self.alloc);
            m.valid = std.DynamicBitSetUnmanaged.initEmpty(self.alloc, rows_total) catch {
                m.valid = .{};
                return;
            };
        }
        if (row >= m.rows.items.len) return;
        var dst = &m.rows.items[row];
        self.keepReplacedRowUvs(m, row, dst);
        dst.clearRetainingCapacity();
        // Glyph quads only: a solid quad carries the (-1,-1) sentinel and
        // references no shelf. The dedup drops a quad's repeat of each v.
        var last: f32 = std.math.nan(f32);
        for (verts) |v| {
            if (v.texCoord[0] < 0) continue;
            if (v.texCoord[1] == last) continue;
            dst.append(self.alloc, v.texCoord[1]) catch {
                if (row < m.valid.bit_length) m.valid.unset(row);
                return;
            };
            last = v.texCoord[1];
        }
        if (row < m.valid.bit_length) m.valid.set(row);
    }

    /// Move a grid's mirrored rows the way its row-shift hint moved the
    /// frontend's, so the mirror keeps describing what is on screen.
    pub fn shiftGlyphMirror(self: *Core, grid_id: i64, top: u32, bot: u32, rows_delta: i32) void {
        const m = self.glyph_mirror.getPtr(grid_id) orelse return;
        if (rows_delta == 0 or bot <= top or bot > m.rows.items.len) return;
        const height: u32 = bot - top;
        const shift: u32 = @intCast(@abs(rows_delta));
        if (shift == 0 or shift >= height) return;
        const rows = m.rows.items;
        if (rows_delta > 0) {
            var r: u32 = top;
            while (r + shift < bot) : (r += 1) {
                std.mem.swap(std.ArrayListUnmanaged(f32), &rows[r], &rows[r + shift]);
                self.copyMirrorValid(m, r, r + shift);
            }
            var v: u32 = bot - shift;
            while (v < bot) : (v += 1) {
                self.shadowDepartedRow(&rows[v]);
                rows[v].clearRetainingCapacity();
                if (v < m.valid.bit_length) m.valid.unset(v);
            }
        } else {
            var r: u32 = bot;
            while (r > top + shift) {
                r -= 1;
                std.mem.swap(std.ArrayListUnmanaged(f32), &rows[r], &rows[r - shift]);
                self.copyMirrorValid(m, r, r - shift);
            }
            var v: u32 = top;
            while (v < top + shift) : (v += 1) {
                self.shadowDepartedRow(&rows[v]);
                rows[v].clearRetainingCapacity();
                if (v < m.valid.bit_length) m.valid.unset(v);
            }
        }
    }

    fn copyMirrorValid(self: *Core, m: *GlyphMirror, dst: u32, src: u32) void {
        _ = self;
        if (dst >= m.valid.bit_length or src >= m.valid.bit_length) return;
        if (m.valid.isSet(src)) m.valid.set(dst) else m.valid.unset(dst);
    }

    /// Free a destroyed grid's mirror outright: grid ids only increase, so
    /// keeping them pins every closed split's and float's shelves forever.
    pub fn removeGlyphMirror(self: *Core, grid_id: i64) void {
        const kv = self.glyph_mirror.fetchRemove(grid_id) orelse return;
        var m = kv.value;
        for (m.rows.items) |*r| r.deinit(self.alloc);
        m.rows.deinit(self.alloc);
        m.valid.deinit(self.alloc);
    }

    pub fn invalidateAllGlyphMirrors(self: *Core) void {
        var it = self.glyph_mirror.valueIterator();
        while (it.next()) |m| {
            for (m.rows.items) |*r| r.clearRetainingCapacity();
            if (m.valid.bit_length != 0) m.valid.unsetAll();
        }
    }

    /// Drop everything this core mirrors of the displayed frame (e.g. on
    /// resize, guifont, atlas reset) and reset every surface's vertex ledger.
    ///
    /// The glyph mirrors were always cleared for all grids; the ledger reset
    /// covered the main grid alone, which is the container under ext_multigrid.
    /// Sub-grids kept counting a frame that no longer exists, and — since the
    /// abort path now snapshots their ledgers too — main's zeroed ledger would
    /// be captured as "what the committed frame holds" and restored as a lie.
    pub fn invalidateMirroredFrameState(self: *Core) void {
        self.invalidateAllGlyphMirrors();
        @memset(self.grid.main_buf.vertex_row_counts, 0);
        self.flush_vertex_count_aggregate -|= self.grid.main_buf.surface_vertex_count;
        self.grid.main_buf.surface_vertex_count = 0;
        self.grid.main_buf.vertex_row_ledger_valid = true;

        var sg_it = self.grid.sub_grids.valueIterator();
        while (sg_it.next()) |sg| {
            @memset(sg.vertex_row_counts, 0);
            self.flush_vertex_count_aggregate -|= sg.surface_vertex_count;
            sg.surface_vertex_count = 0;
            sg.vertex_row_ledger_valid = true;
        }
        self.grid.subgrid_surface_vertex_count = 0;
    }

    /// Deinitialize glyph caches (call before changing cache sizes or on destroy)
    fn deinitGlyphCache(self: *Core) void {
        if (self.glyph_cache_ascii) |buf| {
            self.alloc.free(buf);
            self.glyph_cache_ascii = null;
        }
        if (self.glyph_valid_ascii) |buf| {
            self.alloc.free(buf);
            self.glyph_valid_ascii = null;
        }
        if (self.glyph_cache_non_ascii) |buf| {
            self.alloc.free(buf);
            self.glyph_cache_non_ascii = null;
        }
        if (self.glyph_keys_non_ascii) |buf| {
            self.alloc.free(buf);
            self.glyph_keys_non_ascii = null;
        }
        if (self.glyph_cache_by_id) |buf| {
            self.alloc.free(buf);
            self.glyph_cache_by_id = null;
        }
        if (self.glyph_keys_by_id) |buf| {
            self.alloc.free(buf);
            self.glyph_keys_by_id = null;
        }
        // Phase B: shaping result cache
        if (self.shape_cache) |buf| {
            self.alloc.free(buf);
            self.shape_cache = null;
        }
        for (&self.shape_cache_long) |*e| {
            e.data.deinit(self.alloc);
            e.* = .{};
        }
        self.glyph_cache_initialized = false;
    }

    /// Initialize glyph caches based on current size settings
    pub fn initGlyphCache(self: *Core) !void {
        if (self.glyph_cache_initialized) return;

        // Partial failure must not leak: the row-mode flush retries this on
        // EVERY flush with the error swallowed, and each retry's `try alloc`
        // would overwrite the still-live pointers from the previous partial
        // attempt — unbounded growth exactly when memory is already scarce.
        // deinitGlyphCache frees-and-nulls every field, so it is a safe
        // rollback for any prefix of the allocations below.
        errdefer self.deinitGlyphCache();

        const ascii_size = self.glyph_cache_ascii_size;
        const non_ascii_size = self.glyph_cache_non_ascii_size;

        self.glyph_cache_ascii = try self.alloc.alloc(c_api.GlyphEntry, ascii_size);
        self.glyph_valid_ascii = try self.alloc.alloc(bool, ascii_size);
        self.glyph_cache_non_ascii = try self.alloc.alloc(c_api.GlyphEntry, non_ascii_size);
        self.glyph_keys_non_ascii = try self.alloc.alloc(u64, non_ascii_size);

        // Initialize valid flags to false
        @memset(self.glyph_valid_ascii.?, false);
        // Initialize keys to invalid sentinel
        @memset(self.glyph_keys_non_ascii.?, GLYPH_CACHE_INVALID_KEY);

        // Phase B: glyph-ID cache (same size as non-ASCII cache)
        self.glyph_cache_by_id = try self.alloc.alloc(c_api.GlyphEntry, non_ascii_size);
        self.glyph_keys_by_id = try self.alloc.alloc(u64, non_ascii_size);
        @memset(self.glyph_keys_by_id.?, GLYPH_CACHE_INVALID_KEY);

        // Phase B: shaping result cache (4-way set associative)
        // Sets count derived from shape_cache_size / 2 (not / WAYS) to maintain
        // the same number of sets when associativity increases. Total entries =
        // sets * WAYS, which is 2x the user-configured size for better collision resistance.
        self.shape_cache_sets = nextPow2(@max(1, self.shape_cache_size >> 1));
        const shape_total: usize = @as(usize, self.shape_cache_sets) * SHAPE_CACHE_WAYS;
        self.shape_cache = try self.alloc.alloc(ShapeCacheEntry, shape_total);
        @memset(self.shape_cache.?, .{});

        self.glyph_cache_initialized = true;
    }

    /// Reset glyph cache valid flags.
    /// Called when the frontend atlas is invalidated (e.g. guifont change),
    /// so that the next flush re-queries all glyphs via callbacks.
    pub fn resetGlyphCacheFlags(self: *Core) void {
        if (self.glyph_valid_ascii) |buf| {
            @memset(buf, false);
        }
        if (self.glyph_keys_non_ascii) |buf| {
            @memset(buf, GLYPH_CACHE_INVALID_KEY);
        }
        // Phase B: glyph-ID cache
        if (self.glyph_keys_by_id) |buf| {
            @memset(buf, GLYPH_CACHE_INVALID_KEY);
        }
    }

    /// Drop every cached glyph whose bitmap may have been fitted to the cell
    /// width. ASCII is never fitted (glyph_fit.fitFor), so its table stays.
    pub fn resetFittedGlyphCaches(self: *Core) void {
        if (self.glyph_keys_non_ascii) |buf| @memset(buf, GLYPH_CACHE_INVALID_KEY);
        if (self.glyph_keys_by_id) |buf| @memset(buf, GLYPH_CACHE_INVALID_KEY);
    }

    /// Reset shaping result cache. Called on guifont/font feature change.
    /// NOT called on atlas reset (shaping results are atlas-independent).
    pub fn resetShapeCache(self: *Core) void {
        // A hit requires the entry's font_gen to equal font_generation, so
        // the bump alone retires every entry.
        self.font_generation +%= 1;
        self.ascii_tables_valid = false;
    }

    /// Lazily load ASCII fast path tables from the frontend.
    /// Called once after font change. No-op if callback is not registered.
    /// Returns true if tables were loaded (or already valid).
    pub fn loadAsciiTables(self: *Core) bool {
        if (self.flush_aborted) return false;
        if (self.ascii_tables_valid) return true;
        const cb = self.cb.on_get_ascii_table orelse return false;

        const log_active = self.log.cb != null;
        const t0: i128 = if (log_active) clock.nowNs() else 0;

        const style_combos = [4]u32{ 0, c_api.STYLE_BOLD, c_api.STYLE_ITALIC, c_api.STYLE_BOLD | c_api.STYLE_ITALIC };
        var all_ok = true;
        for (0..4) |i| {
            const ok = cb(
                self.ctx,
                style_combos[i],
                &self.ascii_glyph_ids[i],
                &self.ascii_x_advances[i],
                &self.ascii_lig_triggers[i],
            );
            if (ok == 0) all_ok = false;
            if (self.flush_aborted) {
                all_ok = false;
                break;
            }
        }

        const t1: i128 = if (log_active) clock.nowNs() else 0;

        if (all_ok) {
            all_ok = self.preRasterizeAscii();
        }
        self.ascii_tables_valid = all_ok;

        if (log_active) {
            const t2 = clock.nowNs();
            const table_us: i64 = @intCast(@divTrunc(@max(0, t1 - t0), 1000));
            const preraster_us: i64 = @intCast(@divTrunc(@max(0, t2 - t1), 1000));
            self.log.write("[perf] loadAsciiTables table_fetch_us={d} preraster_us={d} ok={}\n", .{ table_us, preraster_us, all_ok });
        }

        return all_ok;
    }

    /// Set shape cache size (triggers reinit on next flush).
    pub fn setShapeCacheSize(self: *Core, size: u32) void {
        self.shape_cache_size = @max(512, @min(65536, size));
        // Free existing cache; will be reallocated in initGlyphCache on next flush
        if (self.shape_cache) |buf| {
            self.alloc.free(buf);
            self.shape_cache = null;
        }
        if (self.glyph_cache_initialized) {
            self.deinitGlyphCache();
        }
    }

    // --- Highlight cache (heap-allocated, used by flush vertex generation) ---

    /// Initialize highlight cache buffers based on hl_cache_size.
    /// Called lazily on first flush.
    pub fn initHlCache(self: *Core) !void {
        if (self.hl_cache_initialized) return;
        const size = self.hl_cache_size;
        const hl_buf = try self.alloc.alloc(highlight.ResolvedAttrWithStyles, size);
        errdefer self.alloc.free(hl_buf);
        const valid_buf = try self.alloc.alloc(bool, size);
        @memset(valid_buf, false);
        self.hl_cache_buf = hl_buf;
        self.hl_valid_buf = valid_buf;
        self.hl_cache_initialized = true;
    }

    /// The highlight validity bits, cleared once per flush.
    pub fn hlValidForFlush(self: *Core) []bool {
        const valid = self.hl_valid_buf orelse return &.{};
        if (!self.hl_valid_cleared_in_flush) {
            @memset(valid, false);
            self.hl_valid_cleared_in_flush = true;
        }
        return valid;
    }

    /// Free highlight cache buffers.
    fn deinitHlCache(self: *Core) void {
        if (self.hl_cache_buf) |buf| self.alloc.free(buf);
        if (self.hl_valid_buf) |buf| self.alloc.free(buf);
        self.hl_cache_buf = null;
        self.hl_valid_buf = null;
        self.hl_cache_initialized = false;
    }

    /// Reinitialize highlight cache with new size (called when config changes).
    pub fn reinitHlCache(self: *Core) void {
        self.deinitHlCache();
        // Will be lazily re-allocated on next flush
    }

    // --- Phase 2: Core-managed atlas ---

    /// Returns true if all three Phase 2 callbacks are registered.
    /// When true, the core drives atlas packing/UV instead of the frontend.
    pub fn isPhase2Atlas(self: *const Core) bool {
        return self.cb.on_rasterize_glyph != null and
            self.cb.on_atlas_upload != null and
            self.cb.on_atlas_create != null;
    }

    pub fn perGridFontsEnabled(self: *const Core) bool {
        return self.cb.on_font_slot_load != null and self.cb.on_font_slot_release != null and
            self.cb.on_grid_font != null and self.cb.on_shape_text_run_ex != null and
            self.cb.on_rasterize_glyph_ex != null and self.cb.on_rasterize_glyph_by_id_ex != null;
    }

    /// on_shape_text_run for font 0, on_shape_text_run_ex otherwise.
    pub fn callShapeTextRun(
        self: *Core,
        font_id: u32,
        scalars: [*]const u32,
        scalar_count: usize,
        style_flags: u32,
        out_glyph_ids: [*]u32,
        out_clusters: [*]u32,
        out_x_advance: [*]i32,
        out_x_offset: [*]i32,
        out_y_offset: [*]i32,
        out_cap: usize,
    ) usize {
        if (font_id != 0) {
            if (self.cb.on_shape_text_run_ex) |ex| return ex(self.ctx, font_id, scalars, scalar_count, style_flags, out_glyph_ids, out_clusters, out_x_advance, out_x_offset, out_y_offset, out_cap);
        }
        const f = self.cb.on_shape_text_run orelse return 0;
        return f(self.ctx, scalars, scalar_count, style_flags, out_glyph_ids, out_clusters, out_x_advance, out_x_offset, out_y_offset, out_cap);
    }

    fn recordAtlasCapacityNegative(self: *Core) void {
        if (!self.atlas_has_capacity_negative) {
            if (self.atlas_negative_recovery_armed) {
                // The delayed reprobe still could not fit the visible working
                // set. Do not poll an unchanged impossible set; retain a larger
                // delay for the next genuine working-set/style change.
                self.atlas_negative_retry_delay_ns = @min(
                    self.atlas_negative_retry_delay_ns * 2,
                    30 * std.time.ns_per_s,
                );
                self.atlas_negative_recovery_armed = false;
            }
            self.atlas_negative_retry_at = null;
            self.atlas_negative_retry_grid_rev = self.grid.glyph_working_set_rev;
            self.atlas_negative_retry_style_rev = self.hl.glyph_style_rev;
        }
        self.atlas_has_capacity_negative = true;
    }

    fn retryDeadline(now: i128, delay_ns: i128) i128 {
        return std.math.add(i128, now, delay_ns) catch std.math.maxInt(i128);
    }

    fn transientGlyphWorkingSetChanged(self: *const Core) bool {
        return self.transient_glyph_retry_grid_rev != self.grid.glyph_working_set_rev or
            self.transient_glyph_retry_style_rev != self.hl.glyph_style_rev;
    }

    fn resetTransientGlyphRetryBackoff(self: *Core) void {
        self.transient_glyph_has_negative = false;
        self.transient_glyph_retry_at = null;
        self.transient_glyph_retry_delay_ns = TRANSIENT_GLYPH_RETRY_INITIAL_NS;
        self.transient_glyph_episode_delay_ns = TRANSIENT_GLYPH_RETRY_INITIAL_NS;
        self.transient_glyph_retry_attempts = 0;
        self.transient_glyph_recovery_armed = false;
        self.transient_glyph_retry_grid_rev = self.grid.glyph_working_set_rev;
        self.transient_glyph_retry_style_rev = self.hl.glyph_style_rev;
    }

    /// Restart after an exhausted episode. Unlike the full reset above, this
    /// keeps escalating the starting delay. `glyph_working_set_rev` is bumped
    /// by putCell for every changed cell, so "the working set changed" is in
    /// practice "the user typed": restarting at the minimum delay each time
    /// would force a full-screen regeneration (beginNegativeGlyphReprobe
    /// markAllDirty's every grid and blocks the scroll fast path) roughly
    /// every 1.5s for as long as one on-screen codepoint stays unrasterizable.
    ///
    /// Two known residuals, both accepted rather than solved here:
    /// 1. The delay saturates at TRANSIENT_GLYPH_RETRY_MAX_NS (4s), so a
    ///    permanently unrasterizable on-screen codepoint still costs a
    ///    whole-grid invalidation every 4s while the user types. The
    ///    atlas-capacity sibling this otherwise resembles caps at 30s, but
    ///    raising this cap to match would worsen residual 2.
    /// 2. The delay is per-Core, not per-glyph. While one impossible glyph is
    ///    outstanding, a genuinely transient miss on an unrelated glyph
    ///    inherits the escalated delay instead of starting at 250ms, so its
    ///    cell can stay blank for up to 4s. Fixing this properly needs an
    ///    identity for the failing-glyph set; there is no cheap one today
    ///    (the negative entries live scattered across the three glyph caches,
    ///    see invalidateNegativeGlyphCacheEntries).
    fn restartTransientGlyphRetryEpisode(self: *Core, now: i128) void {
        self.transient_glyph_episode_delay_ns = @min(
            self.transient_glyph_episode_delay_ns * 2,
            TRANSIENT_GLYPH_RETRY_MAX_NS,
        );
        self.transient_glyph_recovery_armed = false;
        // startTransientGlyphRetryEpisode sets attempts = 1; no reset needed.
        self.startTransientGlyphRetryEpisode(now);
    }

    fn startTransientGlyphRetryEpisode(self: *Core, now: i128) void {
        self.transient_glyph_has_negative = true;
        self.transient_glyph_retry_grid_rev = self.grid.glyph_working_set_rev;
        self.transient_glyph_retry_style_rev = self.hl.glyph_style_rev;
        self.transient_glyph_retry_delay_ns = self.transient_glyph_episode_delay_ns;
        self.transient_glyph_retry_attempts = 1;
        self.transient_glyph_retry_at = retryDeadline(now, self.transient_glyph_retry_delay_ns);
    }

    /// Record a rasterizer miss that may be transient (for example while the
    /// frontend is temporarily unable to produce the glyph). The callback ABI
    /// reports both unsupported glyphs and temporary busy states as zero, so a
    /// finite exponential sequence recovers the latter without polling the
    /// former forever. Capacity misses have separate state: neither retry
    /// budget can suppress the other.
    pub fn recordTransientGlyphNegativeAt(self: *Core, now: i128) void {
        if (self.transient_glyph_recovery_armed) {
            self.transient_glyph_recovery_armed = false;
            self.transient_glyph_has_negative = true;
            self.transient_glyph_retry_grid_rev = self.grid.glyph_working_set_rev;
            self.transient_glyph_retry_style_rev = self.hl.glyph_style_rev;

            // The fifth delayed reprobe is the bounded final attempt. Leave
            // the blank cached with no timer until a genuinely different
            // working set encounters another rasterizer miss.
            if (self.transient_glyph_retry_attempts >= TRANSIENT_GLYPH_RETRY_MAX_ATTEMPTS) {
                self.transient_glyph_retry_at = null;
                return;
            }

            self.transient_glyph_retry_delay_ns = @min(
                self.transient_glyph_retry_delay_ns * 2,
                TRANSIENT_GLYPH_RETRY_MAX_NS,
            );
            self.transient_glyph_retry_attempts += 1;
            self.transient_glyph_retry_at = retryDeadline(now, self.transient_glyph_retry_delay_ns);
            return;
        }

        if (self.transient_glyph_has_negative) {
            // Before an armed deadline, additional misses belong to the same
            // transaction and must not push it out. After the bounded final
            // failure, only a new working set starts a fresh retry budget --
            // at an escalated starting delay, since the set changes on every
            // edit.
            if (self.transient_glyph_retry_at != null or
                !self.transientGlyphWorkingSetChanged()) return;
            self.restartTransientGlyphRetryEpisode(now);
            return;
        }

        self.startTransientGlyphRetryEpisode(now);
    }

    pub fn recordTransientGlyphNegative(self: *Core) void {
        self.recordTransientGlyphNegativeAt(clock.nowNs());
    }

    fn invalidateNegativeGlyphCacheEntries(self: *Core) void {
        if (self.glyph_cache_ascii) |cache| {
            if (self.glyph_valid_ascii) |valid| {
                const len = @min(cache.len, valid.len);
                for (cache[0..len], valid[0..len]) |entry, *is_valid| {
                    if (is_valid.* and (entry.bbox_size_px[0] <= 0 or entry.bbox_size_px[1] <= 0)) {
                        is_valid.* = false;
                    }
                }
            }
        }
        if (self.glyph_cache_non_ascii) |cache| {
            if (self.glyph_keys_non_ascii) |keys| {
                const len = @min(cache.len, keys.len);
                for (cache[0..len], keys[0..len]) |entry, *key| {
                    if (key.* != GLYPH_CACHE_INVALID_KEY and
                        (entry.bbox_size_px[0] <= 0 or entry.bbox_size_px[1] <= 0))
                    {
                        key.* = GLYPH_CACHE_INVALID_KEY;
                    }
                }
            }
        }
        if (self.glyph_cache_by_id) |cache| {
            if (self.glyph_keys_by_id) |keys| {
                const len = @min(cache.len, keys.len);
                for (cache[0..len], keys[0..len]) |entry, *key| {
                    if (key.* != GLYPH_CACHE_INVALID_KEY and
                        (entry.bbox_size_px[0] <= 0 or entry.bbox_size_px[1] <= 0))
                    {
                        key.* = GLYPH_CACHE_INVALID_KEY;
                    }
                }
            }
        }
    }

    pub fn resetAtlasCapacityRetryBackoff(self: *Core) void {
        self.atlas_has_capacity_negative = false;
        self.atlas_negative_retry_at = null;
        self.atlas_negative_retry_delay_ns = 250 * std.time.ns_per_ms;
        self.atlas_negative_recovery_armed = false;
        self.atlas_negative_retry_grid_rev = self.grid.glyph_working_set_rev;
        self.atlas_negative_retry_style_rev = self.hl.glyph_style_rev;
    }

    pub fn resetAtlasMaintenanceBackoff(self: *Core) void {
        self.resetAtlasCapacityRetryBackoff();
        self.resetTransientGlyphRetryBackoff();
    }

    /// Complete a reprobe after every frontend consumer accepted the flush.
    /// Absence of a renewed capacity-negative means the old missing glyph left
    /// the visible set (or the repack succeeded), so future episodes start at
    /// the minimum delay.
    pub fn finishAtlasCapacityRetry(self: *Core) void {
        if (!self.atlas_negative_recovery_armed or self.atlas_has_capacity_negative) return;
        self.atlas_negative_recovery_armed = false;
        self.atlas_negative_retry_at = null;
        self.atlas_negative_retry_delay_ns = 250 * std.time.ns_per_ms;
    }

    fn finishTransientGlyphRetry(self: *Core) void {
        if (!self.transient_glyph_recovery_armed or self.transient_glyph_has_negative) return;
        self.resetTransientGlyphRetryBackoff();
    }

    pub fn finishAtlasMaintenance(self: *Core) void {
        self.finishAtlasCapacityRetry();
        self.finishTransientGlyphRetry();
    }

    fn beginNegativeGlyphReprobe(self: *Core) void {
        self.invalidateNegativeGlyphCacheEntries();
        self.invalidateMirroredFrameState();
        self.grid.markAllDirty();
        var sg_it = self.grid.sub_grids.valueIterator();
        while (sg_it.next()) |sg| {
            sg.markAllDirty();
            sg.scroll_fast_path_blocked = true;
        }
        self.grid.cursor_rev +%= 1;
    }

    /// Schedule/execute a selective retry for cached capacity misses. One real
    /// working-set or glyph-style change arms an absolute deadline, allowing the
    /// existing frontend one-shot timer to drive a reprobe even when Neovim is
    /// otherwise idle. An unchanged impossible set has no deadline and therefore
    /// causes no atlas churn.
    fn armAtlasCapacityRetryAt(self: *Core, now: i128) bool {
        if (!self.atlas_has_capacity_negative) {
            return false;
        }

        if (self.atlas_negative_retry_grid_rev != self.grid.glyph_working_set_rev or
            self.atlas_negative_retry_style_rev != self.hl.glyph_style_rev)
        {
            self.atlas_negative_retry_grid_rev = self.grid.glyph_working_set_rev;
            self.atlas_negative_retry_style_rev = self.hl.glyph_style_rev;
            if (self.atlas_negative_retry_at == null) {
                self.atlas_negative_retry_at = retryDeadline(now, self.atlas_negative_retry_delay_ns);
            }
        }

        const retry_at = self.atlas_negative_retry_at orelse return false;
        if (now < retry_at) return false;

        self.atlas_negative_retry_at = null;
        self.atlas_negative_recovery_armed = true;
        // Start a fresh observation window. markAllDirty below guarantees that
        // every visible invalidated negative is reprobed. If none recur, the
        // old missing glyph left the working set and the next flush can retire
        // the episode instead of forcing another full redraw on every edit.
        self.atlas_has_capacity_negative = false;
        return true;
    }

    pub fn prepareAtlasCapacityRetryAt(self: *Core, now: i128) bool {
        if (!self.armAtlasCapacityRetryAt(now)) return false;
        self.beginNegativeGlyphReprobe();
        return true;
    }

    fn armTransientGlyphRetryAt(self: *Core, now: i128) bool {
        if (!self.transient_glyph_has_negative) return false;
        if (self.transient_glyph_retry_at == null and
            self.transient_glyph_retry_attempts >= TRANSIENT_GLYPH_RETRY_MAX_ATTEMPTS and
            self.transientGlyphWorkingSetChanged())
        {
            // Exhausted blanks are still cached, so a changed working set may
            // never call the rasterizer and cannot rely on record...() to
            // restart the budget. Schedule the fresh episode here.
            self.restartTransientGlyphRetryEpisode(now);
        }
        const retry_at = self.transient_glyph_retry_at orelse return false;
        if (now < retry_at) return false;

        self.transient_glyph_retry_at = null;
        self.transient_glyph_recovery_armed = true;
        self.transient_glyph_has_negative = false;
        return true;
    }

    pub fn prepareAtlasMaintenanceAt(self: *Core, now: i128) bool {
        const capacity_due = self.armAtlasCapacityRetryAt(now);
        const transient_due = self.armTransientGlyphRetryAt(now);
        if (!capacity_due and !transient_due) return false;
        self.beginNegativeGlyphReprobe();
        return true;
    }

    pub fn prepareAtlasMaintenance(self: *Core) bool {
        return self.prepareAtlasMaintenanceAt(clock.nowNs());
    }

    /// Restore a due reprobe after a frontend consumer rejected the flush.
    /// The attempt did not complete, so neither retry budget is consumed.
    pub fn rearmAtlasMaintenanceAfterAbort(self: *Core, retry_at: i128) void {
        if (self.atlas_negative_recovery_armed and self.atlas_negative_retry_at == null) {
            self.atlas_negative_recovery_armed = false;
            self.atlas_has_capacity_negative = true;
            self.atlas_negative_retry_at = retry_at;
        }
        if (self.transient_glyph_recovery_armed and self.transient_glyph_retry_at == null) {
            self.transient_glyph_recovery_armed = false;
            self.transient_glyph_has_negative = true;
            self.transient_glyph_retry_at = retry_at;
        }
    }

    fn blankGlyphEntry(bitmap: *const c_api.GlyphBitmap) c_api.GlyphEntry {
        const adv: f32 = @as(f32, @floatFromInt(bitmap.advance_26_6)) / 64.0;
        return c_api.GlyphEntry{
            .uv_min = .{ 0, 0 },
            .uv_max = .{ 0, 0 },
            .bbox_origin_px = .{ 0, 0 },
            .bbox_size_px = .{ 0, 0 },
            .advance_px = adv,
            .ascent_px = bitmap.ascent_px,
            .descent_px = bitmap.descent_px,
            .bytes_per_pixel = bitmap.bytes_per_pixel,
        };
    }

    /// Replace the atlas texture, doubled toward the maximum when `grow`.
    /// Every UV issued so far is invalid afterwards.
    fn replaceAtlas(self: *Core, grow: bool) void {
        if (grow) {
            self.atlas_w = @min(config.atlas_size_max, self.atlas_w *| 2);
            self.atlas_h = @min(config.atlas_size_max, self.atlas_h *| 2);
        }
        self.atlas_reset_during_flush = true;
        self.perf_atlas_full_reset_count +%= 1;
        self.reportCallbackError(.atlas_full, "atlas");
        self.resetCoreAtlas();
    }

    /// Common helper: pack a rasterized bitmap into the atlas, upload, and build a GlyphEntry.
    /// Handles whitespace, oversized glyphs, bounded atlas growth, UV computation.
    /// A glyph that cannot fit at the maximum atlas size returns a zero-bbox
    /// entry so callers can negative-cache it instead of forcing a full-screen
    /// retry on every flush.
    fn packAndUploadBitmap(self: *Core, bm: *const c_api.GlyphBitmap) ?c_api.GlyphEntry {
        // Whitespace / zero-size glyph → return entry with zero UVs.
        if (bm.width == 0 or bm.height == 0) {
            return blankGlyphEntry(bm);
        }

        const pad2 = self.atlas_packer.?.padding * 2;
        // Dimensions cross the C ABI and are therefore hostile input. Check
        // every addition before ShelfPacker.alloc performs the same arithmetic
        // with ordinary u32 operators. An unrepresentable bitmap can never fit
        // a frontend texture, so it is a stable blank rather than an upload.
        const packed_w = std.math.add(u32, bm.width, pad2) catch return blankGlyphEntry(bm);
        const packed_h = std.math.add(u32, bm.height, pad2) catch return blankGlyphEntry(bm);
        const packed_h_with_border = std.math.add(u32, packed_h, 1) catch return blankGlyphEntry(bm);

        // Grow before packing when a single glyph cannot fit the current
        // texture. Growth invalidates every old UV, exactly like a reset.
        while (glyphNeedsGrow(packed_w, packed_h_with_border, self.atlas_w, self.atlas_h)) {
            self.replaceAtlas(true);
            if (self.flush_aborted) return null;
        }

        // Still oversized at the frontend-supported maximum: preserve the
        // existing texture and cache a permanent miss for this atlas/font
        // generation.
        if (packed_w > self.atlas_w or packed_h_with_border > self.atlas_h) {
            return blankGlyphEntry(bm);
        }

        const log_on = self.log.cb != null;

        // Try to pack.
        var packer = &(self.atlas_packer.?);
        const t_pack: i128 = if (log_on) clock.nowNs() else 0;
        var alloc_reset_seq = self.atlas_reset_seq;
        var rect = packer.alloc(bm.width, bm.height);

        // Fallback for a flush that exhausts the atlas despite the
        // start-of-flush collection: reclaim what earlier flushes left behind.
        // Shelves this flush already filled are protected by the epoch, so the
        // rows it has composed keep their UVs.
        if (rect == null and self.collectAtlasGarbage()) {
            rect = packer.alloc(bm.width, bm.height);
        }

        if (rect == null) {
            const action = atlasFullAction(.{
                .atlas_w = self.atlas_w,
                .atlas_h = self.atlas_h,
                .resets_this_flush = self.atlas_full_resets_this_flush,
                .has_capacity_negative = self.atlas_has_capacity_negative,
                .negative_recovery_armed = self.atlas_negative_recovery_armed,
            });
            switch (action) {
                .grow, .reset_same_size => {
                    if (action == .reset_same_size) self.atlas_full_resets_this_flush = 1;
                    self.replaceAtlas(action == .grow);
                    if (self.flush_aborted) return null;
                    packer = &(self.atlas_packer.?);
                    alloc_reset_seq = self.atlas_reset_seq;
                    rect = packer.alloc(bm.width, bm.height);
                },
                .negative => {},
            }
        }
        if (rect == null) {
            self.recordAtlasCapacityNegative();
            return blankGlyphEntry(bm);
        }
        if (log_on) {
            const dt: u64 = @intCast(@max(0, clock.nowNs() - t_pack));
            self.perf_pack_ns_total +%= dt;
        }

        const r = rect.?;

        // Upload glyph bitmap
        if (self.cb.on_atlas_upload) |f| {
            const t_up: i128 = if (log_on) clock.nowNs() else 0;
            f(self.ctx, r.x + packer.padding, r.y + packer.padding, bm.width, bm.height, bm);
            if (log_on) {
                const dt: u64 = @intCast(@max(0, clock.nowNs() - t_up));
                self.perf_upload_ns_total +%= dt;
                self.perf_upload_calls +%= 1;
            }
        }

        // on_atlas_upload's C ABI is void, so a frontend that discovers the
        // upload didn't actually land (e.g. macOS GlyphAtlas dropping it on
        // a reader-gate timeout or a failed pending blit) has no return
        // value to report that through -- it signals failure by calling
        // zonvie_core_abort_flush (and zonvie_core_invalidate_glyph_cache)
        // synchronously from inside the callback above instead. Checking
        // flush_aborted here and returning null (skipping the UV
        // computation and GlyphEntry below) is what actually stops the
        // caller from re-caching a bad entry: the cache invalidation the
        // callback already did happens BEFORE this point, so without this
        // check the entry built below would be written right back into the
        // just-cleared glyph_cache_by_id/glyph_cache_non_ascii, undoing it.
        if (self.flush_aborted or self.atlas_reset_seq != alloc_reset_seq) {
            // A rejected upload did not consume texture space. Restore the
            // shelf cursor only while it still names the same atlas generation;
            // an invalidate callback may already have replaced the packer.
            if (self.atlas_reset_seq == alloc_reset_seq and self.atlas_packer != null) {
                self.atlas_packer.?.undoLastAlloc();
            }
            if (self.atlas_reset_seq != alloc_reset_seq) self.flush_aborted = true;
            return null;
        }

        // Compute UVs (excluding padding)
        const uvs = packer.computeUV(r.x, r.y, bm.width, bm.height);

        // Build GlyphEntry
        const adv: f32 = @as(f32, @floatFromInt(bm.advance_26_6)) / 64.0;
        const bearing_x_f: f32 = @floatFromInt(bm.bearing_x);
        const bearing_y_f: f32 = @floatFromInt(bm.bearing_y);
        const bm_h_f: f32 = @floatFromInt(bm.height);
        const bm_w_f: f32 = @floatFromInt(bm.width);

        return c_api.GlyphEntry{
            .uv_min = .{ uvs[0], uvs[1] },
            .uv_max = .{ uvs[2], uvs[3] },
            .bbox_origin_px = .{ bearing_x_f, bearing_y_f - bm_h_f },
            .bbox_size_px = .{ bm_w_f, bm_h_f },
            .advance_px = adv,
            .ascent_px = bm.ascent_px,
            .descent_px = bm.descent_px,
            .bytes_per_pixel = bm.bytes_per_pixel,
        };
    }

    /// Mark the shelf a vertex's UV points into as still referenced. One lookup
    /// per vertex covers both edges of the quad: the six vertices carry
    /// uv_min[1] and uv_max[1] between them, so a glyph whose lower edge lands
    /// on the next shelf's first row is marked by its own bottom vertices.
    fn markShelfLiveForUv(
        packer: *const shelf_packer.ShelfPacker,
        order: []const u16,
        live: *[shelf_packer.max_shelves]bool,
        uv_y: f32,
    ) void {
        if (uv_y <= 0 or uv_y > 1) return;
        const h_f: f32 = @floatFromInt(packer.height);
        const y_f = uv_y * h_f;
        if (y_f < 0) return;
        const y: u32 = @intFromFloat(@min(y_f, h_f - 1));
        if (packer.shelfIndexForYOrdered(order, y)) |idx| live[idx] = true;
    }

    /// True when grid 1, every visible sub-grid and every surface the frontend
    /// owns is accounted for; see gridAccountedForCollect.
    fn mainRowsAccountedForCollect(self: *Core) bool {
        if (!self.gridAccountedForCollect(1, &self.grid.main_buf)) return false;
        var it = self.grid.sub_grids.iterator();
        while (it.next()) |entry| {
            const grid_id = entry.key_ptr.*;
            const sg = entry.value_ptr;
            if (sg.rows == 0 or sg.cols == 0) continue;
            const visible = self.grid.win_pos.contains(grid_id) or
                self.grid.external_grids.contains(grid_id);
            if (!visible) continue;
            if (!self.gridAccountedForCollect(grid_id, sg)) return false;
        }
        // A surface the frontend still shows without a visible buffer here
        // (destroyed, or a hidden synthetic grid) is read from its mirror
        // alone: every row it holds must be valid, or it could keep a glyph
        // this collection recycles.
        var known_it = self.known_external_grids.keyIterator();
        while (known_it.next()) |key| {
            const grid_id = key.*;
            if (self.grid.sub_grids.contains(grid_id) and self.grid.external_grids.contains(grid_id)) continue;
            const m = self.glyph_mirror.getPtr(grid_id) orelse return false;
            if (m.valid.bit_length < m.rows.items.len) return false;
            if (m.valid.count() != m.rows.items.len) return false;
        }
        return true;
    }

    /// True when every row `grid_id` is showing is either mirrored here (so its
    /// atlas references are readable) or already dirty (so this flush
    /// regenerates it first). Otherwise a retained row this core cannot see
    /// could keep a glyph reclamation recycles underneath it.
    fn gridAccountedForCollect(self: *Core, grid_id: i64, buf: *const grid_mod.GridBuf) bool {
        const rows = buf.rows;
        if (rows == 0 or buf.cols == 0) return true;
        if (buf.dirty_all) return true;
        const m = self.glyph_mirror.getPtr(grid_id) orelse return false;
        if (m.rows.items.len < rows) return false;
        var r: u32 = 0;
        while (r < rows) : (r += 1) {
            if (r < m.valid.bit_length and m.valid.isSet(r)) continue;
            if (buf.isRowDirty(r)) continue;
            return false;
        }
        return true;
    }

    /// Keep the UVs of a row a row-shift hint just vacated, so reclamation
    /// still counts glyphs the frontend's retained copy may keep drawing during
    /// the sub-row ease. A failed copy costs reclamation accuracy only, so it
    /// is not reported to the caller.
    fn shadowDepartedRow(self: *Core, row: *std.ArrayListUnmanaged(f32)) void {
        if (row.items.len == 0) return;
        const slot = self.retained_shadow_next % self.retained_uv_shadow.len;
        const buf = &self.retained_uv_shadow[slot];
        buf.clearRetainingCapacity();
        buf.appendSlice(self.alloc, row.items) catch {
            self.retained_shadow_age[slot] = retained_shadow_expiry;
            return;
        };
        self.retained_shadow_age[slot] = 0;
        self.retained_shadow_next = (slot + 1) % self.retained_uv_shadow.len;
    }

    fn keepReplacedRowUvs(self: *Core, m: *const GlyphMirror, row: usize, old: *const std.ArrayListUnmanaged(f32)) void {
        if (old.items.len == 0) return;
        if (row >= m.valid.bit_length or !m.valid.isSet(row)) return;
        // Reserved at flush begin, so the row path never allocates. A row
        // past the reserve degrades to no mid-flush collection.
        if (self.flush_replaced_uvs.unusedCapacitySlice().len < old.items.len) {
            self.flush_replaced_uvs_lost = true;
            return;
        }
        self.flush_replaced_uvs.appendSliceAssumeCapacity(old.items);
    }

    /// Test seam: whether a departed row's UV is still counted live.
    pub fn departedUvIsLive(self: *Core, uv_y: f32) bool {
        for (self.retained_shadow_age, &self.retained_uv_shadow) |age, *buf| {
            if (age >= retained_shadow_expiry) continue;
            for (buf.items) |u| {
                if (u == uv_y) return true;
            }
        }
        return false;
    }

    fn ageRetainedShadows(self: *Core) void {
        for (&self.retained_shadow_age, &self.retained_uv_shadow) |*age, *buf| {
            if (age.* >= retained_shadow_expiry) continue;
            age.* += 1;
            if (age.* >= retained_shadow_expiry) buf.clearRetainingCapacity();
        }
    }

    /// Reclaim atlas space before this flush generates anything, while the
    /// glyph mirrors still describe exactly what the frontend is showing.
    ///
    /// Collecting mid-generation instead was actively harmful: the rows this
    /// flush had already recomposed were not mirrored yet, so the glyphs it had
    /// just packed looked unreferenced, were reclaimed, and had to be
    /// rasterized again on the next pass — the atlas never held a screenful for
    /// longer than one flush.
    pub fn collectAtlasGarbageIfNeeded(self: *Core) void {
        self.ageRetainedShadows();
        // Mirrors describe the screen again: the previous flush committed, or
        // was refused and display_mirror_stale holds collection off.
        self.flush_replaced_uvs.clearRetainingCapacity();
        self.flush_replaced_uvs_lost = false;
        // Each mirrored row is replaced at most once per flush, except by the
        // row retry after an atlas reset, which only costs mid-flush collection.
        var mirrored_uvs: usize = 0;
        var mirror_it = self.glyph_mirror.valueIterator();
        while (mirror_it.next()) |m| {
            for (m.rows.items) |row| mirrored_uvs += row.items.len;
        }
        self.flush_replaced_uvs.ensureTotalCapacity(self.alloc, mirrored_uvs) catch {
            self.flush_replaced_uvs_lost = true;
        };
        if (self.atlas_packer == null) return;
        const packer = &(self.atlas_packer.?);
        const total: u64 = @as(u64, packer.width) * packer.height;
        if (total == 0) return;
        // free/total < 1/64: collect up front only when the atlas is close
        // enough to exhaustion that this flush would otherwise hit the reset
        // path mid-generation. The multiplier is the reciprocal of that
        // fraction, so the two move together.
        //
        // A collection is not cheap: it walks every glyph vertex on screen and
        // both 16384-entry glyph tables. Raising the trigger to 1/8 — which an
        // earlier version of this comment described, against a constant that
        // has always meant 1/64 — costs more than it saves. Measured on
        // test/perf/test_60fps.py, Release, against this same tree: p50
        // 2.09/2.12ms -> 2.53/2.85ms, p95 6.29/6.96ms -> 10.68/12.28ms,
        // on-glass slips 0.169/0.252/s -> 0.422/1.014/s, with no improvement
        // in p99. Ordinary pressure is handled by the collection inside
        // packAndUploadBitmap, which reclaims exactly as much as the flush
        // needs instead of dropping cache entries it is about to want back.
        if (packer.freeAreaPx() * 64 < total) _ = self.collectAtlasGarbage();
        // Everything packed from here on belongs to this flush and stays
        // off-limits to the mid-flush collection.
        if (self.atlas_packer) |*p| p.beginEpoch();
    }

    /// Reclaim atlas shelves that nothing on screen references any more.
    ///
    /// The high-cardinality case this exists for is a full-width CJK buffer:
    /// every entering row brings a screenful-fraction of never-seen glyphs, so
    /// a bump-only atlas fills within seconds and the only previous recovery
    /// was a full reset — which clears every glyph cache, forces a whole
    /// viewport rebuild, and refills the atlas immediately, i.e. it spirals.
    ///
    /// Liveness comes from the vertices the frontend is actually holding (the
    /// per-grid glyph mirrors cover the retained rows; cursor_verts mirrors the
    /// cursor layer), never from glyph-cache reachability — a cache entry can
    /// be displaced by a hash collision while its glyph stays on screen, so
    /// "no cache entry points here" does not mean "nothing draws this".
    ///
    /// Returns true when at least one shelf became reusable.
    fn collectAtlasGarbage(self: *Core) bool {
        const log_on = self.log.cb != null;
        if (!self.isPhase2Atlas()) return false;
        if (self.atlas_packer == null) return false;
        if (self.display_mirror_stale) {
            if (log_on) self.log.write("[perf] atlas_gc skip=display_mirror_stale\n", .{});
            return false;
        }
        if (self.flush_replaced_uvs_lost) {
            if (log_on) self.log.write("[perf] atlas_gc skip=replaced_uvs_lost\n", .{});
            return false;
        }
        if (!self.mainRowsAccountedForCollect()) {
            if (log_on) self.log.write(
                "[perf] atlas_gc skip=rows mirrored_grids={d} grid_rows={d} dirty_all={any}\n",
                .{ self.glyph_mirror.count(), self.grid.rows, self.grid.main_buf.dirty_all },
            );
            return false;
        }

        const packer = &(self.atlas_packer.?);
        // Overflow means some bands were never recorded, not that the recorded
        // ones are unsafe to reclaim: an unrecorded band resolves to no shelf
        // index, so it marks nothing live (markShelfLiveForUv) and is never
        // dropped from the cache (entryLivesInDeadShelf), and
        // recycleDeadShelves only touches recorded shelves. Disqualifying the
        // whole collection here instead left reclamation off for the rest of
        // the session after a single overflow, because this is the only path
        // that can free tracking slots.
        if (packer.shelf_count == 0) {
            if (log_on) self.log.write(
                "[perf] atlas_gc skip=shelves count={d} overflow={any}\n",
                .{ packer.shelf_count, packer.shelf_overflow },
            );
            return false;
        }

        var live: [shelf_packer.max_shelves]bool = @splat(false);

        // Resolving a UV to a shelf happens once per glyph vertex on screen and
        // again per cached entry, so the ordering is built once here and shared
        // by both passes. Valid until mergeAdjacentRecycled renumbers shelves.
        var y_order: [shelf_packer.max_shelves]u16 = undefined;
        const order = y_order[0..packer.buildYOrder(&y_order)];

        // Every grid's own mirror: under ext_multigrid the main grid holds
        // almost nothing, so its rows alone would miss most glyphs on screen.
        var mirror_it = self.glyph_mirror.iterator();
        while (mirror_it.next()) |entry| {
            const m = entry.value_ptr;
            for (m.rows.items, 0..) |row_uvs, r| {
                if (r >= m.valid.bit_length or !m.valid.isSet(r)) continue;
                for (row_uvs.items) |uv_y| {
                    markShelfLiveForUv(packer, order, &live, uv_y);
                }
            }
        }
        for (self.cursor_verts.items) |v| {
            markShelfLiveForUv(packer, order, &live, v.texCoord[1]);
        }
        for (self.flush_replaced_uvs.items) |uv_y| {
            markShelfLiveForUv(packer, order, &live, uv_y);
        }
        // The row this flush is composing right now. Its quads are not
        // mirrored yet, and a glyph it took from the cache was allocated in
        // an earlier epoch, so the epoch guard does not cover it either.
        if (self.inflight_row_verts) |row| {
            for (row.items) |v| {
                markShelfLiveForUv(packer, order, &live, v.texCoord[1]);
            }
        }
        // Rows the frontend may still be drawing out of its own retained copy,
        // whose cache slots this core has already reused.
        for (self.retained_shadow_age, &self.retained_uv_shadow) |age, *buf| {
            if (age >= retained_shadow_expiry) continue;
            for (buf.items) |uv_y| {
                markShelfLiveForUv(packer, order, &live, uv_y);
            }
        }

        const recycled = packer.recycleDeadShelves(&live);
        if (log_on) {
            var live_count: u32 = 0;
            for (live[0..packer.shelf_count]) |l| {
                if (l) live_count += 1;
            }
            self.log.write(
                "[perf] atlas_gc shelves={d} live={d} recycled={d}\n",
                .{ packer.shelf_count, live_count, recycled },
            );
        }
        if (recycled == 0) return false;

        // Every cached entry that pointed into a reclaimed shelf must go: the
        // space is about to hold a different glyph, and a surviving entry
        // would be a permanent cache hit returning the wrong UVs.
        if (self.glyph_cache_ascii) |cache| {
            if (self.glyph_valid_ascii) |valid| {
                const len = @min(cache.len, valid.len);
                for (cache[0..len], valid[0..len]) |entry, *is_valid| {
                    if (!is_valid.*) continue;
                    if (self.entryLivesInDeadShelf(packer, order, &live, entry)) is_valid.* = false;
                }
            }
        }
        self.dropKeyedEntriesInDeadShelves(packer, order, &live, self.glyph_cache_non_ascii, self.glyph_keys_non_ascii);
        self.dropKeyedEntriesInDeadShelves(packer, order, &live, self.glyph_cache_by_id, self.glyph_keys_by_id);
        // Only now that no cache entry names a reclaimed shelf can shelves be
        // renumbered. Fusing the free runs is what lets a tall glyph land in
        // space vacated by short ones.
        packer.mergeAdjacentRecycled();
        return true;
    }

    fn entryLivesInDeadShelf(
        self: *Core,
        packer: *const shelf_packer.ShelfPacker,
        order: []const u16,
        live: *const [shelf_packer.max_shelves]bool,
        entry: c_api.GlyphEntry,
    ) bool {
        _ = self;
        if (entry.bbox_size_px[0] <= 0 or entry.bbox_size_px[1] <= 0) return false;
        const uv_y = entry.uv_min[1];
        if (uv_y <= 0 or uv_y > 1) return false;
        const h_f: f32 = @floatFromInt(packer.height);
        const y: u32 = @intFromFloat(@min(uv_y * h_f, h_f - 1));
        const idx = packer.shelfIndexForYOrdered(order, y) orelse return false;
        return !live[idx];
    }

    fn dropKeyedEntriesInDeadShelves(
        self: *Core,
        packer: *const shelf_packer.ShelfPacker,
        order: []const u16,
        live: *const [shelf_packer.max_shelves]bool,
        cache_opt: ?[]c_api.GlyphEntry,
        keys_opt: ?[]u64,
    ) void {
        const cache = cache_opt orelse return;
        const keys = keys_opt orelse return;
        const len = @min(cache.len, keys.len);
        for (cache[0..len], keys[0..len]) |entry, *key| {
            if (key.* == GLYPH_CACHE_INVALID_KEY) continue;
            if (self.entryLivesInDeadShelf(packer, order, live, entry)) key.* = GLYPH_CACHE_INVALID_KEY;
        }
    }

    /// Ensure atlas is lazily initialized.
    fn ensureAtlasInit(self: *Core) bool {
        if (!self.atlas_initialized) {
            self.atlas_packer = shelf_packer.ShelfPacker.init(self.atlas_w, self.atlas_h);
            if (self.cb.on_atlas_create) |f| {
                const log_on = self.log.cb != null;
                const t: i128 = if (log_on) clock.nowNs() else 0;
                f(self.ctx, self.atlas_w, self.atlas_h);
                if (log_on) {
                    const dt: u64 = @intCast(@max(0, clock.nowNs() - t));
                    self.perf_atlas_create_ns_total +%= dt;
                    self.perf_atlas_create_calls +%= 1;
                }
            }
            if (self.flush_aborted) {
                self.atlas_packer = null;
                return false;
            }
            self.atlas_initialized = true;
        }
        return true;
    }

    /// Pre-rasterize printable ASCII (0x20-0x7E) for all style combos
    /// to eliminate cold-cache DWrite spikes on first flush.
    /// Called once after loadAsciiTables() succeeds (on font init).
    pub fn preRasterizeAscii(self: *Core) bool {
        if (self.flush_aborted) return false;
        // Guard: required callbacks must be set (ensureGlyphByID unwraps .?)
        if (self.cb.on_rasterize_glyph_by_id == null) return true;
        if (self.cb.on_atlas_upload == null) return true;
        if (self.cb.on_atlas_create == null) return true;

        self.initGlyphCache() catch return false;
        const cache = self.glyph_cache_by_id orelse return false;
        const keys = self.glyph_keys_by_id orelse return false;
        const scalar_cache = self.glyph_cache_ascii orelse return false;
        const scalar_valid = self.glyph_valid_ascii orelse return false;
        // Modulus MUST be the physical hash-table length, not the mutable size field.
        // glyph_cache_non_ascii_size can drift from the allocated arrays (a concurrent
        // setGlyphCacheSize updates the size field before the arrays are reallocated),
        // and hashing with a larger modulus then indexes past the end of `keys`/`cache`
        // -> "index out of bounds". Deriving the modulus from keys.len can never do that.
        const CACHE_SIZE = @as(u32, @intCast(keys.len));
        if (CACHE_SIZE == 0) return false;

        const style_combos = [4]u32{ 0, c_api.STYLE_BOLD, c_api.STYLE_ITALIC, c_api.STYLE_BOLD | c_api.STYLE_ITALIC };

        var rasterized: u32 = 0;
        var skipped: u32 = 0;

        for (0..4) |si| {
            if (self.flush_aborted) return false;
            const gids = &self.ascii_glyph_ids[si];
            const c_style = style_combos[si];

            for (0x20..0x7F) |scalar| {
                if (self.flush_aborted) return false;
                const gid = gids[scalar];
                if (gid == 0) continue; // .notdef

                const slot_key = glyphCacheSlotKey(gid, @intCast(si), 0);
                const key = slot_key.key;
                const probe = glyphCacheProbe(keys, key, slot_key.hash);
                const scalar_index = scalar * 4 + si;

                // Already cached by glyph ID. Mirror it into the canonical
                // scalar*4+style slot used by both row and cursor fast paths.
                // A blank by-ID entry may be a normal primary-face miss, so
                // resolve the scalar fallback before publishing that slot.
                if (probe.hit) |hit| {
                    var scalar_entry = cache[hit];
                    var can_mirror = scalar_entry.bbox_size_px[0] > 0 and scalar_entry.bbox_size_px[1] > 0;
                    if ((scalar_entry.bbox_size_px[0] <= 0 or scalar_entry.bbox_size_px[1] <= 0) and
                        self.cb.on_rasterize_glyph != null)
                    {
                        scalar_entry = self.ensureGlyphPhase2(0, @intCast(scalar), c_style, .none) orelse {
                            if (self.flush_aborted) return false;
                            skipped += 1;
                            continue;
                        };
                        can_mirror = true;
                    }
                    if (can_mirror and scalar_index < scalar_cache.len and scalar_index < scalar_valid.len) {
                        scalar_cache[scalar_index] = scalar_entry;
                        scalar_valid[scalar_index] = true;
                    }
                    skipped += 1;
                    continue;
                }

                // Rasterize + pack + upload
                if (self.ensureGlyphByID(0, gid, c_style, .none)) |entry| {
                    cache[probe.insert] = entry;
                    keys[probe.insert] = key;
                    var scalar_entry = entry;
                    var can_mirror = entry.bbox_size_px[0] > 0 and entry.bbox_size_px[1] > 0;
                    if ((entry.bbox_size_px[0] <= 0 or entry.bbox_size_px[1] <= 0) and
                        self.cb.on_rasterize_glyph != null)
                    {
                        scalar_entry = self.ensureGlyphPhase2(0, @intCast(scalar), c_style, .none) orelse {
                            if (self.flush_aborted) return false;
                            rasterized += 1;
                            continue;
                        };
                        can_mirror = true;
                    }
                    if (can_mirror and scalar_index < scalar_cache.len and scalar_index < scalar_valid.len) {
                        scalar_cache[scalar_index] = scalar_entry;
                        scalar_valid[scalar_index] = true;
                    }
                    rasterized += 1;
                } else if (self.flush_aborted) {
                    return false;
                }
            }
        }

        self.log.write("[perf] preRasterizeAscii rasterized={d} skipped={d}\n", .{ rasterized, skipped });
        return true;
    }

    /// Phase 2 glyph resolution: rasterize → pack → upload → build GlyphEntry.
    /// A non-aborting rasterizer miss returns a blank negative-cache entry and
    /// arms bounded maintenance retries. Upload/create failures use
    /// flush_aborted and still return null, immediately rejecting the whole
    /// transaction rather than publishing a blank.
    /// Rasterize one glyph through a frontend callback, time it, and pack the
    /// result into the atlas.
    ///
    /// The two entry points below differ in one callback and one decision, and
    /// both had the whole body written out. `arm_transient_retry` is required
    /// rather than defaulted so a third caller has to answer it: it arms the
    /// bounded reprobe that recovers a glyph the rasterizer failed to produce
    /// once, and the two existing callers answer it differently — see each.
    fn ensureGlyphRasterized(
        self: *Core,
        font_id: u32,
        key: u32,
        style_flags: u32,
        rasterize: c_api.RasterizeGlyphFn,
        rasterize_ex: ?c_api.RasterizeGlyphExFn,
        arm_transient_retry: bool,
        fit: glyph_fit.Fit,
    ) ?c_api.GlyphEntry {
        const log_on = self.log.cb != null;
        const t_total: i128 = if (log_on) clock.nowNs() else 0;
        defer if (log_on) {
            const dt: u64 = @intCast(@max(0, clock.nowNs() - t_total));
            self.perf_atlas_total_ns_total +%= dt;
            self.perf_atlas_total_calls +%= 1;
        };

        if (!self.ensureAtlasInit()) return null;

        // Ask the frontend to rasterize (no packing / UV).
        var bm: c_api.GlyphBitmap = std.mem.zeroes(c_api.GlyphBitmap);
        const t_r: i128 = if (log_on) clock.nowNs() else 0;
        const ok = if (font_id != 0 and rasterize_ex != null)
            rasterize_ex.?(self.ctx, font_id, key, style_flags, &bm)
        else
            rasterize(self.ctx, key, style_flags, &bm);
        if (log_on) {
            const dt: u64 = @intCast(@max(0, clock.nowNs() - t_r));
            self.perf_rasterize_ns_total +%= dt;
            self.perf_rasterize_calls +%= 1;
        }
        if (self.flush_aborted) return null;
        if (ok == 0) {
            self.reportCallbackError(.glyph_rasterize, "rasterize_glyph");
            if (arm_transient_retry) self.recordTransientGlyphNegative();
            return blankGlyphEntry(&bm);
        }

        if (fit != .none) {
            const fitted = self.fitBitmapToCells(&bm, fit, self.cellWidthPx(font_id), .{
                .id = key,
                .by_id = rasterize == self.cb.on_rasterize_glyph_by_id,
                .font_id = font_id,
                .style_flags = style_flags,
            });
            return self.packAndUploadBitmap(&fitted);
        }
        return self.packAndUploadBitmap(&bm);
    }

    /// The cell width glyphs of `font_id` are laid out in.
    fn cellWidthPx(self: *const Core, font_id: u32) u32 {
        if (font_id == 0) return self.cell_w_px;
        return self.font_slots.slots[font_id].cell_w_px;
    }

    /// What was rasterized, for the fit's log line only.
    const FitSubject = struct {
        /// A scalar, or a glyph id when `by_id`.
        id: u32,
        by_id: bool,
        font_id: u32,
        style_flags: u32,
    };

    /// `bm` with its ink moved or resampled into `fit`'s cells, each
    /// `cell_w_px` wide (glyph_fit.plan). A scaled result points into
    /// glyph_fit_buf and is stored top row first.
    ///
    /// The bitmap crosses the C ABI. One the plan cannot read (no pixels, an
    /// unknown pixel format, a pitch shorter than a row, a size no glyph has)
    /// or a scratch buffer that cannot grow comes back unchanged: the glyph
    /// is then drawn as rasterized, which is what it was before fitting.
    fn fitBitmapToCells(self: *Core, bm: *const c_api.GlyphBitmap, fit: glyph_fit.Fit, cell_w_px: u32, subject: FitSubject) c_api.GlyphBitmap {
        const bpp = bm.bytes_per_pixel;
        const pixels = bm.pixels orelse return bm.*;
        const avail_w_px = std.math.mul(u32, fit.cols(), cell_w_px) catch return bm.*;
        if (avail_w_px == 0 or bm.width == 0 or bm.height == 0) return bm.*;
        if (bm.width > glyph_fit.MAX_SRC_PX or bm.height > glyph_fit.MAX_SRC_PX) return bm.*;
        if (bpp != 1 and bpp != 3 and bpp != 4) return bm.*;
        const pitch_abs: u32 = @abs(bm.pitch);
        if (@as(u64, pitch_abs) < @as(u64, bm.width) * bpp) return bm.*;
        const src: glyph_fit.BitmapView = .{
            .pixels = pixels,
            .width = bm.width,
            .height = bm.height,
            .pitch = pitch_abs,
            .bytes_per_pixel = bpp,
            .bottom_up = bm.pitch < 0,
        };
        const ink = glyph_fit.inkSpan(src, glyph_fit.INK_THRESHOLD) orelse return bm.*;
        const slack_px = fit.slackPx(cell_w_px);
        var out = bm.*;
        // The frontends disagree on the descent's sign (FreeType's is
        // negative); the line box takes it as a distance.
        const line: glyph_fit.LineBox = .{ .ascent_px = bm.ascent_px, .descent_px = @abs(bm.descent_px) };
        const fit_plan = glyph_fit.plan(bm.bearing_x, bm.bearing_y, bm.height, ink, avail_w_px, slack_px, line);
        if (self.log.cb != null) {
            // ink0 is the span with no threshold: its excess over `ink` is
            // the fringe the threshold set aside.
            const ink0 = glyph_fit.inkSpan(src, 0) orelse ink;
            self.log.write("[glyph_fit] id=0x{x} by_id={} font={d} style={d} fit={s} bpp={d} size={d}x{d} bearing_x={d} ink0={d}..{d} ink={d}..{d} avail={d} slack={d} plan={s}\n", .{
                subject.id, subject.by_id, subject.font_id, subject.style_flags, @tagName(fit),
                bpp,        bm.width,      bm.height,       bm.bearing_x,        ink0.lo,
                ink0.hi,    ink.lo,        ink.hi,          avail_w_px,          slack_px,
                @tagName(fit_plan),
            });
        }
        switch (fit_plan) {
            .keep => {},
            .shift => |dx| out.bearing_x +|= dx,
            .scale => |s| {
                // The cell width crosses the ABI too: a row of dst_w pixels
                // must still be a pitch.
                const pitch = std.math.cast(i32, @as(u64, s.dst_w) * bpp) orelse return bm.*;
                const len = @as(usize, s.dst_w) * s.dst_h * bpp;
                self.glyph_fit_buf.resize(self.alloc, len) catch return bm.*;
                self.glyph_fit_scratch.resize(self.alloc, glyph_fit.downscaleScratchLen(bm.height, s.dst_w, bpp)) catch return bm.*;
                glyph_fit.downscale(src, s.src_lo, s.src_hi, self.glyph_fit_buf.items, s.dst_w, s.dst_h, self.glyph_fit_scratch.items);
                out.pixels = self.glyph_fit_buf.items.ptr;
                out.width = s.dst_w;
                out.height = s.dst_h;
                out.pitch = pitch;
                out.bearing_x = s.bearing_x;
                out.bearing_y = s.bearing_y;
            },
        }
        return out;
    }

    /// `font_id` 0 is the global font; another goes to the _ex callback.
    /// `fit` is glyph_fit.fitFor for the cell being drawn. Callers cache the
    /// result under a key that includes it (glyph_fit.keyWithFit).
    pub fn ensureGlyphPhase2(self: *Core, font_id: u32, scalar: u32, style_flags: u32, fit: glyph_fit.Fit) ?c_api.GlyphEntry {
        return self.ensureGlyphRasterized(
            font_id,
            scalar,
            style_flags,
            self.cb.on_rasterize_glyph.?,
            self.cb.on_rasterize_glyph_ex,
            // A scalar that failed to rasterize is the case the bounded
            // reprobe exists for: a font the frontend had not finished
            // loading yet answers on a later attempt.
            true,
            fit,
        );
    }

    /// Phase B: Resolve a shaped glyph by its glyph ID (post-shaping).
    /// Similar to ensureGlyphPhase2 but uses on_rasterize_glyph_by_id callback.
    /// A zero result is a cacheable blank but does not itself arm maintenance:
    /// primary-face misses commonly succeed through the caller's scalar/fallback
    /// font path. Only a final scalar miss starts the bounded retry episode.
    /// `fit` as for ensureGlyphPhase2.
    pub fn ensureGlyphByID(self: *Core, font_id: u32, glyph_id: u32, style_flags: u32, fit: glyph_fit.Fit) ?c_api.GlyphEntry {
        return self.ensureGlyphRasterized(
            font_id,
            glyph_id,
            style_flags,
            self.cb.on_rasterize_glyph_by_id.?,
            self.cb.on_rasterize_glyph_by_id_ex,
            // NOT armed, which is how this path has always behaved. A shaped
            // glyph that fails to rasterize caches a blank and is not
            // reprobed. Nothing on record says that was decided rather than
            // omitted — the two bodies were maintained apart — so it is
            // preserved here and named, not quietly changed.
            false,
            fit,
        );
    }

    /// Reset core atlas: clear packer, invalidate cache, recreate texture.
    pub fn resetCoreAtlas(self: *Core) void {
        const capacity_reprobe_in_progress = self.atlas_negative_recovery_armed;
        self.atlas_reset_seq +%= 1;
        self.atlas_has_capacity_negative = false;
        self.atlas_negative_retry_at = null;
        if (!capacity_reprobe_in_progress) {
            self.atlas_negative_retry_delay_ns = 250 * std.time.ns_per_ms;
            self.atlas_negative_recovery_armed = false;
        }
        // Reinitialize rather than merely reset: atlas_w/h can grow when a
        // full atlas is encountered.
        self.atlas_packer = shelf_packer.ShelfPacker.init(self.atlas_w, self.atlas_h);
        self.resetGlyphCacheFlags();
        // Postcondition: no cache slot may still name a UV in the old texture.
        if (std.debug.runtime_safety) {
            if (self.glyph_valid_ascii) |valid| for (valid) |v| std.debug.assert(!v);
            if (self.glyph_keys_non_ascii) |keys| for (keys) |k| std.debug.assert(k == GLYPH_CACHE_INVALID_KEY);
            if (self.glyph_keys_by_id) |keys| for (keys) |k| std.debug.assert(k == GLYPH_CACHE_INVALID_KEY);
        }
        self.atlas_initialized = true;
        if (self.cb.on_atlas_create) |f| {
            const log_on = self.log.cb != null;
            const t: i128 = if (log_on) clock.nowNs() else 0;
            f(self.ctx, self.atlas_w, self.atlas_h);
            if (log_on) {
                const dt: u64 = @intCast(@max(0, clock.nowNs() - t));
                self.perf_atlas_create_ns_total +%= dt;
                self.perf_atlas_create_calls +%= 1;
            }
        }
        if (self.flush_aborted) {
            self.atlas_packer = null;
            self.atlas_initialized = false;
        }
    }

    /// Set glyph cache sizes (must be called before start or during stop)
    pub fn setGlyphCacheSize(self: *Core, ascii_size: u32, non_ascii_size: u32) void {
        // Same bounds the TOML parser applies. This is a separate ABI entry
        // point, so a frontend reaching it directly must not be able to ask
        // for a size the config file could not.
        self.glyph_cache_ascii_size = @max(config.glyph_cache_ascii_min, @min(config.glyph_cache_ascii_max, ascii_size));
        self.glyph_cache_non_ascii_size = @max(config.glyph_cache_non_ascii_min, @min(config.glyph_cache_non_ascii_max, non_ascii_size));

        // If already initialized, need to reinitialize
        if (self.glyph_cache_initialized) {
            self.deinitGlyphCache();
            // Will be reinitialized on next flush
        }
    }

    pub fn sendInput(self: *Core, keys: []const u8) void {
        self.log.write("[input] sendInput: \"{s}\"\n", .{keys});
        // Escape '<' as '<lt>' for Neovim input notation
        if (std.mem.indexOfScalar(u8, keys, '<') != null) {
            // sendInput/sendKeyEvent may be called concurrently now (macOS
            // key-repeat synthesis calls this from a display-link thread as
            // well as the normal per-keystroke caller), so key_buf needs a
            // lock even though requestInput()'s own write path is safe.
            self.key_buf_mu.lockUncancelable(clock.io());
            defer self.key_buf_mu.unlock(clock.io());
            self.key_buf.ensureTotalCapacity(self.alloc, keys.len * 4) catch return;
            var out = KeyOut{ .buf = self.key_buf.allocatedSlice() };
            if (!out.escapedText(keys)) return;
            self.requestInput(out.buf[0..out.pos]) catch |e| {
                self.log.write("sendInput err: {any}\n", .{e});
            };
        } else {
            self.requestInput(keys) catch |e| {
                self.log.write("sendInput err: {any}\n", .{e});
            };
        }
    }

    /// Record an input trace sample without blocking. Drops the sample (this seq's
    /// [perf_input] trace line simply won't appear) if grid_mu could not be
    /// acquired, rather than blocking the input-send path -- this trace
    /// exists only to measure input latency and must not itself add to it.
    /// Returns true if the sample was recorded.
    pub fn tryNoteInputTrace(self: *Core, seq: u64, sent_ns: i64) bool {
        const acquired = self.grid_mu.tryLock();
        self.perf_lock_input_trace.record(acquired);
        if (!acquired) return false;
        defer self.grid_mu.unlock(clock.io());
        self.noteInputTraceLocked(seq, sent_ns);
        return true;
    }

    fn noteInputTraceLocked(self: *Core, seq: u64, sent_ns: i64) void {
        self.grid.noteInputTrace(seq, sent_ns);
        if (self.log.cb != null) {
            self.log.write("[perf_input] seq={d} stage=input_send sent_ns={d}\n", .{ seq, sent_ns });
        }
    }

    /// Send raw data to child process stdin (for SSH password input).
    /// Signals ssh_auth_done after writing.
    pub fn sendStdinData(self: *Core, data: []const u8) void {
        if (self.stop_flag.load(.seq_cst)) return;
        self.stdin_close_mu.lockUncancelable(clock.io());
        defer self.stdin_close_mu.unlock(clock.io());
        if (self.stop_flag.load(.seq_cst)) return;
        if (self.stdin_file) |f| {
            f.writeAll(data) catch |e| {
                self.log.write("sendStdinData write err: {any}\n", .{e});
                return;
            };
            self.log.write("sendStdinData: wrote {d} bytes\n", .{data.len});
            // Signal that auth data was sent
            self.ssh_auth_done.store(true, .seq_cst);
        } else {
            self.log.write("sendStdinData: stdin_file is null\n", .{});
        }
    }

    /// Send mouse scroll event to Neovim (nvim_input_mouse).
    /// direction: "up" or "down"
    /// modifier: "" or combination of "S" (shift), "C" (ctrl), "A" (alt)
    /// For MESSAGE_GRID_ID (Zonvie's own grid), scroll is handled locally instead of sending to Neovim.
    pub fn sendMouseScroll(self: *Core, grid_id: i64, row: i32, col: i32, direction: []const u8, modifier: []const u8) void {
        // Handle scroll for Zonvie's own message grid locally
        if (grid_id == grid_mod.MESSAGE_GRID_ID) {
            self.handleMsgGridScroll(direction);
            return;
        }
        if (grid_id == grid_mod.MSG_HISTORY_GRID_ID) {
            flush.handleMsgHistoryScroll(self, direction);
            return;
        }
        if (!pointer_target.wheelReachesNeovim(grid_id)) return;
        // Resolve grid_id -1 to cursor_grid so Neovim receives a valid grid ID
        const effective_id = if (grid_id == -1) self.grid.cursor_grid else grid_id;
        self.requestMouseScroll(effective_id, row, col, direction, modifier) catch |e| {
            self.log.write("sendMouseScroll err: {any}\n", .{e});
        };
    }

    /// Send mouse input event to Neovim (nvim_input_mouse).
    /// button: "left", "right", "middle", "x1", "x2"
    /// action: "press", "drag", "release"
    /// modifier: "" or combination of "S" (shift), "C" (ctrl), "A" (alt)
    pub fn sendMouseInput(
        self: *Core,
        button: []const u8,
        action: []const u8,
        modifier: []const u8,
        grid_id: i64,
        row: i32,
        col: i32,
    ) void {
        if (!pointer_target.buttonReachesNeovim(grid_id)) return;
        self.mouse_move_filter.forget();
        self.requestMouseInput(button, action, modifier, grid_id, row, col) catch |e| {
            self.log.write("sendMouseInput err: {any}\n", .{e});
        };
    }

    /// Whether sendMouseMove would consider a motion now, for a caller that
    /// has to work out the cell first. Off, it forgets the last cell, as
    /// sendMouseMove does for the motion the caller then skips.
    pub fn wantsMouseMove(self: *Core) bool {
        if (self.grid.mouse_move_event.load(.acquire)) return true;
        self.mouse_move_filter.forget();
        return false;
    }

    /// Pointer motion with no button held, at cell (row, col) of `grid_id`
    /// (resolved as for a press). Sends nvim_input_mouse("move", ...) when
    /// 'mousemoveevent' is on and the cell differs from the last one sent,
    /// as the TUI reports motion per cell. Lock-free: the option is an
    /// atomic the redraw thread stores, the filter a single atomic word.
    pub fn sendMouseMove(self: *Core, modifier: []const u8, grid_id: i64, row: i32, col: i32) void {
        const enabled = self.grid.mouse_move_event.load(.acquire);
        if (!self.mouse_move_filter.admit(enabled, grid_id, row, col)) return;
        if (!pointer_target.buttonReachesNeovim(grid_id)) return;
        self.requestMouseMove(modifier, grid_id, row, col) catch |e| {
            self.log.write("sendMouseMove err: {any}\n", .{e});
        };
    }

    /// Scroll view to specified line number (1-based).
    /// If use_bottom is true, positions the line at the bottom of the screen (zb).
    /// Otherwise, positions at the top (zt).
    /// `grid_id` names the window to scroll — the surface whose scrollbar was
    /// dragged, not whichever one holds the cursor.
    pub fn scrollToLine(self: *Core, grid_id: i64, line: i64, use_bottom: bool) void {
        self.requestScrollToLine(grid_id, line, use_bottom) catch |e| {
            self.log.write("scrollToLine err: {any}\n", .{e});
        };
    }

    /// Scroll a window by one page using Neovim's native <C-f>/<C-b>.
    /// grid_id: target grid (-1 for cursor grid / current window).
    /// forward: true = page down, false = page up.
    pub fn pageScroll(self: *Core, grid_id: i64, forward: bool) void {
        self.requestPageScroll(grid_id, forward) catch |e| {
            self.log.write("pageScroll err: {any}\n", .{e});
        };
    }

    /// Scroll `grid_id`'s window sideways so display column `leftcol`
    /// (0-based) is its first text column. Fire-and-forget.
    pub fn scrollToLeftcol(self: *Core, grid_id: i64, leftcol: i64) void {
        self.requestScrollToLeftcol(grid_id, leftcol) catch |e| {
            self.log.write("scrollToLeftcol err: {any}\n", .{e});
        };
    }

    /// Non-blocking read of a grid's sideways view. Null when grid_mu is
    /// held; 0 when the grid has none (no window, or not reported yet).
    pub fn tryGetHorizontalViewInfo(self: *Core, grid_id: i64, out: *c_api.HorizontalViewInfo) ?i32 {
        if (!self.grid_mu.tryLock()) return null;
        defer self.grid_mu.unlock(clock.io());
        return self.getHorizontalViewInfoLocked(grid_id, out);
    }

    /// tryGetHorizontalViewInfo with grid_mu already held.
    pub fn getHorizontalViewInfoLocked(self: *Core, grid_id: i64, out: *c_api.HorizontalViewInfo) i32 {
        const v = self.grid.getHorizontalView(grid_id) orelse return 0;
        out.* = .{
            .grid_id = grid_id,
            .leftcol = v.leftcol,
            .text_cols = v.text_cols,
            .content_cols = v.content_cols,
            .textoff_cols = v.textoff_cols,
        };
        return 1;
    }

    /// The grid a surface's scrollbar should show: the cursor's grid when this
    /// surface composites it, and the surface's own root otherwise (for the
    /// main window, the last of its window grids the cursor was in).
    ///
    /// Both frontends asked for grid -1 — the cursor's grid, wherever it is —
    /// on the MAIN window, so moving the cursor into an external window made
    /// the main window's knob follow content it does not draw. Both asked an
    /// external window for its own root, so a float that window hosts scrolled
    /// without moving the knob beside it. One surface, one rule.
    ///
    /// Null when grid_mu is held; the caller keeps the knob where it is, which
    /// is what it already does for a busy viewport read.
    pub fn tryScrollbarGridForSurface(self: *Core, surface_id: i64) ?i64 {
        if (!self.grid_mu.tryLock()) return null;
        defer self.grid_mu.unlock(clock.io());
        return self.scrollbarGridForSurfaceLocked(surface_id);
    }

    /// tryScrollbarGridForSurface with grid_mu already held.
    pub fn scrollbarGridForSurfaceLocked(self: *Core, surface_id: i64) i64 {
        const cursor_grid = self.grid.cursor_grid;
        if (self.grid.surfaceForGrid(cursor_grid)) |owner| {
            // Only a window's grid (one Neovim sent a viewport for): the cursor
            // also visits the message grid for a ':' command, and naming that
            // grid left the main bar with no knob while the command line was
            // open. The main surface then keeps the window it last showed.
            if (owner == surface_id and
                (surface_id != 1 or self.grid.getViewport(cursor_grid) != null))
            {
                if (surface_id == 1) self.main_scrollbar_grid = cursor_grid;
                return cursor_grid;
            }
        }
        // The main window's root, grid 1, has no viewport under multigrid, so
        // with the cursor in another window its bar kept no knob at all: it
        // stays on the grid the cursor last left there while that is still
        // shown. An external root is its own window's grid and has one.
        if (surface_id == 1 and self.main_scrollbar_grid != 1 and
            self.grid.surfaceForGrid(self.main_scrollbar_grid) == 1)
        {
            return self.main_scrollbar_grid;
        }
        return surface_id;
    }

    /// Get list of visible grids for hit-testing.
    /// Returns number of grids written (up to out.len).
    pub fn getVisibleGrids(self: *Core, out: []c_api.GridInfo) usize {
        self.grid_mu.lockUncancelable(clock.io());
        defer self.grid_mu.unlock(clock.io());
        return self.getVisibleGridsSnapshotLocked(out, false).written;
    }

    pub const VisibleGridsSnapshot = struct {
        written: usize,
        total: usize,
    };

    /// Non-blocking complete snapshot. `total` counts every visible grid from
    /// the same locked state even when `out` is too small; `written` is the
    /// initialized prefix of out.
    pub fn tryGetVisibleGridsComplete(self: *Core, out: []c_api.GridInfo) ?VisibleGridsSnapshot {
        if (!self.grid_mu.tryLock()) return null;
        defer self.grid_mu.unlock(clock.io());
        return self.getVisibleGridsSnapshotLocked(out, true);
    }

    /// Internal: snapshot visible grids assuming grid_mu is already held.
    /// `count_all` preserves the legacy APIs' stop-at-capacity hot path while
    /// the complete API scans the same locked state to detect truncation.
    fn getVisibleGridsSnapshotLocked(self: *Core, out: []c_api.GridInfo, count_all: bool) VisibleGridsSnapshot {
        var written: usize = 0;
        var total: usize = 0;

        // Always include global grid first
        if (written < out.len) {
            out[written] = self.gridInfoLocked(1, self.grid.rows, self.grid.cols, null, false);
            written += 1;
        }
        total += 1;
        if (!count_all and written == out.len) return .{ .written = written, .total = total };

        // Add sub-grids (floating windows)
        var it = self.grid.win_pos.iterator();
        while (it.next()) |entry| {
            const gid = entry.key_ptr.*;
            if (gid == 1) continue; // skip global grid (already added)

            const sg = self.grid.sub_grids.get(gid) orelse continue;
            if (written < out.len) {
                out[written] = self.gridInfoLocked(gid, sg.rows, sg.cols, entry.value_ptr.*, false);
                written += 1;
            }
            total += 1;
            if (!count_all and written == out.len) return .{ .written = written, .total = total };
        }

        // Add external grids (separate top-level windows)
        var ext_it = self.grid.external_grids.keyIterator();
        while (ext_it.next()) |key_ptr| {
            const gid = key_ptr.*;
            const sg = self.grid.sub_grids.get(gid) orelse continue;
            if (written < out.len) {
                out[written] = self.gridInfoLocked(gid, sg.rows, sg.cols, null, true);
                written += 1;
            }
            total += 1;
            if (!count_all and written == out.len) return .{ .written = written, .total = total };
        }

        return .{ .written = written, .total = total };
    }

    /// The GridInfo getVisibleGridsSnapshotLocked reports for `gid`, or null
    /// when it reports none (the same order: placed grids before external
    /// roots).
    fn visibleGridInfoLocked(self: *Core, gid: i64) ?c_api.GridInfo {
        if (gid == 1) return self.gridInfoLocked(1, self.grid.rows, self.grid.cols, null, false);
        const sg = self.grid.sub_grids.get(gid) orelse return null;
        if (self.grid.win_pos.get(gid)) |pos| return self.gridInfoLocked(gid, sg.rows, sg.cols, pos, false);
        if (self.grid.external_grids.contains(gid)) return self.gridInfoLocked(gid, sg.rows, sg.cols, null, true);
        return null;
    }

    /// Where message boxes go, answered once per flush from the state the
    /// flush holds. Both frontends placed them from a try-lock snapshot taken
    /// whenever they got round to it, and a flush holding grid_mu at that
    /// moment served a stale one: a float the cursor had just entered was
    /// missing, and the box landed on the main window. Caller holds grid_mu.
    pub fn publishMsgAnchorLocked(self: *Core) void {
        // The cursor sits in a synthetic ext UI grid (the cmdline; negative
        // ids) only while that UI is up. Messages keep hanging from the
        // window the user is working in, not from the one-row cmdline grid.
        if (self.grid.cursor_grid < 0) {
            self.msg_anchor_mu.lockUncancelable(clock.io());
            const have = self.msg_anchor != null;
            self.msg_anchor_mu.unlock(clock.io());
            if (have) return;
        }
        const surfaceOf = struct {
            fn f(info: ?c_api.GridInfo) i64 {
                const i = info orelse return 1;
                return if (i.placed_by_surface > 0) i.placed_by_surface else 1;
            }
        }.f;
        const cursor_info = self.visibleGridInfoLocked(self.grid.cursor_grid);
        // Walk out of floats (a telescope prompt anchors to its window); a
        // broken or cyclic chain falls back to grid 1.
        var anchor = cursor_info;
        var hops: u32 = 0;
        while (anchor) |a| : (hops += 1) {
            if (a.zindex <= 0) break;
            if (hops >= 8) {
                anchor = null;
                break;
            }
            anchor = self.visibleGridInfoLocked(a.anchor_grid);
        }
        const a = anchor orelse self.visibleGridInfoLocked(1).?;
        const next: c_api.MsgAnchor = .{
            .cursor_surface = surfaceOf(cursor_info),
            .anchor_surface = surfaceOf(a),
            .anchor_grid = a.grid_id,
            .start_row = a.start_row,
            .start_col = a.start_col,
            .rows = a.rows,
            .cols = a.cols,
        };
        self.msg_anchor_mu.lockUncancelable(clock.io());
        self.msg_anchor = next;
        self.msg_anchor_mu.unlock(clock.io());
    }

    pub fn msgAnchor(self: *Core) ?c_api.MsgAnchor {
        self.msg_anchor_mu.lockUncancelable(clock.io());
        defer self.msg_anchor_mu.unlock(clock.io());
        return self.msg_anchor;
    }

    /// One GridInfo. A surface root (grid 1, or an external grid with
    /// `is_external`) always accepts the mouse, is placed by itself and sits
    /// at its origin behind its layers; a grid with a `pos` reports its
    /// win_pos placement instead.
    fn gridInfoLocked(self: *Core, gid: i64, rows: u32, cols: u32, pos: ?grid_mod.GridPos, is_external: bool) c_api.GridInfo {
        const margins = self.grid.getViewportMargins(gid);
        var info: c_api.GridInfo = .{
            .grid_id = gid,
            .zindex = 0,
            .start_row = 0,
            .start_col = 0,
            .rows = grid_mod.saturatingI32FromU32(rows),
            .cols = grid_mod.saturatingI32FromU32(cols),
            .margin_top = grid_mod.saturatingI32FromU32(margins.top),
            .margin_bottom = grid_mod.saturatingI32FromU32(margins.bottom),
            .margin_left = grid_mod.saturatingI32FromU32(margins.left),
            .margin_right = grid_mod.saturatingI32FromU32(margins.right),
            .line_count = if (self.grid.getViewport(gid)) |vp| vp.line_count else 0,
            .anchor_grid = 1,
            .follows_scroll = 0,
            .is_external = @intFromBool(is_external),
            .mouse_enabled = 1,
            .placed_by_surface = gid,
            .layer_z = 0,
            .grid_rows = grid_mod.saturatingI32FromU32(rows),
        };
        // The footprint in global cells: what hit tests and message anchors
        // compare against surface cells. grid_rows keeps the grid's own rows.
        if (self.grid.grid_fonts.get(gid)) |gf| {
            info.rows = grid_mod.saturatingI32FromU32(gf.frame_rows);
            info.cols = grid_mod.saturatingI32FromU32(gf.frame_cols);
        }
        const p = pos orelse return info;
        // In the space of the surface that places it, as the header promises:
        // a float an external window hosts is stored in global units.
        const placed = self.grid.surfacePlacement(p);
        info.zindex = if (self.grid.win_layer.get(gid)) |layer| layer.zindex else 0;
        info.start_row = if (placed) |sp| std.math.lossyCast(i32, sp.row) else grid_mod.saturatingI32FromU32(p.row);
        // The global column holding the layer's drawn left edge, so the hit
        // box [start_col, start_col + cols) is the box the layout draws: an
        // east-anchored float in a view mode ends on its placed right edge.
        info.start_col = if (placed) |sp| blk: {
            const gw: i64 = @max(1, self.cell_w_px);
            const gh: i64 = @max(1, self.cell_h_px);
            // In cells: the hit box is Neovim's, not the split layout's pixels.
            const origin = flush.placedGridOriginPx(&self.grid, gid, p, sp, cols, gw, gh, null);
            // In pixels: where the layout draws the layer (collectSurfaceLayers'
            // rule), which under split islands is off that lattice.
            const split: ?*const split_islands.Layout = if (sp.surface == 1) (if (self.split_layout) |*l| l else null) else null;
            const drawn = if (split) |l| flush.placedGridOriginPx(&self.grid, gid, p, sp, cols, gw, gh, l) else origin;
            info.x_px = std.math.lossyCast(i32, drawn[0]);
            info.y_px = std.math.lossyCast(i32, drawn[1]);
            break :blk std.math.lossyCast(i32, @divFloor(origin[0], gw));
        } else grid_mod.saturatingI32FromU32(p.col);
        info.anchor_grid = p.anchor_grid;
        info.follows_scroll = @intFromBool(p.follows_scroll);
        info.mouse_enabled = @intFromBool(p.mouse_enabled);
        // The same answer flush.collectSurfaceLayerEntries uses to decide
        // whose layer list this grid belongs in; 0 when no surface draws it
        // (broken or cyclic anchor chain, or a surface with no buffer yet).
        info.placed_by_surface = flush.placedSurfaceForGrid(&self.grid, gid) orelse 0;
        info.layer_z = flush.publishedLayerZ(self, info.placed_by_surface, gid);
        return info;
    }

    pub const CursorPosition = struct {
        grid_id: i64,
        row: i32,
        col: i32,
    };

    pub fn getCursorPosition(self: *Core) CursorPosition {
        // Lock grid_mu to prevent concurrent modification from RPC thread.
        self.grid_mu.lockUncancelable(clock.io());
        defer self.grid_mu.unlock(clock.io());
        return self.getCursorPositionLocked();
    }

    /// Non-blocking version of getCursorPosition.
    /// Returns null if grid_mu could not be acquired (another thread holds it).
    pub fn tryGetCursorPosition(self: *Core) ?CursorPosition {
        const acquired = self.grid_mu.tryLock();
        self.perf_lock_cursor_pos.record(acquired);
        if (!acquired) return null;
        defer self.grid_mu.unlock(clock.io());
        return self.getCursorPositionLocked();
    }

    /// Internal: get cursor position assuming grid_mu is already held.
    fn getCursorPositionLocked(self: *Core) CursorPosition {
        return .{
            .grid_id = self.grid.cursor_grid,
            .row = grid_mod.saturatingI32FromU32(self.grid.cursor_row),
            .col = grid_mod.saturatingI32FromU32(self.grid.cursor_col),
        };
    }

    /// Internal: copy the current mode name into a caller-provided buffer
    /// (truncated + null-terminated to fit) and read cursor visibility,
    /// assuming grid_mu is already held.
    fn getModeStateLocked(self: *Core, out_mode_buf: [*]u8, buf_len: usize, out_cursor_visible: *bool) void {
        const name = &self.grid.current_mode_name;
        const raw_len = std.mem.indexOfScalar(u8, name, 0) orelse name.len;
        const n = @min(buf_len -| 1, raw_len);
        @memcpy(out_mode_buf[0..n], name[0..n]);
        out_mode_buf[n] = 0;
        out_cursor_visible.* = self.grid.cursor_visible;
    }

    /// Non-blocking combined read of current mode name + cursor visibility.
    /// Returns false if grid_mu could not be acquired (another thread holds
    /// it) -- caller should keep its last-known cached values in that case.
    pub fn tryGetModeState(self: *Core, out_mode_buf: [*]u8, buf_len: usize, out_cursor_visible: *bool) bool {
        const acquired = self.grid_mu.tryLock();
        self.perf_lock_mode_state.record(acquired);
        if (!acquired) return false;
        defer self.grid_mu.unlock(clock.io());
        self.getModeStateLocked(out_mode_buf, buf_len, out_cursor_visible);
        return true;
    }

    /// Get viewport info for a specific grid (for scrollbar rendering).
    /// Returns 1 if found, 0 if not found.
    pub fn getViewportInfo(self: *Core, grid_id: i64, out: *c_api.ViewportInfo) i32 {
        self.grid_mu.lockUncancelable(clock.io());
        defer self.grid_mu.unlock(clock.io());
        return self.getViewportInfoLocked(grid_id, out);
    }

    /// Non-blocking version of getViewportInfo.
    /// Returns null if grid_mu could not be acquired (another thread holds it).
    pub fn tryGetViewportInfo(self: *Core, grid_id: i64, out: *c_api.ViewportInfo) ?i32 {
        const acquired = self.grid_mu.tryLock();
        self.perf_lock_viewport.record(acquired);
        if (!acquired) return null;
        defer self.grid_mu.unlock(clock.io());
        return self.getViewportInfoLocked(grid_id, out);
    }

    /// Get viewport info assuming grid_mu is already held.
    pub fn getViewportInfoLocked(self: *Core, grid_id: i64, out: *c_api.ViewportInfo) i32 {
        const vp = self.grid.getViewport(grid_id) orelse {
            // self.log.write("[getViewportInfo] grid_id={d} not found\n", .{grid_id});
            return 0;
        };

        out.* = .{
            .grid_id = grid_id,
            .topline = vp.topline,
            .botline = vp.botline,
            .line_count = vp.line_count,
            .curline = vp.curline,
            .curcol = vp.curcol,
            .scroll_delta = vp.scroll_delta,
        };
        // self.log.write("[getViewportInfo] grid_id={d} topline={d} line_count={d}\n", .{ grid_id, vp.topline, vp.line_count });
        return 1;
    }

    pub const HlColors = struct {
        fg: u32,
        bg: u32,
        found: bool,
    };

    /// Get highlight colors by group name (e.g., "Search", "Normal").
    pub fn getHlByName(self: *Core, name: []const u8) HlColors {
        self.grid_mu.lockUncancelable(clock.io());
        defer self.grid_mu.unlock(clock.io());
        return self.getHlByNameLocked(name);
    }

    /// Internal: look up a highlight group by name assuming grid_mu is
    /// already held. Lets a caller batch several lookups under one lock
    /// acquisition instead of one lockUncancelable per name.
    pub fn getHlByNameLocked(self: *Core, name: []const u8) HlColors {
        // Look up hl_id from group name
        const hl_id = self.hl.groups.get(name) orelse {
            // Not found - return default colors
            return .{
                .fg = self.hl.default_fg,
                .bg = self.hl.default_bg,
                .found = false,
            };
        };

        // Get colors for this hl_id
        const attr = self.hl.get(hl_id);
        return .{
            .fg = attr.fg,
            .bg = attr.bg,
            .found = true,
        };
    }

    pub fn resize(self: *Core, rows: u32, cols: u32) bool {
        self.pending_resize_mu.lockUncancelable(clock.io());
        defer self.pending_resize_mu.unlock(clock.io());

        // Retain the desired dimensions independently of delivery. An enqueue
        // to the old writer can succeed immediately before reconnect cleanup
        // drops that queue; resetSessionState republishes this latest value.
        self.desired_resize_rows = rows;
        self.desired_resize_cols = cols;
        const sequence = self.nextPendingUiStateSequenceLocked();
        self.pending_resize_rows = rows;
        self.pending_resize_cols = cols;
        self.pending_resize_valid = true;
        self.pending_resize_sequence = sequence;

        // nvim_ui_try_resize is invalid before nvim_ui_attach. Publish the
        // newest layout for the attach thread to drain atomically instead.
        if (!self.ui_attached.load(.acquire)) {
            return false;
        }

        self.flushPendingUiStateLocked();
        return !self.pending_resize_valid or self.pending_resize_sequence != sequence;
    }

    pub fn updateLayoutPx(
        self: *Core,
        drawable_w_px: u32,
        drawable_h_px: u32,
        cell_w_px: u32,
        cell_h_px: u32,
    ) bool {
        // If called from within handleRedraw (via callback) on the SAME thread,
        // grid_mu is already held, so we can call the locked version directly.
        // This ensures cell dimensions are updated BEFORE the flush generates vertices.
        // We compare thread IDs to avoid the UI thread incorrectly skipping the lock
        // when the RPC thread is in handleRedraw (which would cause a data race).
        if (self.onRedrawThread()) {
            _ = self.updateLayoutPxLocked(drawable_w_px, drawable_h_px, cell_w_px, cell_h_px);
            return false;
        }

        // Called from UI thread - acquire grid_mu to protect grid state access.
        self.grid_mu.lockUncancelable(clock.io());
        const changed = self.updateLayoutPxLocked(drawable_w_px, drawable_h_px, cell_w_px, cell_h_px);
        self.grid_mu.unlock(clock.io());
        return changed;
    }

    /// Take grid_mu and publish this thread as its owner, so a callback that
    /// re-enters updateLayoutPx on this thread does not lock again. The id is
    /// stored only after locking and cleared before unlocking: visible outside
    /// the locked section, another thread (zonvie_core_retry_flush on the UI
    /// thread) could read or clobber it mid-callback and self-deadlock on
    /// grid_mu.
    ///
    /// LOCK PATTERN (defer to unlockGridAsRedrawOwner):
    ///   - This is a non-reentrant lock. Callback re-entry from updateLayoutPx
    ///     is guarded by onRedrawThread() to avoid deadlock.
    ///   - Post-processing (pending_grid_resizes, pending_win_ops) is held under
    ///     grid_mu; the lock is not released until all grid mutations complete.
    ///   - Multi-grid parallelism is NOT supported: grid_mu serializes all grid
    ///     updates. Callers must not assume parallel grid dispatch is safe.
    pub fn lockGridAsRedrawOwner(self: *Core) void {
        self.grid_mu.lockUncancelable(clock.io());
        self.redraw_thread_id.store(@intCast(std.Thread.getCurrentId()), .seq_cst);
    }

    /// Whether this thread holds grid_mu as the redraw owner (a callback
    /// re-entering from handleRedraw): lock-taking entry points skip the lock.
    pub fn onRedrawThread(self: *Core) bool {
        const redraw_tid = self.redraw_thread_id.load(.seq_cst);
        return redraw_tid != 0 and redraw_tid == @as(usize, @intCast(std.Thread.getCurrentId()));
    }

    pub fn unlockGridAsRedrawOwner(self: *Core) void {
        self.redraw_thread_id.store(0, .seq_cst);
        self.grid_mu.unlock(clock.io());
    }

    /// The main grid that fits a drawable: whole cells, or with split islands
    /// on and a split layout in hand, the cells its gaps and paddings leave
    /// (split_islands.gridSizeFor). With split islands on and no layout yet
    /// (before the first flush), the cells the editor card's margin and
    /// padding leave, so the first size already clears them. At least 1 x 1.
    /// Pure.
    pub fn mainGridSize(cfg: ?SplitIslandsConfig, layout: ?*const split_islands.Layout, dw: u32, dh: u32, cw: u32, ch: u32) struct { rows: u32, cols: u32 } {
        if (cfg) |c| fit: {
            const m: split_islands.Metrics = .{
                .cell_w_px = @intCast(cw),
                .cell_h_px = @intCast(ch),
                .margin_px = c.margin_px,
                .padding_px = c.padding_px,
                .gap_px = c.gap_px,
            };
            const editor = if (layout == null) split_islands.layout(&.{split_islands.editorCardSplit(1, 1)}, 1, 1, m, .{}) catch break :fit else undefined;
            const s = split_islands.gridSizeFor(layout orelse &editor, @intCast(dw), @intCast(dh), m, .{});
            return .{ .rows = s.rows, .cols = s.cols };
        }
        return .{ .rows = @max(@as(u32, 1), dh / ch), .cols = @max(@as(u32, 1), dw / cw) };
    }

    pub const MainGridWant = struct {
        rows: u32,
        cols: u32,
        /// Set when the size is the fit of the split windows' cards.
        cards_fit: ?SplitFit,
    };

    /// The main grid size to ask Neovim for, and the one rule for "cards or
    /// the editor card" (flush.updateSplitLayout reads it from `cards_fit`).
    /// Pure.
    ///
    /// Two sizes can fit a drawable D: E, the editor card's (mainGridSize
    /// without a layout: D less the margin and padding), and F, the cards'
    /// (E less every boundary's gap and paddings). F is as a rule below E, by
    /// the boundaries' pixels, so a window tree can hold at E and not at F: its
    /// windows keep a minimum size ('winminwidth', 'winwidth', their
    /// statuslines). Neovim then lays the windows off the grid (columns), or
    /// gives its own minimum instead of F (rows). Asking for F is the only
    /// way to learn it: the minimum is Neovim's and follows its options.
    ///
    /// Rule: with a cards layout in hand whose fit (F, D, cell, metrics) is
    /// not `refused`, the size is F and the windows get their cards. In every
    /// other case (no layout, the editor card's, or a refused fit) the size
    /// is E and the surface has the editor card.
    ///
    /// `refused` is the last cards' fit Neovim did not hold
    /// (Core.split_fit_refused). It is written at two places only: by the
    /// first flush with grid 1 at an asked fit when the windows cannot be
    /// laid out there, and by a grid 1 size that answers no request while an
    /// asked fit awaits its answer.
    ///
    /// Convergence, for a fixed drawable, cell size, metrics and window tree.
    /// Assumed of Neovim: every request is answered by one grid 1 size with
    /// the windows laid out before its flush; and a tree's layouts, wherever
    /// split_islands.layout takes them, have the same boundaries (their kinds
    /// come from the tree, 'laststatus', the tabline and the cmdline, not
    /// from the size), hence one fit F.
    ///   - A request goes out only when the wanted size W differs from the
    ///     last one asked (updateLayoutPxLocked), and W is E or F.
    ///   - W turns from E to F only while F is not refused. W turns from F
    ///     to E only when F's answer was refused: at F the layout is either
    ///     taken, and then its own fit is F again (the fit is F's fixed
    ///     point: nothing more is asked), or not taken, and then F is
    ///     refused; and an answer of another size refuses F as well.
    ///   - Once refused, F stays refused: the only writes are of asked fits,
    ///     and F is the only fit this tree asks. From then W is E for every
    ///     layout, valid or not.
    /// So the requests are a prefix of E, F, E: at most three (E only when
    /// the start is not at E), and then none. The choice of card is a
    /// function of the layout and `refused`, which no longer change: stable.
    /// A new drawable, cell size, metrics or boundaries give another fit,
    /// which is asked once in turn; a refused fit is not asked again until
    /// one of them changes. A drawable below Neovim's minimum even at E has
    /// no fit: Neovim keeps its minimum, the last size asked stays the wanted
    /// one, and the grid is cut off as it is without split islands.
    pub fn wantedMainGrid(cfg: ?SplitIslandsConfig, layout: ?*const split_islands.Layout, refused: ?SplitFit, dw: u32, dh: u32, cw: u32, ch: u32) MainGridWant {
        const size = mainGridSize(cfg, layout, dw, dh, cw, ch);
        const l = layout orelse return .{ .rows = size.rows, .cols = size.cols, .cards_fit = null };
        if (cfg == null or l.isEditorCard()) return .{ .rows = size.rows, .cols = size.cols, .cards_fit = null };
        const fit: SplitFit = .{ .rows = size.rows, .cols = size.cols, .drawable_w_px = dw, .drawable_h_px = dh, .cell_w_px = cw, .cell_h_px = ch, .cfg = cfg.? };
        if (refused) |r| if (std.meta.eql(r, fit)) {
            const editor = mainGridSize(cfg, null, dw, dh, cw, ch);
            return .{ .rows = editor.rows, .cols = editor.cols, .cards_fit = null };
        };
        return .{ .rows = size.rows, .cols = size.cols, .cards_fit = fit };
    }

    /// wantedMainGrid for the layout, drawable and cell size in hand. Call
    /// with a drawable and a cell size set (updateLayoutPxLocked). grid_mu.
    pub fn wantedMainGridLocked(self: *const Core) MainGridWant {
        return wantedMainGrid(self.split_islands_cfg, if (self.split_layout) |*l| l else null, self.split_fit_refused, self.drawable_w_px, self.drawable_h_px, self.cell_w_px, self.cell_h_px);
    }

    /// A main grid size went out to Neovim (nvim_ui_try_resize accepted).
    /// An asked cards' fit stays on record under a later size that is not
    /// one: its answer is still to come and to be judged. grid_mu.
    pub fn noteMainGridAskedLocked(self: *Core, want: MainGridWant) void {
        self.last_layout_rows = want.rows;
        self.last_layout_cols = want.cols;
        self.requested_main_sizes.record(want.rows, want.cols);
        if (want.cards_fit) |fit| self.split_fit_asked = fit;
    }

    /// Grid 1 came at `rows` x `cols` in a redraw batch. True when the size
    /// answers a request of this UI, false when it is Neovim's own resize
    /// (`:set lines` / `columns`), which the frontend follows with its
    /// window. grid_mu.
    pub fn mainGridAnswerLocked(self: *Core, rows: u32, cols: u32) bool {
        if (self.requested_main_sizes.consumeAnswer(rows, cols)) {
            // Answers come in request order: one to a later request retires
            // a cards' fit Neovim never answered. The fit's own answer is
            // left to its flush (flush.updateSplitLayout).
            if (self.split_fit_asked) |a| {
                if ((a.rows != rows or a.cols != cols) and !self.requested_main_sizes.holds(a.rows, a.cols)) self.split_fit_asked = null;
            }
            return true;
        }
        return self.refuseSplitFitLocked(rows, cols);
    }

    /// Grid 1 came at `rows` x `cols`, a size that answers no request. While
    /// a cards' fit awaits its answer this is the answer: Neovim does not
    /// hold the windows at the fit and gave its own minimum. The fit is
    /// refused, and the editor card's size is asked instead (wantedMainGrid).
    /// True when it was; the size is then no resize of Neovim's own.
    /// A `:set lines` or `columns` racing the request reads the same and
    /// costs the cards until the drawable or the layout changes.
    /// grid_mu.
    fn refuseSplitFitLocked(self: *Core, rows: u32, cols: u32) bool {
        const asked = self.split_fit_asked orelse return false;
        if (!self.requested_main_sizes.holds(asked.rows, asked.cols)) return false;
        self.split_fit_refused = asked;
        self.split_fit_asked = null;
        self.log.write("[split_islands] fit rows={d} cols={d} answered with rows={d} cols={d}: refused\n", .{ asked.rows, asked.cols, rows, cols });
        if (self.drawable_w_px != 0 and self.cell_w_px != 0) {
            _ = self.updateLayoutPxLocked(self.drawable_w_px, self.drawable_h_px, self.cell_w_px, self.cell_h_px);
        }
        return true;
    }

    // Internal implementation: assumes grid_mu is already held or we're in a safe context.
    // Exposed via zonvie_core_update_layout_px_locked C ABI for frontends that
    // hold grid_mu themselves (see zonvie_core_lock_grid).
    pub fn updateLayoutPxLocked(
        self: *Core,
        drawable_w_px: u32,
        drawable_h_px: u32,
        cell_w_px: u32,
        cell_h_px: u32,
    ) bool {
        // All inputs are already integer pixels (UI measured & rounded).
        // Keep core logic deterministic across macOS/Windows.
        const cw = if (cell_w_px == 0) 1 else cell_w_px;
        const ch = if (cell_h_px == 0) 1 else cell_h_px;
        const dw = if (drawable_w_px == 0) 1 else drawable_w_px;
        const dh = if (drawable_h_px == 0) 1 else drawable_h_px;

        const drawable_dims_changed = (dw != self.drawable_w_px or dh != self.drawable_h_px);
        const cell_dims_changed = (cw != self.cell_w_px or ch != self.cell_h_px);

        const size = wantedMainGrid(self.split_islands_cfg, if (self.split_layout) |*l| l else null, self.split_fit_refused, dw, dh, cw, ch);
        const cols = size.cols;
        const rows = size.rows;
        const grid_dims_changed = (rows != self.last_layout_rows or cols != self.last_layout_cols);
        const vertex_geometry_changed = drawable_dims_changed or cell_dims_changed or grid_dims_changed;
        // What a regeneration actually owes. Vertex positions are grid-local
        // pixels — neither `drawable_w_px` nor `drawable_h_px` is read anywhere
        // in vertex generation — so a drawable-only resize bakes nothing new
        // and the frontend re-renders on its own changed drawable regardless.
        // The sub-grid branch below has always used this narrower test; main
        // used the wide one and paid a full regeneration plus a cursor_rev bump
        // for every pixel of a live drag-resize.
        const vertex_content_changed = cell_dims_changed or grid_dims_changed;

        // A fitted glyph was sized for the cell width it was rasterized
        // under. The frontend changes its rasterizer scale and reports the
        // new cell width as two separate steps, so glyphs fitted in between
        // carry the old width.
        if (cw != self.cell_w_px) self.resetFittedGlyphCaches();

        self.drawable_w_px = dw;
        self.drawable_h_px = dh;
        self.cell_w_px = cw;
        self.cell_h_px = ch;

        // Keep global grid (id=1) cell metrics for future per-grid font metrics.
        self.grid.setGridMetricsPx(1, cw, ch) catch {};
        if (cell_dims_changed) self.noteGlobalCellChangeLocked();

        if (vertex_content_changed) {
            self.grid.markAllDirty();
            // Cursor geometry is submitted independently of row vertices.
            self.grid.cursor_rev +%= 1;
            // External-grid NDC uses each external drawable/viewport, not the
            // main drawable dimensions. Regenerate them only when shared cell
            // metrics change; a one-pixel main live-resize must stay O(main).
            if (cell_dims_changed) {
                var sg_it = self.grid.sub_grids.valueIterator();
                while (sg_it.next()) |sg| {
                    sg.markAllDirty();
                }
            }
        }

        if (!grid_dims_changed) return vertex_geometry_changed;

        // Only suppress a future resize after the RPC was accepted. A failed
        // send remains pending and the same dimensions must be retried.
        if (self.resize(rows, cols)) self.noteMainGridAskedLocked(size);
        return vertex_geometry_changed;
    }

    /// Set screen width in cells (for cmdline max width).
    /// Uses the same thread-ID check as updateLayoutPx to avoid deadlock
    /// when called from within redraw callbacks (where grid_mu is already held).
    pub fn setScreenCols(self: *Core, cols: u32) void {
        self.storeGridCols(&self.grid.screen_cols, cols);
    }

    fn storeGridCols(self: *Core, field: *u32, cols: u32) void {
        if (self.onRedrawThread()) {
            field.* = cols;
            return;
        }
        self.grid_mu.lockUncancelable(clock.io());
        defer self.grid_mu.unlock(clock.io());
        field.* = cols;
    }

    /// 0 withdraws the frontend's value; the main grid's cols stand in.
    pub fn setScreenColsLocked(self: *Core, cols: u32) void {
        self.grid.screen_cols = cols;
    }

    /// Set the cmdline's default width in cells. Same re-entrancy rules as
    /// setScreenCols: the redraw thread already owns grid_mu.
    pub fn setCmdlineDefaultCols(self: *Core, cols: u32) void {
        self.storeGridCols(&self.grid.cmdline_default_cols, cols);
    }

    // ---- Key event encoding (OS trap -> Zig common encode) ----
    fn emitInputString(self: *Core, s: []const u8) void {
        if (s.len == 0) return;
        self.log.write("[input] nvim_input: \"{s}\"\n", .{s});
        self.requestInput(s) catch |e| self.log.write("emitInputString err: {any}\n", .{e});
    }

    /// The first scalar of `s`, U+FFFD for a bad lead byte (std's iterator
    /// traps on one); null only for an empty string.
    fn firstCodepointUtf8(s: []const u8) ?u32 {
        var it: flush.ScalarCursor = .{ .bytes = s };
        return it.nextCodepoint() orelse return null;
    }

    /// Bounded writer over a caller buffer; every append reports overflow.
    const KeyOut = struct {
        buf: []u8,
        pos: usize = 0,

        fn byte(self: *KeyOut, b: u8) bool {
            if (self.pos >= self.buf.len) return false;
            self.buf[self.pos] = b;
            self.pos += 1;
            return true;
        }

        fn slice(self: *KeyOut, s: []const u8) bool {
            if (self.pos + s.len > self.buf.len) return false;
            @memcpy(self.buf[self.pos..][0..s.len], s);
            self.pos += s.len;
            return true;
        }

        /// The "C-M-S-D-" prefix of the mods bitmask.
        fn mods(self: *KeyOut, m: u32) bool {
            const order = [_]struct { bit: u32, letter: u8 }{
                .{ .bit = c_api.MOD_CTRL, .letter = 'C' },
                .{ .bit = c_api.MOD_ALT, .letter = 'M' },
                .{ .bit = c_api.MOD_SHIFT, .letter = 'S' },
                .{ .bit = c_api.MOD_SUPER, .letter = 'D' },
            };
            for (order) |o| {
                if (m & o.bit == 0) continue;
                if (!self.byte(o.letter) or !self.byte('-')) return false;
            }
            return true;
        }

        /// Text for nvim_input, where '<' starts key notation: it goes as <lt>.
        /// '\' and '|' need no escaping for nvim_input.
        fn escapedText(self: *KeyOut, s: []const u8) bool {
            for (s) |c| {
                const ok = if (c == '<') self.slice("<lt>") else self.byte(c);
                if (!ok) return false;
            }
            return true;
        }
    };

    /// The Neovim name of a special key, for either platform's keycode.
    pub fn specialKeyName(keycode: u32) ?[]const u8 {
        return if (isWinVkKeycode(keycode)) winSpecialName(winVk(keycode)) else macSpecialName(keycode);
    }

    pub fn isWinVkKeycode(keycode: u32) bool {
        return (keycode & 0x10000) != 0;
    }
    pub fn winVk(keycode: u32) u32 {
        return keycode & 0xFFFF;
    }

    pub fn winSpecialName(vk: u32) ?[]const u8 {
        // Win32 Virtual-Key mapping -> Neovim special key names.
        return switch (vk) {
            0x25 => "Left", // VK_LEFT
            0x26 => "Up", // VK_UP
            0x27 => "Right", // VK_RIGHT
            0x28 => "Down", // VK_DOWN
            0x24 => "Home", // VK_HOME
            0x23 => "End", // VK_END
            0x21 => "PageUp", // VK_PRIOR
            0x22 => "PageDown", // VK_NEXT
            0x08 => "BS", // VK_BACK
            0x2E => "Del", // VK_DELETE
            0x0D => "CR", // VK_RETURN
            0x09 => "Tab", // VK_TAB
            0x1B => "Esc", // VK_ESCAPE
            0x2D => "Insert", // VK_INSERT
            // VK_F1..VK_F12, verified against the mingw winuser.h this target
            // compiles with. Both frontends already classify these as special
            // and route them here; without a name the Windows path reached
            // `chars.len == 0` and sent nothing at all, and the macOS path fell
            // through to the text branch and inserted the raw private-use
            // codepoint AppKit reports. The caller wraps the name and applies
            // modifiers, so <S-F1>, <C-F5> and <M-F4> follow from the row.
            0x70 => "F1",
            0x71 => "F2",
            0x72 => "F3",
            0x73 => "F4",
            0x74 => "F5",
            0x75 => "F6",
            0x76 => "F7",
            0x77 => "F8",
            0x78 => "F9",
            0x79 => "F10",
            0x7A => "F11",
            0x7B => "F12",
            // VK_F13..VK_F24: common remap targets on macro keyboards; no
            // WM_CHAR follows them either.
            0x7C => "F13",
            0x7D => "F14",
            0x7E => "F15",
            0x7F => "F16",
            0x80 => "F17",
            0x81 => "F18",
            0x82 => "F19",
            0x83 => "F20",
            0x84 => "F21",
            0x85 => "F22",
            0x86 => "F23",
            0x87 => "F24",
            else => null,
        };
    }

    pub fn macSpecialName(keycode: u32) ?[]const u8 {
        // Keep OS-specific keycode mapping here (macOS trap data -> common names).
        return switch (keycode) {
            123 => "Left",
            124 => "Right",
            125 => "Down",
            126 => "Up",
            115 => "Home",
            119 => "End",
            116 => "PageUp",
            121 => "PageDown",
            51 => "BS",
            117 => "Del",
            36 => "CR",
            // kVK_ANSI_KeypadEnter (also Fn+Return). AppKit reports U+0003,
            // which the text path turned into nothing; Windows sends <CR>.
            76 => "CR",
            48 => "Tab",
            53 => "Esc",
            // NSF1FunctionKey..NSF12FunctionKey (U+F704..U+F70F). Each keycode
            // was confirmed against the character AppKit actually reports for
            // it on this hardware; the order is NOT contiguous. Insert is
            // deliberately absent: keycode 114 is Help on Apple's own layout
            // and AppKit reports it as NSHelpFunctionKey, so calling it
            // <Insert> is a product decision rather than a missing row.
            122 => "F1",
            120 => "F2",
            99 => "F3",
            118 => "F4",
            96 => "F5",
            97 => "F6",
            98 => "F7",
            100 => "F8",
            101 => "F9",
            109 => "F10",
            103 => "F11",
            111 => "F12",
            // kVK_F13..kVK_F20 (Carbon Events.h), likewise non-contiguous.
            // AppKit reports them as NSF13FunctionKey.. private-use characters.
            105 => "F13",
            107 => "F14",
            113 => "F15",
            106 => "F16",
            64 => "F17",
            79 => "F18",
            80 => "F19",
            90 => "F20",
            else => null,
        };
    }

    // Pure function for key event formatting (testable, no side effects).
    // Returns a slice of out_buf containing the formatted key string, or null if no output.
    pub fn formatKeyEvent(out_buf: []u8, keycode: u32, mods: u32, chars: []const u8, ign: []const u8) ?[]const u8 {
        var out = KeyOut{ .buf = out_buf };

        // 1) Special keys by keycode (macOS / Win32)
        if (specialKeyName(keycode)) |name| {
            if (!out.byte('<') or !out.mods(mods) or !out.slice(name) or !out.byte('>')) return null;
            return out_buf[0..out.pos];
        }

        // 2) For modified keys (Ctrl/Alt/Super), use charsIgnoringModifiers when it is a single codepoint.
        const has_mod = (mods & (c_api.MOD_CTRL | c_api.MOD_ALT | c_api.MOD_SUPER)) != 0;
        if (has_mod) {
            const base_cp = firstCodepointUtf8(ign) orelse firstCodepointUtf8(chars) orelse return null;

            if (!out.byte('<') or !out.mods(mods)) return null;

            // Lowercase for ASCII letters to match Neovim notation (<C-x>)
            if (base_cp <= 0x7F) {
                var ch: u8 = @intCast(base_cp);
                if (ch >= 'A' and ch <= 'Z') ch = ch - 'A' + 'a';
                if (!out.byte(ch)) return null;
            } else {
                var tmp: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(@intCast(base_cp), &tmp) catch return null;
                if (!out.slice(tmp[0..n])) return null;
            }

            if (!out.byte('>')) return null;
            return out_buf[0..out.pos];
        }

        // 3) No mods: pass through raw characters (text input)
        if (chars.len == 0) return null;
        if (!out.escapedText(chars)) return null;
        return out_buf[0..out.pos];
    }

    pub fn sendKeyEvent(self: *Core, keycode: u32, mods: u32, chars: []const u8, ign: []const u8) void {
        // Use persistent buffer (zero-allocation hot path). Locked for the
        // whole function (every branch below reads/writes key_buf before
        // returning): sendInput/sendKeyEvent may now be called concurrently
        // from macOS key-repeat synthesis's display-link thread.
        self.key_buf_mu.lockUncancelable(clock.io());
        defer self.key_buf_mu.unlock(clock.io());
        // formatKeyEvent's longest output: every text byte as "<lt>", or '<',
        // four modifiers, a name or one codepoint and '>'.
        self.key_buf.ensureTotalCapacity(self.alloc, chars.len * 4 + 32) catch return;
        const s = formatKeyEvent(self.key_buf.allocatedSlice(), keycode, mods, chars, ign) orelse return;
        self.emitInputString(s);
    }

    // ---- guifont notify ----

    pub fn emitGuiFont(self: *Core, font: []const u8) void {
        if (self.cb.on_guifont) |f| {
            f(self.ctx, font.ptr, font.len);
        }
    }

    pub fn emitLineSpace(self: *Core, px: i32) void {
        if (self.cb.on_linespace) |f| {
            f(self.ctx, px);
        }
    }

    pub fn emitSetTitle(self: *Core, title: []const u8) void {
        self.log.write("[core] emitSetTitle: len={d} cb={any}\n", .{ title.len, self.cb.on_set_title != null });
        if (self.cb.on_set_title) |f| {
            f(self.ctx, title.ptr, title.len);
        }
    }

    pub fn emitDefaultColors(self: *Core, fg: u32, bg: u32) void {
        if (self.cb.on_default_colors_set) |f| {
            f(self.ctx, fg, bg);
        }
    }

    pub fn emitOnRestart(self: *Core, listen_addr: []const u8) void {
        if (self.cb.on_restart) |f| {
            f(self.ctx, listen_addr.ptr, listen_addr.len);
        }
    }

    pub fn emitOnConnect(self: *Core, server_addr: []const u8) void {
        if (self.cb.on_connect) |f| {
            f(self.ctx, server_addr.ptr, server_addr.len);
        }
    }

    /// Handle the `restart` UI event from Neovim. Records the new server's
    /// listen address and signals the current session to shut down. The RPC
    /// run loop observes restart_pending_addr and reconnects on the next
    /// session iteration instead of firing on_exit.
    ///
    /// Called from the redraw thread (grid_mu held).
    pub fn handleRestartEvent(self: *Core, listen_addr: []const u8, detach: ?bool) !void {
        // :restart is NOT a hot-swap (the old nvim dies), so spawn fallback on
        // connect failure is the desired recovery. Resetting the flags also
        // clears one a prior :connect queued (then aborted).
        self.queueReconnect(listen_addr, false, detach) catch |e| {
            self.log.write("handleRestartEvent: dupe failed: {any}\n", .{e});
            return e;
        };

        self.log.write("handleRestartEvent: listen_addr={s}\n", .{listen_addr});

        // Notify frontend (informational; frontend MUST NOT close window).
        self.emitOnRestart(listen_addr);

        // The RPC run loop will observe restart_pending_addr after the
        // current session terminates (nvim closes the channel). We do NOT
        // proactively close stdin here because nvim is in the middle of
        // sending its final batch (the `restart` event itself is part of
        // that batch). Letting the read side EOF naturally is cleaner.
    }

    /// Handle the `connect` UI event from Neovim (`:connect <addr>`). The
    /// reconnect machinery is identical to `restart` — we record the new
    /// server's address in restart_pending_addr and let the run loop
    /// observe it after the channel closes — but the frontend gets a
    /// distinct `on_connect` callback so it can distinguish a hot-swap
    /// (`:connect`, old server stays alive headless) from a server
    /// replacement (`:restart`, old server dies).
    pub fn handleConnectEvent(self: *Core, server_addr: []const u8) !void {
        self.queueReconnect(server_addr, true, null) catch |e| {
            self.log.write("handleConnectEvent: dupe failed: {any}\n", .{e});
            return e;
        };

        self.log.write("handleConnectEvent: server_addr={s}\n", .{server_addr});

        self.emitOnConnect(server_addr);
    }

    pub const PendingReconnect = struct {
        /// Owned by the caller.
        addr: []u8,
        hotswap: bool,
        chan_detach: ?bool,
    };

    /// Take the reconnect queued by restart/connect, clearing it so a later
    /// session never reuses its address or detach value.
    pub fn takePendingReconnect(self: *Core) ?PendingReconnect {
        const addr = self.restart_pending_addr orelse return null;
        const taken: PendingReconnect = .{
            .addr = addr,
            .hotswap = self.restart_pending_is_connect_hotswap,
            .chan_detach = self.restart_chan_detach,
        };
        self.restart_pending_addr = null;
        self.restart_pending_is_connect_hotswap = false;
        self.restart_chan_detach = null;
        return taken;
    }

    /// Record the server the run loop reconnects to once this session ends,
    /// with its cleanup policy. On OOM nothing changes.
    fn queueReconnect(self: *Core, addr: []const u8, hotswap: bool, detach: ?bool) !void {
        const owned = try self.alloc.dupe(u8, addr);
        const old = self.restart_pending_addr;
        self.restart_pending_is_connect_hotswap = hotswap;
        self.connect_keeps_child_alive = hotswap;
        self.restart_chan_detach = detach;
        // Published last so any observer that sees a pending reconnect also
        // sees its cleanup policy above.
        self.restart_pending_addr = owned;
        if (old) |a| self.alloc.free(a);
    }

    /// Dedicated writer thread: drains write_queue and writes to stdin pipe.
    /// Receives the stream by value to avoid racing with stop().
    fn writerThreadFn(self: *Core, file: Stream) void {
        // See rpc_session.runLoop's identical call for rationale: match the
        // UI thread's QoS so this thread isn't starved relative to it.
        if (comptime @import("builtin").os.tag == .macos) {
            _ = std.c.pthread_set_qos_class_self_np(.USER_INTERACTIVE, 0);
        }
        defer self.writer_exited.store(true, .release);

        while (true) {
            self.write_queue_mu.lockUncancelable(clock.io());

            // Wait for data or close signal
            while (self.write_queue.items.len == 0 and !self.write_queue_closed) {
                self.write_queue_cond.waitUncancelable(clock.io(), &self.write_queue_mu);
            }

            // Shutdown is cancellation, not a delivery barrier. Once closed,
            // discard queued RPC bytes instead of starting another potentially
            // blocking write while teardown is trying to join this thread.
            if (self.write_queue_closed) {
                self.write_queue.clearRetainingCapacity();
                self.write_queue_normal_bytes = 0;
                self.write_queue_ui_state_bytes = 0;
                self.write_queue_mu.unlock(clock.io());
                self.log.write("writer thread: shutdown (queued writes dropped)\n", .{});
                break;
            }

            // All producers append to one FIFO. Swapping the whole buffer is
            // the only drain boundary, so normal and UI-state RPCs retain the
            // exact order in which they acquired write_queue_mu.
            std.mem.swap(
                std.ArrayListUnmanaged(u8),
                &self.write_queue,
                &self.write_spare_queue,
            );
            self.write_queue_normal_bytes = 0;
            self.write_queue_ui_state_bytes = 0;
            self.write_queue_mu.unlock(clock.io());

            // Write to pipe WITHOUT holding any mutex
            file.writeAllCancelable(self.write_spare_queue.items, &self.writer_cancel_requested) catch |e| {
                self.log.write("writer thread writeAll err: {any}\n", .{e});
                // Mark writer as failed + closed, notify any future waiters
                self.write_queue_mu.lockUncancelable(clock.io());
                self.writer_failed = true;
                self.write_queue_closed = true;
                self.write_queue_cond.broadcast(clock.io());
                self.write_queue_mu.unlock(clock.io());
                break;
            };

            self.write_spare_queue.clearRetainingCapacity();
        }
    }

    /// Start the dedicated writer thread for non-blocking stdin writes.
    /// Safe to call from rpc_session.zig after stdin_file is set.
    pub fn startWriterThread(self: *Core) bool {
        // Publish the by-value Stream and writer handle atomically with
        // teardown's stdin_close_mu -> write_queue_mu transition. Without the
        // outer lock, stop could close/recycle the descriptor after this copy
        // but before writer_thread becomes visible for joining.
        self.stdin_close_mu.lockUncancelable(clock.io());
        var file = self.stdin_file orelse {
            self.stdin_close_mu.unlock(clock.io());
            self.log.write("startWriterThread: stdin_file is null\n", .{});
            return false;
        };

        self.write_queue_mu.lockUncancelable(clock.io());

        // Guard: don't start if shutdown is in progress or already running.
        // write_queue_closed is set by stop() under the same mutex, so this
        // check fully closes the race window between stop_flag and lock acquisition.
        if (self.writer_thread != null) {
            self.write_queue_mu.unlock(clock.io());
            self.stdin_close_mu.unlock(clock.io());
            return true;
        }
        if (self.write_queue_closed) {
            self.write_queue_mu.unlock(clock.io());
            self.stdin_close_mu.unlock(clock.io());
            return false;
        }

        // Reset state flags and drain stale data (safe for reconnect / re-use)
        self.writer_failed = false;
        self.write_queue.clearRetainingCapacity();
        self.write_spare_queue.clearRetainingCapacity();
        self.write_queue_normal_bytes = 0;
        self.write_queue_ui_state_bytes = 0;
        self.write_queue.ensureTotalCapacityPrecise(self.alloc, UI_STATE_WRITE_RESERVE_SIZE) catch |e| {
            self.write_queue_mu.unlock(clock.io());
            self.stdin_close_mu.unlock(clock.io());
            self.log.write("FATAL: failed to reserve active writer UI-state capacity: {any}\n", .{e});
            return false;
        };
        self.write_spare_queue.ensureTotalCapacityPrecise(self.alloc, UI_STATE_WRITE_RESERVE_SIZE) catch |e| {
            self.write_queue_mu.unlock(clock.io());
            self.stdin_close_mu.unlock(clock.io());
            self.log.write("FATAL: failed to reserve spare writer UI-state capacity: {any}\n", .{e});
            return false;
        };

        if (self.transport_kind == .pipes) {
            file = file.preparePipeWriter() catch |e| {
                self.write_queue_mu.unlock(clock.io());
                self.stdin_close_mu.unlock(clock.io());
                self.log.write("FATAL: failed to make writer pipe cancelable: {any}\n", .{e});
                return false;
            };
            // Keep the Core-owned copy's metadata consistent with the writer
            // copy. The kernel flag is shared by both descriptor aliases.
            self.stdin_file = file;
        }
        self.writer_cancel_requested.store(false, .release);
        self.writer_exited.store(false, .release);

        self.writer_thread = std.Thread.spawn(.{}, writerThreadFn, .{ self, file }) catch |e| {
            self.writer_exited.store(true, .release);
            self.write_queue_mu.unlock(clock.io());
            self.stdin_close_mu.unlock(clock.io());
            self.log.write("FATAL: failed to spawn writer thread: {any}\n", .{e});
            return false;
        };

        self.write_queue_mu.unlock(clock.io());
        self.stdin_close_mu.unlock(clock.io());
        return true;
    }

    /// Release a writer blocked in transport I/O before joining it. The queue
    /// must already be closed and signaled. POSIX child pipes are non-blocking
    /// (preparePipeWriter); sockets use shutdown; Windows named pipes use
    /// CancelIoEx; synchronous Windows child pipes are canceled by thread.
    pub fn cancelWriterIo(self: *Core, writer: ?std.Thread, stdin: ?Stream, transport_kind: TransportKind) void {
        self.writer_cancel_requested.store(true, .release);
        if (stdin) |stream| {
            if (transport_kind == .socket) stream.shutdownIfSocket(true) catch |e| self.log.write(
                "writer cancel: socket shutdown failed: {any} (writer stays blocked)\n",
                .{e},
            );
            switch (stream) {
                .win_pipe => stream.close(),
                .file => {},
            }
        }
        if (writer) |thread| {
            if (comptime @import("builtin").os.tag == .windows) {
                const synchronous_file = if (stdin) |stream| switch (stream) {
                    .file => true,
                    .win_pipe => false,
                } else false;
                if (synchronous_file) {
                    while (!self.writer_exited.load(.acquire)) {
                        var io_status: std.os.windows.IO_STATUS_BLOCK = undefined;
                        _ = std.os.windows.ntdll.NtCancelSynchronousIoFile(thread.getHandle(), null, &io_status);
                        std.Io.sleep(clock.io(), .{ .nanoseconds = std.time.ns_per_ms }, .awake) catch {};
                    }
                }
            }
            thread.join();
        }
    }

    pub fn sendRaw(self: *Core, bytes: []const u8) !void {
        return self.sendRawClassified(bytes, .normal);
    }

    fn sendUiStateRaw(self: *Core, bytes: []const u8) !void {
        return self.sendRawClassified(bytes, .ui_state);
    }

    fn sendRawClassified(self: *Core, bytes: []const u8, class: WriteClass) !void {
        // Don't attempt writes during shutdown (avoids sync fallback re-block)
        if (self.stop_flag.load(.seq_cst)) return error.BrokenPipe;

        // SSH mode: wait if authentication is pending (block RPC sends until password is entered)
        if (self.is_ssh_mode and self.ssh_auth_pending.load(.seq_cst)) {
            self.log.write("sendRaw: blocked during SSH auth, waiting...\n", .{});
            while (self.ssh_auth_pending.load(.seq_cst) and !self.stop_flag.load(.seq_cst)) {
                std.Io.sleep(clock.io(), .{ .nanoseconds = @intCast(50 * std.time.ns_per_ms) }, .awake) catch {};
            }
            if (self.stop_flag.load(.seq_cst)) {
                return error.BrokenPipe;
            }
            self.log.write("sendRaw: SSH auth done, proceeding\n", .{});
        }

        // Check writer thread state under lock to avoid data race with stop()/startWriterThread()
        self.write_queue_mu.lockUncancelable(clock.io());

        if (self.writer_thread != null) {
            // Writer thread is active → enqueue (non-blocking path)
            if (self.writer_failed or self.write_queue_closed) {
                self.write_queue_mu.unlock(clock.io());
                return error.BrokenPipe;
            }

            self.enqueueRawLocked(bytes, class) catch |e| {
                self.write_queue_mu.unlock(clock.io());
                return e;
            };
            self.write_queue_cond.signal(clock.io());
            self.write_queue_mu.unlock(clock.io());
            return;
        }

        self.write_queue_mu.unlock(clock.io());

        // RPC writes must never fall back to a blocking caller-thread write:
        // teardown could otherwise neither cancel it safely nor prevent raw
        // descriptor reuse. Session setup fails if the writer cannot start.
        return error.BrokenPipe;
    }

    /// Append one complete RPC while write_queue_mu is held.
    fn enqueueRawLocked(self: *Core, bytes: []const u8, class: WriteClass) !void {
        switch (class) {
            .normal => {
                if (bytes.len > MAX_WRITE_QUEUE_SIZE or
                    bytes.len > MAX_WRITE_QUEUE_SIZE - self.write_queue_normal_bytes)
                {
                    self.log.write("sendRaw: normal write queue full ({d} bytes), dropping\n", .{
                        self.write_queue_normal_bytes,
                    });
                    return error.OutOfMemory;
                }

                const new_normal_bytes = self.write_queue_normal_bytes + bytes.len;
                const required_capacity = new_normal_bytes + UI_STATE_WRITE_RESERVE_SIZE;
                if (self.write_queue.capacity < required_capacity) {
                    var target_capacity = @max(self.write_queue.capacity, UI_STATE_WRITE_RESERVE_SIZE);
                    while (target_capacity < required_capacity) {
                        target_capacity = @min(MAX_TOTAL_WRITE_QUEUE_SIZE, target_capacity * 2);
                    }
                    self.write_queue.ensureTotalCapacityPrecise(self.alloc, target_capacity) catch {
                        return error.OutOfMemory;
                    };
                }

                self.write_queue.appendSliceAssumeCapacity(bytes);
                self.write_queue_normal_bytes = new_normal_bytes;
            },
            .ui_state => {
                if (bytes.len > UI_STATE_WRITE_RESERVE_SIZE or
                    bytes.len > UI_STATE_WRITE_RESERVE_SIZE - self.write_queue_ui_state_bytes)
                {
                    self.log.write("sendRaw: UI-state write reserve full ({d} bytes), dropping\n", .{
                        self.write_queue_ui_state_bytes,
                    });
                    return error.OutOfMemory;
                }

                // Every active buffer starts with the full reserve, and normal
                // growth always preserves the unused part. This append cannot
                // allocate or be displaced by normal traffic.
                std.debug.assert(
                    self.write_queue.items.len + bytes.len <= self.write_queue.capacity,
                );
                self.write_queue.appendSliceAssumeCapacity(bytes);
                self.write_queue_ui_state_bytes += bytes.len;
            },
        }
    }

    pub fn nextMsgId(self: *Core) i64 {
        return self.msgid.fetchAdd(1, .seq_cst);
    }

    pub fn sendRequestHeader(self: *Core, buf: *rpc.Buf, id: i64, method: []const u8) !void {
        try packRequestHeader(buf, self.alloc, id, method);
    }

    fn packRequestHeader(
        buf: *rpc.Buf,
        alloc: std.mem.Allocator,
        id: i64,
        method: []const u8,
    ) !void {
        try rpc.packArray(buf, alloc, 4);
        try rpc.packInt(buf, alloc, 0);
        try rpc.packInt(buf, alloc, id);
        try rpc.packStr(buf, alloc, method);
    }

    pub fn sendNotificationHeader(self: *Core, buf: *rpc.Buf, method: []const u8) !void {
        try rpc.packArray(buf, self.alloc, 3);
        try rpc.packInt(buf, self.alloc, 2); // msgtype=2 (notification)
        try rpc.packStr(buf, self.alloc, method);
    }

    pub fn requestSetClientInfo(self: *Core) !void {
        const id = self.nextMsgId();
        var buf: rpc.Buf = .empty;
        defer buf.deinit(self.alloc);

        try self.sendRequestHeader(&buf, id, "nvim_set_client_info");

        try rpc.packArray(&buf, self.alloc, 5);
        try rpc.packStr(&buf, self.alloc, "zonvie");

        try rpc.packMap(&buf, self.alloc, 1);
        try rpc.packStr(&buf, self.alloc, "major");
        try rpc.packInt(&buf, self.alloc, 0);

        try rpc.packStr(&buf, self.alloc, "ui");
        try rpc.packMap(&buf, self.alloc, 0);
        try rpc.packMap(&buf, self.alloc, 0);

        try self.sendRaw(buf.items);

        self.log.write("rpc send: nvim_set_client_info (id={d})\n", .{id});
    }

    fn packUiAttachParams(self: *Core, buf: *rpc.Buf, rows: u32, cols: u32) !void {
        try rpc.packArray(buf, self.alloc, 3);
        try rpc.packInt(buf, self.alloc, @as(i64, @intCast(cols)));
        try rpc.packInt(buf, self.alloc, @as(i64, @intCast(rows)));

        // Option count: ext_multigrid, ext_hlstate, rgb (always) + optional ext_*
        var opt_count: u32 = 3;
        if (self.ext_windows_enabled) opt_count += 1;
        if (self.ext_cmdline_enabled) opt_count += 1;
        if (self.ext_popupmenu_enabled) opt_count += 1;
        if (self.ext_messages_enabled) opt_count += 1;
        if (self.ext_tabline_enabled) opt_count += 1;
        try rpc.packMap(buf, self.alloc, opt_count);
        try rpc.packStr(buf, self.alloc, "ext_multigrid");
        try rpc.packBool(buf, self.alloc, true);
        // Without this, `hl_attr_define` carries no `info`, and a cell's
        // attribute id cannot be traced back to the highlight groups it was
        // composed from -- which is the only way to answer "does this cell
        // belong to Keyword?" for `vim.g.zonvie_glow`.
        try rpc.packStr(buf, self.alloc, "ext_hlstate");
        try rpc.packBool(buf, self.alloc, true);
        try rpc.packStr(buf, self.alloc, "rgb");
        try rpc.packBool(buf, self.alloc, true);

        if (self.ext_windows_enabled) {
            try rpc.packStr(buf, self.alloc, "ext_windows");
            try rpc.packBool(buf, self.alloc, true);
        }

        if (self.ext_cmdline_enabled) {
            try rpc.packStr(buf, self.alloc, "ext_cmdline");
            try rpc.packBool(buf, self.alloc, true);
        }

        if (self.ext_popupmenu_enabled) {
            try rpc.packStr(buf, self.alloc, "ext_popupmenu");
            try rpc.packBool(buf, self.alloc, true);
        }

        if (self.ext_messages_enabled) {
            try rpc.packStr(buf, self.alloc, "ext_messages");
            try rpc.packBool(buf, self.alloc, true);
        }

        if (self.ext_tabline_enabled) {
            try rpc.packStr(buf, self.alloc, "ext_tabline");
            try rpc.packBool(buf, self.alloc, true);
        }
    }

    pub fn requestUiAttach(self: *Core, rows: u32, cols: u32) !void {
        var buf: rpc.Buf = .empty;
        defer buf.deinit(self.alloc);

        try self.sendNotificationHeader(&buf, "nvim_ui_attach");
        try self.packUiAttachParams(&buf, rows, cols);

        try self.sendRaw(buf.items);

        self.log.write("rpc send: nvim_ui_attach (notification, rows={d}, cols={d}, ext_cmdline={any}, ext_popupmenu={any}, ext_messages={any}, ext_tabline={any}, ext_windows={any})\n", .{ rows, cols, self.ext_cmdline_enabled, self.ext_popupmenu_enabled, self.ext_messages_enabled, self.ext_tabline_enabled, self.ext_windows_enabled });
    }

    /// nvim_chan_set(0, {detach}) on the current channel. Sent before
    /// nvim_ui_attach on a restarted session so a `:detach!` in the user's
    /// config still wins.
    pub fn requestChanSetDetach(self: *Core, detach: bool) !void {
        var buf: rpc.Buf = .empty;
        defer buf.deinit(self.alloc);

        try self.sendNotificationHeader(&buf, "nvim_chan_set");
        try rpc.packArray(&buf, self.alloc, 2);
        try rpc.packInt(&buf, self.alloc, 0);
        try rpc.packMap(&buf, self.alloc, 1);
        try rpc.packStr(&buf, self.alloc, "detach");
        try rpc.packBool(&buf, self.alloc, detach);
        try self.sendRaw(buf.items);

        self.log.write("rpc send: nvim_chan_set (notification, detach={})\n", .{detach});
    }

    /// Attach a new session's UI. On a socket session a restart reconnected
    /// to, the old channel's `detach` goes first; a spawned session keeps the
    /// embed default. A failed chan_set is only logged: the channel then keeps
    /// its socket default, which is no worse than not restoring it.
    pub fn requestSessionAttach(self: *Core, rows: u32, cols: u32, over_socket: bool, chan_detach: ?bool) !void {
        if (over_socket) if (chan_detach) |d| self.requestChanSetDetach(d) catch |e| {
            self.log.write("nvim_chan_set send failed: {any}\n", .{e});
        };
        try self.requestUiAttach(rows, cols);
    }

    /// Tracked variants are used only by redraw recovery. Neovim flushes any
    /// pending UI bytes before serializing an RPC response on the same channel,
    /// which makes the detach response a strict old-epoch boundary and the
    /// attach response a completion marker for the fresh full-state replay.
    pub fn requestUiDetachTracked(self: *Core) !i64 {
        const id = self.nextMsgId();
        var buf: rpc.Buf = .empty;
        defer buf.deinit(self.alloc);

        try self.sendRequestHeader(&buf, id, "nvim_ui_detach");
        try rpc.packArray(&buf, self.alloc, 0);
        try self.sendRaw(buf.items);
        return id;
    }

    pub fn requestUiAttachTracked(self: *Core, rows: u32, cols: u32) !i64 {
        const id = self.nextMsgId();
        var buf: rpc.Buf = .empty;
        defer buf.deinit(self.alloc);

        try self.sendRequestHeader(&buf, id, "nvim_ui_attach");
        try self.packUiAttachParams(&buf, rows, cols);
        try self.sendRaw(buf.items);
        return id;
    }

    /// Notify Neovim of window focus change via nvim_ui_set_focus.
    /// Triggers FocusGained/FocusLost autocommands in Neovim.
    /// If called before nvim_ui_attach, the focus state is deferred and
    /// sent automatically once the UI session is established.
    pub fn requestUiSetFocus(self: *Core, gained: bool) void {
        // Serialize the attached check, pending publication, and delivery with
        // attach completion. This prevents a stale false observation from
        // publishing pending focus after the attach thread already drained it.
        self.pending_resize_mu.lockUncancelable(clock.io());
        defer self.pending_resize_mu.unlock(clock.io());

        self.pending_focus.store(if (gained) 1 else 2, .seq_cst);
        self.pending_focus_sequence = self.nextPendingUiStateSequenceLocked();
        if (!self.ui_attached.load(.seq_cst)) {
            self.log.write("requestUiSetFocus: deferred (gained={any})\n", .{gained});
            return;
        }
        self.flushPendingUiStateLocked();
    }

    fn requestUiSetFocusInternal(self: *Core, gained: bool) !void {
        const id = self.nextMsgId();
        var storage: [UI_STATE_RPC_STACK_SIZE]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&storage);
        const fixed_alloc = fixed.allocator();
        var buf: rpc.Buf = .empty;
        defer buf.deinit(fixed_alloc);

        try packRequestHeader(&buf, fixed_alloc, id, "nvim_ui_set_focus");

        try rpc.packArray(&buf, fixed_alloc, 1);
        try rpc.packBool(&buf, fixed_alloc, gained);

        try self.sendUiStateRaw(buf.items);

        self.log.write("rpc send: nvim_ui_set_focus (id={d}, gained={any})\n", .{ id, gained });
    }

    fn nextPendingUiStateSequenceLocked(self: *Core) u64 {
        self.pending_ui_state_sequence +%= 1;
        if (self.pending_ui_state_sequence == 0) self.pending_ui_state_sequence = 1;
        return self.pending_ui_state_sequence;
    }

    /// Drain deferred focus/resize in their original publication order. The
    /// caller holds pending_resize_mu, so a newer UI event cannot replace a
    /// record between selection and its FIFO enqueue.
    pub fn flushPendingUiStateLocked(self: *Core) void {
        while (true) {
            const focus = self.pending_focus.load(.seq_cst);
            const have_resize = self.pending_resize_valid;
            if (focus == 0 and !have_resize) return;

            const send_resize = have_resize and
                (focus == 0 or self.pending_resize_sequence < self.pending_focus_sequence);
            if (send_resize) {
                const rows = self.pending_resize_rows;
                const cols = self.pending_resize_cols;
                self.requestTryResize(rows, cols) catch |e| {
                    self.log.write(
                        "pending resize send failed: {any} rows={d} cols={d}\n",
                        .{ e, rows, cols },
                    );
                    return;
                };
                self.pending_resize_valid = false;
                self.pending_resize_sequence = 0;
                continue;
            }

            self.requestUiSetFocusInternal(focus == 1) catch |e| {
                self.log.write("pending focus send failed: {any}\n", .{e});
                return;
            };
            self.pending_focus.store(0, .seq_cst);
            self.pending_focus_sequence = 0;
        }
    }

    pub fn requestTryResize(self: *Core, rows: u32, cols: u32) !void {
        const id = self.nextMsgId();
        var storage: [UI_STATE_RPC_STACK_SIZE]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&storage);
        const fixed_alloc = fixed.allocator();
        var buf: rpc.Buf = .empty;
        defer buf.deinit(fixed_alloc);

        try packRequestHeader(&buf, fixed_alloc, id, "nvim_ui_try_resize");

        try rpc.packArray(&buf, fixed_alloc, 2);
        try rpc.packInt(&buf, fixed_alloc, @as(i64, @intCast(cols)));
        try rpc.packInt(&buf, fixed_alloc, @as(i64, @intCast(rows)));

        try self.sendUiStateRaw(buf.items);

        self.log.write("rpc send: nvim_ui_try_resize (id={d}, rows={d}, cols={d})\n", .{ id, rows, cols });
    }

    /// Request Neovim to resize an external grid.
    ///
    /// The published surface size follows `sg.rows`/`sg.cols`, which only move
    /// once Neovim confirms via grid_resize. Anticipating the requested size
    /// here would mismatch the NDC baked into existing row vertices (e.g. the
    /// frontend requests 44 rows but Neovim keeps 45 including winbar).
    ///
    /// An external window's OS resize, in its grid's cells. One request is
    /// out per window: a drag reports sizes faster than Neovim answers a
    /// large grid, and every queued request would replay the drag after
    /// mouse-up. Neovim's response sends the size wanted since
    /// (osResizeAnswered). UI thread; never takes grid_mu, which is held for
    /// whole redraw batches.
    pub fn requestTryResizeGrid(self: *Core, grid_id: i64, rows: u32, cols: u32) void {
        const size: grid_mod.WinFrame = .{ .rows = rows, .cols = cols };
        var send: ?OsResize = null;
        {
            self.os_resize_mu.lockUncancelable(clock.io());
            defer self.os_resize_mu.unlock(clock.io());
            if (self.osResizeIndexLocked(grid_id)) |i| {
                self.os_resizes[i].wanted = size;
                send = self.takeOsResizeLocked(i);
            } else if (self.os_resizes_len < self.os_resizes.len) {
                self.os_resizes[self.os_resizes_len] = .{ .grid_id = grid_id, .wanted = size };
                self.os_resizes_len += 1;
                send = self.takeOsResizeLocked(self.os_resizes_len - 1);
            } else {
                // More windows resizing at once than tracked: uncoalesced.
                send = .{ .grid_id = grid_id, .sent = size, .msgid = self.nextMsgId() };
                self.recordOsResizeForFontLocked(grid_id, size);
            }
        }
        if (send) |s| self.sendOsResize(s);
    }

    /// One external window's OS resizes: the size wanted next, and the
    /// request Neovim has not answered (`msgid`).
    pub const OsResize = struct { grid_id: i64, wanted: ?grid_mod.WinFrame = null, sent: ?grid_mod.WinFrame = null, msgid: i64 = 0 };

    fn osResizeIndexLocked(self: *const Core, grid_id: i64) ?usize {
        for (self.os_resizes[0..self.os_resizes_len], 0..) |e, i| if (e.grid_id == grid_id) return i;
        return null;
    }

    /// Move entry `i`'s wanted size out as its request when none is out; an
    /// entry with neither is dropped. os_resize_mu held.
    fn takeOsResizeLocked(self: *Core, i: usize) ?OsResize {
        const e = &self.os_resizes[i];
        if (e.sent != null) return null;
        const w = e.wanted orelse {
            self.os_resizes_len -= 1;
            self.os_resizes[i] = self.os_resizes[self.os_resizes_len];
            return null;
        };
        e.wanted = null;
        e.sent = w;
        e.msgid = self.nextMsgId();
        self.recordOsResizeForFontLocked(e.grid_id, w);
        return e.*;
    }

    fn sendOsResize(self: *Core, s: OsResize) void {
        self.requestTryResizeGridWithId(s.msgid, s.grid_id, s.sent.?.rows, s.sent.?.cols) catch |e| {
            self.log.write("requestTryResizeGrid error: {any}\n", .{e});
            // No response will come: release what this request held, and
            // the font must not wait for an answer either.
            self.os_resize_mu.lockUncancelable(clock.io());
            self.forgetOsResizeForFontLocked(s.grid_id);
            self.os_resize_mu.unlock(clock.io());
            _ = self.osResizeAnswered(s.msgid);
        };
    }

    /// Neovim answered the OS resize request `msgid`: send the size wanted
    /// since, if any. The grid the request was for, null when `msgid` is not
    /// one. RPC thread.
    pub fn osResizeAnswered(self: *Core, msgid: i64) ?i64 {
        var send: ?OsResize = null;
        var grid_id: i64 = 0;
        {
            self.os_resize_mu.lockUncancelable(clock.io());
            defer self.os_resize_mu.unlock(clock.io());
            const i = for (self.os_resizes[0..self.os_resizes_len], 0..) |e, i| {
                if (e.sent != null and e.msgid == msgid) break i;
            } else return null;
            grid_id = self.os_resizes[i].grid_id;
            self.os_resizes[i].sent = null;
            send = self.takeOsResizeLocked(i);
        }
        if (send) |s| self.sendOsResize(s);
        return grid_id;
    }

    /// Whether an OS size other than `rows` x `cols` is queued or unanswered
    /// for `grid_id`: its window is at a size the grid has not reached, and
    /// framing it to `rows` x `cols` would make it jump back. Any thread.
    pub fn osResizeOutstanding(self: *Core, grid_id: i64, rows: u32, cols: u32) bool {
        const size: grid_mod.WinFrame = .{ .rows = rows, .cols = cols };
        self.os_resize_mu.lockUncancelable(clock.io());
        defer self.os_resize_mu.unlock(clock.io());
        const e = self.os_resizes[(self.osResizeIndexLocked(grid_id) orelse return false)];
        if (e.wanted) |w| if (!std.meta.eql(w, size)) return true;
        if (e.sent) |s| if (!std.meta.eql(s, size)) return true;
        return false;
    }

    /// Record a request sent for drainOsResizesLocked, which applies it to the
    /// grid's font on the RPC thread before the batch that can carry the
    /// answer. When full, the newest entry overwrites the last slot and the
    /// drain re-reads every external resized grid's font instead.
    /// os_resize_mu held.
    fn recordOsResizeForFontLocked(self: *Core, grid_id: i64, size: grid_mod.WinFrame) void {
        if (!self.perGridFontsEnabled()) return;
        const pending = self.os_resize_pending[0..self.os_resize_pending_len];
        const idx = for (pending, 0..) |r, i| {
            if (r.grid_id == grid_id) break i;
        } else if (pending.len < self.os_resize_pending.len) blk: {
            self.os_resize_pending_len += 1;
            break :blk pending.len;
        } else blk: {
            if (!self.os_resize_overflow) self.log.write("per-grid font: OS resize queue full; re-querying external fonts\n", .{});
            self.os_resize_overflow = true;
            break :blk self.os_resize_pending.len - 1;
        };
        self.os_resize_pending[idx] = .{ .grid_id = grid_id, .rows = size.rows, .cols = size.cols };
    }

    pub fn requestTryResizeGridInternal(self: *Core, grid_id: i64, rows: u32, cols: u32) !void {
        return self.requestTryResizeGridWithId(self.nextMsgId(), grid_id, rows, cols);
    }

    fn requestTryResizeGridWithId(self: *Core, id: i64, grid_id: i64, rows: u32, cols: u32) !void {
        var buf: rpc.Buf = .empty;
        defer buf.deinit(self.alloc);

        try self.sendRequestHeader(&buf, id, "nvim_ui_try_resize_grid");

        try rpc.packArray(&buf, self.alloc, 3);
        try rpc.packInt(&buf, self.alloc, grid_id);
        try rpc.packInt(&buf, self.alloc, @as(i64, @intCast(cols)));
        try rpc.packInt(&buf, self.alloc, @as(i64, @intCast(rows)));

        try self.sendRaw(buf.items);

        self.log.write("rpc send: nvim_ui_try_resize_grid (id={d}, grid={d}, rows={d}, cols={d})\n", .{ id, grid_id, rows, cols });
    }

    pub fn requestInput(self: *Core, keys: []const u8) !void {
        const id = self.nextMsgId();
        var buf: rpc.Buf = .empty;
        defer buf.deinit(self.alloc);

        try self.sendRequestHeader(&buf, id, "nvim_input");

        try rpc.packArray(&buf, self.alloc, 1);
        try rpc.packStr(&buf, self.alloc, keys);

        try self.sendRaw(buf.items);
    }

    /// Ask Neovim to close the window shown in `grid_id`, the way a user
    /// closing an external OS window asks for it. Returns false when the grid
    /// has no Neovim window. Both frontends call this, so the command lives
    /// in one place.
    pub fn requestWinClose(self: *Core, grid_id: i64) !bool {
        const win_id = blk: {
            self.grid_mu.lockUncancelable(clock.io());
            defer self.grid_mu.unlock(clock.io());
            break :blk self.grid.getWinId(grid_id) orelse 0;
        };
        var buf: [64]u8 = undefined;
        const cmd = formatWinCloseCommand(&buf, win_id) orelse return false;
        try self.requestCommand(cmd);
        return true;
    }

    pub fn requestCommand(self: *Core, cmd: []const u8) !void {
        const id = self.nextMsgId();
        var buf: rpc.Buf = .empty;
        defer buf.deinit(self.alloc);

        try self.sendRequestHeader(&buf, id, "nvim_command");

        try rpc.packArray(&buf, self.alloc, 1);
        try rpc.packStr(&buf, self.alloc, cmd);

        try self.sendRaw(buf.items);

        self.log.write("rpc send: nvim_command (id={d}) {s}\n", .{ id, cmd });
    }

    /// Open files with `:drop` -- all in one command -- or `:tab drop`, one
    /// per file. The paths go as arguments and the server escapes them with
    /// its own fnameescape, so the rules are the server OS's, not a table
    /// each frontend kept. A file that fails (a swap-file prompt, say) is
    /// reported and the rest still open, as separate typed commands did.
    pub fn requestDropPaths(self: *Core, paths: []const []const u8, tab_per_file: bool) !void {
        const id = self.nextMsgId();
        var buf: rpc.Buf = .empty;
        defer buf.deinit(self.alloc);
        try self.packDropPathsRequest(&buf, id, paths, tab_per_file);
        try self.sendRaw(buf.items);
        self.log.write("rpc send: drop paths (id={d}) count={d} tab={}\n", .{ id, paths.len, tab_per_file });
    }

    fn packDropPathsRequest(self: *Core, buf: *rpc.Buf, id: i64, paths: []const []const u8, tab_per_file: bool) !void {
        const lua_code =
            \\local tab_per_file, paths = ...
            \\local esc = vim.tbl_map(vim.fn.fnameescape, paths)
            \\local function run(cmd)
            \\  local ok, err = pcall(vim.cmd, cmd)
            \\  if not ok then vim.notify(tostring(err), vim.log.levels.ERROR) end
            \\end
            \\if tab_per_file then
            \\  for _, p in ipairs(esc) do run('tab drop ' .. p) end
            \\elseif #esc > 0 then
            \\  run('drop ' .. table.concat(esc, ' '))
            \\end
        ;
        try self.sendRequestHeader(buf, id, "nvim_exec_lua");
        try rpc.packArray(buf, self.alloc, 2);
        try rpc.packStr(buf, self.alloc, lua_code);
        try rpc.packArray(buf, self.alloc, 2);
        try rpc.packBool(buf, self.alloc, tab_per_file);
        try rpc.packArray(buf, self.alloc, paths.len);
        for (paths) |p| try rpc.packStr(buf, self.alloc, p);
    }

    /// Request graceful quit (called by frontend on window close button).
    /// Checks for unsaved buffers and calls on_quit_requested callback with result.
    pub fn requestQuit(self: *Core) void {
        // Ignore if already in progress (use cmpxchg to atomically check and set)
        const current = self.quit_request_msgid.load(.acquire);
        if (current != 0) {
            self.log.write("requestQuit: already in progress, ignoring\n", .{});
            return;
        }

        const id = self.nextMsgId();
        self.quit_request_msgid.store(id, .release);

        var buf: rpc.Buf = .empty;
        defer buf.deinit(self.alloc);

        self.sendRequestHeader(&buf, id, "nvim_exec_lua") catch |e| {
            self.log.write("requestQuit sendRequestHeader error: {any}\n", .{e});
            self.quit_request_msgid.store(0, .release);
            return;
        };

        // Lua code to check for unsaved buffers (wrapped in pcall for safety)
        const lua_code =
            \\local ok, modified = pcall(vim.fn.getbufinfo, {bufmodified = 1})
            \\if not ok then return false end
            \\return #modified > 0
        ;

        rpc.packArray(&buf, self.alloc, 2) catch |e| {
            self.log.write("requestQuit packArray error: {any}\n", .{e});
            self.quit_request_msgid.store(0, .release);
            return;
        };
        rpc.packStr(&buf, self.alloc, lua_code) catch |e| {
            self.log.write("requestQuit packStr error: {any}\n", .{e});
            self.quit_request_msgid.store(0, .release);
            return;
        };
        rpc.packArray(&buf, self.alloc, 0) catch |e| {
            self.log.write("requestQuit packArray(args) error: {any}\n", .{e});
            self.quit_request_msgid.store(0, .release);
            return;
        };

        self.sendRaw(buf.items) catch |e| {
            self.log.write("requestQuit sendRaw error: {any}\n", .{e});
            self.quit_request_msgid.store(0, .release);
            return;
        };

        self.log.write("rpc send: nvim_exec_lua for quit check (id={d})\n", .{id});
    }

    /// Confirm quit after user dialog.
    /// force: if true, use :qa! (discard changes), otherwise :qa
    pub fn quitConfirmed(self: *Core, force: bool) void {
        const cmd = if (force) "qa!" else "qa";
        self.requestCommand(cmd) catch |e| {
            self.log.write("quitConfirmed error: {any}\n", .{e});
        };
        self.log.write("quitConfirmed: sent {s}\n", .{cmd});
    }

    // ---- Neon glow configuration ----

    /// Free all owned glow group name strings.
    pub fn freeGlowGroupNames(self: *Core) void {
        for (self.glow_group_names.items) |name| {
            self.alloc.free(@constCast(name));
        }
        self.glow_group_names.clearRetainingCapacity();
    }

    /// Re-resolve glow group names → highlight IDs.
    /// Lightweight (hash lookups only). Safe to call under grid_mu.
    pub fn resolveGlowGroups(self: *Core) void {
        if (self.glow_hl_ids) |*m| {
            m.clearRetainingCapacity();
        } else {
            self.glow_hl_ids = std.AutoHashMap(u32, void).init(self.alloc);
        }
        // glow_all mode: skip per-group resolution, glow applies to all cells
        if (self.glow_all) {
            self.glow_enabled.store(true, .release);
            return;
        }
        var map = &(self.glow_hl_ids.?);

        // A cell carries an *attribute* id, so that is what has to go in the
        // set. Walk the attribute table and take every id composed from a
        // named group: one name spans many ids once Neovim composes a group
        // with search, extmarks or the cursorline, and every one of those
        // composites is still that group on screen.
        var it = self.hl.attr_names.iterator();
        while (it.next()) |entry| {
            for (entry.value_ptr.*) |attr_name| {
                for (self.glow_group_names.items) |want| {
                    if (std.mem.eql(u8, attr_name, want)) {
                        map.put(entry.key_ptr.*, {}) catch {};
                        break;
                    }
                }
            }
        }

        // `hl_group_set` also reports attribute ids, for the builtins the UI
        // styles its own chrome with. Keep honouring it: it arrives before the
        // attribute table on a fresh attach.
        for (self.glow_group_names.items) |name| {
            if (self.hl.groups.get(name)) |attr_id| {
                map.put(attr_id, {}) catch {};
            }
        }

        // Enabled means "some cell can glow", which is what the frontends gate
        // their bloom pass on. Naming groups that resolve to nothing used to
        // report enabled and then light nothing.
        self.glow_enabled.store(map.count() > 0, .release);

        self.log.write("glow resolve: {d} attr ids for {d} groups\n", .{
            map.count(),
            self.glow_group_names.items.len,
        });
    }

    // ---- Shader highlight-group masks ----

    fn freeShaderHlGroups(self: *Core) void {
        for (self.shader_hl_groups.items) |name| self.alloc.free(name);
        self.shader_hl_groups.clearRetainingCapacity();
    }

    /// grid_mu held. Rebuild shader_hl_groups (bit i -> name, "" for a free
    /// bit) from the registry. Only when the table differs do the mask table,
    /// the dirty marks and the unlink mark follow, so a chain without
    /// declared groups costs nothing. Takes shader_registry_mu while it
    /// reads the registry, so the caller must not hold it.
    pub fn syncShaderHlFromRegistryLocked(self: *Core) void {
        {
            self.shader_registry_mu.lockUncancelable(clock.io());
            defer self.shader_registry_mu.unlock(clock.io());
            // The names borrow from the registry until copied below.
            var bits: [frontend_rules.max_hl_groups][]const u8 = undefined;
            self.shader_registry.hlBitNames(&bits);
            var n: usize = bits.len;
            while (n > 0 and bits[n - 1].len == 0) n -= 1;
            same: {
                if (n != self.shader_hl_groups.items.len) break :same;
                for (bits[0..n], self.shader_hl_groups.items) |a, b| {
                    if (!std.mem.eql(u8, a, b)) break :same;
                }
                return;
            }
            self.freeShaderHlGroups();
            for (bits[0..n]) |name| {
                // Out of memory keeps the names declared so far: their bits stay right.
                const owned = self.alloc.dupe(u8, name) catch break;
                self.shader_hl_groups.append(self.alloc, owned) catch {
                    self.alloc.free(owned);
                    break;
                };
            }
        }
        self.rebuildShaderHlMasks();
        // Bit meanings changed: every texel on screen carries a stale w,
        // whatever the old table held (empty on a first declaration).
        if (self.grid.cell_text_enabled) self.grid.markEverySurfaceDirty();
        self.markShaderHlUnlinkPendingLocked();
    }

    /// Declare the config chain's groups from its source (`@zonvie-hl-groups:`).
    /// grid_mu held. An unchanged declaration does nothing; otherwise the
    /// mask table follows at once. A declaration that finds no room queues
    /// a report to Neovim (empty chain name); the caller sends it with
    /// sendShaderResults after releasing grid_mu.
    pub fn setShaderHlGroupsLocked(self: *Core, source: []const u8) void {
        self.shader_default_decl.clearRetainingCapacity();
        self.shader_default_decl.appendSlice(self.alloc, source) catch {
            self.log.write("shader hl groups: declaration not kept for session resets: out of memory\n", .{});
        };
        self.shader_registry_mu.lockUncancelable(clock.io());
        if (self.shader_registry.setDefaultDecl(source)) |_| {
            self.shader_default_hl_overflow = false;
        } else |e| switch (e) {
            error.HlGroupsFull => {
                self.shader_default_hl_overflow = true;
                self.log.write("shader hl groups: no free bit range for the config shader's declaration\n", .{});
                self.queueShaderResultLocked("", 0, false, "the [shaders] chain declares more highlight groups than are free; its groups are off");
            },
            else => self.log.write("shader hl groups: declaration not applied: {any}\n", .{e}),
        }
        const at_cap = self.shader_registry.defaultHlCount() == frontend_rules.max_hl_groups;
        self.shader_registry_mu.unlock(clock.io());
        if (at_cap) {
            self.log.write("shader hl groups: at most {d} names are used\n", .{frontend_rules.max_hl_groups});
        }
        self.syncShaderHlFromRegistryLocked();
    }

    /// The names in shader_hl_groups without free bits and repeats, in bit
    /// order: what Neovim is told about, which has no use for a name twice.
    fn uniqueShaderHlNames(self: *const Core, out: *[frontend_rules.max_hl_groups][]const u8) []const []const u8 {
        var n: usize = 0;
        next: for (self.shader_hl_groups.items) |name| {
            if (name.len == 0) continue;
            for (out[0..n]) |seen| {
                if (std.mem.eql(u8, seen, name)) continue :next;
            }
            out[n] = name;
            n += 1;
        }
        return out[0..n];
    }

    /// Run with the declared names as `...`. hl_attr_define's ext_hlstate
    /// info names the group a `:hi link` chain ends at, so a linked group is
    /// redefined with its resolved attributes (same look, own attr id). A
    /// Treesitter name with no definition takes its dotted fallback's. A
    /// group whose definition differs from what this chunk last wrote is the
    /// user's or a plugin's and is left alone. ColorScheme re-applies; an
    /// empty list only clears the augroup.
    pub const shader_hl_unlink_lua =
        \\local names = ...
        \\local S = _G.zonvie_shader_hl or { wrote = {} }
        \\_G.zonvie_shader_hl = S
        \\S.names = names
        \\local function resolve(g)
        \\  while g do
        \\    local r = vim.api.nvim_get_hl(0, { name = g, link = false, create = false })
        \\    r.default = nil
        \\    if next(r) ~= nil then return r end
        \\    g = g:match('^(.*)%.[^.]*$')
        \\  end
        \\end
        \\local function one(g)
        \\  local cur = vim.api.nvim_get_hl(0, { name = g, link = true, create = false })
        \\  local ours = S.wrote[g]
        \\  if cur.link == nil and next(cur) ~= nil and not (ours and vim.deep_equal(cur, ours)) then
        \\    S.wrote[g] = nil
        \\  else
        \\    local r = resolve(g)
        \\    if r then
        \\      vim.api.nvim_set_hl(0, g, r)
        \\      S.wrote[g] = vim.api.nvim_get_hl(0, { name = g, link = true, create = false })
        \\    end
        \\  end
        \\end
        \\function S.apply()
        \\  -- One group's failure must not skip the rest.
        \\  for _, g in ipairs(S.names) do pcall(one, g) end
        \\end
        \\local aug = vim.api.nvim_create_augroup('ZonvieShaderHlGroups', { clear = true })
        \\if #names > 0 then
        \\  vim.api.nvim_create_autocmd('ColorScheme', { group = aug, callback = S.apply })
        \\  S.apply()
        \\end
    ;

    /// The nvim_exec_lua notification carrying `names` to shader_hl_unlink_lua.
    pub fn packShaderHlUnlink(buf: *rpc.Buf, alloc: std.mem.Allocator, names: []const []const u8) !void {
        try rpc.packArray(buf, alloc, 3);
        try rpc.packInt(buf, alloc, 2);
        try rpc.packStr(buf, alloc, "nvim_exec_lua");
        try rpc.packArray(buf, alloc, 2);
        try rpc.packStr(buf, alloc, shader_hl_unlink_lua);
        try rpc.packArray(buf, alloc, 1);
        try rpc.packArray(buf, alloc, names.len);
        for (names) |n| try rpc.packStr(buf, alloc, n);
    }

    /// Marker groups are the declared names with this prefix: the
    /// Tree-sitter layer places them, no colorscheme defines them.
    pub const shader_ts_prefix = "ZonvieTs";

    /// Run with the declared marker names as `...`; see the file's header.
    pub const shader_ts_layer_lua = @embedFile("shader_ts_layer.lua");

    fn shaderTsMarkerCount(names: []const []const u8) usize {
        var n: usize = 0;
        for (names) |name| {
            if (std.mem.startsWith(u8, name, shader_ts_prefix)) n += 1;
        }
        return n;
    }

    /// The nvim_exec_lua notification carrying the marker names among
    /// `names` to shader_ts_layer_lua; with none it tears the layer down.
    pub fn packShaderTsLayer(buf: *rpc.Buf, alloc: std.mem.Allocator, names: []const []const u8) !void {
        try rpc.packArray(buf, alloc, 3);
        try rpc.packInt(buf, alloc, 2);
        try rpc.packStr(buf, alloc, "nvim_exec_lua");
        try rpc.packArray(buf, alloc, 2);
        try rpc.packStr(buf, alloc, shader_ts_layer_lua);
        try rpc.packArray(buf, alloc, 1);
        try rpc.packArray(buf, alloc, shaderTsMarkerCount(names));
        for (names) |name| {
            if (std.mem.startsWith(u8, name, shader_ts_prefix)) try rpc.packStr(buf, alloc, name);
        }
    }

    /// grid_mu held. Packs the pending unlink call into `buf` and clears the
    /// pending mark; false (buf untouched) when nothing is pending or the
    /// UI is not attached yet. The Tree-sitter layer rides behind it while
    /// a marker is declared, and once more to tear down after the last.
    pub fn takeShaderHlUnlinkLocked(self: *Core, buf: *rpc.Buf) bool {
        if (!self.shader_hl_unlink_pending or !self.ui_attached.load(.seq_cst)) return false;
        var name_buf: [frontend_rules.max_hl_groups][]const u8 = undefined;
        const names = self.uniqueShaderHlNames(&name_buf);
        packShaderHlUnlink(buf, self.alloc, names) catch {
            buf.clearRetainingCapacity();
            return false;
        };
        const wants_ts_layer = shaderTsMarkerCount(names) != 0;
        if (wants_ts_layer or self.shader_ts_layer_sent) {
            packShaderTsLayer(buf, self.alloc, names) catch {
                buf.clearRetainingCapacity();
                return false;
            };
        }
        self.shader_ts_layer_sent = wants_ts_layer;
        self.shader_hl_unlink_pending = false;
        self.shader_hl_unlink_sent = self.shader_hl_groups.items.len != 0;
        return true;
    }

    /// Send the pending unlink call, if any. Takes grid_mu; sends after
    /// releasing it. Called after set_shader_hl_groups and after ui_attach.
    pub fn sendShaderHlUnlink(self: *Core) void {
        var buf: rpc.Buf = .empty;
        defer buf.deinit(self.alloc);
        self.grid_mu.lockUncancelable(clock.io());
        const take = self.takeShaderHlUnlinkLocked(&buf);
        self.grid_mu.unlock(clock.io());
        if (!take) return;
        self.sendRaw(buf.items) catch |e| {
            self.log.write("shader hl unlink send failed: {any}\n", .{e});
            return;
        };
        _ = self.shader_hl_unlink_sends.fetchAdd(1, .monotonic);
        self.log.write("rpc send: shader hl unlink ({d} bytes)\n", .{buf.items.len});
    }

    /// grid_mu held. On a new declaration, and on attach (a new session's
    /// Neovim holds none of the unlinked definitions).
    pub fn markShaderHlUnlinkPendingLocked(self: *Core) void {
        self.shader_hl_unlink_pending = self.shader_hl_groups.items.len != 0 or self.shader_hl_unlink_sent;
    }

    // ---- Shader chains defined from Neovim ----
    //
    // Lock order is grid_mu, then shader_registry_mu. A path that changes
    // the registry's bit ranges holds grid_mu across the change and the
    // highlight table rebuild. on_shader_chains_changed and every send run
    // after both are released.

    /// The zonvie.shader Lua API. Sent before nvim_ui_attach so it exists
    /// while init.lua runs; safe to run again in the same Neovim.
    pub const shader_api_lua = @embedFile("shader_api.lua");

    /// Run with (name, generation, ok, message, repeat) as `...`. `repeat`
    /// is true when the result was already reported once (an identical define).
    pub const shader_result_lua = "local n, g, ok, msg, rep = ...; if _G.zonvie and zonvie.shader and zonvie.shader._result then zonvie.shader._result(n, g, ok, msg, rep) end";

    /// The nvim_exec_lua notification carrying one result to shader_result_lua.
    /// A null `msg` is sent as nil.
    pub fn packShaderResult(buf: *rpc.Buf, alloc: std.mem.Allocator, name: []const u8, generation: u32, ok: bool, msg: ?[]const u8, repeat: bool) !void {
        try rpc.packArray(buf, alloc, 3);
        try rpc.packInt(buf, alloc, 2);
        try rpc.packStr(buf, alloc, "nvim_exec_lua");
        try rpc.packArray(buf, alloc, 2);
        try rpc.packStr(buf, alloc, shader_result_lua);
        try rpc.packArray(buf, alloc, 5);
        try rpc.packStr(buf, alloc, name);
        try rpc.packInt(buf, alloc, generation);
        try rpc.packBool(buf, alloc, ok);
        if (msg) |m| try rpc.packStr(buf, alloc, m) else try rpc.packNil(buf, alloc);
        try rpc.packBool(buf, alloc, repeat);
    }

    /// shader_registry_mu held. Queue one result; sendShaderResults sends it.
    fn queueShaderResultLocked(self: *Core, name: []const u8, generation: u32, ok: bool, msg: ?[]const u8) void {
        self.queueShaderResultExLocked(name, generation, ok, msg, false);
    }

    fn queueShaderResultExLocked(self: *Core, name: []const u8, generation: u32, ok: bool, msg: ?[]const u8, repeat: bool) void {
        const queued_len = self.shader_nvim_out.items.len;
        packShaderResult(&self.shader_nvim_out, self.alloc, name, generation, ok, msg, repeat) catch {
            self.shader_nvim_out.shrinkRetainingCapacity(queued_len);
            self.log.write("shader result for '{s}' dropped: out of memory\n", .{name});
        };
    }

    /// Send the queued results once the UI is attached; before that they
    /// stay queued (rpc_session calls this again right after attach). Takes
    /// shader_registry_mu; sends after releasing it.
    pub fn sendShaderResults(self: *Core) void {
        if (!self.ui_attached.load(.seq_cst)) return;
        self.shader_registry_mu.lockUncancelable(clock.io());
        if (self.shader_nvim_out.items.len == 0) {
            self.shader_registry_mu.unlock(clock.io());
            return;
        }
        var out = self.shader_nvim_out;
        self.shader_nvim_out = .empty;
        self.shader_registry_mu.unlock(clock.io());
        defer out.deinit(self.alloc);
        self.sendRaw(out.items) catch |e| {
            self.log.write("shader result send failed: {any}\n", .{e});
            return;
        };
        self.log.write("rpc send: shader results ({d} bytes)\n", .{out.items.len});
    }

    fn notifyShaderChainsChanged(self: *Core) void {
        if (self.cb.on_shader_chains_changed) |cb| cb(self.ctx);
    }

    fn shaderDefineErrorText(e: shader_registry.DefineError) []const u8 {
        return switch (e) {
            error.InvalidName => "shader name must be 1 to 63 bytes",
            error.TooManyChains => "at most 16 shader chains can be defined",
            error.TooManyPasses => "a shader chain needs 1 to 8 passes",
            error.SourceTooLarge => "a shader source is larger than 1 MiB",
            error.HlGroupsFull => "no room for this chain's highlight groups (32 bits shared by all defined chains)",
            error.OutOfMemory => "out of memory",
        };
    }

    /// `zonvie_shader_define`. A rejected definition is reported to Neovim
    /// with generation 0. An identical one changes nothing and fires no
    /// callback; Lua has already stored its on_result, so a settled chain's
    /// result is sent again as a repeat (a pending one's own result follows).
    pub fn shaderDefine(self: *Core, name: []const u8, sources: []const []const u8, preserve_alpha: shader_registry.PreserveAlpha) void {
        self.grid_mu.lockUncancelable(clock.io());
        self.shader_registry_mu.lockUncancelable(clock.io());
        var rejected = false;
        const outcome = self.shader_registry.define(name, sources, preserve_alpha) catch |e| blk: {
            self.log.write("shader define '{s}' rejected: {any}\n", .{ name, e });
            self.queueShaderResultLocked(name, 0, false, shaderDefineErrorText(e));
            rejected = true;
            break :blk shader_registry.DefineOutcome.unchanged;
        };
        if (outcome == .unchanged and !rejected) {
            const c = self.shader_registry.find(name).?;
            switch (c.state) {
                .pending => {},
                .ok => self.queueShaderResultExLocked(name, c.generation, true, null, true),
                // The compiler's text is not kept; the first report carried it.
                .failed => self.queueShaderResultExLocked(name, c.generation, false, "shader chain failed to compile", true),
            }
        }
        self.shader_registry_mu.unlock(clock.io());
        var inputs_grew = false;
        if (outcome == .changed) {
            self.syncShaderHlFromRegistryLocked();
            inputs_grew = self.refreshShaderInputsLocked();
        }
        self.grid_mu.unlock(clock.io());
        self.sendShaderResults();
        if (outcome == .changed) {
            self.sendShaderHlUnlink();
            if (inputs_grew) self.flushForShaderInputs();
            self.notifyShaderChainsChanged();
        }
    }

    /// `zonvie_shader_undefine`. An unknown name does nothing.
    pub fn shaderUndefine(self: *Core, name: []const u8) void {
        self.grid_mu.lockUncancelable(clock.io());
        self.shader_registry_mu.lockUncancelable(clock.io());
        const removed = self.shader_registry.undefine(name);
        if (removed) self.syncShaderChainWinsLocked();
        self.shader_registry_mu.unlock(clock.io());
        if (removed) {
            self.syncShaderHlFromRegistryLocked();
            // Removing a chain only drops inputs; nothing to fill.
            _ = self.refreshShaderInputsLocked();
        }
        self.grid_mu.unlock(clock.io());
        if (!removed) return;
        self.sendShaderHlUnlink();
        self.notifyShaderChainsChanged();
    }

    /// `zonvie_shader_use`. A selection that changes takes grid_mu then
    /// shader_registry_mu: a chain selected for the first time turns its
    /// inputs on (refreshShaderInputsLocked), which later selections of it
    /// do not repeat. The selection already in place takes
    /// shader_registry_mu alone.
    /// An unknown name changes nothing and is reported to Neovim. A chain
    /// that failed with no good generation behind it is still selected (the
    /// frontends keep drawing the current chain) and Neovim is warned; no
    /// other use sends anything to Neovim.
    pub fn shaderUse(self: *Core, active: shader_registry.Active) void {
        // The selection it already has: nothing changes, and grid_mu, which
        // a flush holds, is not taken. A use() from an autocmd repeats on
        // every event. A selection that changes after this check is handled
        // below, where setActive decides again.
        {
            self.shader_registry_mu.lockUncancelable(clock.io());
            defer self.shader_registry_mu.unlock(clock.io());
            const same = switch (self.shader_registry.activeNow()) {
                .default => active == .default,
                .none => active == .none,
                .named => |now| active == .named and std.mem.eql(u8, now, active.named),
            };
            if (same) return;
        }
        self.grid_mu.lockUncancelable(clock.io());
        self.shader_registry_mu.lockUncancelable(clock.io());
        const rev = self.shader_registry.revision();
        const known = self.shader_registry.setActive(active);
        const changed = self.shader_registry.revision() != rev;
        if (!known) {
            self.queueShaderResultLocked(active.named, 0, false, "shader chain is not defined");
        } else if (changed and active == .named) {
            // Only when it becomes the selection: a use() from an autocmd
            // repeats on every event.
            const c = self.shader_registry.find(active.named).?;
            if (c.state == .failed and c.good_generation == 0) {
                self.queueShaderResultLocked(c.name, c.generation, false, "shader chain failed to compile; keeping the current chain");
            }
        }
        self.shader_registry_mu.unlock(clock.io());
        const inputs_grew = changed and self.refreshShaderInputsLocked();
        self.grid_mu.unlock(clock.io());
        self.sendShaderResults();
        if (inputs_grew) self.flushForShaderInputs();
        if (changed) self.notifyShaderChainsChanged();
    }

    /// grid_mu and shader_registry_mu held. Copies the registry's windows into
    /// grid.shader_chain_wins. The layers' ZONVIE_LAYER_SHADER_CHAIN flag is
    /// part of the layout, which the flush re-emits when a flag changes, so
    /// no surface is marked dirty here.
    fn syncShaderChainWinsLocked(self: *Core) void {
        const n = self.shader_registry.windowChainCount();
        var i: usize = 0;
        while (i < n) : (i += 1) {
            self.grid.shader_chain_wins[i] = self.shader_registry.windowChainAt(i).?.win;
        }
        self.grid.shader_chain_win_count = @intCast(n);
    }

    /// zonvie_core_shader_window_chains. Takes grid_mu then
    /// shader_registry_mu. Windows that have no grid yet are left out.
    pub fn shaderWindowChains(self: *Core, out: []c_api.zonvie_shader_window_chain) usize {
        self.grid_mu.lockUncancelable(clock.io());
        defer self.grid_mu.unlock(clock.io());
        self.shader_registry_mu.lockUncancelable(clock.io());
        defer self.shader_registry_mu.unlock(clock.io());
        var written: usize = 0;
        var i: usize = 0;
        while (i < self.shader_registry.windowChainCount() and written < out.len) : (i += 1) {
            const wc = self.shader_registry.windowChainAt(i).?;
            var it = self.grid.grid_win_ids.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.* != wc.win) continue;
                out[written].grid_id = e.key_ptr.*;
                @memset(&out[written].name, 0);
                @memcpy(out[written].name[0..wc.name.len], wc.name);
                written += 1;
                break;
            }
        }
        return written;
    }

    /// `zonvie_shader_use` with a window. Takes grid_mu then shader_registry_mu
    /// (grid-side state of the assignment is kept in the same critical
    /// section); the callback and the send run after both are released.
    /// `name == null` removes. An unchanged assignment sends and fires nothing.
    pub fn shaderUseWindow(self: *Core, win: i64, name: ?[]const u8) void {
        if (win <= 0) {
            self.log.write("zonvie_shader_use: window {d} ignored\n", .{win});
            return;
        }
        self.grid_mu.lockUncancelable(clock.io());
        self.shader_registry_mu.lockUncancelable(clock.io());
        const outcome = self.shader_registry.setWindowChain(win, name);
        switch (outcome) {
            .unknown_name => self.queueShaderResultLocked(name.?, 0, false, "shader chain is not defined"),
            .full => self.log.write("shader use: window table full, assignment for window {d} dropped\n", .{win}),
            .changed => {
                self.syncShaderChainWinsLocked();
                if (name) |n| {
                    const c = self.shader_registry.find(n).?;
                    if (c.state == .failed and c.good_generation == 0) {
                        self.queueShaderResultLocked(c.name, c.generation, false, "shader chain failed to compile; the window is drawn without it");
                    }
                }
            },
            .unchanged => {},
        }
        self.shader_registry_mu.unlock(clock.io());
        // A chain assigned for the first time turns its inputs on.
        const inputs_grew = outcome == .changed and self.refreshShaderInputsLocked();
        self.grid_mu.unlock(clock.io());
        self.sendShaderResults();
        if (inputs_grew) self.flushForShaderInputs();
        if (outcome == .changed) self.notifyShaderChainsChanged();
    }

    /// zonvie_core_shader_chain_result. Only the first report for the
    /// latest generation is forwarded to Neovim and fires the callback;
    /// a report for an older generation changes nothing.
    pub fn shaderChainResult(self: *Core, name: []const u8, generation: u32, ok: bool, msg: ?[]const u8) void {
        self.shader_registry_mu.lockUncancelable(clock.io());
        var first = false;
        if (self.shader_registry.find(name)) |c| {
            // define() leaves a generation pending until its first report.
            const was_pending = c.state == .pending;
            if (self.shader_registry.recordResult(name, generation, ok) and was_pending) {
                first = true;
                self.queueShaderResultLocked(name, generation, ok, msg);
            }
        }
        self.shader_registry_mu.unlock(clock.io());
        if (!first) return;
        self.sendShaderResults();
        self.notifyShaderChainsChanged();
    }

    /// At session end: the chains Neovim defined belong to that session.
    /// Removes them, the selection and the unsent results; the config
    /// chain's range stays where the frontends compiled it. Fires the
    /// callback when anything was defined or selected. Takes grid_mu then
    /// shader_registry_mu.
    pub fn resetShaderChainsForSession(self: *Core) void {
        self.grid_mu.lockUncancelable(clock.io());
        self.shader_registry_mu.lockUncancelable(clock.io());
        self.shader_nvim_out.clearRetainingCapacity();
        const had = self.shader_registry.count() != 0 or self.shader_registry.activeNow() != .default or
            self.shader_registry.windowChainCount() != 0;
        if (had) {
            self.shader_registry.resetSession();
            // A declaration that found no room has none to keep; the
            // frontend will not send it again, so it gets another try.
            if (self.shader_default_hl_overflow) {
                if (self.shader_registry.setDefaultDecl(self.shader_default_decl.items)) |_| {
                    self.shader_default_hl_overflow = false;
                } else |e| {
                    self.log.write("shader hl groups: declaration not restored after session reset: {any}\n", .{e});
                }
            }
            self.syncShaderChainWinsLocked();
        }
        self.shader_registry_mu.unlock(clock.io());
        if (had) {
            self.syncShaderHlFromRegistryLocked();
            // Removing chains only drops inputs; nothing to fill.
            _ = self.refreshShaderInputsLocked();
        }
        self.grid_mu.unlock(clock.io());
        if (had) self.notifyShaderChainsChanged();
    }

    /// Whether group `name` is `wanted` or falls back to it by Neovim's
    /// dotted-name rule: Treesitter applies `@markup.heading.1.markdown`,
    /// which resolves through `@markup.heading.1` and `@markup.heading`.
    pub fn hlNameFallsBackTo(name: []const u8, wanted: []const u8) bool {
        if (!std.mem.startsWith(u8, name, wanted)) return false;
        return name.len == wanted.len or name[wanted.len] == '.';
    }

    /// Bit i is set when `names` (the groups an attr id was composed from)
    /// holds wanted[i] or a name falling back to it. Pre: wanted.len <= max_hl_groups.
    pub fn hlGroupMask(names: []const []const u8, wanted: []const []const u8) u32 {
        std.debug.assert(wanted.len <= frontend_rules.max_hl_groups);
        var mask: u32 = 0;
        for (wanted, 0..) |w, i| {
            // A free bit has an empty name, which every dotted name would match.
            if (w.len == 0) continue;
            for (names) |n| {
                if (hlNameFallsBackTo(n, w)) {
                    mask |= @as(u32, 1) << @intCast(i);
                    break;
                }
            }
        }
        return mask;
    }

    /// Rebuild shader_hl_masks from the attribute table. Not a flush path:
    /// runs where the glow set re-resolves and on set_shader_hl_groups.
    /// Texels carry the mask, so when an id that cells may already show
    /// changes its mask, every surface is resent while cell text is on.
    pub fn rebuildShaderHlMasks(self: *Core) void {
        const changed = self.rebuildShaderHlMaskTable() catch blk: {
            self.shader_hl_masks.clearRetainingCapacity();
            break :blk true;
        };
        if (changed and self.grid.cell_text_enabled) self.grid.markEverySurfaceDirty();
    }

    /// Returns whether an id below the old table's length changed its mask.
    /// The table spans every defined attr id (hl.map), named or not, so an
    /// id past it was not defined before and no cell shows it yet.
    fn rebuildShaderHlMaskTable(self: *Core) !bool {
        const wanted: []const []const u8 = self.shader_hl_groups.items;
        const old = self.shader_hl_masks.items;
        if (wanted.len == 0) {
            const had_bits = std.mem.indexOfNone(u32, old, &.{0}) != null;
            self.shader_hl_masks.clearRetainingCapacity();
            return had_bits;
        }
        var len: usize = 0;
        var kit = self.hl.map.keyIterator();
        while (kit.next()) |id| len = @max(len, @as(usize, id.*) + 1);
        var nit = self.hl.attr_names.keyIterator();
        while (nit.next()) |id| len = @max(len, @as(usize, id.*) + 1);
        var git = self.hl.groups.valueIterator();
        while (git.next()) |id| len = @max(len, @as(usize, id.*) + 1);

        const fresh = try self.alloc.alloc(u32, len);
        defer self.alloc.free(fresh);
        @memset(fresh, 0);
        var it = self.hl.attr_names.iterator();
        while (it.next()) |e| fresh[e.key_ptr.*] = hlGroupMask(e.value_ptr.*, wanted);
        // hl_group_set ids, as resolveGlowGroups honours them.
        for (wanted, 0..) |name, i| {
            if (name.len == 0) continue;
            if (self.hl.groups.get(name)) |id| fresh[id] |= @as(u32, 1) << @intCast(i);
        }

        var changed = false;
        for (old, 0..) |m, i| {
            if (m != (if (i < len) fresh[i] else 0)) changed = true;
        }
        try self.shader_hl_masks.ensureTotalCapacity(self.alloc, len);
        self.shader_hl_masks.clearRetainingCapacity();
        self.shader_hl_masks.appendSliceAssumeCapacity(fresh);
        return changed;
    }

    /// The group mask of a cell's attr id; 0 with no group declared.
    pub inline fn shaderHlMask(self: *const Core, hl_id: u32) u32 {
        const masks = self.shader_hl_masks.items;
        return if (hl_id < masks.len) masks[hl_id] else 0;
    }

    /// Give the attr ids defined past the mask table their masks. Costs the
    /// new ids, not the whole attribute table: nearly every redraw defines
    /// some, and a marker scheme that numbers scopes defines many.
    /// Pre: no id inside the table changed its groups (the caller rebuilds
    /// in full otherwise). No cell shows an id past the table yet, so
    /// nothing is resent.
    fn extendShaderHlMasks(self: *Core) void {
        const wanted: []const []const u8 = self.shader_hl_groups.items;
        if (wanted.len == 0) return;
        const old_len = self.shader_hl_masks.items.len;
        var len: usize = old_len;
        var kit = self.hl.map.keyIterator();
        while (kit.next()) |id| len = @max(len, @as(usize, id.*) + 1);
        var nit = self.hl.attr_names.keyIterator();
        while (nit.next()) |id| len = @max(len, @as(usize, id.*) + 1);
        if (len == old_len) return;
        self.shader_hl_masks.ensureTotalCapacity(self.alloc, len) catch {
            self.rebuildShaderHlMasks();
            return;
        };
        self.shader_hl_masks.appendNTimesAssumeCapacity(0, len - old_len);
        const masks = self.shader_hl_masks.items;
        var it = self.hl.attr_names.iterator();
        while (it.next()) |e| {
            if (e.key_ptr.* >= old_len) masks[e.key_ptr.*] = hlGroupMask(e.value_ptr.*, wanted);
        }
    }

    /// Pre-flush, grid_mu held. Texels hold group masks and resolved
    /// colours: a group change brings the masks up to date, and new default
    /// colours resend every surface's text. `masks_stale`: an id the table
    /// already covers changed its groups, so the table is rebuilt (which
    /// resends what it changes); otherwise only new ids are appended.
    pub fn refreshShaderTexelSources(self: *Core, groups_changed: bool, masks_stale: bool) void {
        if (groups_changed) {
            if (masks_stale) self.rebuildShaderHlMasks() else self.extendShaderHlMasks();
        }
        if (self.hl.default_colors_changed and self.grid.cell_text_enabled) self.grid.markEverySurfaceDirty();
        // Every flush: an attr redefinition or a mode change can recolour
        // the cursor without a cursor emission.
        self.publishShaderColors();
    }

    /// Publish the shader colour snapshot from the current defaults and
    /// cursor attr. cursor = the attr's bg, cursor_text = its fg; attr 0
    /// swaps the defaults (Nvim spec), as the cursor quads do. grid_mu held.
    pub fn publishShaderColors(self: *Core) void {
        const attr = if (self.grid.cursor_attr_id != 0) self.hl.get(self.grid.cursor_attr_id) else null;
        self.shader_colors.write(.{
            .default_fg = self.hl.default_fg & 0xFFFFFF,
            .default_bg = self.hl.default_bg & 0xFFFFFF,
            .cursor = (if (attr) |a| a.bg else self.hl.default_fg) & 0xFFFFFF,
            .cursor_text = (if (attr) |a| a.fg else self.hl.default_bg) & 0xFFFFFF,
        });
    }

    /// Say, once per attribute id, that a cell asked to glow and was refused.
    /// The id is what `cellGlow` actually matches on, and it is not what
    /// `:Inspect` shows -- a group can reach the screen under several composed
    /// ids, and only the ones the attribute table named are in the set.
    pub fn noteGlowMiss(self: *Core, attr_id: u32) void {
        const gop = self.glow_miss_seen.getOrPut(attr_id) catch return;
        if (gop.found_existing) return;
        var names_buf: [192]u8 = undefined;
        var used: usize = 0;
        if (self.hl.attr_names.get(attr_id)) |names| {
            for (names) |n| {
                if (names_buf.len - used < n.len + 1) break;
                if (used != 0) {
                    names_buf[used] = ',';
                    used += 1;
                }
                @memcpy(names_buf[used..][0..n.len], n);
                used += n.len;
            }
        }
        self.log.write("glow miss: attr={d} names=[{s}]\n", .{ attr_id, names_buf[0..used] });
    }

    /// Request vim.g.zonvie_glow from Neovim via RPC.
    /// Tracked by glow_request_msgid; response handled in handleRpcResponse.
    /// Multiple requests may be in flight; only the latest one's response is processed.
    pub fn requestGlowConfig(self: *Core) void {
        const id = self.nextMsgId();
        self.glow_request_msgid.store(id, .release);

        var buf: rpc.Buf = .empty;
        defer buf.deinit(self.alloc);

        self.sendRequestHeader(&buf, id, "nvim_exec_lua") catch {
            self.glow_request_msgid.store(0, .release);
            return;
        };
        rpc.packArray(&buf, self.alloc, 2) catch {
            self.glow_request_msgid.store(0, .release);
            return;
        };
        rpc.packStr(&buf, self.alloc, "return vim.g.zonvie_glow") catch {
            self.glow_request_msgid.store(0, .release);
            return;
        };
        rpc.packArray(&buf, self.alloc, 0) catch {
            self.glow_request_msgid.store(0, .release);
            return;
        };
        self.sendRaw(buf.items) catch {
            self.glow_request_msgid.store(0, .release);
            return;
        };
        self.log.write("rpc send: requestGlowConfig (id={d})\n", .{id});
    }

    /// Take the windows the redraw batch queued for a follows-scroll query.
    /// Caller holds grid_mu; the requests go out after it is released.
    pub fn takeFloatConfigQueriesLocked(self: *Core) void {
        self.float_config_outbox.clearRetainingCapacity();
        self.float_config_outbox.appendSlice(self.alloc, self.grid.float_config_wanted.items) catch return;
        self.grid.float_config_wanted.clearRetainingCapacity();
    }

    /// Ask Neovim for each queued window's config. A window already asked is
    /// not asked again; a failed send leaves it to the next win_float_pos.
    pub fn sendFloatConfigQueries(self: *Core) void {
        outer: for (self.float_config_outbox.items) |win_id| {
            var it = self.float_config_requests.valueIterator();
            while (it.next()) |w| if (w.* == win_id) continue :outer;
            const id = self.nextMsgId();
            self.float_config_requests.put(self.alloc, id, win_id) catch continue;
            var buf: rpc.Buf = .empty;
            defer buf.deinit(self.alloc);
            const ok = blk: {
                self.sendRequestHeader(&buf, id, "nvim_win_get_config") catch break :blk false;
                rpc.packArray(&buf, self.alloc, 1) catch break :blk false;
                rpc.packInt(&buf, self.alloc, win_id) catch break :blk false;
                self.sendRaw(buf.items) catch break :blk false;
                break :blk true;
            };
            if (!ok) _ = self.float_config_requests.remove(id);
        }
        self.float_config_outbox.clearRetainingCapacity();
    }

    /// Move up to one reply's worth of queued windows into the outbox,
    /// dropping a window with no font state asked less than 1 s ago unless
    /// the helper forced it. While a query is in flight, and past the cap,
    /// windows stay queued (forced flag included) for the take after the
    /// reply. Caller holds grid_mu.
    pub fn takeFontQueriesLocked(self: *Core, now_ns: i128) void {
        self.font_query_outbox.clearRetainingCapacity();
        if (self.font_query_msgid != 0) return;
        const wanted = &self.grid.font_query_wanted;
        var kept: usize = 0;
        for (wanted.items) |win_id| {
            if (self.font_query_outbox.items.len == rpc_session.max_font_answers) {
                wanted.items[kept] = win_id;
                kept += 1;
                continue;
            }
            const forced_idx = std.mem.indexOfScalar(i64, self.font_query_forced.items, win_id);
            if (forced_idx) |i| _ = self.font_query_forced.swapRemove(i);
            const has_font = blk: {
                var it = self.grid.grid_fonts.valueIterator();
                while (it.next()) |gf| if (gf.win_id == win_id) break :blk true;
                break :blk false;
            };
            if (forced_idx == null and !has_font) {
                if (self.font_query_last_ns.get(win_id)) |last| {
                    if (now_ns - last < std.time.ns_per_s) continue;
                }
            }
            self.font_query_outbox.append(self.alloc, win_id) catch {};
        }
        wanted.shrinkRetainingCapacity(kept);
    }

    /// Start the throttle clock for the windows just sent. A stamp older
    /// than the throttle window no longer suppresses anything, so it is
    /// dropped here; the map holds only windows asked within the last second.
    pub fn noteFontQueriesSent(self: *Core, now_ns: i128) void {
        var it = self.font_query_last_ns.iterator();
        while (it.next()) |e| {
            if (now_ns - e.value_ptr.* >= std.time.ns_per_s) self.font_query_last_ns.removeByPtr(e.key_ptr);
        }
        for (self.font_query_outbox.items) |w| self.font_query_last_ns.put(self.alloc, w, now_ns) catch {};
    }

    const font_query_lua =
        \\local out = {}
        \\for _, w in ipairs(...) do
        \\  if vim.api.nvim_win_is_valid(w) then
        \\    local v = vim.w[w]
        \\    out[#out + 1] = { w, true, v.zonvie_guifont or vim.NIL, v.zonvie_font_scale or vim.NIL,
        \\      v.neovide_font_scale or vim.NIL }
        \\  else
        \\    out[#out + 1] = { w, false }
        \\  end
        \\end
        \\return out
    ;

    /// One tracked nvim_exec_lua for the outbox; takeFontQueriesLocked leaves
    /// it empty while another query is in flight.
    pub fn sendFontQueries(self: *Core) void {
        if (self.font_query_outbox.items.len == 0) return;
        const id = self.nextMsgId();
        var buf: rpc.Buf = .empty;
        defer buf.deinit(self.alloc);
        const ok = blk: {
            self.sendRequestHeader(&buf, id, "nvim_exec_lua") catch break :blk false;
            rpc.packArray(&buf, self.alloc, 2) catch break :blk false;
            rpc.packStr(&buf, self.alloc, font_query_lua) catch break :blk false;
            rpc.packArray(&buf, self.alloc, 1) catch break :blk false;
            rpc.packArray(&buf, self.alloc, @intCast(self.font_query_outbox.items.len)) catch break :blk false;
            for (self.font_query_outbox.items) |w| rpc.packInt(&buf, self.alloc, w) catch break :blk false;
            self.sendRaw(buf.items) catch break :blk false;
            break :blk true;
        };
        if (ok) {
            self.font_query_msgid = id;
            self.noteFontQueriesSent(clock.nowNs());
        }
        self.font_query_outbox.clearRetainingCapacity();
    }

    /// Drop every slot and the query state of the old session. The frontend
    /// releases each face it loaded; a slot whose load failed holds none.
    /// Caller: the RPC thread with grid_mu held.
    pub fn resetFontSlotsForNewSession(self: *Core) void {
        var id: u32 = 1;
        while (id < font_slots.max_slots) : (id += 1) {
            if (self.font_slots.slot(id).loaded) {
                if (self.cb.on_font_slot_release) |f| f(self.ctx, id);
            }
        }
        self.font_slots.reset();
        self.font_query_msgid = 0;
        self.font_query_outbox.clearRetainingCapacity();
        self.font_query_forced.clearRetainingCapacity();
        self.font_query_last_ns.clearRetainingCapacity();
        self.font_resize_outbox.clearRetainingCapacity();
        self.split_release_outbox.clearRetainingCapacity();
        self.os_resize_mu.lockUncancelable(clock.io());
        self.os_resizes_len = 0;
        self.os_resize_pending_len = 0;
        self.os_resize_overflow = false;
        self.os_resize_mu.unlock(clock.io());
    }

    pub const GridRender = struct {
        cell_w_px: u32,
        cell_h_px: u32,
        font_id: u32,
        extent_w_px: u32,
        extent_h_px: u32,
        mode: ?grid_mod.FontMode,
    };

    /// Cell size, font and layer extent `grid_id` is drawn with. One hash
    /// lookup, skipped entirely while no grid has a font.
    pub fn gridRender(self: *const Core, grid_id: i64) GridRender {
        const global: GridRender = .{ .cell_w_px = self.cell_w_px, .cell_h_px = self.cell_h_px, .font_id = 0, .extent_w_px = 0, .extent_h_px = 0, .mode = null };
        if (self.grid.grid_fonts.count() == 0) return global;
        const gf = self.grid.grid_fonts.get(grid_id) orelse return global;
        return .{ .cell_w_px = gf.cell_w_px, .cell_h_px = gf.cell_h_px, .font_id = gf.font_id, .extent_w_px = gf.extent_w_px, .extent_h_px = gf.extent_h_px, .mode = gf.mode };
    }

    pub const FontResize = struct { grid_id: i64, rows: u32, cols: u32 };

    /// Apply the external-window OS resizes the UI thread recorded, so the
    /// answering grid_resize is not taken for a frame change and a later
    /// clear gives back the OS window's frame. Caller holds grid_mu.
    pub fn drainOsResizesLocked(self: *Core) void {
        var pending: [8]FontResize = undefined;
        self.os_resize_mu.lockUncancelable(clock.io());
        const n = self.os_resize_pending_len;
        @memcpy(pending[0..n], self.os_resize_pending[0..n]);
        self.os_resize_pending_len = 0;
        const overflowed = self.os_resize_overflow;
        self.os_resize_overflow = false;
        self.os_resize_mu.unlock(clock.io());
        if (overflowed) {
            // A resize was lost: re-read every external resized grid's font.
            var it = self.grid.grid_fonts.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.mode == .resize and self.grid.isExternalGrid(e.key_ptr.*)) self.grid.wantFontQuery(e.value_ptr.win_id);
            }
        }
        for (pending[0..n]) |r| {
            const gf = self.grid.grid_fonts.getPtr(r.grid_id) orelse continue;
            if (gf.mode != .resize) continue;
            // A request at the grid's size gets no grid_resize (ui.c
            // ui_grid_resize on a float): nothing to wait for.
            const sg = self.grid.sub_grids.getPtr(r.grid_id);
            gf.os_answer_pending = sg == null or sg.?.rows != r.rows or sg.?.cols != r.cols;
            if (grid_mod.grid_font.adoptSize(gf, .{ .rows = r.rows, .cols = r.cols }, self.cell_w_px, self.cell_h_px))
                self.publishGridFontLocked(r.grid_id, gf.*);
        }
    }

    /// Neovim refused the OS resize request of `grid_id`: no grid_resize
    /// answers it. RPC thread, grid_mu NOT held.
    pub fn osResizeRefused(self: *Core, grid_id: i64) void {
        self.os_resize_mu.lockUncancelable(clock.io());
        self.forgetOsResizeForFontLocked(grid_id);
        self.os_resize_mu.unlock(clock.io());
        self.grid_mu.lockUncancelable(clock.io());
        defer self.grid_mu.unlock(clock.io());
        if (self.grid.grid_fonts.getPtr(grid_id)) |gf| gf.os_answer_pending = false;
    }

    /// Drop the font record of `grid_id`'s request before the drain sees it.
    /// os_resize_mu held.
    fn forgetOsResizeForFontLocked(self: *Core, grid_id: i64) void {
        const pending = self.os_resize_pending[0..self.os_resize_pending_len];
        for (pending, 0..) |r, i| if (r.grid_id == grid_id) {
            self.os_resize_pending[i] = pending[pending.len - 1];
            self.os_resize_pending_len -= 1;
            return;
        };
    }

    /// Send the try_resize_grid requests decided under grid_mu. Call after
    /// grid_mu is released: sendRaw blocks on the pipe.
    pub fn sendFontResizes(self: *Core) void {
        for (self.font_resize_outbox.items) |r| {
            self.requestTryResizeGridInternal(r.grid_id, r.rows, r.cols) catch |e| {
                self.log.write("per-grid font: try_resize_grid failed: {any}\n", .{e});
            };
        }
        self.font_resize_outbox.clearRetainingCapacity();
    }

    fn sendFontResize(self: *Core, grid_id: i64, rows: u32, cols: u32) void {
        self.font_resize_requests += 1;
        self.last_font_resize_rows = rows;
        self.last_font_resize_cols = cols;
        self.font_resize_outbox.append(self.alloc, .{ .grid_id = grid_id, .rows = rows, .cols = cols }) catch |e| {
            self.log.write("per-grid font: try_resize_grid dropped: {any}\n", .{e});
        };
    }

    pub const SplitRelease = struct { grid_id: i64, win: i64, rows: u32, cols: u32 };

    /// Queue the release of every held split request whose window is now
    /// external (`<C-w>ge`, nvim_win_set_config). The request survives into
    /// the float and keeps setting its view (window.c win_set_inner_size), so
    /// the OS window's try_resize_grid would change only the config. Neovim
    /// releases it only on a split. Under ext_windows an external window is
    /// still a split, whose request the OS resize itself replaces. Caller
    /// holds grid_mu.
    pub fn takeExternalSplitReleasesLocked(self: *Core) void {
        if (self.ext_windows_enabled or self.grid.split_request_held.count() == 0) return;
        const first = self.split_release_outbox.items.len;
        var it = self.grid.split_request_held.keyIterator();
        while (it.next()) |gid| {
            const info = self.grid.external_grids.get(gid.*) orelse continue;
            const sg = self.grid.sub_grids.getPtr(gid.*) orelse continue;
            self.split_release_outbox.append(self.alloc, .{ .grid_id = gid.*, .win = info.win, .rows = sg.rows, .cols = sg.cols }) catch |e| {
                self.log.write("per-grid font: split release dropped: {any}\n", .{e});
                break;
            };
        }
        for (self.split_release_outbox.items[first..]) |r| _ = self.grid.split_request_held.remove(r.grid_id);
    }

    /// Send the releases takeExternalSplitReleasesLocked queued. Call after
    /// grid_mu is released: sendRaw blocks on the pipe.
    pub fn sendSplitReleases(self: *Core) void {
        for (self.split_release_outbox.items) |r| {
            self.sendSplitRelease(r) catch |e| {
                self.log.write("per-grid font: split release failed: {any}\n", .{e});
            };
        }
        self.split_release_outbox.clearRetainingCapacity();
    }

    /// Turn the window back into a split, release its request with 0x0 (on a
    /// split only, ui.c), and make it external again at its current grid
    /// size. Neovim handles the three in order. The 0x0 is sent whatever the
    /// first finds; it reaches a float only if the window stopped being
    /// external since this batch, and then sets its config to 1x1.
    fn sendSplitRelease(self: *Core, r: SplitRelease) !void {
        var buf: [768]u8 = undefined;
        const to_split = try std.fmt.bufPrint(&buf,
            \\local win, rows, cols = {d}, {d}, {d}
            \\if not vim.api.nvim_win_is_valid(win) then return end
            \\local cfg = vim.api.nvim_win_get_config(win)
            \\if not cfg.external then return end
            \\cfg.width, cfg.height = cols, rows
            \\_G._zonvie_external_cfg = _G._zonvie_external_cfg or {{}}
            \\_G._zonvie_external_cfg[win] = cfg
            \\vim.api.nvim_win_set_config(win, {{ split = 'left', win = -1 }})
        , .{ r.win, r.rows, r.cols });
        try self.requestExecLua(to_split);
        try self.requestTryResizeGridInternal(r.grid_id, 0, 0);
        const back = try std.fmt.bufPrint(&buf,
            \\local win = {d}
            \\local saved = _G._zonvie_external_cfg
            \\local cfg = saved and saved[win]
            \\if not cfg then return end
            \\saved[win] = nil
            \\if vim.api.nvim_win_is_valid(win) then vim.api.nvim_win_set_config(win, cfg) end
        , .{r.win});
        try self.requestExecLua(back);
        self.log.write("per-grid font: released split request grid={d} win={d}\n", .{ r.grid_id, r.win });
    }

    /// Tell the frontend a grid's font, cell or extent changed (null = back
    /// on the global font) and redraw every surface in it.
    fn publishGridFontLocked(self: *Core, grid_id: i64, gf: ?grid_mod.GridFont) void {
        if (gf) |g| self.log.write("per-grid font: publish grid={d} mode={s} cell_w={d} cell_h={d} extent_w={d} extent_h={d}\n", .{ grid_id, @tagName(g.mode), g.cell_w_px, g.cell_h_px, g.extent_w_px, g.extent_h_px });
        if (self.cb.on_grid_font) |f| {
            if (gf) |g| f(self.ctx, grid_id, g.font_id, g.cell_w_px, g.cell_h_px, g.extent_w_px, g.extent_h_px) else f(self.ctx, grid_id, 0, self.cell_w_px, self.cell_h_px, 0, 0);
        }
        self.grid.markEverySurfaceDirty();
        self.grid.cursor_rev +%= 1;
    }

    fn sendFontRequest(self: *Core, grid_id: i64, size: ?grid_mod.WinFrame) void {
        if (size) |s| self.sendFontResize(grid_id, s.rows, s.cols);
    }

    fn releaseFontSlot(self: *Core, font_id: u32) void {
        if (self.font_slots.release(font_id)) {
            if (self.cb.on_font_slot_release) |f| f(self.ctx, font_id);
        }
    }

    fn windowKind(self: *const Core, grid_id: i64) grid_mod.grid_font.WindowKind {
        if (self.grid.isExternalGrid(grid_id)) return .external;
        if (self.grid.win_layer.get(grid_id)) |l| if (l.zindex > 0) return .float;
        return .split;
    }

    /// Drop a grid's font. With `give_back`, the window gets back the size
    /// grid_font.clearRequest names for its kind.
    fn clearGridFontLocked(self: *Core, grid_id: i64, give_back: bool) void {
        const kind = self.windowKind(grid_id);
        const held = give_back and kind == .split and self.grid.split_request_held.remove(grid_id);
        const prev = if (self.grid.grid_fonts.fetchRemove(grid_id)) |kv| kv.value else null;
        if (give_back) self.sendFontRequest(grid_id, grid_mod.grid_font.clearRequest(kind, prev, held));
        const gf = prev orelse return;
        self.releaseFontSlot(gf.font_id);
        _ = self.grid.grid_metrics.remove(grid_id);
        self.publishGridFontLocked(grid_id, null);
    }

    pub fn applyWindowFontLocked(self: *Core, a: rpc_session.WindowFontAnswer) void {
        const grid_id = self.gridForWin(a.win) orelse return;
        if (!a.valid) return;
        // Queries are sent only when perGridFontsEnabled(), which requires
        // every font callback; the unwraps below rely on it.
        std.debug.assert(self.perGridFontsEnabled());
        // A grid id reused by another window does not inherit its font.
        if (self.grid.grid_fonts.get(grid_id)) |p| {
            if (p.win_id != a.win) self.clearGridFontLocked(grid_id, false);
        }
        const kind = self.windowKind(grid_id);
        const mode = kind.fontMode(a.guifont != null or a.zonvie_scale != null, a.neovide_scale != null) orelse {
            self.clearGridFontLocked(grid_id, true);
            return;
        };
        var arena_buf: [4096]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&arena_buf);
        const guifont_key: []const u8 = if (a.guifont) |raw|
            (redraw.resolveGuiFontList(fba.allocator(), raw) catch {
                self.clearGridFontLocked(grid_id, true); // unparseable = unset
                return;
            })
        else
            "";
        const scale: f32 = if (mode == .scale_view) font_slots.clampNeovideScale(a.neovide_scale.?) else @floatCast(a.zonvie_scale orelse 1.0);

        const prev = self.grid.grid_fonts.get(grid_id);
        const acq = self.font_slots.acquire(guifont_key, scale) catch |e| {
            self.log.write("per-grid font: no slot for win={d}: {any}\n", .{ a.win, e });
            return;
        };
        if (acq.needs_load) {
            var w: u32 = 0;
            var h: u32 = 0;
            const ok = self.cb.on_font_slot_load.?(self.ctx, acq.font_id, guifont_key.ptr, guifont_key.len, scale, &w, &h);
            if (ok == 0 or w == 0 or h == 0) {
                // The previous font (or the global one) stays; no resize.
                self.log.write("per-grid font: load failed win={d} font='{s}' scale={d}\n", .{ a.win, guifont_key, scale });
                // A load that returned 0 left the frontend no face to release.
                if (self.font_slots.release(acq.font_id) and ok != 0) self.cb.on_font_slot_release.?(self.ctx, acq.font_id);
                return;
            }
            self.font_slots.markLoaded(acq.font_id, w, h);
            // The id may have named another font or size: its glyph, shape
            // and cluster entries are stale. Atlas cells are reached only
            // through these caches, so the atlas is left alone.
            self.resetGlyphCacheFlags();
            self.resetShapeCache();
        }
        if (prev) |old| self.releaseFontSlot(old.font_id);
        const slot = self.font_slots.slot(acq.font_id);
        const margins = self.grid.getViewportMargins(grid_id);
        const p = grid_mod.grid_font.plan(.{
            .kind = kind,
            .mode = mode,
            .win_id = a.win,
            .font_id = acq.font_id,
            .cell_w_px = slot.cell_w_px,
            .cell_h_px = slot.cell_h_px,
            .global_w_px = @max(1, self.cell_w_px),
            .global_h_px = @max(1, self.cell_h_px),
            .prev = prev,
            .logical = gridCells(self.grid.sub_grids.getPtr(grid_id)),
            .win_frame = self.grid.win_frames.get(grid_id),
            .margin_rows = margins.top + margins.bottom,
        });
        self.grid.grid_fonts.put(self.alloc, grid_id, p.font) catch {
            // The reference just taken is not recorded anywhere; drop it.
            self.releaseFontSlot(p.font.font_id);
            return;
        };
        self.sendFontRequest(grid_id, p.request);
        if (p.hold_request) self.grid.split_request_held.put(self.alloc, grid_id, {}) catch |e| {
            // Lost only on OOM: give-back still sends 0x0 in resize mode, but an
            // external move will not release the request.
            self.log.write("per-grid font: held request not recorded grid={d}: {any}\n", .{ grid_id, e });
        };
        self.grid.setGridMetricsPx(grid_id, p.font.cell_w_px, p.font.cell_h_px) catch {};
        if (grid_mod.grid_font.differs(prev, p.font)) self.publishGridFontLocked(grid_id, p.font);
    }

    fn gridCells(sg: ?*const grid_mod.GridBuf) grid_mod.WinFrame {
        const g = sg orelse return .{ .rows = 1, .cols = 1 };
        return .{ .rows = g.rows, .cols = g.cols };
    }

    /// Release the slots of grids destroyed during the batch. Caller holds grid_mu.
    pub fn drainFontReleasesLocked(self: *Core) void {
        for (self.grid.font_releases_pending.items) |id| self.releaseFontSlot(id);
        self.grid.font_releases_pending.clearRetainingCapacity();
    }

    /// Decide what each grid_resize of a font grid meant
    /// (grid_font.resizeMeaning) and act on it: a split whose frame moved
    /// re-reads its font; an external window Neovim resized itself takes
    /// that size as its frame, so the frontend frames the OS window to it.
    /// Runs before the flush that draws the new sizes (on_grid_font fires
    /// here; the frontends apply it at that flush's commit), and again after
    /// the batch for one with no flush.
    /// Caller holds grid_mu.
    /// Turn the shader cell inputs on or off. grid_mu held. Off drops the
    /// stamps recorded for the flush in flight; either way the next flush
    /// finds every text plane new and resends it all, since a frontend that
    /// turns them on starts its texture empty.
    /// `flags` are the frontend's (the config chain's); the inputs read by
    /// the defined chains that were used are enabled on top of them.
    pub fn setShaderInputsEnabledLocked(self: *Core, flags: u32) void {
        std.debug.assert(flags & ~(c_api.SHADER_INPUT_CELL_AGE | c_api.SHADER_INPUT_CELL_TEXT) == 0);
        self.shader_default_input_flags = flags;
        self.shader_input_resets += 1;
        self.shader_registry_mu.lockUncancelable(clock.io());
        const registry_flags = self.shader_registry.inputFlags();
        self.shader_registry_mu.unlock(clock.io());
        const effective = flags | registry_flags;
        const age = effective & c_api.SHADER_INPUT_CELL_AGE != 0;
        self.grid.shader_inputs_enabled = age;
        self.grid.cell_text_enabled = effective & c_api.SHADER_INPUT_CELL_TEXT != 0;
        if (!age) self.grid.resetCellStamps();
        self.cell_text_plane_sig.clearRetainingCapacity();
    }

    /// grid_mu held, shader_registry_mu not. The ZONVIE_SHADER_INPUT_* the
    /// core produces now.
    fn enabledShaderInputsLocked(self: *const Core) u32 {
        var flags: u32 = 0;
        if (self.grid.shader_inputs_enabled) flags |= c_api.SHADER_INPUT_CELL_AGE;
        if (self.grid.cell_text_enabled) flags |= c_api.SHADER_INPUT_CELL_TEXT;
        return flags;
    }

    /// grid_mu held, shader_registry_mu not. After the registry's chains, or
    /// which of them were used, changed: re-derive the enabled inputs (the frontend's flags ORed with
    /// the registry's) when they differ, which makes the next flush resend
    /// every row (setShaderInputsEnabledLocked). Returns whether an input
    /// that was off is now on; the caller then runs that flush
    /// (flushForShaderInputs) once it holds no lock, since with nothing
    /// changing on screen Neovim sends no redraw to carry it.
    fn refreshShaderInputsLocked(self: *Core) bool {
        const before = self.enabledShaderInputsLocked();
        self.shader_registry_mu.lockUncancelable(clock.io());
        const after = self.shader_default_input_flags | self.shader_registry.inputFlags();
        self.shader_registry_mu.unlock(clock.io());
        if (after == before) return false;
        self.setShaderInputsEnabledLocked(self.shader_default_input_flags);
        return after & ~before != 0;
    }

    /// RPC thread, no lock held. One flush, which carries the full resend
    /// refreshShaderInputsLocked scheduled. Before attach the first redraw
    /// carries it.
    fn flushForShaderInputs(self: *Core) void {
        if (!self.ui_attached.load(.seq_cst)) return;
        self.lockGridAsRedrawOwner();
        defer self.unlockGridAsRedrawOwner();
        var fctx = flush.FlushCtx{ .core = self };
        flush.FlushCtx.onFlush(&fctx, self.grid.rows, self.grid.cols) catch |reason| {
            if (Core.isHardRenderFailure(reason)) self.failHardRender(reason);
        };
    }

    pub fn settleFontGridResizesLocked(self: *Core) void {
        defer self.grid.font_grids_resized.clearRetainingCapacity();
        for (self.grid.font_grids_resized.items) |grid_id| {
            const gf = self.grid.grid_fonts.getPtr(grid_id) orelse continue;
            const sg = self.grid.sub_grids.getPtr(grid_id) orelse continue;
            const size: grid_mod.WinFrame = .{ .rows = sg.rows, .cols = sg.cols };
            const m = if (self.grid.split_request_held.contains(grid_id)) self.grid.getViewportMargins(grid_id) else grid_mod.ViewportMargins{};
            var meaning = grid_mod.grid_font.resizeMeaning(self.windowKind(grid_id), gf.*, size, m.top + m.bottom);
            if (meaning == .os_answer) {
                gf.os_answer_pending = false;
                // Neovim emits one grid_resize per screen update, with the
                // size the window ended at: the request's, or one it chose
                // itself (a WinResized autocmd's `:resize`, a clamp). That
                // size is the window's unless a newer request is out, whose
                // own answer follows.
                meaning = if (!std.meta.eql(size, gf.req.?) and !self.osResizeOutstanding(grid_id, size.rows, size.cols)) .adopt else .none;
            }
            switch (meaning) {
                .none, .os_answer => {},
                .requery => self.grid.wantFontQuery(gf.win_id),
                .adopt => if (grid_mod.grid_font.adoptSize(gf, size, self.cell_w_px, self.cell_h_px))
                    self.publishGridFontLocked(grid_id, gf.*),
            }
        }
    }

    /// The global font or cell size changed: every font grid's frame px moved
    /// and every slot derived from the global font is stale. Caller holds grid_mu.
    pub fn noteGlobalCellChangeLocked(self: *Core) void {
        if (self.grid.grid_fonts.count() == 0) return;
        self.font_slots.bumpGlobalGen();
        var it = self.grid.grid_fonts.valueIterator();
        while (it.next()) |gf| {
            self.grid.wantFontQuery(gf.win_id);
            if (std.mem.indexOfScalar(i64, self.font_query_forced.items, gf.win_id) == null)
                self.font_query_forced.append(self.alloc, gf.win_id) catch {};
        }
    }

    pub fn gridForWin(self: *const Core, win: i64) ?i64 {
        var it = self.grid.grid_win_ids.iterator();
        while (it.next()) |e| if (e.value_ptr.* == win) return e.key_ptr.*;
        return null;
    }

    /// Set a global option value in Neovim via nvim_set_option_value.
    /// Used e.g. to sync the effective `guifont` back to Neovim so `:set
    /// guifont?` reports what the frontend is actually rendering.
    pub fn requestSetOptionValue(self: *Core, name: []const u8, value: []const u8) !void {
        const id = self.nextMsgId();
        var buf: rpc.Buf = .empty;
        defer buf.deinit(self.alloc);

        try self.sendRequestHeader(&buf, id, "nvim_set_option_value");

        // nvim_set_option_value(name, value, opts{}) — empty opts applies globally.
        try rpc.packArray(&buf, self.alloc, 3);
        try rpc.packStr(&buf, self.alloc, name);
        try rpc.packStr(&buf, self.alloc, value);
        try rpc.packMap(&buf, self.alloc, 0);

        try self.sendRaw(buf.items);

        self.log.write("rpc send: nvim_set_option_value {s}='{s}' (id={d})\n", .{ name, value, id });
    }

    /// Execute Lua code in Neovim via nvim_exec_lua.
    pub fn requestExecLua(self: *Core, lua_code: []const u8) !void {
        const id = self.nextMsgId();
        var buf: rpc.Buf = .empty;
        defer buf.deinit(self.alloc);

        try self.sendRequestHeader(&buf, id, "nvim_exec_lua");

        // nvim_exec_lua(code, args) - args is an empty array
        try rpc.packArray(&buf, self.alloc, 2);
        try rpc.packStr(&buf, self.alloc, lua_code);
        try rpc.packArray(&buf, self.alloc, 0); // empty args

        try self.sendRaw(buf.items);

        self.log.write("rpc send: nvim_exec_lua (id={d})\n", .{id});
    }

    /// Create message split window in Neovim via Lua.
    /// This creates a real Neovim split window that the user can interact with.
    /// Based on noice.nvim/nui.nvim patterns for state management.
    /// enter=true: focus moves to split (for regular messages)
    /// enter=false: focus stays in current window (for confirm dialogs)
    /// Show (or update) the message split. Modelled on noice.nvim's
    /// `NuiView:show()` (`view/nui.lua:274-289`): mounting and rendering are
    /// independent, so a second message updates the existing split instead of
    /// being dropped, and stale handles are repaired rather than trusted
    /// (`view/nui.lua:249-272`).
    ///
    /// There is deliberately no `BufLeave` auto-close. noice attaches that to
    /// popups but not to splits (`config/views.lua:99-106` vs `:73-86`): a
    /// split you are meant to enter must survive being left.
    ///
    /// `return_prompt` is answered by the caller at the event layer, so this
    /// no longer feeds a second `<CR>` of its own.
    ///
    /// `timeout_ms` of 0 means the split stays until dismissed. Otherwise the
    /// timer is restarted on every show and stopped on close, mirroring
    /// noice's `NuiView:autohide()` (`view/nui.lua:24-35`, called at the end of
    /// `show()`); noice applies it to splits as well as popups.
    pub fn createMessageSplit(
        self: *Core,
        content: []const u8,
        line_count: u32,
        enter: bool,
        timeout_ms: u32,
    ) !void {
        // Overflow here surfaces as error.NoSpaceLeft, which callers only log,
        // so the split would silently stop appearing. Keep generous headroom.
        var lua_buf: [split_lua_buf_len]u8 = undefined;
        const lua_code = try buildSplitLua(&lua_buf, line_count, enter, timeout_ms);

        try self.requestExecLuaWithArg(lua_code, content);
        self.log.write("rpc send: createMessageSplit (lines={d}, height={d}, enter={any}, timeout_ms={d})\n", .{ line_count, splitHeight(line_count), enter, timeout_ms });
    }

    /// Buffer size `buildSplitLua` is written against. Exposed so a test can
    /// check the template still fits with headroom rather than discovering
    /// error.NoSpaceLeft in production, where it is only logged. 16 KiB:
    /// the template grew past half of 8 KiB when the enter/leave timer
    /// autocmds were added, and the headroom test demands ≥2x slack.
    pub const split_lua_buf_len = 16384;

    /// Window height for the split: at least one line, at most 20.
    pub fn splitHeight(line_count: u32) u32 {
        return @max(1, @min(line_count, 20));
    }

    /// Render the split-view Lua into `buf`. Pure: no Core, no I/O, so the
    /// generated program can be asserted on directly. Everything the split
    /// does — whether it takes focus, whether it auto-hides, how it closes —
    /// is decided by this text, and previously nothing checked it.
    ///
    /// Keep explanation in Zig comments like this one rather than inside the
    /// `\\` literal: comments in there are RPC payload, re-sent and re-lexed
    /// on every split, and they spend the buffer budget below.
    ///
    /// Two QuitPre limits are accepted rather than worked around, both from
    /// its own semantics (measured against nvim 0.12.2):
    ///   * QuitPre fires before the can-quit check, so a `:q` that then
    ///     aborts (E37, no write since last change) has still closed the
    ///     split. Declining would mean predicting the abort, and guessing
    ///     from 'modified' gets `:q!` wrong in the direction that strands
    ///     the split as the session's last window.
    ///   * `:close` and `:tabclose` do not fire QuitPre at all, so they can
    ///     still leave the split as the last window. Not a lock: `:q` there
    ///     takes the `cur == state.win` branch and Neovim exits normally.
    /// Nothing user-controlled is interpolated into the program below: only
    /// integers and two literal booleans. The message text travels as a
    /// msgpack argument, never as source. Keep it that way — a formatted
    /// string here would need Lua-literal escaping to stay injection-safe.
    pub fn buildSplitLua(
        buf: []u8,
        line_count: u32,
        enter: bool,
        timeout_ms: u32,
    ) ![]const u8 {
        const height = splitHeight(line_count);
        const enter_str = if (enter) "true" else "false";
        return std.fmt.bufPrint(buf,
            \\local content = ...
            \\local height = {d}
            \\local enter = {s}
            \\local timeout = {d}
            \\local uv = vim.uv or vim.loop
            \\local function show()
            \\  local state = _G._zonvie_msg_split or {{}}
            \\  _G._zonvie_msg_split = state
            \\  -- Repair stale handles instead of trusting them.
            \\  if state.buf and not vim.api.nvim_buf_is_valid(state.buf) then state.buf = nil end
            \\  if state.win and not vim.api.nvim_win_is_valid(state.win) then state.win = nil end
            \\  local function stop_timer()
            \\    -- Bumping the generation invalidates any close that
            \\    -- schedule_wrap has already queued: stopping the handle
            \\    -- cannot retract an entry that is waiting to drain.
            \\    state.gen = (state.gen or 0) + 1
            \\    if state.timer then
            \\      state.timer:stop()
            \\      if not state.timer:is_closing() then state.timer:close() end
            \\      state.timer = nil
            \\    end
            \\  end
            \\  local function close()
            \\    stop_timer()
            \\    if state.win and vim.api.nvim_win_is_valid(state.win) then
            \\      pcall(vim.api.nvim_win_close, state.win, true)
            \\    end
            \\    state.win = nil
            \\  end
            \\  state.close = close
            \\  state.timeout = timeout
            \\  local function arm_timer()
            \\    stop_timer()
            \\    if state.timeout > 0 then
            \\      local gen = state.gen
            \\      state.timer = uv.new_timer()
            \\      state.timer:start(state.timeout, 0, vim.schedule_wrap(function()
            \\        if state.gen == gen then state.close() end
            \\      end))
            \\    end
            \\  end
            \\  if not state.buf then
            \\    local ok, buf = pcall(vim.api.nvim_create_buf, false, true)
            \\    if not ok then return end
            \\    state.buf = buf
            \\    pcall(function()
            \\      vim.bo[buf].buftype = 'nofile'
            \\      vim.bo[buf].bufhidden = 'hide'
            \\      vim.bo[buf].buflisted = false
            \\    end)
            \\  end
            \\  -- A window that no longer shows our buffer is not ours to
            \\  -- reuse: the buffer was wiped (`:bd!`), or the user opened a
            \\  -- file in the split. Forget it and mount a fresh split rather
            \\  -- than seating our buffer back into it — re-seating would
            \\  -- hijack the user's window, and the keymaps and pause
            \\  -- autocmds only get registered on the mount path, so the
            \\  -- result would be a split that `q` and `<Esc>` cannot close.
            \\  if state.win and vim.api.nvim_win_get_buf(state.win) ~= state.buf then
            \\    state.win = nil
            \\  end
            \\  local lines = vim.split((content:gsub('\r', '')), '\n')
            \\  -- Always re-render: content is independent of mount state.
            \\  vim.bo[state.buf].modifiable = true
            \\  pcall(vim.api.nvim_buf_set_lines, state.buf, 0, -1, false, lines)
            \\  vim.bo[state.buf].modifiable = false
            \\  if not state.win then
            \\    local ok, win = pcall(vim.api.nvim_open_win, state.buf, enter, {{
            \\      split = 'below',
            \\      height = height,
            \\    }})
            \\    if not ok then return end
            \\    state.win = win
            \\    pcall(function() vim.wo[win].wrap = true end)
            \\    for _, key in ipairs({{ 'q', '<Esc>' }}) do
            \\      vim.keymap.set('n', key, function() state.close() end,
            \\        {{ buffer = state.buf, silent = true, nowait = true }})
            \\    end
            \\    local grp = vim.api.nvim_create_augroup('ZonvieMsgSplit', {{ clear = true }})
            \\    vim.api.nvim_create_autocmd('WinClosed', {{
            \\      group = grp, pattern = tostring(win), once = true,
            \\      -- Closing the split while the cursor is inside fires
            \\      -- BufLeave first, which re-arms a fresh timer. Nothing
            \\      -- would ever close that handle: measured with uv.walk, one
            \\      -- libuv timer leaked per split close. (The generation token
            \\      -- already stops the orphan from closing a later split, so
            \\      -- this is a handle-leak fix, not a correctness one.)
            \\      callback = function() stop_timer() state.win = nil end,
            \\    }})
            \\    -- Zonvie addition (noice has no equivalent): the split must
            \\    -- not be what keeps Neovim alive. On the last real window,
            \\    -- close it first so `:q` still quits.
            \\    vim.api.nvim_create_autocmd('QuitPre', {{
            \\      group = grp,
            \\      callback = function()
            \\        if not (state.win and vim.api.nvim_win_is_valid(state.win)) then return end
            \\        local cur = vim.api.nvim_get_current_win()
            \\        -- Quitting the split itself: Neovim is already closing
            \\        -- that window, so let it, and let WinClosed sync the
            \\        -- state. Defensive — on 0.12.2 closing it here is
            \\        -- tolerated (the quit simply aborts), but nothing in the
            \\        -- API promises that.
            \\        if cur == state.win then return end
            \\        -- Quitting a float never ends the session, and floats are
            \\        -- not counted below, so acting on one would close the
            \\        -- split spuriously — dismissing an LSP hover with `:q`
            \\        -- took the split with it. Checked before every close
            \\        -- decision, including the alone-in-its-tabpage one.
            \\        if vim.api.nvim_win_get_config(cur).relative ~= '' then return end
            \\        -- Count the real windows sharing the SPLIT's tabpage,
            \\        -- which is not necessarily the quitting one.
            \\        local split_tab = vim.api.nvim_win_get_tabpage(state.win)
            \\        local others = 0
            \\        for _, w in ipairs(vim.api.nvim_tabpage_list_wins(split_tab)) do
            \\          if w ~= state.win and vim.api.nvim_win_get_config(w).relative == '' then
            \\            others = others + 1
            \\          end
            \\        end
            \\        -- The split is alone in its tabpage, so it can never be
            \\        -- what the user wants to keep — but only act when THIS
            \\        -- quit would actually leave it as the session's last
            \\        -- window: the quitting window must be the last real one
            \\        -- in its own tabpage, and that tabpage the last besides
            \\        -- the split's. Closing unconditionally instead destroyed
            \\        -- a whole tabpage on a `:q` that left windows behind;
            \\        -- guarding on the tabpage match instead let `:q` in the
            \\        -- last other tab leave the split as the only window.
            \\        if others == 0 then
            \\          local cur_tab = vim.api.nvim_get_current_tabpage()
            \\          local cur_others = 0
            \\          for _, w in ipairs(vim.api.nvim_tabpage_list_wins(cur_tab)) do
            \\            if w ~= cur and vim.api.nvim_win_get_config(w).relative == '' then
            \\              cur_others = cur_others + 1
            \\            end
            \\          end
            \\          if cur_others == 0 and #vim.api.nvim_list_tabpages() <= 2 then state.close() end
            \\          return
            \\        end
            \\        -- Beyond that the split only matters to a quit in its own
            \\        -- tabpage: the count above is per-tabpage, so acting on a
            \\        -- `:q` elsewhere would close a split it never needed to.
            \\        if split_tab ~= vim.api.nvim_get_current_tabpage() then return end
            \\        if others <= 1 then state.close() end
            \\      end,
            \\    }})
            \\    -- The cursor entering the split pauses the auto-hide
            \\    -- countdown (the user is reading it); leaving re-arms the
            \\    -- full timeout. This BufLeave only re-arms a timer — it
            \\    -- never closes the window.
            \\    vim.api.nvim_create_autocmd('BufEnter', {{
            \\      group = grp, buffer = state.buf,
            \\      callback = function() stop_timer() end,
            \\    }})
            \\    vim.api.nvim_create_autocmd('BufLeave', {{
            \\      group = grp, buffer = state.buf,
            \\      callback = function() arm_timer() end,
            \\    }})
            \\  else
            \\    pcall(vim.api.nvim_win_set_height, state.win, height)
            \\  end
            \\  if state.win and vim.api.nvim_win_is_valid(state.win) then
            \\    pcall(vim.api.nvim_win_set_cursor, state.win, {{ 1, 0 }})
            \\    -- enter applies on EVERY show, not just the mount:
            \\    -- nvim_open_win only takes focus when it creates the
            \\    -- window, so a re-show into a live split must move the
            \\    -- cursor itself. Runs before the arming decision below so
            \\    -- the pause logic sees the final cursor location.
            \\    if enter and vim.api.nvim_get_current_win() ~= state.win then
            \\      pcall(vim.api.nvim_set_current_win, state.win)
            \\    end
            \\  end
            \\  -- Restart the auto-hide timer on every show, unless the
            \\  -- cursor currently sits inside the split — the user is
            \\  -- reading it, so the countdown stays paused until they leave.
            \\  if state.win and vim.api.nvim_get_current_win() == state.win then
            \\    stop_timer()
            \\  else
            \\    arm_timer()
            \\  end
            \\end
            \\vim.schedule(show)
        , .{ height, enter_str, timeout_ms });
    }

    /// Execute Lua code in Neovim via nvim_exec_lua with a string argument.
    fn requestExecLuaWithArg(self: *Core, lua_code: []const u8, arg: []const u8) !void {
        const id = self.nextMsgId();
        var buf: rpc.Buf = .empty;
        defer buf.deinit(self.alloc);

        try self.sendRequestHeader(&buf, id, "nvim_exec_lua");

        // nvim_exec_lua(code, args) - args is array with one string
        try rpc.packArray(&buf, self.alloc, 2);
        try rpc.packStr(&buf, self.alloc, lua_code);
        try rpc.packArray(&buf, self.alloc, 1);
        try rpc.packStr(&buf, self.alloc, arg);

        try self.sendRaw(buf.items);

        self.log.write("rpc send: nvim_exec_lua with arg (id={d})\n", .{id});
    }

    // --- IME preedit via inline virt_text extmark --------------------------
    //
    // These run on the frontend UI thread from the platform IME composition
    // callbacks (macOS setMarkedText / Windows WM_IME_COMPOSITION), the same
    // thread that already calls sendInput, so sendRaw is safe to use here.

    /// Define the preedit highlight groups once. `default = true` lets a user
    /// colorscheme override them. ZonviePreedit is the normal (unconverted)
    /// clause; ZonviePreeditTarget marks the clause currently being converted
    /// (the IME's focused/selected clause), drawn with a bold double underline
    /// plus a lightened selection background (Visual blended toward Normal) so
    /// the converting clause stands out.
    fn ensurePreeditSetup(self: *Core) void {
        if (self.preedit_setup_done.load(.monotonic)) return;
        self.preedit_setup_done.store(true, .monotonic);
        self.requestExecLua(
            \\vim.api.nvim_set_hl(0, "ZonviePreedit", { underline = true, default = true })
            \\local function rgb(c) return math.floor(c / 65536) % 256, math.floor(c / 256) % 256, c % 256 end
            \\local function blend(c1, c2, t)
            \\  local r1, g1, b1 = rgb(c1)
            \\  local r2, g2, b2 = rgb(c2)
            \\  return math.floor(r1 * t + r2 * (1 - t) + 0.5) * 65536
            \\    + math.floor(g1 * t + g2 * (1 - t) + 0.5) * 256
            \\    + math.floor(b1 * t + b2 * (1 - t) + 0.5)
            \\end
            \\local hl = { underdouble = true, bold = true, default = true }
            \\local ok_v, vis = pcall(vim.api.nvim_get_hl, 0, { name = "Visual", link = false })
            \\local visbg = ok_v and vis.bg or nil
            \\if visbg then
            \\  -- Lighten the selection color toward the editor background. When
            \\  -- Normal has no explicit bg (transparent setups), fall back to
            \\  -- black/white per &background so a color is still produced.
            \\  local ok_n, nor = pcall(vim.api.nvim_get_hl, 0, { name = "Normal", link = false })
            \\  local base = (vim.o.background == "light") and 0xffffff or 0x000000
            \\  local norbg = (ok_n and nor.bg) or base
            \\  hl.bg = string.format("#%06x", blend(visbg, norbg, 0.5))
            \\end
            \\vim.api.nvim_set_hl(0, "ZonviePreeditTarget", hl)
        ) catch {};
    }

    /// Delete the inline preedit extmark from the buffer it was last placed in
    /// (recorded in vim.g.zonvie_preedit_buf), so a buffer/focus change during
    /// composition cannot leave a stale extmark behind.
    fn clearPreeditExtmark(self: *Core) void {
        self.requestExecLua(
            \\local ns = vim.api.nvim_create_namespace("zonvie_preedit")
            \\local b = vim.g.zonvie_preedit_buf
            \\if b and vim.api.nvim_buf_is_valid(b) then
            \\  vim.api.nvim_buf_clear_namespace(b, ns, 0, -1)
            \\end
            \\vim.g.zonvie_preedit_buf = nil
        ) catch {};
    }

    /// Set/update the IME preedit display as an inline virt_text extmark at the
    /// cursor. Returns true when the preedit was placed via extmark (the
    /// frontend should hide its overlay); false when the frontend should draw
    /// the preedit itself — extmark mode disabled, or not in an insert/replace
    /// mode where an inline buffer extmark makes sense (cmdline, terminal, ...).
    ///
    /// target_start/target_end are UTF-8 byte offsets into `text` marking the
    /// clause currently being converted (the IME's focused clause), highlighted
    /// with ZonviePreeditTarget. When target_start >= target_end the whole
    /// preedit uses the normal ZonviePreedit group.
    pub fn setPreedit(self: *Core, text: []const u8, target_start: usize, target_end: usize) bool {
        if (self.msg_config.input.ime_preedit_mode != .extmark) return false;

        // Read the current mode under grid_mu, but keep the critical section
        // tiny: never send RPC (alloc + write-queue lock + possible blocking
        // write) while holding grid_mu, which is shared with the redraw thread.
        var editing = false;
        {
            self.grid_mu.lockUncancelable(clock.io());
            defer self.grid_mu.unlock(clock.io());
            const mode = std.mem.sliceTo(&self.grid.current_mode_name, 0);
            editing = std.mem.startsWith(u8, mode, "insert") or
                std.mem.startsWith(u8, mode, "replace");
        }

        if (!editing) {
            // Outside insert/replace (cmdline, terminal, ...): the frontend
            // draws the overlay. Drop any stale extmark from a previous
            // insert-mode composition first (RPC sent here, outside grid_mu).
            if (self.preedit_visible.load(.monotonic)) {
                self.clearPreeditExtmark();
                self.preedit_visible.store(false, .monotonic);
            }
            return false;
        }

        self.ensurePreeditSetup();

        if (text.len == 0) {
            self.clearPreedit();
            return true;
        }

        // Re-place the extmark at the cursor on every composition update. The
        // previous preedit (possibly in another buffer) is cleared first via
        // the buffer recorded in vim.g.zonvie_preedit_buf, so a buffer/focus
        // change mid-composition can't leave a stale extmark behind. The Lua
        // splits the preedit into normal/target/normal chunks so the
        // converting clause is visually distinct.
        const id = self.nextMsgId();
        var buf: rpc.Buf = .empty;
        defer buf.deinit(self.alloc);
        self.sendRequestHeader(&buf, id, "nvim_exec_lua") catch return false;
        rpc.packArray(&buf, self.alloc, 2) catch return false; // [code, args]
        rpc.packStr(&buf, self.alloc,
            \\local text, ts, te = ...
            \\local ns = vim.api.nvim_create_namespace("zonvie_preedit")
            \\local buf = vim.api.nvim_get_current_buf()
            \\local prev = vim.g.zonvie_preedit_buf
            \\if prev and prev ~= buf and vim.api.nvim_buf_is_valid(prev) then
            \\  vim.api.nvim_buf_clear_namespace(prev, ns, 0, -1)
            \\end
            \\vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
            \\vim.g.zonvie_preedit_buf = buf
            \\local pos = vim.api.nvim_win_get_cursor(0)
            \\local chunks
            \\if ts < te and te <= #text then
            \\  chunks = {}
            \\  if ts > 0 then chunks[#chunks + 1] = { text:sub(1, ts), "ZonviePreedit" } end
            \\  chunks[#chunks + 1] = { text:sub(ts + 1, te), "ZonviePreeditTarget" }
            \\  if te < #text then chunks[#chunks + 1] = { text:sub(te + 1), "ZonviePreedit" } end
            \\else
            \\  chunks = { { text, "ZonviePreedit" } }
            \\end
            \\pcall(vim.api.nvim_buf_set_extmark, buf, ns, pos[1] - 1, pos[2], {
            \\  virt_text = chunks,
            \\  virt_text_pos = "inline",
            \\  right_gravity = false,
            \\})
        ) catch return false;
        rpc.packArray(&buf, self.alloc, 3) catch return false; // args: text, ts, te
        rpc.packStr(&buf, self.alloc, text) catch return false;
        rpc.packInt(&buf, self.alloc, @intCast(target_start)) catch return false;
        rpc.packInt(&buf, self.alloc, @intCast(target_end)) catch return false;
        self.sendRaw(buf.items) catch return false;

        self.preedit_visible.store(true, .monotonic);
        return true;
    }

    /// Clear the inline preedit extmark (called on commit or cancel).
    pub fn clearPreedit(self: *Core) void {
        if (!self.preedit_visible.load(.monotonic)) return;
        self.clearPreeditExtmark();
        self.preedit_visible.store(false, .monotonic);
    }

    /// Scroll view to specified line number (1-based) via nvim_exec_lua.
    /// If use_bottom is true, positions the line at the bottom (zb), otherwise at the top (zt).
    fn requestScrollToLine(self: *Core, grid_id: i64, line: i64, use_bottom: bool) !void {
        const id = self.nextMsgId();
        var buf: rpc.Buf = .empty;
        defer buf.deinit(self.alloc);

        try self.sendRequestHeader(&buf, id, "nvim_exec_lua");

        // Resolve grid_id -> Neovim winid, exactly as requestPageScroll does:
        // a drag on one window's scrollbar must move THAT window, and this ran
        // on the current one, so dragging the main window's knob scrolled an
        // external window whenever the cursor was in it.
        const winid: i64 = blk: {
            self.grid_mu.lockUncancelable(clock.io());
            defer self.grid_mu.unlock(clock.io());
            break :blk self.grid.getWinId(grid_id) orelse 0;
        };

        // Lua code: args are passed as varargs.
        // Temporarily set scrolloff=0 to allow scrolling to the very end of
        // file; inside nvim_win_call `vim.wo` is the target window's.
        const lua_code =
            \\local line, use_bottom, winid = ...
            \\local win = winid > 0 and winid or vim.api.nvim_get_current_win()
            \\vim.api.nvim_win_call(win, function()
            \\  local so = vim.wo.scrolloff
            \\  vim.wo.scrolloff = 0
            \\  if use_bottom == 1 then
            \\    vim.cmd('keepjumps normal! ' .. line .. 'Gzb')
            \\  else
            \\    vim.cmd('keepjumps normal! ' .. line .. 'Gzt')
            \\  end
            \\  vim.wo.scrolloff = so
            \\end)
        ;

        // nvim_exec_lua(code, args) - args is array with two integers
        try rpc.packArray(&buf, self.alloc, 2);
        try rpc.packStr(&buf, self.alloc, lua_code);
        try rpc.packArray(&buf, self.alloc, 3);
        try rpc.packInt(&buf, self.alloc, line);
        try rpc.packInt(&buf, self.alloc, if (use_bottom) @as(i64, 1) else @as(i64, 0));
        try rpc.packInt(&buf, self.alloc, winid);

        try self.sendRaw(buf.items);

        self.log.write("rpc send: nvim_exec_lua scrollToLine (id={d}) line={d} bottom={any}\n", .{ id, line, use_bottom });
    }

    /// Lua for requestScrollToLeftcol; args (leftcol, winid).
    ///
    /// Neovim keeps the cursor in view, so a bare `leftcol` is undone on the
    /// next redraw whenever the cursor would be left outside it. The cursor
    /// is therefore moved first, by the rule Neovim's own horizontal wheel
    /// follows (mouse.c do_mousescroll_horiz, then leftcol_changed):
    ///   - when the cursor line ends left of the new view, to the longest
    ///     line the window shows;
    ///   - then to the nearest column of that line inside the new view,
    ///     'sidescrolloff' kept.
    /// A window under 'wrap' is left alone.
    pub const scroll_to_leftcol_lua =
        \\local col, winid = ...
        \\local win = winid > 0 and winid or vim.api.nvim_get_current_win()
        \\if not vim.api.nvim_win_is_valid(win) or vim.wo[win].wrap then return end
        \\vim.api.nvim_win_call(win, function()
        \\  local info = vim.fn.getwininfo(win)[1]
        \\  local textw = math.max(1, info.width - info.textoff)
        \\  local function len(l) return vim.fn.virtcol({ l, '$' }) - 1 end
        \\  local lnum = vim.fn.line('.')
        \\  if len(lnum) <= col then
        \\    local best = len(lnum)
        \\    for l = info.topline, info.botline do
        \\      local n = len(l)
        \\      if n > best then lnum, best = l, n end
        \\    end
        \\  end
        \\  local siso = math.min(vim.wo.sidescrolloff, math.floor((textw - 1) / 2))
        \\  local vc = vim.fn.virtcol('.')
        \\  vc = math.max(col + 1 + siso, math.min(col + textw - siso, vc))
        \\  if vim.fn.mode() == 't' then vim.cmd('stopinsert') end
        \\  vim.cmd('keepjumps normal! ' .. lnum .. 'G' .. vc .. '|')
        \\  vim.fn.winrestview({ leftcol = col })
        \\end)
    ;

    fn requestScrollToLeftcol(self: *Core, grid_id: i64, leftcol: i64) !void {
        const id = self.nextMsgId();
        var buf: rpc.Buf = .empty;
        defer buf.deinit(self.alloc);

        try self.sendRequestHeader(&buf, id, "nvim_exec_lua");

        // The dragged bar's window, not whichever holds the cursor.
        const winid: i64 = blk: {
            self.grid_mu.lockUncancelable(clock.io());
            defer self.grid_mu.unlock(clock.io());
            break :blk self.grid.getWinId(grid_id) orelse 0;
        };

        try rpc.packArray(&buf, self.alloc, 2);
        try rpc.packStr(&buf, self.alloc, scroll_to_leftcol_lua);
        try rpc.packArray(&buf, self.alloc, 2);
        try rpc.packInt(&buf, self.alloc, @max(0, leftcol));
        try rpc.packInt(&buf, self.alloc, winid);

        try self.sendRaw(buf.items);

        self.log.write("rpc send: nvim_exec_lua scrollToLeftcol (id={d}) grid={d} winid={d} leftcol={d}\n", .{ id, grid_id, winid, leftcol });
    }

    /// Send page scroll via nvim_exec_lua using winsaveview/winrestview API.
    /// Resolves grid_id to a Neovim winid and uses nvim_win_call for explicit
    /// window targeting. Uses winsaveview to preserve full view state (topfill,
    /// skipcol, etc.), modifies topline, and adjusts cursor only when it would
    /// fall outside the new visible range. Works for all buffer types including
    /// terminal buffers. No normal! or key mappings involved.
    fn requestPageScroll(self: *Core, grid_id: i64, forward: bool) !void {
        const id = self.nextMsgId();
        var buf: rpc.Buf = .empty;
        defer buf.deinit(self.alloc);

        try self.sendRequestHeader(&buf, id, "nvim_exec_lua");

        // Resolve grid_id -> Neovim winid (requires grid_mu)
        const winid: i64 = blk: {
            self.grid_mu.lockUncancelable(clock.io());
            defer self.grid_mu.unlock(clock.io());
            break :blk self.grid.getWinId(grid_id) orelse 0;
        };

        const lua_code =
            \\local fwd, winid = ...
            \\local win = winid > 0 and winid or vim.api.nvim_get_current_win()
            \\vim.api.nvim_win_call(win, function()
            \\  if vim.fn.mode() == 't' then
            \\    vim.cmd('stopinsert')
            \\  end
            \\  local view = vim.fn.winsaveview()
            \\  local h = vim.api.nvim_win_get_height(win)
            \\  local lc = vim.api.nvim_buf_line_count(vim.api.nvim_win_get_buf(win))
            \\  local amt = math.max(1, h - 2)
            \\  if fwd then
            \\    view.topline = math.min(lc, view.topline + amt)
            \\  else
            \\    view.topline = math.max(1, view.topline - amt)
            \\  end
            \\  local bot = math.min(lc, view.topline + h - 1)
            \\  if view.lnum < view.topline then
            \\    view.lnum = view.topline
            \\  elseif view.lnum > bot then
            \\    view.lnum = bot
            \\  end
            \\  vim.fn.winrestview(view)
            \\end)
        ;

        // nvim_exec_lua(code, args) - args: [forward, winid]
        try rpc.packArray(&buf, self.alloc, 2);
        try rpc.packStr(&buf, self.alloc, lua_code);
        try rpc.packArray(&buf, self.alloc, 2);
        try rpc.packBool(&buf, self.alloc, forward);
        try rpc.packInt(&buf, self.alloc, winid);

        try self.sendRaw(buf.items);

        self.log.write("rpc send: nvim_exec_lua pageScroll (id={d}) grid={d} winid={d} forward={any}\n", .{ id, grid_id, winid, forward });
    }

    /// Send nvim_input_mouse RPC for scroll events.
    ///
    /// A scroll is a mouse input whose button is always "wheel" and whose
    /// action is the direction, so it emitted the same six-element call as
    /// requestMouseInput with one field pinned. The argument order differs
    /// from that function's because the callers' does.
    fn requestMouseScroll(self: *Core, grid_id: i64, row: i32, col: i32, direction: []const u8, modifier: []const u8) !void {
        try self.requestMouseInput("wheel", direction, modifier, grid_id, row, col);
    }

    /// Send nvim_input_mouse RPC for button events (click, drag, release).
    /// nvim_input_mouse(button, action, modifier, grid, row, col)
    fn requestMouseInput(
        self: *Core,
        button: []const u8,
        action: []const u8,
        modifier: []const u8,
        grid_id: i64,
        row: i32,
        col: i32,
    ) !void {
        const id = self.nextMsgId();
        var buf: rpc.Buf = .empty;
        defer buf.deinit(self.alloc);

        try self.sendRequestHeader(&buf, id, "nvim_input_mouse");

        // nvim_input_mouse takes 6 arguments:
        // button: "left", "right", "middle", "x1", "x2"
        // action: "press", "drag", "release"
        // modifier: "" or combination like "SC" for shift+ctrl
        // grid: grid_id
        // row: row position
        // col: column position
        try rpc.packArray(&buf, self.alloc, 6);
        try rpc.packStr(&buf, self.alloc, button);
        try rpc.packStr(&buf, self.alloc, action);
        try rpc.packStr(&buf, self.alloc, modifier);
        try rpc.packInt(&buf, self.alloc, grid_id);
        try rpc.packInt(&buf, self.alloc, @as(i64, row));
        try rpc.packInt(&buf, self.alloc, @as(i64, col));

        try self.sendRaw(buf.items);

        // The modifier is quoted so an empty one is visible; the scroll path
        // logged it that way and folding into here must not lose it.
        self.log.write("rpc send: nvim_input_mouse (id={d}) {s} {s} mod=\"{s}\" grid={d} row={d} col={d}\n", .{ id, button, action, modifier, grid_id, row, col });
    }

    /// requestMouseInput for button "move", packed on the stack: motion is
    /// the most frequent mouse event, so its encoding allocates nothing.
    fn requestMouseMove(self: *Core, modifier: []const u8, grid_id: i64, row: i32, col: i32) !void {
        const id = self.nextMsgId();
        var storage: [256]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&storage);
        const a = fba.allocator();
        var buf: rpc.Buf = .empty;
        try buf.ensureTotalCapacityPrecise(a, storage.len);
        try packRequestHeader(&buf, a, id, "nvim_input_mouse");
        try rpc.packArray(&buf, a, 6);
        try rpc.packStr(&buf, a, "move");
        try rpc.packStr(&buf, a, ""); // action: ignored for "move"
        try rpc.packStr(&buf, a, modifier);
        try rpc.packInt(&buf, a, grid_id);
        try rpc.packInt(&buf, a, @as(i64, row));
        try rpc.packInt(&buf, a, @as(i64, col));
        try self.sendRaw(buf.items);
        if (self.log.cb != null) self.log.write("rpc send: nvim_input_mouse (id={d}) move mod=\"{s}\" grid={d} row={d} col={d}\n", .{ id, modifier, grid_id, row, col });
    }

    const FlushCtx = flush.FlushCtx;

    // --- Forwarding stubs for rpc_session.zig ---

    pub fn containsPasswordPrompt(data: []const u8) bool {
        return rpc_session.containsPasswordPrompt(data);
    }

    pub fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
        return rpc_session.eqlIgnoreCase(a, b);
    }

    pub fn logEnvHints(self: *Core) void {
        rpc_session.logEnvHints(self);
    }

    pub fn setGestureSmoothScroll(self: *Core, grid_id: i64, enable: bool) bool {
        return rpc_session.setGestureSmoothScroll(self, grid_id, enable);
    }

    pub fn handleRpcResponse(self: *Core, top: []mp.Value) void {
        rpc_session.handleRpcResponse(self, top);
    }

    pub fn handleRpcRequest(self: *Core, arena: std.mem.Allocator, top: []mp.Value) void {
        rpc_session.handleRpcRequest(self, arena, top);
    }

    pub fn handleClipboardGet(self: *Core, msgid: i64, params: mp.Value) void {
        rpc_session.handleClipboardGet(self, msgid, params);
    }

    pub fn handleClipboardSet(self: *Core, msgid: i64, params: mp.Value) void {
        rpc_session.handleClipboardSet(self, msgid, params);
    }

    pub fn sendRpcErrorResponse(self: *Core, msgid: i64, err_msg: []const u8) !void {
        return rpc_session.sendRpcErrorResponse(self, msgid, err_msg);
    }

    pub fn sendRpcBoolResponse(self: *Core, msgid: i64, value: bool) !void {
        return rpc_session.sendRpcBoolResponse(self, msgid, value);
    }

    pub fn sendClipboardGetResponse(self: *Core, msgid: i64, content: []const u8) !void {
        return rpc_session.sendClipboardGetResponse(self, msgid, content);
    }

    pub fn setupClipboard(self: *Core) void {
        rpc_session.setupClipboard(self);
    }

    pub fn handleRpcNotification(self: *Core, arena: std.mem.Allocator, top: []mp.Value) void {
        rpc_session.handleRpcNotification(self, arena, top);
    }

    // --- Forwarding stubs for flush.zig ---

    pub fn notifyCmdlineChanges(self: *Core) void {
        flush.notifyCmdlineChanges(self);
    }

    pub fn notifyTablineChanges(self: *Core) void {
        flush.notifyTablineChanges(self);
    }

    pub fn checkMsgShowThrottleTimeout(self: *Core) void {
        flush.checkMsgShowThrottleTimeout(self);
        flush.checkMsgAutoHideTimeout(self);
    }

    pub fn handleMsgGridScroll(self: *Core, direction: []const u8) void {
        flush.handleMsgGridScroll(self, direction);
    }

    pub fn processPendingMsgScroll(self: *Core) void {
        flush.processPendingMsgScroll(self);
    }

    fn runLoop(self: *Core) void {
        self.rpc_thread_id.store(@intCast(std.Thread.getCurrentId()), .release);
        defer self.rpc_thread_id.store(0, .release);
        rpc_session.runLoop(self);
    }
};

fn checkScrollLedgerResizeAllocationFailure(alloc: std.mem.Allocator) !void {
    var core = Core.initForTest(alloc);
    defer core.deinitForTest();
    // The main row ledger is allocated by GridBuf.resize, so a grid resize is
    // what can fail here.
    try core.grid.resize(2, 80);
    @memcpy(core.grid.main_buf.vertex_row_counts, &[_]usize{ 11, 22 });

    core.grid.resize(64, 80) catch |err| {
        // GridBuf.resize is transactional: a failed grow leaves the previous
        // ledger, not a half-built one.
        try std.testing.expectEqualSlices(
            usize,
            &.{ 11, 22 },
            core.grid.main_buf.vertex_row_counts,
        );
        try std.testing.expectEqual(@as(u32, 2), core.grid.rows);
        return err;
    };
}

test "main row ledger resize remains initialized on allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkScrollLedgerResizeAllocationFailure,
        .{},
    );
}

test "main row ledger structural changes cannot leave stale per-row counts" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    try core.grid.resize(3, 80);
    try std.testing.expectEqual(@as(usize, 3), core.grid.main_buf.vertex_row_counts.len);
    @memcpy(core.grid.main_buf.vertex_row_counts, &[_]usize{ 11, 22, 33 });
    core.grid.main_buf.surface_vertex_count = 66;
    core.flush_vertex_count_aggregate = 166;

    // A structural shrink reallocates the ledger, so no row keeps a count from
    // a different shape. The flush aggregate is rederived from the surviving
    // surface totals at the next syncVertexBudgetAggregate, so it is the
    // surface total that has to be reset here.
    try core.grid.resize(2, 80);
    try std.testing.expectEqual(@as(usize, 2), core.grid.main_buf.vertex_row_counts.len);
    try std.testing.expectEqualSlices(usize, &.{ 0, 0 }, core.grid.main_buf.vertex_row_counts);
    try std.testing.expectEqual(@as(usize, 0), core.grid.main_buf.surface_vertex_count);
    try std.testing.expect(core.grid.main_buf.vertex_row_ledger_valid);

    // invalidateMirroredFrameState zeroes the counts in place and removes the main
    // surface's contribution from the aggregate.
    core.grid.main_buf.vertex_row_counts[0] = 40;
    core.grid.main_buf.vertex_row_counts[1] = 26;
    core.grid.main_buf.surface_vertex_count = 66;
    core.flush_vertex_count_aggregate = 166;
    core.invalidateMirroredFrameState();
    try std.testing.expectEqualSlices(usize, &.{ 0, 0 }, core.grid.main_buf.vertex_row_counts);
    try std.testing.expectEqual(@as(usize, 0), core.grid.main_buf.surface_vertex_count);
    try std.testing.expectEqual(@as(usize, 100), core.flush_vertex_count_aggregate);

    // A sub-grid's ledger is reset on the same terms. Under ext_multigrid the
    // sub-grids hold every window while grid 1 is a container, so resetting the
    // main ledger alone left the real surfaces counting a frame that no longer
    // exists — and the abort path would then snapshot that stale count as the
    // accounting the committed frame owns.
    try core.grid.resizeGrid(2, 2, 80);
    try std.testing.expectEqual(@as(usize, 2), core.grid.sub_grids.getPtr(2).?.vertex_row_counts.len);
    const sub = core.grid.sub_grids.getPtr(2).?;
    sub.vertex_row_counts[0] = 7;
    sub.vertex_row_counts[1] = 9;
    sub.surface_vertex_count = 16;
    sub.vertex_row_ledger_valid = false;
    core.grid.subgrid_surface_vertex_count = 16;
    core.flush_vertex_count_aggregate = 116;

    core.invalidateMirroredFrameState();
    try std.testing.expectEqualSlices(usize, &.{ 0, 0 }, core.grid.sub_grids.getPtr(2).?.vertex_row_counts);
    try std.testing.expectEqual(@as(usize, 0), core.grid.sub_grids.getPtr(2).?.surface_vertex_count);
    try std.testing.expect(core.grid.sub_grids.getPtr(2).?.vertex_row_ledger_valid);
    try std.testing.expectEqual(@as(usize, 0), core.grid.subgrid_surface_vertex_count);
    try std.testing.expectEqual(@as(usize, 100), core.flush_vertex_count_aggregate);
}

const AtlasFailureTestState = struct {
    core: *Core,
    raster_calls: u32 = 0,
    upload_calls: u32 = 0,
    create_calls: u32 = 0,
    abort_upload: bool = false,
    abort_create: bool = false,
    abort_raster: bool = false,
    raster_miss: bool = false,
    last_error_code: u32 = 0,
    error_calls: u32 = 0,

    fn callbackError(ctx: ?*anyopaque, code: u32, component: [*]const u8, component_len: usize) callconv(.c) void {
        _ = component;
        _ = component_len;
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.last_error_code = code;
        self.error_calls += 1;
    }

    fn rasterize(
        ctx: ?*anyopaque,
        scalar: u32,
        style_flags: u32,
        out_bitmap: *c_api.GlyphBitmap,
    ) callconv(.c) c_int {
        _ = scalar;
        _ = style_flags;
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.raster_calls += 1;
        out_bitmap.* = .{
            .pixels = null,
            .width = 1,
            .height = 1,
            .pitch = 1,
            .bearing_x = 0,
            .bearing_y = 1,
            .advance_26_6 = 64,
            .ascent_px = 1,
            .descent_px = 0,
            .bytes_per_pixel = 1,
        };
        if (self.abort_raster) self.core.flush_aborted = true;
        return if (self.raster_miss) 0 else 1;
    }

    fn upload(
        ctx: ?*anyopaque,
        dest_x: u32,
        dest_y: u32,
        width: u32,
        height: u32,
        bitmap: *const c_api.GlyphBitmap,
    ) callconv(.c) void {
        _ = dest_x;
        _ = dest_y;
        _ = width;
        _ = height;
        _ = bitmap;
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.upload_calls += 1;
        if (self.abort_upload) self.core.flush_aborted = true;
    }

    fn create(ctx: ?*anyopaque, atlas_w: u32, atlas_h: u32) callconv(.c) void {
        _ = atlas_w;
        _ = atlas_h;
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.create_calls += 1;
        if (self.abort_create) self.core.flush_aborted = true;
    }
};

const AsciiPreloadTestState = struct {
    core: *Core,
    table_calls: u32 = 0,
    raster_calls: u32 = 0,
    scalar_calls: u32 = 0,
    upload_calls: u32 = 0,
    create_calls: u32 = 0,
    abort_table_after: u32 = 0,
    abort_raster_after: u32 = 0,
    by_id_miss: bool = false,

    fn getTable(
        ctx: ?*anyopaque,
        style_flags: u32,
        out_glyph_ids: [*]u32,
        out_x_advances: [*]i32,
        out_lig_triggers: [*]u8,
    ) callconv(.c) c_int {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.table_calls += 1;
        @memset(out_glyph_ids[0..128], 0);
        @memset(out_x_advances[0..128], 64);
        @memset(out_lig_triggers[0..128], 0);
        const style_index: u32 =
            @as(u32, if (style_flags & c_api.STYLE_BOLD != 0) 1 else 0) +
            @as(u32, if (style_flags & c_api.STYLE_ITALIC != 0) 2 else 0);
        out_glyph_ids['A'] = 100 + style_index;
        if (self.abort_table_after != 0 and self.table_calls == self.abort_table_after) {
            self.core.flush_aborted = true;
        }
        return 1;
    }

    fn rasterizeById(
        ctx: ?*anyopaque,
        glyph_id: u32,
        style_flags: u32,
        out_bitmap: *c_api.GlyphBitmap,
    ) callconv(.c) c_int {
        _ = glyph_id;
        _ = style_flags;
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.raster_calls += 1;
        out_bitmap.* = .{
            .pixels = null,
            .width = 1,
            .height = 1,
            .pitch = 1,
            .bearing_x = 0,
            .bearing_y = 1,
            .advance_26_6 = 64,
            .ascent_px = 1,
            .descent_px = 0,
            .bytes_per_pixel = 1,
        };
        if (self.abort_raster_after != 0 and self.raster_calls == self.abort_raster_after) {
            self.core.flush_aborted = true;
        }
        return if (self.by_id_miss) 0 else 1;
    }

    fn rasterizeScalar(
        ctx: ?*anyopaque,
        scalar: u32,
        style_flags: u32,
        out_bitmap: *c_api.GlyphBitmap,
    ) callconv(.c) c_int {
        _ = scalar;
        _ = style_flags;
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.scalar_calls += 1;
        out_bitmap.* = .{
            .pixels = null,
            .width = 1,
            .height = 1,
            .pitch = 1,
            .bearing_x = 0,
            .bearing_y = 1,
            .advance_26_6 = 64,
            .ascent_px = 1,
            .descent_px = 0,
            .bytes_per_pixel = 1,
        };
        return 1;
    }

    fn upload(
        ctx: ?*anyopaque,
        dest_x: u32,
        dest_y: u32,
        width: u32,
        height: u32,
        bitmap: *const c_api.GlyphBitmap,
    ) callconv(.c) void {
        _ = dest_x;
        _ = dest_y;
        _ = width;
        _ = height;
        _ = bitmap;
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.upload_calls += 1;
    }

    fn create(ctx: ?*anyopaque, atlas_w: u32, atlas_h: u32) callconv(.c) void {
        _ = atlas_w;
        _ = atlas_h;
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.create_calls += 1;
    }
};

test "glyph cache two-choice probe preserves a primary collision" {
    var keys = [_]u64{GLYPH_CACHE_INVALID_KEY} ** 8;
    const hash: u64 = 3;
    const key_a: u64 = 0x100;
    const probe_a = glyphCacheProbe(&keys, key_a, hash);
    keys[probe_a.insert] = key_a;

    var key_b: u64 = key_a + 1;
    var probe_b = glyphCacheProbe(&keys, key_b, hash);
    while (probe_b.insert == probe_a.insert) : (key_b += 1) {
        probe_b = glyphCacheProbe(&keys, key_b, hash);
    }
    keys[probe_b.insert] = key_b;

    try std.testing.expectEqual(probe_a.insert, glyphCacheProbe(&keys, key_a, hash).hit.?);
    try std.testing.expectEqual(probe_b.insert, glyphCacheProbe(&keys, key_b, hash).hit.?);
}

test "a late answer to an older main grid request is an echo, a size nobody asked for is not" {
    var log: LayoutRequestLog = .{};
    // A relaunch: the restored window in the default font's cells, then the
    // user's font re-requests the same window in smaller cells.
    log.record(33, 94);
    log.record(37, 99);
    // Neovim answers the older request after the newer one was sent.
    try std.testing.expect(log.consumeAnswer(33, 94));
    try std.testing.expect(log.consumeAnswer(37, 99));
    // `:set lines=40 columns=80` was never requested.
    try std.testing.expect(!log.consumeAnswer(40, 80));
    // Answering a request retires it and every older one.
    log.record(10, 10);
    log.record(20, 20);
    try std.testing.expect(log.consumeAnswer(20, 20));
    try std.testing.expect(!log.consumeAnswer(10, 10));
}

test "the main grid request log keeps only the newest requests" {
    var log: LayoutRequestLog = .{};
    var i: u32 = 1;
    while (i <= LayoutRequestLog.capacity + 1) : (i += 1) log.record(i, i);
    try std.testing.expect(!log.consumeAnswer(1, 1));
    try std.testing.expect(log.consumeAnswer(LayoutRequestLog.capacity + 1, LayoutRequestLog.capacity + 1));
}

test "the size an attach went out with is a requested main grid size" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    // notifyLayoutReady recorded 30 x 100; a resize before the attach left
    // 29 x 100 pending, and the attach took that.
    core.last_layout_rows = 30;
    core.last_layout_cols = 100;
    core.requested_main_sizes.record(30, 100);
    core.noteAttachSizeLocked(29, 100);
    try std.testing.expectEqual(@as(u32, 29), core.last_layout_rows);
    // The first layout asks for another size before Neovim's first
    // grid_resize is looked at (split islands' refit, in the first flush).
    core.last_layout_rows = 28;
    core.requested_main_sizes.record(28, 100);
    // That grid_resize carries the attach size: an answer, not Neovim's own.
    try std.testing.expect(core.requested_main_sizes.consumeAnswer(29, 100));
    try std.testing.expect(core.requested_main_sizes.consumeAnswer(28, 100));

    // An attach at the size already on record adds no second entry, which a
    // later `:set lines` back to that size would be taken for.
    core.last_layout_rows = 30;
    core.requested_main_sizes.clear();
    core.requested_main_sizes.record(30, 100);
    core.noteAttachSizeLocked(30, 100);
    try std.testing.expectEqual(@as(usize, 1), core.requested_main_sizes.len);
}

test "without split islands the size asked for is whole cells and a grid 1 size is an answer exactly when it was requested" {
    // The size: mainGridSize's whole cells, never a cards' fit.
    for ([_][2]u32{ .{ 1594, 866 }, .{ 1440, 811 }, .{ 1, 1 }, .{ 3840, 2160 } }) |d| for ([_][2]u32{ .{ 22, 49 }, .{ 11, 22 }, .{ 7, 15 } }) |cell| {
        const want = Core.wantedMainGrid(null, null, null, d[0], d[1], cell[0], cell[1]);
        try std.testing.expectEqual(@max(@as(u32, 1), d[1] / cell[1]), want.rows);
        try std.testing.expectEqual(@max(@as(u32, 1), d[0] / cell[0]), want.cols);
        try std.testing.expect(want.cards_fit == null);
    };

    // The answers: the request log's, with no fit ever asked or refused.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var log: LayoutRequestLog = .{};
    const asked = [_][2]u32{ .{ 17, 72 }, .{ 20, 72 }, .{ 17, 60 }, .{ 20, 72 } };
    const came = [_][2]u32{ .{ 30, 100 }, .{ 20, 72 }, .{ 17, 72 }, .{ 17, 60 }, .{ 17, 60 }, .{ 20, 72 }, .{ 20, 72 } };
    for (asked) |a| {
        core.noteMainGridAskedLocked(Core.wantedMainGrid(null, null, null, a[1] * 22, a[0] * 49, 22, 49));
        log.record(a[0], a[1]);
        try std.testing.expectEqual([2]u32{ a[0], a[1] }, [2]u32{ core.last_layout_rows, core.last_layout_cols });
    }
    for (came) |c| {
        try std.testing.expectEqual(log.consumeAnswer(c[0], c[1]), core.mainGridAnswerLocked(c[0], c[1]));
        try std.testing.expectEqual(log.len, core.requested_main_sizes.len);
        try std.testing.expect(core.split_fit_asked == null and core.split_fit_refused == null);
    }
}

test "a full atlas grows below the maximum, resets once at it, then negative-caches" {
    const max = config.atlas_size_max;
    const base: AtlasFullState = .{
        .atlas_w = max,
        .atlas_h = max,
        .resets_this_flush = 0,
        .has_capacity_negative = false,
        .negative_recovery_armed = false,
    };
    const Case = struct { s: AtlasFullState, want: AtlasFullAction };
    const cases = [_]Case{
        // Either dimension below the maximum grows, whatever else holds.
        .{ .s = blk: {
            var s = base;
            s.atlas_w = max / 2;
            s.resets_this_flush = 1;
            s.has_capacity_negative = true;
            break :blk s;
        }, .want = .grow },
        .{ .s = blk: {
            var s = base;
            s.atlas_h = max / 2;
            break :blk s;
        }, .want = .grow },
        // At the maximum: a fresh observation earns one reset per flush.
        .{ .s = base, .want = .reset_same_size },
        .{ .s = blk: {
            var s = base;
            s.resets_this_flush = 1;
            break :blk s;
        }, .want = .negative },
        // A negative-cached miss waits for its deadline, unless recovery is armed.
        .{ .s = blk: {
            var s = base;
            s.has_capacity_negative = true;
            break :blk s;
        }, .want = .negative },
        .{ .s = blk: {
            var s = base;
            s.has_capacity_negative = true;
            s.negative_recovery_armed = true;
            break :blk s;
        }, .want = .reset_same_size },
    };
    for (cases) |c| try std.testing.expectEqual(c.want, atlasFullAction(c.s));
}

test "a glyph grows the atlas only when it overflows a texture that can still grow" {
    const max = config.atlas_size_max;
    const Case = struct { w: u32, h: u32, atlas_w: u32, atlas_h: u32, want: bool };
    const cases = [_]Case{
        .{ .w = 10, .h = 10, .atlas_w = max / 2, .atlas_h = max / 2, .want = false },
        .{ .w = max / 2 + 1, .h = 1, .atlas_w = max / 2, .atlas_h = max / 2, .want = true },
        .{ .w = 1, .h = max / 2 + 1, .atlas_w = max / 2, .atlas_h = max / 2, .want = true },
        // Either dimension below the maximum can still grow.
        .{ .w = max + 1, .h = 1, .atlas_w = max, .atlas_h = max / 2, .want = true },
        // At the maximum the glyph is a permanent miss, not a growth.
        .{ .w = max + 1, .h = 1, .atlas_w = max, .atlas_h = max, .want = false },
    };
    for (cases) |c| try std.testing.expectEqual(c.want, glyphNeedsGrow(c.w, c.h, c.atlas_w, c.atlas_h));
}

test "glyph cache slot keys separate every style of a code and never equal the empty key" {
    for ([_]u32{ 0, 1, 0x754C, std.math.maxInt(u32) }) |code| {
        for (0..4) |style_a| {
            const a = glyphCacheSlotKey(code, @intCast(style_a), 0);
            try std.testing.expect(a.key != GLYPH_CACHE_INVALID_KEY);
            for (0..4) |style_b| {
                if (style_a == style_b) continue;
                try std.testing.expect(a.key != glyphCacheSlotKey(code, @intCast(style_b), 0).key);
            }
            try std.testing.expect(a.key != glyphCacheSlotKey(code +% 1, @intCast(style_a), 0).key);
        }
    }
}

test "a rasterize miss and an atlas reset are reported through on_callback_error" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var state = AtlasFailureTestState{ .core = &core, .raster_miss = true };
    core.ctx = &state;
    core.cb.on_rasterize_glyph = AtlasFailureTestState.rasterize;
    core.cb.on_atlas_upload = AtlasFailureTestState.upload;
    core.cb.on_atlas_create = AtlasFailureTestState.create;
    core.cb.on_callback_error = AtlasFailureTestState.callbackError;

    _ = core.ensureGlyphPhase2(0, 'A', 0, .none);
    try std.testing.expectEqual(@as(u32, 1), state.error_calls);
    try std.testing.expectEqual(@intFromEnum(c_api.CallbackErrorCode.glyph_rasterize), state.last_error_code);

    core.replaceAtlas(false);
    try std.testing.expectEqual(@as(u32, 2), state.error_calls);
    try std.testing.expectEqual(@intFromEnum(c_api.CallbackErrorCode.atlas_full), state.last_error_code);
}

const GlyphFitTestState = struct {
    /// A 20x10 solid glyph, inked in every column: two 10px cells wide.
    pixels: [200]u8 = [_]u8{255} ** 200,
    upload_w: u32 = 0,
    upload_h: u32 = 0,
    upload_solid: bool = false,
    raster_calls: u32 = 0,
    /// Inked columns of the glyph (<= 20); its rows keep a pitch of 20.
    width: u32 = 20,

    fn rasterize(ctx: ?*anyopaque, _: u32, _: u32, out: *c_api.GlyphBitmap) callconv(.c) c_int {
        const s: *GlyphFitTestState = @ptrCast(@alignCast(ctx.?));
        s.raster_calls += 1;
        out.* = std.mem.zeroes(c_api.GlyphBitmap);
        out.pixels = &s.pixels;
        out.width = s.width;
        out.height = 10;
        out.pitch = 20;
        out.bearing_x = 0;
        out.bearing_y = 8;
        out.advance_26_6 = 20 * 64;
        // A line 8px up and 2px down: its center is 3px above the baseline.
        out.ascent_px = 8;
        out.descent_px = 2;
        out.bytes_per_pixel = 1;
        return 1;
    }

    fn upload(ctx: ?*anyopaque, _: u32, _: u32, w: u32, h: u32, bm: *const c_api.GlyphBitmap) callconv(.c) void {
        const s: *GlyphFitTestState = @ptrCast(@alignCast(ctx.?));
        s.upload_w = w;
        s.upload_h = h;
        s.upload_solid = true;
        const px = bm.pixels.?;
        const pitch: usize = @intCast(bm.pitch);
        var y: usize = 0;
        while (y < h) : (y += 1) {
            for (px[y * pitch ..][0..w]) |b| {
                if (b != 255) s.upload_solid = false;
            }
        }
    }

    fn create(_: ?*anyopaque, _: u32, _: u32) callconv(.c) void {}

    fn install(s: *GlyphFitTestState, core: *Core) void {
        core.ctx = s;
        core.cell_w_px = 10;
        core.cb.on_rasterize_glyph = rasterize;
        core.cb.on_rasterize_glyph_by_id = rasterize;
        core.cb.on_atlas_upload = upload;
        core.cb.on_atlas_create = create;
    }
};

test "a glyph wider than its one cell is resampled into it and centered" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var state = GlyphFitTestState{};
    state.install(&core);

    const e = core.ensureGlyphPhase2(0, 0x25A0, 0, .one).?;
    try std.testing.expectEqual(@as(f32, 0), e.bbox_origin_px[0]);
    try std.testing.expectEqual(@as(f32, 10), e.bbox_size_px[0]);
    try std.testing.expectEqual(@as(f32, 5), e.bbox_size_px[1]);
    // Scaled by 1/2 about the line's center y = 3: the top 8 goes to
    // 3 + 5 / 2 = 5.5, rounded to 6, so the 5-row result spans 1..6.
    try std.testing.expectEqual(@as(f32, 1), e.bbox_origin_px[1]);
    // The atlas receives the resampled pixels, not the rasterizer's.
    try std.testing.expectEqual(@as(u32, 10), state.upload_w);
    try std.testing.expectEqual(@as(u32, 5), state.upload_h);
    try std.testing.expect(state.upload_solid);
}

test "a glyph that fits its cells is uploaded as rasterized" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var state = GlyphFitTestState{};
    state.install(&core);

    const e = core.ensureGlyphByID(0, 7, 0, .two).?;
    try std.testing.expectEqual(@as(f32, 0), e.bbox_origin_px[0]);
    try std.testing.expectEqual(@as(f32, 20), e.bbox_size_px[0]);
    try std.testing.expectEqual(@as(u32, 20), state.upload_w);
}

test "an unfitted glyph is drawn as rasterized, overhang and all" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var state = GlyphFitTestState{};
    state.install(&core);

    const e = core.ensureGlyphPhase2(0, 'W', 0, .none).?;
    try std.testing.expectEqual(@as(f32, 20), e.bbox_size_px[0]);
    try std.testing.expectEqual(@as(u32, 20), state.upload_w);
}

test "a glyph fitted to a per-grid font uses that font's cell width" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var state = GlyphFitTestState{};
    state.install(&core);
    core.cb.on_rasterize_glyph_ex = struct {
        fn f(ctx: ?*anyopaque, _: u32, scalar: u32, style: u32, out: *c_api.GlyphBitmap) callconv(.c) c_int {
            return GlyphFitTestState.rasterize(ctx, scalar, style, out);
        }
    }.f;
    core.font_slots.markLoaded(3, 4, 10);

    const e = core.ensureGlyphPhase2(3, 0x25A0, 0, .one).?;
    try std.testing.expectEqual(@as(f32, 4), e.bbox_size_px[0]);
}

test "a glyph that overhangs its cell by a pixel is uploaded as rasterized" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var state = GlyphFitTestState{ .width = 11 };
    state.install(&core);

    const e = core.ensureGlyphPhase2(0, 0x2014, 0, .one).?;
    try std.testing.expectEqual(@as(f32, 11), e.bbox_size_px[0]);
    try std.testing.expectEqual(@as(u32, 11), state.upload_w);
    try std.testing.expectEqual(@as(u32, 10), state.upload_h);
}

test "an italic one-cell glyph keeps its size up to a cell and a half" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var state = GlyphFitTestState{ .width = 15 };
    state.install(&core);

    const leaning = core.ensureGlyphPhase2(0, 0xE9, c_api.STYLE_ITALIC, .one_slanted).?;
    try std.testing.expectEqual(@as(f32, 15), leaning.bbox_size_px[0]);
    try std.testing.expectEqual(@as(f32, 0), leaning.bbox_origin_px[0]);

    // Drawn for two cells by a fallback font: no slant explains that.
    state.width = 20;
    const wide = core.ensureGlyphPhase2(0, 0x25A0, c_api.STYLE_ITALIC, .one_slanted).?;
    try std.testing.expectEqual(@as(f32, 10), wide.bbox_size_px[0]);
}

test "an icon given two cells keeps its size" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var state = GlyphFitTestState{ .width = 15 };
    state.install(&core);

    const e = core.ensureGlyphPhase2(0, 0xF07B, 0, .two).?;
    try std.testing.expectEqual(@as(f32, 15), e.bbox_size_px[0]);
    try std.testing.expectEqual(@as(f32, 0), e.bbox_origin_px[0]);
    try std.testing.expectEqual(@as(u32, 15), state.upload_w);
}

test "a bitmap larger than any glyph is not read for fitting" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    // One byte behind a claimed 8193x1 bitmap: scanning it would read past it.
    var one = [_]u8{255};
    var bm = std.mem.zeroes(c_api.GlyphBitmap);
    bm.pixels = &one;
    bm.width = glyph_fit.MAX_SRC_PX + 1;
    bm.height = 1;
    bm.pitch = @intCast(glyph_fit.MAX_SRC_PX + 1);
    bm.bytes_per_pixel = 1;

    const out = core.fitBitmapToCells(&bm, .one, 10, .{ .id = 0x25A0, .by_id = false, .font_id = 0, .style_flags = 0 });
    try std.testing.expectEqual(bm.width, out.width);
    try std.testing.expectEqual(bm.pixels, out.pixels);
}

test "a cell width change drops fitted glyph cache entries and keeps ASCII" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.initGlyphCache();
    _ = core.updateLayoutPxLocked(800, 600, 10, 20);

    core.glyph_keys_non_ascii.?[3] = 42;
    core.glyph_keys_by_id.?[3] = 42;
    core.glyph_valid_ascii.?[5] = true;

    // A drawable-only resize keeps every glyph.
    _ = core.updateLayoutPxLocked(900, 600, 10, 20);
    try std.testing.expectEqual(@as(u64, 42), core.glyph_keys_non_ascii.?[3]);
    try std.testing.expectEqual(@as(u64, 42), core.glyph_keys_by_id.?[3]);

    _ = core.updateLayoutPxLocked(900, 600, 20, 20);
    try std.testing.expectEqual(GLYPH_CACHE_INVALID_KEY, core.glyph_keys_non_ascii.?[3]);
    try std.testing.expectEqual(GLYPH_CACHE_INVALID_KEY, core.glyph_keys_by_id.?[3]);
    try std.testing.expect(core.glyph_valid_ascii.?[5]);
}

test "aborted atlas upload rolls back shelf allocation" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var state = AtlasFailureTestState{ .core = &core, .abort_upload = true };
    core.ctx = &state;
    core.cb.on_rasterize_glyph = AtlasFailureTestState.rasterize;
    core.cb.on_atlas_upload = AtlasFailureTestState.upload;
    core.cb.on_atlas_create = AtlasFailureTestState.create;

    try std.testing.expect(core.ensureGlyphPhase2(0, 'A', 0, .none) == null);
    const after_first = core.atlas_packer.?;
    try std.testing.expectEqual(@as(u32, 1), after_first.next_x);
    try std.testing.expectEqual(@as(u32, 1), after_first.next_y);
    try std.testing.expectEqual(@as(u32, 0), after_first.row_h);

    core.flush_aborted = false;
    try std.testing.expect(core.ensureGlyphPhase2(0, 'A', 0, .none) == null);
    const after_second = core.atlas_packer.?;
    try std.testing.expectEqual(after_first.next_x, after_second.next_x);
    try std.testing.expectEqual(after_first.next_y, after_second.next_y);
    try std.testing.expectEqual(after_first.row_h, after_second.row_h);
    try std.testing.expectEqual(@as(u32, 2), state.upload_calls);
}

test "atlas create abort stops raster and retries creation" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var state = AtlasFailureTestState{ .core = &core, .abort_create = true };
    core.ctx = &state;
    core.cb.on_rasterize_glyph = AtlasFailureTestState.rasterize;
    core.cb.on_atlas_upload = AtlasFailureTestState.upload;
    core.cb.on_atlas_create = AtlasFailureTestState.create;

    try std.testing.expect(core.ensureGlyphPhase2(0, 'A', 0, .none) == null);
    try std.testing.expectEqual(@as(u32, 1), state.create_calls);
    try std.testing.expectEqual(@as(u32, 0), state.raster_calls);
    try std.testing.expectEqual(@as(u32, 0), state.upload_calls);
    try std.testing.expect(!core.atlas_initialized);
    try std.testing.expect(core.atlas_packer == null);

    state.abort_create = false;
    core.flush_aborted = false;
    try std.testing.expect(core.ensureGlyphPhase2(0, 'A', 0, .none) != null);
    try std.testing.expectEqual(@as(u32, 2), state.create_calls);
    try std.testing.expectEqual(@as(u32, 1), state.raster_calls);
    try std.testing.expectEqual(@as(u32, 1), state.upload_calls);
}

test "atlas reset create abort stops before upload" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var state = AtlasFailureTestState{ .core = &core };
    core.ctx = &state;
    core.cb.on_rasterize_glyph = AtlasFailureTestState.rasterize;
    core.cb.on_atlas_upload = AtlasFailureTestState.upload;
    core.cb.on_atlas_create = AtlasFailureTestState.create;

    try std.testing.expect(core.ensureGlyphPhase2(0, 'A', 0, .none) != null);
    const uploads_before = state.upload_calls;
    core.atlas_w = config.atlas_size_max;
    core.atlas_h = config.atlas_size_max;
    core.atlas_packer = shelf_packer.ShelfPacker.init(core.atlas_w, core.atlas_h);
    core.atlas_packer.?.next_y = config.atlas_size_max;
    core.atlas_full_resets_this_flush = 0;
    state.abort_create = true;

    try std.testing.expect(core.ensureGlyphPhase2(0, 'B', 0, .none) == null);
    try std.testing.expectEqual(uploads_before, state.upload_calls);
    try std.testing.expect(!core.atlas_initialized);
    try std.testing.expect(core.atlas_packer == null);
}

test "rasterizer miss returns a cacheable blank while explicit abort stays null" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var state = AtlasFailureTestState{ .core = &core, .raster_miss = true };
    core.ctx = &state;
    core.cb.on_rasterize_glyph = AtlasFailureTestState.rasterize;
    core.cb.on_rasterize_glyph_by_id = AtlasFailureTestState.rasterize;
    core.cb.on_atlas_upload = AtlasFailureTestState.upload;
    core.cb.on_atlas_create = AtlasFailureTestState.create;

    const id_blank = core.ensureGlyphByID(0, 123, c_api.STYLE_BOLD, .none).?;
    try std.testing.expectEqual(@as(f32, 0), id_blank.bbox_size_px[0]);
    try std.testing.expect(!core.transient_glyph_has_negative);

    const scalar_blank = core.ensureGlyphPhase2(0, 'A', 0, .none).?;
    try std.testing.expectEqual(@as(f32, 0), scalar_blank.bbox_size_px[0]);
    try std.testing.expect(core.transient_glyph_has_negative);
    const first_retry_at = core.transient_glyph_retry_at.?;
    try std.testing.expectEqual(@as(u8, 1), core.transient_glyph_retry_attempts);
    try std.testing.expectEqual(first_retry_at, core.transient_glyph_retry_at.?);
    try std.testing.expectEqual(@as(u32, 0), state.upload_calls);

    core.resetAtlasMaintenanceBackoff();
    state.abort_raster = true;
    core.flush_aborted = false;
    try std.testing.expect(core.ensureGlyphPhase2(0, 'B', 0, .none) == null);
    try std.testing.expect(core.flush_aborted);
    try std.testing.expect(!core.transient_glyph_has_negative);
    try std.testing.expect(core.transient_glyph_retry_at == null);
}

test "ASCII table and pre-raster callbacks stop immediately on abort" {
    {
        var core = Core.initForTest(std.testing.allocator);
        defer core.deinitForTest();
        var state = AsciiPreloadTestState{ .core = &core, .abort_table_after = 2 };
        core.ctx = &state;
        core.cb.on_get_ascii_table = AsciiPreloadTestState.getTable;
        core.cb.on_rasterize_glyph_by_id = AsciiPreloadTestState.rasterizeById;
        core.cb.on_atlas_upload = AsciiPreloadTestState.upload;
        core.cb.on_atlas_create = AsciiPreloadTestState.create;

        try std.testing.expect(!core.loadAsciiTables());
        try std.testing.expectEqual(@as(u32, 2), state.table_calls);
        try std.testing.expectEqual(@as(u32, 0), state.raster_calls);
        try std.testing.expect(!core.ascii_tables_valid);
    }

    {
        var core = Core.initForTest(std.testing.allocator);
        defer core.deinitForTest();
        var state = AsciiPreloadTestState{ .core = &core, .abort_raster_after = 2 };
        core.ctx = &state;
        core.cb.on_get_ascii_table = AsciiPreloadTestState.getTable;
        core.cb.on_rasterize_glyph_by_id = AsciiPreloadTestState.rasterizeById;
        core.cb.on_atlas_upload = AsciiPreloadTestState.upload;
        core.cb.on_atlas_create = AsciiPreloadTestState.create;

        try std.testing.expect(!core.loadAsciiTables());
        try std.testing.expectEqual(@as(u32, 4), state.table_calls);
        try std.testing.expectEqual(@as(u32, 2), state.raster_calls);
        try std.testing.expectEqual(@as(u32, 1), state.upload_calls);
        try std.testing.expect(!core.ascii_tables_valid);
    }
}

test "ASCII pre-raster mirrors by-ID entries into canonical scalar slots" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var state = AsciiPreloadTestState{ .core = &core };
    core.ctx = &state;
    core.cb.on_get_ascii_table = AsciiPreloadTestState.getTable;
    core.cb.on_rasterize_glyph_by_id = AsciiPreloadTestState.rasterizeById;
    core.cb.on_atlas_upload = AsciiPreloadTestState.upload;
    core.cb.on_atlas_create = AsciiPreloadTestState.create;

    try std.testing.expect(core.loadAsciiTables());
    try std.testing.expect(core.ascii_tables_valid);
    try std.testing.expectEqual(@as(u32, 4), state.raster_calls);
    for (0..4) |style_index| {
        const scalar_index = @as(usize, 'A') * 4 + style_index;
        try std.testing.expect(core.glyph_valid_ascii.?[scalar_index]);
        try std.testing.expect(core.glyph_cache_ascii.?[scalar_index].bbox_size_px[0] > 0);
        core.glyph_valid_ascii.?[scalar_index] = false;
    }

    // A second preload hits the by-ID cache, repairs the scalar aliases, and
    // performs no duplicate rasterization or upload.
    try std.testing.expect(core.preRasterizeAscii());
    try std.testing.expectEqual(@as(u32, 4), state.raster_calls);
    try std.testing.expectEqual(@as(u32, 4), state.upload_calls);
    for (0..4) |style_index| {
        const scalar_index = @as(usize, 'A') * 4 + style_index;
        try std.testing.expect(core.glyph_valid_ascii.?[scalar_index]);
    }
}

test "ASCII pre-raster resolves a blank by-ID entry through scalar fallback" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var state = AsciiPreloadTestState{ .core = &core, .by_id_miss = true };
    core.ctx = &state;
    core.cb.on_get_ascii_table = AsciiPreloadTestState.getTable;
    core.cb.on_rasterize_glyph_by_id = AsciiPreloadTestState.rasterizeById;
    core.cb.on_rasterize_glyph = AsciiPreloadTestState.rasterizeScalar;
    core.cb.on_atlas_upload = AsciiPreloadTestState.upload;
    core.cb.on_atlas_create = AsciiPreloadTestState.create;

    try std.testing.expect(core.loadAsciiTables());
    try std.testing.expectEqual(@as(u32, 4), state.raster_calls);
    try std.testing.expectEqual(@as(u32, 4), state.scalar_calls);
    try std.testing.expect(!core.transient_glyph_has_negative);
    for (0..4) |style_index| {
        const scalar_index = @as(usize, 'A') * 4 + style_index;
        try std.testing.expect(core.glyph_valid_ascii.?[scalar_index]);
        try std.testing.expect(core.glyph_cache_ascii.?[scalar_index].bbox_size_px[0] > 0);
    }
}

test "unrepresentable glyph bitmap dimensions return blank without upload" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var state = AtlasFailureTestState{ .core = &core };
    core.ctx = &state;
    core.cb.on_atlas_upload = AtlasFailureTestState.upload;
    core.atlas_packer = shelf_packer.ShelfPacker.init(core.atlas_w, core.atlas_h);
    core.atlas_initialized = true;
    const packer_before = core.atlas_packer.?;
    const reset_seq_before = core.atlas_reset_seq;

    var hostile = c_api.GlyphBitmap{
        .pixels = null,
        .width = std.math.maxInt(u32),
        .height = 1,
        .pitch = 1,
        .bearing_x = 0,
        .bearing_y = 0,
        .advance_26_6 = 192,
        .ascent_px = 1,
        .descent_px = 0,
        .bytes_per_pixel = 1,
    };
    const too_wide = core.packAndUploadBitmap(&hostile).?;
    try std.testing.expectEqual(@as(f32, 0), too_wide.bbox_size_px[0]);
    try std.testing.expectEqual(@as(f32, 3), too_wide.advance_px);

    hostile.width = 1;
    hostile.height = std.math.maxInt(u32);
    const too_tall = core.packAndUploadBitmap(&hostile).?;
    try std.testing.expectEqual(@as(f32, 0), too_tall.bbox_size_px[1]);
    try std.testing.expectEqual(@as(u32, 0), state.upload_calls);
    try std.testing.expectEqual(reset_seq_before, core.atlas_reset_seq);
    try std.testing.expectEqualDeep(packer_before, core.atlas_packer.?);
}

test "atlas grows and maximum-size full retry converges" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    core.atlas_w = 8;
    core.atlas_h = 8;
    core.atlas_packer = shelf_packer.ShelfPacker.init(8, 8);
    core.atlas_initialized = true;
    const grow_bitmap = c_api.GlyphBitmap{
        .pixels = null,
        .width = 10,
        .height = 10,
        .pitch = 10,
        .bearing_x = 0,
        .bearing_y = 0,
        .advance_26_6 = 64,
        .ascent_px = 8,
        .descent_px = 2,
        .bytes_per_pixel = 1,
    };
    const grown = core.packAndUploadBitmap(&grow_bitmap).?;
    try std.testing.expect(core.atlas_w >= 16 and core.atlas_h >= 16);
    try std.testing.expect(core.atlas_reset_during_flush);
    try std.testing.expect(grown.bbox_size_px[0] > 0);

    core.atlas_w = config.atlas_size_max;
    core.atlas_h = config.atlas_size_max;
    core.atlas_packer = shelf_packer.ShelfPacker.init(core.atlas_w, core.atlas_h);
    core.atlas_reset_during_flush = false;
    const reset_seq = core.atlas_reset_seq;
    const oversized = c_api.GlyphBitmap{
        .pixels = null,
        .width = config.atlas_size_max,
        .height = 1,
        .pitch = config.atlas_size_max,
        .bearing_x = 0,
        .bearing_y = 0,
        .advance_26_6 = 128,
        .ascent_px = 1,
        .descent_px = 0,
        .bytes_per_pixel = 1,
    };
    const missed = core.packAndUploadBitmap(&oversized).?;
    try std.testing.expectEqual(@as(f32, 0), missed.bbox_size_px[0]);
    try std.testing.expectEqual(reset_seq, core.atlas_reset_seq);
    try std.testing.expect(!core.atlas_reset_during_flush);

    // A packer-full miss at max gets exactly one same-size reset so the
    // working set can change. A second full condition in the same flush is
    // blank-negative-cached without another reset.
    const small = c_api.GlyphBitmap{
        .pixels = null,
        .width = 1,
        .height = 1,
        .pitch = 1,
        .bearing_x = 0,
        .bearing_y = 0,
        .advance_26_6 = 64,
        .ascent_px = 1,
        .descent_px = 0,
        .bytes_per_pixel = 1,
    };
    core.atlas_packer.?.next_y = config.atlas_size_max;
    core.atlas_reset_during_flush = false;
    const before_full = core.atlas_reset_seq;
    const first = core.packAndUploadBitmap(&small).?;
    try std.testing.expect(first.bbox_size_px[0] > 0);
    try std.testing.expectEqual(before_full +% 1, core.atlas_reset_seq);
    try std.testing.expectEqual(@as(u8, 1), core.atlas_full_resets_this_flush);

    core.atlas_packer.?.next_y = config.atlas_size_max;
    core.atlas_reset_during_flush = false;
    const before_second = core.atlas_reset_seq;
    const second = core.packAndUploadBitmap(&small).?;
    try std.testing.expectEqual(@as(f32, 0), second.bbox_size_px[0]);
    try std.testing.expectEqual(before_second, core.atlas_reset_seq);
    try std.testing.expect(!core.atlas_reset_during_flush);
    try std.testing.expect(core.atlas_has_capacity_negative);

    // A working-set change schedules one delayed reprobe rather than
    // recreating a maximum atlas synchronously.
    const before_revision_changes = core.atlas_reset_seq;
    try core.grid.resizeGrid(1, 2, 2);
    core.grid.putCell(0, 0, 'x', 0);
    core.grid.scrollGrid(1, 0, 2, 0, 2, 1, 0);
    try core.hl.define(7, null, null, null, false, 0, .{ .bold = true }, false);
    const schedule_now: i128 = 10 * std.time.ns_per_s;
    const retry_at = schedule_now + 250 * std.time.ns_per_ms;
    try std.testing.expect(!core.prepareAtlasCapacityRetryAt(schedule_now));
    try std.testing.expectEqual(retry_at, core.atlas_negative_retry_at.?);
    try std.testing.expectEqual(retry_at, flush.nextMsgTimeoutNs(&core).?);

    // Until the scheduled deadline, repeated new-glyph edits remain negative
    // cached. They neither recreate the maximum texture nor postpone the
    // absolute deadline, even though each is a new flush with a fresh local
    // same-size-reset budget.
    const ordinary_flush_times = [_]i128{
        schedule_now + 1,
        schedule_now + 100 * std.time.ns_per_ms,
    };
    for (ordinary_flush_times) |ordinary_now| {
        core.grid.glyph_working_set_rev +%= 1;
        try std.testing.expect(!core.prepareAtlasCapacityRetryAt(ordinary_now));
        core.atlas_full_resets_this_flush = 0;
        core.atlas_packer.?.next_y = config.atlas_size_max;
        core.atlas_reset_during_flush = false;
        const blocked = core.packAndUploadBitmap(&small).?;
        try std.testing.expectEqual(@as(f32, 0), blocked.bbox_size_px[0]);
        try std.testing.expectEqual(before_revision_changes, core.atlas_reset_seq);
        try std.testing.expectEqual(@as(u8, 0), core.atlas_full_resets_this_flush);
        try std.testing.expectEqual(retry_at, core.atlas_negative_retry_at.?);
        try std.testing.expect(!core.atlas_negative_recovery_armed);
        try std.testing.expect(!core.atlas_reset_during_flush);
    }

    try std.testing.expect(!core.prepareAtlasCapacityRetryAt(retry_at - 1));
    try std.testing.expect(core.prepareAtlasCapacityRetryAt(retry_at));
    try std.testing.expectEqual(before_revision_changes, core.atlas_reset_seq);
    try std.testing.expect(!core.atlas_has_capacity_negative);
    try std.testing.expect(core.atlas_negative_recovery_armed);

    // A genuinely uncached glyph reaches the packer. On the next flush it may
    // reactively perform exactly one same-size reset and recover capacity.
    core.atlas_full_resets_this_flush = 0;
    core.atlas_packer.?.next_y = config.atlas_size_max;
    const recovered = core.packAndUploadBitmap(&small).?;
    try std.testing.expect(recovered.bbox_size_px[0] > 0);
    try std.testing.expectEqual(before_revision_changes +% 1, core.atlas_reset_seq);
    try std.testing.expect(!core.atlas_has_capacity_negative);
    core.finishAtlasCapacityRetry();
    try std.testing.expect(!core.atlas_negative_recovery_armed);
}

test "replacing the atlas invalidates every glyph cache slot" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.initGlyphCache();

    const scalar_index = @as(usize, 'A') * 4;
    core.glyph_valid_ascii.?[scalar_index] = true;
    core.glyph_keys_non_ascii.?[0] = 0x1234;
    core.glyph_keys_by_id.?[0] = 0x5678;

    // Every UV issued so far names the old texture; a slot that survives
    // would draw from an atlas that no longer exists.
    core.replaceAtlas(false);
    try std.testing.expect(!core.glyph_valid_ascii.?[scalar_index]);
    for (core.glyph_valid_ascii.?) |v| try std.testing.expect(!v);
    for (core.glyph_keys_non_ascii.?) |k| try std.testing.expectEqual(GLYPH_CACHE_INVALID_KEY, k);
    for (core.glyph_keys_by_id.?) |k| try std.testing.expectEqual(GLYPH_CACHE_INVALID_KEY, k);
}

test "capacity-negative retry is selective and backs off after repeated failure" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.initGlyphCache();

    const negative_index: usize = 'x';
    const positive_index: usize = 'y';
    core.glyph_cache_ascii.?[negative_index] = std.mem.zeroes(c_api.GlyphEntry);
    core.glyph_valid_ascii.?[negative_index] = true;
    var positive = std.mem.zeroes(c_api.GlyphEntry);
    positive.bbox_size_px = .{ 1, 1 };
    core.glyph_cache_ascii.?[positive_index] = positive;
    core.glyph_valid_ascii.?[positive_index] = true;

    core.atlas_has_capacity_negative = true;
    core.atlas_negative_retry_grid_rev = core.grid.glyph_working_set_rev;
    core.atlas_negative_retry_style_rev = core.hl.glyph_style_rev;
    core.grid.glyph_working_set_rev +%= 1;
    const first_now: i128 = 1 * std.time.ns_per_s;
    const first_retry_at = first_now + 250 * std.time.ns_per_ms;
    try std.testing.expect(!core.prepareAtlasCapacityRetryAt(first_now));
    try std.testing.expectEqual(first_retry_at, core.atlas_negative_retry_at.?);
    try std.testing.expectEqual(first_retry_at, flush.nextMsgTimeoutNs(&core).?);
    try std.testing.expect(!core.prepareAtlasCapacityRetryAt(first_retry_at - 1));
    try std.testing.expect(core.prepareAtlasCapacityRetryAt(first_retry_at));
    try std.testing.expect(!core.glyph_valid_ascii.?[negative_index]);
    try std.testing.expect(core.glyph_valid_ascii.?[positive_index]);
    try std.testing.expect(core.atlas_negative_recovery_armed);

    // Simulate the delayed reprobe finding the working set still impossible.
    // The unchanged set gets no deadline and therefore cannot churn while idle.
    core.recordAtlasCapacityNegative();
    try std.testing.expectEqual(@as(i128, 500 * std.time.ns_per_ms), core.atlas_negative_retry_delay_ns);
    try std.testing.expect(core.atlas_negative_retry_at == null);
    try std.testing.expect(!core.atlas_negative_recovery_armed);
    try std.testing.expect(!core.prepareAtlasCapacityRetryAt(first_retry_at + std.time.ns_per_s));
    try std.testing.expect(core.atlas_negative_retry_at == null);

    const second_now = first_retry_at + 2 * std.time.ns_per_s;
    core.grid.glyph_working_set_rev +%= 1;
    const second_retry_at = second_now + 500 * std.time.ns_per_ms;
    try std.testing.expect(!core.prepareAtlasCapacityRetryAt(second_now));
    try std.testing.expectEqual(second_retry_at, core.atlas_negative_retry_at.?);
    try std.testing.expect(!core.prepareAtlasCapacityRetryAt(second_retry_at - 1));
    try std.testing.expect(core.prepareAtlasCapacityRetryAt(second_retry_at));

    // No renewed miss means the old negative left the visible working set.
    // A successful flush retires the episode and restores the minimum delay.
    core.finishAtlasCapacityRetry();
    try std.testing.expect(!core.atlas_negative_recovery_armed);
    try std.testing.expectEqual(@as(i128, 250 * std.time.ns_per_ms), core.atlas_negative_retry_delay_ns);
    try std.testing.expect(core.atlas_negative_retry_at == null);

    core.atlas_has_capacity_negative = true;
    core.atlas_negative_retry_delay_ns = 4 * std.time.ns_per_s;
    core.atlas_negative_recovery_armed = true;
    core.resetAtlasCapacityRetryBackoff();
    try std.testing.expect(!core.atlas_has_capacity_negative);
    try std.testing.expect(!core.atlas_negative_recovery_armed);
    try std.testing.expectEqual(@as(i128, 250 * std.time.ns_per_ms), core.atlas_negative_retry_delay_ns);
}

test "restart replaces connect cleanup policy before notifying observers" {
    const State = struct {
        core: *Core,
        restart_calls: u32 = 0,
        saw_pending_restart: bool = false,
        saw_connect_hotswap: bool = true,
        saw_keep_child_alive: bool = true,

        fn onRestart(
            ctx: ?*anyopaque,
            listen_addr: [*]const u8,
            listen_addr_len: usize,
        ) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.restart_calls += 1;
            self.saw_pending_restart = self.core.restart_pending_addr != null and
                std.mem.eql(u8, self.core.restart_pending_addr.?, listen_addr[0..listen_addr_len]);
            self.saw_connect_hotswap = self.core.restart_pending_is_connect_hotswap;
            self.saw_keep_child_alive = self.core.connect_keeps_child_alive;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var state = State{ .core = &core };
    core.ctx = &state;
    core.cb.on_restart = State.onRestart;

    try core.handleConnectEvent("old-server");
    try std.testing.expect(core.restart_pending_is_connect_hotswap);
    try std.testing.expect(core.connect_keeps_child_alive);

    try core.handleRestartEvent("new-server", null);
    try std.testing.expectEqual(@as(u32, 1), state.restart_calls);
    try std.testing.expect(state.saw_pending_restart);
    try std.testing.expect(!state.saw_connect_hotswap);
    try std.testing.expect(!state.saw_keep_child_alive);
}

// The restarted server is reached over a socket, whose channel defaults to
// detach=true on Neovim master (channel.c). The embed channel it replaces was
// detach=false, so without restoring the broadcast value a GUI crash after
// :restart would leave the server running. Neovim's own TUI restores it with
// nvim_chan_set before attaching (ui_client.c).
test "restart keeps the chan_config detach flag until the socket session sends nvim_chan_set" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    try core.handleRestartEvent("new-server", false);
    try std.testing.expectEqual(@as(?bool, false), core.restart_chan_detach);

    // A :connect hot-swap carries no dict and must not inherit a stale value.
    try core.handleConnectEvent("other-server");
    try std.testing.expectEqual(@as(?bool, null), core.restart_chan_detach);

    try core.handleRestartEvent("new-server", true);
    try std.testing.expectEqual(@as(?bool, true), core.restart_chan_detach);
    try core.handleRestartEvent("legacy-server", null);
    try std.testing.expectEqual(@as(?bool, null), core.restart_chan_detach);
}

test "taking a pending restart hands over its detach value exactly once" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    try core.handleRestartEvent("new-server", false);
    const first = core.takePendingReconnect().?;
    defer std.testing.allocator.free(first.addr);
    try std.testing.expectEqualStrings("new-server", first.addr);
    try std.testing.expect(!first.hotswap);
    try std.testing.expectEqual(@as(?bool, false), first.chan_detach);
    // The next session iteration finds nothing to restore.
    try std.testing.expect(core.takePendingReconnect() == null);
    try std.testing.expectEqual(@as(?bool, null), core.restart_chan_detach);

    try core.handleConnectEvent("other-server");
    const second = core.takePendingReconnect().?;
    defer std.testing.allocator.free(second.addr);
    try std.testing.expect(second.hotswap);
    try std.testing.expectEqual(@as(?bool, null), second.chan_detach);
}

/// nvim_chan_set notification as Neovim's TUI sends it (ui_client.c):
/// [2, "nvim_chan_set", [0, {"detach": <bool>}]].
fn expectedChanSetBytes(comptime detach: bool) []const u8 {
    return "\x93\x02\xadnvim_chan_set" ++ "\x92\x00\x81\xa6detach" ++ (if (detach) "\xc3" else "\xc2");
}
const ui_attach_header = "\x93\x02\xaenvim_ui_attach";

test "a restarted socket session restores detach before nvim_ui_attach" {
    inline for (.{ false, true }) |detach| {
        var core = Core.initForTest(std.testing.allocator);
        defer core.deinitForTest();
        try armTestWriter(&core);
        defer core.writer_thread = null;

        try core.requestSessionAttach(24, 80, true, detach);
        const q = core.write_queue.items;
        const chan_set = expectedChanSetBytes(detach);
        try std.testing.expect(std.mem.startsWith(u8, q, chan_set));
        try std.testing.expect(std.mem.startsWith(u8, q[chan_set.len..], ui_attach_header));
    }
}

test "a spawned session or a restart without chan_config attaches without nvim_chan_set" {
    const cases = [_]struct { over_socket: bool, detach: ?bool }{
        // Connect failed and the loop fell back to spawning: embed default.
        .{ .over_socket = false, .detach = false },
        // Pre-0.12 restart event: nothing to restore.
        .{ .over_socket = true, .detach = null },
    };
    for (cases) |c| {
        var core = Core.initForTest(std.testing.allocator);
        defer core.deinitForTest();
        try armTestWriter(&core);
        defer core.writer_thread = null;

        try core.requestSessionAttach(24, 80, c.over_socket, c.detach);
        try std.testing.expect(std.mem.startsWith(u8, core.write_queue.items, ui_attach_header));
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, core.write_queue.items, "nvim_chan_set"));
    }
}

fn checkRestartReplacementAllocationFailure(alloc: std.mem.Allocator) !void {
    var core = Core.initForTest(alloc);
    defer core.deinitForTest();

    try core.handleConnectEvent("old-connect");
    const old = core.restart_pending_addr.?;
    core.handleRestartEvent("new-restart", null) catch |err| {
        try std.testing.expectEqual(old.ptr, core.restart_pending_addr.?.ptr);
        try std.testing.expectEqualSlices(u8, "old-connect", core.restart_pending_addr.?);
        try std.testing.expect(core.restart_pending_is_connect_hotswap);
        try std.testing.expect(core.connect_keeps_child_alive);
        return err;
    };

    try std.testing.expectEqualSlices(u8, "new-restart", core.restart_pending_addr.?);
    try std.testing.expect(!core.restart_pending_is_connect_hotswap);
    try std.testing.expect(!core.connect_keeps_child_alive);
}

test "restart replacement OOM preserves pending connect address and policy" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkRestartReplacementAllocationFailure,
        .{},
    );
}

fn checkConnectReplacementAllocationFailure(alloc: std.mem.Allocator) !void {
    var core = Core.initForTest(alloc);
    defer core.deinitForTest();

    try core.handleRestartEvent("old-restart", null);
    const old = core.restart_pending_addr.?;
    core.handleConnectEvent("new-connect") catch |err| {
        try std.testing.expectEqual(old.ptr, core.restart_pending_addr.?.ptr);
        try std.testing.expectEqualSlices(u8, "old-restart", core.restart_pending_addr.?);
        try std.testing.expect(!core.restart_pending_is_connect_hotswap);
        try std.testing.expect(!core.connect_keeps_child_alive);
        return err;
    };

    try std.testing.expectEqualSlices(u8, "new-connect", core.restart_pending_addr.?);
    try std.testing.expect(core.restart_pending_is_connect_hotswap);
    try std.testing.expect(core.connect_keeps_child_alive);
}

test "connect replacement OOM preserves pending restart address and policy" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkConnectReplacementAllocationFailure,
        .{},
    );
}

test "transient glyph retries are bounded and restart after working-set change" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    var now: i128 = 3 * std.time.ns_per_s;
    core.recordTransientGlyphNegativeAt(now);
    try std.testing.expect(core.transient_glyph_has_negative);
    try std.testing.expect(!core.atlas_has_capacity_negative);
    try std.testing.expectEqual(@as(u8, 1), core.transient_glyph_retry_attempts);
    try std.testing.expectEqual(now + 250 * std.time.ns_per_ms, core.transient_glyph_retry_at.?);
    try std.testing.expectEqual(core.transient_glyph_retry_at.?, flush.nextMsgTimeoutNs(&core).?);

    // Repeated misses before the timer fires must not postpone the deadline.
    const first_retry_at = core.transient_glyph_retry_at.?;
    core.recordTransientGlyphNegativeAt(now + 100 * std.time.ns_per_ms);
    try std.testing.expectEqual(first_retry_at, core.transient_glyph_retry_at.?);

    const expected_delays = [_]i128{
        250 * std.time.ns_per_ms,
        500 * std.time.ns_per_ms,
        1 * std.time.ns_per_s,
        2 * std.time.ns_per_s,
        4 * std.time.ns_per_s,
    };
    for (expected_delays, 0..) |delay_ns, attempt_index| {
        const retry_at = core.transient_glyph_retry_at.?;
        try std.testing.expectEqual(now + delay_ns, retry_at);
        try std.testing.expect(!core.prepareAtlasMaintenanceAt(retry_at - 1));
        try std.testing.expect(core.prepareAtlasMaintenanceAt(retry_at));
        try std.testing.expect(core.transient_glyph_recovery_armed);

        now = retry_at;
        core.recordTransientGlyphNegativeAt(now);
        try std.testing.expect(core.transient_glyph_has_negative);
        try std.testing.expect(!core.transient_glyph_recovery_armed);
        if (attempt_index + 1 < expected_delays.len) {
            try std.testing.expectEqual(@as(u8, @intCast(attempt_index + 2)), core.transient_glyph_retry_attempts);
            try std.testing.expect(core.transient_glyph_retry_at != null);
        } else {
            try std.testing.expectEqual(TRANSIENT_GLYPH_RETRY_MAX_ATTEMPTS, core.transient_glyph_retry_attempts);
            try std.testing.expect(core.transient_glyph_retry_at == null);
        }
    }

    // An unchanged unsupported glyph converges with no timer.
    try std.testing.expect(!core.prepareAtlasMaintenanceAt(now + 10 * std.time.ns_per_s));
    try std.testing.expect(core.transient_glyph_retry_at == null);

    // The blank remains cached, so prepare (not another raster callback) must
    // notice a new working set and restart the bounded budget -- but at twice
    // the previous episode's starting delay, not at the minimum. The working
    // set changes on every edit (putCell bumps glyph_working_set_rev), so a
    // restart at the minimum would re-run beginNegativeGlyphReprobe's
    // full-screen invalidation indefinitely for one unrasterizable codepoint.
    const changed_now = now + 20 * std.time.ns_per_s;
    core.grid.glyph_working_set_rev +%= 1;
    try std.testing.expect(!core.prepareAtlasMaintenanceAt(changed_now));
    try std.testing.expectEqual(@as(u8, 1), core.transient_glyph_retry_attempts);
    const restarted_at = changed_now + 2 * TRANSIENT_GLYPH_RETRY_INITIAL_NS;
    try std.testing.expectEqual(restarted_at, core.transient_glyph_retry_at.?);
    try std.testing.expect(core.prepareAtlasMaintenanceAt(restarted_at));

    // No renewed raster miss means the retry succeeded; successful commit
    // clears the transient episode without touching capacity state.
    core.finishAtlasMaintenance();
    try std.testing.expect(!core.transient_glyph_has_negative);
    try std.testing.expect(!core.transient_glyph_recovery_armed);
    try std.testing.expectEqual(@as(u8, 0), core.transient_glyph_retry_attempts);
    try std.testing.expectEqual(TRANSIENT_GLYPH_RETRY_INITIAL_NS, core.transient_glyph_retry_delay_ns);
    // The cross-episode escalation must also be retired by a genuine success,
    // otherwise it stays elevated for the process lifetime and every later
    // first-miss reprobe is needlessly slow.
    try std.testing.expectEqual(TRANSIENT_GLYPH_RETRY_INITIAL_NS, core.transient_glyph_episode_delay_ns);
}

test "maintenance abort rearms capacity and transient retries without consuming attempts" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    const now: i128 = 5 * std.time.ns_per_s;
    core.recordTransientGlyphNegativeAt(now);
    core.atlas_has_capacity_negative = true;
    core.atlas_negative_retry_at = now + TRANSIENT_GLYPH_RETRY_INITIAL_NS;
    try std.testing.expect(core.prepareAtlasMaintenanceAt(now + TRANSIENT_GLYPH_RETRY_INITIAL_NS));
    try std.testing.expect(core.atlas_negative_recovery_armed);
    try std.testing.expect(core.transient_glyph_recovery_armed);

    const retry_at = now + std.time.ns_per_s;
    core.rearmAtlasMaintenanceAfterAbort(retry_at);
    try std.testing.expect(core.atlas_has_capacity_negative);
    try std.testing.expect(core.transient_glyph_has_negative);
    try std.testing.expect(!core.atlas_negative_recovery_armed);
    try std.testing.expect(!core.transient_glyph_recovery_armed);
    try std.testing.expectEqual(@as(u8, 1), core.transient_glyph_retry_attempts);
    try std.testing.expectEqual(retry_at, core.atlas_negative_retry_at.?);
    try std.testing.expectEqual(retry_at, core.transient_glyph_retry_at.?);

    core.resetAtlasMaintenanceBackoff();
    try std.testing.expect(!core.atlas_has_capacity_negative);
    try std.testing.expect(!core.transient_glyph_has_negative);
    try std.testing.expect(core.atlas_negative_retry_at == null);
    try std.testing.expect(core.transient_glyph_retry_at == null);
    try std.testing.expectEqual(@as(u8, 0), core.transient_glyph_retry_attempts);
}

test "maintenance timeout selects earliest independent glyph deadline" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    core.atlas_negative_retry_at = 900;
    core.transient_glyph_retry_at = 700;
    try std.testing.expectEqual(@as(i128, 700), flush.nextMsgTimeoutNs(&core).?);
    core.transient_glyph_retry_at = 1_100;
    try std.testing.expectEqual(@as(i128, 900), flush.nextMsgTimeoutNs(&core).?);
}

test "Core stop owns teardown exactly once" {
    var core = Core.initForTest(std.testing.allocator);
    core.stop();
    core.stop();
    try std.testing.expect(core.waitUntilStopped());
    try std.testing.expectEqual(@as(u8, 2), core.stop_state.load(.acquire));
}

test "RPC-thread stop requests shutdown without joining itself" {
    const Worker = struct {
        fn run(core: *Core, returned: *std.atomic.Value(bool)) void {
            core.rpc_thread_id.store(@intCast(std.Thread.getCurrentId()), .release);
            core.stop();
            core.rpc_thread_id.store(0, .release);
            returned.store(true, .release);
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    var returned = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &core, &returned });
    core.thread = thread;

    while (!returned.load(.acquire)) {
        std.Io.sleep(clock.io(), .{ .nanoseconds = std.time.ns_per_ms }, .awake) catch {};
    }
    try std.testing.expectEqual(@as(u8, 0), core.stop_state.load(.acquire));

    // The lifecycle thread takes ownership and joins the already-returned RPC
    // thread before releasing Core resources.
    core.stop();
    try std.testing.expect(core.waitUntilStopped());
}

test "asynchronous hard failure wakes a socket RPC reader" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    clock.init();

    var sockets: [2]std.posix.socket_t = undefined;
    while (true) switch (std.posix.errno(std.posix.system.socketpair(
        std.posix.AF.UNIX,
        std.posix.SOCK.STREAM,
        0,
        &sockets,
    ))) {
        .SUCCESS => break,
        .INTR => continue,
        else => |err| return std.posix.unexpectedErrno(err),
    };

    const local_file = std.Io.File{ .handle = sockets[0], .flags = .{ .nonblocking = false } };
    const peer_file = std.Io.File{ .handle = sockets[1], .flags = .{ .nonblocking = false } };
    defer peer_file.close(clock.io());

    const Reader = struct {
        fn run(
            stream: Stream,
            entered: *std.atomic.Value(bool),
            returned: *std.atomic.Value(bool),
        ) void {
            var byte: [1]u8 = undefined;
            entered.store(true, .release);
            _ = stream.read(&byte) catch {};
            returned.store(true, .release);
        }
    };

    // wakeRpcReaderForHardFailure reports a failed shutdown through the log
    // rather than a return value, and initForTest leaves the log detached.
    // Surface it: a wake that silently no-ops is exactly the failure this
    // test exists to catch, and without this the reason never reaches anyone.
    const Diag = struct {
        fn write(_: ?*anyopaque, msg: [*]const u8, len: usize) callconv(.c) void {
            std.debug.print("[wake-test] {s}", .{msg[0..len]});
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.log.cb = Diag.write;
    core.stdin_file = Stream.fromFile(local_file);
    core.transport_kind = .socket;
    var entered = std.atomic.Value(bool).init(false);
    var returned = std.atomic.Value(bool).init(false);
    const reader = try std.Thread.spawn(
        .{},
        Reader.run,
        .{ core.stdin_file.?, &entered, &returned },
    );

    // The interesting case is a reader already parked in the read syscall, so
    // wait for it to get there. Without this the wake can land before the
    // reader ever blocks, and the test silently stops covering the wake.
    while (!entered.load(.acquire)) {
        std.Io.sleep(clock.io(), .{ .nanoseconds = std.time.ns_per_ms }, .awake) catch {};
    }
    std.Io.sleep(clock.io(), .{ .nanoseconds = 20 * std.time.ns_per_ms }, .awake) catch {};

    core.failHardRender(error.VertexBudgetExceeded);
    core.wakeRpcReaderForHardFailure();

    // Bounded: a wake that does not release the reader must fail the test
    // rather than hang it. Shutting the peer end down is the fallback that
    // guarantees EOF, so the thread is always joinable. Use the raw syscall
    // rather than closing peer_file, which the defer above already owns.
    const deadline_ns: i128 = clock.nowNs() + 5 * std.time.ns_per_s;
    while (!returned.load(.acquire) and clock.nowNs() < deadline_ns) {
        std.Io.sleep(clock.io(), .{ .nanoseconds = std.time.ns_per_ms }, .awake) catch {};
    }
    const woke = returned.load(.acquire);
    if (!woke) _ = std.posix.system.shutdown(sockets[1], std.posix.SHUT.RDWR);
    reader.join();

    core.stdin_file = null;
    local_file.close(clock.io());

    if (!woke) return error.HardFailureWakeDidNotReleaseReader;
    try std.testing.expect(core.redraw_recovery_failed.load(.seq_cst));
}

test "on_log stop stays non-blocking while teardown mutex is held" {
    const Callback = struct {
        fn log(ctx: ?*anyopaque, _: [*]const u8, _: usize) callconv(.c) void {
            const core: *Core = @ptrCast(@alignCast(ctx.?));
            core.stop();
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    core.log.cb = Callback.log;
    core.log.ctx = &core;

    // Models cleanup/teardown joining a callback worker while owning the
    // transport mutex. The callback must only request cancellation.
    core.child_handle_mu.lockUncancelable(clock.io());
    core.stdin_close_mu.lockUncancelable(clock.io());
    core.write_queue_mu.lockUncancelable(clock.io());
    core.log.write("callback stop\n", .{});
    core.write_queue_mu.unlock(clock.io());
    core.stdin_close_mu.unlock(clock.io());
    core.child_handle_mu.unlock(clock.io());

    try std.testing.expect(core.stop_flag.load(.acquire));
    try std.testing.expectEqual(@as(u8, 0), core.stop_state.load(.acquire));
    core.log.cb = null;
    core.stop();
    try std.testing.expect(core.waitUntilStopped());
}

test "session reset republishes the latest desired resize" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    _ = core.resize(47, 113);
    // Model a successful enqueue to the old session: pending delivery was
    // cleared, but the queue can still be discarded by reconnect cleanup.
    core.pending_resize_valid = false;
    core.ui_attached.store(true, .release);
    try core.hl.define(9, 0x123456, null, null, false, 0, .{}, false);
    try core.hl.setGroup("SessionOnly", 9);

    core.resetSessionState();
    try std.testing.expect(!core.ui_attached.load(.acquire));
    try std.testing.expect(core.pending_resize_valid);
    try std.testing.expectEqual(@as(u32, 47), core.pending_resize_rows);
    try std.testing.expectEqual(@as(u32, 113), core.pending_resize_cols);
    try std.testing.expectEqual(@as(usize, 0), core.hl.map.count());
    try std.testing.expectEqual(@as(usize, 0), core.hl.groups.count());
}

test "session reset sends an empty status for each one still showing" {
    const State = struct {
        showmode: [2]usize = .{ 0, 0 }, // calls, chunk count of the last
        ruler_calls: u32 = 0,

        fn onShowmode(ctx: ?*anyopaque, _: c_api.zonvie_msg_view_type, _: [*]const c_api.MsgChunk, count: usize) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.showmode = .{ self.showmode[0] + 1, count };
        }
        fn onRuler(ctx: ?*anyopaque, _: c_api.zonvie_msg_view_type, _: [*]const c_api.MsgChunk, _: usize) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.ruler_calls += 1;
        }
    };
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var state = State{};
    core.ctx = &state;
    core.cb.on_msg_showmode = State.onShowmode;
    core.cb.on_msg_ruler = State.onRuler;

    try core.grid.setMsgStatus(.showmode, &.{.{ .hl_id = 0, .text = "-- INSERT --" }});
    core.resetSessionState();
    try std.testing.expectEqual(@as(usize, 1), state.showmode[0]);
    try std.testing.expectEqual(@as(usize, 0), state.showmode[1]);
    // A channel that showed nothing is not sent.
    try std.testing.expectEqual(@as(u32, 0), state.ruler_calls);
}

test "redraw allocation failure poisons epoch and suppresses batch presentation" {
    const TestCtx = struct {
        row_callbacks: u32 = 0,

        fn onVerticesRow(
            opaque_ctx: ?*anyopaque,
            _: i64,
            _: u32,
            _: u32,
            _: ?[*]const c_api.Vertex,
            _: usize,
            _: u32,
            _: u32,
            _: u32,
        ) callconv(.c) void {
            const ctx: *@This() = @ptrCast(@alignCast(opaque_ctx.?));
            ctx.row_callbacks += 1;
        }
    };

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var test_ctx: TestCtx = .{};
    var core = Core.init(failing.allocator(), .{ .on_vertices_row = TestCtx.onVerticesRow }, &test_ctx);
    defer core.deinitForTest();
    try core.grid.resize(2, 4);

    var cell_a_fields = [_]mp.Value{.{ .str = "A" }};
    var cells_a = [_]mp.Value{.{ .arr = &cell_a_fields }};
    var line_a_tuple = [_]mp.Value{
        .{ .int = 1 }, .{ .int = 0 }, .{ .int = 0 }, .{ .arr = &cells_a }, .{ .bool = false },
    };
    var line_a_event = [_]mp.Value{ .{ .str = "grid_line" }, .{ .arr = &line_a_tuple } };

    var group_tuple = [_]mp.Value{ .{ .str = "RecoveryTest" }, .{ .int = 7 } };
    var group_event = [_]mp.Value{ .{ .str = "hl_group_set" }, .{ .arr = &group_tuple } };

    var cell_b_fields = [_]mp.Value{.{ .str = "B" }};
    var cells_b = [_]mp.Value{.{ .arr = &cell_b_fields }};
    var line_b_tuple = [_]mp.Value{
        .{ .int = 1 }, .{ .int = 0 }, .{ .int = 1 }, .{ .arr = &cells_b }, .{ .bool = false },
    };
    var line_b_event = [_]mp.Value{ .{ .str = "grid_line" }, .{ .arr = &line_b_tuple } };
    var flush_event = [_]mp.Value{.{ .str = "flush" }};
    var params = [_]mp.Value{
        .{ .arr = &line_a_event },
        .{ .arr = &group_event },
        .{ .arr = &line_b_event },
        .{ .arr = &flush_event },
    };
    var top = [_]mp.Value{ .{ .int = 2 }, .{ .str = "redraw" }, .{ .arr = &params } };

    // The next allocation is hl_group_set's duplicated group-name key.
    failing.fail_index = failing.alloc_index;
    rpc_session.handleRpcNotification(&core, failing.allocator(), &top);

    try std.testing.expectEqual(@as(u32, 'A'), core.grid.getCell(0, 0).cp);
    try std.testing.expectEqual(@as(u32, ' '), core.grid.getCell(0, 1).cp);
    try std.testing.expectEqual(@as(u32, 0), test_ctx.row_callbacks);
    try std.testing.expect(!core.hl.groups.contains("RecoveryTest"));
    try std.testing.expect(core.redraw_recovery_failed.load(.seq_cst));
    try std.testing.expect(!core.ui_attached.load(.acquire));
}

test "redraw detach response resets poisoned protocol state before reattach" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(2, 1, 1);
    try core.grid.setWinPos(2, 200, 0, 0);
    try core.hl.define(9, 0x123456, null, null, false, 0, .{}, false);
    try core.hl.setGroup("PoisonedEpoch", 9);

    core.redraw_recovery_state = .await_detach;
    core.redraw_recovery_msgid = 77;
    var response = [_]mp.Value{
        .{ .int = 1 },
        .{ .int = 77 },
        .nil,
        .nil,
    };
    rpc_session.handleRpcResponse(&core, &response);

    // The test core has no writer thread, so queueing the fresh attach fails
    // after reset. That still proves the detach-response boundary clears the
    // complete old protocol epoch before any reattach can be attempted.
    try std.testing.expect(core.redraw_recovery_failed.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), core.grid.sub_grids.count());
    try std.testing.expectEqual(@as(usize, 0), core.grid.win_pos.count());
    try std.testing.expectEqual(@as(usize, 0), core.hl.map.count());
    try std.testing.expectEqual(@as(usize, 0), core.hl.groups.count());
}

test "redraw recovery rejects old epoch and admits fresh attach replay" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(1, 2);

    var cell_fields = [_]mp.Value{.{ .str = "A" }};
    var cells = [_]mp.Value{.{ .arr = &cell_fields }};
    var line_tuple = [_]mp.Value{
        .{ .int = 1 }, .{ .int = 0 }, .{ .int = 0 }, .{ .arr = &cells }, .{ .bool = false },
    };
    var line_event = [_]mp.Value{ .{ .str = "grid_line" }, .{ .arr = &line_tuple } };
    var params = [_]mp.Value{.{ .arr = &line_event }};
    var top = [_]mp.Value{ .{ .int = 2 }, .{ .str = "redraw" }, .{ .arr = &params } };

    core.redraw_recovery_state = .await_detach;
    rpc_session.handleRpcNotification(&core, std.testing.allocator, &top);
    try std.testing.expectEqual(@as(u32, ' '), core.grid.getCell(0, 0).cp);

    // Neovim serializes the fresh replay before the ui_attach response, so it
    // must be accepted while that response is still pending.
    core.redraw_recovery_state = .await_attach;
    core.redraw_recovery_attempts = 1;
    rpc_session.handleRpcNotification(&core, std.testing.allocator, &top);
    try std.testing.expectEqual(@as(u32, 'A'), core.grid.getCell(0, 0).cp);
    try std.testing.expectEqual(@as(u8, 1), core.redraw_recovery_attempts);
}

test "redraw post-processing waits for the notification that carries flush" {
    // api-ui-events: Neovim may split one batch across notifications and the
    // UI must not act on intermediate state; only a batch ending in flush counts.
    const TestCtx = struct {
        moves: u32 = 0,
        last_win: i64 = 0,
        fn onWinMove(opaque_ctx: ?*anyopaque, grid_id: i64, win: i64, flags: i32) callconv(.c) void {
            _ = grid_id;
            _ = flags;
            const ctx: *@This() = @ptrCast(@alignCast(opaque_ctx.?));
            ctx.moves += 1;
            ctx.last_win = win;
        }
    };
    var test_ctx: TestCtx = .{};
    var core = Core.init(std.testing.allocator, .{ .on_win_move = TestCtx.onWinMove }, &test_ctx);
    defer core.deinitForTest();
    try core.grid.resize(1, 2);

    var move_tuple = [_]mp.Value{ .{ .int = 1000 }, .{ .int = 2 }, .{ .int = 0 } };
    var move_event = [_]mp.Value{ .{ .str = "win_move" }, .{ .arr = &move_tuple } };
    var first_params = [_]mp.Value{.{ .arr = &move_event }};
    var first = [_]mp.Value{ .{ .int = 2 }, .{ .str = "redraw" }, .{ .arr = &first_params } };
    rpc_session.handleRpcNotification(&core, std.testing.allocator, &first);
    try std.testing.expectEqual(@as(u32, 0), test_ctx.moves);

    var flush_event = [_]mp.Value{.{ .str = "flush" }};
    var second_params = [_]mp.Value{.{ .arr = &flush_event }};
    var second = [_]mp.Value{ .{ .int = 2 }, .{ .str = "redraw" }, .{ .arr = &second_params } };
    rpc_session.handleRpcNotification(&core, std.testing.allocator, &second);
    try std.testing.expectEqual(@as(u32, 1), test_ctx.moves);
    try std.testing.expectEqual(@as(i64, 1000), test_ctx.last_win);
}

test "dropped paths reach the server unescaped, for its own fnameescape" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    var buf: rpc.Buf = .empty;
    defer buf.deinit(std.testing.allocator);
    const paths = [_][]const u8{ "/tmp/a b*.txt", "C:\\x\\[y].md" };
    try core.packDropPathsRequest(&buf, 7, &paths, true);

    // Each path travels as its own msgpack string, byte for byte: the
    // frontends' escape tables (which missed `*` and turned `\` into `\\` for
    // a Windows server) are out of the loop.
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "/tmp/a b*.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "C:\\x\\[y].md") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "\\ ") == null);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "fnameescape") != null);
}

test "mousescroll report carries both the ver and hor components" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    var params = [_]mp.Value{ .{ .int = 5 }, .{ .int = 1 } };
    var top = [_]mp.Value{ .{ .int = 2 }, .{ .str = "zonvie_mousescroll" }, .{ .arr = &params } };
    rpc_session.handleRpcNotification(&core, std.testing.allocator, &top);
    try std.testing.expectEqual(@as(u32, 5), core.mousescroll_ver.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), core.mousescroll_hor.load(.acquire));

    // An older reporter sends ver alone; hor keeps its last value.
    var ver_only = [_]mp.Value{.{ .int = 2 }};
    var top_ver_only = [_]mp.Value{ .{ .int = 2 }, .{ .str = "zonvie_mousescroll" }, .{ .arr = &ver_only } };
    rpc_session.handleRpcNotification(&core, std.testing.allocator, &top_ver_only);
    try std.testing.expectEqual(@as(u32, 2), core.mousescroll_ver.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), core.mousescroll_hor.load(.acquire));
}

test "an hscroll report is read back through the window's grid, and a bare winid forgets it" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(2, 10, 40);
    _ = try core.grid.setWinExternalPosAt(2, 1000, 0, 0);

    var info: c_api.HorizontalViewInfo = undefined;
    try std.testing.expectEqual(@as(i32, 0), core.getHorizontalViewInfoLocked(2, &info));

    var params = [_]mp.Value{ .{ .int = 1000 }, .{ .int = 12 }, .{ .int = 36 }, .{ .int = 120 }, .{ .int = 4 }, .{ .int = 1 }, .{ .int = 9 }, .{ .int = 4 } };
    var top = [_]mp.Value{ .{ .int = 2 }, .{ .str = "zonvie_hscroll" }, .{ .arr = &params } };
    rpc_session.handleRpcNotification(&core, std.testing.allocator, &top);
    try std.testing.expectEqual(@as(i32, 1), core.getHorizontalViewInfoLocked(2, &info));
    try std.testing.expectEqual(c_api.HorizontalViewInfo{ .grid_id = 2, .leftcol = 12, .text_cols = 36, .content_cols = 120, .textoff_cols = 4 }, info);
    // Another window's grid has none.
    try std.testing.expectEqual(@as(i32, 0), core.getHorizontalViewInfoLocked(3, &info));

    // The first report carries no shift; a 'leftcol' that moves with the
    // text area unchanged is the shift of the flush that follows.
    var shift: hscroll_ease.Shift = undefined;
    try std.testing.expect(!c_api.zonvie_core_grid_horizontal_shift_locked(null, 2, &shift));
    try std.testing.expectEqual(@as(?hscroll_ease.Shift, null), core.grid.horizontalShift(2));
    params[1] = .{ .int = 15 };
    rpc_session.handleRpcNotification(&core, std.testing.allocator, &top);
    params[1] = .{ .int = 14 };
    rpc_session.handleRpcNotification(&core, std.testing.allocator, &top);
    try std.testing.expectEqual(
        @as(?hscroll_ease.Shift, .{ .cols_delta = 2, .region = .{ .row = 1, .rows = 9, .col = 4, .cols = 36 } }),
        core.grid.horizontalShift(2),
    );
    core.grid.clearHorizontalShifts();
    try std.testing.expectEqual(@as(?hscroll_ease.Shift, null), core.grid.horizontalShift(2));
    // A text area that changed with it is no scroll.
    params[1] = .{ .int = 20 };
    params[2] = .{ .int = 30 };
    rpc_session.handleRpcNotification(&core, std.testing.allocator, &top);
    try std.testing.expectEqual(@as(?hscroll_ease.Shift, null), core.grid.horizontalShift(2));
    // Nor is 'wrap' going on, which reports nothing to scroll.
    params[1] = .{ .int = 0 };
    params[3] = .{ .int = 0 };
    rpc_session.handleRpcNotification(&core, std.testing.allocator, &top);
    try std.testing.expectEqual(@as(?hscroll_ease.Shift, null), core.grid.horizontalShift(2));
    params[1] = .{ .int = 12 };
    params[2] = .{ .int = 36 };
    params[3] = .{ .int = 120 };
    rpc_session.handleRpcNotification(&core, std.testing.allocator, &top);
    core.grid.clearHorizontalShifts();

    // A malformed report changes nothing.
    var short = [_]mp.Value{ .{ .int = 1000 }, .{ .int = 99 } };
    var top_short = [_]mp.Value{ .{ .int = 2 }, .{ .str = "zonvie_hscroll" }, .{ .arr = &short } };
    rpc_session.handleRpcNotification(&core, std.testing.allocator, &top_short);
    try std.testing.expectEqual(@as(i32, 1), core.getHorizontalViewInfoLocked(2, &info));
    try std.testing.expectEqual(@as(i64, 12), info.leftcol);

    // WinClosed.
    var closed = [_]mp.Value{.{ .int = 1000 }};
    var top_closed = [_]mp.Value{ .{ .int = 2 }, .{ .str = "zonvie_hscroll" }, .{ .arr = &closed } };
    rpc_session.handleRpcNotification(&core, std.testing.allocator, &top_closed);
    try std.testing.expectEqual(@as(i32, 0), core.getHorizontalViewInfoLocked(2, &info));
}

test "redraw recovery retains resize that cannot queue after fresh attach" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    core.redraw_recovery_state = .await_attach;
    core.redraw_recovery_msgid = 91;
    core.redraw_recovery_attach_rows = 24;
    core.redraw_recovery_attach_cols = 80;
    core.pending_resize_valid = true;
    core.pending_resize_rows = 30;
    core.pending_resize_cols = 100;
    var response = [_]mp.Value{
        .{ .int = 1 },
        .{ .int = 91 },
        .nil,
        .nil,
    };
    rpc_session.handleRpcResponse(&core, &response);

    try std.testing.expectEqual(RedrawRecoveryState.healthy, core.redraw_recovery_state);
    try std.testing.expect(core.ui_attached.load(.acquire));
    try std.testing.expect(core.pending_resize_valid);
    try std.testing.expectEqual(@as(u32, 24), core.ui_attach_rows);
    try std.testing.expectEqual(@as(u32, 80), core.ui_attach_cols);
}

test "focus send failure preserves the latest state for attach retry" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    core.ui_attached.store(true, .release);
    core.requestUiSetFocus(true);

    // A test core has no live writer, so the send fails. The focus state must
    // remain pending for a future attachment.
    try std.testing.expectEqual(@as(u8, 1), core.pending_focus.load(.acquire));
}

test "hard redraw resource limit fails the session without epoch retry" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    var resize_tuple = [_]mp.Value{
        .{ .int = 1 },
        .{ .int = 80 },
        .{ .int = @as(i64, grid_mod.MAX_GRID_ROWS) + 1 },
    };
    var resize_event = [_]mp.Value{ .{ .str = "grid_resize" }, .{ .arr = &resize_tuple } };
    var params = [_]mp.Value{.{ .arr = &resize_event }};
    var top = [_]mp.Value{ .{ .int = 2 }, .{ .str = "redraw" }, .{ .arr = &params } };

    rpc_session.handleRpcNotification(&core, std.testing.allocator, &top);

    try std.testing.expect(core.redraw_recovery_failed.load(.seq_cst));
    try std.testing.expectEqual(@as(u8, 0), core.redraw_recovery_attempts);
    try std.testing.expectEqual(RedrawRecoveryState.healthy, core.redraw_recovery_state);
}

test "redraw post-processing failure poisons the attachment" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.pending_grid_resizes.append(core.alloc, .{
        .grid_id = 9,
        .width = 40,
        .height = 12,
    });

    var flush_event = [_]mp.Value{.{ .str = "flush" }};
    var params = [_]mp.Value{.{ .arr = &flush_event }};
    var top = [_]mp.Value{ .{ .int = 2 }, .{ .str = "redraw" }, .{ .arr = &params } };
    rpc_session.handleRpcNotification(&core, std.testing.allocator, &top);

    // The test core has no writer, so try_resize_grid fails. It must enter the
    // same poisoned-session boundary instead of being logged and ignored.
    try std.testing.expect(core.redraw_recovery_failed.load(.seq_cst));
    try std.testing.expect(!core.ui_attached.load(.acquire));
}

test "a scroll and a button press differ only in the button and action fields" {
    // requestMouseScroll and requestMouseInput emitted the same six-element
    // nvim_input_mouse call, the scroll one with "wheel" hardcoded. Send one
    // of each over the same transport and require the frames to match field
    // for field apart from the two that are supposed to differ, so folding one
    // into the other cannot quietly change the wire shape.
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    clock.init();

    const alloc = std.testing.allocator;

    const Frame = struct {
        /// Decode one nvim_input_mouse request: [0, id, method, [args...]].
        fn read(a: std.mem.Allocator, file: std.Io.File) !mp.Value {
            var rbuf: [512]u8 = undefined;
            const n = try Stream.fromFile(file).read(&rbuf);
            var reader = mp.SliceReader{ .data = rbuf[0..n] };
            return try mp.decode(a, &reader);
        }
    };

    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    const read_file = std.Io.File{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    defer read_file.close(clock.io());

    var core = Core.initForTest(alloc);
    core.stdin_file = Stream.fromFile(.{ .handle = fds[1], .flags = .{ .nonblocking = false } });
    core.transport_kind = .pipes;
    try std.testing.expect(core.startWriterThread());
    // deinitForTest is intentionally omitted, as in the sibling writer-thread
    // tests: iterating a never-populated std HashMap asserts on Zig 0.16.
    defer core.stop();

    try core.requestMouseScroll(3, 7, 11, "up", "S");
    const scroll = try Frame.read(alloc, read_file);
    defer mp.freeValue(alloc, scroll);

    try core.requestMouseInput("left", "press", "S", 3, 7, 11);
    const press = try Frame.read(alloc, read_file);
    defer mp.freeValue(alloc, press);

    // Same method, same argument arity.
    try std.testing.expectEqualStrings("nvim_input_mouse", scroll.arr[2].str);
    try std.testing.expectEqualStrings("nvim_input_mouse", press.arr[2].str);
    const s = scroll.arr[3].arr;
    const p = press.arr[3].arr;
    try std.testing.expectEqual(@as(usize, 6), s.len);
    try std.testing.expectEqual(@as(usize, 6), p.len);

    // The two fields that are meant to differ.
    try std.testing.expectEqualStrings("wheel", s[0].str);
    try std.testing.expectEqualStrings("left", p[0].str);
    try std.testing.expectEqualStrings("up", s[1].str);
    try std.testing.expectEqualStrings("press", p[1].str);

    // Everything else must match, in the same slots and the same order.
    try std.testing.expectEqualStrings("S", s[2].str);
    try std.testing.expectEqualStrings("S", p[2].str);
    try std.testing.expectEqual(@as(i64, 3), s[3].int);
    try std.testing.expectEqual(@as(i64, 3), p[3].int);
    try std.testing.expectEqual(@as(i64, 7), s[4].int);
    try std.testing.expectEqual(@as(i64, 7), p[4].int);
    try std.testing.expectEqual(@as(i64, 11), s[5].int);
    try std.testing.expectEqual(@as(i64, 11), p[5].int);
}

test "UI-state reserve preserves order across a full normal queue" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    clock.init();

    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    const read_file = std.Io.File{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    defer read_file.close(clock.io());

    var core = Core.initForTest(std.testing.allocator);
    core.stdin_file = Stream.fromFile(.{ .handle = fds[1], .flags = .{ .nonblocking = false } });
    core.transport_kind = .pipes;
    try std.testing.expect(core.startWriterThread());
    defer core.stop();

    var n0: rpc.Buf = .empty;
    defer n0.deinit(core.alloc);
    try core.sendRequestHeader(&n0, 10, "nvim_input");
    try rpc.packArray(&n0, core.alloc, 1);
    const n0_prefix_len = n0.items.len + 5;
    const filler = try core.alloc.alloc(u8, Core.MAX_WRITE_QUEUE_SIZE - n0_prefix_len);
    defer core.alloc.free(filler);
    @memset(filler, 'x');
    try rpc.packStr(&n0, core.alloc, filler);
    try std.testing.expectEqual(Core.MAX_WRITE_QUEUE_SIZE, n0.items.len);

    var r1: rpc.Buf = .empty;
    defer r1.deinit(core.alloc);
    try core.sendRequestHeader(&r1, 11, "nvim_ui_set_focus");
    try rpc.packArray(&r1, core.alloc, 1);
    try rpc.packBool(&r1, core.alloc, false);

    var n1: rpc.Buf = .empty;
    defer n1.deinit(core.alloc);
    try core.sendRequestHeader(&n1, 12, "nvim_input");
    try rpc.packArray(&n1, core.alloc, 1);
    try rpc.packStr(&n1, core.alloc, "y");

    // Reproduce the reported failure boundary. N0 consumes the complete
    // normal allowance, but R1 still appends to the same FIFO from reserved
    // capacity. The writer then swaps N0+R1 before later N1 is produced.
    {
        core.write_queue_mu.lockUncancelable(clock.io());
        defer core.write_queue_mu.unlock(clock.io());
        try core.enqueueRawLocked(n0.items, .normal);
        try core.enqueueRawLocked(r1.items, .ui_state);
        try std.testing.expectEqual(Core.MAX_WRITE_QUEUE_SIZE, core.write_queue_normal_bytes);
        try std.testing.expectEqual(r1.items.len, core.write_queue_ui_state_bytes);
        try std.testing.expectEqual(Core.MAX_WRITE_QUEUE_SIZE + r1.items.len, core.write_queue.items.len);
        core.write_queue_cond.signal(clock.io());
    }

    var swap_waits: usize = 0;
    while (swap_waits < 1000) : (swap_waits += 1) {
        core.write_queue_mu.lockUncancelable(clock.io());
        const swapped = core.write_queue_normal_bytes == 0 and
            core.write_queue_ui_state_bytes == 0;
        core.write_queue_mu.unlock(clock.io());
        if (swapped) break;
        std.Io.sleep(clock.io(), .{ .nanoseconds = std.time.ns_per_ms }, .awake) catch {};
    }
    try std.testing.expect(swap_waits < 1000);
    try core.sendRaw(n1.items);

    const total_len = n0.items.len + r1.items.len + n1.items.len;
    const actual = try std.testing.allocator.alloc(u8, total_len);
    defer std.testing.allocator.free(actual);
    const read_stream = Stream.fromFile(read_file);
    var offset: usize = 0;
    while (offset < actual.len) {
        const n = try read_stream.read(actual[offset..]);
        if (n == 0) return error.UnexpectedEndOfStream;
        offset += n;
    }
    var reader = mp.SliceReader{ .data = actual };
    const decoded_n0 = try mp.decode(std.testing.allocator, &reader);
    defer mp.freeValue(std.testing.allocator, decoded_n0);
    const decoded_r1 = try mp.decode(std.testing.allocator, &reader);
    defer mp.freeValue(std.testing.allocator, decoded_r1);
    const decoded_n1 = try mp.decode(std.testing.allocator, &reader);
    defer mp.freeValue(std.testing.allocator, decoded_n1);
    try std.testing.expectEqual(actual.len, reader.i);
    try std.testing.expectEqualStrings("nvim_input", decoded_n0.arr[2].str);
    try std.testing.expectEqualStrings("nvim_ui_set_focus", decoded_r1.arr[2].str);
    try std.testing.expect(!decoded_r1.arr[3].arr[0].bool);
    try std.testing.expectEqualStrings("nvim_input", decoded_n1.arr[2].str);
    try std.testing.expectEqualStrings("y", decoded_n1.arr[3].arr[0].str);
    try std.testing.expect(core.write_queue.capacity <= Core.MAX_TOTAL_WRITE_QUEUE_SIZE);
    try std.testing.expect(core.write_spare_queue.capacity <= Core.MAX_TOTAL_WRITE_QUEUE_SIZE);
    try std.testing.expect(
        core.write_queue.capacity + core.write_spare_queue.capacity <=
            2 * Core.MAX_TOTAL_WRITE_QUEUE_SIZE,
    );
}

test "pending focus and resize preserve publication order" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    clock.init();

    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    const read_file = std.Io.File{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    defer read_file.close(clock.io());

    var core = Core.initForTest(std.testing.allocator);
    core.stdin_file = Stream.fromFile(.{ .handle = fds[1], .flags = .{ .nonblocking = false } });
    core.transport_kind = .pipes;
    try std.testing.expect(core.startWriterThread());
    defer core.stop();

    var expected: rpc.Buf = .empty;
    defer expected.deinit(core.alloc);
    try core.sendRequestHeader(&expected, 1, "nvim_ui_set_focus");
    try rpc.packArray(&expected, core.alloc, 1);
    try rpc.packBool(&expected, core.alloc, false);
    try core.sendRequestHeader(&expected, 2, "nvim_ui_try_resize");
    try rpc.packArray(&expected, core.alloc, 2);
    try rpc.packInt(&expected, core.alloc, 100);
    try rpc.packInt(&expected, core.alloc, 30);
    try core.sendRequestHeader(&expected, 3, "nvim_ui_try_resize");
    try rpc.packArray(&expected, core.alloc, 2);
    try rpc.packInt(&expected, core.alloc, 120);
    try rpc.packInt(&expected, core.alloc, 40);
    try core.sendRequestHeader(&expected, 4, "nvim_ui_set_focus");
    try rpc.packArray(&expected, core.alloc, 1);
    try rpc.packBool(&expected, core.alloc, true);

    core.requestUiSetFocus(false);
    _ = core.resize(30, 100);
    core.pending_resize_mu.lockUncancelable(clock.io());
    core.ui_attached.store(true, .release);
    core.flushPendingUiStateLocked();
    core.pending_resize_mu.unlock(clock.io());

    core.ui_attached.store(false, .release);
    _ = core.resize(40, 120);
    core.requestUiSetFocus(true);
    core.pending_resize_mu.lockUncancelable(clock.io());
    core.ui_attached.store(true, .release);
    core.flushPendingUiStateLocked();
    core.pending_resize_mu.unlock(clock.io());

    const actual = try std.testing.allocator.alloc(u8, expected.items.len);
    defer std.testing.allocator.free(actual);
    const read_stream = Stream.fromFile(read_file);
    var used: usize = 0;
    while (used < actual.len) {
        const n = try read_stream.read(actual[used..]);
        if (n == 0) return error.UnexpectedEndOfStream;
        used += n;
    }
    try std.testing.expectEqualSlices(u8, expected.items, actual);
}

test "writer stop cancels a full unread child pipe" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    clock.init();

    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    const read_file = std.Io.File{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    defer read_file.close(clock.io());

    var core = Core.initForTest(std.testing.allocator);
    core.stdin_file = Stream.fromFile(.{ .handle = fds[1], .flags = .{ .nonblocking = false } });
    core.transport_kind = .pipes;
    try std.testing.expect(core.startWriterThread());

    const payload = try std.testing.allocator.alloc(u8, 512 * 1024);
    defer std.testing.allocator.free(payload);
    @memset(payload, 'x');
    try core.sendRaw(payload);

    // Let the writer fill the kernel pipe and enter its WouldBlock retry.
    std.Io.sleep(clock.io(), .{ .nanoseconds = 20 * std.time.ns_per_ms }, .awake) catch {};
    core.stop();
    try std.testing.expectEqual(@as(u8, 2), core.stop_state.load(.acquire));
}

test "complete visible-grid snapshot reports truncation from one lock state" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    try core.grid.resizeGrid(1, 40, 120);
    var grid_id: i64 = 2;
    while (grid_id < 22) : (grid_id += 1) {
        try core.grid.resizeGrid(grid_id, 4, 8);
        try core.grid.setWinPos(grid_id, 1000 + grid_id, @intCast(grid_id), 0);
    }
    try core.grid.resizeGrid(30, 3, 7);
    try core.grid.putSyntheticExternal(30, .{
        .win = 3000,
        .start_row = 0,
        .start_col = 0,
    });

    var out: [16]c_api.GridInfo = undefined;
    const snapshot = core.tryGetVisibleGridsComplete(&out).?;
    try std.testing.expectEqual(@as(usize, out.len), snapshot.written);
    try std.testing.expectEqual(@as(usize, 22), snapshot.total);
    try std.testing.expectEqual(@as(i64, 1), out[0].grid_id);

    var empty: [0]c_api.GridInfo = .{};
    const count_only = core.tryGetVisibleGridsComplete(&empty).?;
    try std.testing.expectEqual(@as(usize, 0), count_only.written);
    try std.testing.expectEqual(snapshot.total, count_only.total);

    core.grid_mu.lockUncancelable(clock.io());
    defer core.grid_mu.unlock(clock.io());
    try std.testing.expect(core.tryGetVisibleGridsComplete(&out) == null);
}

test "the message anchor walks the cursor's float to the window it hangs off" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    try std.testing.expectEqual(@as(?c_api.MsgAnchor, null), core.msgAnchor());
    try core.grid.resizeGrid(1, 20, 40);
    // External window 3, float 4 inside it anchored to it (as above).
    try core.grid.resizeGrid(3, 10, 30);
    _ = try core.grid.setWinExternalPosAt(3, 43, 5, 7);
    try core.grid.resizeGrid(4, 3, 10);
    try core.grid.setWinFloatPos(4, 44, 5 + 2, 7 + 1, 50, 0, 3, true);

    // Cursor in the float: both the cursor and the anchor are drawn by
    // window 3, and the anchor is that window's root at its origin.
    core.grid.cursor_grid = 4;
    core.publishMsgAnchorLocked();
    const a = core.msgAnchor().?;
    try std.testing.expectEqual(@as(i64, 3), a.cursor_surface);
    try std.testing.expectEqual(@as(i64, 3), a.anchor_surface);
    try std.testing.expectEqual(@as(i64, 3), a.anchor_grid);
    try std.testing.expectEqual(@as(i32, 0), a.start_row);
    try std.testing.expectEqual(@as(i32, 10), a.rows);
    try std.testing.expectEqual(@as(i32, 30), a.cols);

    // Cursor in the main grid; an unknown grid falls back to it too.
    core.grid.cursor_grid = 1;
    core.publishMsgAnchorLocked();
    try std.testing.expectEqual(@as(i64, 1), core.msgAnchor().?.anchor_surface);
    core.grid.cursor_grid = 99;
    core.publishMsgAnchorLocked();
    const u = core.msgAnchor().?;
    try std.testing.expectEqual(@as(i64, 1), u.cursor_surface);
    try std.testing.expectEqual(@as(i64, 1), u.anchor_grid);
    try std.testing.expectEqual(@as(i32, 20), u.rows);

    // The cmdline holding the cursor keeps the window's anchor.
    core.grid.cursor_grid = 4;
    core.publishMsgAnchorLocked();
    core.grid.cursor_grid = grid_mod.CMDLINE_GRID_ID;
    core.publishMsgAnchorLocked();
    try std.testing.expectEqual(@as(i64, 3), core.msgAnchor().?.anchor_grid);
}

test "a float an external window hosts is reported in that window's cells" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    try core.grid.resizeGrid(1, 20, 40);
    // A detached split: external window 3 kept its main-grid origin (5, 7).
    try core.grid.resizeGrid(3, 10, 30);
    _ = try core.grid.setWinExternalPosAt(3, 43, 5, 7);
    // Float 4 at (2, 1) inside it, in the window's own cells.
    try core.grid.resizeGrid(4, 3, 10);
    try core.grid.setWinFloatPos(4, 44, 2, 1, 50, 0, 3, true);

    var out: [4]c_api.GridInfo = undefined;
    const count = core.getVisibleGrids(&out);
    var found: u8 = 0;
    for (out[0..count]) |g| {
        switch (g.grid_id) {
            4 => {
                try std.testing.expectEqual(@as(i64, 3), g.placed_by_surface);
                try std.testing.expectEqual(@as(i32, 2), g.start_row);
                try std.testing.expectEqual(@as(i32, 1), g.start_col);
                try std.testing.expectEqual(@as(i64, 3), g.anchor_grid);
                try std.testing.expectEqual(@as(i32, 0), g.is_external);
            },
            // The window's root: placed by itself at its own origin.
            3 => {
                try std.testing.expectEqual(@as(i64, 3), g.placed_by_surface);
                try std.testing.expectEqual(@as(i32, 0), g.start_row);
                try std.testing.expectEqual(@as(i32, 0), g.start_col);
                try std.testing.expectEqual(@as(i32, 10), g.rows);
                try std.testing.expectEqual(@as(i32, 1), g.is_external);
                try std.testing.expectEqual(@as(i32, 1), g.mouse_enabled);
            },
            1 => {
                try std.testing.expectEqual(@as(i64, 1), g.placed_by_surface);
                try std.testing.expectEqual(@as(i32, 20), g.rows);
                try std.testing.expectEqual(@as(i32, 0), g.is_external);
            },
            else => continue,
        }
        found += 1;
    }
    try std.testing.expectEqual(@as(u8, 3), found);
}

test "the main scrollbar keeps its window while the cursor is on the message grid" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    try core.grid.resizeGrid(1, 20, 40);
    try core.grid.resizeGrid(2, 18, 40);
    try core.grid.setWinPos(2, 1000, 0, 0);
    try core.grid.setViewport(2, 1000, 0, 17, 0, 0, 100, 0);
    // The message grid a ':' command visits: placed on the main surface but
    // never given a viewport.
    try core.grid.resizeGrid(3, 2, 40);
    try core.grid.setWinPos(3, 1001, 18, 0);

    core.grid.setCursor(2, 0, 0);
    try std.testing.expectEqual(@as(?i64, 2), core.tryScrollbarGridForSurface(1));
    core.grid.setCursor(3, 0, 0);
    try std.testing.expectEqual(@as(?i64, 2), core.tryScrollbarGridForSurface(1));
}

test "a grid no surface places reports no placing surface" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    try core.grid.resizeGrid(1, 4, 8);
    // A float whose anchor chain ends at a grid that does not exist: the
    // flush draws it on no surface. The snapshot said the main surface did,
    // so the pointer resolver and the macOS offset builder counted a grid
    // nobody draws.
    try core.grid.resizeGrid(4, 2, 3);
    try core.grid.win_pos.put(core.grid.alloc, 4, .{ .row = 1, .col = 1, .anchor_grid = 99 });

    var out: [2]c_api.GridInfo = undefined;
    const count = core.getVisibleGrids(&out);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(@as(i64, 4), out[1].grid_id);
    try std.testing.expectEqual(@as(i64, 0), out[1].placed_by_surface);
}

test "visible-grid and cursor snapshots saturate hostile stored u32 fields" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    try core.grid.resizeGrid(1, 4, 4);
    // Deliberately non-square: with equal dimensions the margin assertions
    // below read the same number whether the clamp pairs top/bottom with rows
    // and left/right with cols, or swaps them.
    try core.grid.resizeGrid(2, 2, 3);
    try core.grid.win_pos.put(core.grid.alloc, 2, .{
        .row = std.math.maxInt(u32),
        .col = std.math.maxInt(u32),
    });
    try core.grid.viewport_margins.put(core.grid.alloc, 2, .{
        .top = std.math.maxInt(u32),
        .bottom = std.math.maxInt(u32),
        .left = std.math.maxInt(u32),
        .right = std.math.maxInt(u32),
    });

    var out: [2]c_api.GridInfo = undefined;
    const count = core.getVisibleGrids(&out);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(std.math.maxInt(i32), out[1].start_row);
    try std.testing.expectEqual(std.math.maxInt(i32), out[1].start_col);
    // Margins are clamped to the grid on the way out — stricter than the
    // saturating conversion the placement fields fall back to, and the reason
    // they can be stored before the grid that bounds them exists.
    try std.testing.expectEqual(@as(i32, 2), out[1].margin_top);
    try std.testing.expectEqual(@as(i32, 3), out[1].margin_right);

    core.grid.cursor_grid = 1;
    core.grid.cursor_row = std.math.maxInt(u32);
    core.grid.cursor_col = std.math.maxInt(u32);
    const cursor = core.getCursorPosition();
    try std.testing.expectEqual(std.math.maxInt(i32), cursor.row);
    try std.testing.expectEqual(std.math.maxInt(i32), cursor.col);
}

test "cmdline rendering consumes normalized hostile position and indent" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    try core.grid.resizeGrid(1, 4, 8);
    core.ext_cmdline_enabled = true;
    const content = [_]grid_mod.CmdlineChunk{.{ .hl_id = 0, .text = "abc" }};
    try core.grid.setCmdlineShow(
        &content,
        std.math.maxInt(u32),
        ':',
        "",
        std.math.maxInt(u32),
        1,
        0,
    );

    core.notifyCmdlineChanges();
    try std.testing.expect(!core.flush_aborted);
    try std.testing.expect(core.grid.sub_grids.contains(grid_mod.CMDLINE_GRID_ID));
    try std.testing.expectEqual(@as(u32, 3), core.grid.getCmdlineState(1).?.pos);
    try std.testing.expectEqual(@as(u32, 8), core.grid.getCmdlineState(1).?.indent);
}

// ---------------------------------------------------------------------------
// Atlas reclamation eligibility
// ---------------------------------------------------------------------------

const AtlasGcTestCallbacks = struct {
    fn rasterize(_: ?*anyopaque, _: u32, _: u32, _: *c_api.GlyphBitmap) callconv(.c) c_int {
        return 0;
    }
    fn upload(_: ?*anyopaque, _: u32, _: u32, _: u32, _: u32, _: *const c_api.GlyphBitmap) callconv(.c) void {}
    fn create(_: ?*anyopaque, _: u32, _: u32) callconv(.c) void {}
};

/// A core whose main rows are all mirrored and empty, over a packer holding
/// closed shelves from a previous epoch. Nothing references those shelves, so a
/// collection that is allowed to run reclaims them.
fn initCoreForAtlasGcTest(core: *Core, rows: u32) !void {
    core.cb.on_rasterize_glyph = AtlasGcTestCallbacks.rasterize;
    core.cb.on_atlas_upload = AtlasGcTestCallbacks.upload;
    core.cb.on_atlas_create = AtlasGcTestCallbacks.create;

    try core.grid.resize(rows, 4);

    var packer = shelf_packer.ShelfPacker.init(16, 4096);
    _ = packer.alloc(12, 1).?;
    _ = packer.alloc(12, 1).?;
    _ = packer.alloc(12, 1).?;
    packer.beginEpoch();
    core.atlas_packer = packer;
}

fn recycledShelfCount(core: *Core) u32 {
    const packer = &(core.atlas_packer.?);
    var n: u32 = 0;
    var i: u32 = 0;
    while (i < packer.shelf_count) : (i += 1) {
        if (packer.shelves[i].recycled) n += 1;
    }
    return n;
}

test "atlas reclamation runs when the frontend owns no surface" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try initCoreForAtlasGcTest(&core, 4);

    try std.testing.expect(core.collectAtlasGarbage());
    try std.testing.expect(recycledShelfCount(&core) > 0);
}

/// The UV of a glyph on closed shelf `index` of initCoreForAtlasGcTest's
/// packer.
fn shelfUvY(core: *Core, index: u32) f32 {
    const packer = &(core.atlas_packer.?);
    const y: f32 = @floatFromInt(packer.shelves[index].y);
    return (y + 0.5) / @as(f32, @floatFromInt(packer.height));
}

/// A clean 2x2 external window whose two rows are mirrored, both on the
/// packer's first closed shelf.
fn addMirroredExternalSurface(core: *Core, grid_id: i64, with_buffer: bool) !void {
    if (with_buffer) {
        try core.grid.resizeGrid(grid_id, 2, 2);
        try core.grid.external_grids.put(core.alloc, grid_id, .{ .win = grid_id, .start_row = 0, .start_col = 0 });
        const sg = core.grid.sub_grids.getPtr(grid_id).?;
        sg.dirty_all = false;
        if (sg.dirty_rows.bit_length != 0) sg.dirty_rows.unsetAll();
    }
    try core.known_external_grids.put(core.alloc, grid_id, .{ .win = grid_id, .start_row = 0, .start_col = 0, .rows = 2, .cols = 2 });
    const v = [_]c_api.Vertex{mirrorGlyphVert(grid_id, shelfUvY(core, 0))};
    core.recordGlyphMirrorRow(grid_id, 0, 2, &v);
    core.recordGlyphMirrorRow(grid_id, 1, 2, &v);
}

test "atlas reclamation counts a frontend-owned surface like any other grid" {
    // Every surface's rows are mirrored now, so a float or external window is
    // read the way the main grid is. Refusing whenever one existed turned
    // reclamation off for the session under ext_windows, and whenever the
    // cmdline, popupmenu or a message was up, leaving only full resets.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try initCoreForAtlasGcTest(&core, 4);
    try addMirroredExternalSurface(&core, 7, true);

    try std.testing.expect(core.collectAtlasGarbage());
    // The shelf the surface draws from survives; the other goes.
    try std.testing.expect(!core.atlas_packer.?.shelves[0].recycled);
    try std.testing.expect(core.atlas_packer.?.shelves[1].recycled);
}

test "atlas reclamation drops every cached glyph on a reclaimed shelf and keeps the rest" {
    // A reclaimed shelf is about to hold other glyphs; a cache entry still
    // naming it would be a permanent hit drawing whatever lands there next.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.initGlyphCache();
    try initCoreForAtlasGcTest(&core, 4);
    try addMirroredExternalSurface(&core, 7, true);

    const onShelf = struct {
        fn entry(c: *Core, shelf: u32) c_api.GlyphEntry {
            const uv = shelfUvY(c, shelf);
            return .{
                .uv_min = .{ 0, uv },
                .uv_max = .{ 0.5, uv },
                .bbox_origin_px = .{ 0, 0 },
                .bbox_size_px = .{ 4, 1 },
                .advance_px = 4,
                .ascent_px = 1,
                .descent_px = 0,
            };
        }
    };
    // Slot 0 of each cache on the live shelf, slot 1 on a dead one.
    for ([_]u32{ 0, 1 }) |slot| {
        core.glyph_cache_ascii.?[slot] = onShelf.entry(&core, slot);
        core.glyph_valid_ascii.?[slot] = true;
        core.glyph_cache_non_ascii.?[slot] = onShelf.entry(&core, slot);
        core.glyph_keys_non_ascii.?[slot] = 0x1000 + slot;
        core.glyph_cache_by_id.?[slot] = onShelf.entry(&core, slot);
        core.glyph_keys_by_id.?[slot] = 0x2000 + slot;
    }

    try std.testing.expect(core.collectAtlasGarbage());
    try std.testing.expect(!core.atlas_packer.?.shelves[0].recycled);

    try std.testing.expect(core.glyph_valid_ascii.?[0]);
    try std.testing.expect(!core.glyph_valid_ascii.?[1]);
    try std.testing.expectEqual(@as(u64, 0x1000), core.glyph_keys_non_ascii.?[0]);
    try std.testing.expectEqual(GLYPH_CACHE_INVALID_KEY, core.glyph_keys_non_ascii.?[1]);
    try std.testing.expectEqual(@as(u64, 0x2000), core.glyph_keys_by_id.?[0]);
    try std.testing.expectEqual(GLYPH_CACHE_INVALID_KEY, core.glyph_keys_by_id.?[1]);
}

test "atlas reclamation stands down for a surface row it cannot read" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try initCoreForAtlasGcTest(&core, 4);

    // Clean, so not regenerated this flush, and never mirrored.
    try core.grid.resizeGrid(7, 2, 2);
    try core.grid.external_grids.put(core.alloc, 7, .{ .win = 7, .start_row = 0, .start_col = 0 });
    try core.known_external_grids.put(core.alloc, 7, .{ .win = 7, .start_row = 0, .start_col = 0, .rows = 2, .cols = 2 });
    const sg = core.grid.sub_grids.getPtr(7).?;
    sg.dirty_all = false;
    if (sg.dirty_rows.bit_length != 0) sg.dirty_rows.unsetAll();

    try std.testing.expect(!core.collectAtlasGarbage());
    try std.testing.expectEqual(@as(u32, 0), recycledShelfCount(&core));
}

test "atlas reclamation stands down for a surface that outlived its grid buffer" {
    // grid_destroy can drop the GridBuf while the frontend surface is still on
    // screen. With no mirror either, nothing says what it still draws.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try initCoreForAtlasGcTest(&core, 4);

    try core.known_external_grids.put(core.alloc, 7, .{ .win = 7, .start_row = 0, .start_col = 0, .rows = 2, .cols = 2 });
    try std.testing.expect(!core.grid.sub_grids.contains(7));

    try std.testing.expect(!core.collectAtlasGarbage());
    try std.testing.expectEqual(@as(u32, 0), recycledShelfCount(&core));
}

test "a surface that outlived its grid buffer is read from its mirror" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try initCoreForAtlasGcTest(&core, 4);
    try addMirroredExternalSurface(&core, 7, false);
    try std.testing.expect(!core.grid.sub_grids.contains(7));

    try std.testing.expect(core.collectAtlasGarbage());
    try std.testing.expect(!core.atlas_packer.?.shelves[0].recycled);
    try std.testing.expect(core.atlas_packer.?.shelves[1].recycled);

    // Once its mirror cannot be trusted, the collector stands down again.
    var fresh = Core.initForTest(std.testing.allocator);
    defer fresh.deinitForTest();
    try initCoreForAtlasGcTest(&fresh, 4);
    try addMirroredExternalSurface(&fresh, 7, false);
    fresh.glyph_mirror.getPtr(7).?.valid.unset(1);
    try std.testing.expect(!fresh.collectAtlasGarbage());
}

test "a mid-flush collection keeps the shelves of rows this flush rewrote until the next flush" {
    // The frontend shows the committed frame until on_flush_end, and Windows
    // presents atlas uploads before that. Recycling the shelf a rewritten row
    // used to draw from would overwrite glyphs still on screen.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try initCoreForAtlasGcTest(&core, 4);
    try addMirroredExternalSurface(&core, 7, true);
    // Closes shelf 2, so the collection below has a dead shelf to reclaim.
    _ = core.atlas_packer.?.alloc(12, 1).?;

    core.collectAtlasGarbageIfNeeded();
    const v = [_]c_api.Vertex{mirrorGlyphVert(7, shelfUvY(&core, 1))};
    core.recordGlyphMirrorRow(7, 0, 2, &v);
    core.recordGlyphMirrorRow(7, 1, 2, &v);

    try std.testing.expect(core.collectAtlasGarbage());
    try std.testing.expect(!core.atlas_packer.?.shelves[0].recycled);
    try std.testing.expect(!core.atlas_packer.?.shelves[1].recycled);
    try std.testing.expect(core.atlas_packer.?.shelves[2].recycled);

    // The next flush starts from the committed rewrite: shelf 0 is free.
    core.collectAtlasGarbageIfNeeded();
    try std.testing.expect(core.collectAtlasGarbage());
    try std.testing.expect(core.atlas_packer.?.shelves[0].recycled);
}


/// One glyph quad's worth of vertices carrying `uv_y`, for the mirror tests.
fn mirrorGlyphVert(grid_id: i64, uv_y: f32) c_api.Vertex {
    return .{
        .position = .{ 0, 0 },
        .texCoord = .{ 0.5, uv_y },
        .color = .{ 0, 0, 0, 0 },
        .grid_id = grid_id,
        .deco_flags = 0,
        .deco_phase = 0,
    };
}

test "a destroyed grid's glyph mirror is freed, not merely emptied" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    const v = [_]c_api.Vertex{mirrorGlyphVert(7, 0.25)};
    core.recordGlyphMirrorRow(7, 0, 1, &v);
    try std.testing.expect(core.glyph_mirror.contains(7));

    core.removeGlyphMirror(7);
    try std.testing.expect(!core.glyph_mirror.contains(7));
    // Idempotent: destroy is drained once per flush but a grid id can be
    // reported destroyed after its rows are already gone.
    core.removeGlyphMirror(7);
}

test "shiftGlyphMirror moves rows the way the frontend's row-shift does" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    var r: u32 = 0;
    while (r < 4) : (r += 1) {
        const uv: f32 = @as(f32, @floatFromInt(r)) * 0.1 + 0.1;
        const v = [_]c_api.Vertex{mirrorGlyphVert(2, uv)};
        core.recordGlyphMirrorRow(2, r, 4, &v);
    }

    core.shiftGlyphMirror(2, 0, 4, 1);
    const m = core.glyph_mirror.getPtr(2).?;
    // Content moved up: row 0 now shows what row 1 held.
    try std.testing.expectEqual(@as(f32, 0.2), m.rows.items[0].items[0]);
    try std.testing.expectEqual(@as(usize, 0), m.rows.items[3].items.len);
    try std.testing.expect(!m.valid.isSet(3));

    core.shiftGlyphMirror(2, 0, 4, -1);
    try std.testing.expectEqual(@as(f32, 0.2), m.rows.items[1].items[0]);
    try std.testing.expectEqual(@as(usize, 0), m.rows.items[0].items.len);
    try std.testing.expect(!m.valid.isSet(0));
}

test "a row a shift vacated stays live while the frontend may still draw it" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    const v = [_]c_api.Vertex{mirrorGlyphVert(2, 0.75)};
    core.recordGlyphMirrorRow(2, 0, 4, &v);

    // Row 0 leaves through the top; the frontend keeps drawing its retained
    // copy for the sub-row ease, so its shelf must not be reclaimed yet.
    core.shiftGlyphMirror(2, 0, 4, 1);
    try std.testing.expect(core.departedUvIsLive(0.75));

    var i: u8 = 0;
    while (i < retained_shadow_expiry) : (i += 1) core.ageRetainedShadows();
    try std.testing.expect(!core.departedUvIsLive(0.75));
}

test "replacing mirrored rows during a flush allocates nothing" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var core = Core.initForTest(failing.allocator());
    defer core.deinitForTest();

    const old = [_]c_api.Vertex{mirrorGlyphVert(2, 0.25)};
    core.recordGlyphMirrorRow(2, 0, 2, &old);
    core.recordGlyphMirrorRow(2, 1, 2, &old);
    // Flush begin.
    core.collectAtlasGarbageIfNeeded();

    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    const new = [_]c_api.Vertex{mirrorGlyphVert(2, 0.5)};
    core.recordGlyphMirrorRow(2, 0, 2, &new);
    core.recordGlyphMirrorRow(2, 1, 2, &new);
    try std.testing.expect(!core.flush_replaced_uvs_lost);
    try std.testing.expectEqualSlices(f32, &.{ 0.25, 0.25 }, core.flush_replaced_uvs.items);
}

test "a drawable-only resize regenerates nothing" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(4, 10);
    try core.grid.resizeGrid(2, 4, 10);
    try core.grid.setWinPos(2, 102, 0, 0);

    // Cell 2x2 so the drawable can grow by less than a cell without changing
    // the derived rows/cols. 20/2 = 10 cols, 8/2 = 4 rows.
    _ = core.updateLayoutPxLocked(20, 8, 2, 2);
    // Without a live session the resize RPC cannot be accepted, so settle the
    // remembered layout by hand; otherwise grid_dims_changed stays true.
    core.last_layout_rows = 4;
    core.last_layout_cols = 10;
    core.grid.main_buf.dirty_all = false;
    core.grid.sub_grids.getPtr(2).?.dirty_all = false;
    const cursor_rev_before = core.grid.cursor_rev;

    // One pixel wider: same cell size, still 10 cols and 4 rows, so no vertex
    // changes. Positions are grid-local pixels and nothing in vertex generation
    // reads the drawable size, which is what made the wide gate waste a full
    // regeneration on every pixel of a live drag-resize.
    _ = core.updateLayoutPxLocked(21, 8, 2, 2);
    try std.testing.expect(!core.grid.main_buf.dirty_all);
    try std.testing.expect(!core.grid.sub_grids.getPtr(2).?.dirty_all);
    try std.testing.expectEqual(cursor_rev_before, core.grid.cursor_rev);

    // A cell-size change still regenerates every surface.
    _ = core.updateLayoutPxLocked(21, 8, 3, 3);
    try std.testing.expect(core.grid.main_buf.dirty_all);
    try std.testing.expect(core.grid.sub_grids.getPtr(2).?.dirty_all);
    try std.testing.expect(core.grid.cursor_rev != cursor_rev_before);
}

test "a layout update keeps the cmdline max width the frontend supplied" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    _ = core.updateLayoutPxLocked(160, 8, 2, 2);
    try std.testing.expectEqual(@as(u32, 0), core.grid.screen_cols);

    // A linespace-only layout update (same drawable, same cells) used to
    // shrink the monitor-derived width back to the main window's 80.
    core.setScreenColsLocked(200);
    _ = core.updateLayoutPxLocked(160, 8, 2, 2);
    try std.testing.expectEqual(@as(u32, 200), core.grid.screen_cols);
    _ = core.updateLayoutPxLocked(120, 8, 2, 2);
    try std.testing.expectEqual(@as(u32, 200), core.grid.screen_cols);

    core.setScreenColsLocked(0);
    _ = core.updateLayoutPxLocked(120, 8, 2, 2);
    try std.testing.expectEqual(@as(u32, 0), core.grid.screen_cols);
}

test "a window close asked by the frontend names that window and tolerates it being gone" {
    var buf: [96]u8 = undefined;
    // pcall: the window may already be closed, or be the last one (E444);
    // either way the request must not surface an error to the user.
    try std.testing.expectEqualStrings(
        "lua pcall(vim.api.nvim_win_close, 1002, false)",
        formatWinCloseCommand(&buf, 1002).?,
    );
    // No Neovim window behind the grid: nothing to ask.
    try std.testing.expect(formatWinCloseCommand(&buf, 0) == null);
    try std.testing.expect(formatWinCloseCommand(&buf, -3) == null);
}

test "glyph keys of font 0 are unchanged and two fonts never share a key" {
    for ([_]u32{ 0, 1, 0x754C, 0xFFFF_FFFF }) |code| {
        for (0..4) |si| {
            const s: u32 = @intCast(si);
            const k0 = glyphCacheSlotKey(code, s, 0);
            try std.testing.expectEqual((@as(u64, code) << 2) | @as(u64, s), k0.key);
            try std.testing.expectEqual((code *% 2654435761) ^ s, k0.hash);
            const k1 = glyphCacheSlotKey(code, s, 1);
            const k2 = glyphCacheSlotKey(code, s, 2);
            try std.testing.expect(k1.key != k0.key and k2.key != k1.key);
            try std.testing.expect(k1.key != GLYPH_CACHE_INVALID_KEY);
        }
    }
}

test "glyph keys of two fonts differ and an atlas reset clears both" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.initGlyphCache();
    const keys = core.glyph_keys_by_id.?;
    const cache = core.glyph_cache_by_id.?;
    const a = glyphCacheSlotKey(42, 0, 0);
    const b = glyphCacheSlotKey(42, 0, 5);
    const pa = glyphCacheProbe(keys, a.key, a.hash);
    keys[pa.insert] = a.key;
    cache[pa.insert] = std.mem.zeroes(c_api.GlyphEntry);
    const pb = glyphCacheProbe(keys, b.key, b.hash);
    try std.testing.expect(pb.hit == null);
    keys[pb.insert] = b.key;
    core.resetGlyphCacheFlags();
    try std.testing.expect(glyphCacheProbe(keys, a.key, a.hash).hit == null);
    try std.testing.expect(glyphCacheProbe(keys, b.key, b.hash).hit == null);
}

test "per-grid fonts are off unless every font callback is present" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try std.testing.expect(!core.perGridFontsEnabled());
    const S = struct {
        fn load(_: ?*anyopaque, _: u32, _: [*]const u8, _: usize, _: f32, w: *u32, h: *u32) callconv(.c) c_int {
            w.* = 5;
            h.* = 10;
            return 1;
        }
        fn release(_: ?*anyopaque, _: u32) callconv(.c) void {}
        fn gridFont(_: ?*anyopaque, _: i64, _: u32, _: u32, _: u32, _: u32, _: u32) callconv(.c) void {}
        fn shape(_: ?*anyopaque, _: u32, _: [*]const u32, _: usize, _: u32, _: [*]u32, _: [*]u32, _: [*]i32, _: [*]i32, _: [*]i32, _: usize) callconv(.c) usize {
            return 0;
        }
        fn raster(_: ?*anyopaque, _: u32, _: u32, _: u32, _: *c_api.GlyphBitmap) callconv(.c) c_int {
            return 0;
        }
    };
    core.cb.on_font_slot_load = S.load;
    core.cb.on_font_slot_release = S.release;
    core.cb.on_grid_font = S.gridFont;
    core.cb.on_shape_text_run_ex = S.shape;
    core.cb.on_rasterize_glyph_ex = S.raster;
    try std.testing.expect(!core.perGridFontsEnabled());
    core.cb.on_rasterize_glyph_by_id_ex = S.raster;
    try std.testing.expect(core.perGridFontsEnabled());
}

test "glyph rasterization dispatches font 0 to the old callback and others to the ex one" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    const S = struct {
        var legacy_calls: u32 = 0;
        var ex_font: u32 = 0;
        fn legacy(_: ?*anyopaque, _: u32, _: u32, _: *c_api.GlyphBitmap) callconv(.c) c_int {
            legacy_calls += 1;
            return 0;
        }
        fn ex(_: ?*anyopaque, font_id: u32, _: u32, _: u32, _: *c_api.GlyphBitmap) callconv(.c) c_int {
            ex_font = font_id;
            return 0;
        }
        fn upload(_: ?*anyopaque, _: u32, _: u32, _: u32, _: u32, _: *const c_api.GlyphBitmap) callconv(.c) void {}
        fn create(_: ?*anyopaque, _: u32, _: u32) callconv(.c) void {}
    };
    core.cb.on_rasterize_glyph = S.legacy;
    core.cb.on_rasterize_glyph_ex = S.ex;
    core.cb.on_atlas_upload = S.upload;
    core.cb.on_atlas_create = S.create;
    _ = core.ensureGlyphPhase2(0, 'A', 0, .none);
    try std.testing.expectEqual(@as(u32, 1), S.legacy_calls);
    _ = core.ensureGlyphPhase2(4, 'B', 0, .none);
    try std.testing.expectEqual(@as(u32, 1), S.legacy_calls);
    try std.testing.expectEqual(@as(u32, 4), S.ex_font);
}

const FontTestState = struct {
    loads: u32 = 0,
    releases: u32 = 0,
    last_grid_font: u32 = 0,
    last_extent_w: u32 = 0,
    last_extent_h: u32 = 0,
    fail: bool = false,
    fn load(ctx: ?*anyopaque, _: u32, utf8: [*]const u8, len: usize, scale: f32, w: *u32, h: *u32) callconv(.c) c_int {
        const s: *FontTestState = @ptrCast(@alignCast(ctx.?));
        s.loads += 1;
        if (s.fail) return 0;
        const big: f32 = if (std.mem.indexOf(u8, utf8[0..len], "\t28") != null) 2.0 else 1.0;
        w.* = @intFromFloat(@round(10.0 * big * scale));
        h.* = @intFromFloat(@round(20.0 * big * scale));
        return 1;
    }
    fn release(ctx: ?*anyopaque, _: u32) callconv(.c) void {
        const s: *FontTestState = @ptrCast(@alignCast(ctx.?));
        s.releases += 1;
    }
    fn gridFont(ctx: ?*anyopaque, _: i64, font_id: u32, _: u32, _: u32, ext_w: u32, ext_h: u32) callconv(.c) void {
        const s: *FontTestState = @ptrCast(@alignCast(ctx.?));
        s.last_grid_font = font_id;
        s.last_extent_w = ext_w;
        s.last_extent_h = ext_h;
    }
    fn shape(_: ?*anyopaque, _: u32, _: [*]const u32, _: usize, _: u32, _: [*]u32, _: [*]u32, _: [*]i32, _: [*]i32, _: [*]i32, _: usize) callconv(.c) usize {
        return 0;
    }
    fn raster(_: ?*anyopaque, _: u32, _: u32, _: u32, _: *c_api.GlyphBitmap) callconv(.c) c_int {
        return 0;
    }
    fn arm(self: *FontTestState, core: *Core) void {
        core.ctx = self;
        core.cb.on_font_slot_load = load;
        core.cb.on_font_slot_release = release;
        core.cb.on_grid_font = gridFont;
        core.cb.on_shape_text_run_ex = shape;
        core.cb.on_rasterize_glyph_ex = raster;
        core.cb.on_rasterize_glyph_by_id_ex = raster;
        core.cell_w_px = 10;
        core.cell_h_px = 20;
    }
};

fn splitWithFrame(core: *Core) !void {
    try core.grid.resizeGrid(1, 24, 80);
    try core.grid.resizeGrid(2, 10, 40);
    try core.grid.setWinPos(2, 1000, 0, 0);
    core.grid.noteWinFrame(2, 1000, 10, 40);
}

fn seedFontCaches(core: *Core, font_id: u32) GlyphCacheSlotKey {
    const k = glyphCacheSlotKey(42, 0, font_id);
    const keys = core.glyph_keys_by_id.?;
    keys[glyphCacheProbe(keys, k.key, k.hash).insert] = k.key;
    return k;
}

test "a recycled or reloaded font id never hits the previous font's caches" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.initGlyphCache();
    var s = FontTestState{};
    s.arm(&core);
    try splitWithFrame(&core);
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true, .zonvie_scale = 0.5 });
    const id = core.grid.grid_fonts.get(2).?.font_id;
    var k = seedFontCaches(&core, id);
    var gen = core.font_generation;
    // Released, then the same id handed to another font.
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true });
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true, .zonvie_scale = 0.25 });
    try std.testing.expectEqual(id, core.grid.grid_fonts.get(2).?.font_id);
    try std.testing.expect(glyphCacheProbe(core.glyph_keys_by_id.?, k.key, k.hash).hit == null);
    try std.testing.expect(core.font_generation != gen);
    // The same id reloaded at a new size after a global change.
    k = seedFontCaches(&core, id);
    gen = core.font_generation;
    core.noteGlobalCellChangeLocked();
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true, .zonvie_scale = 0.25 });
    try std.testing.expectEqual(id, core.grid.grid_fonts.get(2).?.font_id);
    try std.testing.expect(glyphCacheProbe(core.glyph_keys_by_id.?, k.key, k.hash).hit == null);
    try std.testing.expect(core.font_generation != gen);
}

test "a full OS resize queue re-queries every external resize grid" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var s = FontTestState{};
    s.arm(&core);
    try armTestWriter(&core);
    defer core.writer_thread = null;
    try core.grid.resizeGrid(1, 24, 80);
    try core.grid.resizeGrid(4, 10, 40);
    try std.testing.expect(try core.grid.setWinExternalPos(4, 1002));
    core.applyWindowFontLocked(.{ .win = 1002, .valid = true, .zonvie_scale = 0.5 });
    core.grid.font_query_wanted.clearRetainingCapacity();
    // Fill the queue with other grids so grid 4's entry is the one lost.
    var g: i64 = 100;
    while (g < 100 + @as(i64, core.os_resize_pending.len) - 1) : (g += 1) core.requestTryResizeGrid(g, 5, 5);
    core.requestTryResizeGrid(4, 30, 100);
    core.requestTryResizeGrid(200, 5, 5);
    core.drainOsResizesLocked();
    try std.testing.expectEqualSlices(i64, &.{1002}, core.grid.font_query_wanted.items);
}

test "a font scale on a split requests the cells that fill its frame" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var s = FontTestState{};
    s.arm(&core);
    try splitWithFrame(&core);
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true, .zonvie_scale = 0.5 });
    const gf = core.grid.grid_fonts.get(2).?;
    try std.testing.expectEqual(grid_mod.FontMode.resize, gf.mode);
    try std.testing.expectEqual(@as(u32, 20), gf.req.?.rows); // 10*20/10
    try std.testing.expectEqual(@as(u32, 80), gf.req.?.cols); // 40*10/5
    try std.testing.expectEqual(@as(u32, 1), s.loads);
    try std.testing.expect(s.last_grid_font != 0);
}

test "no resend when the computed size equals the last request" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var s = FontTestState{};
    s.arm(&core);
    try splitWithFrame(&core);
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true, .zonvie_scale = 0.5 });
    const sent = core.font_resize_requests;
    try std.testing.expectEqual(@as(u64, 1), sent);
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true, .zonvie_scale = 0.5 });
    try std.testing.expectEqual(sent, core.font_resize_requests);
    try std.testing.expectEqual(@as(u32, 1), s.loads);
}

test "clearing the variables releases the slot and asks for the frame back" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var s = FontTestState{};
    s.arm(&core);
    try splitWithFrame(&core);
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true, .zonvie_scale = 0.5 });
    try std.testing.expect(core.grid.grid_fonts.contains(2));
    const sent = core.font_resize_requests;
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true });
    try std.testing.expect(!core.grid.grid_fonts.contains(2));
    try std.testing.expectEqual(@as(u32, 1), s.releases);
    try std.testing.expectEqual(sent + 1, core.font_resize_requests);
    try std.testing.expectEqual(@as(u32, 0), core.last_font_resize_rows);
    try std.testing.expectEqual(@as(u32, 0), s.last_grid_font);
}

test "a failed font load falls back to the global font and sends no resize" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var s = FontTestState{ .fail = true };
    s.arm(&core);
    try splitWithFrame(&core);
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true, .guifont = "Nope:h12" });
    try std.testing.expectEqual(@as(u32, 1), s.loads);
    try std.testing.expect(!core.grid.grid_fonts.contains(2));
    try std.testing.expectEqual(@as(u64, 0), core.font_resize_requests);
    // The frontend holds no face for a load that returned 0.
    try std.testing.expectEqual(@as(u32, 0), s.releases);
}

test "a failed load on a grid with a font keeps the previous font and sends no resize" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var s = FontTestState{};
    s.arm(&core);
    try splitWithFrame(&core);
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true, .zonvie_scale = 0.5 });
    const before = core.grid.grid_fonts.get(2).?;
    const sent = core.font_resize_requests;
    s.fail = true;
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true, .guifont = "Nope:h12" });
    try std.testing.expectEqual(@as(u32, 2), s.loads);
    const after = core.grid.grid_fonts.get(2).?;
    try std.testing.expectEqual(before.font_id, after.font_id);
    try std.testing.expectEqual(before.req, after.req);
    try std.testing.expectEqual(sent, core.font_resize_requests);
    try std.testing.expectEqual(@as(u32, 0), s.releases);
    try std.testing.expectEqual(@as(u32, 1), core.font_slots.slot(before.font_id).refcount);
}

test "a font entry left by another window on a reused grid id is not inherited" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var s = FontTestState{};
    s.arm(&core);
    try splitWithFrame(&core);
    // Grid 2 still carries window 999's request for the same size.
    const old = try core.font_slots.acquire("", 0.5);
    core.font_slots.markLoaded(old.font_id, 5, 10);
    try core.grid.grid_fonts.put(core.alloc, 2, .{ .win_id = 999, .font_id = old.font_id, .mode = .resize, .cell_w_px = 5, .cell_h_px = 10, .frame_rows = 10, .frame_cols = 40, .req = .{ .rows = 20, .cols = 80 } });
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true, .zonvie_scale = 0.5 });
    const gf = core.grid.grid_fonts.get(2).?;
    try std.testing.expectEqual(@as(i64, 1000), gf.win_id);
    try std.testing.expectEqual(@as(u64, 1), core.font_resize_requests);
    try std.testing.expectEqual(@as(u32, 20), core.last_font_resize_rows);
}

test "neovide_font_scale on a float is scale_view, on a split ignored, and zonvie_* wins" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var s = FontTestState{};
    s.arm(&core);
    try splitWithFrame(&core);
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true, .neovide_scale = 0.5 });
    try std.testing.expect(!core.grid.grid_fonts.contains(2));
    try core.grid.resizeGrid(3, 4, 20);
    try core.grid.setWinFloatPos(3, 1001, 1, 1, 50, 0, 1, true);
    core.applyWindowFontLocked(.{ .win = 1001, .valid = true, .neovide_scale = 0.5 });
    const gf = core.grid.grid_fonts.get(3).?;
    try std.testing.expectEqual(grid_mod.FontMode.scale_view, gf.mode);
    try std.testing.expect(gf.req == null);
    try std.testing.expectEqual(@as(u64, 0), core.font_resize_requests);
    try std.testing.expectEqual(@as(u32, 100), gf.extent_w_px); // 20 cols * 5 px
    core.applyWindowFontLocked(.{ .win = 1001, .valid = true, .zonvie_scale = 2.0, .neovide_scale = 0.5 });
    try std.testing.expectEqual(grid_mod.FontMode.font_view, core.grid.grid_fonts.get(3).?.mode);
}

test "a NaN neovide_font_scale is clamped before it reaches the slot" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var s = FontTestState{};
    s.arm(&core);
    try core.grid.resizeGrid(1, 24, 80);
    try core.grid.resizeGrid(3, 4, 20);
    try core.grid.setWinFloatPos(3, 1001, 1, 1, 50, 0, 1, true);
    core.applyWindowFontLocked(.{ .win = 1001, .valid = true, .neovide_scale = std.math.nan(f64) });
    const gf = core.grid.grid_fonts.get(3).?;
    try std.testing.expectEqual(@as(f32, 1.0), core.font_slots.slot(gf.font_id).scale);
}

test "font_view draws a float's logical cells in its font and never resizes it" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var s = FontTestState{};
    s.arm(&core);
    try core.grid.resizeGrid(1, 24, 80);
    try core.grid.resizeGrid(3, 4, 20);
    try core.grid.setWinFloatPos(3, 1001, 1, 1, 50, 0, 1, true);
    core.applyWindowFontLocked(.{ .win = 1001, .valid = true, .zonvie_scale = 0.5 });
    const gf = core.grid.grid_fonts.get(3).?;
    try std.testing.expectEqual(grid_mod.FontMode.font_view, gf.mode);
    // Logical 4x20 kept; extent = logical x the 5x10 px font cell, a
    // footprint of 2x10 global cells (10x20 px).
    try std.testing.expectEqual(@as(u32, 100), gf.extent_w_px);
    try std.testing.expectEqual(@as(u32, 40), gf.extent_h_px);
    try std.testing.expectEqual(@as(u32, 2), gf.frame_rows);
    try std.testing.expectEqual(@as(u32, 10), gf.frame_cols);
    try std.testing.expect(gf.req == null);
    try std.testing.expectEqual(@as(u64, 0), core.font_resize_requests);
    // Clearing a float sends nothing either.
    core.applyWindowFontLocked(.{ .win = 1001, .valid = true });
    try std.testing.expect(!core.grid.grid_fonts.contains(3));
    try std.testing.expectEqual(@as(u64, 0), core.font_resize_requests);
}

test "an external window in resize mode clears back to its size in global cells" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var s = FontTestState{};
    s.arm(&core);
    try core.grid.resizeGrid(1, 24, 80);
    try core.grid.resizeGrid(4, 10, 40);
    try std.testing.expect(try core.grid.setWinExternalPos(4, 1002));
    core.applyWindowFontLocked(.{ .win = 1002, .valid = true, .zonvie_scale = 0.5 });
    const gf = core.grid.grid_fonts.get(4).?;
    try std.testing.expectEqual(grid_mod.FontMode.resize, gf.mode);
    try std.testing.expectEqual(@as(u32, 20), gf.req.?.rows);
    try std.testing.expectEqual(@as(u32, 80), gf.req.?.cols);
    // Neovim answered; the OS window still covers 10x40 global cells.
    try core.grid.resizeGrid(4, 20, 80);
    const sent = core.font_resize_requests;
    core.applyWindowFontLocked(.{ .win = 1002, .valid = true });
    try std.testing.expectEqual(sent + 1, core.font_resize_requests);
    try std.testing.expectEqual(@as(u32, 10), core.last_font_resize_rows);
    try std.testing.expectEqual(@as(u32, 40), core.last_font_resize_cols);
}

test "an external window OS resize in grid cells is not taken for a frame change" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var s = FontTestState{};
    s.arm(&core);
    try armTestWriter(&core);
    defer core.writer_thread = null;
    try core.grid.resizeGrid(1, 24, 80);
    try core.grid.resizeGrid(4, 10, 40);
    try std.testing.expect(try core.grid.setWinExternalPos(4, 1002));
    core.applyWindowFontLocked(.{ .win = 1002, .valid = true, .zonvie_scale = 0.5 });
    try core.grid.resizeGrid(4, 20, 80);
    core.grid.font_query_wanted.clearRetainingCapacity();
    // The frontend divides the new OS window by the grid's 5x10 px cell.
    // The UI thread records it without grid_mu; the font state changes
    // only when the RPC thread drains it before the next batch.
    const before = core.grid.grid_fonts.get(4).?;
    core.requestTryResizeGrid(4, 30, 100);
    try std.testing.expectEqual(before.req, core.grid.grid_fonts.get(4).?.req);
    core.drainOsResizesLocked();
    try core.grid.resizeGrid(4, 30, 100);
    core.settleFontGridResizesLocked();
    try std.testing.expectEqual(@as(usize, 0), core.grid.font_query_wanted.items.len);
    const gf = core.grid.grid_fonts.get(4).?;
    try std.testing.expectEqual(@as(u32, 15), gf.frame_rows); // 30*10/20
    try std.testing.expectEqual(@as(u32, 50), gf.frame_cols); // 100*5/10
    // The frontend clips and hit-tests by the new extent.
    try std.testing.expectEqual(@as(u32, 500), s.last_extent_w); // 100*5
    try std.testing.expectEqual(@as(u32, 300), s.last_extent_h); // 30*10
    // Clearing gives back the OS window's size in global cells.
    core.applyWindowFontLocked(.{ .win = 1002, .valid = true });
    try std.testing.expectEqual(@as(u32, 15), core.last_font_resize_rows);
    try std.testing.expectEqual(@as(u32, 50), core.last_font_resize_cols);
}

test "an external window's OS size survives its winbar and a font re-query" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var s = FontTestState{};
    s.arm(&core);
    try armTestWriter(&core);
    defer core.writer_thread = null;
    try core.grid.resizeGrid(1, 24, 80);
    try core.grid.resizeGrid(4, 10, 40);
    try std.testing.expect(try core.grid.setWinExternalPos(4, 1002));
    try core.grid.setViewportMargins(4, 1, 0, 0, 0);
    core.applyWindowFontLocked(.{ .win = 1002, .valid = true, .zonvie_scale = 0.5 });
    // 10 global rows hold 20 font rows. An external window is a float:
    // its request is the whole grid, winbar included (winfloat.c).
    try std.testing.expectEqual(@as(u32, 20), core.last_font_resize_rows);
    try core.grid.resizeGrid(4, 20, 80);
    // A 39-row OS window, an odd grid whose frame rounds up to 20 global
    // rows (40 font rows).
    core.requestTryResizeGrid(4, 39, 101);
    core.drainOsResizesLocked();
    try std.testing.expectEqual(@as(u32, 39), core.grid.grid_fonts.get(4).?.req.?.rows);
    core.grid.font_query_wanted.clearRetainingCapacity();
    try core.grid.resizeGrid(4, 39, 101);
    core.settleFontGridResizesLocked();
    try std.testing.expectEqual(@as(usize, 0), core.grid.font_query_wanted.items.len);
    // The extent covers the whole grid, winbar included.
    try std.testing.expectEqual(@as(u32, 390), core.grid.grid_fonts.get(4).?.extent_h_px);
    // A re-query of the same font (WinResized) must not ask for another
    // size or move the extent to the rounded-up frame.
    const sent = core.font_resize_requests;
    core.applyWindowFontLocked(.{ .win = 1002, .valid = true, .zonvie_scale = 0.5 });
    try std.testing.expectEqual(sent, core.font_resize_requests);
    try std.testing.expectEqual(@as(u32, 390), core.grid.grid_fonts.get(4).?.extent_h_px);
    try std.testing.expectEqual(@as(u32, 390), s.last_extent_h);
}

test "an external window Neovim resizes itself takes that size as its frame" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var s = FontTestState{};
    s.arm(&core);
    try core.grid.resizeGrid(1, 24, 80);
    try core.grid.resizeGrid(4, 10, 40);
    try std.testing.expect(try core.grid.setWinExternalPos(4, 1002));
    core.applyWindowFontLocked(.{ .win = 1002, .valid = true, .zonvie_scale = 0.5 });
    try core.grid.resizeGrid(4, 20, 80);
    core.settleFontGridResizesLocked();
    try std.testing.expectEqual(@as(u32, 200), s.last_extent_h); // the request answered
    core.grid.font_query_wanted.clearRetainingCapacity();
    // :resize 30 inside the window: no request of ours.
    const sent = core.font_resize_requests;
    try core.grid.resizeGrid(4, 30, 80);
    core.settleFontGridResizesLocked();
    const gf = core.grid.grid_fonts.get(4).?;
    try std.testing.expectEqual(@as(u32, 30), gf.req.?.rows);
    try std.testing.expectEqual(@as(u32, 15), gf.frame_rows); // 30*10/20
    try std.testing.expectEqual(@as(u32, 300), gf.extent_h_px);
    try std.testing.expectEqual(@as(u32, 300), s.last_extent_h);
    try std.testing.expectEqual(sent, core.font_resize_requests);
    try std.testing.expectEqual(@as(usize, 0), core.grid.font_query_wanted.items.len);
}

test "clearing an external window's font gives back its whole grid, winbar included" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var s = FontTestState{};
    s.arm(&core);
    try core.grid.resizeGrid(1, 24, 80);
    try core.grid.resizeGrid(4, 10, 40);
    try std.testing.expect(try core.grid.setWinExternalPos(4, 1002));
    try core.grid.setViewportMargins(4, 1, 0, 0, 0);
    core.applyWindowFontLocked(.{ .win = 1002, .valid = true, .zonvie_scale = 0.5 });
    try core.grid.resizeGrid(4, 20, 80);
    core.applyWindowFontLocked(.{ .win = 1002, .valid = true });
    // The float's request is the 10-row grid the window had.
    try std.testing.expectEqual(@as(u32, 10), core.last_font_resize_rows);
    try std.testing.expectEqual(@as(u32, 40), core.last_font_resize_cols);
}

test "a global cell change re-requests every font grid and reloads derived slots" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var s = FontTestState{};
    s.arm(&core);
    try splitWithFrame(&core);
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true, .zonvie_scale = 0.5 });
    core.grid.font_query_wanted.clearRetainingCapacity();
    _ = core.updateLayoutPxLocked(800, 480, 12, 24);
    try std.testing.expectEqualSlices(i64, &.{1000}, core.grid.font_query_wanted.items);
    core.takeFontQueriesLocked(0);
    try std.testing.expectEqualSlices(i64, &.{1000}, core.font_query_outbox.items);
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true, .zonvie_scale = 0.5 });
    try std.testing.expectEqual(@as(u32, 2), s.loads);
}

test "slots of destroyed grids are released after the batch" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var s = FontTestState{};
    s.arm(&core);
    try splitWithFrame(&core);
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true, .zonvie_scale = 0.5 });
    try core.grid.destroyGrid(2);
    core.drainFontReleasesLocked();
    try std.testing.expectEqual(@as(u32, 1), s.releases);
    try std.testing.expectEqual(@as(usize, 0), core.grid.font_releases_pending.items.len);
}

test "grid render answers the global cell for a grid without a font" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 8;
    core.cell_h_px = 16;
    const r = core.gridRender(5);
    try std.testing.expectEqual(@as(u32, 8), r.cell_w_px);
    try std.testing.expectEqual(@as(u32, 0), r.font_id);
    try std.testing.expect(r.mode == null);
}

test "grid render answers a font grid's own cell and font" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var s = FontTestState{};
    s.arm(&core);
    try splitWithFrame(&core);
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true, .zonvie_scale = 0.5 });
    const r = core.gridRender(2);
    try std.testing.expectEqual(@as(u32, 5), r.cell_w_px);
    try std.testing.expect(r.font_id != 0);
    try std.testing.expect(r.mode.? == .resize);
}

test "the frame reported for a font grid is its footprint in global cells" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var s = FontTestState{};
    s.arm(&core);
    try splitWithFrame(&core);
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true, .zonvie_scale = 0.5 });
    try core.grid.resizeGrid(2, 20, 80);
    const info = core.gridInfoLocked(2, 20, 80, core.grid.win_pos.get(2), false);
    try std.testing.expectEqual(@as(i32, 10), info.rows);
    try std.testing.expectEqual(@as(i32, 40), info.cols);
    // Margins and the scroll rule stay in the grid's own rows.
    try std.testing.expectEqual(@as(i32, 20), info.grid_rows);
}

test "an east-anchored scale_view float is hit where the layout draws it" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 10;
    core.cell_h_px = 20;
    // 20 columns of 5 px placed at global column 10: the layout keeps its
    // right edge on global column 30, so it is drawn over x [200, 300).
    try core.grid.resizeGrid(3, 2, 20);
    try core.grid.win_pos.put(core.alloc, 3, .{ .row = 1, .col = 10, .anchor_grid = 1, .anchor_east = true });
    try core.grid.grid_fonts.put(core.alloc, 3, .{ .win_id = 1003, .font_id = 2, .mode = .scale_view, .cell_w_px = 5, .cell_h_px = 10, .frame_rows = 1, .frame_cols = 10 });
    const info = core.gridInfoLocked(3, 2, 20, core.grid.win_pos.get(3), false);
    try std.testing.expectEqual(@as(i32, 20), info.start_col);
    try std.testing.expectEqual(@as(i32, 10), info.cols);
    try std.testing.expectEqual(@as(i32, 1), info.start_row);
}

test "font resizes are queued under the lock and sent after it" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var s = FontTestState{};
    s.arm(&core);
    try splitWithFrame(&core);
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true, .zonvie_scale = 0.5 });
    try std.testing.expectEqual(@as(usize, 1), core.font_resize_outbox.items.len);
    try std.testing.expectEqual(@as(u32, 20), core.font_resize_outbox.items[0].rows);
    core.sendFontResizes();
    try std.testing.expectEqual(@as(usize, 0), core.font_resize_outbox.items.len);
}

// ui.c ui_grid_resize: 0x0 on a non-floating window clears w_*_request; on a
// floating one it sets config width/height to MAX(0, 1) = 1x1. The request
// survives win_config_float (window.c win_set_inner_size reads it).
test "a split's request is never released with 0x0 to a float, and is released once it is a split again" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var s = FontTestState{};
    s.arm(&core);
    try splitWithFrame(&core);
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true, .zonvie_scale = 0.5 });
    const sent = core.font_resize_requests;
    // nvim_win_set_config turned the split into a float; its font is unset.
    try core.grid.setWinFloatPos(2, 1000, 1, 1, 50, 0, 1, true);
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true });
    try std.testing.expect(!core.grid.grid_fonts.contains(2));
    try std.testing.expectEqual(sent, core.font_resize_requests);
    // Back to a split: the held request is released.
    try core.grid.setWinPos(2, 1000, 0, 0);
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true });
    try std.testing.expectEqual(sent + 1, core.font_resize_requests);
    try std.testing.expectEqual(@as(u32, 0), core.last_font_resize_rows);
    try std.testing.expectEqual(@as(u32, 0), core.last_font_resize_cols);
    // Released once only.
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true });
    try std.testing.expectEqual(sent + 1, core.font_resize_requests);
}

test "a held split that becomes external is released once, and not under ext_windows" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var s = FontTestState{};
    s.arm(&core);
    try splitWithFrame(&core);
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true, .zonvie_scale = 0.5 });
    // Neovim's answer to the font's request.
    try core.grid.resizeGrid(2, 20, 80);
    core.settleFontGridResizesLocked();
    try std.testing.expect(core.grid.split_request_held.contains(2));
    // Still a split: nothing to release.
    core.takeExternalSplitReleasesLocked();
    try std.testing.expectEqual(@as(usize, 0), core.split_release_outbox.items.len);
    // <C-w>ge: the request survives into the external float.
    _ = try core.grid.setWinExternalPos(2, 1000);
    core.ext_windows_enabled = true;
    core.takeExternalSplitReleasesLocked();
    try std.testing.expectEqual(@as(usize, 0), core.split_release_outbox.items.len);
    core.ext_windows_enabled = false;
    core.takeExternalSplitReleasesLocked();
    try std.testing.expectEqual(@as(usize, 1), core.split_release_outbox.items.len);
    const r = core.split_release_outbox.items[0];
    try std.testing.expectEqual(@as(i64, 2), r.grid_id);
    try std.testing.expectEqual(@as(i64, 1000), r.win);
    try std.testing.expectEqual(@as(u32, 20), r.rows);
    try std.testing.expectEqual(@as(u32, 80), r.cols);
    try std.testing.expect(!core.grid.split_request_held.contains(2));
    // Released once only.
    core.takeExternalSplitReleasesLocked();
    try std.testing.expectEqual(@as(usize, 1), core.split_release_outbox.items.len);
    core.split_release_outbox.clearRetainingCapacity();
}

// window.c: win_pos height is w_height (view + winbar); w_height_request
// sets the view height (win_set_inner_size), so the grid is request + winbar.
test "a resized split with a winbar requests a view that leaves room for the winbar" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var s = FontTestState{};
    s.arm(&core);
    try splitWithFrame(&core);
    try core.grid.viewport_margins.put(core.grid.alloc, 2, .{ .top = 1, .bottom = 0, .left = 0, .right = 0 });
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true, .zonvie_scale = 0.5 });
    try std.testing.expectEqual(@as(u32, 19), core.last_font_resize_rows); // 10*20/10 - 1
    try std.testing.expectEqual(@as(u32, 80), core.last_font_resize_cols);
    // Neovim's answer is view + winbar rows: not a frame change.
    core.grid.font_query_wanted.clearRetainingCapacity();
    try core.grid.resizeGrid(2, 20, 80);
    core.settleFontGridResizesLocked();
    try std.testing.expectEqual(@as(usize, 0), core.grid.font_query_wanted.items.len);
}

test "a split that becomes a float re-reads its font when it is a split again with the same frame" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try splitWithFrame(&core);
    try core.grid.setWinFloatPos(2, 1000, 1, 1, 50, 0, 1, true);
    core.grid.font_query_wanted.clearRetainingCapacity();
    try core.grid.setWinPos(2, 1000, 0, 0);
    core.grid.noteWinFrame(2, 1000, 10, 40);
    try std.testing.expectEqualSlices(i64, &.{1000}, core.grid.font_query_wanted.items);
}

test "a split grid_resize missing the last request re-reads the font, a matching echo does not" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var s = FontTestState{};
    s.arm(&core);
    try splitWithFrame(&core);
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true, .zonvie_scale = 0.5 });
    core.grid.font_query_wanted.clearRetainingCapacity();
    try core.grid.resizeGrid(2, 20, 80);
    core.settleFontGridResizesLocked();
    try std.testing.expectEqual(@as(usize, 0), core.grid.font_query_wanted.items.len);
    try core.grid.resizeGrid(2, 18, 80);
    core.settleFontGridResizesLocked();
    try std.testing.expectEqualSlices(i64, &.{1000}, core.grid.font_query_wanted.items);
    // The re-read recomputes from the frame and asks again.
    const sent = core.font_resize_requests;
    core.takeFontQueriesLocked(0);
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true, .zonvie_scale = 0.5 });
    try std.testing.expectEqual(sent, core.font_resize_requests);
    core.grid.noteWinFrame(2, 1000, 9, 40);
    core.applyWindowFontLocked(.{ .win = 1000, .valid = true, .zonvie_scale = 0.5 });
    try std.testing.expectEqual(sent + 1, core.font_resize_requests);
    try std.testing.expectEqual(@as(u32, 18), core.last_font_resize_rows);
}

fn countTryResizeRequests(core: *const Core) usize {
    return std.mem.count(u8, core.write_queue.items, "nvim_ui_try_resize_grid");
}

/// A writer that accepts requests into `write_queue` (flush.zig
/// armTestTransport). The test must set `core.writer_thread = null` before
/// deinit and never call stop().
fn armTestWriter(core: *Core) !void {
    const Dummy = struct {
        fn run() void {}
    };
    var t = try std.Thread.spawn(.{}, Dummy.run, .{});
    t.join();
    core.writer_thread = t;
}

test "an external window's OS resizes go out one at a time, the newest after each answer" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    // A writer that accepts the requests (see flush.zig armTestTransport).
    const Dummy = struct {
        fn run() void {}
    };
    var t = try std.Thread.spawn(.{}, Dummy.run, .{});
    t.join();
    core.writer_thread = t;
    defer core.writer_thread = null;

    core.requestTryResizeGrid(4, 10, 40);
    core.requestTryResizeGrid(4, 11, 40);
    core.requestTryResizeGrid(4, 12, 40);
    try std.testing.expectEqual(@as(usize, 1), countTryResizeRequests(&core));
    // The window is at 12 rows; framing it to the 10 answered would jump.
    try std.testing.expect(core.osResizeOutstanding(4, 10, 40));
    try std.testing.expect(core.osResizeOutstanding(4, 12, 40));
    try std.testing.expect(!core.osResizeOutstanding(5, 10, 40));

    // The answer sends the newest size only.
    try std.testing.expect(core.osResizeAnswered(core.os_resizes[0].msgid) != null);
    try std.testing.expectEqual(@as(usize, 2), countTryResizeRequests(&core));
    try std.testing.expect(!core.osResizeOutstanding(4, 12, 40));
    try std.testing.expect(core.osResizeOutstanding(4, 10, 40));

    // Its answer leaves nothing outstanding and sends nothing more.
    try std.testing.expect(core.osResizeAnswered(core.os_resizes[0].msgid) != null);
    try std.testing.expectEqual(@as(usize, 2), countTryResizeRequests(&core));
    try std.testing.expectEqual(@as(u8, 0), core.os_resizes_len);
    try std.testing.expect(!core.osResizeOutstanding(4, 10, 40));
    try std.testing.expect(core.osResizeAnswered(12345) == null);
}

test "an OS resize that cannot be sent leaves nothing in flight" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.requestTryResizeGrid(4, 10, 40);
    try std.testing.expectEqual(@as(u8, 0), core.os_resizes_len);
    try std.testing.expect(!core.osResizeOutstanding(4, 10, 40));
}

// grid.c win_grid_alloc: one grid_resize per screen update, with the size the
// window ended at. A WinResized autocmd's `:resize` runs before that update
// (normal.c normal_check), so the answer to an OS request carries the
// autocmd's size, not the request's.
test "an OS request Neovim answers with another size adopts that size, unless a newer request is out" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var s = FontTestState{};
    s.arm(&core);
    try armTestWriter(&core);
    defer core.writer_thread = null;
    try core.grid.resizeGrid(1, 24, 80);
    try core.grid.resizeGrid(4, 10, 40);
    try std.testing.expect(try core.grid.setWinExternalPos(4, 1002));
    core.applyWindowFontLocked(.{ .win = 1002, .valid = true, .zonvie_scale = 0.5 });
    try core.grid.resizeGrid(4, 20, 80);
    core.settleFontGridResizesLocked();
    // Request 30 rows; the window's autocmd settles on 25.
    core.requestTryResizeGrid(4, 30, 100);
    core.drainOsResizesLocked();
    try std.testing.expect(core.osResizeAnswered(core.os_resizes[0].msgid) != null);
    try core.grid.resizeGrid(4, 25, 100);
    core.settleFontGridResizesLocked();
    const gf = core.grid.grid_fonts.get(4).?;
    try std.testing.expect(!gf.os_answer_pending);
    try std.testing.expectEqual(grid_mod.WinFrame{ .rows = 25, .cols = 100 }, gf.req.?);
    try std.testing.expectEqual(@as(u32, 250), s.last_extent_h);
    // Request 40, then 42 before Neovim answers: the answer to 40 (here
    // clamped to 38) is not the window's size; 42's answer is.
    core.requestTryResizeGrid(4, 40, 100);
    core.drainOsResizesLocked();
    core.requestTryResizeGrid(4, 42, 100);
    try std.testing.expect(core.osResizeAnswered(core.os_resizes[0].msgid) != null);
    core.drainOsResizesLocked();
    try core.grid.resizeGrid(4, 38, 100);
    core.settleFontGridResizesLocked();
    try std.testing.expectEqual(grid_mod.WinFrame{ .rows = 42, .cols = 100 }, core.grid.grid_fonts.get(4).?.req.?);
    try std.testing.expectEqual(@as(u32, 420), s.last_extent_h);
    try std.testing.expect(core.osResizeAnswered(core.os_resizes[0].msgid) != null);
    try core.grid.resizeGrid(4, 42, 100);
    core.settleFontGridResizesLocked();
    try std.testing.expect(!core.grid.grid_fonts.get(4).?.os_answer_pending);
}

test "an OS request at the grid's size, or one Neovim refuses, leaves no answer pending" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var s = FontTestState{};
    s.arm(&core);
    try armTestWriter(&core);
    defer core.writer_thread = null;
    try core.grid.resizeGrid(1, 24, 80);
    try core.grid.resizeGrid(4, 10, 40);
    try std.testing.expect(try core.grid.setWinExternalPos(4, 1002));
    core.applyWindowFontLocked(.{ .win = 1002, .valid = true, .zonvie_scale = 0.5 });
    try core.grid.resizeGrid(4, 20, 80);
    core.settleFontGridResizesLocked();
    // ui.c ui_grid_resize: a float at that size already gets no grid_resize.
    core.requestTryResizeGrid(4, 20, 80);
    core.drainOsResizesLocked();
    try std.testing.expect(!core.grid.grid_fonts.get(4).?.os_answer_pending);
    try std.testing.expect(core.osResizeAnswered(core.os_resizes[0].msgid) != null);
    // A refused request: the error response clears what the drain would set.
    core.requestTryResizeGrid(4, 30, 100);
    const id = core.os_resizes[0].msgid;
    var top = [_]mp.Value{ .{ .int = 1 }, .{ .int = id }, .{ .str = "refused" }, .nil };
    rpc_session.handleRpcResponse(&core, &top);
    core.drainOsResizesLocked();
    try std.testing.expect(!core.grid.grid_fonts.get(4).?.os_answer_pending);
    try std.testing.expectEqual(@as(u8, 0), core.os_resizes_len);
    // Neovim's own `:resize` afterwards is adopted, not swallowed as an answer.
    try core.grid.resizeGrid(4, 25, 80);
    core.settleFontGridResizesLocked();
    try std.testing.expectEqual(grid_mod.WinFrame{ .rows = 25, .cols = 80 }, core.grid.grid_fonts.get(4).?.req.?);
}

test "hlGroupMask sets bit i for the i-th wanted name present in names" {
    try std.testing.expectEqual(@as(u32, 0b10), Core.hlGroupMask(&.{ "Normal", "@markup.quote" }, &.{ "@markup.heading.1", "@markup.quote" }));
    try std.testing.expectEqual(@as(u32, 0), Core.hlGroupMask(&.{"Normal"}, &.{"@markup.quote"}));
    try std.testing.expectEqual(@as(u32, 0b11), Core.hlGroupMask(&.{ "B", "A" }, &.{ "A", "B" }));
}

test "a Treesitter group with a language suffix matches the group it falls back to" {
    const names: []const []const u8 = &.{"@markup.heading.1.markdown"};
    try std.testing.expectEqual(@as(u32, 0b11), Core.hlGroupMask(names, &.{ "@markup.heading.1", "@markup.heading" }));
    // Only at a dot boundary, and never the other way round.
    try std.testing.expectEqual(@as(u32, 0), Core.hlGroupMask(names, &.{"@markup.heading.10"}));
    try std.testing.expectEqual(@as(u32, 0), Core.hlGroupMask(names, &.{"@markup.head"}));
    try std.testing.expectEqual(@as(u32, 0), Core.hlGroupMask(&.{"@markup"}, &.{"@markup.quote"}));
}

test "packShaderHlUnlink is an nvim_exec_lua notification with the names in order" {
    var buf: rpc.Buf = .empty;
    defer buf.deinit(std.testing.allocator);
    try Core.packShaderHlUnlink(&buf, std.testing.allocator, &.{ "markdownH1", "@markup.quote" });
    // [2, "nvim_exec_lua", [chunk, [[names...]]]]
    try std.testing.expectEqualSlices(u8, &.{ 0x93, 0x02, 0xad }, buf.items[0..3]);
    try std.testing.expectEqualStrings("nvim_exec_lua", buf.items[3..16]);
    const a = std.mem.indexOf(u8, buf.items, "\xaamarkdownH1").?;
    const b = std.mem.indexOf(u8, buf.items, "\xad@markup.quote").?;
    try std.testing.expect(a < b);
    try std.testing.expectEqual(buf.items.len, b + 14);
    try std.testing.expectEqualSlices(u8, &.{ 0x91, 0x92 }, buf.items[a - 2 .. a]);
}

test "the unlink call waits for attach, goes once, and an unchanged declaration sends nothing" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var buf: rpc.Buf = .empty;
    defer buf.deinit(std.testing.allocator);
    // Never declared: nothing, attached or not.
    core.ui_attached.store(true, .seq_cst);
    try std.testing.expect(!core.takeShaderHlUnlinkLocked(&buf));
    core.setShaderHlGroupsLocked("void main() {}\n");
    try std.testing.expect(!core.takeShaderHlUnlinkLocked(&buf));
    core.ui_attached.store(false, .seq_cst);

    core.setShaderHlGroupsLocked("// @zonvie-hl-groups: markdownH1\n");
    try std.testing.expect(!core.takeShaderHlUnlinkLocked(&buf));
    try std.testing.expectEqual(@as(usize, 0), buf.items.len);
    // Attach sends the queued call once.
    core.ui_attached.store(true, .seq_cst);
    core.markShaderHlUnlinkPendingLocked();
    try std.testing.expect(core.takeShaderHlUnlinkLocked(&buf));
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "markdownH1") != null);
    buf.clearRetainingCapacity();
    try std.testing.expect(!core.takeShaderHlUnlinkLocked(&buf));
    core.setShaderHlGroupsLocked("// @zonvie-hl-groups: markdownH1\n");
    try std.testing.expect(!core.takeShaderHlUnlinkLocked(&buf));

    // Emptied after a send: one call with no names (clears the augroup).
    core.setShaderHlGroupsLocked("void main() {}\n");
    try std.testing.expect(core.takeShaderHlUnlinkLocked(&buf));
    try std.testing.expectEqualSlices(u8, &.{ 0x91, 0x90 }, buf.items[buf.items.len - 2 ..]);
    buf.clearRetainingCapacity();
    // A later attach has nothing left to clear.
    core.markShaderHlUnlinkPendingLocked();
    try std.testing.expect(!core.takeShaderHlUnlinkLocked(&buf));
}

test "the Tree-sitter layer rides behind the unlink call while a marker is declared, then once to tear down" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var buf: rpc.Buf = .empty;
    defer buf.deinit(std.testing.allocator);
    core.ui_attached.store(true, .seq_cst);
    const layer_head = Core.shader_ts_layer_lua[0..40];

    // No marker among the names: the layer is not sent.
    core.setShaderHlGroupsLocked("// @zonvie-hl-groups: Comment\n");
    try std.testing.expect(core.takeShaderHlUnlinkLocked(&buf));
    try std.testing.expect(std.mem.indexOf(u8, buf.items, layer_head) == null);
    buf.clearRetainingCapacity();

    // A marker: the layer follows the unlink call, with the markers only.
    core.setShaderHlGroupsLocked("// @zonvie-hl-groups: Comment ZonvieTsErrorRow ZonvieTsFnB0\n");
    try std.testing.expect(core.takeShaderHlUnlinkLocked(&buf));
    const layer_at = std.mem.indexOf(u8, buf.items, layer_head).?;
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "\xa7Comment").? < layer_at);
    const tail = buf.items[layer_at + Core.shader_ts_layer_lua.len ..];
    try std.testing.expectEqualSlices(u8, &.{ 0x91, 0x92 }, tail[0..2]);
    try std.testing.expectEqualStrings("\xb0ZonvieTsErrorRow\xacZonvieTsFnB0", tail[2..]);
    buf.clearRetainingCapacity();

    // The last marker dropped: one layer call with no names, then none.
    core.setShaderHlGroupsLocked("// @zonvie-hl-groups: Comment\n");
    try std.testing.expect(core.takeShaderHlUnlinkLocked(&buf));
    try std.testing.expect(std.mem.indexOf(u8, buf.items, layer_head) != null);
    try std.testing.expectEqualSlices(u8, &.{ 0x91, 0x90 }, buf.items[buf.items.len - 2 ..]);
    buf.clearRetainingCapacity();
    core.setShaderHlGroupsLocked("// @zonvie-hl-groups: Comment Normal\n");
    try std.testing.expect(core.takeShaderHlUnlinkLocked(&buf));
    try std.testing.expect(std.mem.indexOf(u8, buf.items, layer_head) == null);
}

test "a mask rebuild that changes an existing id marks every surface dirty" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 2, 4);
    try core.hl.defineWithNames(1, .{}, &.{"Comment"});
    core.setShaderInputsEnabledLocked(c_api.SHADER_INPUT_CELL_TEXT);
    core.setShaderHlGroupsLocked("// @zonvie-hl-groups: Comment @markup.quote\n");
    try std.testing.expectEqual(@as(u32, 0b01), core.shaderHlMask(1));
    core.grid.clearDirty();
    // A new id past the table is no change: no cell shows it yet.
    try core.hl.defineWithNames(2, .{}, &.{"@markup.quote"});
    core.refreshShaderTexelSources(true, true);
    try std.testing.expectEqual(@as(u32, 0b10), core.shaderHlMask(2));
    try std.testing.expect(!core.grid.main_buf.anyDirty());
    // `:colorscheme` relinks id 1: its cells must be resent.
    try core.hl.defineWithNames(1, .{}, &.{"@markup.quote"});
    core.refreshShaderTexelSources(true, true);
    try std.testing.expectEqual(@as(u32, 0b10), core.shaderHlMask(1));
    try std.testing.expect(core.grid.main_buf.anyDirty());
    // Dropping every declared group empties the table and resends.
    core.grid.clearDirty();
    core.setShaderHlGroupsLocked("void main() {}\n");
    try std.testing.expectEqual(@as(usize, 0), core.shader_hl_masks.items.len);
    try std.testing.expect(core.grid.main_buf.anyDirty());
}

test "attr ids defined past the mask table are appended without a rebuild, and agree with one" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 2, 4);
    core.setShaderInputsEnabledLocked(c_api.SHADER_INPUT_CELL_TEXT);
    try core.hl.defineWithNames(1, .{}, &.{"Comment"});
    core.setShaderHlGroupsLocked("// @zonvie-hl-groups: Comment ZonvieTsFnB0 ZonvieTsFnB1\n");
    try std.testing.expectEqual(@as(usize, 2), core.shader_hl_masks.items.len);
    core.grid.clearDirty();
    core.hl.groups_changed = false;
    core.hl.first_named_min = std.math.maxInt(u32);

    // New ids, as a redraw defines them: the table grows by them alone, and
    // no cell is resent (none shows them yet).
    try core.hl.defineWithNames(2, .{}, &.{ "Comment", "ZonvieTsFnB0" });
    try core.hl.defineWithNames(5, .{}, &.{ "ZonvieTsFnB1", "ZonvieTsFnB0" });
    try std.testing.expectEqual(@as(u32, 2), core.hl.first_named_min);
    try std.testing.expect(!core.hl.defined_ids_regrouped);
    core.refreshShaderTexelSources(true, false);
    try std.testing.expectEqual(@as(usize, 6), core.shader_hl_masks.items.len);
    try std.testing.expectEqual(@as(u32, 0b001), core.shaderHlMask(1));
    try std.testing.expectEqual(@as(u32, 0b011), core.shaderHlMask(2));
    try std.testing.expectEqual(@as(u32, 0), core.shaderHlMask(3));
    try std.testing.expectEqual(@as(u32, 0b110), core.shaderHlMask(5));
    try std.testing.expect(!core.grid.main_buf.anyDirty());

    // A full rebuild gives the same table.
    var appended: [6]u32 = undefined;
    @memcpy(&appended, core.shader_hl_masks.items);
    core.rebuildShaderHlMasks();
    try std.testing.expectEqualSlices(u32, &appended, core.shader_hl_masks.items);

    // An id inside the table that gets its first names is not an append.
    core.hl.first_named_min = std.math.maxInt(u32);
    try core.hl.defineWithNames(3, .{}, &.{"Comment"});
    try std.testing.expect(core.hl.first_named_min < core.shader_hl_masks.items.len);
}

test "a first declaration of groups resends cells already on screen" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 2, 4);
    try core.hl.defineWithNames(1, .{}, &.{"Comment"});
    core.grid.putCell(0, 0, 'c', 1);
    core.setShaderInputsEnabledLocked(c_api.SHADER_INPUT_CELL_TEXT);
    core.grid.clearDirty();
    core.setShaderHlGroupsLocked("// @zonvie-hl-groups: Comment\n");
    try std.testing.expect(core.grid.main_buf.anyDirty());
    // The same declaration again is no change.
    core.grid.clearDirty();
    core.setShaderHlGroupsLocked("// @zonvie-hl-groups: Comment\n");
    try std.testing.expect(!core.grid.main_buf.anyDirty());
}

test "a nameless id later given a declared group resends its cells" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 2, 4);
    try core.hl.defineWithNames(1, .{}, &.{"Comment"});
    core.setShaderInputsEnabledLocked(c_api.SHADER_INPUT_CELL_TEXT);
    core.setShaderHlGroupsLocked("// @zonvie-hl-groups: Comment @markup.quote\n");
    try core.hl.defineWithNames(7, .{}, &.{});
    core.refreshShaderTexelSources(true, true);
    try std.testing.expectEqual(@as(u32, 0), core.shaderHlMask(7));
    core.grid.putCell(0, 0, 'q', 7);
    core.grid.clearDirty();
    try core.hl.defineWithNames(7, .{}, &.{"@markup.quote"});
    core.refreshShaderTexelSources(true, true);
    try std.testing.expectEqual(@as(u32, 0b10), core.shaderHlMask(7));
    try std.testing.expect(core.grid.main_buf.anyDirty());
}

test "new default colours resend every surface's text only while cell text is on" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 2, 4);
    core.grid.clearDirty();
    core.hl.setDefaults(0x111111, 0x222222, null);
    core.refreshShaderTexelSources(false, false);
    try std.testing.expect(!core.grid.main_buf.anyDirty());
    core.setShaderInputsEnabledLocked(c_api.SHADER_INPUT_CELL_TEXT);
    core.refreshShaderTexelSources(false, false);
    try std.testing.expect(core.grid.main_buf.anyDirty());
}

test "with cursor attr 0 the shader colours swap the defaults" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.hl.setDefaults(0x112233, 0x445566, null);
    core.hl.default_colors_changed = false; // published regardless
    core.grid.cursor_attr_id = 0;
    core.refreshShaderTexelSources(false, false);
    const s = core.shader_colors.read();
    try std.testing.expectEqual(@as(u32, 0x112233), s.default_fg);
    try std.testing.expectEqual(@as(u32, 0x445566), s.default_bg);
    try std.testing.expectEqual(s.default_fg, s.cursor);
    try std.testing.expectEqual(s.default_bg, s.cursor_text);
}

test "a cursor attr gives the cursor its bg and the cursor text its fg" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.hl.setDefaults(0x112233, 0x445566, null);
    try core.hl.define(7, 0xAA0000, 0x00BB00, null, false, 0, .{}, false);
    core.grid.cursor_attr_id = 7;
    core.publishShaderColors();
    const s = core.shader_colors.read();
    try std.testing.expectEqual(@as(u32, 0x00BB00), s.cursor);
    try std.testing.expectEqual(@as(u32, 0xAA0000), s.cursor_text);
}

test "a redefined cursor attr is republished by the next flush without a cursor emission" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.hl.define(7, 0xAA0000, 0x00BB00, null, false, 0, .{}, false);
    core.grid.cursor_attr_id = 7;
    core.publishShaderColors();
    try core.hl.define(7, 0xAA0000, 0x0000CC, null, false, 0, .{}, false);
    core.refreshShaderTexelSources(false, false);
    try std.testing.expectEqual(@as(u32, 0x0000CC), core.shader_colors.read().cursor);
}

test "a mode change of the cursor attr is republished by the next flush" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.hl.setDefaults(0x112233, 0x445566, null);
    try core.hl.define(9, 0x010101, 0x020202, null, false, 0, .{}, false);
    core.refreshShaderTexelSources(false, false);
    try std.testing.expectEqual(@as(u32, 0x112233), core.shader_colors.read().cursor);
    // What applyModeInfo does on mode_change / mode_info_set.
    core.grid.cursor_attr_id = 9;
    core.refreshShaderTexelSources(false, false);
    try std.testing.expectEqual(@as(u32, 0x020202), core.shader_colors.read().cursor);
    try std.testing.expectEqual(@as(u32, 0x010101), core.shader_colors.read().cursor_text);
}

test "a shader colour read never returns a mix of two snapshots" {
    var sc: ShaderColors = .{};
    var stop = std.atomic.Value(bool).init(false);
    const Writer = struct {
        fn run(c: *ShaderColors, st: *std.atomic.Value(bool)) void {
            var i: u32 = 1;
            while (!st.load(.acquire)) : (i = (i + 1) & 0xFFFFFF) {
                c.write(.{ .default_fg = i, .default_bg = i, .cursor = i, .cursor_text = i });
            }
        }
    };
    const t = try std.Thread.spawn(.{}, Writer.run, .{ &sc, &stop });
    var n: usize = 0;
    while (n < 200_000) : (n += 1) {
        const s = sc.read();
        if (s.default_fg == 0xFFFFFF and s.default_bg == 0) continue; // initial value
        try std.testing.expect(s.default_fg == s.default_bg and s.default_bg == s.cursor and s.cursor == s.cursor_text);
    }
    stop.store(true, .release);
    t.join();
}

fn testHlDecl(alloc: std.mem.Allocator, prefix: []const u8, n: usize) ![]u8 {
    var list: std.ArrayListUnmanaged(u8) = .empty;
    errdefer list.deinit(alloc);
    try list.appendSlice(alloc, "// @zonvie-hl-groups:");
    for (0..n) |i| {
        const piece = try std.fmt.allocPrint(alloc, " {s}{d}", .{ prefix, i });
        defer alloc.free(piece);
        try list.appendSlice(alloc, piece);
    }
    try list.appendSlice(alloc, "\n");
    return list.toOwnedSlice(alloc);
}

test "shader hl: a chain defined after the default declaration reads its own bits shifted" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.setShaderHlGroupsLocked("// @zonvie-hl-groups: Comment\n");
    _ = try core.shader_registry.define("a", &.{"// @zonvie-hl-groups: String Comment\n"}, .from_config);
    core.syncShaderHlFromRegistryLocked();
    try std.testing.expectEqual(@as(usize, 3), core.shader_hl_groups.items.len);
    try core.hl.defineWithNames(1, .{}, &.{"Comment"});
    try core.hl.defineWithNames(2, .{}, &.{"String"});
    core.rebuildShaderHlMasks();
    try std.testing.expectEqual(@as(u32, 0b101), core.shaderHlMask(1));
    try std.testing.expectEqual(@as(u32, 0b010), core.shaderHlMask(2));
}

test "shader hl: a free bit matches no attr, not even a dotted name" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    _ = try core.shader_registry.define("a", &.{"// @zonvie-hl-groups: X\n"}, .from_config);
    _ = try core.shader_registry.define("b", &.{"// @zonvie-hl-groups: Y\n"}, .from_config);
    try std.testing.expect(core.shader_registry.undefine("a"));
    core.syncShaderHlFromRegistryLocked();
    try std.testing.expectEqual(@as(usize, 2), core.shader_hl_groups.items.len);
    try std.testing.expectEqual(@as(usize, 0), core.shader_hl_groups.items[0].len);
    try core.hl.defineWithNames(1, .{}, &.{".foo"});
    try core.hl.defineWithNames(2, .{}, &.{"X"});
    try core.hl.defineWithNames(3, .{}, &.{"Y"});
    core.rebuildShaderHlMasks();
    try std.testing.expectEqual(@as(u32, 0), core.shaderHlMask(1));
    try std.testing.expectEqual(@as(u32, 0), core.shaderHlMask(2));
    try std.testing.expectEqual(@as(u32, 0b10), core.shaderHlMask(3));
    try std.testing.expectEqual(@as(u32, 0), Core.hlGroupMask(&.{".foo"}, &.{""}));
}

test "shader hl: the unlink call names each group once and skips free bits" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var buf: rpc.Buf = .empty;
    defer buf.deinit(std.testing.allocator);
    core.ui_attached.store(true, .seq_cst);
    _ = try core.shader_registry.define("a", &.{"// @zonvie-hl-groups: X Y\n"}, .from_config);
    _ = try core.shader_registry.define("b", &.{"// @zonvie-hl-groups: Y Z\n"}, .from_config);
    core.syncShaderHlFromRegistryLocked();
    try std.testing.expect(core.takeShaderHlUnlinkLocked(&buf));
    try std.testing.expectEqualSlices(u8, "\x93\xa1X\xa1Y\xa1Z", buf.items[buf.items.len - 7 ..]);
    buf.clearRetainingCapacity();

    try std.testing.expect(core.shader_registry.undefine("a"));
    core.syncShaderHlFromRegistryLocked();
    try std.testing.expect(core.takeShaderHlUnlinkLocked(&buf));
    try std.testing.expectEqualSlices(u8, "\x92\xa1Y\xa1Z", buf.items[buf.items.len - 5 ..]);
}

test "shader hl: an unchanged table marks nothing dirty and schedules no unlink" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 2, 4);
    core.setShaderInputsEnabledLocked(c_api.SHADER_INPUT_CELL_TEXT);
    core.grid.clearDirty();
    _ = try core.shader_registry.define("a", &.{"void mainImage(){}"}, .from_config);
    core.syncShaderHlFromRegistryLocked();
    try std.testing.expect(!core.shader_hl_unlink_pending);
    try std.testing.expect(!core.grid.main_buf.anyDirty());
    try std.testing.expectEqual(@as(usize, 0), core.shader_hl_groups.items.len);
}

test "shader inputs: the effective flags are the frontend's ORed with the registry's" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 2, 4);
    _ = try core.shader_registry.define("a", &.{"void mainImage(){ uint t = zonvieCellText; }"}, .from_config);
    // A chain that is only defined costs no input.
    core.setShaderInputsEnabledLocked(0);
    try std.testing.expect(!core.grid.cell_text_enabled);
    try std.testing.expect(!core.grid.shader_inputs_enabled);
    try std.testing.expect(core.shader_registry.setActive(.{ .named = "a" }));
    core.setShaderInputsEnabledLocked(0);
    try std.testing.expect(core.grid.cell_text_enabled);
    // A shader that reads cell text also reads cell ages.
    try std.testing.expect(core.grid.shader_inputs_enabled);
    try std.testing.expectEqual(@as(u32, 0), core.shader_default_input_flags);
    try std.testing.expect(core.shader_registry.undefine("a"));
    core.setShaderInputsEnabledLocked(0);
    try std.testing.expect(!core.grid.cell_text_enabled);
    try std.testing.expect(!core.grid.shader_inputs_enabled);
    core.setShaderInputsEnabledLocked(c_api.SHADER_INPUT_CELL_AGE);
    try std.testing.expect(!core.grid.cell_text_enabled);
    try std.testing.expect(core.grid.shader_inputs_enabled);
    try std.testing.expectEqual(c_api.SHADER_INPUT_CELL_AGE, core.shader_default_input_flags);
}

test "shader hl: a default declaration that does not fit sets the overflow mark" {
    const alloc = std.testing.allocator;
    var core = Core.initForTest(alloc);
    defer core.deinitForTest();
    const thirty = try testHlDecl(alloc, "a", 30);
    defer alloc.free(thirty);
    _ = try core.shader_registry.define("a", &.{thirty}, .from_config);
    core.syncShaderHlFromRegistryLocked();
    const five = try testHlDecl(alloc, "d", 5);
    defer alloc.free(five);
    core.setShaderHlGroupsLocked(five);
    try std.testing.expect(core.shader_default_hl_overflow);
    try std.testing.expectEqual(@as(usize, 30), core.shader_hl_groups.items.len);
    try std.testing.expect(core.shader_registry.undefine("a"));
    core.setShaderHlGroupsLocked("// @zonvie-hl-groups: d0 d1\n");
    try std.testing.expect(!core.shader_default_hl_overflow);
    try std.testing.expectEqual(@as(usize, 2), core.shader_hl_groups.items.len);
}

/// Counts on_shader_chains_changed. The core in these tests is not attached,
/// so every zonvie.shader._result call stays in shader_nvim_out, which the
/// tests read as the captured send buffer.
const ShaderRpcProbe = struct {
    fires: usize = 0,

    fn onChanged(ctx: ?*anyopaque) callconv(.c) void {
        const self: *ShaderRpcProbe = @ptrCast(@alignCast(ctx.?));
        self.fires += 1;
    }

    fn install(self: *ShaderRpcProbe, core: *Core) void {
        core.cb.on_shader_chains_changed = onChanged;
        core.ctx = self;
    }
};

fn shaderNotify(core: *Core, method: []const u8, arg: mp.Value) void {
    var params = [_]mp.Value{arg};
    var top = [_]mp.Value{ .{ .int = 2 }, .{ .str = method }, .{ .arr = &params } };
    rpc_session.handleRpcNotification(core, std.testing.allocator, &top);
}

fn shaderNotifyWin(core: *Core, name_value: mp.Value, win: i64) void {
    var params = [_]mp.Value{ name_value, .{ .int = win } };
    var top = [_]mp.Value{ .{ .int = 2 }, .{ .str = "zonvie_shader_use" }, .{ .arr = &params } };
    rpc_session.handleRpcNotification(core, std.testing.allocator, &top);
}

fn shaderNotifyDefine(core: *Core, name: []const u8, sources: []const []const u8) void {
    var srcs: [16]mp.Value = undefined;
    for (sources, 0..) |s, i| srcs[i] = .{ .str = s };
    var pairs = [_]mp.Pair{
        .{ .key = .{ .str = "name" }, .val = .{ .str = name } },
        .{ .key = .{ .str = "sources" }, .val = .{ .arr = srcs[0..sources.len] } },
    };
    shaderNotify(core, "zonvie_shader_define", .{ .map = &pairs });
}

fn sentContains(core: *const Core, needle: []const u8) bool {
    return std.mem.indexOf(u8, core.shader_nvim_out.items, needle) != null;
}

test "shader inputs: the first use of a chain that reads cell text resends every row once, by itself" {
    const Probe = struct {
        rows: usize = 0,
        fires: usize = 0,
        fn onText(ctx: ?*anyopaque, _: *const c_api.zonvie_cell_text_row) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.rows += 1;
        }
        fn onChanged(ctx: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.fires += 1;
        }
        fn onRow(_: ?*anyopaque, _: i64, _: u32, _: u32, _: ?[*]const c_api.Vertex, _: usize, _: u32, _: u32, _: u32) callconv(.c) void {}
    };
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 2, 4);
    core.drawable_w_px = 4;
    core.drawable_h_px = 2;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    var probe: Probe = .{};
    core.ctx = &probe;
    core.cb.on_vertices_row = Probe.onRow;
    core.cb.on_cell_text_row = Probe.onText;
    core.cb.on_shader_chains_changed = Probe.onChanged;
    core.ui_attached.store(true, .seq_cst);
    // Idle: everything on screen has been flushed, nothing is dirty.
    var fctx = flush.FlushCtx{ .core = &core };
    try fctx.onFlush(2, 4);
    try std.testing.expectEqual(@as(usize, 0), probe.rows);

    const src = "void mainImage(){ uint t = zonvieCellText; }";
    shaderNotifyDefine(&core, "a", &.{src});
    try std.testing.expectEqual(@as(usize, 1), probe.fires);
    // Defined only: the input stays off and nothing is resent.
    try std.testing.expect(!core.grid.cell_text_enabled);
    try std.testing.expectEqual(@as(usize, 0), probe.rows);

    shaderNotify(&core, "zonvie_shader_use", .{ .str = "a" });
    try std.testing.expectEqual(@as(usize, 2), probe.fires);
    try std.testing.expect(core.grid.cell_text_enabled);
    // The core ran the flush itself: both rows, once.
    try std.testing.expectEqual(@as(usize, 2), probe.rows);

    // Leaving the chain and selecting it again resends nothing.
    shaderNotify(&core, "zonvie_shader_use", .nil);
    shaderNotify(&core, "zonvie_shader_use", .{ .str = "a" });
    try std.testing.expectEqual(@as(usize, 4), probe.fires);
    try std.testing.expect(core.grid.cell_text_enabled);
    try std.testing.expectEqual(@as(usize, 2), probe.rows);

    // The same definition again changes nothing and resends nothing.
    shaderNotifyDefine(&core, "a", &.{src});
    try std.testing.expectEqual(@as(usize, 4), probe.fires);
    try std.testing.expectEqual(@as(usize, 2), probe.rows);

    // Undefined, the input turns off without a flush.
    shaderNotify(&core, "zonvie_shader_undefine", .{ .str = "a" });
    try std.testing.expect(!core.grid.cell_text_enabled);
    try std.testing.expectEqual(@as(usize, 2), probe.rows);
}

test "shader rpc: define stores the chain and fires the callback once" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var probe: ShaderRpcProbe = .{};
    probe.install(&core);
    shaderNotifyDefine(&core, "a", &.{ "void mainImage(){}", "// @zonvie-hl-groups: X\nvoid mainImage(){}" });
    try std.testing.expectEqual(@as(usize, 1), probe.fires);
    const c = core.shader_registry.find("a").?;
    try std.testing.expectEqual(@as(usize, 2), c.sources.len);
    try std.testing.expectEqual(@as(u32, 1), c.generation);
    try std.testing.expectEqual(shader_registry.PreserveAlpha.from_config, c.preserve_alpha);
    // The highlight table follows the define at once.
    try std.testing.expectEqual(@as(usize, 1), core.shader_hl_groups.items.len);
    try std.testing.expectEqualStrings("X", core.shader_hl_groups.items[0]);
    try std.testing.expectEqual(@as(usize, 0), core.shader_nvim_out.items.len);
}

test "shader rpc: an identical define fires no callback, keeps the generation, and repeats only a settled result" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var probe: ShaderRpcProbe = .{};
    probe.install(&core);
    shaderNotifyDefine(&core, "a", &.{"void mainImage(){}"});
    const rev = core.shader_registry.revision();
    // Pending: the compile's own result will reach the new on_result.
    shaderNotifyDefine(&core, "a", &.{"void mainImage(){}"});
    try std.testing.expectEqual(@as(usize, 1), probe.fires);
    try std.testing.expectEqual(rev, core.shader_registry.revision());
    try std.testing.expectEqual(@as(u32, 1), core.shader_registry.find("a").?.generation);
    try std.testing.expectEqual(@as(usize, 0), core.shader_nvim_out.items.len);

    // Settled ok: one repeat, (name "a", generation 1, true, nil, true).
    core.shaderChainResult("a", 1, true, null);
    try std.testing.expectEqual(@as(usize, 2), probe.fires);
    core.shader_nvim_out.clearRetainingCapacity();
    shaderNotifyDefine(&core, "a", &.{"void mainImage(){}"});
    try std.testing.expectEqual(@as(usize, 2), probe.fires);
    try std.testing.expectEqual(@as(u32, 1), core.shader_registry.find("a").?.generation);
    try std.testing.expect(sentContains(&core, "\xa1a\x01\xc3\xc0\xc3"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, core.shader_nvim_out.items, "nvim_exec_lua"));

    // Settled failed: one repeat with the fixed message.
    shaderNotifyDefine(&core, "b", &.{"void mainImage(){ /* b */ }"});
    core.shaderChainResult("b", 2, false, "line 1: boom");
    core.shader_nvim_out.clearRetainingCapacity();
    const fires = probe.fires;
    shaderNotifyDefine(&core, "b", &.{"void mainImage(){ /* b */ }"});
    try std.testing.expectEqual(fires, probe.fires);
    try std.testing.expectEqual(@as(u32, 2), core.shader_registry.find("b").?.generation);
    try std.testing.expect(sentContains(&core, "\xa1b\x02\xc2\xbeshader chain failed to compile\xc3"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, core.shader_nvim_out.items, "nvim_exec_lua"));
}

test "shader rpc: use of a chain whose only compile failed selects it and warns" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var probe: ShaderRpcProbe = .{};
    probe.install(&core);
    shaderNotifyDefine(&core, "a", &.{"void mainImage(){}"});
    core.shaderChainResult("a", 1, false, "line 1: boom");
    core.shader_nvim_out.clearRetainingCapacity();
    shaderNotify(&core, "zonvie_shader_use", .{ .str = "a" });
    try std.testing.expectEqualStrings("a", core.shader_registry.activeNow().named);
    try std.testing.expectEqual(@as(usize, 3), probe.fires);
    // name "a", generation 1, ok false, the fixed warning
    try std.testing.expect(sentContains(&core, "\xa1a\x01\xc2"));
    try std.testing.expect(sentContains(&core, "shader chain failed to compile; keeping the current chain"));
    // Selecting it again changes nothing and sends nothing.
    core.shader_nvim_out.clearRetainingCapacity();
    shaderNotify(&core, "zonvie_shader_use", .{ .str = "a" });
    try std.testing.expectEqual(@as(usize, 0), core.shader_nvim_out.items.len);
    // Away and back: one more warning.
    shaderNotify(&core, "zonvie_shader_use", .nil);
    shaderNotify(&core, "zonvie_shader_use", .{ .str = "a" });
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, core.shader_nvim_out.items, "keeping the current chain"));
    core.shader_nvim_out.clearRetainingCapacity();

    // A chain with a good generation behind its failed one draws that one: no warning.
    shaderNotifyDefine(&core, "g", &.{"void mainImage(){ /* g1 */ }"});
    core.shaderChainResult("g", 2, true, null);
    shaderNotifyDefine(&core, "g", &.{"void mainImage(){ /* g2 */ }"});
    core.shaderChainResult("g", 3, false, "line 1: boom");
    core.shader_nvim_out.clearRetainingCapacity();
    shaderNotify(&core, "zonvie_shader_use", .{ .str = "g" });
    try std.testing.expectEqualStrings("g", core.shader_registry.activeNow().named);
    try std.testing.expectEqual(@as(usize, 0), core.shader_nvim_out.items.len);
}

test "shader rpc: use of an unknown name changes nothing and reports to Neovim" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var probe: ShaderRpcProbe = .{};
    probe.install(&core);
    const rev = core.shader_registry.revision();
    shaderNotify(&core, "zonvie_shader_use", .{ .str = "nope" });
    try std.testing.expectEqual(@as(usize, 0), probe.fires);
    try std.testing.expectEqual(rev, core.shader_registry.revision());
    try std.testing.expect(core.shader_registry.activeNow() == .default);
    try std.testing.expect(sentContains(&core, "shader chain is not defined"));
    try std.testing.expect(sentContains(&core, "zonvie.shader._result"));
    try std.testing.expect(sentContains(&core, "\xa4nope"));
}

test "shader rpc: use(nil) is default, use(false) is none, a repeat fires nothing" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var probe: ShaderRpcProbe = .{};
    probe.install(&core);
    shaderNotifyDefine(&core, "a", &.{"void mainImage(){}"});
    try std.testing.expectEqual(@as(usize, 1), probe.fires);

    shaderNotify(&core, "zonvie_shader_use", .{ .str = "a" });
    try std.testing.expectEqualStrings("a", core.shader_registry.activeNow().named);
    try std.testing.expectEqual(@as(usize, 2), probe.fires);
    shaderNotify(&core, "zonvie_shader_use", .{ .str = "a" });
    try std.testing.expectEqual(@as(usize, 2), probe.fires);

    shaderNotify(&core, "zonvie_shader_use", .{ .bool = false });
    try std.testing.expect(core.shader_registry.activeNow() == .none);
    try std.testing.expectEqual(@as(usize, 3), probe.fires);
    shaderNotify(&core, "zonvie_shader_use", .{ .bool = false });
    try std.testing.expectEqual(@as(usize, 3), probe.fires);

    shaderNotify(&core, "zonvie_shader_use", .nil);
    try std.testing.expect(core.shader_registry.activeNow() == .default);
    try std.testing.expectEqual(@as(usize, 4), probe.fires);
    shaderNotify(&core, "zonvie_shader_use", .nil);
    try std.testing.expectEqual(@as(usize, 4), probe.fires);
    try std.testing.expectEqual(@as(usize, 0), core.shader_nvim_out.items.len);
}

test "shader rpc: use with a window assigns it and fires the callback once" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var probe: ShaderRpcProbe = .{};
    probe.install(&core);
    shaderNotifyDefine(&core, "a", &.{"void mainImage(){}"});
    try std.testing.expectEqual(@as(usize, 1), probe.fires);
    shaderNotifyWin(&core, .{ .str = "a" }, 1000);
    try std.testing.expectEqualStrings("a", core.shader_registry.windowChain(1000).?);
    try std.testing.expectEqual(@as(usize, 1), core.shader_registry.windowChainCount());
    try std.testing.expectEqual(@as(usize, 2), probe.fires);
    try std.testing.expect(core.shader_registry.activeNow() == .default);
    try std.testing.expectEqual(@as(usize, 0), core.shader_nvim_out.items.len);
}

test "shader rpc: a repeated window use fires nothing and sends nothing" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var probe: ShaderRpcProbe = .{};
    probe.install(&core);
    shaderNotifyDefine(&core, "a", &.{"void mainImage(){}"});
    shaderNotifyWin(&core, .{ .str = "a" }, 1000);
    const fires = probe.fires;
    const rev = core.shader_registry.revision();
    shaderNotifyWin(&core, .{ .str = "a" }, 1000);
    shaderNotifyWin(&core, .{ .str = "a" }, 1000);
    try std.testing.expectEqual(fires, probe.fires);
    try std.testing.expectEqual(rev, core.shader_registry.revision());
    try std.testing.expectEqual(@as(usize, 1), core.shader_registry.windowChainCount());
    try std.testing.expectEqual(@as(usize, 0), core.shader_nvim_out.items.len);
}

test "shader rpc: use(nil, win) and use(false, win) remove the assignment" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var probe: ShaderRpcProbe = .{};
    probe.install(&core);
    shaderNotifyDefine(&core, "a", &.{"void mainImage(){}"});
    shaderNotifyWin(&core, .{ .str = "a" }, 1000);
    shaderNotifyWin(&core, .{ .str = "a" }, 1001);
    try std.testing.expectEqual(@as(usize, 3), probe.fires);

    shaderNotifyWin(&core, .nil, 1000);
    try std.testing.expect(core.shader_registry.windowChain(1000) == null);
    try std.testing.expectEqualStrings("a", core.shader_registry.windowChain(1001).?);
    try std.testing.expectEqual(@as(usize, 4), probe.fires);

    shaderNotifyWin(&core, .{ .bool = false }, 1001);
    try std.testing.expectEqual(@as(usize, 0), core.shader_registry.windowChainCount());
    try std.testing.expectEqual(@as(usize, 5), probe.fires);

    // Removing from a window that has nothing changes nothing.
    shaderNotifyWin(&core, .nil, 1001);
    shaderNotifyWin(&core, .{ .bool = false }, 1001);
    try std.testing.expectEqual(@as(usize, 5), probe.fires);
    try std.testing.expectEqual(@as(usize, 0), core.shader_nvim_out.items.len);
}

test "shader rpc: a one-argument use still selects the whole-surface chain" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var probe: ShaderRpcProbe = .{};
    probe.install(&core);
    shaderNotifyDefine(&core, "a", &.{"void mainImage(){}"});
    shaderNotify(&core, "zonvie_shader_use", .{ .str = "a" });
    try std.testing.expectEqualStrings("a", core.shader_registry.activeNow().named);
    try std.testing.expectEqual(@as(usize, 0), core.shader_registry.windowChainCount());
    try std.testing.expectEqual(@as(usize, 2), probe.fires);
    // A window use leaves the whole-surface selection alone.
    shaderNotifyWin(&core, .{ .str = "a" }, 1000);
    shaderNotifyWin(&core, .nil, 1001);
    try std.testing.expectEqualStrings("a", core.shader_registry.activeNow().named);
    try std.testing.expectEqual(@as(usize, 1), core.shader_registry.windowChainCount());
}

test "shader rpc: a window use of an unknown name reports to Neovim and changes nothing" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var probe: ShaderRpcProbe = .{};
    probe.install(&core);
    const rev = core.shader_registry.revision();
    shaderNotifyWin(&core, .{ .str = "nope" }, 1000);
    try std.testing.expectEqual(@as(usize, 0), probe.fires);
    try std.testing.expectEqual(rev, core.shader_registry.revision());
    try std.testing.expectEqual(@as(usize, 0), core.shader_registry.windowChainCount());
    try std.testing.expect(sentContains(&core, "shader chain is not defined"));
    try std.testing.expect(sentContains(&core, "zonvie.shader._result"));
    try std.testing.expect(sentContains(&core, "\xa4nope"));
}

test "shader rpc: a window use of a chain that never compiled warns once" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var probe: ShaderRpcProbe = .{};
    probe.install(&core);
    shaderNotifyDefine(&core, "a", &.{"void mainImage(){}"});
    core.shaderChainResult("a", 1, false, "boom");
    core.shader_nvim_out.clearRetainingCapacity();
    shaderNotifyWin(&core, .{ .str = "a" }, 1000);
    try std.testing.expectEqualStrings("a", core.shader_registry.windowChain(1000).?);
    try std.testing.expect(sentContains(&core, "\xa1a\x01\xc2"));
    try std.testing.expect(sentContains(&core, "shader chain failed to compile; the window is drawn without it"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, core.shader_nvim_out.items, "the window is drawn without it"));
    core.shader_nvim_out.clearRetainingCapacity();
    shaderNotifyWin(&core, .{ .str = "a" }, 1000);
    try std.testing.expectEqual(@as(usize, 0), core.shader_nvim_out.items.len);
}

test "shader rpc: window 0 and negative windows are ignored" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var probe: ShaderRpcProbe = .{};
    probe.install(&core);
    shaderNotifyDefine(&core, "a", &.{"void mainImage(){}"});
    const fires = probe.fires;
    const rev = core.shader_registry.revision();
    shaderNotifyWin(&core, .{ .str = "a" }, 0);
    shaderNotifyWin(&core, .{ .str = "a" }, -5);
    shaderNotifyWin(&core, .nil, 0);
    shaderNotifyWin(&core, .{ .str = "nope" }, 0);
    try std.testing.expectEqual(@as(usize, 0), core.shader_registry.windowChainCount());
    try std.testing.expectEqual(fires, probe.fires);
    try std.testing.expectEqual(rev, core.shader_registry.revision());
    try std.testing.expectEqual(@as(usize, 0), core.shader_nvim_out.items.len);
}

test "shader rpc: a window use past the limit is dropped without a callback or a message" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var probe: ShaderRpcProbe = .{};
    probe.install(&core);
    shaderNotifyDefine(&core, "a", &.{"void mainImage(){}"});
    var w: i64 = 1;
    while (w <= shader_registry.max_window_chains) : (w += 1) shaderNotifyWin(&core, .{ .str = "a" }, w);
    const fires = probe.fires;
    shaderNotifyWin(&core, .{ .str = "a" }, 100);
    try std.testing.expect(core.shader_registry.windowChain(100) == null);
    try std.testing.expectEqual(shader_registry.max_window_chains, core.shader_registry.windowChainCount());
    try std.testing.expectEqual(fires, probe.fires);
    try std.testing.expectEqual(@as(usize, 0), core.shader_nvim_out.items.len);
}

test "shader rpc: session reset with only window assignments fires the callback" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var probe: ShaderRpcProbe = .{};
    probe.install(&core);
    shaderNotifyDefine(&core, "a", &.{"void mainImage(){}"});
    shaderNotifyWin(&core, .{ .str = "a" }, 1000);
    try std.testing.expectEqual(@as(usize, 2), probe.fires);
    core.resetShaderChainsForSession();
    try std.testing.expectEqual(@as(usize, 3), probe.fires);
    try std.testing.expectEqual(@as(usize, 0), core.shader_registry.windowChainCount());
    core.resetShaderChainsForSession();
    try std.testing.expectEqual(@as(usize, 3), probe.fires);
}

test "shader rpc: undefine clears the windows using the chain and fires once" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var probe: ShaderRpcProbe = .{};
    probe.install(&core);
    shaderNotifyDefine(&core, "a", &.{"void mainImage(){}"});
    shaderNotifyWin(&core, .{ .str = "a" }, 1000);
    shaderNotifyWin(&core, .{ .str = "a" }, 1001);
    const fires = probe.fires;
    shaderNotify(&core, "zonvie_shader_undefine", .{ .str = "a" });
    try std.testing.expectEqual(@as(usize, 0), core.shader_registry.windowChainCount());
    try std.testing.expectEqual(fires + 1, probe.fires);
}

test "shader win: the list names only windows that have a grid" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(10, 40);
    try core.grid.resizeGrid(2, 4, 20);
    try core.grid.setWinPos(2, 1000, 2, 5);
    shaderNotifyDefine(&core, "a", &.{"void mainImage(){}"});
    shaderNotifyWin(&core, .{ .str = "a" }, 1000);
    shaderNotifyWin(&core, .{ .str = "a" }, 2000);

    var buf: [shader_registry.max_window_chains]c_api.zonvie_shader_window_chain = undefined;
    try std.testing.expectEqual(@as(usize, 1), core.shaderWindowChains(&buf));
    try std.testing.expectEqual(@as(i64, 2), buf[0].grid_id);
    try std.testing.expectEqualStrings("a", std.mem.sliceTo(&buf[0].name, 0));

    // A window that gets its grid later joins the list.
    try core.grid.resizeGrid(3, 2, 6);
    try core.grid.setWinPos(3, 2000, 6, 5);
    try std.testing.expectEqual(@as(usize, 2), core.shaderWindowChains(&buf));

    // A smaller buffer is filled, not overrun.
    try std.testing.expectEqual(@as(usize, 1), core.shaderWindowChains(buf[0..1]));
    try std.testing.expectEqual(@as(usize, 0), core.shaderWindowChains(buf[0..0]));
}

test "shader win: undefine and session reset empty the grid-side mirror" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    shaderNotifyDefine(&core, "a", &.{"void mainImage(){}"});
    shaderNotifyWin(&core, .{ .str = "a" }, 1000);
    shaderNotifyWin(&core, .{ .str = "a" }, 1001);
    try std.testing.expectEqual(@as(u8, 2), core.grid.shader_chain_win_count);
    try std.testing.expectEqual(@as(i64, 1000), core.grid.shader_chain_wins[0]);

    shaderNotify(&core, "zonvie_shader_undefine", .{ .str = "a" });
    try std.testing.expectEqual(@as(u8, 0), core.grid.shader_chain_win_count);

    shaderNotifyDefine(&core, "a", &.{"void mainImage(){}"});
    shaderNotifyWin(&core, .{ .str = "a" }, 1000);
    try std.testing.expectEqual(@as(u8, 1), core.grid.shader_chain_win_count);
    core.resetShaderChainsForSession();
    try std.testing.expectEqual(@as(u8, 0), core.grid.shader_chain_win_count);

    // Removing one window leaves the others.
    shaderNotifyDefine(&core, "a", &.{"void mainImage(){}"});
    shaderNotifyWin(&core, .{ .str = "a" }, 1000);
    shaderNotifyWin(&core, .{ .str = "a" }, 1001);
    shaderNotifyWin(&core, .nil, 1000);
    try std.testing.expectEqual(@as(u8, 1), core.grid.shader_chain_win_count);
    try std.testing.expectEqual(@as(i64, 1001), core.grid.shader_chain_wins[0]);
}

test "shader win: hasShaderChain is false for every grid while nothing is assigned" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(10, 40);
    try core.grid.resizeGrid(2, 4, 20);
    try core.grid.setWinPos(2, 1000, 2, 5);
    try core.grid.resizeGrid(3, 2, 6);
    try core.grid.setWinFloatPos(3, 1001, 1, 3, 50, 0, 1, true);
    for ([_]i64{ -1, 0, 1, 2, 3, 4, 1000 }) |g| {
        try std.testing.expect(!core.grid.hasShaderChain(g));
    }

    shaderNotifyDefine(&core, "a", &.{"void mainImage(){}"});
    shaderNotifyWin(&core, .{ .str = "a" }, 1000);
    try std.testing.expect(core.grid.hasShaderChain(2));
    try std.testing.expect(!core.grid.hasShaderChain(3));
    try std.testing.expect(!core.grid.hasShaderChain(1));
    try std.testing.expect(!core.grid.hasShaderChain(4));

    shaderNotifyWin(&core, .nil, 1000);
    try std.testing.expect(!core.grid.hasShaderChain(2));
}

test "shader rpc: a stale compile result is ignored" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var probe: ShaderRpcProbe = .{};
    probe.install(&core);
    shaderNotifyDefine(&core, "a", &.{"void mainImage(){ /* 1 */ }"});
    shaderNotifyDefine(&core, "a", &.{"void mainImage(){ /* 2 */ }"});
    try std.testing.expectEqual(@as(usize, 2), probe.fires);
    core.shaderChainResult("a", 1, true, null);
    const c = core.shader_registry.find("a").?;
    try std.testing.expectEqual(@as(u32, 2), c.generation);
    try std.testing.expectEqual(shader_registry.CompileState.pending, c.state);
    try std.testing.expectEqual(@as(u32, 0), c.good_generation);
    try std.testing.expectEqual(@as(usize, 2), probe.fires);
    try std.testing.expectEqual(@as(usize, 0), core.shader_nvim_out.items.len);
}

test "shader rpc: only the first result for a generation reaches Neovim" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var probe: ShaderRpcProbe = .{};
    probe.install(&core);
    shaderNotifyDefine(&core, "a", &.{"void mainImage(){}"});
    core.shaderChainResult("a", 1, false, "line 3: syntax error");
    try std.testing.expectEqual(@as(usize, 2), probe.fires);
    try std.testing.expect(sentContains(&core, "line 3: syntax error"));
    try std.testing.expect(sentContains(&core, "\xa1a\x01\xc2"));
    const first_len = core.shader_nvim_out.items.len;
    // Another window, or a device rebuild, reporting the same generation.
    core.shaderChainResult("a", 1, false, "line 3: syntax error");
    core.shaderChainResult("a", 1, true, null);
    try std.testing.expectEqual(first_len, core.shader_nvim_out.items.len);
    try std.testing.expectEqual(@as(usize, 2), probe.fires);
    // A new generation gets its own first report.
    shaderNotifyDefine(&core, "a", &.{"void mainImage(){ /* 2 */ }"});
    core.shaderChainResult("a", 2, true, null);
    try std.testing.expect(core.shader_nvim_out.items.len > first_len);
    try std.testing.expectEqual(@as(usize, 4), probe.fires);
}

test "shader rpc: session cleanup empties the registry, keeps the default declaration, fires the callback" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var probe: ShaderRpcProbe = .{};
    probe.install(&core);
    // A Lua define ahead of the config chain's declaration (the startup
    // order on macOS) puts the default range at a non-zero shift.
    shaderNotifyDefine(&core, "a", &.{"// @zonvie-hl-groups: A0 A1\nvoid mainImage(){}"});
    core.setShaderHlGroupsLocked("// @zonvie-hl-groups: D\n");
    shaderNotify(&core, "zonvie_shader_use", .{ .str = "a" });
    try std.testing.expectEqual(@as(usize, 2), probe.fires);
    try std.testing.expectEqual(@as(usize, 3), core.shader_hl_groups.items.len);
    try std.testing.expectEqual(@as(u8, 2), core.shader_registry.defaultHlShift());

    core.resetShaderChainsForSession();
    try std.testing.expectEqual(@as(usize, 3), probe.fires);
    try std.testing.expectEqual(@as(usize, 0), core.shader_registry.count());
    try std.testing.expect(core.shader_registry.activeNow() == .default);
    try std.testing.expectEqual(@as(u8, 1), core.shader_registry.defaultHlCount());
    // The frontends compiled the config chain with this shift.
    try std.testing.expectEqual(@as(u8, 2), core.shader_registry.defaultHlShift());
    try std.testing.expectEqual(@as(usize, 3), core.shader_hl_groups.items.len);
    try std.testing.expectEqualStrings("", core.shader_hl_groups.items[0]);
    try std.testing.expectEqualStrings("D", core.shader_hl_groups.items[2]);

    // An empty registry has nothing to reset.
    core.resetShaderChainsForSession();
    try std.testing.expectEqual(@as(usize, 3), probe.fires);
}

test "shader rpc: a define rejected for highlight room reports the fixed message" {
    const alloc = std.testing.allocator;
    var core = Core.initForTest(alloc);
    defer core.deinitForTest();
    var probe: ShaderRpcProbe = .{};
    probe.install(&core);
    const thirty = try testHlDecl(alloc, "a", 30);
    defer alloc.free(thirty);
    shaderNotifyDefine(&core, "a", &.{thirty});
    const three = try testHlDecl(alloc, "b", 3);
    defer alloc.free(three);
    shaderNotifyDefine(&core, "b", &.{three});
    try std.testing.expectEqual(@as(usize, 1), probe.fires);
    try std.testing.expect(core.shader_registry.find("b") == null);
    try std.testing.expect(sentContains(&core, "no room for this chain's highlight groups (32 bits shared by all defined chains)"));
    // name "b", generation 0, ok false
    try std.testing.expect(sentContains(&core, "\xa1b\x00\xc2"));
}

test "shader rpc: a default declaration that overflows is reported with an empty name" {
    const alloc = std.testing.allocator;
    var core = Core.initForTest(alloc);
    defer core.deinitForTest();
    const thirty = try testHlDecl(alloc, "a", 30);
    defer alloc.free(thirty);
    shaderNotifyDefine(&core, "a", &.{thirty});
    try std.testing.expectEqual(@as(usize, 0), core.shader_nvim_out.items.len);
    const five = try testHlDecl(alloc, "d", 5);
    defer alloc.free(five);
    core.setShaderHlGroupsLocked(five);
    try std.testing.expect(sentContains(&core, "the [shaders] chain declares more highlight groups than are free; its groups are off"));
    // name "", generation 0, ok false
    try std.testing.expect(sentContains(&core, "\xa0\x00\xc2"));
}

test "HorizontalScrollReport.fromLevel: the header's levels, and view for any other" {
    try std.testing.expectEqual(HorizontalScrollReport.off, HorizontalScrollReport.fromLevel(0));
    try std.testing.expectEqual(HorizontalScrollReport.view, HorizontalScrollReport.fromLevel(1));
    try std.testing.expectEqual(HorizontalScrollReport.shift, HorizontalScrollReport.fromLevel(2));
    try std.testing.expectEqual(HorizontalScrollReport.view, HorizontalScrollReport.fromLevel(3));
    try std.testing.expectEqual(HorizontalScrollReport.view, HorizontalScrollReport.fromLevel(-1));
}
