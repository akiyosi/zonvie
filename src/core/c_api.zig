const std = @import("std");
pub const pointer_target = @import("pointer_target.zig");
const scrollbar_metrics = @import("scrollbar_metrics.zig");
const popup_placement = @import("popup_placement.zig");
const build_options = @import("build_options");
const core = @import("nvim_core.zig");
pub const config = @import("config.zig");
const shader_compiler = @import("shader_compiler.zig");
const shader_registry = @import("shader_registry.zig");
const rpc_transport = @import("rpc_transport.zig");

threadlocal var current_mode_snapshot: [16]u8 = [_]u8{0} ** 16;

// Process-wide std.Io provider (Zig 0.16). Re-exported so frontend and test
// code that imports the core package can reach the shared Io and clock.
pub const clock = @import("clock.zig");

// Re-exports for test access
pub const nvim_core = core;
pub const grid_mod = @import("grid.zig");
pub const HorizontalScrollReport = core.HorizontalScrollReport;
pub const hscroll_reread_ms = @import("rpc_session.zig").hscroll_reread_ms;
pub const flush_mod = @import("flush.zig");
pub const render_layout = @import("render_layout.zig");
pub const row_scroll = @import("row_scroll.zig");
pub const damage_bands = @import("damage_bands.zig");
pub const font_slots = @import("font_slots.zig");
pub const scroll_ease = @import("scroll_ease.zig");
pub const hscroll_ease = @import("hscroll_ease.zig");
pub const cursor_rect = @import("cursor_rect.zig");
pub const win_layout = @import("win_layout.zig");
pub const msg_stack = @import("msg_stack.zig");
pub const glow_chain = @import("glow_chain.zig");
pub const frontend_rules = @import("frontend_rules.zig");
pub const tab_label = @import("tab_label.zig");
pub const cell_age_store = @import("cell_age_store.zig");
pub const cell_text_store = @import("cell_text_store.zig");
pub const msgpack = @import("msgpack.zig");
pub const rpc_encode = @import("rpc_encode.zig");
pub const redraw_handler = @import("redraw_handler.zig");
pub const highlight = @import("highlight.zig");
pub const log_mod = @import("log.zig");

test {
    _ = @import("tab_label.zig");
    _ = @import("abi_header_test.zig");
    _ = @import("consumer_model.zig");
    _ = @import("redraw_fuzz_test.zig");
    _ = @import("font_slots.zig");
    _ = @import("grid_font.zig");
    _ = @import("glyph_fit.zig");
    _ = damage_bands;
    _ = scroll_ease;
    _ = cell_age_store;
    _ = cell_text_store;
    _ = @import("shader_registry.zig");
    _ = @import("split_islands.zig");
    _ = split_plan;
}

// Decoration flags (must match ZONVIE_DECO_* in zonvie_core.h)
pub const DECO_UNDERCURL: u32 = 1 << 0;
pub const DECO_UNDERLINE: u32 = 1 << 1;
pub const DECO_UNDERDOUBLE: u32 = 1 << 2;
pub const DECO_UNDERDOTTED: u32 = 1 << 3;
pub const DECO_UNDERDASHED: u32 = 1 << 4;
pub const DECO_STRIKETHROUGH: u32 = 1 << 5;
pub const DECO_CURSOR: u32 = 1 << 6; // Marker for cursor vertices (not a decoration, used to preserve cursor from transparency)
pub const DECO_SCROLLABLE: u32 = 1 << 7; // Vertex is in scrollable content area (not margin)
pub const DECO_OVERLINE: u32 = 1 << 8;
pub const DECO_GLOW: u32 = 1 << 9;
pub const DECO_COLOR_EMOJI: u32 = 1 << 10; // Color glyph (emoji): sample RGBA, not coverage
// Solid-color quad that is foreground text: block elements filled
// geometrically rather than rasterized. Tells the frontend not to treat them
// as background, which would fade them under a translucent/blurred window.
pub const DECO_SOLID_GLYPH: u32 = 1 << 11;
// Box-drawing glyph on the default grid: window separators under multigrid.
pub const DECO_SEPARATOR: u32 = 1 << 12;
// Background quad of a float layer whose highlight has a blend: color[3] is
// 1 - blend/100 and the rgb is the highlight's own background.
pub const DECO_BLEND_BG: u32 = 1 << 13;

/// One grid placed on one surface. Mirrors `zonvie_layer` in
/// include/zonvie_core.h.
pub const LAYER_FOLLOWS_SCROLL: u32 = 1 << 0;
pub const LAYER_MOUSE_ENABLED: u32 = 1 << 1;
pub const LAYER_FLOAT: u32 = 1 << 2;
pub const LAYER_MSG: u32 = 1 << 3;
pub const LAYER_TRANSLUCENT: u32 = 1 << 4;
pub const LAYER_SHADER_CHAIN: u32 = 1 << 5;

pub const Layer = extern struct {
    grid_id: i64,
    /// Grid this float is anchored to; == surface_id for the root layer.
    anchor_grid: i64,
    /// Surface-local, top-left origin.
    x_px: i32,
    y_px: i32,
    rows: u32,
    cols: u32,
    /// Back-to-front index; 0 == root grid.
    z: i32,
    flags: u32,
};

/// zonvie_card: a split window's card, surface-local pixels.
pub const Card = extern struct {
    grid_id: i64,
    x_px: i32,
    y_px: i32,
    w_px: i32,
    h_px: i32,
};

/// zonvie_split_map and its parts are split_islands' own extern types.
pub const split_islands = @import("split_islands.zig");
pub const SplitMap = split_islands.Map;
/// What a frontend draws for split islands from on_surface_cards, as pure
/// geometry shared by every OS (split_plan.zig).
pub const split_plan = @import("split_plan.zig");

/// zonvie_split_map_cell_at: the pure pointer map (split_islands.cellAtPx).
pub export fn zonvie_split_map_cell_at(map: ?*const SplitMap, x_px: i32, y_px: i32, out_row: ?*i32, out_col: ?*i32) callconv(.c) void {
    const m = map orelse return;
    const c = split_islands.cellAtPx(m, x_px, y_px);
    if (out_row) |r| r.* = std.math.lossyCast(i32, c.row);
    if (out_col) |col| col.* = std.math.lossyCast(i32, c.col);
}

/// zonvie_split_map_hit_cell_at: the grid 1 cell that owns a pixel for a
/// press or a wheel event (split_islands.hitCellAtPx).
pub export fn zonvie_split_map_hit_cell_at(map: ?*const SplitMap, x_px: i32, y_px: i32, out_row: ?*i32, out_col: ?*i32) callconv(.c) void {
    const m = map orelse return;
    const c = split_islands.hitCellAtPx(m, x_px, y_px);
    if (out_row) |r| r.* = std.math.lossyCast(i32, c.row);
    if (out_col) |col| col.* = std.math.lossyCast(i32, c.col);
}

/// zonvie_split_map_drag_begin: the drag a press on grid 1 begins
/// (split_islands.dragBegin).
pub export fn zonvie_split_map_drag_begin(map: ?*const SplitMap, x_px: i32, y_px: i32, out_drag: ?*split_islands.Drag) callconv(.c) void {
    const out = out_drag orelse return;
    out.* = if (map) |m| split_islands.dragBegin(m, x_px, y_px) else .{};
}

/// zonvie_split_map_drag_cell_at: the grid 1 cell a drag in progress and its
/// release report (split_islands.dragCellAtPx).
pub export fn zonvie_split_map_drag_cell_at(map: ?*const SplitMap, drag: ?*const split_islands.Drag, x_px: i32, y_px: i32, out_row: ?*i32, out_col: ?*i32) callconv(.c) void {
    const m = map orelse return;
    const c = split_islands.dragCellAtPx(m, if (drag) |d| d.* else .{}, x_px, y_px);
    if (out_row) |r| r.* = std.math.lossyCast(i32, c.row);
    if (out_col) |col| col.* = std.math.lossyCast(i32, c.col);
}

/// zonvie_split_drag_divider: the divider a grid 1 drag moves
/// (split_islands.dragDivider), for the pointer's shape. Pure.
pub export fn zonvie_split_drag_divider(drag: ?*const split_islands.Drag) callconv(.c) c_int {
    return @intFromEnum(split_islands.dragDivider((drag orelse return 0).*));
}

/// zonvie_split_map_window_pointer_px: the surface pixel a split window's
/// cell is read at (split_islands.windowPointerPx), with the window's card
/// looked up in `cards`. Pure.
pub export fn zonvie_split_map_window_pointer_px(
    map: ?*const SplitMap,
    cards: ?[*]const Card,
    card_count: usize,
    grid_id: i64,
    rule: c_int,
    x_px: i32,
    y_px: i32,
    out_x_px: ?*i32,
    out_y_px: ?*i32,
) callconv(.c) c_int {
    const m = map orelse return 0;
    const card: ?split_islands.RectPx = if (cards) |cs| for (cs[0..card_count]) |c| {
        if (c.grid_id == grid_id) break .{ .x_px = c.x_px, .y_px = c.y_px, .w_px = c.w_px, .h_px = c.h_px };
    } else null else null;
    const px = split_islands.windowPointerPx(m, grid_id, card, if (rule == 0) .owned else .drag, x_px, y_px) orelse return 0;
    if (out_x_px) |x| x.* = px[0];
    if (out_y_px) |y| y.* = px[1];
    return 1;
}

/// zonvie_split_map_cell_px: the pure cell -> pixel rule (split_islands.cellPx).
pub export fn zonvie_split_map_cell_px(map: ?*const SplitMap, grid_id: i64, row: i32, col: i32, out_x_px: ?*i32, out_y_px: ?*i32) callconv(.c) c_int {
    const px = split_islands.cellPx(map orelse return 0, grid_id, row, col) orelse return 0;
    if (out_x_px) |x| x.* = px[0];
    if (out_y_px) |y| y.* = px[1];
    return 1;
}

/// zonvie_split_map_grid_size: split_islands.mapGridSize.
pub export fn zonvie_split_map_grid_size(map: ?*const SplitMap, w_px: i32, h_px: i32, out_rows: ?*u32, out_cols: ?*u32) callconv(.c) c_int {
    const size = split_islands.mapGridSize(map orelse return 0, w_px, h_px) orelse return 0;
    if (out_rows) |r| r.* = size.rows;
    if (out_cols) |c| c.* = size.cols;
    return 1;
}

/// zonvie_split_map_size_px: split_islands.mapSizePx.
pub export fn zonvie_split_map_size_px(map: ?*const SplitMap, rows: u32, cols: u32, out_w_px: ?*i32, out_h_px: ?*i32) callconv(.c) c_int {
    const size = split_islands.mapSizePx(map orelse return 0, rows, cols) orelse return 0;
    if (out_w_px) |w| w.* = size.w_px;
    if (out_h_px) |h| h.* = size.h_px;
    return 1;
}

/// zonvie_split_map_resize_px: split_islands.mapResizePx.
pub export fn zonvie_split_map_resize_px(map: ?*const SplitMap, w_px: i32, h_px: i32, rows: u32, cols: u32, out_w_px: ?*i32, out_h_px: ?*i32) callconv(.c) c_int {
    const size = split_islands.mapResizePx(map orelse return 0, w_px, h_px, rows, cols) orelse return 0;
    if (out_w_px) |w| w.* = size.w_px;
    if (out_h_px) |h| h.* = size.h_px;
    return 1;
}

/// zonvie_split_map_edge_px: split_islands.AxisMap.edgePx of axis 0 (x) or 1 (y).
pub export fn zonvie_split_map_edge_px(map: ?*const SplitMap, axis: i32, cell: u32) callconv(.c) i32 {
    const m = map orelse return 0;
    return if (axis == 0) m.x.edgePx(cell) else m.y.edgePx(cell);
}

pub const Vertex = extern struct {
    position: [2]f32,
    texCoord: [2]f32,
    color: [4]f32 align(16), // 16-byte alignment to match Swift simd_float4
    grid_id: i64, // 1 = global grid, >1 = Neovim window grid, negative = core-owned grid
    deco_flags: u32, // DECO_* flags for decoration type
    deco_phase: f32, // phase offset for undercurl (cell column position)
};

pub const GlyphEntry = extern struct {
    uv_min: [2]f32,
    uv_max: [2]f32,
    bbox_origin_px: [2]f32,
    bbox_size_px: [2]f32,
    advance_px: f32,
    ascent_px: f32,
    descent_px: f32,
    bytes_per_pixel: u32 = 1, // 1=grayscale, 3=ClearType RGB, 4=RGBA color (emoji)
};

pub const AtlasEnsureGlyphFn = *const fn (
    ctx: ?*anyopaque,
    scalar: u32,
    out_entry: *GlyphEntry,
) callconv(.c) c_int;

// Style flags for font variant selection (must match ZONVIE_STYLE_* in zonvie_core.h)
pub const STYLE_BOLD: u32 = 1 << 0;
pub const STYLE_ITALIC: u32 = 1 << 1;

pub const AtlasEnsureGlyphStyledFn = *const fn (
    ctx: ?*anyopaque,
    scalar: u32,
    style_flags: u32,
    out_entry: *GlyphEntry,
) callconv(.c) c_int;

// Phase 2: Core-managed atlas types
pub const GlyphBitmap = extern struct {
    pixels: ?[*]const u8,
    width: u32,
    height: u32,
    pitch: i32,
    bearing_x: i32,
    bearing_y: i32,
    advance_26_6: i32,
    ascent_px: f32,
    descent_px: f32,
    bytes_per_pixel: u32,
};

pub const RasterizeGlyphFn = *const fn (
    ctx: ?*anyopaque,
    scalar: u32,
    style_flags: u32,
    out_bitmap: *GlyphBitmap,
) callconv(.c) c_int;

pub const AtlasUploadFn = *const fn (
    ctx: ?*anyopaque,
    dest_x: u32,
    dest_y: u32,
    width: u32,
    height: u32,
    bitmap: *const GlyphBitmap,
) callconv(.c) void;

pub const AtlasCreateFn = *const fn (
    ctx: ?*anyopaque,
    atlas_w: u32,
    atlas_h: u32,
) callconv(.c) void;

// Phase B: Text-run shaping callback type
pub const ShapeTextRunFn = *const fn (
    ctx: ?*anyopaque,
    scalars: [*]const u32,
    scalar_count: usize,
    style_flags: u32,
    out_glyph_ids: [*]u32,
    out_clusters: [*]u32,
    out_x_advance: [*]i32,
    out_x_offset: [*]i32,
    out_y_offset: [*]i32,
    out_cap: usize,
) callconv(.c) usize;

// Phase B: Rasterize glyph by ID (post-shaping, skips scalar→glyph_id lookup)
pub const RasterizeGlyphByIdFn = *const fn (
    ctx: ?*anyopaque,
    glyph_id: u32,
    style_flags: u32,
    out_bitmap: *GlyphBitmap,
) callconv(.c) c_int;

pub const FontSlotLoadFn = *const fn (ctx: ?*anyopaque, font_id: u32, utf8: [*]const u8, len: usize, scale: f32, out_cell_w_px: *u32, out_cell_h_px: *u32) callconv(.c) c_int;
pub const FontSlotReleaseFn = *const fn (ctx: ?*anyopaque, font_id: u32) callconv(.c) void;
pub const GridFontFn = *const fn (ctx: ?*anyopaque, grid_id: i64, font_id: u32, cell_w_px: u32, cell_h_px: u32, extent_w_px: u32, extent_h_px: u32) callconv(.c) void;
pub const ShapeTextRunExFn = *const fn (
    ctx: ?*anyopaque,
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
) callconv(.c) usize;
/// Shared by on_rasterize_glyph_ex (key = scalar) and
/// on_rasterize_glyph_by_id_ex (key = glyph id).
pub const RasterizeGlyphExFn = *const fn (ctx: ?*anyopaque, font_id: u32, key: u32, style_flags: u32, out_bitmap: *GlyphBitmap) callconv(.c) c_int;

// ASCII fast path table retrieval callback
pub const GetAsciiTableFn = *const fn (
    ctx: ?*anyopaque,
    style_flags: u32,
    out_glyph_ids: [*]u32,
    out_x_advances: [*]i32,
    out_lig_triggers: [*]u8,
) callconv(.c) c_int;

pub const VERT_UPDATE_MAIN = frontend_rules.VERT_UPDATE_MAIN;
pub const VERT_UPDATE_CURSOR = frontend_rules.VERT_UPDATE_CURSOR;

/// zonvie_core_send_key_event mods bits.
pub const MOD_CTRL: u32 = 1 << 0;
pub const MOD_ALT: u32 = 1 << 1;
pub const MOD_SHIFT: u32 = 1 << 2;
pub const MOD_SUPER: u32 = 1 << 3;

pub const OnVerticesRowFn = *const fn (
    ctx: ?*anyopaque,
    grid_id: i64,
    row_start: u32,
    row_count: u32,
    verts: ?[*]const Vertex,
    vert_count: usize,
    flags: u32,
    total_rows: u32,
    total_cols: u32,
) callconv(.c) void;

/// Where a message box is placed: the cursor's surface, and the grid the
/// cursor is in walked out of floats with its cells on its own surface.
/// Surfaces are 1 for the main window, else an external window's root grid.
pub const MsgAnchor = extern struct {
    cursor_surface: i64,
    anchor_surface: i64,
    anchor_grid: i64,
    start_row: i32,
    start_col: i32,
    rows: i32,
    cols: i32,
};

/// Grid info for hit-testing (smooth scroll support)
pub const GridInfo = extern struct {
    grid_id: i64,
    zindex: i64,
    start_row: i32,
    start_col: i32,
    rows: i32,
    cols: i32,
    // Viewport margins (rows/cols NOT part of scrollable area)
    margin_top: i32,
    margin_bottom: i32,
    margin_left: i32,
    margin_right: i32,
    // Total buffer line count for this grid (from win_viewport), or 0 if unknown.
    // Lets a frontend decide logical scrollability (line_count > content rows)
    // without a blocking viewport query on the input path.
    line_count: i64,
    // For float sub-grids, the grid this float is anchored to (1 = editor/global).
    // Lets a frontend route smooth-scroll following: a window-anchored float
    // follows only that window, not any window it merely overlaps.
    anchor_grid: i64,
    // 1 if this float tracks the buffer on scroll: relative='win' with a bufpos,
    // as nvim_win_get_config reports it. 0 until answered, and for every other
    // float, which must not pixel-shift.
    follows_scroll: i32,
    // 1 if this grid is an external (separate top-level) window. Such grids are
    // reported with start (0,0) and must be excluded from main-window hit-testing.
    is_external: i32,
    // win_float_pos' mouse_enabled: 0 for a float that refuses the mouse.
    // A hit test MUST skip such a grid — Neovim rejects an event addressed to
    // it without re-resolving, so naming it swallows the event.
    mouse_enabled: i32,
    // Which surface composites this grid: 1 for the main window, its own id
    // for an external window, and the HOST's id for a float anchored inside
    // one. A grid placed by another surface reports start_row/start_col in
    // that surface's space, so a frontend must not hit-test it as its own.
    placed_by_surface: i64,
    // This grid's z in the layer list its surface last published (0 for a
    // surface root or a grid not yet published). Larger is drawn on top.
    layer_z: i64,
    // The grid's own rows, the unit margin_* and line_count are in. Equal to
    // `rows` unless the grid has its own font, when `rows` is its footprint
    // in surface cells.
    grid_rows: i32 = 0,
    // Where the grid's layer is drawn on its surface: its zonvie_layer
    // x_px / y_px. 0 for a surface root.
    x_px: i32 = 0,
    y_px: i32 = 0,
};

/// Viewport info for scrollbar rendering
pub const ViewportInfo = extern struct {
    grid_id: i64,
    topline: i64, // First visible line (0-based)
    botline: i64, // First line below window (exclusive)
    line_count: i64, // Total lines in buffer
    curline: i64, // Current cursor line
    curcol: i64, // Current cursor column
    scroll_delta: i64, // Lines scrolled since last update
};

/// zonvie_horizontal_view_info: a window's sideways view, in display columns.
pub const HorizontalViewInfo = extern struct {
    grid_id: i64,
    leftcol: i64,
    text_cols: i64,
    content_cols: i64,
    textoff_cols: i64,
};

// ext_cmdline types
/// A single highlighted chunk in cmdline content.
pub const CmdlineChunk = extern struct {
    hl_id: u32,
    text: [*]const u8,
    text_len: usize,
};

/// A single line in cmdline block (multi-line input).
pub const CmdlineBlockLine = extern struct {
    chunks: [*]const CmdlineChunk,
    chunk_count: usize,
};

/// A single highlighted chunk in message content (ext_messages).
pub const MsgChunk = extern struct {
    hl_id: u32,
    text: [*]const u8,
    text_len: usize,
};

/// A single entry in message history (ext_messages).
pub const MsgHistoryEntry = extern struct {
    kind: [*]const u8,
    kind_len: usize,
    chunks: [*]const MsgChunk,
    chunk_count: usize,
    append: c_int,
};

/// A single tab entry (ext_tabline).
pub const TabEntry = extern struct {
    tab_handle: i64,
    name: [*]const u8,
    name_len: usize,
    chunks: ?[*]const TabChunk,
    chunk_count: usize,
};

/// One styled piece of a tab label, colours resolved in the core.
/// `flags` are the ZONVIE_TAB_CHUNK_* bits.
pub const TabChunk = extern struct {
    fg_rgb: u32,
    bg_rgb: u32,
    flags: u32,
    text: [*]const u8,
    text_len: usize,
};

/// A single buffer entry (ext_tabline).
pub const BufferEntry = extern struct {
    buffer_handle: i64,
    name: [*]const u8,
    name_len: usize,
};

/// Resolved Pmenu / PmenuSel colors (0x00RRGGBB), passed with popupmenu_show.
/// The two backgrounds carry the highlight's blend percentage in the top byte.
pub const PopupmenuColors = extern struct {
    pmenu_bg: u32,
    pmenu_fg: u32,
    pmenu_sel_bg: u32,
    pmenu_sel_fg: u32,
};

/// Layout version of Callbacks, mirroring ZONVIE_CALLBACKS_ABI_VERSION in
/// include/zonvie_core.h. Bump it whenever a field is removed, reordered, or
/// has its signature changed. Appending a new callback at the end stays
/// backward compatible through callbacks_size and must NOT bump it.
pub const CALLBACKS_ABI_VERSION: u32 = 2;

pub const Callbacks = extern struct {
    /// Must equal CALLBACKS_ABI_VERSION; zonvie_core_create returns null
    /// otherwise. callbacks_size only sees the struct's length, not a field
    /// removed or reordered in the middle. The field sits where a stale build
    /// has its first function pointer, so a stale consumer cannot pass a
    /// matching value by accident. Defaults to the current version because
    /// any Zig caller is compiled against this very layout.
    abi_version: u32 = CALLBACKS_ABI_VERSION,

    on_vertices_row: ?OnVerticesRowFn = null,

    on_atlas_ensure_glyph: ?AtlasEnsureGlyphFn = null,
    on_atlas_ensure_glyph_styled: ?AtlasEnsureGlyphStyledFn = null,

    on_log: ?*const fn (ctx: ?*anyopaque, p: [*]const u8, n: usize) callconv(.c) void = null,

    on_guifont: ?*const fn (ctx: ?*anyopaque, p: [*]const u8, n: usize) callconv(.c) void = null,
    on_linespace: ?*const fn (ctx: ?*anyopaque, linespace_px: i32) callconv(.c) void = null,

    on_exit: ?*const fn (ctx: ?*anyopaque, exit_code: i32) callconv(.c) void = null,
    on_set_title: ?*const fn (ctx: ?*anyopaque, title: [*]const u8, title_len: usize) callconv(.c) void = null,

    // External window callbacks (ext_multigrid)
    on_external_window: ?*const fn (ctx: ?*anyopaque, grid_id: i64, win: i64, rows: u32, cols: u32, start_row: i32, start_col: i32) callconv(.c) void = null,
    on_external_window_close: ?*const fn (ctx: ?*anyopaque, grid_id: i64) callconv(.c) void = null,

    // Cursor grid change notification
    on_cursor_grid_changed: ?*const fn (ctx: ?*anyopaque, grid_id: i64) callconv(.c) void = null,

    // ext_cmdline callbacks
    on_cmdline_show: ?*const fn (
        ctx: ?*anyopaque,
        content: [*]const CmdlineChunk,
        content_count: usize,
        pos: u32,
        firstc: u8,
        prompt: [*]const u8,
        prompt_len: usize,
        indent: u32,
        level: u32,
        prompt_hl_id: u32,
    ) callconv(.c) void = null,

    on_cmdline_hide: ?*const fn (ctx: ?*anyopaque, level: u32) callconv(.c) void = null,

    on_cmdline_pos: ?*const fn (ctx: ?*anyopaque, pos: u32, level: u32) callconv(.c) void = null,

    on_cmdline_special_char: ?*const fn (ctx: ?*anyopaque, c: [*]const u8, c_len: usize, shift: bool, level: u32) callconv(.c) void = null,

    on_cmdline_block_show: ?*const fn (
        ctx: ?*anyopaque,
        lines: [*]const CmdlineBlockLine,
        line_count: usize,
    ) callconv(.c) void = null,

    on_cmdline_block_append: ?*const fn (
        ctx: ?*anyopaque,
        line: [*]const CmdlineChunk,
        chunk_count: usize,
    ) callconv(.c) void = null,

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
        colors: ?*const PopupmenuColors,
    ) callconv(.c) void = null,

    on_popupmenu_hide: ?*const fn (ctx: ?*anyopaque) callconv(.c) void = null,

    on_popupmenu_select: ?*const fn (ctx: ?*anyopaque, selected: i32) callconv(.c) void = null,

    // ext_messages callbacks
    on_msg_show: ?*const fn (
        ctx: ?*anyopaque,
        view: zonvie_msg_view_type,
        kind: [*]const u8,
        kind_len: usize,
        chunks: [*]const MsgChunk,
        chunk_count: usize,
        replace_last: c_int,
        history: c_int,
        append: c_int,
        msg_id: i64,
        timeout_ms: u32,
    ) callconv(.c) void = null,

    on_msg_clear: ?*const fn (ctx: ?*anyopaque) callconv(.c) void = null,

    on_msg_showmode: ?*const fn (
        ctx: ?*anyopaque,
        view: zonvie_msg_view_type,
        chunks: [*]const MsgChunk,
        chunk_count: usize,
    ) callconv(.c) void = null,

    on_msg_showcmd: ?*const fn (
        ctx: ?*anyopaque,
        view: zonvie_msg_view_type,
        chunks: [*]const MsgChunk,
        chunk_count: usize,
    ) callconv(.c) void = null,

    on_msg_ruler: ?*const fn (
        ctx: ?*anyopaque,
        view: zonvie_msg_view_type,
        chunks: [*]const MsgChunk,
        chunk_count: usize,
    ) callconv(.c) void = null,

    // Clipboard callbacks
    on_clipboard_get: ?*const fn (
        ctx: ?*anyopaque,
        register: [*]const u8,
        out_buf: [*]u8,
        out_len: *usize,
        max_len: usize,
    ) callconv(.c) c_int = null,

    on_clipboard_set: ?*const fn (
        ctx: ?*anyopaque,
        register: [*]const u8,
        data: [*]const u8,
        len: usize,
    ) callconv(.c) c_int = null,

    on_ssh_auth_prompt: ?*const fn (
        ctx: ?*anyopaque,
        prompt: [*]const u8,
        prompt_len: usize,
    ) callconv(.c) void = null,

    // ext_tabline callbacks
    on_tabline_update: ?*const fn (
        ctx: ?*anyopaque,
        curtab: i64,
        tabs: [*]const TabEntry,
        tab_count: usize,
        curbuf: i64,
        buffers: [*]const BufferEntry,
        buffer_count: usize,
    ) callconv(.c) void = null,

    on_tabline_hide: ?*const fn (ctx: ?*anyopaque) callconv(.c) void = null,

    // Grid scroll notification (for reconciling a smooth scroll pixel offset).
    // rows_delta is the signed distance the content moved, summed over every
    // scroll of that grid in the batch this notification stands for.
    on_grid_scroll: ?*const fn (ctx: ?*anyopaque, grid_id: i64, rows_delta: i32) callconv(.c) void = null,

    // IME off notification (for mode change or RPC zonvie_ime_off)
    on_ime_off: ?*const fn (ctx: ?*anyopaque) callconv(.c) void = null,

    // Quit request notification (window close with unsaved buffer check)
    on_quit_requested: ?*const fn (ctx: ?*anyopaque, has_unsaved: c_int) callconv(.c) void = null,

    // Phase 2: Core-managed atlas callbacks
    on_rasterize_glyph: ?RasterizeGlyphFn = null,
    on_atlas_upload: ?AtlasUploadFn = null,
    on_atlas_create: ?AtlasCreateFn = null,

    // Flush bracketing (for GPU buffer management)
    on_flush_begin: ?*const fn (ctx: ?*anyopaque) callconv(.c) void = null,
    on_flush_end: ?*const fn (ctx: ?*anyopaque) callconv(.c) void = null,

    // Neovim default_colors_set notification
    on_default_colors_set: ?*const fn (ctx: ?*anyopaque, fg: u32, bg: u32) callconv(.c) void = null,

    // ext_windows layout operation callbacks
    on_win_move: ?*const fn (ctx: ?*anyopaque, grid_id: i64, win: i64, flags: i32) callconv(.c) void = null,
    on_win_exchange: ?*const fn (ctx: ?*anyopaque, grid_id: i64, win: i64, count: i32) callconv(.c) void = null,
    on_win_rotate: ?*const fn (ctx: ?*anyopaque, grid_id: i64, win: i64, direction: i32, count: i32) callconv(.c) void = null,
    on_win_resize_equal: ?*const fn (ctx: ?*anyopaque) callconv(.c) void = null,
    on_win_move_cursor: ?*const fn (ctx: ?*anyopaque, direction: i32, count: i32) callconv(.c) i64 = null,

    // Phase B: Text-run shaping (ligatures)
    on_shape_text_run: ?ShapeTextRunFn = null,
    on_rasterize_glyph_by_id: ?RasterizeGlyphByIdFn = null,

    // ASCII fast path table callback (NULL = no fast path, always use shaping)
    on_get_ascii_table: ?GetAsciiTableFn = null,

    // Main row-buffer scroll fast path notification (optional)

    // External grid (sub-grid) row-buffer scroll fast path notification (optional)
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

    // Restart UI event observer (informational; core handles reconnect).
    // Appended at the end of the struct to preserve ABI for older callers
    // that pass a smaller callbacks_size to zonvie_core_create.
    on_restart: ?*const fn (ctx: ?*anyopaque, listen_addr: [*]const u8, listen_addr_len: usize) callconv(.c) void = null,

    // Connect UI event observer (informational; core handles reconnect).
    // Appended after on_restart for the same ABI-compat reason. Old callers
    // that don't fill this field get a null callback and lose the
    // notification — the reconnect itself still happens transparently.
    on_connect: ?*const fn (ctx: ?*anyopaque, server_addr: [*]const u8, server_addr_len: usize) callconv(.c) void = null,

    // AI-agent work status per tab. Appended at the end for ABI compat (see
    // on_restart note). Low 7 bits of state: 0=none, 1=idle (agent present,
    // done), 2=working/claude, 3=working/braille (codex & generic),
    // 4=waiting for user input (a decision prompt is on screen). Bit 7 (0x80)
    // is a "fire the OS notification now" flag (only combined with base 1 or
    // 4); frontends render the indicator from state & 0x7F and must not
    // edge-detect notifications themselves.
    on_agent_status: ?*const fn (ctx: ?*anyopaque, tab_handle: i64, state: u8, title: [*]const u8, title_len: usize) callconv(.c) void = null,

    // Neovim-initiated main grid resize (`:set columns=` / `:set lines=`).
    // Appended at the end for ABI compat (see on_restart note).
    on_main_grid_size: ?*const fn (ctx: ?*anyopaque, rows: u32, cols: u32) callconv(.c) void = null,

    // Per-surface layer placement, and grid buffer lifetime.
    // Appended at the end for ABI compat.
    on_surface_layout: ?*const fn (
        ctx: ?*anyopaque,
        surface_id: i64,
        layers: [*]const Layer,
        count: usize,
        surface_rows: u32,
        surface_cols: u32,
    ) callconv(.c) void = null,
    on_grid_destroy: ?*const fn (ctx: ?*anyopaque, grid_id: i64) callconv(.c) void = null,

    // Callback error reporting (ZONVIE_CALLBACK_ERROR_REPORTING gate).
    // Optional: NULL disables error reporting. Core continues after error;
    // this is informational. Appended at the end for ABI compat.
    on_callback_error: ?*const fn (ctx: ?*anyopaque, code: u32, component: [*]const u8, component_len: usize) callconv(.c) void = null,

    // Cells stamped as "just edited" this flush, for the iCellAge shader
    // input. Appended at the end for ABI compat; only fired after the
    // frontend opts in via zonvie_core_set_shader_inputs_enabled.
    on_cell_age_stamps: ?*const fn (
        ctx: ?*anyopaque,
        stamps: ?[*]const zonvie_cell_stamp,
        n: usize,
        clear: i32,
    ) callconv(.c) void = null,

    on_font_slot_load: ?FontSlotLoadFn = null,
    on_font_slot_release: ?FontSlotReleaseFn = null,
    on_grid_font: ?GridFontFn = null,
    on_shape_text_run_ex: ?ShapeTextRunExFn = null,
    on_rasterize_glyph_ex: ?RasterizeGlyphExFn = null,
    on_rasterize_glyph_by_id_ex: ?RasterizeGlyphExFn = null,
    // The cell texels of a row the flush just sent, for the iCellText shader
    // input. Appended at the end for ABI compat; only fired after the
    // frontend opts in via zonvie_core_set_shader_inputs_enabled.
    on_cell_text_row: ?*const fn (ctx: ?*anyopaque, row: *const zonvie_cell_text_row) callconv(.c) void = null,

    // The shader chain registry or the active chain changed; read
    // zonvie_core_shader_state. No core lock is held. Appended at the end
    // for ABI compat.
    on_shader_chains_changed: ?*const fn (ctx: ?*anyopaque) callconv(.c) void = null,

    // Split islands: the main surface's cards and the extent they and grid 1
    // are laid out on. Appended at the end for ABI compat.
    on_surface_cards: ?*const fn (ctx: ?*anyopaque, surface_id: i64, cards: [*]const Card, count: usize, extent_w_px: i32, extent_h_px: i32, map: ?*const SplitMap) callconv(.c) void = null,

    // Field layout is checked against include/zonvie_core.h in
    // abi_header_test.zig; the version must stay readable at offset 0.
    comptime {
        if (@offsetOf(Callbacks, "abi_version") != 0) {
            @compileError("Callbacks.abi_version offset mismatch! Expected 0.");
        }
    }
};

pub const zonvie_core = opaque {};

const CoreBox = struct {
    // Own an allocator for the core lifetime.
    gpa: std.heap.DebugAllocator(.{}) = .{},

    core: core.Core = undefined,
    cb: Callbacks = .{},
    ctx: ?*anyopaque = null,

    // Config for message routing
    msg_config: config.Config = .{},
    // A safe lifecycle-thread destroy is a one-shot ownership transfer.
    // Callback-thread destroy requests shutdown without claiming ownership so
    // the lifecycle thread can still release the retained box afterwards.
    destroy_claimed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn allocator(self: *CoreBox) std.mem.Allocator {
        return self.gpa.allocator();
    }
};

fn asBox(p: *zonvie_core) *CoreBox {
    return @ptrCast(@alignCast(p));
}

pub export fn zonvie_core_create(cb: ?*const Callbacks, callbacks_size: usize, ctx: ?*anyopaque) ?*zonvie_core {
    // Refuse a consumer built against a different callbacks layout before
    // anything else is read from it. Only abi_version is touched here: every
    // other field, on_log included, may sit at the wrong offset, so the
    // refusal cannot be logged. A zero callbacks_size still means "install no
    // callbacks at all", so nothing can be mis-wired and no version is read.
    if (cb) |p| {
        if (callbacks_size != 0) {
            if (callbacks_size < @sizeOf(u32)) return null;
            if (p.abi_version != CALLBACKS_ABI_VERSION) return null;
        }
    }

    // Eagerly initialize the shared Io before any worker threads spawn.
    clock.init();

    const box = std.heap.c_allocator.create(CoreBox) catch return null;

    // Initialize box state.
    box.* = .{
        .gpa = .{},
        .core = undefined,
        .cb = if (cb) |p| blk: {
            var result: Callbacks = .{}; // zero-init: all callbacks null
            if (callbacks_size == 0) {
                // Unspecified size: a whole-struct copy would read past a
                // smaller caller-side struct, so refuse rather than guess.
                break :blk result;
            }
            if (callbacks_size >= @sizeOf(Callbacks)) {
                // Current version: copy whole struct
                result = p.*;
            } else {
                // Older version with fewer fields: copy only what they provided
                const src = @as([*]const u8, @ptrCast(p));
                const dst = @as([*]u8, @ptrCast(&result));
                @memcpy(dst[0..callbacks_size], src[0..callbacks_size]);
            }
            break :blk result;
        } else .{},
        .ctx = ctx,
    };

    // Build core.Callbacks from the C-facing callback struct.
    const cb_core: core.Callbacks = .{
        .on_vertices_row = box.cb.on_vertices_row,

        .on_atlas_ensure_glyph = box.cb.on_atlas_ensure_glyph,
        .on_atlas_ensure_glyph_styled = box.cb.on_atlas_ensure_glyph_styled,

        .on_log = box.cb.on_log,

        .on_guifont = box.cb.on_guifont,
        .on_linespace = box.cb.on_linespace,

        .on_exit = box.cb.on_exit,
        .on_set_title = box.cb.on_set_title,
        .on_restart = box.cb.on_restart,
        .on_connect = box.cb.on_connect,

        .on_external_window = box.cb.on_external_window,
        .on_external_window_close = box.cb.on_external_window_close,

        .on_cursor_grid_changed = box.cb.on_cursor_grid_changed,

        // ext_cmdline callbacks
        .on_cmdline_show = box.cb.on_cmdline_show,
        .on_cmdline_hide = box.cb.on_cmdline_hide,
        .on_cmdline_pos = box.cb.on_cmdline_pos,
        .on_cmdline_special_char = box.cb.on_cmdline_special_char,
        .on_cmdline_block_show = box.cb.on_cmdline_block_show,
        .on_cmdline_block_append = box.cb.on_cmdline_block_append,
        .on_cmdline_block_hide = box.cb.on_cmdline_block_hide,

        // ext_popupmenu callbacks
        .on_popupmenu_show = box.cb.on_popupmenu_show,
        .on_popupmenu_hide = box.cb.on_popupmenu_hide,
        .on_popupmenu_select = box.cb.on_popupmenu_select,

        // ext_messages callbacks
        .on_msg_show = box.cb.on_msg_show,
        .on_msg_clear = box.cb.on_msg_clear,
        .on_msg_showmode = box.cb.on_msg_showmode,
        .on_msg_showcmd = box.cb.on_msg_showcmd,
        .on_msg_ruler = box.cb.on_msg_ruler,

        // Clipboard callbacks
        .on_clipboard_get = box.cb.on_clipboard_get,
        .on_clipboard_set = box.cb.on_clipboard_set,

        // SSH auth callback
        .on_ssh_auth_prompt = box.cb.on_ssh_auth_prompt,

        // ext_tabline callbacks
        .on_tabline_update = box.cb.on_tabline_update,
        .on_tabline_hide = box.cb.on_tabline_hide,
        .on_agent_status = box.cb.on_agent_status,

        // Neovim-initiated main grid resize
        .on_main_grid_size = box.cb.on_main_grid_size,

        // Per-surface layer placement and grid buffer lifetime
        .on_surface_layout = box.cb.on_surface_layout,
        .on_grid_destroy = box.cb.on_grid_destroy,

        // Cell-age stamps for the iCellAge shader input
        .on_cell_age_stamps = box.cb.on_cell_age_stamps,
        .on_cell_text_row = box.cb.on_cell_text_row,
        .on_shader_chains_changed = box.cb.on_shader_chains_changed,
        .on_surface_cards = box.cb.on_surface_cards,

        // Grid scroll notification
        .on_grid_scroll = box.cb.on_grid_scroll,

        // IME off notification
        .on_ime_off = box.cb.on_ime_off,

        // Quit request notification
        .on_quit_requested = box.cb.on_quit_requested,

        // Phase 2: Core-managed atlas
        .on_rasterize_glyph = box.cb.on_rasterize_glyph,
        .on_atlas_upload = box.cb.on_atlas_upload,
        .on_atlas_create = box.cb.on_atlas_create,

        // Flush bracketing (for GPU buffer management)
        .on_flush_begin = box.cb.on_flush_begin,
        .on_flush_end = box.cb.on_flush_end,

        // Neovim default_colors_set notification
        .on_default_colors_set = box.cb.on_default_colors_set,

        // ext_windows layout operation callbacks
        .on_win_move = box.cb.on_win_move,
        .on_win_exchange = box.cb.on_win_exchange,
        .on_win_rotate = box.cb.on_win_rotate,
        .on_win_resize_equal = box.cb.on_win_resize_equal,
        .on_win_move_cursor = box.cb.on_win_move_cursor,

        // Phase B: Text-run shaping (ligatures)
        .on_shape_text_run = box.cb.on_shape_text_run,
        .on_rasterize_glyph_by_id = box.cb.on_rasterize_glyph_by_id,

        // ASCII fast path
        .on_get_ascii_table = box.cb.on_get_ascii_table,

        // Main row-buffer scroll fast path notification

        // External grid row-buffer scroll fast path notification
        .on_grid_row_scroll = box.cb.on_grid_row_scroll,

        .on_callback_error = box.cb.on_callback_error,
        .on_font_slot_load = box.cb.on_font_slot_load,
        .on_font_slot_release = box.cb.on_font_slot_release,
        .on_grid_font = box.cb.on_grid_font,
        .on_shape_text_run_ex = box.cb.on_shape_text_run_ex,
        .on_rasterize_glyph_ex = box.cb.on_rasterize_glyph_ex,
        .on_rasterize_glyph_by_id_ex = box.cb.on_rasterize_glyph_by_id_ex,
    };

    box.core = core.Core.init(box.allocator(), cb_core, ctx);

    return @ptrCast(box);
}

pub export fn zonvie_core_destroy(p: ?*zonvie_core) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);

    // The RPC/redraw thread may be inside a frontend callback. Joining that
    // stack here self-deadlocks, while asynchronously freeing the box would
    // invalidate callback context/local handle copies. Request shutdown but do
    // not claim destruction: the frontend must finish it later from its
    // lifecycle thread.
    if (box.core.isCurrentThreadUnsafeForTeardown()) {
        box.core.stop();
        return;
    }

    if (box.destroy_claimed.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return;

    box.core.stop();
    // stop() is idempotent and non-blocking for a concurrent teardown owner;
    // the allocator and CoreBox must outlive that owner.
    if (!box.core.waitUntilStopped()) return;
    _ = box.gpa.deinit();
    std.heap.c_allocator.destroy(box);
}

test "callback destroy can be completed after enclosing API returns" {
    const State = struct {
        core: ?*zonvie_core = null,
        callback_count: u32 = 0,

        fn onFlushBegin(ctx: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.callback_count += 1;
            zonvie_core_destroy(self.core);
        }
    };

    var state = State{};
    var callbacks: Callbacks = .{ .on_flush_begin = State.onFlushBegin };
    const p = zonvie_core_create(&callbacks, @sizeOf(Callbacks), &state) orelse return error.OutOfMemory;
    state.core = p;
    const box = asBox(p);
    try box.core.grid.resizeGrid(1, 1, 1);

    // retry_flush models a UI-thread Core API that invokes a synchronous
    // callback. The callback's destroy request must not claim or free the box
    // while retry_flush still has grid_mu/redraw-thread state to unwind.
    zonvie_core_retry_flush(p);
    try std.testing.expectEqual(@as(u32, 1), state.callback_count);
    try std.testing.expect(!box.destroy_claimed.load(.acquire));
    try std.testing.expect(box.core.stop_flag.load(.acquire));
    try std.testing.expectEqual(@as(u8, 0), box.core.stop_state.load(.acquire));

    // Once the callback and enclosing API have both returned, the serialized
    // lifecycle owner can join teardown and release the retained handle.
    zonvie_core_destroy(p);
}

test "retry entry points reject work after stop is requested" {
    const State = struct {
        callback_count: u32 = 0,

        fn onFlushBegin(ctx: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.callback_count += 1;
        }
    };

    var state = State{};
    var callbacks: Callbacks = .{ .on_flush_begin = State.onFlushBegin };
    const p = zonvie_core_create(&callbacks, @sizeOf(Callbacks), &state) orelse return error.OutOfMemory;
    defer zonvie_core_destroy(p);
    const box = asBox(p);
    try box.core.grid.resizeGrid(1, 1, 1);

    box.core.stop_flag.store(true, .release);
    zonvie_core_retry_flush(p);
    zonvie_core_retry_flush_locked(p);
    try std.testing.expectEqual(@as(u32, 0), state.callback_count);
}

test "core creation refuses a callbacks struct from a different ABI version" {
    // A stale consumer can pass a callbacks_size equal to the current
    // @sizeOf while its layout differs, so the size check alone lets it
    // through; only abi_version can reject it.
    var stale: Callbacks = .{ .abi_version = CALLBACKS_ABI_VERSION + 1 };
    try std.testing.expect(zonvie_core_create(&stale, @sizeOf(Callbacks), null) == null);

    var zeroed: Callbacks = .{ .abi_version = 0 };
    try std.testing.expect(zonvie_core_create(&zeroed, @sizeOf(Callbacks), null) == null);

    var current: Callbacks = .{ .abi_version = CALLBACKS_ABI_VERSION };
    const p = zonvie_core_create(&current, @sizeOf(Callbacks), null) orelse return error.OutOfMemory;
    zonvie_core_destroy(p);
}

test "grid text extraction trims blanks and reports the size a short buffer needs" {
    const p = zonvie_core_create(null, 0, null) orelse return error.OutOfMemory;
    defer zonvie_core_destroy(p);
    const box = asBox(p);

    const gid = grid_mod.MESSAGE_GRID_ID;
    try box.core.grid.resizeGrid(gid, 4, 8);
    box.core.grid.clearGrid(gid);
    // Row 0 "hi", row 1 blank, row 2 "ok" with trailing blanks, row 3 blank.
    _ = box.core.grid.putCellGrid(gid, 0, 0, 'h', 0);
    _ = box.core.grid.putCellGrid(gid, 0, 1, 'i', 0);
    _ = box.core.grid.putCellGrid(gid, 2, 0, 'o', 0);
    _ = box.core.grid.putCellGrid(gid, 2, 1, 'k', 0);

    var buf: [32]u8 = undefined;
    const needed = zonvie_core_try_get_grid_text(p, gid, &buf, buf.len);
    try std.testing.expectEqual(@as(isize, 6), needed);
    try std.testing.expectEqualStrings("hi\n\nok", buf[0..@intCast(needed)]);

    // A buffer that cannot hold the whole text still reports the full size.
    var short: [2]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 6), zonvie_core_try_get_grid_text(p, gid, &short, short.len));

    // An unknown grid is empty, not an error.
    try std.testing.expectEqual(@as(isize, 0), zonvie_core_try_get_grid_text(p, 4242, &buf, buf.len));
}

test "current mode accessor returns a snapshot independent of core storage" {
    const p = zonvie_core_create(null, 0, null) orelse return error.OutOfMemory;
    defer zonvie_core_destroy(p);
    const box = asBox(p);

    @memset(box.core.grid.current_mode_name[0..], 0);
    @memcpy(box.core.grid.current_mode_name[0..6], "normal");
    const snapshot = zonvie_core_get_current_mode(p);

    box.core.grid_mu.lockUncancelable(clock.io());
    @memset(box.core.grid.current_mode_name[0..], 0);
    @memcpy(box.core.grid.current_mode_name[0..6], "insert");
    box.core.grid_mu.unlock(clock.io());

    try std.testing.expectEqualStrings("normal", std.mem.span(snapshot));
}

pub export fn zonvie_core_start(p: ?*zonvie_core, nvim_path_c: ?[*:0]const u8, rows: u32, cols: u32) callconv(.c) i32 {
    if (p == null) return -1;
    const box = asBox(p.?);
    const nvim_path = if (nvim_path_c) |s| std.mem.span(s) else "nvim";
    box.core.start(nvim_path, rows, cols) catch return -2;
    return 0;
}

/// Start in connect mode: attach to a running Neovim server at
/// listen_addr instead of spawning a child. Address forms supported:
///   POSIX (macOS, Linux): "host:port" (TCP) or "/abs/path" (Unix socket)
///   Windows:              "\\.\pipe\..." (named pipe); TCP and Unix
///                         sockets are not yet supported.
///
/// Address validity (parse errors and platform-unsupported forms) is
/// checked synchronously and returned as -3 before the run-loop thread
/// is spawned, so callers can react immediately instead of waiting for
/// an async on_exit.
pub export fn zonvie_core_start_connect(
    p: ?*zonvie_core,
    listen_addr: ?[*]const u8,
    listen_addr_len: usize,
    rows: u32,
    cols: u32,
) callconv(.c) i32 {
    if (p == null) return -1;
    const box = asBox(p.?);
    const addr = if (listen_addr) |s| s[0..listen_addr_len] else {
        box.core.log.write("[c_api] start_connect: listen_addr=null -> -3\n", .{});
        return -3;
    };
    box.core.log.write("[c_api] start_connect: enter addr_len={d} addr=\"{s}\"\n", .{ addr.len, addr });
    if (addr.len == 0) {
        box.core.log.write("[c_api] start_connect: empty addr -> -3\n", .{});
        return -3;
    }
    const supported = rpc_transport.isAddrSupported(addr);
    box.core.log.write("[c_api] start_connect: isAddrSupported(\"{s}\") = {}\n", .{ addr, supported });
    if (!supported) return -3;
    box.core.startConnect(addr, rows, cols) catch return -2;
    box.core.log.write("[c_api] start_connect: thread spawned, returning 0\n", .{});
    return 0;
}

pub export fn zonvie_core_stop(p: ?*zonvie_core) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    box.core.stop();
}

/// Notify the core that actual layout dimensions are ready. Must be called from
/// the UI thread after the renderer is initialized and rows/cols are computed.
/// This unblocks the RPC thread so it can send nvim_ui_attach with the correct
/// size, preventing Neovim from rendering the initial splash at the wrong position.
pub export fn zonvie_core_notify_layout_ready(p: ?*zonvie_core, rows: u32, cols: u32) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    box.core.notifyLayoutReady(rows, cols);
}

pub export fn zonvie_core_send_input(p: ?*zonvie_core, keys: ?[*]const u8, len: usize) callconv(.c) void {
    if (p == null or keys == null or len == 0) return;
    const box = asBox(p.?);
    box.core.sendInput(keys.?[0..len]);
}

pub export fn zonvie_core_perf_now_ns() callconv(.c) i64 {
    return @intCast(clock.nowNs());
}

/// Row-scroll blit arithmetic. Stateless, so no core handle: the answer
/// depends only on the geometry passed in. The Windows frontend calls
/// `row_scroll` directly as Zig; these exist for the macOS side.
pub export fn zonvie_core_row_scroll_plan_make(
    row_start: u32,
    row_end: u32,
    rows_delta: i32,
    origin_x_px: i32,
    origin_y_px: i32,
    width_px: i32,
    texture_width_px: i32,
    texture_height_px: i32,
    row_height_px: i32,
    out: ?*row_scroll.Plan,
) callconv(.c) bool {
    const dst = out orelse return false;
    const plan = row_scroll.make(
        row_start,
        row_end,
        rows_delta,
        origin_x_px,
        origin_y_px,
        width_px,
        texture_width_px,
        texture_height_px,
        row_height_px,
    ) orelse return false;
    dst.* = plan;
    return true;
}

pub export fn zonvie_core_row_scroll_dirty_rows_without_blit(
    row_start: u32,
    row_end: u32,
    origin_y_px: i32,
    texture_height_px: i32,
    row_height_px: i32,
    out_row_start: ?*u32,
    out_row_end: ?*u32,
) callconv(.c) bool {
    const s = out_row_start orelse return false;
    const e = out_row_end orelse return false;
    const rows = row_scroll.dirtyRowsWithoutBlit(
        row_start,
        row_end,
        origin_y_px,
        texture_height_px,
        row_height_px,
    ) orelse return false;
    s.* = rows[0];
    e.* = rows[1];
    return true;
}

/// See `damage_bands.bands`. The Windows frontend calls it directly as Zig.
pub export fn zonvie_core_damage_bands(
    spans: ?[*]const damage_bands.Band,
    span_count: usize,
    row_height_px: i32,
    surface_height_px: i32,
    out: ?[*]damage_bands.Band,
    out_capacity: usize,
) callconv(.c) usize {
    // A C caller's argument, so checked rather than asserted; the header
    // requires out_capacity >= 1.
    const dst = out orelse return 0;
    if (out_capacity == 0) return 0;
    const src: []const damage_bands.Band = if (spans) |s| s[0..span_count] else &.{};
    return damage_bands.bands(src, row_height_px, surface_height_px, dst[0..out_capacity]);
}

/// See `damage_bands.layerRowsForBand`.
pub export fn zonvie_core_damage_band_layer_rows(
    band: damage_bands.Band,
    origin_y_px: i32,
    layer_rows: u32,
    row_height_px: i32,
    out_first_row: ?*u32,
    out_last_row: ?*u32,
) callconv(.c) bool {
    const f = out_first_row orelse return false;
    const l = out_last_row orelse return false;
    const rows = damage_bands.layerRowsForBand(band, origin_y_px, layer_rows, row_height_px) orelse return false;
    f.* = rows[0];
    l.* = rows[1];
    return true;
}

/// See `damage_bands.bandForLayerRow`.
pub export fn zonvie_core_damage_band_for_layer_row(
    bands: ?[*]const damage_bands.Band,
    band_count: usize,
    origin_y_px: i32,
    row: u32,
    row_height_px: i32,
    out_band: ?*damage_bands.Band,
) callconv(.c) bool {
    const dst = out_band orelse return false;
    const list: []const damage_bands.Band = if (bands) |b| b[0..band_count] else &.{};
    dst.* = damage_bands.bandForLayerRow(list, origin_y_px, row, row_height_px) orelse return false;
    return true;
}

/// Layout must match `zonvie_row_scroll_merge` in include/zonvie_frontend.h.
pub const RowScrollMergeC = extern struct {
    staged: row_scroll.Staged,
    superseded: row_scroll.Staged,
    has_superseded: u32,
    _pad: u32 = 0,
};

/// The cursor's bounds on a surface: the vertex box moved to the origin that
/// places its grid. False, leaving *out untouched, for no vertices.
pub export fn zonvie_core_cursor_rect(
    verts: ?[*]const Vertex,
    count: usize,
    origin_x_px: f32,
    origin_y_px: f32,
    out: ?*cursor_rect.Rect,
) callconv(.c) bool {
    const dst = out orelse return false;
    const v = verts orelse return false;
    dst.* = cursor_rect.bounds(Vertex, v[0..count], origin_x_px, origin_y_px) orelse return false;
    return true;
}

/// Fold a row scroll into whatever is staged for the same grid. `existing` is
/// null when nothing is staged.
pub export fn zonvie_core_row_scroll_merge(
    existing: ?*const row_scroll.Staged,
    incoming: ?*const row_scroll.Staged,
    out: ?*RowScrollMergeC,
) callconv(.c) bool {
    const inc = incoming orelse return false;
    const dst = out orelse return false;
    const merged = row_scroll.mergeStaged(
        if (existing) |e| e.* else null,
        inc.*,
    );
    dst.staged = merged.staged;
    if (merged.superseded) |sup| {
        dst.superseded = sup;
        dst.has_superseded = 1;
    } else {
        dst.superseded = std.mem.zeroes(row_scroll.Staged);
        dst.has_superseded = 0;
    }
    return true;
}

/// Layout must match `zonvie_over_blit_rows` in include/zonvie_frontend.h. The
/// core answers in Zig optionals; C gets a flag beside each range.
pub const OverBlitRowsC = extern struct {
    above_first: u32,
    above_last: u32,
    under_first: u32,
    under_last: u32,
    shifted_first: u32,
    shifted_last: u32,
    has_above: u32,
    has_under: u32,
    has_shifted: u32,
};

pub export fn zonvie_core_row_scroll_over_blit_rows(
    plan: ?*const row_scroll.Plan,
    rows_delta: i32,
    above_left_px: i32,
    above_top_px: i32,
    above_rows: u32,
    above_cols: u32,
    cell_width_px: i32,
    row_height_px: i32,
    out: ?*OverBlitRowsC,
) callconv(.c) bool {
    const p = plan orelse return false;
    const dst = out orelse return false;
    const over = row_scroll.overBlitRows(
        p.*,
        rows_delta,
        above_left_px,
        above_top_px,
        above_rows,
        above_cols,
        cell_width_px,
        row_height_px,
    ) orelse return false;
    dst.* = .{
        .above_first = if (over.above) |a| a[0] else 0,
        .above_last = if (over.above) |a| a[1] else 0,
        .under_first = if (over.under) |u| u[0] else 0,
        .under_last = if (over.under) |u| u[1] else 0,
        .shifted_first = if (over.shifted) |s| s[0] else 0,
        .shifted_last = if (over.shifted) |s| s[1] else 0,
        .has_above = @intFromBool(over.above != null),
        .has_under = @intFromBool(over.under != null),
        .has_shifted = @intFromBool(over.shifted != null),
    };
    return true;
}

// Build-time version string from `git describe`, null-terminated for C.
const version_cstr: [*:0]const u8 = std.fmt.comptimePrint("{s}", .{build_options.version});

pub export fn zonvie_version() callconv(.c) [*:0]const u8 {
    return version_cstr;
}

/// Record an input trace sample. Drops the sample
/// (no [perf_input] line for this seq) if grid_mu could not be acquired,
/// rather than blocking the input-send path with the very lock this trace
/// exists to measure contention on. Returns true if the sample was recorded.
pub export fn zonvie_core_try_note_input_trace(p: ?*zonvie_core, seq: u64, sent_ns: i64) callconv(.c) bool {
    if (p == null) return false;
    const box = asBox(p.?);
    return box.core.tryNoteInputTrace(seq, sent_ns);
}

/// Notify Neovim of window focus change (triggers FocusGained/FocusLost autocmds).
pub export fn zonvie_core_set_focus(p: ?*zonvie_core, gained: bool) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    box.core.requestUiSetFocus(gained);
}

/// Set a global Neovim option value via `nvim_set_option_value`.
/// Used by frontends to sync the effective `guifont` back to Neovim so
/// `:set guifont?` reports what the frontend is actually rendering.
pub export fn zonvie_core_set_option_value(
    p: ?*zonvie_core,
    name: ?[*]const u8,
    name_len: usize,
    value: ?[*]const u8,
    value_len: usize,
) callconv(.c) void {
    if (p == null or name == null or name_len == 0 or value == null) return;
    const box = asBox(p.?);
    box.core.requestSetOptionValue(name.?[0..name_len], value.?[0..value_len]) catch {};
}

/// Send a Neovim command (via nvim_command API, does not show in cmdline)
/// Ask Neovim to close the window shown in `grid_id` (a user closing an
/// external OS window). Returns 1 when a request was sent, 0 when the grid
/// has no Neovim window or the request could not be queued.
pub export fn zonvie_core_request_win_close(p: ?*zonvie_core, grid_id: i64) callconv(.c) c_int {
    if (p == null) return 0;
    const box = asBox(p.?);
    const sent = box.core.requestWinClose(grid_id) catch return 0;
    return @intFromBool(sent);
}

pub export fn zonvie_core_send_command(p: ?*zonvie_core, cmd: ?[*]const u8, len: usize) callconv(.c) void {
    if (p == null or cmd == null or len == 0) return;
    const box = asBox(p.?);
    box.core.requestCommand(cmd.?[0..len]) catch {};
}

/// Open `count` UTF-8 paths with `:drop` (all in one command) or, with
/// `tab_per_file`, one `:tab drop` each. Escaped server-side by fnameescape.
pub export fn zonvie_core_drop_paths(
    p: ?*zonvie_core,
    paths: ?[*]const [*]const u8,
    lens: ?[*]const usize,
    count: usize,
    tab_per_file: c_int,
) callconv(.c) void {
    if (p == null or paths == null or lens == null or count == 0) return;
    const box = asBox(p.?);
    const slices = box.core.alloc.alloc([]const u8, count) catch return;
    defer box.core.alloc.free(slices);
    for (slices, 0..) |*s, i| s.* = paths.?[i][0..lens.?[i]];
    box.core.requestDropPaths(slices, tab_per_file != 0) catch {};
}

/// Set/update IME preedit (composition) text.
/// target_start/target_end are UTF-8 byte offsets into `text` marking the
/// clause being converted (highlighted distinctly); pass target_start >=
/// target_end when there is no target clause.
/// Returns 1 if the core placed the preedit as an inline extmark (the frontend
/// should hide its own preedit overlay), 0 if the frontend should display the
/// preedit itself (extmark mode disabled, or not in insert/replace mode).
pub export fn zonvie_core_set_preedit(
    p: ?*zonvie_core,
    text: ?[*]const u8,
    len: usize,
    target_start: usize,
    target_end: usize,
) callconv(.c) c_int {
    if (p == null) return 0;
    const box = asBox(p.?);
    const text_slice: []const u8 = if (text != null and len > 0) text.?[0..len] else &[_]u8{};
    return if (box.core.setPreedit(text_slice, target_start, target_end)) 1 else 0;
}

test "the five byte-buffer entry points ignore a NULL buffer instead of dereferencing it" {
    const p = zonvie_core_create(null, 0, null) orelse return error.OutOfMemory;
    defer zonvie_core_destroy(p);
    zonvie_core_send_input(p, null, 3);
    zonvie_core_set_option_value(p, null, 3, null, 3);
    zonvie_core_set_option_value(p, "guifont", 7, null, 3);
    zonvie_core_send_command(p, null, 3);
    zonvie_core_drop_paths(p, null, null, 1, 0);
    const one_len = [_]usize{1};
    zonvie_core_drop_paths(p, null, &one_len, 1, 0);
    try std.testing.expectEqual(@as(c_int, 0), zonvie_core_set_preedit(p, null, 3, 0, 0));
}

/// Clear any inline preedit extmark (called on IME commit or cancel).
pub export fn zonvie_core_clear_preedit(p: ?*zonvie_core) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    box.core.clearPreedit();
}

/// Request graceful quit (called by frontend on window close button).
/// This checks for unsaved buffers and calls on_quit_requested callback.
pub export fn zonvie_core_request_quit(p: ?*zonvie_core) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    box.core.requestQuit();
}

/// Confirm quit after user dialog (called after on_quit_requested).
/// force: if non-zero, use :qa! (discard changes), otherwise :qa
pub export fn zonvie_core_quit_confirmed(p: ?*zonvie_core, force: c_int) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    box.core.quitConfirmed(force != 0);
}

/// Send raw data to child process stdin (for SSH password input).
/// Used when on_ssh_auth_prompt callback is triggered.
pub export fn zonvie_core_send_stdin_data(p: ?*zonvie_core, data: [*]const u8, len: i32) callconv(.c) void {
    if (p == null) return;
    if (len <= 0) return;
    const box = asBox(p.?);
    box.core.sendStdinData(data[0..@as(usize, @intCast(len))]);
}

pub export fn zonvie_core_send_key_event(
    p: ?*zonvie_core,
    keycode: u32,
    mods: u32,
    chars_ptr: ?[*]const u8,
    chars_len: i32,
    ign_ptr: ?[*]const u8,
    ign_len: i32,
) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);

    const chars: []const u8 = if (chars_ptr != null and chars_len > 0)
        chars_ptr.?[0..@as(usize, @intCast(chars_len))]
    else
        &[_]u8{};

    const ign: []const u8 = if (ign_ptr != null and ign_len > 0)
        ign_ptr.?[0..@as(usize, @intCast(ign_len))]
    else
        &[_]u8{};

    box.core.sendKeyEvent(keycode, mods, chars, ign);
}

pub export fn zonvie_core_resize(p: ?*zonvie_core, rows: u32, cols: u32) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    _ = box.core.resize(rows, cols);
}

/// Request resize of a specific grid (for external windows).
pub export fn zonvie_core_try_resize_grid(p: ?*zonvie_core, grid_id: i64, rows: u32, cols: u32) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    box.core.requestTryResizeGrid(grid_id, rows, cols);
}

pub export fn zonvie_core_external_resize_outstanding(p: ?*zonvie_core, grid_id: i64, rows: u32, cols: u32) callconv(.c) c_int {
    if (p == null) return 0;
    return @intFromBool(asBox(p.?).core.osResizeOutstanding(grid_id, rows, cols));
}

pub export fn zonvie_core_update_layout_px(
    p: ?*zonvie_core,
    drawable_w_px: u32,
    drawable_h_px: u32,
    cell_w_px: u32,
    cell_h_px: u32,
) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    if (box.core.updateLayoutPx(drawable_w_px, drawable_h_px, cell_w_px, cell_h_px)) {
        // Standalone layout changes must publish main and external vertices
        // together. Re-entrant redraw callbacks are flushed by their batch.
        zonvie_core_retry_flush(p);
    }
}

/// Non-blocking version of zonvie_core_update_layout_px, for callers that
/// must not stall the calling thread (e.g. drag-resize on the UI thread)
/// if the core thread is mid-flush holding grid_mu. Returns false ("busy")
/// if grid_mu could not be acquired; the caller must retry shortly, since
/// unlike a read-only trace this is a write that must not be dropped.
///
/// `screen_cols` folds zonvie_core_set_screen_cols into the same critical
/// section: pass 0 to keep the value last supplied, or a display-derived
/// count to replace it.
/// Taking grid_mu a second time via the blocking set_screen_cols would negate
/// the whole point of this entry point. `cmdline_default_cols` folds
/// zonvie_core_set_cmdline_default_cols in for the same reason; 0 keeps the
/// current value.
pub export fn zonvie_core_try_update_layout_px(
    p: ?*zonvie_core,
    drawable_w_px: u32,
    drawable_h_px: u32,
    cell_w_px: u32,
    cell_h_px: u32,
    screen_cols: u32,
    cmdline_default_cols: u32,
) callconv(.c) bool {
    // A null handle is permanently unusable, not transiently busy. Returning
    // "busy" here would make a conforming caller retry forever.
    if (p == null) return true;
    const box = asBox(p.?);
    const cp = &box.core;
    if (cp.stop_flag.load(.acquire)) return true;

    if (cp.onRedrawThread()) {
        // Re-entrant redraw callback: grid_mu is already held by this thread
        // and the in-progress batch publishes the result. Do NOT retry the
        // flush here -- that would re-acquire the non-recursive grid_mu this
        // thread already owns. Same reasoning as the blocking twin above.
        _ = cp.updateLayoutPxLocked(drawable_w_px, drawable_h_px, cell_w_px, cell_h_px);
        if (screen_cols != 0) cp.setScreenColsLocked(screen_cols);
        if (cmdline_default_cols != 0) cp.grid.cmdline_default_cols = cmdline_default_cols;
        return true;
    }

    const acquired = cp.grid_mu.tryLock();
    cp.perf_lock_layout.record(acquired);
    if (!acquired) return false;
    defer cp.grid_mu.unlock(clock.io());
    const changed = cp.updateLayoutPxLocked(drawable_w_px, drawable_h_px, cell_w_px, cell_h_px);
    if (screen_cols != 0) cp.setScreenColsLocked(screen_cols);
    if (cmdline_default_cols != 0) cp.grid.cmdline_default_cols = cmdline_default_cols;
    if (changed) {
        // Standalone layout changes must publish main and external vertices
        // together, still holding the lock tryLock just acquired. Dropping it
        // and calling zonvie_core_retry_flush would re-acquire grid_mu with an
        // unbounded blocking wait -- exactly what this entry point avoids.
        retryFlushLocked(cp);
    }
    return true;
}

/// Set screen width in cells (for cmdline max width). Kept across layout
/// updates; 0 lets the main grid's cols stand in again.
pub export fn zonvie_core_set_screen_cols(p: ?*zonvie_core, cols: u32) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    box.core.setScreenCols(cols);
}

/// zonvie_split_islands_metrics: the frontend's card sizes in device pixels.
pub const zonvie_split_islands_metrics = extern struct {
    margin_px: i32,
    padding_px: i32,
    gap_px: i32,
};

/// Turn split islands on with `m` (device pixels), or off with null. The
/// next flush republishes the main surface's layers and cards and refits the
/// main grid. A metric below 0, or gap + 2 * padding not above 0, is refused
/// as off.
pub export fn zonvie_core_set_split_islands(p: ?*zonvie_core, m: ?*const zonvie_split_islands_metrics) callconv(.c) void {
    if (p == null) return;
    const cp = &asBox(p.?).core;
    const cfg: ?core.SplitIslandsConfig = if (m) |v|
        (if (v.margin_px >= 0 and v.padding_px >= 0 and v.gap_px >= 0 and v.gap_px + 2 * v.padding_px > 0)
            .{ .margin_px = v.margin_px, .padding_px = v.padding_px, .gap_px = v.gap_px }
        else
            null)
    else
        null;
    if (cp.onRedrawThread()) {
        // The batch in progress publishes it.
        cp.split_islands_cfg = cfg;
        return;
    }
    cp.grid_mu.lockUncancelable(clock.io());
    cp.split_islands_cfg = cfg;
    cp.grid_mu.unlock(clock.io());
    zonvie_core_retry_flush(p);
}

/// Set the cmdline's default width in cells: the width it shows before its
/// content needs more, clamped up by zonvie_core_set_screen_cols. Only the
/// frontend knows the window chrome beside the cmdline grid, so it derives
/// this from the main window width. 0 restores the main grid's width.
pub export fn zonvie_core_set_cmdline_default_cols(p: ?*zonvie_core, cols: u32) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    box.core.setCmdlineDefaultCols(cols);
}

pub export fn zonvie_core_set_log_enabled(p: ?*zonvie_core, enabled: i32) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);

    const on = enabled != 0;
    // Logger.write() is a no-op when cb is null.
    box.core.log.cb = if (on) box.cb.on_log else null;
}

/// When enabled is non-zero, only [perf...] log lines are emitted; all other
/// debug logs ([scroll_debug], [cmdline], [msg], etc.) are dropped at the
/// Logger.write boundary. Independent of zonvie_core_set_log_enabled — caller
/// must still enable logging for any output to appear. Intended for low-noise
/// hot-path profiling.
pub export fn zonvie_core_set_log_perf_only(p: ?*zonvie_core, enabled: i32) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    box.core.log.perf_only = (enabled != 0);
}

/// Scroll-pipeline analysis mode: when enabled is non-zero, only [perf...]
/// and [scroll_debug] log lines are emitted, so the input -> grid_scroll ->
/// flush -> commit -> draw chain can be traced without other debug noise.
/// Takes precedence over zonvie_core_set_log_perf_only when both are set.
/// Independent of zonvie_core_set_log_enabled — caller must still enable
/// logging for any output to appear.
pub export fn zonvie_core_set_log_scroll_only(p: ?*zonvie_core, enabled: i32) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    box.core.log.scroll_only = (enabled != 0);
}

/// Verbose tier: when enabled is non-zero, the highest-frequency per-row /
/// per-glyph log lines ([perf] row_mode / row_mode_post, [shape_dump],
/// [glyph_quad]) are also emitted. Off by default because their formatting
/// and I/O cost is heavy enough to perturb the measured pipeline (~1-2ms
/// per flush). Independent of zonvie_core_set_log_enabled — caller must
/// still enable logging for any output to appear.
pub export fn zonvie_core_set_log_verbose(p: ?*zonvie_core, enabled: i32) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    box.core.log.verbose = (enabled != 0);
}

/// Enable ext_cmdline UI extension. Must be called before zonvie_core_start().
/// When enabled, cmdline is rendered as a separate external window.
pub export fn zonvie_core_set_ext_cmdline(p: ?*zonvie_core, enabled: i32) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    const was_enabled = box.core.ext_cmdline_enabled;
    box.core.ext_cmdline_enabled = (enabled != 0);
    box.core.log.write("[c_api] zonvie_core_set_ext_cmdline called: enabled={d} -> ext_cmdline_enabled={any} (was {any})\n", .{ enabled, box.core.ext_cmdline_enabled, was_enabled });
}

/// Enable ext_popupmenu UI extension. Must be called before zonvie_core_start().
/// When enabled, popup menu events are sent to frontend callbacks.
pub export fn zonvie_core_set_ext_popupmenu(p: ?*zonvie_core, enabled: i32) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    const was_enabled = box.core.ext_popupmenu_enabled;
    box.core.ext_popupmenu_enabled = (enabled != 0);
    box.core.log.write("[c_api] zonvie_core_set_ext_popupmenu called: enabled={d} -> ext_popupmenu_enabled={any} (was {any})\n", .{ enabled, box.core.ext_popupmenu_enabled, was_enabled });
}

/// Set glyph cache sizes for performance tuning.
/// ascii_size: cache size for ASCII chars (0-127) × 4 style combinations (default: 512, min: 128)
/// non_ascii_size: hash table size for non-ASCII chars (default: 256, min: 64)
/// Must be called before zonvie_core_start(). Ignored after start: resizing
/// frees the caches a flush on the core thread may be reading.
pub export fn zonvie_core_set_glyph_cache_size(p: ?*zonvie_core, ascii_size: u32, non_ascii_size: u32) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    if (box.core.started) {
        box.core.log.write("[c_api] zonvie_core_set_glyph_cache_size: ignored (already started)\n", .{});
        return;
    }
    box.core.setGlyphCacheSize(ascii_size, non_ascii_size);
    box.core.log.write("[c_api] zonvie_core_set_glyph_cache_size: ascii={d} non_ascii={d}\n", .{ box.core.glyph_cache_ascii_size, box.core.glyph_cache_non_ascii_size });
}

/// Set glyph atlas texture size (square). Must be called before zonvie_core_start().
/// Ignored after start. size is clamped to [1024, 4096].
pub export fn zonvie_core_set_atlas_size(p: ?*zonvie_core, size: u32) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    if (box.core.started) {
        box.core.log.write("[c_api] zonvie_core_set_atlas_size: ignored (already started)\n", .{});
        return;
    }
    const clamped = @max(config.atlas_size_min, @min(config.atlas_size_max, size));
    box.core.atlas_w = clamped;
    box.core.atlas_h = clamped;
    box.core.log.write("[c_api] zonvie_core_set_atlas_size: {d}x{d}\n", .{ clamped, clamped });
}

/// Enable ext_messages UI extension. Must be called before zonvie_core_start().
/// When enabled, message events are sent to frontend callbacks instead of being
/// rendered in the global grid. Messages are displayed as external floating windows.
pub export fn zonvie_core_set_ext_messages(p: ?*zonvie_core, enabled: i32) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    const was_enabled = box.core.ext_messages_enabled;
    box.core.ext_messages_enabled = (enabled != 0);
    box.core.log.write("[c_api] zonvie_core_set_ext_messages called: enabled={d} -> ext_messages_enabled={any} (was {any})\n", .{ enabled, box.core.ext_messages_enabled, was_enabled });
}

/// Enable ext_tabline UI extension. Must be called before zonvie_core_start().
pub export fn zonvie_core_set_ext_tabline(p: ?*zonvie_core, enabled: i32) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    box.core.ext_tabline_enabled = (enabled != 0);
    box.core.log.write("[c_api] zonvie_core_set_ext_tabline: enabled={any}\n", .{box.core.ext_tabline_enabled});
}

/// Enable ext_windows UI extension. Must be called before zonvie_core_start().
/// Opt in to the per-flush cell-age stamp list (on_cell_age_stamps). Off by
/// default: with it off the core records nothing and never fires the
/// callback, so a frontend without an edit-effect shader pays nothing.
/// Turning it off also drops anything recorded for the in-flight flush.
pub export fn zonvie_core_set_shader_inputs_enabled(p: ?*zonvie_core, flags: i32) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    // Unknown bits (and a negative value's sign bit) are ignored.
    const on: u32 = @as(u32, @bitCast(flags)) & (SHADER_INPUT_CELL_AGE | SHADER_INPUT_CELL_TEXT);
    // Called from the frontend's render/UI thread after zonvie_core_start,
    // while the core thread may be inside handleRedraw recording stamps into
    // the same fields. grid_mu serialises the two; without it the OFF path's
    // resetCellStamps() raced stampEditedCells' `cell_stamp_count += 1`.
    // Callers must not invoke this from inside a core callback (grid_mu is
    // held there and this mutex is not recursive) — both frontends call it
    // from their shader-pipeline build, which runs on their own thread.
    // No flush runs here; see include/zonvie_core.h for who drives it.
    box.core.grid_mu.lockUncancelable(clock.io());
    box.core.setShaderInputsEnabledLocked(on);
    box.core.grid_mu.unlock(clock.io());
    box.core.log.write("[c_api] zonvie_core_set_shader_inputs_enabled: flags={d}\n", .{on});
}

/// Declare the highlight groups the loaded shader names with
/// `@zonvie-hl-groups:`; see include/zonvie_frontend.h. Same thread and lock
/// rules as zonvie_core_set_shader_inputs_enabled.
pub export fn zonvie_core_set_shader_hl_groups(p: ?*zonvie_core, source: ?[*]const u8, len: usize) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    const src: []const u8 = if (source) |s| s[0..len] else &.{};
    box.core.grid_mu.lockUncancelable(clock.io());
    box.core.setShaderHlGroupsLocked(src);
    box.core.grid_mu.unlock(clock.io());
    box.core.sendShaderHlUnlink();
    box.core.sendShaderResults();
}

pub const SHADER_NAME_MAX: u32 = 63;
pub const SHADER_ACTIVE_DEFAULT = frontend_rules.SHADER_ACTIVE_DEFAULT;
pub const SHADER_ACTIVE_NONE = frontend_rules.SHADER_ACTIVE_NONE;
pub const SHADER_ACTIVE_NAMED = frontend_rules.SHADER_ACTIVE_NAMED;

comptime {
    std.debug.assert(SHADER_NAME_MAX == shader_registry.max_name_bytes);
}

pub const zonvie_shader_state = extern struct {
    revision: u32,
    active_kind: u32,
    active_name: [SHADER_NAME_MAX + 1]u8,
    chain_count: u32,
    registry_input_flags: u32,
    default_hl_shift: u8,
    default_hl_count: u8,
};

pub const zonvie_shader_chain_info = extern struct {
    name: [SHADER_NAME_MAX + 1]u8,
    generation: u32,
    state: u32,
    good_generation: u32,
    pass_count: u32,
    preserve_alpha: u8,
    hl_shift: u8,
    hl_count: u8,
};

fn copyShaderName(dst: *[SHADER_NAME_MAX + 1]u8, name: []const u8) void {
    @memset(dst, 0);
    @memcpy(dst[0..name.len], name);
}

/// Copies out under shader_registry_mu; see include/zonvie_frontend.h.
pub export fn zonvie_core_shader_state(p: ?*zonvie_core, out: ?*zonvie_shader_state) callconv(.c) void {
    const o = out orelse return;
    o.* = std.mem.zeroes(zonvie_shader_state);
    if (p == null) return;
    const c = &asBox(p.?).core;
    c.shader_registry_mu.lockUncancelable(clock.io());
    defer c.shader_registry_mu.unlock(clock.io());
    const r = &c.shader_registry;
    o.revision = r.revision();
    switch (r.activeNow()) {
        .default => o.active_kind = SHADER_ACTIVE_DEFAULT,
        .none => o.active_kind = SHADER_ACTIVE_NONE,
        .named => |n| {
            o.active_kind = SHADER_ACTIVE_NAMED;
            copyShaderName(&o.active_name, n);
        },
    }
    o.chain_count = @intCast(r.count());
    o.registry_input_flags = r.inputFlags();
    o.default_hl_shift = r.defaultHlShift();
    o.default_hl_count = r.defaultHlCount();
}

/// False (out zeroed) when `index` is past the last chain.
pub export fn zonvie_core_shader_chain_info(p: ?*zonvie_core, index: u32, out: ?*zonvie_shader_chain_info) callconv(.c) bool {
    const o = out orelse return false;
    o.* = std.mem.zeroes(zonvie_shader_chain_info);
    if (p == null) return false;
    const c = &asBox(p.?).core;
    c.shader_registry_mu.lockUncancelable(clock.io());
    defer c.shader_registry_mu.unlock(clock.io());
    const chain = c.shader_registry.at(index) orelse return false;
    copyShaderName(&o.name, chain.name);
    o.generation = chain.generation;
    o.state = @intFromEnum(chain.state);
    o.good_generation = chain.good_generation;
    o.pass_count = @intCast(chain.sources.len);
    o.preserve_alpha = @intFromEnum(chain.preserve_alpha);
    o.hl_shift = chain.hl_shift;
    o.hl_count = @intCast(chain.hl_names.len);
    return true;
}

pub const SHADER_WINDOW_CHAINS_MAX: u32 = 16;

comptime {
    std.debug.assert(SHADER_WINDOW_CHAINS_MAX == shader_registry.max_window_chains);
}

pub const zonvie_shader_window_chain = frontend_rules.ShaderWindowChain;

comptime {
    std.debug.assert(@typeInfo(@FieldType(zonvie_shader_window_chain, "name")).array.len == SHADER_NAME_MAX + 1);
}

/// Takes grid_mu (and shader_registry_mu inside it); see include/zonvie_frontend.h.
pub export fn zonvie_core_shader_window_chains(p: ?*zonvie_core, out: ?[*]zonvie_shader_window_chain, cap: u32) callconv(.c) u32 {
    const o = out orelse return 0;
    if (p == null or cap == 0) return 0;
    const c = &asBox(p.?).core;
    return @intCast(c.shaderWindowChains(o[0..cap]));
}

pub const zonvie_shader_sources = opaque {};

const ShaderSources = struct {
    passes: [][]u8,
    preserve_alpha: u8,

    fn destroy(self: *ShaderSources) void {
        const a = std.heap.c_allocator;
        for (self.passes) |s| a.free(s);
        a.free(self.passes);
        a.destroy(self);
    }
};

/// An owned copy of one generation's sources: the latest, or the last good
/// one while it is still held. NULL otherwise or out of memory.
pub export fn zonvie_core_shader_chain_sources(p: ?*zonvie_core, name: ?[*]const u8, name_len: usize, generation: u32) callconv(.c) ?*zonvie_shader_sources {
    if (p == null or name == null) return null;
    const c = &asBox(p.?).core;
    const a = std.heap.c_allocator;
    c.shader_registry_mu.lockUncancelable(clock.io());
    defer c.shader_registry_mu.unlock(clock.io());
    const chain = c.shader_registry.find(name.?[0..name_len]) orelse return null;
    const src: []const []u8, const pa = if (generation == chain.generation)
        .{ chain.sources, chain.preserve_alpha }
    else if (generation != 0 and generation == chain.good_generation and chain.good_sources != null)
        .{ chain.good_sources.?, chain.good_preserve_alpha }
    else
        return null;
    const out = a.create(ShaderSources) catch return null;
    out.* = .{ .passes = a.alloc([]u8, src.len) catch {
        a.destroy(out);
        return null;
    }, .preserve_alpha = @intFromEnum(pa) };
    for (out.passes) |*s| s.* = &.{};
    for (out.passes, src) |*d, s| {
        d.* = a.dupe(u8, s) catch {
            out.destroy();
            return null;
        };
    }
    return @ptrCast(out);
}

fn asSources(s: *const zonvie_shader_sources) *const ShaderSources {
    return @ptrCast(@alignCast(s));
}

pub export fn zonvie_shader_sources_count(s: ?*const zonvie_shader_sources) callconv(.c) u32 {
    const h = s orelse return 0;
    return @intCast(asSources(h).passes.len);
}

/// NULL (len 0) for a pass past the last.
pub export fn zonvie_shader_sources_get(s: ?*const zonvie_shader_sources, pass: u32, len: ?*usize) callconv(.c) ?[*]const u8 {
    if (len) |l| l.* = 0;
    const h = s orelse return null;
    const passes = asSources(h).passes;
    if (pass >= passes.len) return null;
    if (len) |l| l.* = passes[pass].len;
    return passes[pass].ptr;
}

pub export fn zonvie_shader_sources_preserve_alpha(s: ?*const zonvie_shader_sources) callconv(.c) u8 {
    const h = s orelse return 0;
    return asSources(h).preserve_alpha;
}

pub export fn zonvie_shader_sources_destroy(s: ?*zonvie_shader_sources) callconv(.c) void {
    const h = s orelse return;
    const self: *ShaderSources = @ptrCast(@alignCast(h));
    self.destroy();
}

/// See include/zonvie_frontend.h. Not from inside a core callback.
pub export fn zonvie_core_shader_chain_result(p: ?*zonvie_core, name: ?[*]const u8, name_len: usize, generation: u32, ok: bool, msg: ?[*]const u8, msg_len: usize) callconv(.c) void {
    if (p == null or name == null) return;
    const m: ?[]const u8 = if (msg) |s| s[0..msg_len] else null;
    asBox(p.?).core.shaderChainResult(name.?[0..name_len], generation, ok, m);
}

/// One iCellText texel (zonvie_cell_text_row.texels): x codepoint, y fg rgb24
/// with the ZONVIE_CELL_ATTR_* byte above it, z bg rgb24, w group mask.
/// Pre: colours are rgb24 (debug-asserted; release drops higher bits).
pub fn packCellTexel(cp: u32, fg_rgb: u32, bg_rgb: u32, style: u8, mask: u32) [4]u32 {
    std.debug.assert(fg_rgb <= 0xFFFFFF and bg_rgb <= 0xFFFFFF);
    return .{ cp, (fg_rgb & 0xFFFFFF) | (@as(u32, style) << 24), bg_rgb & 0xFFFFFF, mask };
}

test "packCellTexel puts cp in x, fg|attr<<24 in y, bg in z, mask in w" {
    const hl = @import("highlight.zig");
    const t = packCellTexel(0x41, 0x112233, 0x445566, hl.STYLE_BOLD | hl.STYLE_UNDERCURL, 0x8000_0001);
    try std.testing.expectEqual([4]u32{ 0x41, 0x112233 | (0x11 << 24), 0x445566, 0x8000_0001 }, t);
    // Every style bit lands in y's top byte unchanged.
    try std.testing.expectEqual(@as(u32, 0xFF00_0000), packCellTexel(0, 0, 0, 0xFF, 0)[1]);
}

pub export fn zonvie_core_set_ext_windows(p: ?*zonvie_core, enabled: i32) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    box.core.ext_windows_enabled = (enabled != 0);
    box.core.log.write("[c_api] zonvie_core_set_ext_windows: enabled={any}\n", .{box.core.ext_windows_enabled});
}

/// Process due message timeouts and render-maintenance retries. The legacy
/// exported name is retained for ABI compatibility; frontends normally call
/// this from the one-shot deadline query below.
pub export fn zonvie_core_tick_msg_throttle(p: ?*zonvie_core) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    // Lock grid_mu to synchronize with handleRedraw (RPC thread).
    // IMPORTANT: All callbacks fired from within this tick (on_external_window_close,
    // on_msg_clear, on_msg_show) execute while grid_mu is held. Frontend callback
    // implementations MUST NOT synchronously call back into core APIs that acquire
    // grid_mu. Use async dispatch (DispatchQueue.main.async on macOS, PostMessage
    // on Windows) instead.
    box.core.lockGridAsRedrawOwner();
    defer box.core.unlockGridAsRedrawOwner();
    tickMsgLocked(box);
}

fn tickMsgLocked(box: *CoreBox) void {
    box.core.processPendingMsgScroll();

    // The timeout can create/remove external grids. onFlush runs vertex
    // generation and external-window lifecycle notification inside the same
    // frontend bracket, so atlas publication and commit are one transaction.
    var fctx = flush_mod.FlushCtx{ .core = &box.core };
    flush_mod.FlushCtx.onFlush(&fctx, box.core.grid.rows, box.core.grid.cols) catch |reason| {
        if (nvim_core.Core.isHardRenderFailure(reason)) box.core.failHardRender(reason);
    };
}

/// The msg_show float's close button. Hides the float through the auto-hide
/// path and runs the tick under the same lock hold, so a hover update queued
/// behind this call cannot pause the deadline before it fires. Same callback
/// rules as zonvie_core_tick_msg_throttle.
pub export fn zonvie_core_dismiss_msg_show(p: ?*zonvie_core) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    box.core.lockGridAsRedrawOwner();
    defer box.core.unlockGridAsRedrawOwner();
    flush_mod.dismissMsgShow(&box.core);
    tickMsgLocked(box);
}

/// Milliseconds until the next armed message deadline, or -1 when none is
/// armed and 0 when one is already due.
///
/// Rounds up: a deadline 1 ns away must report 1 ms, not 0, or a frontend
/// that trusts the value schedules a timer that fires before the deadline and
/// spins.
///
/// The caller owns grid_mu; this only reads under it.
fn nextMsgTimeoutMsLocked(box: *CoreBox) i64 {
    const deadline = flush_mod.nextMsgTimeoutNs(&box.core) orelse return -1;
    const now = clock.nowNs();
    if (deadline <= now) return 0;
    const remaining_ns = deadline - now;
    const remaining_ms = @divTrunc(remaining_ns - 1, std.time.ns_per_ms) + 1;
    return @intCast(remaining_ms);
}

/// Returns milliseconds until the earliest pending message or render-
/// maintenance deadline, clamped to >= 0. Returns -1 if no timeout is armed.
/// Frontends use this to schedule one timer instead of polling every frame.
/// Non-blocking: returns -2 if the lock could not be acquired. -2 is distinct from -1 ("no timeout pending" -- a real,
/// actionable answer) because the caller must NOT treat a busy lock as
/// "nothing pending": doing so could silently drop an armed msg_show/
/// msg_history/atlas maintenance deadline. On -2 the caller should re-arm its
/// timer for a short fixed retry instead of trusting a stale/absent value.
pub export fn zonvie_core_try_next_msg_timeout_ms(p: ?*zonvie_core) callconv(.c) i64 {
    if (p == null) return -2;
    const box = asBox(p.?);
    const acquired = box.core.grid_mu.tryLock();
    box.core.perf_lock_msg_timeout.record(acquired);
    if (!acquired) return -2;
    defer box.core.grid_mu.unlock(clock.io());
    return nextMsgTimeoutMsLocked(box);
}

/// Report whether the pointer rests on a message ext_float window. While
/// hovered the view's auto-hide countdown is stopped — the user is reading it,
/// or reaching for its copy button — and leaving restarts it at full length.
/// Ignores any grid that is not a message float.
///
/// Both transitions change the earliest pending deadline, so the caller must
/// re-arm its one-shot timer from zonvie_core_try_next_msg_timeout_ms afterwards.
pub export fn zonvie_core_set_msg_hover(p: ?*zonvie_core, grid_id: i64, hovered: i32) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    const ch: flush_mod.MsgChannel = switch (grid_id) {
        grid_mod.MESSAGE_GRID_ID => .show,
        grid_mod.MSG_HISTORY_GRID_ID => .history,
        else => return,
    };
    box.core.grid_mu.lockUncancelable(clock.io());
    defer box.core.grid_mu.unlock(clock.io());
    flush_mod.setChannelHover(&box.core, ch, hovered != 0);
}

pub export fn zonvie_core_set_blur_enabled(p: ?*zonvie_core, enabled: i32) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    box.core.blur_enabled = (enabled != 0);
}

/// Set inherit_cwd flag. Must be called before zonvie_core_start().
/// When enabled, child process inherits parent's CWD instead of $HOME.
pub export fn zonvie_core_set_inherit_cwd(p: ?*zonvie_core, enabled: i32) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    box.core.inherit_cwd = (enabled != 0);
}

pub export fn zonvie_core_set_background_opacity(p: ?*zonvie_core, opacity: f32) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    box.core.background_opacity = std.math.clamp(opacity, 0.0, 1.0);
}

/// Where a pointer landed. `row`/`col` are the named grid's own cells.
pub const zonvie_pointer_hit = pointer_target.Hit;

/// Which grid a pointer at (`row`, `col`) of `surface_id` names, out of the
/// grids the caller already has.
///
/// Pure: no core pointer, no lock, no allocation. The frontends call it from
/// the input path with the snapshot they already hold, which is why it takes
/// the array rather than reaching for one — the non-blocking cached query is
/// what keeps that path off `grid_mu`.
///
/// Returns 1 and fills `out` on a hit, 0 when nothing matches. On 0 the caller
/// keeps its own surface's grid and the unshifted position, which is what both
/// frontends did with their own loops.
pub export fn zonvie_core_resolve_pointer_grid(
    grids: ?[*]const GridInfo,
    count: usize,
    surface_id: i64,
    row: i32,
    col: i32,
    require_scrollable: c_int,
    out: ?*pointer_target.Hit,
) callconv(.c) c_int {
    if (grids == null or out == null) return 0;
    const hit = pointer_target.resolve(
        GridInfo,
        grids.?[0..count],
        surface_id,
        row,
        col,
        require_scrollable != 0,
    ) orelse return 0;
    out.?.* = hit;
    return 1;
}

/// zonvie_core_resolve_pointer_px: the grid under a surface pixel. With a
/// split map, the cell that owns the pixel (split_islands.hitCellAtPx: a
/// card's pixels are its window's) and each float by its drawn rect
/// (pointer_target.resolvePx); without one, the lattice cell and
/// zonvie_core_resolve_pointer_grid's rule unchanged. Pure.
pub export fn zonvie_core_resolve_pointer_px(
    grids: ?[*]const GridInfo,
    count: usize,
    surface_id: i64,
    map: ?*const SplitMap,
    x_px: i32,
    y_px: i32,
    cell_w_px: u32,
    cell_h_px: u32,
    require_scrollable: c_int,
    out: ?*pointer_target.Hit,
) callconv(.c) c_int {
    if (grids == null or out == null or cell_w_px == 0 or cell_h_px == 0) return 0;
    const gs = grids.?[0..count];
    const split = if (map) |m| (if (m.x.cell_px > 0 and m.y.cell_px > 0) m else null) else null;
    const hit = if (split) |m| blk: {
        const cell = split_islands.hitCellAtPx(m, x_px, y_px);
        break :blk pointer_target.resolvePx(
            GridInfo,
            gs,
            surface_id,
            std.math.lossyCast(i32, cell.row),
            std.math.lossyCast(i32, cell.col),
            .{ .x_px = x_px, .y_px = y_px, .cell_w_px = cell_w_px, .cell_h_px = cell_h_px },
            require_scrollable != 0,
        );
    } else pointer_target.resolve(
        GridInfo,
        gs,
        surface_id,
        @divFloor(y_px, std.math.lossyCast(i32, cell_h_px)),
        @divFloor(x_px, std.math.lossyCast(i32, cell_w_px)),
        require_scrollable != 0,
    );
    out.?.* = hit orelse return 0;
    return 1;
}

pub const GridGeometry = pointer_target.GridGeometry;

pub export fn zonvie_core_pointer_cell_in_grid(
    local_x_px: f32,
    local_y_px: f32,
    scroll_offset_px: f32,
    cell_w_px: u32,
    cell_h_px: u32,
    extent_w_px: u32,
    extent_h_px: u32,
    rows: i32,
    cols: i32,
    margin_top: i32,
    margin_bottom: i32,
    out_row: ?*i32,
    out_col: ?*i32,
) callconv(.c) void {
    const hit = pointer_target.cellInGridEased(local_x_px, local_y_px, scroll_offset_px, .{
        .cell_w_px = cell_w_px,
        .cell_h_px = cell_h_px,
        .extent_w_px = extent_w_px,
        .extent_h_px = extent_h_px,
        .rows = rows,
        .cols = cols,
        .margin_top = margin_top,
        .margin_bottom = margin_bottom,
    });
    if (out_row) |r| r.* = hit.row;
    if (out_col) |c| c.* = hit.col;
}

pub const zonvie_scrollbar_metrics = scrollbar_metrics.Metrics;

/// Whether a viewport needs a scrollbar, and where its knob sits on the track.
///
/// Pure: no core pointer, no lock, no allocation. Takes the three numbers a
/// frontend already has from `zonvie_core_get_viewport*`, because both had
/// written this arithmetic out and their answers differed at three corners --
/// a zero-row viewport, a window showing its whole buffer, and a window
/// scrolled past the last line.
///
/// Track rectangles and a minimum knob height are chrome and stay with the
/// caller: this says how far down and how tall, in fractions.
pub export fn zonvie_core_scrollbar_metrics(
    topline: i64,
    botline: i64,
    line_count: i64,
    out: ?*scrollbar_metrics.Metrics,
) callconv(.c) void {
    if (out) |o| o.* = scrollbar_metrics.compute(topline, botline, line_count);
}

pub const zonvie_scrollbar_drag_target = scrollbar_metrics.DragTarget;

/// The top edge of an external popupmenu window: below the anchor cell when
/// it fits above the reference window's bottom, else above when it fits
/// under the screen top, else below. Y grows downward.
pub export fn zonvie_core_popupmenu_top(
    anchor_top: i32,
    anchor_height: i32,
    popup_height: i32,
    ref_bottom: i32,
    screen_top: i32,
) callconv(.c) i32 {
    return popup_placement.top(anchor_top, anchor_height, popup_height, ref_bottom, screen_top);
}

/// One OpenType feature in the layout of zonvie_font_feature (zonvie_hbft.h).
pub const FontFeatureC = extern struct { tag: [4]u8, value: i32 };

/// Parse a comma-separated OpenType feature list ("+liga,-calt,ss01=2,zero")
/// into `out`, at most `cap` entries; returns how many. Tokens that are not a
/// feature are skipped. The frontends each carried a parser of their own, and
/// they disagreed on whitespace, `h14`-shaped tags and negative values. Pure.
pub export fn zonvie_core_parse_font_features(
    list: ?[*]const u8,
    len: usize,
    out: ?[*]FontFeatureC,
    cap: usize,
) callconv(.c) usize {
    const text = (list orelse return 0)[0..len];
    const dst = out orelse return 0;
    var parsed: [32]redraw_handler.FontFeature = undefined;
    const n = redraw_handler.parseFontFeatureList(text, parsed[0..@min(cap, parsed.len)]);
    for (parsed[0..n], 0..) |f, i| dst[i] = .{ .tag = f.tag, .value = f.value };
    return n;
}

/// One `<name>\t<size>[\t<features>]` candidate line, read as
/// config.parseFontCandidateLine reads it: the name is `line[0..name_len]`,
/// the feature list `line[features_offset..][0..features_len]`. False for a
/// line with no name or no size field. Pure.
pub export fn zonvie_core_parse_font_candidate(
    line: ?[*]const u8,
    len: usize,
    default_pt: f32,
    size_explicit: bool,
    out_name_len: ?*usize,
    out_point_size: ?*f32,
    out_features_offset: ?*usize,
    out_features_len: ?*usize,
) callconv(.c) bool {
    const text = (line orelse return false)[0..len];
    const cand = config.parseFontCandidateLine(text, default_pt, size_explicit) orelse return false;
    if (out_name_len) |p| p.* = cand.name.len;
    if (out_point_size) |p| p.* = cand.point_size;
    if (out_features_offset) |p| p.* = if (cand.features.len == 0) len else @intFromPtr(cand.features.ptr) - @intFromPtr(text.ptr);
    if (out_features_len) |p| p.* = cand.features.len;
    return true;
}

/// A saved window origin clamped into an area: each axis to [min, max - size].
/// Direction-free, so the same call serves Y-up and Y-down. Pure.
pub export fn zonvie_core_clamp_window_origin(
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    area_min_x: i32,
    area_min_y: i32,
    area_max_x: i32,
    area_max_y: i32,
    out_x: ?*i32,
    out_y: ?*i32,
) callconv(.c) void {
    const o = popup_placement.clampOrigin(x, y, w, h, area_min_x, area_min_y, area_max_x, area_max_y);
    if (out_x) |p| p.* = o[0];
    if (out_y) |p| p.* = o[1];
}

/// The left edge of an external popupmenu window: `anchor_left - text_inset`,
/// shifted left to end at `screen_right` if it would run past it, never left
/// of `screen_left`. Pure.
pub export fn zonvie_core_popupmenu_left(
    anchor_left: i32,
    popup_width: i32,
    text_inset: i32,
    screen_left: i32,
    screen_right: i32,
) callconv(.c) i32 {
    return popup_placement.left(anchor_left, popup_width, text_inset, screen_left, screen_right);
}

/// How one msg_show changes the frontend's message stack of `stack_len`
/// entries: returns 0 push, 1 replace the last entry, 2 append to the last
/// entry, and writes the count of oldest entries to drop afterwards. Pure.
/// See msg_stack.zig.
pub export fn zonvie_core_msg_stack_plan(
    stack_len: usize,
    replace_last: c_int,
    append: c_int,
    out_evict_oldest: ?*usize,
) callconv(.c) c_int {
    const p = msg_stack.plan(stack_len, replace_last != 0, append != 0);
    if (out_evict_oldest) |out| out.* = p.evict_oldest;
    return @intFromEnum(p.action);
}

/// The top edge of the cmdline completion popup: `gap` above the cmdline
/// window while it clears `screen_top`, else `gap` below. Y grows downward.
pub export fn zonvie_core_cmdline_popupmenu_top(
    cmdline_top: i32,
    cmdline_bottom: i32,
    popup_height: i32,
    gap: i32,
    screen_top: i32,
) callconv(.c) i32 {
    return popup_placement.cmdlineTop(cmdline_top, cmdline_bottom, popup_height, gap, screen_top);
}

pub export fn zonvie_core_cmdline_origin(
    old_left: i32,
    old_top: i32,
    old_right: i32,
    old_bottom: i32,
    new_w: i32,
    new_h: i32,
    area_left: i32,
    area_top: i32,
    area_right: i32,
    area_bottom: i32,
    out_x: ?*i32,
    out_y: ?*i32,
) callconv(.c) void {
    const o = frontend_rules.cmdlineOrigin(
        .{ .left = old_left, .top = old_top, .right = old_right, .bottom = old_bottom },
        new_w,
        new_h,
        .{ .left = area_left, .top = area_top, .right = area_right, .bottom = area_bottom },
    );
    if (out_x) |p| p.* = o.x;
    if (out_y) |p| p.* = o.y;
}

pub export fn zonvie_core_cmdline_cols(
    work_w_px: u32,
    main_w_px: u32,
    chrome_px: u32,
    margin_px: u32,
    cell_w_px: u32,
    out_screen_cols: ?*u32,
    out_default_cols: ?*u32,
) callconv(.c) void {
    const r = frontend_rules.cmdlineCols(work_w_px, main_w_px, chrome_px, margin_px, cell_w_px);
    if (out_screen_cols) |p| p.* = r.screen_cols;
    if (out_default_cols) |p| p.* = r.default_cols;
}

pub export fn zonvie_core_msg_float_origin(
    target_left: i32,
    target_top: i32,
    target_right: i32,
    target_bottom: i32,
    window_w: i32,
    has_history: bool,
    history_bottom: i32,
    margin: i32,
    gap: i32,
    out_x: ?*i32,
    out_y: ?*i32,
) callconv(.c) void {
    const o = frontend_rules.msgFloatTopRight(
        .{ .left = target_left, .top = target_top, .right = target_right, .bottom = target_bottom },
        window_w,
        if (has_history) history_bottom else null,
        margin,
        gap,
    );
    if (out_x) |p| p.* = o.x;
    if (out_y) |p| p.* = o.y;
}

pub export fn zonvie_core_key_is_special(keycode: u32) callconv(.c) bool {
    return core.Core.specialKeyName(keycode) != null;
}

pub export fn zonvie_core_mouse_modifiers(mods: u32, out: *[5]u8) callconv(.c) usize {
    return frontend_rules.mouseModifierString(out, mods).len;
}

pub export fn zonvie_core_parse_ssh_target(value: ?[*]const u8, len: usize, out_host_len: ?*usize, out_port: ?*i32) callconv(.c) void {
    const v = value orelse return;
    const t = frontend_rules.sshTarget(v[0..len]);
    if (out_host_len) |p| p.* = t.host.len;
    if (out_port) |p| p.* = if (t.port) |port| port else -1;
}

pub export fn zonvie_core_cli_next_is_value(next: ?[*]const u8, len: usize) callconv(.c) bool {
    return frontend_rules.cliNextIsValue(if (next) |n| n[0..len] else null);
}

pub export fn zonvie_core_press_claim_press(claim: ?*frontend_rules.PressClaim, button: u8) callconv(.c) bool {
    return (claim orelse return false).press(button);
}

/// Bit 0: send this release; bit 1: it ends the claim.
pub export fn zonvie_core_press_claim_release(claim: ?*frontend_rules.PressClaim, button: u8) callconv(.c) u8 {
    const r = (claim orelse return 0).release(button);
    return @as(u8, @intFromBool(r.send)) | (@as(u8, @intFromBool(r.ends)) << 1);
}

// The msg_show close badge and chrome state (frontend_rules). At this
// boundary a broken precondition is refused -- false or 0, state untouched --
// rather than asserted: the caller is another language's release build.

pub export fn zonvie_msg_close_badge_reserve_px(scale: f32) callconv(.c) f32 {
    if (!(scale > 0)) return 0;
    return frontend_rules.msgCloseBadgeReservePx(scale);
}

pub export fn zonvie_msg_close_badge_rect(
    container_w: f32,
    container_h: f32,
    scale: f32,
    out: ?*frontend_rules.RectF,
) callconv(.c) bool {
    if (!(scale > 0)) return false;
    const dst = out orelse return false;
    dst.* = frontend_rules.msgCloseBadgeRect(container_w, container_h, scale) orelse return false;
    return true;
}

pub export fn zonvie_msg_close_badge_paint(look: u8, scale: f32, out: ?*frontend_rules.MsgCloseBadgePaint) callconv(.c) bool {
    if (!(scale > 0)) return false;
    const l = std.enums.fromInt(frontend_rules.MsgCloseBadgeLook, look) orelse return false;
    (out orelse return false).* = frontend_rules.msgCloseBadgePaint(l, scale);
    return true;
}

pub export fn zonvie_msg_show_chrome_pointer(chrome: ?*frontend_rules.MsgShowChrome, on_surface: bool, on_badge: bool) callconv(.c) bool {
    const c = chrome orelse return false;
    if (on_badge and !on_surface) return false;
    return c.pointer(on_surface, on_badge);
}

pub export fn zonvie_msg_show_chrome_drag_ended(chrome: ?*frontend_rules.MsgShowChrome, moved: bool) callconv(.c) void {
    (chrome orelse return).dragEnded(moved);
}

pub export fn zonvie_msg_show_chrome_reset(chrome: ?*frontend_rules.MsgShowChrome) callconv(.c) void {
    (chrome orelse return).reset();
}

pub export fn zonvie_msg_show_chrome_look(chrome: ?*const frontend_rules.MsgShowChrome) callconv(.c) u8 {
    const c = chrome orelse return @intFromEnum(frontend_rules.MsgCloseBadgeLook.hidden);
    if (!c.invariant()) return @intFromEnum(frontend_rules.MsgCloseBadgeLook.hidden);
    return @intFromEnum(c.look());
}

pub export fn zonvie_msg_show_chrome_follows_anchor(chrome: ?*const frontend_rules.MsgShowChrome) callconv(.c) bool {
    return (chrome orelse return true).followsAnchor();
}

pub export fn zonvie_core_clamp_mini_content(
    content: ?[*]const u8,
    len: usize,
    out: ?[*]u8,
    cap: usize,
) callconv(.c) usize {
    const dst = out orelse return 0;
    return frontend_rules.clampMiniContent(dst[0..cap], if (content) |cp| cp[0..len] else "");
}

pub export fn zonvie_core_row_update(flags: u32) callconv(.c) u8 {
    return @intFromEnum(frontend_rules.rowUpdate(flags));
}

pub export fn zonvie_core_root_row_disposition(
    flags: u32,
    row_start: u32,
    row_count: u32,
    vert_count: usize,
    total_rows: u32,
    total_cols: u32,
) callconv(.c) u8 {
    return @intFromEnum(frontend_rules.rootRowDisposition(frontend_rules.rowUpdate(flags), row_start, row_count, vert_count, total_rows, total_cols));
}

pub const SurfaceFrameTermsC = frontend_rules.SurfaceFrameTerms;
pub const SurfaceFrameDecisionC = frontend_rules.SurfaceFrameDecision;

pub export fn zonvie_core_surface_frame_decision(
    terms: ?*const frontend_rules.SurfaceFrameTerms,
    out: ?*frontend_rules.SurfaceFrameDecision,
) callconv(.c) void {
    const t = terms orelse return;
    (out orelse return).* = frontend_rules.surfaceFrameDecision(t.*);
}

pub export fn zonvie_core_panel_bg(r: f32, g: f32, b: f32, out: ?*[3]f32) callconv(.c) void {
    (out orelse return).* = frontend_rules.panelBg(r, g, b);
}

pub export fn zonvie_core_msg_kind_tone(kind: ?[*]const u8, len: usize) callconv(.c) u8 {
    const k = kind orelse return @intFromEnum(config.MsgTone.normal);
    return @intFromEnum(config.toneForKind(k[0..len]));
}

pub export fn zonvie_core_msg_kind_is_interactive(kind: ?[*]const u8, len: usize) callconv(.c) bool {
    const k = kind orelse return false;
    return config.isInteractivePrompt(k[0..len]);
}

test "the interactive-prompt predicate excludes return_prompt, which shares the prompt tone" {
    const kinds = [_][]const u8{ "confirm", "confirm_sub", "number_prompt", "return_prompt", "emsg" };
    const want = [_]bool{ true, true, true, false, false };
    for (kinds, want) |k, w| {
        try std.testing.expectEqual(w, zonvie_core_msg_kind_is_interactive(k.ptr, k.len));
    }
    try std.testing.expectEqual(@as(u8, 3), zonvie_core_msg_kind_tone("return_prompt".ptr, "return_prompt".len));
    try std.testing.expect(!zonvie_core_msg_kind_is_interactive(null, 0));
}

pub export fn zonvie_core_nvim_arg_is_file(
    prev: ?[*]const u8,
    prev_len: usize,
    arg: ?[*]const u8,
    arg_len: usize,
    after_dash_dash: bool,
) callconv(.c) bool {
    const a = arg orelse return false;
    return frontend_rules.nvimArgIsFile(if (prev) |p| p[0..prev_len] else null, a[0..arg_len], after_dash_dash);
}

pub export fn zonvie_core_nvim_option_value_is_path(
    prev: ?[*]const u8,
    prev_len: usize,
    arg: ?[*]const u8,
    arg_len: usize,
    after_dash_dash: bool,
) callconv(.c) bool {
    const a = arg orelse return false;
    return frontend_rules.nvimOptionValueIsPath(if (prev) |p| p[0..prev_len] else null, a[0..arg_len], after_dash_dash);
}

pub export fn zonvie_core_display_width(text: ?[*]const u8, len: usize) callconv(.c) u32 {
    const t = text orelse return 0;
    return flush_mod.countDisplayWidth(t[0..len]);
}

pub export fn zonvie_core_spawn_arg_quote(arg: ?[*]const u8, len: usize) callconv(.c) i32 {
    const a = arg orelse return -1;
    const q = frontend_rules.spawnArgQuote(a[0..len]) orelse return -1;
    return q;
}

pub export fn zonvie_core_snap_terminal_px(desired_px: u32, cell_px: u32) callconv(.c) u32 {
    return frontend_rules.snapTerminalPx(desired_px, cell_px);
}

pub export fn zonvie_core_config_help() callconv(.c) [*:0]const u8 {
    return config.config_help.ptr;
}

pub export fn zonvie_core_default_config_toml() callconv(.c) [*:0]const u8 {
    return config.default_config_toml.ptr;
}

pub export fn zonvie_core_devcontainer_exec_cmd(
    out: ?[*]u8,
    cap: usize,
    workspace: ?[*]const u8,
    workspace_len: usize,
    config_path: ?[*]const u8,
    config_len: usize,
) callconv(.c) usize {
    const buf = (out orelse return 0)[0..cap];
    if (cap == 0) return 0;
    const ws = if (workspace) |w| w[0..workspace_len] else "";
    const cmd = frontend_rules.devcontainerExecCmd(buf[0 .. cap - 1], ws, if (config_path) |c| c[0..config_len] else null);
    buf[cmd.len] = 0;
    return cmd.len;
}

pub export fn zonvie_core_devcontainer_up_args(
    out: ?[*]u8,
    cap: usize,
    nvim_config_dir: ?[*]const u8,
    dir_len: usize,
    rebuild: bool,
) callconv(.c) usize {
    const buf = (out orelse return 0)[0..cap];
    const dir = if (nvim_config_dir) |d| d[0..dir_len] else "";
    return frontend_rules.devcontainerUpArgs(buf, dir, rebuild).len;
}

pub export fn zonvie_core_drop_inserts_path(mode: ?[*]const u8, len: usize, has_external_cmdline: bool, force: bool) callconv(.c) bool {
    return frontend_rules.dropInsertsPath(if (mode) |m| m[0..len] else "", has_external_cmdline, force);
}

pub export fn zonvie_core_escape_path_for_cmdline(
    path: ?[*]const u8,
    len: usize,
    backslash_is_separator: bool,
    out: ?[*]u8,
    cap: usize,
) callconv(.c) usize {
    const p = path orelse return 0;
    const buf = (out orelse return 0)[0..cap];
    const esc = frontend_rules.escapePathForCmdline(buf, p[0..len], backslash_is_separator) orelse return 0;
    return esc.len;
}

pub export fn zonvie_core_shader_needs_animation(source: ?[*]const u8, len: usize) callconv(.c) bool {
    const s = source orelse return false;
    return frontend_rules.shaderNeedsAnimation(s[0..len]);
}

pub export fn zonvie_core_shader_uses_edit_inputs(source: ?[*]const u8, len: usize) callconv(.c) bool {
    const s = source orelse return false;
    return frontend_rules.shaderUsesEditInputs(s[0..len]);
}

pub export fn zonvie_core_shader_uses_cell_text(source: ?[*]const u8, len: usize) callconv(.c) bool {
    const s = source orelse return false;
    return frontend_rules.shaderUsesCellText(s[0..len]);
}

pub export fn zonvie_core_shader_uses_prev_frame(source: ?[*]const u8, len: usize) callconv(.c) bool {
    const s = source orelse return false;
    return frontend_rules.shaderUsesPrevFrame(s[0..len]);
}

pub export fn zonvie_core_shader_uses_below_floats(source: ?[*]const u8, len: usize) callconv(.c) bool {
    const s = source orelse return false;
    return frontend_rules.shaderUsesBelowFloats(s[0..len]);
}

pub export fn zonvie_core_shader_owns_cursor(source: ?[*]const u8, len: usize) callconv(.c) bool {
    const s = source orelse return false;
    return frontend_rules.shaderOwnsCursor(s[0..len]);
}

pub export fn zonvie_core_tab_drop_index(pos: f64, count: u32, origin: f64, stride: f64, size: f64) callconv(.c) u32 {
    return frontend_rules.tabDropIndex(pos, count, origin, stride, size);
}

pub export fn zonvie_core_tab_move(p: ?*zonvie_core, from_idx: u32, drop_idx: u32, tab_count: u32) callconv(.c) bool {
    const box = asBox(p orelse return false);
    var buf: [64]u8 = undefined;
    const cmd = frontend_rules.tabMoveCommand(&buf, from_idx, drop_idx, tab_count) orelse return false;
    box.core.requestCommand(cmd) catch return false;
    return true;
}

pub export fn zonvie_core_externalize_tab(p: ?*zonvie_core, tab_idx: u32) callconv(.c) void {
    const box = asBox(p orelse return);
    var buf: [1024]u8 = undefined;
    const cmd = frontend_rules.externalizeTabCommand(&buf, tab_idx) orelse return;
    box.core.requestCommand(cmd) catch {};
}

pub const PlacementMemoryC = frontend_rules.PlacementMemory;

pub export fn zonvie_placement_set_pending(m: *PlacementMemoryC, x: f64, y: f64, now_ms: i64) callconv(.c) void {
    m.setPending(x, y, now_ms);
}

pub export fn zonvie_placement_save(m: *PlacementMemoryC, grid_id: i64, x: f64, y: f64, generation: u64, current_generation: u64) callconv(.c) void {
    m.save(grid_id, x, y, generation, current_generation);
}

pub export fn zonvie_placement_take(m: *PlacementMemoryC, grid_id: i64, generation: u64, now_ms: i64, out_x: ?*f64, out_y: ?*f64) callconv(.c) c_int {
    const p = m.take(grid_id, generation, now_ms) orelse return 0;
    if (out_x) |o| o.* = p.x;
    if (out_y) |o| o.* = p.y;
    return switch (p.kind) {
        .pending => 1,
        .saved => 2,
    };
}

pub const BlinkC = frontend_rules.Blink;

pub export fn zonvie_blink_start(b: *BlinkC, wait_ms: u32, on_ms: u32, off_ms: u32) callconv(.c) u32 {
    return b.start(wait_ms, on_ms, off_ms);
}

pub export fn zonvie_blink_tick(b: *BlinkC) callconv(.c) u32 {
    return b.tick();
}

pub export fn zonvie_blink_stop(b: *BlinkC) callconv(.c) void {
    b.stop();
}

pub export fn zonvie_scroll_spring_tick(s: *scroll_ease.Spring, now_ns: i64) callconv(.c) void {
    s.tick(now_ns);
}

pub export fn zonvie_scroll_spring_seed(
    s: *scroll_ease.Spring,
    now_ns: i64,
    rows_delta: i32,
    row_h_px: i32,
    mousescroll_ver: i32,
    large_jump: u8,
) callconv(.c) bool {
    return s.seed(now_ns, rows_delta, row_h_px, mousescroll_ver, largeJump(large_jump));
}

pub export fn zonvie_hscroll_ease_tick(e: *hscroll_ease.HEase, now_ns: i64) callconv(.c) void {
    e.tick(now_ns);
}

pub export fn zonvie_hscroll_ease_seed(
    e: *hscroll_ease.HEase,
    now_ns: i64,
    shift: *const hscroll_ease.Shift,
    cell_w_px: i32,
    mousescroll_hor: i32,
    large_jump: u8,
) callconv(.c) i32 {
    return e.seed(now_ns, shift.*, cell_w_px, mousescroll_hor, largeJump(large_jump));
}

pub export fn zonvie_hscroll_ease_passes(e: *const hscroll_ease.HEase, out: *hscroll_ease.Passes) callconv(.c) void {
    out.* = e.passes();
}

pub export fn zonvie_scroll_ease_admits(view_moved: bool, rows_delta: i32, mousescroll_ver: i32, large_jump: u8) callconv(.c) bool {
    return scroll_ease.shiftSeedsEase(view_moved, rows_delta, mousescroll_ver, largeJump(large_jump));
}

/// An unknown value is the default, snap.
fn largeJump(v: u8) scroll_ease.LargeJumpBehavior {
    return if (v == @intFromEnum(scroll_ease.LargeJumpBehavior.partial)) .partial else .snap;
}

/// Plan a window-layout operation (win_move / win_exchange / win_rotate /
/// win_resize_equal) over the frames the frontend collected, in place. Pure --
/// no core pointer, no lock -- so a frontend may call it from the callback that
/// delivered the event, grid_mu held or not. See win_layout.zig.
pub export fn zonvie_core_win_layout_plan(
    op: i32,
    arg: i32,
    count: i32,
    source_id: i64,
    row_band: f64,
    frames: ?[*]win_layout.Frame,
    frame_count: usize,
) callconv(.c) bool {
    const ptr = frames orelse return false;
    return win_layout.plan(@enumFromInt(op), arg, count, source_id, row_band, ptr[0..frame_count]);
}

/// The index of the window `win_move_cursor` lands on, or -1. Pure.
pub export fn zonvie_core_win_layout_find(
    source_id: i64,
    direction: i32,
    count: i32,
    frames: ?[*]const win_layout.Frame,
    frame_count: usize,
) callconv(.c) i64 {
    const ptr = frames orelse return -1;
    const index = win_layout.findInDirection(ptr[0..frame_count], source_id, @enumFromInt(direction), count) orelse return -1;
    return @intCast(index);
}

/// Where a knob dragged to `ratio` of its travel asks the window to scroll.
/// The track and knob geometry that produce `ratio` are chrome and stay with
/// the caller.
pub export fn zonvie_core_scrollbar_drag_target(
    ratio: f64,
    topline: i64,
    botline: i64,
    line_count: i64,
    out: ?*scrollbar_metrics.DragTarget,
) callconv(.c) void {
    if (out) |o| o.* = scrollbar_metrics.dragTarget(ratio, topline, botline, line_count);
}

/// The grid a surface's scrollbar should show. `surface_id` is 1 for the main
/// window and the grid id of an external window for its own. Returns 1 and
/// fills `out_grid` on success, 0 when grid_mu was held — on 0 the caller
/// leaves its knob where it is.
pub export fn zonvie_core_try_scrollbar_grid(
    p: ?*zonvie_core,
    surface_id: i64,
    out_grid: ?*i64,
) callconv(.c) c_int {
    if (p == null or out_grid == null) return 0;
    const g = asBox(p.?).core.tryScrollbarGridForSurface(surface_id) orelse return 0;
    out_grid.?.* = g;
    return 1;
}

pub export fn zonvie_core_get_visible_grids(
    p: ?*zonvie_core,
    out_grids: ?[*]GridInfo,
    max_count: usize,
) callconv(.c) usize {
    if (p == null or out_grids == null or max_count == 0) return 0;
    const box = asBox(p.?);
    return box.core.getVisibleGrids(out_grids.?[0..max_count]);
}

/// Non-blocking visible-grid snapshot with truncation detection.
/// On success, returns the initialized prefix length and publishes the total
/// visible-grid count from the same grid lock acquisition. A zero-capacity
/// output is a valid count-only query. Busy or invalid calls return -1 without
/// changing either output.
pub export fn zonvie_core_try_get_visible_grids_complete(
    p: ?*zonvie_core,
    out_grids: ?[*]GridInfo,
    max_count: usize,
    out_total_count: ?*usize,
) callconv(.c) i32 {
    if (p == null or out_total_count == null or max_count > std.math.maxInt(i32)) return -1;
    if (max_count != 0 and out_grids == null) return -1;

    var empty: [0]GridInfo = .{};
    const out: []GridInfo = if (max_count == 0)
        empty[0..]
    else
        out_grids.?[0..max_count];
    const box = asBox(p.?);
    const snapshot = box.core.tryGetVisibleGridsComplete(out) orelse return -1;
    out_total_count.?.* = snapshot.total;
    return @intCast(snapshot.written);
}

/// zonvie_core_popupmenu_anchor_px: where the main surface draws the showing
/// completion popup's anchor under split islands. Lock-free.
pub export fn zonvie_core_popupmenu_anchor_px(p: ?*zonvie_core, out_x_px: ?*i32, out_y_px: ?*i32) callconv(.c) c_int {
    const px = asBox(p orelse return 0).core.popupmenuAnchorPx() orelse return 0;
    if (out_x_px) |x| x.* = px[0];
    if (out_y_px) |y| y.* = px[1];
    return 1;
}

/// The message anchor the last flush published. Never takes grid_mu.
pub export fn zonvie_core_msg_anchor(p: ?*zonvie_core, out: ?*MsgAnchor) callconv(.c) bool {
    const o = out orelse return false;
    const a = asBox(p orelse return false).core.msgAnchor() orelse return false;
    o.* = a;
    return true;
}

/// Get viewport info for a specific grid (for scrollbar rendering).
/// Returns 1 if found, 0 if not found.
pub export fn zonvie_core_get_viewport(
    p: ?*zonvie_core,
    grid_id: i64,
    out_viewport: ?*ViewportInfo,
) callconv(.c) i32 {
    if (p == null or out_viewport == null) return 0;
    const box = asBox(p.?);
    return box.core.getViewportInfo(grid_id, out_viewport.?);
}

/// Non-blocking version of zonvie_core_get_viewport.
/// Returns 1 if found, 0 if not found, or -1 if the lock could not be acquired.
/// Use this from the UI thread to avoid blocking when the core is in handleRedraw.
pub export fn zonvie_core_try_get_viewport(
    p: ?*zonvie_core,
    grid_id: i64,
    out_viewport: ?*ViewportInfo,
) callconv(.c) i32 {
    if (p == null or out_viewport == null) return -1;
    const box = asBox(p.?);
    return box.core.tryGetViewportInfo(grid_id, out_viewport.?) orelse -1;
}

/// zonvie_core_try_scrollbar_grid and zonvie_core_get_viewport for a callback
/// the core runs inside a flush, where grid_mu is held: they read without
/// locking, so they always answer, and with the state that flush commits.
pub export fn zonvie_core_scrollbar_grid_locked(p: ?*zonvie_core, surface_id: i64) callconv(.c) i64 {
    if (p == null) return surface_id;
    const box = asBox(p.?);
    std.debug.assert(box.core.onRedrawThread());
    return box.core.scrollbarGridForSurfaceLocked(surface_id);
}

pub export fn zonvie_core_get_viewport_locked(
    p: ?*zonvie_core,
    grid_id: i64,
    out_viewport: ?*ViewportInfo,
) callconv(.c) i32 {
    if (p == null or out_viewport == null) return 0;
    const box = asBox(p.?);
    std.debug.assert(box.core.onRedrawThread());
    return box.core.getViewportInfoLocked(grid_id, out_viewport.?);
}

/// Whether the view of `grid_id` moved in the batch being flushed (a
/// win_viewport with a nonzero scroll_delta). Reads grid state without
/// locking: call only from a callback the core runs inside a flush.
pub export fn zonvie_core_grid_view_moved_locked(p: ?*zonvie_core, grid_id: i64) callconv(.c) bool {
    if (p == null) return false;
    const box = asBox(p.?);
    std.debug.assert(box.core.onRedrawThread());
    return box.core.grid.viewMoved(grid_id);
}

/// What the flush being committed shifted `grid_id`'s text area sideways by
/// (hscroll_ease.zig). False, `out` untouched, when its 'leftcol' did not
/// move. Reads grid state without locking: call only from a callback the
/// core runs inside a flush.
pub export fn zonvie_core_grid_horizontal_shift_locked(p: ?*zonvie_core, grid_id: i64, out: ?*hscroll_ease.Shift) callconv(.c) bool {
    if (p == null or out == null) return false;
    const box = asBox(p.?);
    std.debug.assert(box.core.onRedrawThread());
    out.?.* = box.core.grid.horizontalShift(grid_id) orelse return false;
    return true;
}

/// Borrow 'smoothscroll' for a grid's window while a trackpad gesture runs, and
/// hand it back afterwards. No-op off macOS. Returns 0 when the request could
/// not be issued (grid lock busy, or no window known yet) — the caller must try
/// again, which matters most for the restore.
pub export fn zonvie_core_set_gesture_smooth_scroll(
    p: ?*zonvie_core,
    grid_id: i64,
    enable: bool,
) callconv(.c) i32 {
    if (p == null) return 0;
    const box = asBox(p.?);
    return if (box.core.setGestureSmoothScroll(grid_id, enable)) 1 else 0;
}

/// Get current cursor position.
/// Returns the grid_id of the cursor.
pub export fn zonvie_core_get_cursor_position(
    p: ?*zonvie_core,
    out_row: ?*i32,
    out_col: ?*i32,
) callconv(.c) i64 {
    if (p == null) return -1;
    const box = asBox(p.?);
    const cursor = box.core.getCursorPosition();
    if (out_row) |r| r.* = cursor.row;
    if (out_col) |c| c.* = cursor.col;
    return cursor.grid_id;
}

/// Non-blocking version of zonvie_core_get_cursor_position.
/// Returns the grid_id of the cursor on success, or -2 if the lock could
/// not be acquired, or if core is null (a cursor grid_id may be the negative
/// cmdline grid but is never -2, so -2 is unambiguous). Note this differs from the blocking
/// zonvie_core_get_cursor_position above, which reserves -1 for null core.
pub export fn zonvie_core_try_get_cursor_position(
    p: ?*zonvie_core,
    out_row: ?*i32,
    out_col: ?*i32,
) callconv(.c) i64 {
    if (p == null) return -2;
    const box = asBox(p.?);
    const cursor = box.core.tryGetCursorPosition() orelse return -2;
    if (out_row) |r| r.* = cursor.row;
    if (out_col) |c| c.* = cursor.col;
    return cursor.grid_id;
}

/// Get Neovim window handle (winid) for a grid.
/// Pass grid_id=-1 to get the winid for the cursor's current grid.
/// Returns 0 if the mapping is not available.
pub export fn zonvie_core_get_win_id(p: ?*zonvie_core, grid_id: i64) callconv(.c) i64 {
    if (p == null) return 0;
    const box = asBox(p.?);
    box.core.grid_mu.lockUncancelable(clock.io());
    defer box.core.grid_mu.unlock(clock.io());
    return box.core.grid.getWinId(grid_id) orelse 0;
}

/// Get current mode name (e.g., "normal", "insert", "terminal").
/// Returns a thread-local null-terminated snapshot. Do not free.
/// Returns an empty string if core is null.
pub export fn zonvie_core_get_current_mode(p: ?*zonvie_core) callconv(.c) [*:0]const u8 {
    if (p == null) return "";
    const box = asBox(p.?);
    box.core.grid_mu.lockUncancelable(clock.io());
    defer box.core.grid_mu.unlock(clock.io());
    @memcpy(current_mode_snapshot[0..], box.core.grid.current_mode_name[0..]);
    current_mode_snapshot[current_mode_snapshot.len - 1] = 0;
    return @ptrCast(&current_mode_snapshot);
}

/// Check if cursor is visible (false during busy_start, true after busy_stop).
pub export fn zonvie_core_is_cursor_visible(p: ?*zonvie_core) callconv(.c) bool {
    if (p == null) return true;
    const box = asBox(p.?);
    box.core.grid_mu.lockUncancelable(clock.io());
    defer box.core.grid_mu.unlock(clock.io());
    return box.core.grid.cursor_visible;
}

/// Non-blocking combined read of current mode name + cursor visibility.
/// Copies the null-terminated mode name into out_mode_buf (truncated to fit
/// buf_len, including the terminator) and writes cursor visibility to
/// out_cursor_visible. Unlike zonvie_core_get_current_mode, the string is
/// copied while the lock is held rather than returning a pointer into core
/// memory that could be concurrently rewritten after unlock.
/// Returns 1 on success, -1 if the lock could not be acquired (caller
/// should keep using its last-known cached mode/visibility in that case).
/// -1 is also returned for invalid arguments (null core, null out_mode_buf,
/// buf_len == 0, or null out_cursor_visible) -- these share the busy
/// sentinel rather than a distinct value since no caller is expected to
/// pass invalid arguments in practice.
pub export fn zonvie_core_try_get_mode_state(
    p: ?*zonvie_core,
    out_mode_buf: ?[*]u8,
    buf_len: usize,
    out_cursor_visible: ?*bool,
) callconv(.c) i32 {
    if (p == null or out_mode_buf == null or buf_len == 0 or out_cursor_visible == null) return -1;
    const box = asBox(p.?);
    if (box.core.tryGetModeState(out_mode_buf.?, buf_len, out_cursor_visible.?)) return 1;
    return -1;
}

/// Get option_as_meta value (0=both, 1=none, 2=only_left, 3=only_right).
/// Set via RPC notification "zonvie_option_as_meta". Lock-free atomic read.
pub export fn zonvie_core_get_option_as_meta(p: ?*zonvie_core) callconv(.c) u8 {
    if (p == null) return 0;
    const box = asBox(p.?);
    return box.core.option_as_meta.load(.acquire);
}

/// Rows one wheel event scrolls: the 'ver' component of 'mousescroll'.
/// Reported by the auto-injected reporter (every platform) and refreshed when the
/// option changes. Returns 0 for 'ver:0', which disables mouse scrolling in
/// Neovim rather than making it page-relative. Lock-free atomic read.
pub export fn zonvie_core_get_mousescroll_ver(p: ?*zonvie_core) callconv(.c) u32 {
    if (p == null) return 0;
    const box = asBox(p.?);
    return box.core.mousescroll_ver.load(.acquire);
}

/// Columns one horizontal wheel event scrolls: the 'hor' component of
/// 'mousescroll', from the same reporter. Lock-free atomic read.
pub export fn zonvie_core_get_mousescroll_hor(p: ?*zonvie_core) callconv(.c) u32 {
    if (p == null) return 0;
    const box = asBox(p.?);
    return box.core.mousescroll_hor.load(.acquire);
}

/// Set option_as_meta initial value from config (0=both, 1=none, 2=only_left, 3=only_right).
pub export fn zonvie_core_set_option_as_meta(p: ?*zonvie_core, value: u8) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    box.core.option_as_meta.store(value, .release);
}

/// Write the three blink intervals into whichever out-pointers the caller
/// supplied.
///
/// The caller owns grid_mu; this only reads under it.
fn writeCursorBlinkLocked(
    box: *CoreBox,
    out_wait_ms: ?*u32,
    out_on_ms: ?*u32,
    out_off_ms: ?*u32,
) void {
    if (out_wait_ms) |ptr| ptr.* = box.core.grid.cursor_blink_wait_ms;
    if (out_on_ms) |ptr| ptr.* = box.core.grid.cursor_blink_on_ms;
    if (out_off_ms) |ptr| ptr.* = box.core.grid.cursor_blink_off_ms;
}

/// Get current cursor blink parameters (in milliseconds) without blocking.
/// On success, fills all three out params and returns true. On busy, leaves every out param
/// UNTOUCHED (does not write a "safe default") -- the intended usage is
/// for the caller to pre-seed the out params with its own last-known
/// values, so an untouched param is automatically "serve cached value".
/// Returns false if the lock could not be acquired or core is null.
pub export fn zonvie_core_try_get_cursor_blink(
    p: ?*zonvie_core,
    out_wait_ms: ?*u32,
    out_on_ms: ?*u32,
    out_off_ms: ?*u32,
) callconv(.c) bool {
    if (p == null) return false;
    const box = asBox(p.?);
    const acquired = box.core.grid_mu.tryLock();
    box.core.perf_lock_cursor_blink.record(acquired);
    if (!acquired) return false;
    defer box.core.grid_mu.unlock(clock.io());
    writeCursorBlinkLocked(box, out_wait_ms, out_on_ms, out_off_ms);
    return true;
}

/// Send mouse scroll event to Neovim.
///
/// Acquires grid_mu: sendMouseScroll's message-grid branch
/// (handleMsgGridScroll) mutates Grid/vertex/atlas-scratch state directly
/// and can invoke frontend callbacks (row_cb via the FlushCtx.onFlush bracket)
/// — the SAME state handleRedraw mutates under grid_mu on the RPC thread.
/// This is called directly from a mouse-wheel event on the UI thread, so
/// without this lock the two threads race HashMap/ArrayList/atlas-scratch
/// mutations. redraw_thread_id follows the same lock-then-set ordering as
/// zonvie_core_retry_flush (see its doc comment) so a re-entrant callback
/// from within that bracket recognizes this thread as
/// the current owner instead of self-deadlocking on grid_mu.
pub export fn zonvie_core_send_mouse_scroll(
    p: ?*zonvie_core,
    grid_id: i64,
    row: i32,
    col: i32,
    direction: ?[*:0]const u8,
    modifier: ?[*:0]const u8,
) callconv(.c) void {
    if (p == null or direction == null) return;
    const box = asBox(p.?);
    const dir_str = std.mem.span(direction.?);
    const mod_str = if (modifier) |m| std.mem.span(m) else "";
    if (grid_id == grid_mod.MESSAGE_GRID_ID or grid_id == grid_mod.MSG_HISTORY_GRID_ID) {
        box.core.lockGridAsRedrawOwner();
        defer box.core.unlockGridAsRedrawOwner();
        box.core.sendMouseScroll(grid_id, row, col, dir_str, mod_str);
        return;
    }

    // Resolve the cursor-grid sentinel under grid_mu, but do not retain the
    // lock across allocation or the potentially blocking RPC transport write.
    var effective_id = grid_id;
    if (grid_id == -1) {
        box.core.grid_mu.lockUncancelable(clock.io());
        effective_id = box.core.grid.cursor_grid;
        box.core.grid_mu.unlock(clock.io());
    }
    box.core.sendMouseScroll(effective_id, row, col, dir_str, mod_str);
}

/// Scroll view to specified line number (1-based).
/// If use_bottom is true, positions line at screen bottom (zb), otherwise at top (zt).
pub export fn zonvie_core_scroll_to_line(
    p: ?*zonvie_core,
    grid_id: i64,
    line: i64,
    use_bottom: bool,
) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    box.core.scrollToLine(grid_id, line, use_bottom);
}

/// zonvie_core_set_horizontal_scroll_report (include/zonvie_core.h).
pub export fn zonvie_core_set_horizontal_scroll_report(p: ?*zonvie_core, level: i32) callconv(.c) void {
    if (p == null) return;
    asBox(p.?).core.horizontal_scroll_report = core.HorizontalScrollReport.fromLevel(level);
}

/// zonvie_core_try_get_horizontal_view: 1 found, 0 none, -1 lock busy.
pub export fn zonvie_core_try_get_horizontal_view(
    p: ?*zonvie_core,
    grid_id: i64,
    out: ?*HorizontalViewInfo,
) callconv(.c) i32 {
    if (p == null or out == null) return -1;
    return asBox(p.?).core.tryGetHorizontalViewInfo(grid_id, out.?) orelse -1;
}

/// zonvie_core_get_horizontal_view_locked: inside a flush callback only.
pub export fn zonvie_core_get_horizontal_view_locked(
    p: ?*zonvie_core,
    grid_id: i64,
    out: ?*HorizontalViewInfo,
) callconv(.c) i32 {
    if (p == null or out == null) return 0;
    const box = asBox(p.?);
    std.debug.assert(box.core.onRedrawThread());
    return box.core.getHorizontalViewInfoLocked(grid_id, out.?);
}

/// zonvie_core_scroll_to_leftcol (include/zonvie_core.h).
pub export fn zonvie_core_scroll_to_leftcol(p: ?*zonvie_core, grid_id: i64, leftcol: i64) callconv(.c) void {
    if (p == null) return;
    asBox(p.?).core.scrollToLeftcol(grid_id, leftcol);
}

/// zonvie_core_hscrollbar_metrics, _drag_leftcol, _page_leftcol
/// (include/zonvie_frontend.h): scrollbar_metrics' horizontal rules. Pure.
pub export fn zonvie_core_hscrollbar_metrics(
    leftcol: i64,
    text_cols: i64,
    content_cols: i64,
    out: ?*scrollbar_metrics.Metrics,
) callconv(.c) void {
    if (out) |o| o.* = scrollbar_metrics.computeHorizontal(leftcol, text_cols, content_cols);
}

pub export fn zonvie_core_hscrollbar_drag_leftcol(ratio: f64, leftcol: i64, text_cols: i64, content_cols: i64) callconv(.c) i64 {
    return scrollbar_metrics.dragLeftcol(ratio, leftcol, text_cols, content_cols);
}

pub export fn zonvie_core_hscrollbar_page_leftcol(forward: bool, leftcol: i64, text_cols: i64, content_cols: i64) callconv(.c) i64 {
    return scrollbar_metrics.pageLeftcol(forward, leftcol, text_cols, content_cols);
}

/// Scroll a window by one page (Neovim's <C-f>/<C-b>).
/// grid_id: target grid (-1 for cursor grid / current window).
/// forward: true for page down, false for page up.
pub export fn zonvie_core_page_scroll(
    p: ?*zonvie_core,
    grid_id: i64,
    forward: bool,
) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    box.core.pageScroll(grid_id, forward);
}

/// Legacy: the msg float scroll retry is a core deadline served by
/// zonvie_core_tick_msg_throttle, and no frontend calls this. Sends the
/// pending scroll if due; returns true while one is still pending.
///
/// Acquires grid_mu — same rationale as zonvie_core_send_mouse_scroll:
/// processPendingMsgScroll mutates the same Grid/vertex/atlas-scratch state
/// and can invoke frontend callbacks, called from a UI-thread timer.
pub export fn zonvie_core_process_pending_msg_scroll_retry_needed(
    p: ?*zonvie_core,
) callconv(.c) bool {
    if (p == null) return false;
    const box = asBox(p.?);
    box.core.lockGridAsRedrawOwner();
    defer box.core.unlockGridAsRedrawOwner();
    box.core.processPendingMsgScroll();
    return box.core.msg_scroll_pending;
}

/// Send mouse input event to Neovim (click, drag, release).
pub export fn zonvie_core_send_mouse_input(
    p: ?*zonvie_core,
    button: ?[*:0]const u8,
    action: ?[*:0]const u8,
    modifier: ?[*:0]const u8,
    grid_id: i64,
    row: i32,
    col: i32,
) callconv(.c) void {
    if (p == null or button == null or action == null) return;
    const box = asBox(p.?);
    const btn_str = std.mem.span(button.?);
    const act_str = std.mem.span(action.?);
    const mod_str = if (modifier) |m| std.mem.span(m) else "";
    box.core.sendMouseInput(btn_str, act_str, mod_str, grid_id, row, col);
}

/// Whether pointer motion is wanted ('mousemoveevent'). See the header.
pub export fn zonvie_core_wants_mouse_move(p: ?*zonvie_core) callconv(.c) i32 {
    if (p == null) return 0;
    return @intFromBool(asBox(p.?).core.wantsMouseMove());
}

/// Pointer motion with no button held ('mousemoveevent'). See the header.
pub export fn zonvie_core_send_mouse_move(
    p: ?*zonvie_core,
    modifier: ?[*:0]const u8,
    grid_id: i64,
    row: i32,
    col: i32,
) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    const mod_str = if (modifier) |m| std.mem.span(m) else "";
    box.core.sendMouseMove(mod_str, grid_id, row, col);
}

/// Get highlight colors by group name (e.g., "Search", "Normal").
/// Returns 1 if found, 0 if not found.
pub export fn zonvie_core_get_hl_by_name(
    p: ?*zonvie_core,
    name: ?[*:0]const u8,
    fg_rgb: ?*u32,
    bg_rgb: ?*u32,
) callconv(.c) i32 {
    if (p == null or name == null) return 0;
    const box = asBox(p.?);
    const name_str = std.mem.span(name.?);
    const result = box.core.getHlByName(name_str);
    if (fg_rgb) |fg| fg.* = result.fg;
    if (bg_rgb) |bg| bg.* = result.bg;
    return if (result.found) 1 else 0;
}

/// Batched version of zonvie_core_get_hl_by_name: looks up `count` group
/// names under a single grid_mu acquisition instead of one lock round-trip
/// per name. names/out_fg_rgb/out_bg_rgb/out_found must each have length
/// count. A null entry in names writes 0/0/0 rather than leaving its slots
/// untouched, so a caller may pass uninitialized out arrays.
/// Returns 1 on success, 0 if core/arrays are null.
pub export fn zonvie_core_get_hl_by_names_batch(
    p: ?*zonvie_core,
    names: ?[*]const ?[*:0]const u8,
    out_fg_rgb: ?[*]u32,
    out_bg_rgb: ?[*]u32,
    out_found: ?[*]i32,
    count: usize,
) callconv(.c) i32 {
    if (p == null or names == null or out_fg_rgb == null or out_bg_rgb == null or out_found == null) return 0;
    const box = asBox(p.?);
    box.core.grid_mu.lockUncancelable(clock.io());
    defer box.core.grid_mu.unlock(clock.io());
    for (0..count) |i| {
        const name_ptr = names.?[i] orelse {
            // Written rather than skipped: every caller reads out_found[i]
            // unconditionally, and skipping left it reading uninitialized memory
            // while the function still reported success.
            out_fg_rgb.?[i] = 0;
            out_bg_rgb.?[i] = 0;
            out_found.?[i] = 0;
            continue;
        };
        const result = box.core.getHlByNameLocked(std.mem.span(name_ptr));
        out_fg_rgb.?[i] = result.fg;
        out_bg_rgb.?[i] = result.bg;
        out_found.?[i] = if (result.found) 1 else 0;
    }
    return 1;
}

/// Return the Neovim default background color as 0x00RRGGBB.
/// Safe to call from within callbacks (grid_mu already held) and from
/// any other thread (u32 read is atomic on arm64/x86_64).
pub export fn zonvie_core_get_default_bg(p: ?*zonvie_core) callconv(.c) u32 {
    if (p == null) return 0;
    const box = asBox(p.?);
    return box.core.hl.default_bg;
}

/// Check whether an external grid originated from a floating window
/// (nvim_open_win with external=true) as opposed to a regular split
/// window externalized by ext_windows mode.
/// Returns 1 if the grid is a float-origin external, 0 otherwise.
/// Thread-safe: acquires grid_mu.
pub export fn zonvie_core_is_float_external(p: ?*zonvie_core, grid_id: i64) callconv(.c) i32 {
    if (p == null) return 0;
    const box = asBox(p.?);
    box.core.grid_mu.lockUncancelable(clock.io());
    defer box.core.grid_mu.unlock(clock.io());
    const info = box.core.grid.external_grids.get(grid_id) orelse return 0;
    // start_row == -1 means no prior win_pos → created directly as external (float origin)
    return if (info.start_row < 0) 1 else 0;
}

/// Get the current emoji cluster context set during flush.
/// Returns a pointer to the cluster scalars and writes the count to out_len.
/// Valid only during on_rasterize_glyph callbacks (single-threaded flush context).
/// Returns null with *out_len=0 when no cluster context is active.
/// Returns the emoji cluster context from the core instance.
/// Valid only during on_rasterize_glyph callbacks (single-threaded flush context).
pub export fn zonvie_core_get_emoji_cluster(p: ?*zonvie_core, out_len: ?*u8) callconv(.c) ?[*]const u32 {
    if (p == null) {
        if (out_len) |ol| ol.* = 0;
        return null;
    }
    const box = asBox(p.?);
    const len: u8 = if (box.core.cluster_is_text) 0 else box.core.emoji_cluster_len;
    if (out_len) |ol| ol.* = len;
    if (len == 0) return null;
    return &box.core.emoji_cluster_buf;
}

/// The text cluster context of the current on_rasterize_glyph callback: the
/// scalar argument (a base the primary font lacks) followed by its combining
/// marks. Null with *out_len=0 otherwise, including for emoji clusters.
pub export fn zonvie_core_get_text_cluster(p: ?*zonvie_core, out_len: ?*u8) callconv(.c) ?[*]const u32 {
    if (p == null) {
        if (out_len) |ol| ol.* = 0;
        return null;
    }
    const box = asBox(p.?);
    const len: u8 = if (box.core.cluster_is_text) box.core.emoji_cluster_len else 0;
    if (out_len) |ol| ol.* = len;
    if (len == 0) return null;
    return &box.core.emoji_cluster_buf;
}

/// Query whether post-process bloom glow is enabled (lock-free atomic read).
pub export fn zonvie_core_get_glow_enabled(p: ?*zonvie_core) callconv(.c) bool {
    if (p == null) return false;
    const box = asBox(p.?);
    return box.core.glow_enabled.load(.acquire);
}

/// Query the glow bloom intensity (0.0–1.0) for post-process composite (lock-free atomic read).
pub export fn zonvie_core_get_glow_intensity(p: ?*zonvie_core) callconv(.c) f32 {
    if (p == null) return 0.0;
    const box = asBox(p.?);
    return box.core.getGlowIntensity();
}

pub export fn zonvie_core_get_glow_radius_scale(p: ?*zonvie_core) callconv(.c) f32 {
    if (p == null) return 1.0;
    const box = asBox(p.?);
    return box.core.getGlowRadiusScale();
}

/// Bloom chain geometry. Stateless, like the row-scroll plan: it depends only
/// on the surface size. The Windows frontend calls `glow_chain` directly as
/// Zig; this exists for the macOS side.
pub export fn zonvie_core_glow_chain_plan(
    surface_w_px: u32,
    surface_h_px: u32,
    radius_scale: f32,
    out: ?*glow_chain.Chain,
) callconv(.c) void {
    const dst = out orelse return;
    dst.* = glow_chain.plan(surface_w_px, surface_h_px, radius_scale);
}

/// Read the current drawable/cell layout stored in core.
/// Intended for use from on_flush_end callback (grid_mu is held, so the
/// returned values match exactly what was used for the flush's NDC computation).
pub export fn zonvie_core_get_layout(
    p: ?*zonvie_core,
    out_dw: ?*u32,
    out_dh: ?*u32,
    out_cw: ?*u32,
    out_ch: ?*u32,
) callconv(.c) void {
    if (p == null) {
        if (out_dw) |ptr| ptr.* = 0;
        if (out_dh) |ptr| ptr.* = 0;
        if (out_cw) |ptr| ptr.* = 0;
        if (out_ch) |ptr| ptr.* = 0;
        return;
    }
    const box = asBox(p.?);
    if (out_dw) |ptr| ptr.* = box.core.drawable_w_px;
    if (out_dh) |ptr| ptr.* = box.core.drawable_h_px;
    if (out_cw) |ptr| ptr.* = box.core.cell_w_px;
    if (out_ch) |ptr| ptr.* = box.core.cell_h_px;
}

// ========================================================================
// Message routing API
// ========================================================================

/// Convert an internal view type to the one the frontends receive.
///
/// The arms are written out rather than expressed as
/// `@enumFromInt(@intFromEnum(view))`, and that is the whole point of this
/// function. The exhaustive switch with no `else` is a compile-time guard:
/// adding a variant to `config.MsgViewType` breaks the build here and forces
/// a decision about what it means on the wire. A numeric cast would compile
/// unchanged and ship an out-of-range `c_int` -- which neither frontend
/// rejects, since macOS falls through to ext_float and Windows to mini.
///
/// Do not replace the arm list. The identity is only correct because both
/// enums, and include/zonvie_core.h, pin the same six values.
pub fn msgViewTypeToC(view: config.MsgViewType) zonvie_msg_view_type {
    return switch (view) {
        .mini => .mini,
        .ext_float => .ext_float,
        .confirm => .confirm,
        .split => .split,
        .none => .none,
        .notification => .notification,
    };
}

/// Message view type (C ABI compatible - must match C enum size)
pub const zonvie_msg_view_type = enum(c_int) {
    mini = 0,
    ext_float = 1,
    confirm = 2,
    split = 3,
    none = 4,
    notification = 5,
};

/// Message event type (C ABI compatible - must match C enum size)
/// Non-exhaustive: the value arrives raw from C, so an out-of-range int must
/// reach the `_` arm rather than be undefined behaviour.
pub const zonvie_msg_event = enum(c_int) {
    msg_show = 0,
    msg_showmode = 1,
    msg_showcmd = 2,
    msg_ruler = 3,
    msg_history_show = 4,
    _,
};

/// Result of routing a message
pub const zonvie_route_result = extern struct {
    view: zonvie_msg_view_type,
    timeout: f32, // auto-hide after this many seconds; 0 = no auto-hide
};

/// Load config from file path.
/// Returns 1 on success, 0 on failure.
pub export fn zonvie_core_load_config(
    p: ?*zonvie_core,
    path: ?[*:0]const u8,
) callconv(.c) i32 {
    if (p == null or path == null) return 0;
    const box = asBox(p.?);
    const path_str = std.mem.span(path.?);

    // Deinit old config first
    box.msg_config.deinit();

    // Load new config
    box.msg_config = config.Config.loadFromPath(box.allocator(), path_str);
    box.msg_config.alloc = box.allocator();

    // Also update nvim_core's config reference
    box.core.msg_config = box.msg_config;

    // Reset config error notification flag so new errors get reported
    box.core.config_error_sent = false;

    applyLoadedConfig(p.?, box);
    return 1;
}

/// The loaded config's settings the core owns: [performance] cache and atlas
/// sizes and [input] option_as_meta.
fn applyLoadedConfig(p: *zonvie_core, box: *CoreBox) void {
    // Resizing frees caches a flush on the core thread may be reading, so
    // the sizes, like the atlas, apply only before start.
    if (!box.core.started) {
        const new_hl_size = box.msg_config.performance.hl_cache_size;
        if (new_hl_size != box.core.hl_cache_size) {
            box.core.hl_cache_size = new_hl_size;
            box.core.reinitHlCache();
        }
        const new_shape_size = box.msg_config.performance.shape_cache_size;
        if (new_shape_size != box.core.shape_cache_size) {
            box.core.setShapeCacheSize(new_shape_size);
        }
    }
    // The rest of [performance] and [input] option_as_meta: each frontend
    // read them back out of its own copy of this file and pushed them.
    const perf = box.msg_config.performance;
    zonvie_core_set_glyph_cache_size(p, perf.glyph_cache_ascii_size, perf.glyph_cache_non_ascii_size);
    zonvie_core_set_atlas_size(p, perf.atlas_size);
    box.core.option_as_meta.store(@intFromEnum(box.msg_config.input.option_as_meta), .release);
}

test "cache sizes are not changed once the core has started" {
    const p = zonvie_core_create(null, 0, null) orelse return error.OutOfMemory;
    defer zonvie_core_destroy(p);
    const box = asBox(p);
    const ascii_before = box.core.glyph_cache_ascii_size;
    const non_ascii_before = box.core.glyph_cache_non_ascii_size;

    // Sizes that differ from the defaults, so an applied call shows.
    const ascii_new = config.glyph_cache_ascii_min;
    const non_ascii_new = config.glyph_cache_non_ascii_min;
    try std.testing.expect(ascii_new != ascii_before);

    box.core.started = true;
    defer box.core.started = false;
    zonvie_core_set_glyph_cache_size(p, ascii_new, non_ascii_new);
    try std.testing.expectEqual(ascii_before, box.core.glyph_cache_ascii_size);
    try std.testing.expectEqual(non_ascii_before, box.core.glyph_cache_non_ascii_size);

    box.core.started = false;
    zonvie_core_set_glyph_cache_size(p, ascii_new, non_ascii_new);
    try std.testing.expectEqual(ascii_new, box.core.glyph_cache_ascii_size);
}

test "a loaded config applies its cache, atlas and option_as_meta settings to the core" {
    // Each frontend used to push these after load_config from its own copy
    // of the file; the core now applies them itself. Every value differs
    // from its default so an unapplied one shows.
    const p = zonvie_core_create(null, 0, null) orelse return error.OutOfMemory;
    defer zonvie_core_destroy(p);
    const box = asBox(p);
    box.msg_config.deinit();
    box.msg_config = .{ .alloc = box.allocator() };
    try box.msg_config.parseToml(
        \\[performance]
        \\glyph_cache_ascii_size = 256
        \\glyph_cache_non_ascii_size = 4096
        \\atlas_size = 4096
        \\[input]
        \\option_as_meta = "none"
    );
    applyLoadedConfig(p, box);
    try std.testing.expectEqual(@as(u32, 256), box.core.glyph_cache_ascii_size);
    try std.testing.expectEqual(@as(u32, 4096), box.core.glyph_cache_non_ascii_size);
    try std.testing.expectEqual(@as(u32, 4096), box.core.atlas_w);
    try std.testing.expectEqual(@as(u8, 1), box.core.option_as_meta.load(.acquire));
}

/// Route a message to the appropriate view based on config.
/// Returns the view type and timeout for the given event, kind, and line count.
pub export fn zonvie_core_route_message(
    p: ?*zonvie_core,
    event: zonvie_msg_event,
    kind: ?[*:0]const u8,
    line_count: u32,
) callconv(.c) zonvie_route_result {
    // Default result: ext_float with 4 second timeout
    const default_result = zonvie_route_result{
        .view = .ext_float,
        .timeout = 4.0,
    };

    if (p == null) return default_result;
    const box = asBox(p.?);

    // Convert C event enum to config event enum
    const cfg_event: config.MsgEvent = switch (event) {
        .msg_show => .msg_show,
        .msg_showmode => .msg_showmode,
        .msg_showcmd => .msg_showcmd,
        .msg_ruler => .msg_ruler,
        .msg_history_show => .msg_history_show,
        _ => return default_result,
    };

    // Get kind string
    const kind_str = if (kind) |k| std.mem.span(k) else "";

    // Route using config (line_count used for min_lines/max_lines filters)
    const route_result = box.msg_config.routeMessage(cfg_event, kind_str, line_count);

    // Convert config view type to C view type
    const c_view = msgViewTypeToC(route_result.view);

    return zonvie_route_result{
        .view = c_view,
        .timeout = route_result.timeout,
    };
}

// ========================================================================
// Standalone config API (independent of zonvie_core)
// ========================================================================

pub const zonvie_config = opaque {};

/// Source for the `font.*`, `window.*` and `performance.*` defaults below,
/// so `zonvie_config_get_values(NULL)` reports what a config-less run really
/// uses. Those groups are the ones that had gone wrong: the two cache sizes
/// each diverged in a separate commit, and the macOS-only window translucency
/// and font size were written out with the non-macOS values from the start.
/// The remaining fields are still hand-copied; the test at the end of this
/// file is what keeps every one of them honest.
const cfg_defaults: config.Config = .{};

pub const zonvie_config_values = extern struct {
    // font
    font_family: [*:0]const u8 = "",
    font_size: f32 = cfg_defaults.font.size,
    font_linespace: i32 = cfg_defaults.font.linespace,
    // True when the user explicitly set [font] family / size in config.toml.
    // Frontends should prefer config over nvim's default `guifont`.
    font_family_explicit: bool = false,
    font_size_explicit: bool = false,
    // window
    window_blur: bool = cfg_defaults.window.blur,
    window_opacity: f32 = cfg_defaults.window.opacity,
    window_blur_radius: i32 = cfg_defaults.window.blur_radius,
    // scrollbar
    scrollbar_enabled: bool = true,
    scrollbar_show_mode: [*:0]const u8 = "always",
    scrollbar_opacity: f32 = 0.7,
    scrollbar_delay: f32 = 1.0,
    // ext features
    cmdline_external: bool = false,
    cmdline_copy_button: bool = true,
    popup_external: bool = false,
    messages_external: bool = false,
    messages_copy_button: bool = true,
    messages_ext_float_pos: i32 = 0, // 0=window, 1=grid, 2=display
    messages_mini_pos: i32 = 1, // 0=window, 1=grid, 2=display
    tabline_external: bool = false,
    tabline_style: [*:0]const u8 = "titlebar",
    tabline_sidebar_position: [*:0]const u8 = "left",
    tabline_sidebar_width: i32 = 200,
    tabline_agent_indicator: bool = true,
    tabline_agent_notification: bool = true,
    tabline_cards: bool = true,
    tabline_card_provider: bool = false,
    windows_external: bool = false,
    // neovim
    neovim_path: [*:0]const u8 = "nvim",
    neovim_ssh: bool = false,
    neovim_ssh_host: ?[*:0]const u8 = null,
    neovim_ssh_port: i32 = 0,
    neovim_ssh_identity: ?[*:0]const u8 = null,
    // log
    log_enabled: bool = false,
    log_path: ?[*:0]const u8 = null,
    log_perf_only: bool = false,
    log_scroll_only: bool = false,
    log_verbose: bool = false,
    // performance
    perf_glyph_cache_ascii: i32 = @intCast(cfg_defaults.performance.glyph_cache_ascii_size),
    perf_glyph_cache_non_ascii: i32 = @intCast(cfg_defaults.performance.glyph_cache_non_ascii_size),
    perf_hl_cache_size: i32 = @intCast(cfg_defaults.performance.hl_cache_size),
    perf_shape_cache_size: i32 = @intCast(cfg_defaults.performance.shape_cache_size),
    perf_atlas_size: i32 = @intCast(cfg_defaults.performance.atlas_size),
    // ime
    ime_disable_on_activate: bool = false,
    ime_disable_on_modechange: bool = false,
    ime_option_as_meta: u8 = 0, // 0=both, 1=none, 2=only_left, 3=only_right
    // shaders (custom post-process). Path array accessed via
    // zonvie_config_get_shader_count / zonvie_config_get_shader_path.
    shader_enabled: bool = false,
    shader_post_process: u8 = 0, // 0=after_bloom, 1=before_bloom, 2=replace_bloom
    shader_preserve_alpha: bool = false, // keep terminal alpha through the shader bridge
    // input
    input_swap_colon_semicolon: bool = false, // swap `:` and `;` on single keypresses
    // server (single-instance file open). single_instance is Windows-only and
    // read directly from config.Config by the Windows frontend, so it is not
    // mirrored here.
    server_open_mode: [*:0]const u8 = "tab", // "tab" or "current"
    // scroll: ZONVIE_LARGE_JUMP_PARTIAL / ZONVIE_LARGE_JUMP_SNAP
    scroll_large_jump: u8 = @intFromEnum(cfg_defaults.scroll.large_jump_behavior),
    window_titlebar_style: u8 = @intFromEnum(cfg_defaults.window.titlebar_style),
    // scrollbar: 0 = overlay, 1 = column
    scrollbar_layout: u8 = @intFromEnum(cfg_defaults.scrollbar.layout),
    // Config.WindowConfig.splitIslands: island_mode "split" under a unified
    // titlebar, the one place that rule is applied.
    window_split_islands: bool = cfg_defaults.window.splitIslands(),
    // scrollbar: the horizontal bar and its strip (ScrollbarConfig.isHorizontal)
    scrollbar_horizontal: bool = cfg_defaults.scrollbar.isHorizontal(),
    // scroll: ease scrolled rows into place
    scroll_animation: bool = cfg_defaults.scroll.animation,
};

const ConfigHandle = struct {
    arena: std.heap.ArenaAllocator,
    cfg: config.Config,
    values: zonvie_config_values,
    // Null-terminated copies of cfg.shaders.paths, arena-owned.
    shader_paths_c: []?[*:0]const u8 = &.{},
};

fn dupeZForC(alloc: std.mem.Allocator, s: []const u8, fallback: [*:0]const u8) [*:0]const u8 {
    const z = alloc.dupeZ(u8, s) catch return fallback;
    return z.ptr;
}

fn dupeZForCOpt(alloc: std.mem.Allocator, s: ?[]const u8) ?[*:0]const u8 {
    const str = s orelse return null;
    const z = alloc.dupeZ(u8, str) catch return null;
    return z.ptr;
}

fn msgPosToInt(pos: config.MsgPosition) i32 {
    return switch (pos) {
        .window => 0,
        .grid => 1,
        .display => 2,
    };
}

fn buildConfigValues(alloc: std.mem.Allocator, cfg: *const config.Config) zonvie_config_values {
    // Format the user-supplied (or default) family string into a
    // newline-separated `<name>\t<size>[\t<features>]` list so the
    // frontend can reuse the same parser as for nvim's `guifont`
    // payload. See `config.formatFontFamilyAsCandidateList`.
    //
    // On formatter / dupe failure (only OOM in practice) we emit a
    // well-formed minimal single entry instead of falling back to the
    // raw comma-separated `cfg.font.family`: the frontend expects a
    // newline-separated candidate list, so handing it the unformatted
    // string would make it treat the whole list as one font name.
    const default_size_pt: f64 = if (cfg.font.size > 0) cfg.font.size else 14.0;
    const fallback_name: []const u8 = if (@import("builtin").os.tag == .macos) "Menlo" else "Consolas";
    const family_list_z: [*:0]const u8 = blk: {
        if (config.formatFontFamilyAsCandidateList(
            alloc,
            cfg.font.family,
            default_size_pt,
            fallback_name,
        )) |formatted| {
            if (alloc.dupeZ(u8, formatted)) |z| break :blk z.ptr else |_| {}
        } else |_| {}
        if (std.fmt.allocPrint(alloc, "{s}\t{d}", .{ fallback_name, default_size_pt })) |fb| {
            if (alloc.dupeZ(u8, fb)) |z| break :blk z.ptr else |_| {}
        } else |_| {}
        break :blk dupeZForC(alloc, "", "Menlo");
    };

    return .{
        // font
        .font_family = family_list_z,
        .font_size = cfg.font.size,
        .font_linespace = cfg.font.linespace,
        .font_family_explicit = cfg.font.family_explicit,
        .font_size_explicit = cfg.font.size_explicit,
        // window
        .window_blur = cfg.window.blur,
        .window_opacity = cfg.window.opacity,
        .window_blur_radius = cfg.window.blur_radius,
        // scrollbar
        .scrollbar_enabled = cfg.scrollbar.enabled,
        .scrollbar_show_mode = dupeZForC(alloc, cfg.scrollbar.show_mode, "always"),
        .scrollbar_opacity = cfg.scrollbar.opacity,
        .scrollbar_delay = cfg.scrollbar.delay,
        // ext features
        .cmdline_external = cfg.cmdline.external,
        .cmdline_copy_button = cfg.cmdline.copy_button,
        .popup_external = cfg.popup.external,
        .messages_external = cfg.messages.external,
        .messages_copy_button = cfg.messages.copy_button,
        .messages_ext_float_pos = msgPosToInt(cfg.messages.msg_pos.ext_float),
        .messages_mini_pos = msgPosToInt(cfg.messages.msg_pos.mini),
        .tabline_external = cfg.tabline.external,
        .tabline_style = dupeZForC(alloc, cfg.tabline.style, "titlebar"),
        .tabline_sidebar_position = dupeZForC(alloc, cfg.tabline.sidebar_position, "left"),
        .tabline_sidebar_width = @intCast(cfg.tabline.sidebar_width),
        .tabline_agent_indicator = cfg.tabline.agent_indicator,
        .tabline_agent_notification = cfg.tabline.agent_notification,
        .tabline_cards = cfg.tabline.cards,
        .tabline_card_provider = cfg.tabline.card_provider,
        .windows_external = cfg.windows.external,
        // neovim
        .neovim_path = dupeZForC(alloc, cfg.neovim.path, "nvim"),
        .neovim_ssh = cfg.neovim.ssh,
        .neovim_ssh_host = dupeZForCOpt(alloc, cfg.neovim.ssh_host),
        .neovim_ssh_port = if (cfg.neovim.ssh_port) |p| @as(i32, @intCast(p)) else 0,
        .neovim_ssh_identity = dupeZForCOpt(alloc, cfg.neovim.ssh_identity),
        // log
        .log_enabled = cfg.log.enabled,
        .log_path = dupeZForCOpt(alloc, cfg.log.path),
        .log_perf_only = cfg.log.perf_only,
        .log_scroll_only = cfg.log.scroll_only,
        .log_verbose = cfg.log.verbose,
        // performance
        .perf_glyph_cache_ascii = @intCast(cfg.performance.glyph_cache_ascii_size),
        .perf_glyph_cache_non_ascii = @intCast(cfg.performance.glyph_cache_non_ascii_size),
        .perf_hl_cache_size = @intCast(cfg.performance.hl_cache_size),
        .perf_shape_cache_size = @intCast(cfg.performance.shape_cache_size),
        .perf_atlas_size = @intCast(cfg.performance.atlas_size),
        // ime (config surface lives in [input])
        .ime_disable_on_activate = cfg.input.ime_disable_on_activate,
        .ime_disable_on_modechange = cfg.input.ime_disable_on_modechange,
        .ime_option_as_meta = @intFromEnum(cfg.input.option_as_meta),
        // shaders
        .shader_enabled = cfg.shaders.enabled,
        .shader_post_process = @intFromEnum(cfg.shaders.post_process),
        .shader_preserve_alpha = cfg.shaders.preserve_alpha,
        // input
        .input_swap_colon_semicolon = cfg.input.swap_colon_semicolon,
        // server
        .server_open_mode = dupeZForC(alloc, cfg.server.open_mode, "tab"),
        // scroll
        .scroll_large_jump = @intFromEnum(cfg.scroll.large_jump_behavior),
        .window_titlebar_style = @intFromEnum(cfg.window.titlebar_style),
        .scrollbar_layout = @intFromEnum(cfg.scrollbar.layout),
        .window_split_islands = cfg.window.splitIslands(),
        .scrollbar_horizontal = cfg.scrollbar.isHorizontal(),
        .scroll_animation = cfg.scroll.animation,
    };
}

/// Load config from TOML file. path may be NULL for defaults only.
/// Returns opaque handle; call zonvie_config_destroy when done.
pub export fn zonvie_config_load(path: ?[*:0]const u8) callconv(.c) ?*zonvie_config {
    const handle = std.heap.page_allocator.create(ConfigHandle) catch return null;
    handle.arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const arena_alloc = handle.arena.allocator();

    if (path) |p| {
        const path_str = std.mem.span(p);
        handle.cfg = config.Config.loadFromPath(arena_alloc, path_str);
    } else {
        handle.cfg = config.Config{};
    }
    handle.cfg.alloc = arena_alloc;

    handle.values = buildConfigValues(arena_alloc, &handle.cfg);
    handle.shader_paths_c = buildShaderPathArray(arena_alloc, &handle.cfg);
    return @ptrCast(handle);
}

fn buildShaderPathArray(alloc: std.mem.Allocator, cfg: *const config.Config) []?[*:0]const u8 {
    if (cfg.shaders.paths.len == 0) return &.{};
    const c_paths = alloc.alloc(?[*:0]const u8, cfg.shaders.paths.len) catch return &.{};
    for (cfg.shaders.paths, 0..) |p, i| {
        c_paths[i] = dupeZForCOpt(alloc, p);
    }
    return c_paths;
}

/// Get flat config values from handle.
pub export fn zonvie_config_get_values(p: ?*const zonvie_config) callconv(.c) zonvie_config_values {
    if (p == null) return zonvie_config_values{};
    const handle: *const ConfigHandle = @ptrCast(@alignCast(p.?));
    return handle.values;
}

/// Number of configured custom shader passes.
pub export fn zonvie_config_get_shader_count(p: ?*const zonvie_config) callconv(.c) u32 {
    if (p == null) return 0;
    const handle: *const ConfigHandle = @ptrCast(@alignCast(p.?));
    return @intCast(handle.shader_paths_c.len);
}

/// Get the i-th custom shader path as a null-terminated C string.
/// Returns NULL if index out of range or allocation failed.
/// String is valid until zonvie_config_destroy.
pub export fn zonvie_config_get_shader_path(p: ?*const zonvie_config, index: u32) callconv(.c) ?[*:0]const u8 {
    if (p == null) return null;
    const handle: *const ConfigHandle = @ptrCast(@alignCast(p.?));
    if (index >= handle.shader_paths_c.len) return null;
    return handle.shader_paths_c[index];
}

/// Free config handle and all associated memory.
pub export fn zonvie_config_destroy(p: ?*zonvie_config) callconv(.c) void {
    if (p == null) return;
    const handle: *ConfigHandle = @ptrCast(@alignCast(p.?));
    handle.arena.deinit();
    std.heap.page_allocator.destroy(handle);
}

/// Non-blocking check whether a cell's highlight has a URL attribute.
/// Returns: 1 = has url, 0 = no url, -1 = lock unavailable.
pub export fn zonvie_core_try_cell_has_url(
    p: ?*zonvie_core,
    grid_id: i64,
    row: i32,
    col: i32,
) callconv(.c) i32 {
    if (p == null) return 0;
    if (row < 0 or col < 0) return 0;
    const box = asBox(p.?);
    if (!box.core.grid_mu.tryLock()) return -1;
    defer box.core.grid_mu.unlock(clock.io());
    const hl_id = box.core.grid.getCellHLGrid(grid_id, @intCast(row), @intCast(col));
    const attr = box.core.hl.map.get(hl_id) orelse return 0;
    return if (attr.has_url) @as(i32, 1) else @as(i32, 0);
}

/// Truncating UTF-8 sink for zonvie_core_try_get_grid_text. `needed` keeps
/// counting past `cap` so the caller learns the exact size to retry with.
const GridTextSink = struct {
    buf: ?[*]u8,
    cap: usize,
    needed: usize = 0,
    written: usize = 0,

    fn pushBytes(self: *GridTextSink, src: []const u8) void {
        self.needed += src.len;
        const buf = self.buf orelse return;
        for (src) |ch| {
            if (self.written >= self.cap) return;
            buf[self.written] = ch;
            self.written += 1;
        }
    }

    fn pushCodepoint(self: *GridTextSink, cp: u32) void {
        const cp21 = std.math.cast(u21, cp) orelse return;
        var scratch: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp21, &scratch) catch return;
        self.pushBytes(scratch[0..n]);
    }
};

/// Non-blocking extraction of a grid's rendered text as UTF-8.
///
/// Rows are joined with '\n' and each row is trimmed of trailing blanks; a
/// wide glyph's continuation cell (cp == 0) contributes nothing. Backs the
/// frontends' "copy content" button on the decorated ext_cmdline /
/// ext_messages surfaces, so it must never block the UI thread: the core
/// thread holds `grid_mu` for the whole of handleRedraw and its callbacks
/// can wait on the UI thread, so a blocking lock here would deadlock.
///
/// Returns the byte length the full text needs (NUL terminator excluded),
/// or -1 when the grid lock is unavailable. When the return value is
/// <= out_cap the buffer holds the complete text.
pub export fn zonvie_core_try_get_grid_text(
    p: ?*zonvie_core,
    grid_id: i64,
    out_buf: ?[*]u8,
    out_cap: usize,
) callconv(.c) isize {
    if (p == null) return 0;
    const box = asBox(p.?);
    if (!box.core.grid_mu.tryLock()) return -1;
    defer box.core.grid_mu.unlock(clock.io());

    const g = &box.core.grid;
    const buf = g.bufForConst(grid_id) orelse return 0;
    const rows = buf.rows;
    const cols = buf.cols;

    // `needed` counts the full text; `written` only what fit in out_buf, so
    // a caller with a too-small buffer learns the exact size to retry with.
    var sink = GridTextSink{ .buf = out_buf, .cap = out_cap };

    // Newlines are emitted lazily so a run of blank rows costs nothing until
    // a row with content follows; trailing blank rows produce no newlines.
    var pending_newlines: usize = 0;
    var row: u32 = 0;
    while (row < rows) : (row += 1) {
        // Trim trailing blanks by locating the last meaningful cell first.
        var last_non_blank: ?u32 = null;
        var probe: u32 = 0;
        while (probe < cols) : (probe += 1) {
            const cell = g.getCellGrid(grid_id, row, probe);
            if (cell.cp != 0 and cell.cp != ' ') last_non_blank = probe;
        }
        const end_col = if (last_non_blank) |lc| lc + 1 else 0;
        if (end_col == 0) {
            if (sink.needed > 0) pending_newlines += 1;
            continue;
        }
        while (pending_newlines > 0) : (pending_newlines -= 1) sink.pushBytes("\n");
        if (sink.needed > 0 and row > 0) sink.pushBytes("\n");

        var col: u32 = 0;
        while (col < end_col) : (col += 1) {
            const cell = g.getCellGrid(grid_id, row, col);
            // cp == 0 is a wide glyph's continuation cell: it has no text.
            if (cell.cp == 0) continue;
            sink.pushCodepoint(cell.cp);
            if (g.getOverflow(grid_id, row, col)) |extras| {
                for (extras) |extra_cp| sink.pushCodepoint(extra_cp);
            }
        }
    }
    const needed = sink.needed;

    return std.math.cast(isize, needed) orelse std.math.maxInt(isize);
}

// Invalidate glyph cache, shape cache, and atlas state.
// Mirrors onGuifont invalidation sequence (flush.zig).
// Precondition: the caller holds grid_mu (a flush callback on the core thread,
// or another thread inside zonvie_core_lock_grid).
pub export fn zonvie_core_invalidate_glyph_cache(p: ?*zonvie_core) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    box.core.resetGlyphCacheFlags();
    box.core.resetShapeCache();
    if (box.core.isPhase2Atlas()) {
        box.core.resetCoreAtlas();
    }
    // The mirrored frame holds atlas UVs; invalidate after atlas reset.
    box.core.invalidateMirroredFrameState();
    // Every grid's cached row vertices hold stale atlas UVs / font metrics.
    // dirty alone is not enough: the per-row emit path checks dirty_rows,
    // and markAllDirty sets both.
    box.core.grid.markEverySurfaceDirty();
    // The main cursor's own regen check is gated on cursor_rev alone (not
    // dirty_all), and an external grid's cursor is a separate
    // vertex consumer again — neither is covered by the dirtying above, so
    // both would keep rendering with the stale atlas UVs/font metrics this
    // call exists to invalidate.
    box.core.grid.cursor_rev +%= 1;
}

// Abort the current flush cycle.
// Called from on_flush_begin or on_flush_end when the frontend cannot accept this flush.
pub export fn zonvie_core_abort_flush(p: ?*zonvie_core) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    // flush_aborted is a plain bool read by the flush on the core thread; a
    // write from any other thread is a data race.
    std.debug.assert(box.core.onRedrawThread());
    box.core.flush_aborted = true;
}

// Terminate a rendering session after a frontend-side fixed resource budget
// rejects capacity provisioning. Safe from the asynchronous provision worker.
pub export fn zonvie_core_fail_render_budget(p: ?*zonvie_core) callconv(.c) void {
    if (p == null) return;
    const cp = &asBox(p.?).core;
    cp.failHardRender(error.VertexBudgetExceeded);
    cp.wakeRpcReaderForHardFailure();
}

// Mark every grid (main + all sub_grids/external grids) and the cursor
// dirty. Shared by zonvie_core_force_resend/_locked below.
//
// markAllDirty() alone only covers the MAIN grid (dirty_all). A frontend
// failure discovered after onFlush already consumed dirty state can affect
// ANY of: external grid rows, main cursor, external cursor, or the vacated
// area of an external grid's cursor after it moved — main-grid-only
// resend leaves those stale, since each sub_grid tracks its own
// dirty/dirty_rows independently and cursor_rev is a separate revision
// counter entirely. Cursor is bumped once (not per-grid): Neovim has a
// single active cursor at a time (tracked via cursor_grid/cursor_row/
// cursor_col), so one cursor_rev bump covers whichever grid currently
// owns it, main or external.
pub fn forceResendAll(cp: *core.Core) void {
    // A newly registered surface needs placement as well as retained rows.
    var layout_it = cp.last_surface_layout.valueIterator();
    while (layout_it.next()) |layout| layout.invalidate();
    cp.grid.markEverySurfaceDirty();
    cp.grid.cursor_rev +%= 1;
    // A prior failed flush may have moved the cursor between external
    // grids without the old grid ever actually receiving its empty-cursor
    // update (see cursor_owner.force_recheck's doc comment) — force every
    // external grid to re-check its cursor state once rather than relying
    // on cursor_owner.grid, which cannot be trusted to still name the
    // right stale grid in that scenario.
    cp.cursor_owner.force_recheck = true;
}

// forceResendAll for one surface: a frontend that just registered the window
// for `surface_id` lost only the rows routed to it. The cursor is re-checked
// everywhere since it may have moved onto or off that surface meanwhile.
pub fn forceResendSurface(cp: *core.Core, surface_id: i64) void {
    if (cp.last_surface_layout.getPtr(surface_id)) |layout| layout.invalidate();
    cp.grid.markSurfaceDirty(surface_id);
    cp.grid.cursor_rev +%= 1;
    cp.cursor_owner.force_recheck = true;
}

pub export fn zonvie_core_force_resend_surface(p: ?*zonvie_core, surface_id: i64) callconv(.c) void {
    if (p == null) return;
    const cp = &asBox(p.?).core;
    cp.grid_mu.lockUncancelable(clock.io());
    defer cp.grid_mu.unlock(clock.io());
    forceResendSurface(cp, surface_id);
}

// Force every grid to be treated as dirty on the next flush attempt.
// This is for failures discovered outside the on_flush_begin/on_flush_end
// transaction, after onFlush returned and can no longer observe
// zonvie_core_abort_flush. Content the frontend failed to store is then
// regenerated instead of silently staying missing/stale.
// Call zonvie_core_retry_flush afterward (or rely on the next Neovim
// redraw) to actually drive that next attempt.
//
// Takes grid_mu itself — call ONLY from a context that does not already
// hold it (e.g. a main-thread timer). on_flush_begin/on_flush_end run on
// the core/RPC thread with grid_mu held for the ENTIRE handleRedraw
// duration (rpc_session.zig); calling this from there would self-deadlock
// on the non-recursive std.Io.Mutex. Those callbacks must use
// zonvie_core_force_resend_locked instead.
pub export fn zonvie_core_force_resend(p: ?*zonvie_core) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    const cp = &box.core;
    cp.grid_mu.lockUncancelable(clock.io());
    defer cp.grid_mu.unlock(clock.io());
    forceResendAll(cp);
}

// Same effect as zonvie_core_force_resend, but for callers that ALREADY
// hold grid_mu — specifically on_flush_begin/on_flush_end, which run on the
// core/RPC thread for the entire handleRedraw duration. Calling the
// locking variant from there deadlocks on the non-recursive grid_mu.
pub export fn zonvie_core_force_resend_locked(p: ?*zonvie_core) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    std.debug.assert(box.core.onRedrawThread());
    forceResendAll(&box.core);
}

// Returns true when the flush that JUST ran (i.e. inside the current
// on_flush_begin/on_flush_end pair) detected an atlas reset during the
// deferred external-grid pass, after main vertices for this same flush were
// already dispatched with pre-reset UVs. Call from on_flush_end, BEFORE
// committing, while grid_mu is still held (no locking needed here — this is
// a plain field read, safe under the caller's existing grid_mu hold, same
// as flush_aborted's internal-only reads). When true, the frontend must
// cancel this flush's commit entirely (treat exactly like an allocation
// failure: cancel brackets instead of publishing them) — committing would
// present main-grid vertices sampling the wrong (freshly repacked) atlas
// for one frame. The core has already scheduled a corrected full resend for
// the next flush (markAllDirty), so cancelling here is purely about not
// showing the corrupted frame; no data is lost.
pub export fn zonvie_core_flush_had_atlas_corruption(p: ?*zonvie_core) callconv(.c) bool {
    if (p == null) return false;
    const box = asBox(p.?);
    return box.core.flush_atlas_corrupted;
}

// Returns true when the flush that JUST ran was aborted — either by an
// explicit frontend zonvie_core_abort_flush() call, or by an internal Zig
// error (e.g. OOM growing a persistent composition buffer) caught inside
// onFlush itself. Call from on_flush_end, BEFORE committing, while grid_mu
// is still held (plain field read, same as flush_had_atlas_corruption).
// When true, the frontend must cancel this flush's commit — whatever
// partial write-set was composed before the abort is incomplete and must
// not be presented as a full frame. Dirty state is preserved either way, so
// cancelling loses no data; call zonvie_core_retry_flush once frontend
// capacity recovers (or after an internal-error backoff) to resend it.
pub export fn zonvie_core_flush_was_aborted(p: ?*zonvie_core) callconv(.c) bool {
    if (p == null) return false;
    const box = asBox(p.?);
    return box.core.flush_aborted;
}

/// Whether retrying the just-aborted flush can make progress. Fixed budget
/// violations are hard failures and must not arm frontend retry loops.
pub export fn zonvie_core_flush_is_retryable(p: ?*zonvie_core) callconv(.c) bool {
    if (p == null) return false;
    return asBox(p.?).core.flush_retryable;
}

// Retry a flush that was previously aborted by the frontend (backpressure —
// no free triple-buffer set, all GPU-in-flight — or a mid-flush frontend
// OOM). Aborting preserves the core's dirty state, but flushes are
// otherwise only driven by incoming Neovim redraw batches (handleRedraw ->
// onFlush): if the buggy/busy condition clears (a GPU frame completes,
// memory pressure eases) with no further redraw event arriving, the
// pending content would sit unflushed forever with a stale screen.
// Frontends should call this once they recover capacity (e.g. a one-shot
// retry timer armed right after the abort, mirroring the existing
// TIMER_CURSOR_BLINK_RETRY / TIMER_SCROLLBAR_RETRY idiom).
//
// Calls onFlush() UNCONDITIONALLY rather than gating on a "something is
// pending" check. An earlier version only checked main content_rev/
// dirty_all, which silently dropped retries for cursor-only updates
// (the cursor's revision is a separate predicate, synced before any abort
// check can run) and external/subgrid-only updates (each sub_grid tracks its own
// dirty flag, not reflected in the main grid's content_rev at all). Rather
// than growing this into a predicate that has to enumerate every kind of
// pending state (main/cursor/subgrid/external — and stay in sync with
// every future addition), just run the real flush: onFlush already
// short-circuits internally into near-zero work when nothing is actually
// dirty (the same path every no-op Neovim redraw batch already takes,
// e.g. a msg_showcmd-only flush), so the cost of an unconditional call
// when nothing was pending is one wasted triple-buffer bracket open/close
// — bounded, since this only runs once per one-shot retry timer fire, not
// as a repeating poll.
fn retryFlushLocked(cp: *nvim_core.Core) void {
    if (cp.stop_flag.load(.acquire) or !cp.flush_retryable) return;
    cp.redraw_thread_id.store(@intCast(std.Thread.getCurrentId()), .seq_cst);
    defer {
        // Clear the owner id while grid_mu is still held. Both callers keep
        // the lock through this helper, so another thread cannot acquire the
        // mutex and publish its own redraw_thread_id before this store.
        cp.redraw_thread_id.store(0, .seq_cst);
    }

    var fctx = flush_mod.FlushCtx{ .core = cp };
    flush_mod.FlushCtx.onFlush(&fctx, cp.grid.rows, cp.grid.cols) catch |reason| {
        if (nvim_core.Core.isHardRenderFailure(reason)) cp.failHardRender(reason);
    };
}

pub export fn zonvie_core_retry_flush(p: ?*zonvie_core) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    const cp = &box.core;
    if (cp.stop_flag.load(.acquire)) return;

    // Acquire grid_mu FIRST, then record the calling thread (here, whatever
    // thread the frontend's retry timer fires on — main/UI, not the usual
    // core/RPC thread) as the current handleRedraw-equivalent owner.
    //
    // Storing BEFORE the lock (as forceGlowFlush in rpc_session.zig does —
    // safe there because it always runs on the single RPC thread that also
    // owns redraw_thread_id) would race here: if the RPC thread is
    // concurrently mid-handleRedraw (grid_mu held, its OWN tid already in
    // redraw_thread_id) when this UI-thread call overwrites
    // redraw_thread_id with the UI tid before blocking on the lock, a
    // re-entrant zonvie_core_update_layout_px() call ON THE RPC THREAD
    // (e.g. row_cb -> update_layout_px, a documented re-entrant path) would
    // no longer see redraw_thread_id == its own tid, conclude it must
    // acquire grid_mu itself, and self-deadlock on the lock it already
    // holds. Storing only after this call's own lockUncancelable() returns
    // guarantees the RPC thread is no longer inside handleRedraw (mutual
    // exclusion via grid_mu already ensures that), so this store can never
    // clobber a live owner's id.
    cp.grid_mu.lockUncancelable(clock.io());
    defer cp.grid_mu.unlock(clock.io());
    if (cp.stop_flag.load(.acquire)) return;
    retryFlushLocked(cp);
}

// Variant for a frontend that already holds grid_mu. This lets a retry timer
// acquire grid_mu, revalidate its own generation against a just-completed
// normal redraw, and only then execute the retry without an unlock/relock race.
//
// MUST NOT be called from inside a flush bracket (on_flush_begin/on_flush_end)
// even though those also run with grid_mu held: the nested onFlush trips the
// debug assert that no budget transaction is active, and in ReleaseFast it
// closes the outer transaction, leaving the outer ledgers unsettled.
pub export fn zonvie_core_retry_flush_locked(p: ?*zonvie_core) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    retryFlushLocked(&box.core);
}

// Acquire grid_mu from a frontend (UI) thread.
//
// Lets a frontend run a multi-step state mutation (e.g. atlas rebuild +
// updateLayoutPx + invalidate_glyph_cache) atomically with respect to the
// RPC thread's handleRedraw cycle, in the same way that the original
// in-flush onGuifont path is atomic. The caller MUST balance every lock
// with zonvie_core_unlock_grid and MUST NOT call any core API that itself
// tries to acquire grid_mu while holding it (use the *_locked variants).
pub export fn zonvie_core_lock_grid(p: ?*zonvie_core) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    box.core.grid_mu.lockUncancelable(clock.io());
}

pub export fn zonvie_core_unlock_grid(p: ?*zonvie_core) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    box.core.grid_mu.unlock(clock.io());
}

// updateLayoutPx variant for callers that already hold grid_mu (typically
// via zonvie_core_lock_grid). Skips the redraw_thread_id check and the
// internal grid_mu acquisition that the regular API performs.
pub export fn zonvie_core_update_layout_px_locked(
    p: ?*zonvie_core,
    drawable_w_px: u32,
    drawable_h_px: u32,
    cell_w_px: u32,
    cell_h_px: u32,
) callconv(.c) void {
    if (p == null) return;
    const box = asBox(p.?);
    _ = box.core.updateLayoutPxLocked(drawable_w_px, drawable_h_px, cell_w_px, cell_h_px);
}

// ========================================================================
// Custom shader cross-compilation API
// ========================================================================
//
// Input: Shadertoy / Ghostty compatible GLSL fragment shader source.
// Output: compiled source in the target shading language (MSL or HLSL).
// Implementation: glslang (GLSL -> SPIR-V) + SPIRV-Cross (SPIR-V -> target).

/// Non-exhaustive: the value arrives raw from C, so an out-of-range int must
/// reach the `_` arm rather than be undefined behaviour.
pub const zonvie_shader_target = enum(c_int) {
    msl = 0, // Metal Shading Language
    hlsl = 1, // HLSL (shader model 5.0)
    glsl = 2, // GLSL 330 core (OpenGL 3.3)
    _,
};

comptime {
    if (@sizeOf(zonvie_shader_target) != @sizeOf(c_int) or
        @alignOf(zonvie_shader_target) != @alignOf(c_int))
    {
        @compileError("zonvie_shader_target must match the C enum ABI");
    }
}

/// Per-frame Shadertoy-style uniforms. Layout matches the std140
/// `ZonvieShaderUniforms` block emitted by `shader_compiler.zig`'s
/// Shadertoy preamble; keep this struct and the C header version
/// (`zonvie_shader_uniforms` in `include/zonvie_core.h`) in lock-step.
/// Field order and offsets are load-bearing (std140).
///
/// iResolution is the main window's drawable size for every view, so the
/// shader sees a single coordinate space across windows. iWindowOffset
/// and iWindowSize describe the current view's rectangle within that
/// space. For the main window itself, iWindowOffset is (0,0) and
/// iWindowSize == iResolution.xy.
pub const zonvie_shader_uniforms = extern struct {
    iResolution: [3]f32 = .{ 0, 0, 0 }, // 0..11
    iTime: f32 = 0, // 12..15 (packs into iResolution's trailing std140 slot)
    // Shadertoy iMouse (xy = cursor px, zw = click px). NOT implemented
    // today — the frontends never update this block, so shaders that
    // read iMouse see all zeroes. Kept in the ABI for future plumbing.
    iMouse: [4]f32 = .{ 0, 0, 0, 0 }, // 16..31
    iDate: [4]f32 = .{ 0, 0, 0, 0 }, // 32..47
    iTimeDelta: f32 = 0, // 48..51
    iFrame: i32 = 0, // 52..55
    iSampleRate: f32 = 44100.0, // 56..59
    iFrameRate: f32 = 60.0, // 60..63
    iWindowOffset: [2]f32 = .{ 0, 0 }, // 64..71
    iWindowSize: [2]f32 = .{ 0, 0 }, // 72..79
    // Cursor state (Ghostty 1.1+ custom-shader compatibility). Rect is
    // (x, y, w, h) in drawable pixels within the shader "screen"
    // universe (the main window). Color is straight (non-premultiplied)
    // RGBA in [0, 1]. iTimeCursorChange is the value of iTime at the
    // moment the cursor position or color last changed.
    iCurrentCursor: [4]f32 = .{ 0, 0, 0, 0 }, // 80..95
    iPreviousCursor: [4]f32 = .{ 0, 0, 0, 0 }, // 96..111
    iCurrentCursorColor: [4]f32 = .{ 0, 0, 0, 0 }, // 112..127
    iPreviousCursorColor: [4]f32 = .{ 0, 0, 0, 0 }, // 128..143
    iTimeCursorChange: f32 = 0, // 144..147
    _pad_cursor: [3]f32 = .{ 0, 0, 0 }, // 148..159 — keep UBO size %16==0
    // Zonvie edit-effect extensions, appended after the Ghostty-compatible
    // block so shaders built against the 160-byte layout keep their offsets.
    // iCellSize/iGridOrigin map fragCoord to a grid cell (the index space of
    // the iCellAge sampler); iTimeLastEdit lets a shader skip per-cell work
    // outside its effect window. The three ints mirror Ghostty's uniforms of
    // the same name; style values are Ghostty's cursor style enum
    // (0 block, 1 block_hollow, 2 bar, 3 underline, 4 lock) and Zonvie emits
    // only 0/2/3.
    iCellSize: [2]f32 = .{ 0, 0 }, // 160..167
    iGridOrigin: [2]f32 = .{ 0, 0 }, // 168..175
    iTimeLastEdit: f32 = 0, // 176..179
    iCursorVisible: i32 = 1, // 180..183
    iCurrentCursorStyle: i32 = 0, // 184..187
    iPreviousCursorStyle: i32 = 0, // 188..191
    // Cell geometry per grid (the preamble's zonvieCellGeom). iCellSize is
    // the surface root's cell; iCursorCellSize the cell of the grid the
    // cursor is in. iLayers lists, topmost first, the layers down to the
    // lowest one in its own font, three vec4 each (fillLayers).
    iCursorCellSize: [2]f32 = .{ 0, 0 }, // 192..199
    iLayerCount: i32 = 0, // 200..203
    iRootRows: i32 = 0, // 204..207
    iLayers: [SHADER_LAYERS_MAX * 3][4]f32 = @splat(@splat(0)), // 208..975
    // Ghostty colour uniforms (vec3 in a 16-byte std140 slot; [3] is
    // padding and stays 0). Filled by zonvie_shader_fill_colors.
    iBackgroundColor: [4]f32 = .{ 0, 0, 0, 0 }, // 976..991
    iForegroundColor: [4]f32 = .{ 0, 0, 0, 0 }, // 992..1007
    iCursorColor: [4]f32 = .{ 0, 0, 0, 0 }, // 1008..1023
    iCursorText: [4]f32 = .{ 0, 0, 0, 0 }, // 1024..1039
};

pub const SHADER_LAYERS_MAX = 16;

/// iLayers entry flags, the [3i+2].w word. fillLayers derives FONT_GRID from
/// the layer's cell; a caller supplies the others.
pub const SHADER_LAYER_FLOAT: u32 = 1 << 0;
pub const SHADER_LAYER_FONT_GRID: u32 = 1 << 1;
pub const SHADER_LAYER_FOCUSABLE: u32 = 1 << 2;
pub const SHADER_LAYER_BORDER: u32 = 1 << 3;
pub const SHADER_LAYER_LOCAL_ROWS: u32 = 1 << 4;
pub const SHADER_INPUT_CELL_AGE = frontend_rules.SHADER_INPUT_CELL_AGE;
pub const SHADER_INPUT_CELL_TEXT = frontend_rules.SHADER_INPUT_CELL_TEXT;

comptime {
    std.debug.assert(@sizeOf(zonvie_shader_uniforms) == 1040);
    std.debug.assert(@offsetOf(zonvie_shader_uniforms, "iLayers") == 208);
    std.debug.assert(@offsetOf(zonvie_shader_uniforms, "iBackgroundColor") == 976);
    std.debug.assert(@offsetOf(zonvie_shader_uniforms, "iForegroundColor") == 992);
    std.debug.assert(@offsetOf(zonvie_shader_uniforms, "iCursorColor") == 1008);
    std.debug.assert(@offsetOf(zonvie_shader_uniforms, "iCursorText") == 1024);
}

/// rgb24 (0xRRGGBB) to a std140 vec3 slot, each channel /255, pad 0.
fn rgb24ToSlot(rgb: u32) [4]f32 {
    std.debug.assert(rgb <= 0xFFFFFF);
    return .{
        @as(f32, @floatFromInt((rgb >> 16) & 0xFF)) / 255.0,
        @as(f32, @floatFromInt((rgb >> 8) & 0xFF)) / 255.0,
        @as(f32, @floatFromInt(rgb & 0xFF)) / 255.0,
        0,
    };
}

/// Pure packing of a colour snapshot {default_bg, default_fg, cursor,
/// cursor_text} (rgb24 each, in uniform order) into the four slots at
/// 976..1039. Pre: every value <= 0xFFFFFF.
pub fn colorsToUniform(c: [4]u32) [4][4]f32 {
    return .{ rgb24ToSlot(c[0]), rgb24ToSlot(c[1]), rgb24ToSlot(c[2]), rgb24ToSlot(c[3]) };
}

/// Write iBackgroundColor, iForegroundColor, iCursorColor and iCursorText
/// from the core's latest published colour snapshot (bytes 976..1039 of
/// `u`), and the Tree-sitter layer's cursor into the three padding floats
/// (148..159: iTsCursorFn, iTsCursorScope, iTsCursorNested). Touches
/// nothing else. Safe from any thread.
pub export fn zonvie_shader_fill_colors(p: ?*const zonvie_core, u: *zonvie_shader_uniforms) callconv(.c) void {
    const box: *const CoreBox = @ptrCast(@alignCast(p orelse return));
    u._pad_cursor[0] = @floatFromInt(box.core.ts_cursor_fn.load(.acquire));
    u._pad_cursor[1] = @floatFromInt(box.core.ts_cursor_scope.load(.acquire));
    u._pad_cursor[2] = @floatFromInt(box.core.ts_cursor_nested.load(.acquire));
    const s = box.core.shader_colors.read();
    const slots = colorsToUniform(.{ s.default_bg, s.default_fg, s.cursor, s.cursor_text });
    u.iBackgroundColor = slots[0];
    u.iForegroundColor = slots[1];
    u.iCursorColor = slots[2];
    u.iCursorText = slots[3];
}

test "colorsToUniform unpacks rgb24 to /255 channels with a zero pad" {
    const s = colorsToUniform(.{ 0xFF8000, 0x000000, 0xFFFFFF, 0x0080FF });
    try std.testing.expectEqual([4]f32{ 1.0, 128.0 / 255.0, 0, 0 }, s[0]);
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 0 }, s[1]);
    try std.testing.expectEqual([4]f32{ 1, 1, 1, 0 }, s[2]);
    try std.testing.expectEqual([4]f32{ 0, 128.0 / 255.0, 1, 0 }, s[3]);
}

/// One layer of a surface as zonvie_shader_fill_layers reads it. The
/// rect is in fragCoord space (the surface's iGridOrigin plus the layer's
/// origin); a grid in its own font gives its cell and its extent (margin
/// included), any other
/// layer cell 0 and rows x cols global cells, except under a root in its own
/// font, where every layer gives a cell (its text has a band).
pub const zonvie_shader_layer = extern struct {
    grid_id: i64,
    x_px: f32,
    y_px: f32,
    w_px: f32,
    h_px: f32,
    cell_w_px: f32,
    cell_h_px: f32,
    rows: u32,
    cols: u32,
    /// Back-to-front rank, as zonvie_layer.z; unique per surface.
    z: u32,
    /// SHADER_LAYER_* the caller knows (FLOAT; FOCUSABLE from the layer's
    /// MOUSE_ENABLED); fillLayers derives FONT_GRID and clears the reserved
    /// BORDER whatever is passed here.
    flags: u32 = 0,
};

/// One contiguous run of cells stamped as "just edited". The core-side type
/// is `grid.CellStamp`; this alias is the name the C header uses. Keeping it
/// an alias rather than a copy means the array the core builds can be handed
/// to the frontend without a conversion pass.
pub const zonvie_cell_stamp = grid_mod.CellStamp;

comptime {
    std.debug.assert(@sizeOf(zonvie_cell_stamp) == 8);
}

pub export fn zonvie_cell_age_create() callconv(.c) ?*cell_age_store.Stores {
    const s = std.heap.c_allocator.create(cell_age_store.Stores) catch return null;
    s.* = .init(std.heap.c_allocator);
    return s;
}

pub export fn zonvie_cell_age_destroy(s: ?*cell_age_store.Stores) callconv(.c) void {
    const p = s orelse return;
    p.deinit();
    std.heap.c_allocator.destroy(p);
}

pub export fn zonvie_cell_age_apply(
    s: *cell_age_store.Stores,
    stamps: ?[*]const zonvie_cell_stamp,
    n: usize,
    clear: bool,
    now: f32,
) callconv(.c) void {
    const slice: []const zonvie_cell_stamp = if (stamps != null and n > 0) stamps.?[0..n] else &.{};
    s.apply(slice, clear, now);
}

pub export fn zonvie_cell_age_sync(
    s: *cell_age_store.Stores,
    grid: i64,
    cols: u32,
    rows: u32,
    force: bool,
    cache: *cell_age_store.SyncCache,
    out_values: *?[*]const f32,
) callconv(.c) i32 {
    var v: []const f32 = &.{};
    const r = s.sync(grid, cols, rows, force, cache, &v);
    out_values.* = if (r == .dirty) v.ptr else null;
    return @intFromEnum(r);
}

pub export fn zonvie_cell_age_end_upload(s: *cell_age_store.Stores) callconv(.c) void {
    s.endUpload();
}

pub export fn zonvie_cell_age_drop(s: *cell_age_store.Stores, grid: i64) callconv(.c) void {
    s.drop(grid);
}

pub export fn zonvie_cell_age_remove_all(s: *cell_age_store.Stores) callconv(.c) void {
    s.removeAll();
}

pub const zonvie_cell_text_row = cell_text_store.Row;

pub export fn zonvie_cell_text_create() callconv(.c) ?*cell_text_store.Stores {
    const s = std.heap.c_allocator.create(cell_text_store.Stores) catch return null;
    s.* = .init(std.heap.c_allocator);
    return s;
}

pub export fn zonvie_cell_text_destroy(s: ?*cell_text_store.Stores) callconv(.c) void {
    const p = s orelse return;
    p.deinit();
    std.heap.c_allocator.destroy(p);
}

pub export fn zonvie_cell_text_apply_row(s: *cell_text_store.Stores, row: *const zonvie_cell_text_row) callconv(.c) void {
    s.applyRow(row.*);
}

pub export fn zonvie_cell_text_sync(
    s: *cell_text_store.Stores,
    grid: i64,
    force: bool,
    cache: *cell_text_store.SyncCache,
    out_values: *?[*]const u32,
) callconv(.c) i32 {
    var v: []const u32 = &.{};
    const r = s.sync(grid, force, cache, &v);
    out_values.* = if (r == .dirty) v.ptr else null;
    return @intFromEnum(r);
}

pub export fn zonvie_cell_text_commit(s: *cell_text_store.Stores, grid: i64) callconv(.c) void {
    s.commit(grid);
}

pub export fn zonvie_cell_text_discard(s: *cell_text_store.Stores) callconv(.c) void {
    s.discard();
}

pub export fn zonvie_cell_text_end_upload(s: *cell_text_store.Stores) callconv(.c) void {
    s.endUpload();
}

pub export fn zonvie_cell_text_drop(s: *cell_text_store.Stores, grid: i64) callconv(.c) void {
    s.drop(grid);
}

pub export fn zonvie_cell_text_remove_all(s: *cell_text_store.Stores) callconv(.c) void {
    s.removeAll();
}

pub export fn zonvie_cell_age_surface_grid(
    surface_w_px: f32,
    surface_h_px: f32,
    cell_w_px: f32,
    row_h_px: f32,
    out_cols: *u32,
    out_rows: *u32,
) callconv(.c) void {
    const g = cell_age_store.surfaceGrid(surface_w_px, surface_h_px, cell_w_px, row_h_px);
    out_cols.* = g.cols;
    out_rows.* = g.rows;
}

/// Classify a cursor rect into Ghostty's cursor style enum from what is on
/// screen: narrower than half a cell is a bar, shorter than half a cell an
/// underline, anything else a block (also before the first font load).
fn cursorStyleForRect(rect: [4]f32, cell_w_px: f32, row_h_px: f32) i32 {
    if (cell_w_px <= 0 or row_h_px <= 0) return 0;
    if (rect[2] < cell_w_px * 0.5) return 2;
    if (rect[3] < row_h_px * 0.5) return 3;
    return 0;
}

/// Fill the edit-effect tail of `u` (iCellSize through iPreviousCursorStyle)
/// for one surface. Call after iCurrentCursor/iPreviousCursor are set: the
/// styles are classified from them. `row_h_px` is the grid row height,
/// 'linespace' included. `time_last_edit` is the surface's
/// SyncCache.last_edit; it reaches the shader only when the shader samples
/// edit inputs, so a shader without them never sees an edit time.
pub fn fillEditUniforms(
    u: *zonvie_shader_uniforms,
    cell_w_px: f32,
    row_h_px: f32,
    cursor_cell_px: [2]f32,
    grid_origin_px: [2]f32,
    time_last_edit: f32,
    cursor_visible: bool,
    wants_edit_inputs: bool,
) void {
    u.iCellSize = .{ cell_w_px, row_h_px };
    u.iCursorCellSize = cursor_cell_px;
    u.iGridOrigin = grid_origin_px;
    u.iTimeLastEdit = if (wants_edit_inputs) time_last_edit else 0;
    u.iCursorVisible = @intFromBool(cursor_visible);
    u.iCurrentCursorStyle = cursorStyleForRect(u.iCurrentCursor, cursor_cell_px[0], cursor_cell_px[1]);
    u.iPreviousCursorStyle = cursorStyleForRect(u.iPreviousCursor, cursor_cell_px[0], cursor_cell_px[1]);
}

pub export fn zonvie_shader_fill_edit_uniforms(
    u: *zonvie_shader_uniforms,
    cell_w_px: f32,
    row_h_px: f32,
    cursor_cell_w_px: f32,
    cursor_row_h_px: f32,
    grid_origin_x_px: f32,
    grid_origin_y_px: f32,
    time_last_edit: f32,
    cursor_visible: bool,
    wants_edit_inputs: bool,
) callconv(.c) void {
    fillEditUniforms(u, cell_w_px, row_h_px, .{ cursor_cell_w_px, cursor_row_h_px }, .{ grid_origin_x_px, grid_origin_y_px }, time_last_edit, cursor_visible, wants_edit_inputs);
}

/// Fill iRootRows and iLayers from a surface's non-root layers. The table
/// holds every layer, topmost first, capped at the SHADER_LAYERS_MAX topmost,
/// so a shader sees every float whether or not any grid has its own font.
/// FLOAT and FOCUSABLE pass through from the caller (FOCUSABLE is the layer's
/// MOUSE_ENABLED); BORDER is reserved and LOCAL_ROWS belongs to
/// fillWindowLayer, both always cleared. Per entry:
/// [0] the rect; [1] cell w, h and the first iCellText row of the grid's
/// band, or all zero for a layer on the surface lattice; [2] rows, cols, grid
/// id, flags (FONT_GRID derived from the cell). Pure; |grid id| is below 1 << 24.
/// Bands follow the root's rows in grid-id order, the rule the core writes
/// them by (flush.cellTextBandRow0).
pub fn fillLayers(u: *zonvie_shader_uniforms, rects: []const zonvie_shader_layer, root_rows: u32) void {
    // |grid_id| < 1 << 24 keeps the id exact in f32; the core's special
    // grids are negative (CMDLINE -100 ...).
    for (rects) |r| std.debug.assert(r.grid_id > -(1 << 24) and r.grid_id < (1 << 24));
    u.iRootRows = @intCast(root_rows);
    u.iLayerCount = 0;
    var n: usize = 0;
    var below: u32 = std.math.maxInt(u32);
    while (n < SHADER_LAYERS_MAX) {
        // The next layer down: the highest z under the last one taken.
        var pick: ?usize = null;
        for (rects, 0..) |r, i| {
            if (r.z >= below) continue;
            if (pick == null or r.z > rects[pick.?].z) pick = i;
        }
        const i = pick orelse break;
        const r = rects[i];
        below = r.z;
        u.iLayers[n * 3] = .{ r.x_px, r.y_px, r.w_px, r.h_px };
        u.iLayers[n * 3 + 1] = .{ 0, 0, 0, 0 };
        if (r.cell_w_px > 0) {
            var row0: u32 = root_rows;
            for (rects) |o| {
                if (o.cell_w_px > 0 and o.grid_id < r.grid_id) row0 += o.rows;
            }
            u.iLayers[n * 3 + 1] = .{ r.cell_w_px, r.cell_h_px, @floatFromInt(row0), 0 };
        }
        const passed = r.flags & ~(SHADER_LAYER_FONT_GRID | SHADER_LAYER_BORDER | SHADER_LAYER_LOCAL_ROWS);
        const flags = if (r.cell_w_px > 0) passed | SHADER_LAYER_FONT_GRID else passed;
        u.iLayers[n * 3 + 2] = .{ @floatFromInt(r.rows), @floatFromInt(r.cols), @floatFromInt(r.grid_id), @floatFromInt(flags) };
        n += 1;
    }
    u.iLayerCount = @intCast(n);
}

/// A window chain's layer table: the one entry for `grid_id` from the
/// surface's own layer list (what fillLayers gets). Its rect is the window's
/// texture, (0, 0, w, h); its band row is the one fillLayers computes over
/// all of `layers`; LOCAL_ROWS tells the preamble to read iRowOffset in the
/// window's own cells. iRootRows is the window's rows. False, with an empty
/// table, when `grid_id` is not listed or has no cell (no band). Pure.
pub fn fillWindowLayer(u: *zonvie_shader_uniforms, layers: []const zonvie_shader_layer, root_rows: u32, grid_id: i64) bool {
    u.iLayerCount = 0;
    u.iRootRows = 0;
    const r = for (layers) |l| {
        if (l.grid_id == grid_id) break l;
    } else return false;
    if (r.cell_w_px <= 0) return false;
    std.debug.assert(r.grid_id > -(1 << 24) and r.grid_id < (1 << 24));
    var row0: u32 = root_rows;
    for (layers) |o| {
        if (o.cell_w_px > 0 and o.grid_id < r.grid_id) row0 += o.rows;
    }
    const passed = r.flags & ~(SHADER_LAYER_FONT_GRID | SHADER_LAYER_BORDER | SHADER_LAYER_LOCAL_ROWS);
    const flags = passed | SHADER_LAYER_FONT_GRID | SHADER_LAYER_LOCAL_ROWS;
    u.iLayers[0] = .{ 0, 0, r.w_px, r.h_px };
    u.iLayers[1] = .{ r.cell_w_px, r.cell_h_px, @floatFromInt(row0), 0 };
    u.iLayers[2] = .{ @floatFromInt(r.rows), @floatFromInt(r.cols), @floatFromInt(r.grid_id), @floatFromInt(flags) };
    u.iLayerCount = 1;
    u.iRootRows = @intCast(r.rows);
    return true;
}

pub export fn zonvie_shader_fill_window_layer(
    u: *zonvie_shader_uniforms,
    layers: ?[*]const zonvie_shader_layer,
    n: usize,
    root_rows: u32,
    grid_id: i64,
) callconv(.c) bool {
    return fillWindowLayer(u, if (layers) |p| p[0..n] else &.{}, root_rows, grid_id);
}

/// A window chain's cursor: iCurrentCursor / iPreviousCursor in the
/// window's pixels, and whether the cursor was on the window in the last
/// frame drawn. The rects keep their last values while it is elsewhere.
pub const zonvie_window_cursor = extern struct {
    current: [4]f32 = .{ 0, 0, 0, 0 },
    previous: [4]f32 = .{ 0, 0, 0, 0 },
    inside: bool = false,
};

/// This frame's window cursor from the last frame's `prev`. `rect` is the
/// surface's cursor rect (x, y, w, h) in the space `origin` is in, read only
/// while `inside`; the result's rects are `rect` moved by -origin, not
/// clipped to the window. Entering the window sets both rects (no trail from
/// the window the cursor came from); a move of half a pixel or more in any
/// component shifts current into previous, a smaller one (an ease sliding
/// the cursor along) only updates current. Leaving keeps the rects. Pure.
pub fn windowCursorStep(prev: zonvie_window_cursor, inside: bool, rect: [4]f32, origin: [2]f32) zonvie_window_cursor {
    if (!inside) {
        var out = prev;
        out.inside = false;
        return out;
    }
    const local: [4]f32 = .{ rect[0] - origin[0], rect[1] - origin[1], rect[2], rect[3] };
    if (!prev.inside) return .{ .current = local, .previous = local, .inside = true };
    var out: zonvie_window_cursor = .{ .current = local, .previous = prev.previous, .inside = true };
    for (local, prev.current) |a, b| {
        if (@abs(a - b) >= 0.5) {
            out.previous = prev.current;
            break;
        }
    }
    std.debug.assert(out.inside and std.mem.eql(f32, &out.current, &local));
    return out;
}

pub export fn zonvie_shader_window_cursor_step(
    prev: *const zonvie_window_cursor,
    inside: bool,
    x_px: f32,
    y_px: f32,
    w_px: f32,
    h_px: f32,
    origin_x_px: f32,
    origin_y_px: f32,
) callconv(.c) zonvie_window_cursor {
    return windowCursorStep(prev.*, inside, .{ x_px, y_px, w_px, h_px }, .{ origin_x_px, origin_y_px });
}

/// Make the surface block `u` a window chain's: the window (`w_px` x `h_px`)
/// is the whole resolution, its grid starts at the origin, it has no layers
/// and `rows` rows of `cell` cells, and the cursor is `cursor`'s, visible
/// only when the surface's is and `cursor.inside`. Every other field (time,
/// frame, colours, cursor colours and change time) stays the surface's. Pure.
pub fn fillWindowUniforms(u: *zonvie_shader_uniforms, w_px: u32, h_px: u32, cell: [2]f32, rows: u32, cursor: zonvie_window_cursor) void {
    const w: f32 = @floatFromInt(w_px);
    const h: f32 = @floatFromInt(h_px);
    u.iResolution = .{ w, h, 1 };
    u.iWindowOffset = .{ 0, 0 };
    u.iWindowSize = .{ w, h };
    u.iGridOrigin = .{ 0, 0 };
    u.iCellSize = cell;
    u.iCursorCellSize = cell;
    u.iLayerCount = 0;
    u.iRootRows = @intCast(@min(rows, std.math.maxInt(i32)));
    if (!cursor.inside) u.iCursorVisible = 0;
    u.iCurrentCursor = cursor.current;
    u.iPreviousCursor = cursor.previous;
    std.debug.assert(u.iLayerCount == 0 and u.iRootRows >= 0);
}

pub export fn zonvie_shader_fill_window_uniforms(
    u: *zonvie_shader_uniforms,
    w_px: u32,
    h_px: u32,
    cell_w_px: f32,
    cell_h_px: f32,
    rows: u32,
    cursor: *const zonvie_window_cursor,
) callconv(.c) void {
    fillWindowUniforms(u, w_px, h_px, .{ cell_w_px, cell_h_px }, rows, cursor.*);
}

test "windowCursorStep: entering sets both rects in the window's pixels" {
    const c = windowCursorStep(.{ .current = .{ 1, 1, 1, 1 }, .previous = .{ 2, 2, 2, 2 } }, true, .{ 110, 220, 9, 20 }, .{ 100, 200 });
    try std.testing.expect(c.inside);
    try std.testing.expectEqual([4]f32{ 10, 20, 9, 20 }, c.current);
    try std.testing.expectEqual([4]f32{ 10, 20, 9, 20 }, c.previous);
}

test "windowCursorStep: a move of half a pixel or more shifts current into previous" {
    const a = windowCursorStep(.{}, true, .{ 10, 20, 9, 20 }, .{ 0, 0 });
    const b = windowCursorStep(a, true, .{ 19, 20, 9, 20 }, .{ 0, 0 });
    try std.testing.expectEqual([4]f32{ 19, 20, 9, 20 }, b.current);
    try std.testing.expectEqual([4]f32{ 10, 20, 9, 20 }, b.previous);
    // A shape change alone counts as a change.
    const s = windowCursorStep(b, true, .{ 19, 20, 2, 20 }, .{ 0, 0 });
    try std.testing.expectEqual([4]f32{ 19, 20, 9, 20 }, s.previous);
}

test "windowCursorStep: sub-pixel movement keeps previous" {
    const a = windowCursorStep(.{}, true, .{ 10, 20, 9, 20 }, .{ 0, 0 });
    const b = windowCursorStep(.{ .current = .{ 19, 20, 9, 20 }, .previous = a.current, .inside = true }, true, .{ 19.4, 20, 9, 20 }, .{ 0, 0 });
    try std.testing.expectEqual([4]f32{ 19.4, 20, 9, 20 }, b.current);
    try std.testing.expectEqual([4]f32{ 10, 20, 9, 20 }, b.previous);
}

test "windowCursorStep: outside keeps the rects; a rect past the window is not clipped" {
    const a = windowCursorStep(.{}, true, .{ 5, 5, 9, 20 }, .{ 50, 60 });
    try std.testing.expectEqual([4]f32{ -45, -55, 9, 20 }, a.current);
    const out = windowCursorStep(a, false, .{ 999, 999, 1, 1 }, .{ 0, 0 });
    try std.testing.expect(!out.inside);
    try std.testing.expectEqual(a.current, out.current);
    try std.testing.expectEqual(a.previous, out.previous);
    // Coming back is an entry: no trail.
    const back = windowCursorStep(out, true, .{ 70, 80, 9, 20 }, .{ 50, 60 });
    try std.testing.expectEqual(back.current, back.previous);
}

test "fillWindowUniforms: geometry and cursor become the window's, the rest stays" {
    var u: zonvie_shader_uniforms = .{};
    u.iTime = 3.5;
    u.iTimeCursorChange = 2;
    u.iWindowOffset = .{ 7, 8 };
    u.iGridOrigin = .{ 4, 4 };
    u.iLayerCount = 5;
    u.iCursorVisible = 1;
    const cur: zonvie_window_cursor = .{ .current = .{ 1, 2, 3, 4 }, .previous = .{ 5, 6, 7, 8 }, .inside = true };
    fillWindowUniforms(&u, 300, 200, .{ 9, 20 }, 10, cur);
    try std.testing.expectEqual([3]f32{ 300, 200, 1 }, u.iResolution);
    try std.testing.expectEqual([2]f32{ 0, 0 }, u.iWindowOffset);
    try std.testing.expectEqual([2]f32{ 300, 200 }, u.iWindowSize);
    try std.testing.expectEqual([2]f32{ 0, 0 }, u.iGridOrigin);
    try std.testing.expectEqual([2]f32{ 9, 20 }, u.iCellSize);
    try std.testing.expectEqual([2]f32{ 9, 20 }, u.iCursorCellSize);
    try std.testing.expectEqual(@as(i32, 0), u.iLayerCount);
    try std.testing.expectEqual(@as(i32, 10), u.iRootRows);
    try std.testing.expectEqual(@as(i32, 1), u.iCursorVisible);
    try std.testing.expectEqual(cur.current, u.iCurrentCursor);
    try std.testing.expectEqual(cur.previous, u.iPreviousCursor);
    try std.testing.expectEqual(@as(f32, 3.5), u.iTime);
    try std.testing.expectEqual(@as(f32, 2), u.iTimeCursorChange);
    var o = u;
    fillWindowUniforms(&o, 300, 200, .{ 9, 20 }, 10, .{ .inside = false });
    try std.testing.expectEqual(@as(i32, 0), o.iCursorVisible);
}

/// The shader preamble's texture and uniform-block bindings.
pub const shader_binding = shader_compiler.bindings;

pub const zonvie_window_chain_layer = frontend_rules.WindowChainLayer;
pub const zonvie_window_chain_step = frontend_rules.WindowChainStep;
pub const WINDOW_CHAIN_STEP_RUN = frontend_rules.WINDOW_CHAIN_STEP_RUN;
pub const WINDOW_CHAIN_STEP_REDRAW = frontend_rules.WINDOW_CHAIN_STEP_REDRAW;

pub export fn zonvie_shader_window_plan(
    layers: ?[*]const zonvie_window_chain_layer,
    n: usize,
    z_limit: i32,
    out: ?[*]zonvie_window_chain_step,
    cap: usize,
) callconv(.c) usize {
    return frontend_rules.windowChainPlan(
        if (layers) |p| p[0..n] else &.{},
        z_limit,
        if (out) |p| p[0..cap] else &.{},
    );
}

/// frontend_rules.windowChainUnnamedKeyOfGrids; see include/zonvie_frontend.h.
pub export fn zonvie_window_chain_unnamed_key(grid_ids: ?[*]const i64, n: usize) callconv(.c) u64 {
    return frontend_rules.windowChainUnnamedKeyOfGrids(if (grid_ids) |p| p[0..n] else &.{});
}

pub const zonvie_window_chain_candidate = frontend_rules.WindowChainCandidate;
pub const WINDOW_CHAIN_NEED_PONG = frontend_rules.WINDOW_CHAIN_NEED_PONG;
pub const WINDOW_CHAIN_NEED_FEEDBACK = frontend_rules.WINDOW_CHAIN_NEED_FEEDBACK;
pub const WINDOW_CHAIN_NEED_BELOW = frontend_rules.WINDOW_CHAIN_NEED_BELOW;
pub const WINDOW_CHAIN_NEED_CELLS = frontend_rules.WINDOW_CHAIN_NEED_CELLS;
pub const WINDOW_CHAIN_NEED_PASTE_OVER_BELOW = frontend_rules.WINDOW_CHAIN_NEED_PASTE_OVER_BELOW;
pub const WINDOW_CHAIN_CURSOR_DRAW_NATIVE = frontend_rules.WINDOW_CHAIN_CURSOR_DRAW_NATIVE;
pub const WINDOW_CHAIN_CURSOR_TAKEN = frontend_rules.WINDOW_CHAIN_CURSOR_TAKEN;
pub const WINDOW_CHAIN_LIMIT_FLAGGED_LAYERS: u32 = @intFromEnum(frontend_rules.WindowChainLimit.flagged_layers);
pub const WINDOW_CHAIN_LIMIT_STAGE_LAYERS: u32 = @intFromEnum(frontend_rules.WindowChainLimit.stage_layers);
pub const WINDOW_CHAIN_LIMIT_STAGE_STEPS: u32 = @intFromEnum(frontend_rules.WindowChainLimit.stage_steps);
pub const WINDOW_CHAIN_FLAGGED_LAYERS_MAX: usize = frontend_rules.window_chain_flagged_layers_max;
pub const WINDOW_STAGE_LAYERS_MAX: usize = frontend_rules.window_stage_layers_max;
pub const WINDOW_STAGE_STEPS_MAX: usize = frontend_rules.window_stage_steps_max;

/// frontend_rules.windowChainWantIndices; see include/zonvie_frontend.h.
pub export fn zonvie_window_chain_wants(
    layers: ?[*]const zonvie_window_chain_candidate,
    n: usize,
    named_grid_ids: ?[*]const i64,
    named_count: usize,
    out: ?[*]u32,
    cap: usize,
) callconv(.c) usize {
    return frontend_rules.windowChainWantIndices(
        if (layers) |p| p[0..n] else &.{},
        if (named_grid_ids) |p| p[0..named_count] else &.{},
        if (out) |p| p[0..cap] else &.{},
    );
}

/// frontend_rules.windowChainNeeds as WINDOW_CHAIN_NEED_* bits.
pub export fn zonvie_window_chain_needs(
    passes: u32,
    uses_prev_frame: bool,
    uses_below_floats: bool,
    uses_edit_inputs: bool,
    is_float: bool,
    translucent: bool,
    cols: u32,
    rows: u32,
) callconv(.c) u32 {
    return frontend_rules.windowChainNeedBits(frontend_rules.windowChainNeeds(.{
        .passes = passes,
        .uses_prev_frame = uses_prev_frame,
        .uses_below_floats = uses_below_floats,
        .uses_edit_inputs = uses_edit_inputs,
    }, .{ .is_float = is_float, .translucent = translucent }, cols, rows));
}

/// frontend_rules.windowChainCursor as WINDOW_CHAIN_CURSOR_* bits.
pub export fn zonvie_window_chain_cursor(inside: bool, owns_vertices: bool, chain_draws_cursor: bool, surface_chain_draws_cursor: bool) callconv(.c) u32 {
    const d = frontend_rules.windowChainCursor(inside, owns_vertices, chain_draws_cursor, surface_chain_draws_cursor);
    return (if (d.draw_native) WINDOW_CHAIN_CURSOR_DRAW_NATIVE else 0) | (if (d.taken) WINDOW_CHAIN_CURSOR_TAKEN else 0);
}

/// frontend_rules.windowChainLimitNote: the line's length in `buf` (not
/// NUL-terminated), 0 when there is nothing to log or `limit` is unknown.
pub export fn zonvie_window_chain_limit_note(logged: ?*u32, limit: u32, count: usize, buf: ?[*]u8, cap: usize) callconv(.c) usize {
    const state = logged orelse return 0;
    const which = std.enums.fromInt(frontend_rules.WindowChainLimit, limit) orelse return 0;
    const line = frontend_rules.windowChainLimitNote(state, which, count, if (buf) |p| p[0..cap] else &.{}) orelse return 0;
    return line.len;
}

/// The SHADER_LAYER_* a frontend passes for a zonvie_layer: FLOAT for a
/// win_float_pos float only (the msg grid is placed with a zindex but is not
/// one), FOCUSABLE from MOUSE_ENABLED.
pub fn shaderLayerFlags(layer_flags: u32) u32 {
    const float = layer_flags & LAYER_FLOAT != 0 and layer_flags & LAYER_MSG == 0;
    return (if (float) SHADER_LAYER_FLOAT else 0) |
        (if (layer_flags & LAYER_MOUSE_ENABLED != 0) SHADER_LAYER_FOCUSABLE else 0);
}

pub export fn zonvie_shader_layer_flags(layer_flags: u32) callconv(.c) u32 {
    return shaderLayerFlags(layer_flags);
}

test "shaderLayerFlags: the msg grid is not a float, mouse makes focusable" {
    try std.testing.expectEqual(SHADER_LAYER_FLOAT, shaderLayerFlags(LAYER_FLOAT));
    try std.testing.expectEqual(@as(u32, 0), shaderLayerFlags(LAYER_FLOAT | LAYER_MSG));
    try std.testing.expectEqual(SHADER_LAYER_FOCUSABLE, shaderLayerFlags(LAYER_FLOAT | LAYER_MSG | LAYER_MOUSE_ENABLED));
    try std.testing.expectEqual(SHADER_LAYER_FLOAT | SHADER_LAYER_FOCUSABLE, shaderLayerFlags(LAYER_FLOAT | LAYER_MOUSE_ENABLED | LAYER_FOLLOWS_SCROLL));
    try std.testing.expectEqual(@as(u32, 0), shaderLayerFlags(LAYER_FOLLOWS_SCROLL));
}

pub export fn zonvie_shader_fill_layers(
    u: *zonvie_shader_uniforms,
    rects: ?[*]const zonvie_shader_layer,
    n: usize,
    root_rows: u32,
) callconv(.c) void {
    fillLayers(u, if (rects) |p| p[0..n] else &.{}, root_rows);
}

test "fillEditUniforms: row height sizes the cell, styles follow the rects, last edit is gated" {
    var u: zonvie_shader_uniforms = .{};
    u.iCurrentCursor = .{ 0, 0, 2, 20 }; // bar on a 9 x 20 cell
    u.iPreviousCursor = .{ 0, 0, 9, 4 }; // underline
    fillEditUniforms(&u, 9, 20, .{ 9, 20 }, .{ 4, 30 }, 6, false, true);
    try std.testing.expectEqual([2]f32{ 9, 20 }, u.iCellSize);
    try std.testing.expectEqual([2]f32{ 4, 30 }, u.iGridOrigin);
    try std.testing.expectEqual(@as(f32, 6), u.iTimeLastEdit);
    try std.testing.expectEqual(@as(i32, 0), u.iCursorVisible);
    try std.testing.expectEqual(@as(i32, 2), u.iCurrentCursorStyle);
    try std.testing.expectEqual(@as(i32, 3), u.iPreviousCursorStyle);
    // A 9 px tall cursor is a block on a 17 px cell but an underline once
    // 'linespace' makes the row 20 px; the rule must see the row height.
    u.iCurrentCursor = .{ 0, 0, 9, 9 };
    fillEditUniforms(&u, 9, 17, .{ 9, 17 }, .{ 0, 0 }, 6, true, false);
    try std.testing.expectEqual(@as(i32, 0), u.iCurrentCursorStyle);
    try std.testing.expectEqual(@as(f32, 0), u.iTimeLastEdit);
    try std.testing.expectEqual(@as(i32, 1), u.iCursorVisible);
    fillEditUniforms(&u, 9, 20, .{ 9, 20 }, .{ 0, 0 }, 6, true, false);
    try std.testing.expectEqual(@as(i32, 3), u.iCurrentCursorStyle);
    // In a grid with its own font the style is the cursor cell's, while
    // iCellSize stays the surface's: a 2 px cursor is a bar in a 20 px cell.
    u.iCurrentCursor = .{ 0, 0, 2, 40 };
    fillEditUniforms(&u, 3, 20, .{ 20, 40 }, .{ 0, 0 }, 6, true, false);
    try std.testing.expectEqual([2]f32{ 3, 20 }, u.iCellSize);
    try std.testing.expectEqual([2]f32{ 20, 40 }, u.iCursorCellSize);
    try std.testing.expectEqual(@as(i32, 2), u.iCurrentCursorStyle);
    // The previous cursor too: 9 x 4 is a bar in a 20 x 40 cell (an
    // underline in the surface's 3 x 20).
    try std.testing.expectEqual(@as(i32, 2), u.iPreviousCursorStyle);
}

test "fillLayers: font layers get bands in grid-id order, the table runs topmost first over every layer" {
    var u: zonvie_shader_uniforms = .{};
    // No layer in its own font: still listed, on the surface lattice.
    const plain = [_]zonvie_shader_layer{
        .{ .grid_id = 4, .x_px = 0, .y_px = 0, .w_px = 90, .h_px = 40, .cell_w_px = 0, .cell_h_px = 0, .rows = 2, .cols = 10, .z = 1 },
    };
    fillLayers(&u, &plain, 30);
    try std.testing.expectEqual(@as(i32, 1), u.iLayerCount);
    try std.testing.expectEqual(@as(i32, 30), u.iRootRows);
    u.iLayerCount = 0;

    const rects = [_]zonvie_shader_layer{
        // A split under everything, a font split, a float over it, a font float.
        .{ .grid_id = 2, .x_px = 0, .y_px = 0, .w_px = 100, .h_px = 100, .cell_w_px = 0, .cell_h_px = 0, .rows = 5, .cols = 10, .z = 1 },
        .{ .grid_id = 7, .x_px = 100, .y_px = 0, .w_px = 100, .h_px = 100, .cell_w_px = 15, .cell_h_px = 30, .rows = 3, .cols = 6, .z = 2 },
        .{ .grid_id = 9, .x_px = 120, .y_px = 20, .w_px = 40, .h_px = 20, .cell_w_px = 0, .cell_h_px = 0, .rows = 1, .cols = 4, .z = 4 },
        .{ .grid_id = 5, .x_px = 10, .y_px = 10, .w_px = 30, .h_px = 30, .cell_w_px = 5, .cell_h_px = 10, .rows = 3, .cols = 6, .z = 3 },
    };
    fillLayers(&u, &rects, 30);
    try std.testing.expectEqual(@as(i32, 4), u.iLayerCount);
    // Topmost first; grid 2, below every font layer, is listed last.
    try std.testing.expectEqual([4]f32{ 5, 10, 2, 0 }, u.iLayers[11]);
    try std.testing.expectEqual([4]f32{ 120, 20, 40, 20 }, u.iLayers[0]);
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 0 }, u.iLayers[1]);
    try std.testing.expectEqual([4]f32{ 1, 4, 9, 0 }, u.iLayers[2]);
    // Grid 5 sorts first by id: its band starts right after the root's rows.
    try std.testing.expectEqual([4]f32{ 10, 10, 30, 30 }, u.iLayers[3]);
    try std.testing.expectEqual([4]f32{ 5, 10, 30, 0 }, u.iLayers[4]);
    try std.testing.expectEqual([4]f32{ 3, 6, 5, 2 }, u.iLayers[5]);
    try std.testing.expectEqual([4]f32{ 100, 0, 100, 100 }, u.iLayers[6]);
    try std.testing.expectEqual([4]f32{ 15, 30, 33, 0 }, u.iLayers[7]);
    try std.testing.expectEqual([4]f32{ 3, 6, 7, 2 }, u.iLayers[8]);

    // A table filled before is cleared, not merged: the count drops to 1
    // and a plain entry's cell is zeroed over whatever it held.
    u.iLayers[1] = .{ 9, 9, 9, 9 };
    fillLayers(&u, &plain, 30);
    try std.testing.expectEqual(@as(i32, 1), u.iLayerCount);
    fillLayers(&u, &rects, 30);
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 0 }, u.iLayers[1]);

    // Past the cap the topmost are kept; bands still count every font layer.
    var many: [SHADER_LAYERS_MAX + 4]zonvie_shader_layer = undefined;
    for (&many, 0..) |*r, i| r.* = .{ .grid_id = @intCast(i + 2), .x_px = 0, .y_px = 0, .w_px = 1, .h_px = 1, .cell_w_px = 5, .cell_h_px = 10, .rows = 1, .cols = 1, .z = @intCast(i + 1) };
    fillLayers(&u, &many, 30);
    try std.testing.expectEqual(@as(i32, SHADER_LAYERS_MAX), u.iLayerCount);
    try std.testing.expectEqual(@as(f32, 30 + many.len - 1), u.iLayers[1][2]);
}

test "fillWindowLayer: one entry at the origin with the surface-wide band row" {
    const layers = [_]zonvie_shader_layer{
        .{ .grid_id = 5, .x_px = 90, .y_px = 40, .w_px = 90, .h_px = 60, .cell_w_px = 9, .cell_h_px = 20, .rows = 3, .cols = 10, .z = 2 },
        .{ .grid_id = 7, .x_px = 0, .y_px = 0, .w_px = 180, .h_px = 80, .cell_w_px = 9, .cell_h_px = 20, .rows = 4, .cols = 20, .z = 1, .flags = SHADER_LAYER_FOCUSABLE },
    };
    var u: zonvie_shader_uniforms = .{};
    try std.testing.expect(fillWindowLayer(&u, &layers, 30, 7));
    try std.testing.expectEqual(@as(i32, 1), u.iLayerCount);
    try std.testing.expectEqual(@as(i32, 4), u.iRootRows);
    try std.testing.expectEqual([4]f32{ 0, 0, 180, 80 }, u.iLayers[0]);
    // 30 root rows, then grid 5's band of 3: grid 7's band starts at 33.
    try std.testing.expectEqual([4]f32{ 9, 20, 33, 0 }, u.iLayers[1]);
    try std.testing.expectEqual([3]f32{ 4, 20, 7 }, u.iLayers[2][0..3].*);
    const flags: u32 = @intFromFloat(u.iLayers[2][3]);
    try std.testing.expect(flags & SHADER_LAYER_FONT_GRID != 0);
    try std.testing.expect(flags & SHADER_LAYER_LOCAL_ROWS != 0);
    try std.testing.expect(flags & SHADER_LAYER_FOCUSABLE != 0);

    // fillLayers never sets LOCAL_ROWS, even when a caller passes it.
    var passed = layers;
    passed[1].flags |= SHADER_LAYER_LOCAL_ROWS;
    fillLayers(&u, &passed, 30);
    for (0..@intCast(u.iLayerCount)) |i| {
        const f: u32 = @intFromFloat(u.iLayers[i * 3 + 2][3]);
        try std.testing.expectEqual(@as(u32, 0), f & SHADER_LAYER_LOCAL_ROWS);
    }
}

test "fillWindowLayer: a grid that is absent or has no cell gives an empty table" {
    const layers = [_]zonvie_shader_layer{
        .{ .grid_id = 5, .x_px = 90, .y_px = 40, .w_px = 90, .h_px = 60, .cell_w_px = 0, .cell_h_px = 0, .rows = 3, .cols = 10, .z = 2 },
        .{ .grid_id = 7, .x_px = 0, .y_px = 0, .w_px = 180, .h_px = 80, .cell_w_px = 9, .cell_h_px = 20, .rows = 4, .cols = 20, .z = 1 },
    };
    var u: zonvie_shader_uniforms = .{};
    u.iLayerCount = 3;
    u.iRootRows = 9;
    // Grid 5 is listed but on the lattice (no cell).
    try std.testing.expect(!fillWindowLayer(&u, &layers, 30, 5));
    try std.testing.expectEqual(@as(i32, 0), u.iLayerCount);
    try std.testing.expectEqual(@as(i32, 0), u.iRootRows);
    u.iLayerCount = 3;
    u.iRootRows = 9;
    try std.testing.expect(!fillWindowLayer(&u, &layers, 30, 11));
    try std.testing.expectEqual(@as(i32, 0), u.iLayerCount);
    try std.testing.expectEqual(@as(i32, 0), u.iRootRows);
    try std.testing.expect(!fillWindowLayer(&u, &.{}, 30, 7));
    try std.testing.expectEqual(@as(i32, 0), u.iLayerCount);
}

/// Result of a shader compile. Owns an internal allocation; the caller must
/// invoke zonvie_shader_result_destroy exactly once to release it.
pub const zonvie_shader_result = extern struct {
    /// Null-terminated compiled source; NULL on failure.
    data: ?[*:0]const u8 = null,
    /// Length of data, excluding the null terminator.
    data_len: usize = 0,
    /// Null-terminated error message; NULL on success.
    error_msg: ?[*:0]const u8 = null,
    /// Opaque pointer used by zonvie_shader_result_destroy.
    internal: ?*anyopaque = null,
};

const ShaderResultHandle = struct {
    alloc: std.mem.Allocator,
    data: ?[:0]u8,
    error_msg: ?[:0]u8,
};

fn buildShaderError(comptime msg: []const u8) zonvie_shader_result {
    const gpa = std.heap.page_allocator;
    const handle = gpa.create(ShaderResultHandle) catch {
        return .{};
    };
    handle.* = .{
        .alloc = gpa,
        .data = null,
        .error_msg = gpa.dupeZ(u8, msg) catch null,
    };
    return .{
        .data = null,
        .data_len = 0,
        .error_msg = if (handle.error_msg) |s| s.ptr else null,
        .internal = @ptrCast(handle),
    };
}

fn buildShaderSuccess(alloc: std.mem.Allocator, compiled: []u8) zonvie_shader_result {
    const handle = alloc.create(ShaderResultHandle) catch {
        alloc.free(compiled);
        return buildShaderError("out of memory");
    };
    // Null-terminate for C consumers.
    const data_z = alloc.allocSentinel(u8, compiled.len, 0) catch {
        alloc.free(compiled);
        alloc.destroy(handle);
        return buildShaderError("out of memory");
    };
    @memcpy(data_z, compiled);
    alloc.free(compiled);
    handle.* = .{
        .alloc = alloc,
        .data = data_z,
        .error_msg = null,
    };
    return .{
        .data = data_z.ptr,
        .data_len = data_z.len,
        .error_msg = null,
        .internal = @ptrCast(handle),
    };
}

/// Compile a GLSL fragment shader (Shadertoy/Ghostty style) to the target
/// shading language. The returned result owns its buffers; pass it to
/// zonvie_shader_result_destroy to release them.
pub export fn zonvie_shader_compile_glsl(
    glsl_source: ?[*]const u8,
    glsl_len: usize,
    target: zonvie_shader_target,
) callconv(.c) zonvie_shader_result {
    return zonvie_shader_compile_glsl_ex(glsl_source, glsl_len, target, 0, 32);
}

/// zonvie_shader_compile_glsl for a chain owning bits
/// [hl_shift, hl_shift + hl_count) of the cell group mask.
pub export fn zonvie_shader_compile_glsl_ex(
    glsl_source: ?[*]const u8,
    glsl_len: usize,
    target: zonvie_shader_target,
    hl_shift: u8,
    hl_count: u8,
) callconv(.c) zonvie_shader_result {
    if (glsl_source == null or glsl_len == 0) {
        return buildShaderError("empty shader source");
    }
    if (hl_shift >= 32 or @as(u32, hl_shift) + hl_count > 32) {
        return buildShaderError("highlight bit range out of 32 bits");
    }
    const src: []const u8 = glsl_source.?[0..glsl_len];
    const gpa = std.heap.page_allocator;
    const t: shader_compiler.Target = switch (target) {
        .msl => .msl,
        .hlsl => .hlsl,
        .glsl => .glsl,
        _ => return buildShaderError("unknown shader target"),
    };
    const compiled = shader_compiler.compileGlslToTargetEx(gpa, src, t, hl_shift, hl_count) catch |err| {
        return switch (err) {
            error.EmptySource => buildShaderError("empty shader source"),
            error.ParseFailed => buildShaderError("GLSL parse failed"),
            error.LinkFailed => buildShaderError("GLSL link failed"),
            error.SpirvGenFailed => buildShaderError("SPIR-V generation failed"),
            error.CrossCompileFailed => buildShaderError("SPIR-V cross-compile failed"),
            error.OutOfMemory => buildShaderError("out of memory"),
        };
    };
    return buildShaderSuccess(gpa, compiled);
}

/// Release the internal allocation held by a result. Safe to call on a
/// default-initialized / already-destroyed result; the function is a no-op
/// when internal is NULL.
pub export fn zonvie_shader_result_destroy(result: ?*zonvie_shader_result) callconv(.c) void {
    const r = result orelse return;
    const internal = r.internal orelse return;
    const handle: *ShaderResultHandle = @ptrCast(@alignCast(internal));
    if (handle.data) |d| handle.alloc.free(d);
    if (handle.error_msg) |e| handle.alloc.free(e);
    handle.alloc.destroy(handle);
    r.internal = null;
    r.data = null;
    r.data_len = 0;
    r.error_msg = null;
}

test "the exported route API reports every view as its matching ABI view" {
    // This is the only conversion site reachable with every view: the two
    // msg_show sites are called from one arm that only ever holds mini,
    // confirm and notification, and the status site early-returns on none.
    // Without this, the split and none arms are dead in every test and a
    // shared helper could get them wrong unnoticed.
    const p = zonvie_core_create(null, 0, null) orelse return error.OutOfMemory;
    defer zonvie_core_destroy(p);

    // "confirm" and the interactive-prompt kinds are pinned to their own views
    // upstream of the user routes, so the kinds here are deliberately inert.
    var routes = [_]config.MsgRoute{
        .{ .filter = .{ .kinds = &.{"k_mini"} }, .view = .mini },
        .{ .filter = .{ .kinds = &.{"k_float"} }, .view = .ext_float },
        .{ .filter = .{ .kinds = &.{"k_conf"} }, .view = .confirm },
        .{ .filter = .{ .kinds = &.{"k_split"} }, .view = .split },
        .{ .filter = .{ .kinds = &.{"k_none"} }, .view = .none },
        .{ .filter = .{ .kinds = &.{"k_notify"} }, .view = .notification },
    };
    asBox(p).msg_config.messages.routes = &routes;

    const cases = [_]struct { kind: [*:0]const u8, expect: zonvie_msg_view_type }{
        .{ .kind = "k_mini", .expect = .mini },
        .{ .kind = "k_float", .expect = .ext_float },
        .{ .kind = "k_conf", .expect = .confirm },
        .{ .kind = "k_split", .expect = .split },
        .{ .kind = "k_none", .expect = .none },
        .{ .kind = "k_notify", .expect = .notification },
    };
    for (cases) |case| {
        const result = zonvie_core_route_message(p, .msg_show, case.kind, 1);
        try std.testing.expectEqualStrings(@tagName(case.expect), @tagName(result.view));
    }
}

test "an out-of-range C enum value routes to the default view and fails shader compilation" {
    const p = zonvie_core_create(null, 0, null) orelse return error.OutOfMemory;
    defer zonvie_core_destroy(p);
    const routed = zonvie_core_route_message(p, @enumFromInt(99), "k", 1);
    try std.testing.expectEqual(zonvie_msg_view_type.ext_float, routed.view);
    try std.testing.expectEqual(@as(f32, 4.0), routed.timeout);

    const src = "void main() {}";
    var result = zonvie_shader_compile_glsl(src.ptr, src.len, @enumFromInt(99));
    defer zonvie_shader_result_destroy(&result);
    try std.testing.expect(result.data == null);
    try std.testing.expectEqualStrings("unknown shader target", std.mem.span(result.error_msg.?));
}

test "the null-handle config values match what a default config would build" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const built = buildConfigValues(arena.allocator(), &cfg_defaults);
    const declared: zonvie_config_values = .{};

    inline for (@typeInfo(zonvie_config_values).@"struct".fields) |f| {
        // font_family is the one field the null path cannot reproduce: the
        // candidate list is formatted into allocated memory, and there is no
        // allocator to format it into when the handle is NULL.
        if (comptime std.mem.eql(u8, f.name, "font_family")) continue;

        const built_v = @field(built, f.name);
        const declared_v = @field(declared, f.name);
        switch (@typeInfo(f.type)) {
            .pointer => try std.testing.expectEqualStrings(std.mem.span(built_v), std.mem.span(declared_v)),
            .optional => {
                try std.testing.expectEqual(built_v == null, declared_v == null);
                if (built_v != null) {
                    try std.testing.expectEqualStrings(std.mem.span(built_v.?), std.mem.span(declared_v.?));
                }
            },
            else => try std.testing.expectEqual(built_v, declared_v),
        }
    }
}

test "special keys are the ones the core names, on either platform's key codes" {
    try std.testing.expect(zonvie_core_key_is_special(0x7B)); // macOS Left
    try std.testing.expect(zonvie_core_key_is_special(0x60)); // macOS F5
    try std.testing.expect(!zonvie_core_key_is_special(0x00)); // macOS A
    try std.testing.expect(zonvie_core_key_is_special(0x10000 | 0x25)); // VK_LEFT
    try std.testing.expect(zonvie_core_key_is_special(0x10000 | 0x2D)); // VK_INSERT
    try std.testing.expect(!zonvie_core_key_is_special(0x10000 | 0x41)); // 'A'
}

/// zonvie_callback_error_code.
pub const CallbackErrorCode = enum(u32) {
    oom = 1,
    glyph_rasterize = 2,
    atlas_full = 3,
    shape_failed = 4,
};

test "fill_layers: grid id and flags land in the third vec4" {
    var u: zonvie_shader_uniforms = .{};
    const layers = [_]zonvie_shader_layer{
        .{ .grid_id = 7, .x_px = 0, .y_px = 0, .w_px = 10, .h_px = 10, .cell_w_px = 5, .cell_h_px = 10, .rows = 1, .cols = 2, .z = 1, .flags = SHADER_LAYER_FLOAT },
    };
    fillLayers(&u, &layers, 30);
    try std.testing.expectEqual(@as(i32, 1), u.iLayerCount);
    try std.testing.expectEqual(@as(f32, 7.0), u.iLayers[2][2]);
    // FONT_GRID is derived from the cell, so the caller's FLOAT is kept and it is added.
    try std.testing.expectEqual(@as(f32, 3.0), u.iLayers[2][3]);
}

test "fill_layers: more than 16 layers keeps the 16 topmost" {
    var u: zonvie_shader_uniforms = .{};
    var many: [20]zonvie_shader_layer = undefined;
    for (&many, 0..) |*r, i| r.* = .{ .grid_id = @intCast(i + 2), .x_px = 0, .y_px = 0, .w_px = 1, .h_px = 1, .cell_w_px = 5, .cell_h_px = 10, .rows = 1, .cols = 1, .z = @intCast(i + 1), .flags = 0 };
    fillLayers(&u, &many, 30);
    try std.testing.expectEqual(@as(i32, 16), u.iLayerCount);
    // Entry 0 is the highest z, grid id 21.
    try std.testing.expectEqual(@as(f32, 21.0), u.iLayers[2][2]);
}

test "fillLayers lists floats with no font grid" {
    var u: zonvie_shader_uniforms = .{};
    const layers = [_]zonvie_shader_layer{
        .{ .grid_id = 4, .x_px = 0, .y_px = 0, .w_px = 90, .h_px = 40, .cell_w_px = 0, .cell_h_px = 0, .rows = 2, .cols = 10, .z = 50, .flags = SHADER_LAYER_FLOAT },
        .{ .grid_id = 6, .x_px = 10, .y_px = 10, .w_px = 30, .h_px = 20, .cell_w_px = 0, .cell_h_px = 0, .rows = 1, .cols = 3, .z = 60, .flags = SHADER_LAYER_FLOAT },
    };
    fillLayers(&u, &layers, 30);
    try std.testing.expectEqual(@as(i32, 2), u.iLayerCount);
    try std.testing.expectEqual(@as(i32, 30), u.iRootRows);
    try std.testing.expectEqual([4]f32{ 1, 3, 6, 1 }, u.iLayers[2]);
    try std.testing.expectEqual([4]f32{ 2, 10, 4, 1 }, u.iLayers[5]);
}

test "fillLayers caps at 16 topmost" {
    var u: zonvie_shader_uniforms = .{};
    var many: [20]zonvie_shader_layer = undefined;
    for (&many, 0..) |*r, i| r.* = .{ .grid_id = @intCast(i + 2), .x_px = 0, .y_px = 0, .w_px = 1, .h_px = 1, .cell_w_px = 0, .cell_h_px = 0, .rows = 1, .cols = 1, .z = @intCast(i + 1), .flags = SHADER_LAYER_FLOAT };
    fillLayers(&u, &many, 30);
    try std.testing.expectEqual(@as(i32, 16), u.iLayerCount);
    // Entry 0 is grid 21 (topmost), entry 15 the 16th from the top, grid 6.
    try std.testing.expectEqual(@as(f32, 21.0), u.iLayers[2][2]);
    try std.testing.expectEqual(@as(f32, 6.0), u.iLayers[15 * 3 + 2][2]);
}

test "fillLayers mixes font grids and floats" {
    var u: zonvie_shader_uniforms = .{};
    const layers = [_]zonvie_shader_layer{
        .{ .grid_id = 3, .x_px = 0, .y_px = 0, .w_px = 100, .h_px = 100, .cell_w_px = 10, .cell_h_px = 20, .rows = 5, .cols = 10, .z = 1 },
        .{ .grid_id = 8, .x_px = 20, .y_px = 20, .w_px = 40, .h_px = 20, .cell_w_px = 0, .cell_h_px = 0, .rows = 1, .cols = 4, .z = 2, .flags = SHADER_LAYER_FLOAT },
    };
    fillLayers(&u, &layers, 30);
    try std.testing.expectEqual(@as(i32, 2), u.iLayerCount);
    try std.testing.expectEqual([4]f32{ 1, 4, 8, 1 }, u.iLayers[2]);
    try std.testing.expectEqual([4]f32{ 10, 20, 30, 0 }, u.iLayers[4]);
    try std.testing.expectEqual([4]f32{ 5, 10, 3, 2 }, u.iLayers[5]);
}

test "fillLayers FOCUSABLE follows mouse_enabled" {
    var u: zonvie_shader_uniforms = .{};
    const layers = [_]zonvie_shader_layer{
        .{ .grid_id = 4, .x_px = 0, .y_px = 0, .w_px = 10, .h_px = 10, .cell_w_px = 0, .cell_h_px = 0, .rows = 1, .cols = 1, .z = 1, .flags = SHADER_LAYER_FLOAT | SHADER_LAYER_FOCUSABLE },
        .{ .grid_id = 5, .x_px = 0, .y_px = 0, .w_px = 10, .h_px = 10, .cell_w_px = 0, .cell_h_px = 0, .rows = 1, .cols = 1, .z = 2, .flags = SHADER_LAYER_FLOAT },
    };
    fillLayers(&u, &layers, 30);
    try std.testing.expectEqual(@as(f32, 1.0), u.iLayers[2][3]);
    try std.testing.expectEqual(@as(f32, 5.0), u.iLayers[5][3]);
    // BORDER is reserved: never set even if a caller passes it.
    const bordered = [_]zonvie_shader_layer{
        .{ .grid_id = 4, .x_px = 0, .y_px = 0, .w_px = 10, .h_px = 10, .cell_w_px = 0, .cell_h_px = 0, .rows = 1, .cols = 1, .z = 1, .flags = SHADER_LAYER_BORDER },
    };
    fillLayers(&u, &bordered, 30);
    try std.testing.expectEqual(@as(f32, 0.0), u.iLayers[2][3]);
}

test "fill_layers: a special grid's negative id reads back exactly" {
    var u: zonvie_shader_uniforms = .{};
    const layers = [_]zonvie_shader_layer{
        .{ .grid_id = -100, .x_px = 0, .y_px = 0, .w_px = 10, .h_px = 10, .cell_w_px = 5, .cell_h_px = 10, .rows = 1, .cols = 2, .z = 1 },
    };
    fillLayers(&u, &layers, 30);
    try std.testing.expectEqual(@as(i32, 1), u.iLayerCount);
    try std.testing.expectEqual(@as(f32, -100.0), u.iLayers[2][2]);
}

/// The alpha a `PopupmenuColors` background asks a frontend's own fill for:
/// 1 - blend/100, from the blend percentage in its top byte.
pub fn popupmenuBgAlpha(bg: u32) f32 {
    return 1.0 - @as(f32, @floatFromInt(@min(bg >> 24, 100))) / 100.0;
}

test "popupmenuBgAlpha reads the blend in a popupmenu background's top byte" {
    try std.testing.expectEqual(@as(f32, 1.0), popupmenuBgAlpha(0x402050));
    try std.testing.expectApproxEqAbs(@as(f32, 0.7), popupmenuBgAlpha(0x402050 | (30 << 24)), 0.0001);
    try std.testing.expectEqual(@as(f32, 0.0), popupmenuBgAlpha(0x402050 | (100 << 24)));
    try std.testing.expectEqual(@as(f32, 0.0), popupmenuBgAlpha(0xFF402050));
}
