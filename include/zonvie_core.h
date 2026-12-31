#pragma once
#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

// If you later build a DLL on Windows, you can switch this to dllexport/import.
#ifndef ZONVIE_API
#  define ZONVIE_API
#endif

typedef struct zonvie_core zonvie_core;

typedef struct zonvie_glyph_entry {
    float uv_min[2];
    float uv_max[2];
    float bbox_origin_px[2];
    float bbox_size_px[2];
    float advance_px;
    float ascent_px;             /* baseline offset from the cell top; see zonvie_glyph_bitmap */
    float descent_px;
    uint32_t bytes_per_pixel;    /* 1=grayscale, 3=ClearType RGB, 4=RGBA color (emoji) */
} zonvie_glyph_entry;

/* Phase 2: Core-managed atlas - bitmap descriptor returned by frontend rasterizer.
   The pixels pointer is valid until the next on_rasterize_glyph call on the same
   font handle, or until a font change. Core calls on_atlas_upload immediately
   after on_rasterize_glyph, so the pointer is always valid during upload. */
typedef struct zonvie_glyph_bitmap {
    const uint8_t* pixels;      /* rasterized bitmap data */
    uint32_t width;              /* bitmap width in pixels (0 = whitespace) */
    uint32_t height;             /* bitmap height in pixels */
    int32_t  pitch;              /* bytes per row (may differ from width) */
    int32_t  bearing_x;          /* horizontal bearing: pen to left edge (pixels) */
    int32_t  bearing_y;          /* vertical bearing: baseline to top edge (pixels, positive=up) */
    int32_t  advance_26_6;       /* horizontal advance in 26.6 fixed-point */
    float    ascent_px;          /* baseline offset in pixels from the cell top: the core
                                    places the text baseline at row_top + top_pad + ascent_px.
                                    Need not equal the font's nominal ascent — the frontend may
                                    re-balance it so ascent + descent fits the cell height
                                    (macOS centres the ink box; Windows sends DWrite's ascent). */
    float    descent_px;         /* font descent in pixels, as a distance below the baseline:
                                    the core reads its absolute value, so either sign is
                                    accepted. With ascent_px it gives the text line a glyph
                                    is resampled about when the core fits it into its cells
                                    (see on_atlas_upload); it does not place the baseline. */
    uint32_t bytes_per_pixel;    /* 1=grayscale (R8), 3=ClearType RGB, 4=RGBA */
} zonvie_glyph_bitmap;

/* Phase 2: Rasterize a glyph without packing or uploading.
   Frontend fills out_bitmap with bitmap data and metrics.
   Returns 1 on success, 0 on failure. */
typedef int (*zonvie_rasterize_glyph_fn)(
    void* ctx,
    uint32_t scalar,
    uint32_t style_flags,        /* ZONVIE_STYLE_BOLD | ZONVIE_STYLE_ITALIC */
    zonvie_glyph_bitmap* out_bitmap
);

/* Phase 2: Upload a glyph bitmap to the atlas texture at specified coordinates.
   The core fits a glyph's ink horizontally into the cells Neovim gave its
   character. It does so for a non-ASCII character, by its base scalar: a
   shaped glyph when it alone draws one scalar, and whatever the scalar
   rasterizer returns for a cell (an emoji sequence or a fallback cluster
   included). ASCII, glyphs that join their neighbours (box drawing,
   Powerline, cursive scripts) and shaped multi-scalar clusters (ligatures,
   a base composed with its marks) are uploaded as rasterized. A
   private-use icon in one cell may also use the cell after it when that
   cell holds a space. So the bitmap passed here is one of:
     - the one the most recent rasterize callback returned, unchanged;
     - that bitmap's pixels with only bearing_x changed (ink moved in);
     - a core-owned copy area-resampled down to the cells' width, with the
       rasterizer's bytes_per_pixel, rows stored top first, a positive
       tightly packed pitch, and its own width, height and bearings.
   advance_26_6, ascent_px and descent_px are the rasterizer's in every case.
   The pixels are valid only during this call. The frontend reads only this
   bitmap, never its own rasterizer state.
   Frontend must upload the glyph pixels at (dest_x, dest_y) with size (width x height).
   An upload that does not land must be reported by calling
   zonvie_core_abort_flush from inside this callback; the core then does not
   cache the glyph and the flush is retried. Returning normally means the
   pixels are in the atlas. */
typedef void (*zonvie_atlas_upload_fn)(
    void* ctx,
    uint32_t dest_x,
    uint32_t dest_y,
    uint32_t width,
    uint32_t height,
    const zonvie_glyph_bitmap* bitmap
);

/* Phase 2: Create or recreate the atlas texture at the given dimensions.
   Called once at init (lazily) and whenever the atlas is full.
   Frontend should destroy any existing atlas texture and create a new one,
   cleared to zero (for padding). */
typedef void (*zonvie_atlas_create_fn)(
    void* ctx,
    uint32_t atlas_w,
    uint32_t atlas_h
);

typedef int (*zonvie_atlas_ensure_glyph_fn)(
    void* ctx,
    uint32_t scalar,
    zonvie_glyph_entry* out_entry
);

/* Style flags for font variant selection */
#define ZONVIE_STYLE_BOLD   (1u << 0)
#define ZONVIE_STYLE_ITALIC (1u << 1)

/* Text-run shaping: shape multiple scalars into glyphs with positions.
   Frontend performs platform-specific shaping (HarfBuzz on macOS, DWrite on Windows).
   Returns actual glyph count. If > out_cap, caller should retry with larger buffers.
   out_clusters[i] = index of first input scalar that produced glyph i (HarfBuzz convention).
   The core checks every result and relies on these rules:
   - 0 means "not shaped": the run is drawn one glyph per scalar.
   - out_clusters[0] == 0, out_clusters is non-decreasing, and every entry is
     < scalar_count; a result breaking any of these is drawn as for 0.
   - When the core retries with out_cap equal to the count first returned, the
     second call returns no more than that; a larger count ends the session
     (a contract violation, not a recoverable state).
   Both rejections are reported through on_callback_error
   (ZONVIE_CALLBACK_ERROR_SHAPE_FAILED). */
typedef size_t (*zonvie_shape_text_run_fn)(
    void* ctx,
    const uint32_t* scalars, size_t scalar_count,
    uint32_t style_flags,
    uint32_t* out_glyph_ids, uint32_t* out_clusters,
    int32_t* out_x_advance, int32_t* out_x_offset, int32_t* out_y_offset,
    size_t out_cap
);

/* Rasterize a glyph by its glyph ID (post-shaping, skips scalar→glyph_id lookup).
   Returns 1 on success, 0 on failure. */
typedef int (*zonvie_rasterize_glyph_by_id_fn)(
    void* ctx, uint32_t glyph_id, uint32_t style_flags,
    zonvie_glyph_bitmap* out_bitmap
);

/* Per-grid fonts. font_id 0 is the global font and is never loaded or
   released through these. `utf8` is the same "<name>\t<size>[\t<features>]"
   candidate list (newline-separated) on_guifont receives; empty means "the
   current global font". The size is multiplied by `scale`. The frontend
   loads the face synchronously, writes the cell width and the row height
   ('linespace' included, the unit it passes to zonvie_core_update_layout_px
   as cell_h_px), and returns 1; 0 means the load failed. Called on the core
   thread with grid_mu held, like every IMMEDIATE callback: a lock it takes
   must never be held by a thread that waits for grid_mu. */
typedef int (*zonvie_on_font_slot_load_fn)(
    void* ctx, uint32_t font_id, const char* utf8, size_t len, float scale,
    uint32_t* out_cell_w_px, uint32_t* out_cell_h_px);
typedef void (*zonvie_on_font_slot_release_fn)(void* ctx, uint32_t font_id);
/* A grid's font changed. font_id 0 means it is back on the global font, and
   extent_* are then 0. Otherwise extent_* is the pixel box the layer is
   clipped to and framed by (its frame in resize mode, rows x cell in a
   view mode), 0 only for a grid with no rows or columns; a frontend sizes
   the grid's layer from it, not from rows x cell. IMMEDIATE class: core
   thread, grid_mu held. Unlike other IMMEDIATE callbacks it is not applied
   on the spot: the frontend stages it and makes it visible at the next
   flush end that commits, together with the rows that flush drew, since the
   grid's committed rows were laid out in the previous font. It may arrive
   inside or outside a flush; an aborted flush keeps the staged value for
   the next commit, and the core does not resend it. on_grid_destroy drops
   a grid's staged and visible font at once. */
typedef void (*zonvie_on_grid_font_fn)(
    void* ctx, int64_t grid_id, uint32_t font_id,
    uint32_t cell_w_px, uint32_t cell_h_px,
    uint32_t extent_w_px, uint32_t extent_h_px);
/* font_id-taking variants of on_shape_text_run, on_rasterize_glyph and
   on_rasterize_glyph_by_id. Called only with font_id != 0. */
typedef size_t (*zonvie_shape_text_run_ex_fn)(
    void* ctx, uint32_t font_id,
    const uint32_t* scalars, size_t scalar_count,
    uint32_t style_flags,
    uint32_t* out_glyph_ids, uint32_t* out_clusters,
    int32_t* out_x_advance, int32_t* out_x_offset, int32_t* out_y_offset,
    size_t out_cap);
typedef int (*zonvie_rasterize_glyph_ex_fn)(
    void* ctx, uint32_t font_id, uint32_t scalar, uint32_t style_flags,
    zonvie_glyph_bitmap* out_bitmap);
typedef int (*zonvie_rasterize_glyph_by_id_ex_fn)(
    void* ctx, uint32_t font_id, uint32_t glyph_id, uint32_t style_flags,
    zonvie_glyph_bitmap* out_bitmap);

/* ASCII fast path: retrieve pre-computed shaping tables for a style variant.
   Frontend fills out_glyph_ids[128], out_x_advances[128], out_lig_triggers[128]
   from its HarfBuzz font handle for the given style.
   Returns 1 on success, 0 on failure. Called lazily by core after font change. */
typedef int (*zonvie_get_ascii_table_fn)(
    void* ctx,
    uint32_t style_flags,
    uint32_t* out_glyph_ids,    /* [128] codepoint -> glyph_id */
    int32_t* out_x_advances,    /* [128] codepoint -> x_advance (26.6 fixed-point) */
    uint8_t* out_lig_triggers   /* [128] 1=participates in GSUB substitution */
);

/* Styled glyph lookup (preferred when present) */
typedef int (*zonvie_atlas_ensure_glyph_styled_fn)(
    void* ctx,
    uint32_t scalar,
    uint32_t style_flags,  /* ZONVIE_STYLE_BOLD | ZONVIE_STYLE_ITALIC */
    zonvie_glyph_entry* out_entry
);

/* Decoration flags for zonvie_vertex.deco_flags */
#define ZONVIE_DECO_UNDERCURL     (1u << 0)
#define ZONVIE_DECO_UNDERLINE     (1u << 1)
#define ZONVIE_DECO_UNDERDOUBLE   (1u << 2)
#define ZONVIE_DECO_UNDERDOTTED   (1u << 3)
#define ZONVIE_DECO_UNDERDASHED   (1u << 4)
#define ZONVIE_DECO_STRIKETHROUGH (1u << 5)
#define ZONVIE_DECO_CURSOR        (1u << 6)  /* Marker for cursor vertices (not a decoration) */
#define ZONVIE_DECO_SCROLLABLE    (1u << 7)  /* Vertex is in scrollable content area (not margin) */
#define ZONVIE_DECO_OVERLINE      (1u << 8)
#define ZONVIE_DECO_GLOW          (1u << 9)  /* Neon glow halo around glyph */
#define ZONVIE_DECO_COLOR_EMOJI   (1u << 10) /* Color glyph (emoji): sample RGBA, not coverage */
/* Solid-color quad that is foreground text, not background: block elements
   (U+2580..U+259F and friends) the core fills geometrically instead of
   rasterizing. Without it a frontend cannot tell them from a background
   cell, and fades them to the window's background alpha under blur while
   the atlas glyphs beside them stay opaque. */
#define ZONVIE_DECO_SOLID_GLYPH   (1u << 11)
/* Box-drawing glyph (U+2500..U+257F) on the default grid (grid 1): window
   separators under ext_multigrid. A frontend may fade these where the grid
   runs under window chrome; any other use may ignore the bit. */
#define ZONVIE_DECO_SEPARATOR     (1u << 12)
/* Background quad of a float layer whose highlight has a blend ('winblend',
   'pumblend', or a blend= attribute). color[3] is 1 - blend/100 and the rgb
   is the highlight's own background, not mixed with the default background.
   A consumer composites it over the pixels beneath, once per repaint of
   those pixels: blending it again over its own earlier result darkens it.
   Never set on a surface root or a split: nothing lies beneath those, so
   their backgrounds stay the pre-mixed opaque colour. A quad without this
   bit keeps the meaning color[3] always had (the default background's
   window opacity), which a consumer may ignore. */
#define ZONVIE_DECO_BLEND_BG      (1u << 13)

typedef struct __attribute__((aligned(16))) zonvie_vertex {
    /* Grid-local pixels: the origin is the top-left of the grid this vertex
       belongs to and +y points down. The frontend converts to clip space with
       its own layer transform (scale 2/extent, -2/extent; offset -1, +1),
       where extent is cols*cell_w_px by rows*cell_h_px. Frontend-authored
       chrome may still be submitted in clip space under an identity layer
       transform. */
    float position[2];
    float texCoord[2];
    float color[4] __attribute__((aligned(16)));  /* 16-byte aligned to match Swift simd_float4 */
    int64_t grid_id;  /* grid the vertex belongs to: 1 = global grid, >1 = a Neovim
                         window grid, ZONVIE_GRID_ID_* (negative) = core-owned grid */
    uint32_t deco_flags;  /* ZONVIE_DECO_* flags for decoration type */
    float deco_phase;     /* phase offset for undercurl (cell column position) */
} zonvie_vertex;

/* Which layer an on_vertices_row callback carries */
enum {
    ZONVIE_VERT_UPDATE_MAIN   = 1u << 0,
    ZONVIE_VERT_UPDATE_CURSOR = 1u << 1,
};

typedef void (*zonvie_on_vertices_row_fn)(
    void* ctx,
    int64_t grid_id,          // any grid placed on a surface: the root (1 or an
                              // external root), a split or float layer, or a
                              // core-owned ZONVIE_GRID_ID_* grid; see on_surface_layout
    uint32_t row_start,       // inclusive
    uint32_t row_count,       // number of rows: 0 (zero-cell transition or
                              // cursor clear) or 1; the core never sends more
    const zonvie_vertex* verts,
    size_t vert_count,
    uint32_t flags,           // exactly one of ZONVIE_VERT_UPDATE_MAIN /
                              // ZONVIE_VERT_UPDATE_CURSOR is set
    uint32_t total_rows,      // current grid total rows (for resize detection)
    uint32_t total_cols       // current grid total cols
);

/* on_vertices_row layers are independent. Exactly one of MAIN and CURSOR is
   set per callback; both set, or neither, never occurs, and a consumer may
   assert it. row_count is 0 or 1.
   - When MAIN is not set, existing row contents must be retained.
   - CURSOR set carries the complete cursor layer for that grid; vert_count=0
     clears it. A cursor-only callback must not replace row contents.
     Updates for different grids have no ordering guarantee. Consumers that
     merge grid cursors into one surface overlay must track its owning grid:
     clearing a different grid must not clear the current owner's cursor.
   - A row or cursor layer may arrive more than once within one flush
     bracket (an atlas reset restarts the emission); the last send wins.
   - verts is valid only for the duration of the call: the core reuses the
     buffer for the next send. Copy what you keep before returning; "apply on
     commit" applies to that copy.
   A MAIN callback with row_count=0, verts=NULL, and vert_count=0 publishes
   a layout-only zero-cell transition. total_rows/total_cols are authoritative,
   and at least one is zero. It clears the logical MAIN surface without
   treating a nonexistent row as row content. Only grid 1 receives it: a
   sub-grid (external window root or placed layer) at a zero-cell shape gets
   no on_vertices_row; its rows keep their last contents until the grid is
   resized, hidden or closed. Neovim never gives a window grid a zero-cell
   shape. */

/* Grid row-shift notification.
   Fired once per grid per flush batch when that grid's rows can be carried by
   shifting them. The core then sends ONLY the rows the shift vacated through
   on_vertices_row, so the consumer MUST apply the shift: rows_delta may be any
   value up to half the region's height (same-region scrolls in one batch are
   summed), and a consumer that cannot apply it must request a full resend
   (zonvie_core_force_resend_locked: this callback runs with grid_mu held)
   rather than ignore the call.
   The region is always full width; a partial-width scroll, two different
   regions in one batch, or a shift past half the region is refused here and
   the grid is regenerated instead.
   Grid 1 never gets a shift: a scroll on it regenerates every row of the
   region. Under ext_multigrid Neovim scrolls window and message content on
   their own grids, so grid 1 carries no scroll in practice.
   A grid resized in the same batch gets no shift: its rows are resent. A grid
   moved to another surface also has all its rows resent, so a shift never
   refers to rows held for a different surface.
   Fired after abort check, before consumeDirtyForSend. */
typedef void (*zonvie_on_grid_row_scroll_fn)(
    void* ctx,
    int64_t grid_id,
    uint32_t row_start,
    uint32_t row_end,
    uint32_t col_start,
    uint32_t col_end,
    int32_t rows_delta,
    uint32_t total_rows,
    uint32_t total_cols
);

/* Modifier bitmask for zonvie_core_send_key_event.mods */
#define ZONVIE_MOD_CTRL  (1u << 0)
#define ZONVIE_MOD_ALT   (1u << 1) /* Meta/Alt */
#define ZONVIE_MOD_SHIFT (1u << 2)
#define ZONVIE_MOD_SUPER (1u << 3) /* Command on macOS, Win key on Windows */

typedef void (*zonvie_on_log_fn)(
    void* ctx,
    const uint8_t* bytes, size_t len
);

/*
  guifont notification:
    bytes = UTF-8, newline-separated candidate list, one font per line:
      "<font_name>\t<point_size>[\t<features>]\n<font_name>\t<point_size>..."
    Example: "JetBrains Mono\t14\t+ss01,-liga\nMenlo\t14"
    Read each line with zonvie_core_parse_font_candidate and use the first
    font that loads. The literal "*" (`:set guifont=*`) is a font picker
    request, not a font name.
  (Swift/Win32 side should treat it as data-only and just apply.)
*/
typedef void (*zonvie_on_guifont_fn)(
    void* ctx,
    const uint8_t* bytes, size_t len
);

/* linespace notification:
   pixels of extra line spacing (Neovim 'linespace' option). May be negative —
   Neovim documents negative values for fonts that leave too much room between
   lines. The value is delivered unclamped; the frontend adds it to the font's
   cell height and floors the resulting row height at 1px. */
typedef void (*zonvie_on_linespace_fn)(
    void* ctx,
    int32_t linespace_px
);

/* Called when embedded nvim process terminates (e.g. :q).
   exit_code: process exit code
     - 0 = normal exit (:q)
     - 1-255 = error exit (:cq, :Ncq)
     - 128+N = killed by signal N (Unix only)
   May be NULL. */
typedef void (*zonvie_on_exit_fn)(void* ctx, int32_t exit_code);

/* Called when user-initiated quit is requested (window close button).
   has_unsaved: non-zero if there are unsaved buffers.
   Frontend should show a confirmation dialog if has_unsaved is true,
   then call zonvie_core_quit_confirmed() with the user's choice. */
typedef void (*zonvie_on_quit_requested_fn)(void* ctx, int has_unsaved);

/* Called when Neovim sets the window title (set_title UI event). */
typedef void (*zonvie_on_set_title_fn)(
    void* ctx,
    const uint8_t* title, size_t title_len
);

/* Called when Neovim sends the `restart` UI event (`:restart` command).
   listen_addr is the new server's listen address (TCP host:port or
   Unix socket path). Informational only — the core handles the actual
   reconnect; the frontend MUST NOT close its window or treat this as
   `on_exit`. The matching `on_exit` will not fire for this transition. */
typedef void (*zonvie_on_restart_fn)(
    void* ctx,
    const uint8_t* listen_addr, size_t listen_addr_len
);

/* Called when Neovim sends the `connect` UI event (`:connect <addr>`).
   server_addr is the address the UI is being hot-swapped to. Same
   reconnect semantics as `on_restart`; the only difference is that the
   previous server keeps running headless instead of dying. The frontend
   may use this to distinguish hot-swap (`:connect`) from server
   replacement (`:restart`) for logging or status display. */
typedef void (*zonvie_on_connect_fn)(
    void* ctx,
    const uint8_t* server_addr, size_t server_addr_len
);

/* Called when a grid should be displayed in an external window.
   grid_id: the grid to display externally
   win: Neovim window handle (for reference)
   rows, cols: dimensions of the grid
   start_row, start_col: position in global grid cell units (from win_pos/win_float_pos)
                         -1 if no position info is available (cmdline, etc.);
                         -2 for the message panels (ZONVIE_GRID_ID_MESSAGE /
                         _MSG_HISTORY), which the frontend places top-right
                         (see zonvie_core_msg_float_origin)
   Fired inside the flush bracket, on the core thread, for a grid that has
   become external (win_external_pos, or a core-owned grid shown as a window)
   and again for the same grid_id whenever its win, position, or size changes.
   Not fired while rows or cols is 0, nor, for an ext_windows grid awaiting
   its first resize, while rows or cols is below 2. A frontend must treat a
   repeat for a known grid_id as an update of that window, never as a second
   window.
   Until it has fired for a grid_id, that surface gets no on_surface_layout
   and no on_grid_row_scroll, but its rows and cursor may already arrive
   through on_vertices_row: a frontend keeps them to seed the window, or drops
   them and requests a full resend once the window exists. */
typedef void (*zonvie_on_external_window_fn)(
    void* ctx,
    int64_t grid_id,
    int64_t win,
    uint32_t rows,
    uint32_t cols,
    int32_t start_row,
    int32_t start_col
);

/* Called when an external grid is closed (win_hide/win_close for external grid).
   Frontend should destroy or hide the corresponding window. The next
   on_external_window for the same id is a new surface either way: nothing is
   routed to it until then, and the core resends it in full. */
typedef void (*zonvie_on_external_window_close_fn)(
    void* ctx,
    int64_t grid_id
);

/* Grid ids the core reserves for the ext_* UI it surfaces as windows of
   their own. Negative so they cannot collide with Neovim's. Values are
   src/core/grid.zig's; each frontend used to restate them by hand. */
#define ZONVIE_GRID_ID_CMDLINE     (-100)
#define ZONVIE_GRID_ID_POPUPMENU   (-101)
#define ZONVIE_GRID_ID_MESSAGE     (-102)
#define ZONVIE_GRID_ID_MSG_HISTORY (-103)
/* The separator line above a scrolled message grid (msg_set_pos `scrolled`):
   not a window of its own but a one-row layer on grid 1, drawn like any other
   layer. It carries ZONVIE_LAYER_MSG and takes no mouse input. */
#define ZONVIE_GRID_ID_MSG_SEP     (-104)

/* One grid placed on one surface. A surface is a single drawable: the main
   window, or one external window. Its surface_id is the id of its root grid
   (1 for the main window). layers[0] is always the root grid at (0,0). */
/* This float tracks the buffer: see zonvie_grid_info.follows_scroll. */
#define ZONVIE_LAYER_FOLLOWS_SCROLL (1u << 0)
/* This layer accepts mouse input (win_float_pos' mouse_enabled; always set for
   the root and for splits). A frontend hit test MUST skip a layer without it:
   Neovim rejects an event addressed to such a window and does not re-resolve
   against what is behind it, so choosing it swallows the click. */
#define ZONVIE_LAYER_MOUSE_ENABLED (1u << 1)
/* This layer is a floating window (Neovim zindex > 0), not a split. `z` is
   the paint rank and is >= 1 for every hosted layer, so it cannot tell them
   apart; a fixed-float mask over scrolled content wants only these. */
#define ZONVIE_LAYER_FLOAT (1u << 2)
/* This layer is Neovim's message grid (msg_set_pos) or its separator line
   (ZONVIE_GRID_ID_MSG_SEP). It carries FLOAT as
   well, since Neovim places it with a zindex, but it is not a win_float_pos
   float: iBelowFloats keeps it and the shader layer table does not mark it
   ZONVIE_SHADER_LAYER_FLOAT (zonvie_shader_layer_flags). */
#define ZONVIE_LAYER_MSG (1u << 3)
/* This float layer may carry ZONVIE_DECO_BLEND_BG quads: some cell of it has
   a highlight with a blend. Its rows then draw over what is beneath them and
   may leave pixels of it showing (a blend of 100 emits no quad at all). A
   consumer must not treat such a layer as hiding what is beneath it, must
   not clear its rows to a background of its own before drawing them, and
   must not carry its pixels by a scroll copy: they hold the layers beneath
   as well, which did not scroll. */
#define ZONVIE_LAYER_TRANSLUCENT (1u << 4)
/* This layer's window has a shader chain assigned with
   zonvie.shader.use(name, { win }). Its iCellText rows are in a band of
   their own, as a font grid's are (zonvie_cell_text_row). Set on a surface
   root too (an external window); a root has no band. The flag changes in
   the flush that moves the text, so a frontend that reads it from the
   committed layout sees both together. Names: zonvie_core_shader_window_chains. */
#define ZONVIE_LAYER_SHADER_CHAIN (1u << 5)

typedef struct zonvie_layer {
    int64_t  grid_id;
    int64_t  anchor_grid;  /* grid this float is anchored to; == surface_id for the root */
    int32_t  x_px;         /* surface-local, top-left origin */
    int32_t  y_px;
    uint32_t rows;
    uint32_t cols;
    int32_t  z;            /* back-to-front index; 0 == root grid */
    uint32_t flags;        /* ZONVIE_LAYER_* */
} zonvie_layer;

/* A card of the main surface (on_surface_cards), surface-local pixels.
   `grid_id` > 1: a split window's card. Its grid is the layer of that id,
   inside the card past the padding; its statusline, when it has one in the
   card, sits at the card's bottom inside the padding.
   `grid_id` == 1: the editor card, the only card of its call. It holds all
   of grid 1 (one zonvie_root_segment) and every split layer, on the plain
   cell lattice from the segment's origin. */
typedef struct zonvie_card {
    int64_t grid_id;
    int32_t x_px;
    int32_t y_px;
    int32_t w_px;
    int32_t h_px;
} zonvie_card;

/* The split layout's pixel map, plain data a frontend copies from
   on_surface_cards and reads lock-free.
   Read directly: `windows` (each split's cells and where its grid is drawn),
   `segments` (how grid 1 is drawn), `grid_rows` / `grid_cols`,
   `root_bottom_px`.
   Read only through the zonvie_split_map_* functions: the axes `x` and `y`
   (their boundaries and steps) and `end_w_px` / `end_h_px`. A window's grid
   and a segment are drawn in plain cells from their own origin, which the
   axes alone do not give: never compute a cell's pixel or a pixel's cell
   from the axes or from cell sizes; call zonvie_split_map_cell_px and
   zonvie_split_map_cell_at. */
#define ZONVIE_SPLIT_MAX 32
typedef struct zonvie_split_boundary {
    uint32_t cell;
    uint32_t kind;  /* 0: the cell becomes the gap; 1: the gap follows it; 2: as 1, between the cards and the full-width rows above or below them (edge_step_px) */
    int32_t extra_px; /* pixels the step over it runs past its kind's (slack before the rows under the windows) */
} zonvie_split_boundary;
typedef struct zonvie_split_axis {
    int32_t origin_px;
    int32_t cell_px;
    int32_t boundary_step_px;
    int32_t edge_step_px;
    uint32_t count;
    zonvie_split_boundary boundaries[ZONVIE_SPLIT_MAX];
} zonvie_split_axis;
typedef struct zonvie_split_window {
    int64_t grid_id;
    uint32_t row, col, rows, cols;  /* grid 1 cells (win_pos) */
    int32_t grid_x_px, grid_y_px;
    uint32_t status;                /* 1: statusline row in the card */
    int32_t status_y_px;
} zonvie_split_window;
/* A block of grid 1 cells the frontend draws as one piece: cell (row, col)
   at surface pixel (x_px, y_px), the rest running on from it in plain cells
   (clip to rows x cols, translate). Each statusline goes in its card, or
   under 'laststatus' 0 in the gap below it; the full-width rows above and
   below all windows (tabline, global statusline, cmdline) follow the map's
   x origin, lie in no card, and never overlap one: the top cards start a
   gap below the rows above them, the bottom cards end a gap above the rows
   below. Grid 1 cells in no segment are the separators: the gaps, left
   undrawn. Segments never overlap each other or a split window's grid.
   With the editor card (zonvie_card grid_id 1) there is one segment: all of
   grid 1, at the card's grid origin, under the split layers. */
#define ZONVIE_ROOT_SEGMENT_MAX (ZONVIE_SPLIT_MAX + 2)
typedef struct zonvie_root_segment {
    uint32_t row, rows, col, cols;
    int32_t x_px, y_px;
} zonvie_root_segment;
typedef struct zonvie_split_map {
    zonvie_split_axis x;
    zonvie_split_axis y;
    uint32_t count;
    uint32_t _pad;
    zonvie_split_window windows[ZONVIE_SPLIT_MAX];
    uint32_t segment_count;
    uint32_t _pad2;
    zonvie_root_segment segments[ZONVIE_ROOT_SEGMENT_MAX];
    uint32_t grid_rows, grid_cols;  /* grid 1's size in cells */
    int32_t end_w_px, end_h_px;     /* pixels a drawable needs past the last column / row */
    int32_t root_bottom_px;         /* where grid 1 ends: its lowest card's or segment's bottom.
                                       Cut every main-surface layer there (the message grid
                                       is as tall as grid 1 and reaches past it). */
    uint32_t _pad3;
} zonvie_split_map;

/* The Neovim cell (grid 1 row/col) under surface pixel (x_px, y_px) of the
   main surface laid out by `map`, as a POSITION: the exact inverse of how
   the surface is drawn (zonvie_split_map_cell_px), monotone in each axis.
   It is the cell of a pixel no card owns (zonvie_split_map_hit_cell_at), and
   what a drag on grid 1 that moves no divider reports
   (zonvie_split_map_drag_cell_at, which a frontend calls for every drag).
     - Over a window's grid: that window's cell.
     - Over a segment (a statusline, a full-width row): that segment's cell,
       in plain cells from the segment's origin. In the rows of a segment as
       wide as grid 1, left or right of its cells: its first or last cell.
     - Between a card and its window's statusline standing in the gap below
       it ('laststatus' 0), and beside that row within the card's width: the
       statusline cell.
     - Elsewhere (a gap, a padding, the margin): the separator or statusline
       cell next to the pixel: the gap between two cards AND the paddings on
       both sides of it. Between the rows above the windows and the top
       cards, the first window row.
   The cell is always inside grid 1. It is NOT the rule for which window a
   press or a wheel event belongs to: by this function a card's padding next
   to a gap is the separator, which Neovim counts to the window on its left
   (or above). That rule is zonvie_core_resolve_pointer_px's, by which every
   pixel of a card belongs to the card's own window; it also hits a float,
   which is drawn in plain cells from its layer's origin, off this map. The
   outputs are left as they were for a NULL map. Pure; any thread. */
ZONVIE_API void zonvie_split_map_cell_at(const zonvie_split_map *map, int32_t x_px, int32_t y_px,
                                         int32_t *out_row, int32_t *out_col);

/* The Neovim cell (grid 1 row/col) that OWNS surface pixel (x_px, y_px) for
   a press or a wheel event: the cell zonvie_core_resolve_pointer_px resolves
   split windows and the root with, for a caller that needs the cell itself
   (the grid 1 cell of a press that resolved to grid 1).
     - Inside a window's card (its grid, its statusline row when that is in
       the card, its four paddings, the slack a stretched card covers, and
       the margin beyond a card at the surface's edge): a cell of that
       window, the nearest to the pixel; from its statusline row down, the
       statusline cell under the nearest column.
     - Anywhere else: zonvie_split_map_cell_at's cell.
   The cell is always inside grid 1, and for every pixel inside a window's
   grid, a statusline's or a full-width row's cells it is
   zonvie_split_map_cell_at's. Not for a drag in progress: see
   zonvie_split_map_drag_cell_at. The outputs are left as they were for a
   NULL map. Pure; any thread. */
ZONVIE_API void zonvie_split_map_hit_cell_at(const zonvie_split_map *map, int32_t x_px, int32_t y_px,
                                             int32_t *out_row, int32_t *out_col);

/* A drag on grid 1 of a split layout, as its press began it: plain data the
   frontend keeps from the press to the release, beside the grid the press
   chose. All zero is a drag that moves no divider. */
typedef struct zonvie_split_drag {
    uint32_t row, col;      /* the pressed cell (zonvie_split_map_hit_cell_at) */
    int32_t x_px, y_px;     /* the surface pixel of the press */
    uint32_t by_row;        /* 1: the press is on a statusline or a separator row */
    uint32_t by_col;        /* 1: the press is on a separator column */
} zonvie_split_drag;

/* The drag a press at surface pixel (x_px, y_px) begins, for a press that
   zonvie_core_resolve_pointer_px gave to grid 1 while `map` was the layout:
   the cell the press owns and the axes on which that cell is a divider
   Neovim moves with the drag.
     - by_row: a window's statusline (in its card, or in the gap under it
       with 'laststatus' 0) or the separator row between two stacked windows
       ('laststatus' 3).
     - by_col: a separator column.
   Neither for any other cell (a full-width row: a tabline, a global
   statusline, the cmdline; a cell of the editor card). *out_drag is all
   zero for a NULL map. Pure; any thread. */
ZONVIE_API void zonvie_split_map_drag_begin(const zonvie_split_map *map, int32_t x_px, int32_t y_px,
                                            zonvie_split_drag *out_drag);

/* The Neovim cell (grid 1 row/col) a drag in progress on grid 1, and its
   release, report with the pointer at surface pixel (x_px, y_px). `drag` is
   the press's (zonvie_split_map_drag_begin); `map` is the CURRENT layout,
   which changes under the drag as Neovim resizes the windows.
     - On an axis `drag` moves a divider on: the pressed cell moved by the
       pointer's travel since the press in whole cells, counted as from the
       middle of a cell, inside grid 1. A divider's draggable span (the gap,
       with a statusline in it the whole space between two cards) is wider
       than its one cell, so no rule from the pixel alone moves it one cell
       per cell of travel from everywhere in the span. This one does: the
       cell is the pressed one at the press pixel, never steps back while
       the pointer goes on, steps once per cell of travel (the first step
       within half a cell and a pixel), and does not depend on where the
       layout has moved to, so a resting pointer moves nothing.
     - On any other axis, and for a NULL or all-zero `drag`:
       zonvie_split_map_cell_at's.
   The outputs are left as they were for a NULL map. Pure; any thread. */
ZONVIE_API void zonvie_split_map_drag_cell_at(const zonvie_split_map *map, const zonvie_split_drag *drag,
                                              int32_t x_px, int32_t y_px,
                                              int32_t *out_row, int32_t *out_col);

/* The divider a drag on grid 1 moves: the one rule for the pointer's shape
   under split islands, on every frontend.
     - ZONVIE_SPLIT_DIVIDER_ROWS: `drag` has by_row (a statusline, a
       separator row): the windows change height. Also with by_col set
       (where a separator column meets such a row): Neovim takes the press
       for the row's drag.
     - ZONVIE_SPLIT_DIVIDER_COLS: by_col alone (a separator column): the
       windows change width.
     - ZONVIE_SPLIT_DIVIDER_NONE: neither; also a NULL `drag`.
   The shape a pointer shows is that of the drag a press there would begin,
   by the press's own steps, so it never promises a resize that would not
   start and never hides one that would:
     - resting at a pixel: resolve it as a press does
       (zonvie_core_resolve_pointer_px with the same map and grids, behind
       whatever the frontend's own chrome takes first). Named grid 1 under a
       split map: zonvie_split_map_drag_begin at the pixel, then this call.
       Any other grid (a split window, a float or a popup lying over the
       gap), no map (split islands off, an external window): NONE.
     - while a press holds a drag: this call on the drag the press began,
       wherever the pointer has gone, until the release.
   Pure; any thread. */
#define ZONVIE_SPLIT_DIVIDER_NONE 0
#define ZONVIE_SPLIT_DIVIDER_COLS 1
#define ZONVIE_SPLIT_DIVIDER_ROWS 2
ZONVIE_API int zonvie_split_drag_divider(const zonvie_split_drag *drag);

/* The surface pixel to read split window `grid_id`'s cell at, for a pointer
   at surface pixel (x_px, y_px): the one rule, for every frontend, of which
   pixels of a window's card stand for the window's edge cells. The caller
   then takes the cell from the returned pixel exactly as it takes a cell
   from the grid's layer (the layer's origin, the grid's font, a scroll
   ease: zonvie_core_pointer_cell_in_grid), so a pixel this function leaves
   outside the grid still runs on, negative or past the end.

   `cards` / `card_count` are the cards of the on_surface_cards call `map`
   came with (the card as drawn, the slack of a stretched card included).
   The window's grid is its zonvie_split_window: cols x rows cells from
   (grid_x_px, grid_y_px).

     - ZONVIE_SPLIT_POINTER_OWNED: a press, a wheel event or a hover that
       zonvie_core_resolve_pointer_px gave to `grid_id`. The pixel clamped
       into the grid: the result is always inside it, so the event carries
       a cell of the window and never a row before or past it.
     - ZONVIE_SPLIT_POINTER_DRAG: a drag in progress in the grid a press
       chose, and its release. Each axis on its own:
         * inside the grid: unchanged;
         * in the card left of, above or right of the grid (the padding,
           the slack): the grid's first or last pixel on that axis;
         * in the card under the grid, down to the window's statusline row
           when that row is in the card, else to the card's bottom: the
           grid's last pixel. The statusline row and the pixels under it
           are unchanged: a row past the window, as on the lattice;
         * outside the card: unchanged. A drag held past the window keeps
           its distance in cells from the grid's origin, which Neovim
           scrolls the window by.
       So a drag resting on the padding it was pressed on reports the cell
       the press did.

   Returns 1 and fills the outputs. Returns 0, outputs untouched, when
   `grid_id` is no split window of `map` (a float, grid 1, the message
   grid), or for a NULL map or one with no cell size: such a grid has no
   card and its cell is read at the pixel itself. A window with no card in
   `cards` is clamped for OWNED and unchanged for DRAG. Pure; any thread. */
#define ZONVIE_SPLIT_POINTER_OWNED 0
#define ZONVIE_SPLIT_POINTER_DRAG 1
ZONVIE_API int zonvie_split_map_window_pointer_px(const zonvie_split_map *map,
                                                  const zonvie_card *cards, size_t card_count,
                                                  int64_t grid_id, int rule, int32_t x_px, int32_t y_px,
                                                  int32_t *out_x_px, int32_t *out_y_px);

/* Where cell (row, col) of grid `grid_id` is drawn on the main surface: its
   top-left in surface pixels. The one cell -> pixel rule under split
   islands for a cell of grid 1 or of a split window (a cursor, an IME
   caret, a rect of grid 1 cells). Two questions it does not answer have a
   call of their own, because a float is on no cell of the map: a completion
   popup's anchor (zonvie_core_popupmenu_anchor_px) and the grid under a
   pixel (zonvie_core_resolve_pointer_px).
     - `grid_id` a window of `map` (a split): the window's own cell, in plain
       cells from its grid origin. row / col may lie outside the window (the
       row under its last line, a negative column): the lattice runs on.
     - `grid_id` 1: a grid 1 (global) cell: where the window holding it
       draws it, else where its segment draws it, else (a separator) where
       the axes put its edges. Negative row / col count as 0.
   Returns 1 and fills the outputs. Returns 0, outputs untouched, for a NULL
   map, a map with no cell size, or any other grid (a float, the message
   grid, an external window): such a grid's cells are in plain cells from
   its zonvie_layer x_px / y_px.
   zonvie_split_map_cell_at(cell_px(1, r, c)) == (r, c) for every grid 1
   cell. Pure; any thread. */
ZONVIE_API int zonvie_split_map_cell_px(const zonvie_split_map *map, int64_t grid_id, int32_t row, int32_t col,
                                        int32_t *out_x_px, int32_t *out_y_px);

/* The grid 1 size the core asks Neovim for when the main surface's drawable
   (the size the frontend passes to zonvie_core_update_layout_px) is w_px x
   h_px and the layout is `map`'s: the cells left by the margins, paddings
   and gaps. At least 1 x 1. The current grid is settled for a drawable when
   this returns map->grid_rows x map->grid_cols for it. Returns 0, outputs
   untouched, for a NULL map or one with no cell size. Pure; any thread. */
ZONVIE_API int zonvie_split_map_grid_size(const zonvie_split_map *map, int32_t w_px, int32_t h_px,
                                          uint32_t *out_rows, uint32_t *out_cols);

/* The smallest drawable (as passed to zonvie_core_update_layout_px) that
   gives a grid 1 of rows x cols with `map`'s layout: the inverse of
   zonvie_split_map_grid_size (grid_size(size_px(r, c)) == (r, c)). Use it to
   size the window for a grid Neovim chose (`:set columns` / `:set lines`).
   Both hold while the window tree keeps its boundaries, as it does through
   a resize. Returns 0 as zonvie_split_map_grid_size. Pure; any thread. */
ZONVIE_API int zonvie_split_map_size_px(const zonvie_split_map *map, uint32_t rows, uint32_t cols,
                                        int32_t *out_w_px, int32_t *out_h_px);

/* The drawable to resize the main surface to when Neovim itself chose a
   grid 1 of rows x cols (`:set columns` / `:set lines`) and the drawable is
   now w_px x h_px. Each axis on its own: an axis whose count the current
   drawable already gives (zonvie_split_map_grid_size) keeps its pixels
   exactly, slack past the cells included; any other axis gets the smallest
   size for its count (zonvie_split_map_size_px). So `:set columns` leaves
   the height alone and `:set lines` the width.
   Pre: rows, cols >= 1.
   Post: grid_size(result) == (rows, cols); resize_px(result, rows, cols) ==
   result (asking twice asks for the same size).
   Returns 0 as zonvie_split_map_grid_size. Pure; any thread. */
ZONVIE_API int zonvie_split_map_resize_px(const zonvie_split_map *map, int32_t w_px, int32_t h_px,
                                          uint32_t rows, uint32_t cols,
                                          int32_t *out_w_px, int32_t *out_h_px);

/* The surface pixel of grid 1 cell edge `cell` on one axis (the left edge of
   column `cell` for axis 0, the top edge of row `cell` for axis 1). This is
   the axis' own map, not where a cell is drawn: a window's grid and a
   segment run on in plain cells from their origin, so inside a window that
   another window's boundary crosses, and in a full-width row, the two
   differ. Use zonvie_split_map_cell_px for a cell's place. 0 for a NULL
   map. Pure; any thread. */
ZONVIE_API int32_t zonvie_split_map_edge_px(const zonvie_split_map *map, int32_t axis, uint32_t cell);

/* Full replacement of the layer list for one surface. Fired inside the flush
   bracket, after on_external_window for a new surface, and only when the list
   changed. For the ROOT surface it may arrive after that flush's row vertices
   and row-shift hints, so consumers must not depend on layout-before-rows
   ordering — only on both being visible together at on_flush_end. A grid
   missing from every surface keeps its buffers until on_grid_destroy; the
   frontend must tolerate a layer whose grid has no committed rows yet, and
   rows arriving for a grid that is in no layer. A surface cursor overlay must
   stop displaying a removed layer's cursor when this layout commits, even
   if no subsequent cursor callback names that removed grid.

   A grid newly placed on a surface has every row resent in the same flush,
   with no row-shift hint, so a frontend may keep row storage per surface. The
   pixels a placement change exposes or covers (a layer moved, resized,
   restacked, added or removed) are the frontend's to repaint, from the
   previous layout and this one: the core does not dirty the rows under a
   layer for it.

   layers is valid only for the duration of the call: the core refills the
   same buffer for the next surface. Copy it before returning. */
typedef void (*zonvie_on_surface_layout_fn)(
    void* ctx,
    int64_t surface_id,
    const zonvie_layer* layers,
    size_t count,
    uint32_t surface_rows,
    uint32_t surface_cols
);

/* Stage destruction of a grid inside the flush bracket. Release its buffers
   only after successful on_flush_end publication and after any readers have
   released them. A cancelled flush keeps the previous frame and retries this
   notification; hiding a grid does not destroy its buffers. */
typedef void (*zonvie_on_grid_destroy_fn)(
    void* ctx,
    int64_t grid_id
);

/* --- ext_windows layout operation callbacks --- */

/* Called when Neovim requests moving a window in a direction.
   flags: 0=below, 1=above, 2=right, 3=left */
typedef void (*zonvie_on_win_move_fn)(
    void* ctx,
    int64_t grid_id,
    int64_t win,
    int32_t flags
);

/* Called when Neovim requests exchanging a window with another.
   count: CTRL-W x's count: 0 = the next window (the previous one from the
   last), N = the Nth window, first is 1 */
typedef void (*zonvie_on_win_exchange_fn)(
    void* ctx,
    int64_t grid_id,
    int64_t win,
    int32_t count
);

/* Called when Neovim requests rotating windows.
   direction: 0=downward, 1=upward
   count: number of rotations */
typedef void (*zonvie_on_win_rotate_fn)(
    void* ctx,
    int64_t grid_id,
    int64_t win,
    int32_t direction,
    int32_t count
);

/* Called when Neovim requests equal-sizing all windows. */
typedef void (*zonvie_on_win_resize_equal_fn)(void* ctx);

/* Called when Neovim asks which window is in a given direction.
   direction: 0=down, 1=up, 2=right, 3=left
   count: how many windows to traverse
   Returns: Neovim window handle of the target window, or 0 if none.
   NOTE: Synchronous - Neovim blocks until response is sent. */
typedef int64_t (*zonvie_on_win_move_cursor_fn)(
    void* ctx,
    int32_t direction,
    int32_t count
);

/* --- ext_cmdline types --- */

/* A single highlighted chunk in cmdline content */
typedef struct zonvie_cmdline_chunk {
    uint32_t hl_id;          /* highlight id */
    const uint8_t* text;     /* UTF-8 text */
    size_t text_len;
} zonvie_cmdline_chunk;

/* A single line in cmdline block (multi-line input) */
typedef struct zonvie_cmdline_block_line {
    const zonvie_cmdline_chunk* chunks;
    size_t chunk_count;
} zonvie_cmdline_block_line;

/* Called when cmdline should be shown.
   content: array of highlighted chunks
   pos: cursor position within content
   firstc: first character (':' '/' '?' etc.)
   prompt: custom prompt string (from input())
   indent: number of spaces to indent
   level: nesting level (1 = top level)
   prompt_hl_id: highlight id for the prompt */
typedef void (*zonvie_on_cmdline_show_fn)(
    void* ctx,
    const zonvie_cmdline_chunk* content, size_t content_count,
    uint32_t pos,
    uint8_t firstc,
    const uint8_t* prompt, size_t prompt_len,
    uint32_t indent,
    uint32_t level,
    uint32_t prompt_hl_id
);

/* Called when cmdline should be hidden. */
typedef void (*zonvie_on_cmdline_hide_fn)(void* ctx, uint32_t level);

/* Called when cmdline cursor position changes. */
typedef void (*zonvie_on_cmdline_pos_fn)(void* ctx, uint32_t pos, uint32_t level);

/* Called when a special character is shown (e.g. after Ctrl-V).
   c: the special character string
   shift: whether shift was held
   level: cmdline nesting level */
typedef void (*zonvie_on_cmdline_special_char_fn)(
    void* ctx,
    const uint8_t* c, size_t c_len,
    bool shift,
    uint32_t level
);

/* Called when cmdline block (multi-line input) should be shown. */
typedef void (*zonvie_on_cmdline_block_show_fn)(
    void* ctx,
    const zonvie_cmdline_block_line* lines, size_t line_count
);

/* Called when a line is appended to cmdline block. */
typedef void (*zonvie_on_cmdline_block_append_fn)(
    void* ctx,
    const zonvie_cmdline_chunk* line, size_t chunk_count
);

/* Called when cmdline block should be hidden. */
typedef void (*zonvie_on_cmdline_block_hide_fn)(void* ctx);

/* --- ext_messages types --- */

/* View type for message display (matches config routing) */
typedef enum {
    ZONVIE_MSG_VIEW_MINI = 0,
    ZONVIE_MSG_VIEW_EXT_FLOAT = 1,
    ZONVIE_MSG_VIEW_CONFIRM = 2,
    ZONVIE_MSG_VIEW_SPLIT = 3,
    ZONVIE_MSG_VIEW_NONE = 4,
    ZONVIE_MSG_VIEW_NOTIFICATION = 5,
} zonvie_msg_view_type;

/* A single highlighted chunk in message content */
typedef struct zonvie_msg_chunk {
    uint32_t hl_id;          /* highlight id */
    const uint8_t* text;     /* UTF-8 text */
    size_t text_len;
} zonvie_msg_chunk;

/* Called when a message should be shown.
   view: routed view type from config: MINI, CONFIRM or NOTIFICATION. The
         core draws EXT_FLOAT messages on its own grid and sends SPLIT to
         Neovim; EXT_FLOAT reaches this callback only for the config.toml
         error (replace_last and append 0), SPLIT never.
   kind: message kind (e.g., "echo", "emsg", "wmsg", etc.), or the synthetic
         "_msg_history" for :messages output routed to this callback
   content: array of highlighted chunks
   replace_last: if true, replace the most recent message
   history: if true, message was added to :messages history
   append: if true, append to previous message (for :echon)
   msg_id: unique message identifier for replacement
   timeout_ms: auto-hide timeout in milliseconds (0 = no auto-hide) */
typedef void (*zonvie_on_msg_show_fn)(
    void* ctx,
    zonvie_msg_view_type view,
    const char* kind, size_t kind_len,
    const zonvie_msg_chunk* chunks, size_t chunk_count,
    int replace_last,
    int history,
    int append,
    int64_t msg_id,
    uint32_t timeout_ms
);

/* Called when messages should be cleared. */
typedef void (*zonvie_on_msg_clear_fn)(void* ctx);

/* Called when mode info should be shown (e.g., "-- INSERT --", recording).
   view: routed view type from config
   content: array of highlighted chunks (empty to hide; a notification view
   never receives the empty call) */
typedef void (*zonvie_on_msg_showmode_fn)(
    void* ctx,
    zonvie_msg_view_type view,
    const zonvie_msg_chunk* chunks, size_t chunk_count
);

/* Called when showcmd info should be shown.
   view: routed view type from config
   content: array of highlighted chunks (empty to hide; a notification view
   never receives the empty call) */
typedef void (*zonvie_on_msg_showcmd_fn)(
    void* ctx,
    zonvie_msg_view_type view,
    const zonvie_msg_chunk* chunks, size_t chunk_count
);

/* Called when ruler info should be shown.
   view: routed view type from config
   content: array of highlighted chunks (empty to hide; a notification view
   never receives the empty call) */
typedef void (*zonvie_on_msg_ruler_fn)(
    void* ctx,
    zonvie_msg_view_type view,
    const zonvie_msg_chunk* chunks, size_t chunk_count
);

/* A single entry in message history */
typedef struct zonvie_msg_history_entry {
    const char* kind;            /* message kind (e.g., "echo", "emsg") */
    size_t kind_len;
    const zonvie_msg_chunk* chunks;  /* reuse existing MsgChunk type */
    size_t chunk_count;
    int append;                  /* was appended to previous message */
} zonvie_msg_history_entry;

/* --- ext_popupmenu types --- */

/* A single item in the popup menu */
typedef struct zonvie_popupmenu_item {
    const uint8_t* word;     /* completion word (UTF-8) */
    size_t word_len;
    const uint8_t* kind;     /* kind string (e.g., "Function", "Variable") */
    size_t kind_len;
    const uint8_t* menu;     /* extra menu info */
    size_t menu_len;
    const uint8_t* info;     /* detailed info */
    size_t info_len;
} zonvie_popupmenu_item;

/* Resolved Pmenu / PmenuSel colors (0x00RRGGBB).
   Passed alongside popupmenu_show so the frontend can style the container
   and selection without reverse-engineering colors from vertex data.

   The two backgrounds carry the highlight's blend in bits 24..31, as a
   percentage of transparency (0..100): 'pumblend', which Neovim sends as
   the blend of the Pmenu attributes. 0 is opaque. The colour is the
   highlight's own, not mixed with the default background, and is the rgb
   the popupmenu grid's background quads carry; with a blend those quads are
   ZONVIE_DECO_BLEND_BG at alpha 1 - blend/100, and a frontend that paints a
   fill of its own under the grid gives it that alpha too. A consumer masks
   the colour with 0xFFFFFF. The foregrounds have no such byte. */
typedef struct zonvie_popupmenu_colors {
    uint32_t pmenu_bg;
    uint32_t pmenu_fg;
    uint32_t pmenu_sel_bg;
    uint32_t pmenu_sel_fg;
} zonvie_popupmenu_colors;

/* Called when popup menu should be shown.
   items: array of completion items, or NULL when the core renders
          popup content via grid vertices (item_count is 0 in that case)
   item_count: number of items (0 when items is NULL)
   selected: currently selected item index (-1 if none)
   row: anchor row position
   col: anchor column position
   grid_id: Neovim's anchor grid, forwarded unchanged: a window grid, or -1
            for cmdline completion (not ZONVIE_GRID_ID_CMDLINE)
   colors: resolved Pmenu / PmenuSel highlight colors */
typedef void (*zonvie_on_popupmenu_show_fn)(
    void* ctx,
    const zonvie_popupmenu_item* items, size_t item_count,
    int32_t selected,
    int32_t row,
    int32_t col,
    int64_t grid_id,
    const zonvie_popupmenu_colors* colors
);

/* Called when popup menu should be hidden. */
typedef void (*zonvie_on_popupmenu_hide_fn)(void* ctx);

/* Called when popup menu selection changes.
   selected: new selected item index (-1 if deselected) */
typedef void (*zonvie_on_popupmenu_select_fn)(void* ctx, int32_t selected);

/* --- ext_tabline types --- */

/* Bits of zonvie_tab_chunk.flags. A colour is meaningful only when its
   HAS_ bit is set; an attr the core cannot resolve yields flags == 0. */
#define ZONVIE_TAB_CHUNK_HAS_FG        (1u << 0)
#define ZONVIE_TAB_CHUNK_HAS_BG        (1u << 1)
#define ZONVIE_TAB_CHUNK_BOLD          (1u << 2)
#define ZONVIE_TAB_CHUNK_ITALIC        (1u << 3)
#define ZONVIE_TAB_CHUNK_UNDERLINE     (1u << 4)
#define ZONVIE_TAB_CHUNK_STRIKETHROUGH (1u << 5)

/* One styled piece of a tab label. Colours are 0x00RRGGBB. */
typedef struct zonvie_tab_chunk {
    uint32_t fg_rgb;
    uint32_t bg_rgb;
    uint32_t flags;          /* ZONVIE_TAB_CHUNK_* */
    const uint8_t* text;     /* UTF-8; may contain '\n' */
    size_t text_len;
} zonvie_tab_chunk;

/* A single tab entry in the tabline */
typedef struct zonvie_tab_entry {
    int64_t tab_handle;      /* Neovim tab page handle */
    const uint8_t* name;     /* Tab name (UTF-8, e.g., filename); the whole label */
    size_t name_len;
    /* Present only when 'guitablabel' produced the label; NULL/0 otherwise.
       The concatenated chunk texts equal the label (name). */
    const zonvie_tab_chunk* chunks;
    size_t chunk_count;
} zonvie_tab_entry;

/* A single buffer entry in the tabline */
typedef struct zonvie_buffer_entry {
    int64_t buffer_handle;   /* Neovim buffer handle */
    const uint8_t* name;     /* Buffer name (UTF-8) */
    size_t name_len;
} zonvie_buffer_entry;

/* Called when tabline should be updated (ext_tabline).
   curtab: current tab page handle
   tabs: array of tab entries
   tab_count: number of tabs
   curbuf: current buffer handle
   buffers: array of buffer entries
   buffer_count: number of buffers */
typedef void (*zonvie_on_tabline_update_fn)(
    void* ctx,
    int64_t curtab,
    const zonvie_tab_entry* tabs, size_t tab_count,
    int64_t curbuf,
    const zonvie_buffer_entry* buffers, size_t buffer_count
);

/* Called when tabline should be hidden. */
typedef void (*zonvie_on_tabline_hide_fn)(void* ctx);

/* AI-agent work state for a tabpage (from the zonvie_agent_status RPC
   notification). Low 7 bits of state: 0=none, 1=idle (agent present, done),
   2=working/claude, 3=working/braille (codex & generic), 4=waiting for user
   input (a decision prompt is on screen). Bit 7 (0x80) is a "fire the OS
   notification now" flag set by the core when it detects a completion edge
   (only ever combined with base 1 or 4: 1="finished", 4="needs input").
   The frontend must render/animate the per-tab indicator from `state & 0x7F`
   only, and must NOT edge-detect notifications itself from successive calls
   -- a flagged report can target a tab that is not currently displaying the
   agent's terminal (the agent's buffer may be hidden). Fired immediately on
   change (not coupled to redraw, so a background-tab agent still updates).
   A flagged base-1 report whose title starts with "Failed: " is a failure
   (OSC 7501 state=error): the frontend shows the title as the whole
   notification body instead of prefixing "Finished: ". */
typedef void (*zonvie_on_agent_status_fn)(void* ctx, int64_t tab_handle, uint8_t state, const char* title, size_t title_len);

/* --- Clipboard callbacks --- */

/* Called to get clipboard content.
   register_name: "+" or "*" (system clipboard register)
   out_buf: output buffer for clipboard content (UTF-8); may be NULL when
            max_len is 0, in which case nothing is written and only the size
            is reported.
   out_len: on success, the TOTAL number of bytes available — not the number
            written. The implementation writes min(*out_len, max_len) bytes.
   max_len: capacity of out_buf in bytes
   Returns: 1 on success, 0 on failure

   Reporting the full size rather than the clamped one lets the caller detect
   truncation (*out_len > max_len) and retry with a large enough buffer, so a
   register bigger than any fixed staging buffer is delivered whole instead of
   being silently cut. Implementations must not clamp *out_len to max_len. */
typedef int (*zonvie_on_clipboard_get_fn)(
    void* ctx,
    const char* register_name,
    uint8_t* out_buf,
    size_t* out_len,
    size_t max_len
);

/* Called to set clipboard content.
   register_name: "+" or "*"
   data: clipboard content (UTF-8, newline-separated)
   len: content length
   Returns: 1 on success, 0 on failure */
typedef int (*zonvie_on_clipboard_set_fn)(
    void* ctx,
    const char* register_name,
    const uint8_t* data,
    size_t len
);

/* Error cause codes for callback error reporting (ZONVIE_CALLBACK_ERROR_REPORTING).
   Optional callback on_callback_error reports the cause and affected component.
   Frontend may log, metrics-track, or ignore based on severity and context. */
typedef enum {
    ZONVIE_CALLBACK_ERROR_OOM = 1,              /* Out-of-memory during vertex/glyph work */
    ZONVIE_CALLBACK_ERROR_GLYPH_RASTERIZE = 2, /* Rasterize callback failed or returned 0 */
    ZONVIE_CALLBACK_ERROR_ATLAS_FULL = 3,       /* Atlas full; reset on next frame */
    ZONVIE_CALLBACK_ERROR_SHAPE_FAILED = 4,     /* Text shaping returned invalid result */
} zonvie_callback_error_code;

/* Called when a callback encounters an error during redraw.
   code: the error cause (zonvie_callback_error_code)
   component: affected grid or component name (e.g., "atlas_ensure", "shape_text_run")
   may contain additional context or be empty.
   May be NULL (feature opt-in). Core continues on error; this is informational. */
typedef void (*zonvie_on_callback_error_fn)(
    void* ctx,
    zonvie_callback_error_code code,
    const char* component, size_t component_len
);

/* Layout version of zonvie_callbacks. Bump it whenever a field is removed,
   reordered, or has its signature changed. Appending a new callback at the
   end stays backward compatible through callbacks_size and must NOT bump it.
   src/core/abi_header_test.zig checks this struct field by field against
   the core's Zig declaration. */
#define ZONVIE_CALLBACKS_ABI_VERSION 2

/* One contiguous run of cells the core stamped as "just edited", consumed by
   on_cell_age_stamps to update the iCellAge texture a custom shader samples.
   `grid` selects the texture: 1 is the main window's screen-space cell grid
   (composited floats are stamped there at their win_pos offset); any other
   value is the Neovim grid id of an EXTERNAL window (a win_external_pos
   grid, or -100 for the ext-cmdline surface), or the grid id of a non-root
   layer whose window has a shader chain (ZONVIE_LAYER_SHADER_CHAIN), and
   row/col are then local to that grid. A run edited in such a layer is
   delivered twice: once for the texture of the surface it is placed on (at
   its placement, as any layer), once under its own grid id. A clear marker
   (count 0) for a surface's texture is followed by one for every such layer
   on that surface, and a stamp of such a layer is never delivered in a
   flush that cleared its surface's texture. A frontend that keeps no
   per-window texture must ignore stamps whose grid is not 1. */
typedef struct zonvie_cell_stamp {
    uint16_t row;
    uint16_t col;
    uint16_t count;
    int16_t grid;
} zonvie_cell_stamp;

/* Style bits in the top byte of a cell texel's y (zonvie_cell_text_row). */
#define ZONVIE_CELL_ATTR_BOLD          (1u << 0)
#define ZONVIE_CELL_ATTR_ITALIC        (1u << 1)
#define ZONVIE_CELL_ATTR_STRIKETHROUGH (1u << 2)
#define ZONVIE_CELL_ATTR_UNDERLINE     (1u << 3)
#define ZONVIE_CELL_ATTR_UNDERCURL     (1u << 4)
#define ZONVIE_CELL_ATTR_UNDERDOUBLE   (1u << 5)
#define ZONVIE_CELL_ATTR_UNDERDOTTED   (1u << 6)
#define ZONVIE_CELL_ATTR_UNDERDASHED   (1u << 7)

/* uint32_t per cell in zonvie_cell_text_row.texels and the cell-text stores. */
#define ZONVIE_CELL_TEXEL_STRIDE 4

/* One row of cell texels for the iCellText texture a custom shader samples,
   delivered by on_cell_text_row right after that row's on_vertices_row.
   `grid` selects the texture: 1 is the main window's screen-space cell grid,
   any other value is an EXTERNAL window's grid id with row/col local to it.
   A layer's rows land on the texture of the surface that places it, at its
   placement, so a float on an external window writes that window's texture.
   Cells a higher layer covers are not delivered for the row beneath; a row
   may therefore arrive as several runs. A layer drawn in its own font
   (on_grid_font), every layer of a surface whose root is drawn in its
   own font, and a non-root layer whose window has a shader chain
   (ZONVIE_LAYER_SHADER_CHAIN; the chain reads that window's text alone,
   floats over it excluded) is the exception: its rows go to a band of its
   own below the root's rows, from column 0, and it covers nothing beneath.
   A surface root with a chain gets no band: its text stays the root's rows.
   Assigning or removing a chain moves a band, so the whole surface is
   redelivered once. Bands follow in grid-id order
   (zonvie_shader_fill_layers states the same rule to the shader).
   tex_rows x tex_cols is that texture's cell grid: the root's rows plus
   every band, as wide as the widest of the root and the bands; a change
   of either starts the texture blank. On that, and on any move of a band,
   every row of the surface is redelivered. `texels` holds `count` texels of
   ZONVIE_CELL_TEXEL_STRIDE uint32_t each for cells (row, col..col+count),
   one rgba32ui texel per cell:
     x  codepoint: 0 for the second cell of a wide glyph, 32 for a blank;
     y  fg rgb24 | ZONVIE_CELL_ATTR_* << 24;
     z  bg rgb24;
     w  highlight-group mask: bit i set when the cell's attr was composed
        from the i-th name declared with zonvie_core_set_shader_hl_groups;
        0 when none is declared.
   fg and bg are Zonvie's resolved colours as drawn: defaults substituted,
   reverse applied, blend mixed against the default bg (not the pixels
   underneath); never 0 meaning "default". The second cell of a wide glyph
   carries its glyph's fg, bg, attr and mask. A texel never delivered reads
   all zero, so w == 0 && y == 0 && z == 0 means "no data". The pointer is
   valid only for the call. */
typedef struct zonvie_cell_text_row {
    int64_t  grid;
    uint32_t tex_rows;
    uint32_t tex_cols;
    uint32_t row;
    uint32_t col;
    uint32_t count;
    uint32_t _pad;
    const uint32_t *texels;
} zonvie_cell_text_row;

typedef struct zonvie_callbacks {
    /* Must be set to ZONVIE_CALLBACKS_ABI_VERSION; zonvie_core_create returns
       NULL otherwise. callbacks_size only sees the struct's length, not a
       field removed or reordered in the middle. This field sits where a
       stale build has its first function pointer, so a stale consumer cannot
       pass a matching value by accident. */
    uint32_t abi_version;

    zonvie_on_vertices_row_fn on_vertices_row;
    zonvie_atlas_ensure_glyph_fn on_atlas_ensure_glyph;
    zonvie_atlas_ensure_glyph_styled_fn on_atlas_ensure_glyph_styled;
    zonvie_on_log_fn on_log;
    zonvie_on_guifont_fn on_guifont;
    zonvie_on_linespace_fn on_linespace;

    zonvie_on_exit_fn on_exit;
    zonvie_on_set_title_fn on_set_title;

    /* External window callbacks (ext_multigrid) */
    zonvie_on_external_window_fn on_external_window;
    zonvie_on_external_window_close_fn on_external_window_close;

    /* Called when cursor moves to a different grid.
       grid_id: the grid where cursor now resides (1 = global grid).
       Frontend should activate the corresponding window. Fires only while
       at least one external window exists (its purpose is window
       activation): a cursor moving between grids of the main surface alone
       is not reported. At most once per flush bracket, even when an atlas
       reset restarts the emission. May repeat the same grid_id (while its
       window is not created yet, and after an aborted flush); frontends
       compare against the last one they saw. */
    void (*on_cursor_grid_changed)(void* ctx, int64_t grid_id);

    /* ext_cmdline callbacks */
    zonvie_on_cmdline_show_fn on_cmdline_show;
    zonvie_on_cmdline_hide_fn on_cmdline_hide;
    zonvie_on_cmdline_pos_fn on_cmdline_pos;
    zonvie_on_cmdline_special_char_fn on_cmdline_special_char;
    zonvie_on_cmdline_block_show_fn on_cmdline_block_show;
    zonvie_on_cmdline_block_append_fn on_cmdline_block_append;
    zonvie_on_cmdline_block_hide_fn on_cmdline_block_hide;

    /* ext_popupmenu callbacks */
    zonvie_on_popupmenu_show_fn on_popupmenu_show;
    zonvie_on_popupmenu_hide_fn on_popupmenu_hide;
    zonvie_on_popupmenu_select_fn on_popupmenu_select;

    /* ext_messages callbacks */
    zonvie_on_msg_show_fn on_msg_show;
    zonvie_on_msg_clear_fn on_msg_clear;
    zonvie_on_msg_showmode_fn on_msg_showmode;
    zonvie_on_msg_showcmd_fn on_msg_showcmd;
    zonvie_on_msg_ruler_fn on_msg_ruler;

    /* Clipboard callbacks */
    zonvie_on_clipboard_get_fn on_clipboard_get;
    zonvie_on_clipboard_set_fn on_clipboard_set;

    /* SSH authentication prompt callback.
       Called when SSH mode detects a password/passphrase prompt.
       prompt: the prompt text from SSH (UTF-8)
       Frontend should display a password dialog and call
       zonvie_core_send_stdin_data with the password followed by newline. */
    void (*on_ssh_auth_prompt)(void* ctx, const uint8_t* prompt, size_t prompt_len);

    /* ext_tabline callbacks */
    zonvie_on_tabline_update_fn on_tabline_update;
    zonvie_on_tabline_hide_fn on_tabline_hide;

    /* Grid scroll notification callback.
       Called when a grid receives a grid_scroll event from Neovim, so a
       frontend holding a pixel-based smooth scroll offset can reconcile it
       against content that has already moved (leaving both applied would
       double-shift the picture).

       rows_delta is the signed distance the content moved, in rows, positive
       when it moved up. Several scrolls of one grid within a redraw batch
       produce a single notification, and rows_delta is their sum — it is not
       always +/-1, and the count of notifications does not describe how far
       the content travelled. Reconcile against this value, not against the
       number of calls.

       Not every notification corresponds to a Neovim grid_scroll event. Where
       the view moved but Neovim repainted instead of shifting rows — which is
       what 'smoothscroll' does on a wrapped line — the movement win_viewport
       reported and no grid_scroll described is delivered here too, so this is
       the single report of "the content of this grid moved N screen rows"
       however Neovim chose to express it. A frontend holding a sub-cell scroll
       offset must give back that distance and retain the rows that left in
       both cases; one that only shifts whole rows can ignore the distinction,
       since the repainted rows arrive as ordinary row updates. */
    void (*on_grid_scroll)(void* ctx, int64_t grid_id, int32_t rows_delta);

    /* IME off notification callback.
       Called when IME should be turned off (e.g., on mode change when
       input.ime_disable_on_modechange is enabled, or via RPC zonvie_ime_off). */
    void (*on_ime_off)(void* ctx);

    /* Quit request callback (window close with unsaved check). */
    zonvie_on_quit_requested_fn on_quit_requested;

    /* Phase 2: Core-managed atlas callbacks.
       When all three are non-NULL, core owns shelf packing and UV computation.
       The old on_atlas_ensure_glyph / on_atlas_ensure_glyph_styled are not called.
       When any is NULL, falls back to Phase 1 (frontend-managed atlas). The
       core keeps that fallback implemented and test-covered, but both bundled
       frontends register all three and no longer ship a Phase 1 atlas of
       their own -- Phase 1 exists for embedders and older callers. */
    zonvie_rasterize_glyph_fn on_rasterize_glyph;
    zonvie_atlas_upload_fn on_atlas_upload;
    zonvie_atlas_create_fn on_atlas_create;

    /* Flush bracketing callbacks (for GPU buffer management).
       on_flush_begin: called before vertex generation starts.
       on_flush_end: called after all vertices (rows + cursor + external grids) are submitted.
       Frontend can use these to implement triple buffering / atomic commit.

       Every callback inside the bracket runs synchronously on the core thread
       with grid_mu held. From there, call only APIs documented as safe under
       grid_mu (the *_locked variants and those noted for on_flush_end); an API
       that takes grid_mu itself self-deadlocks.

       Callbacks fired inside the bracket fall into two classes:
       - TRANSACTIONAL: on_vertices_row (row and cursor updates),
         on_grid_row_scroll, on_surface_layout, on_grid_destroy. Apply them on
         commit. If the frontend refuses the flush (zonvie_core_abort_flush),
         the core keeps its dirty state and resends all of them.
       - IMMEDIATE: on_external_window / on_external_window_close,
         on_grid_scroll, and the cmdline / popupmenu / message show-family
         callbacks. Apply them on the spot and keep them even when refusing
         the flush. The core does not resend one that completed; a lifecycle
         callback that itself aborts the flush is not recorded and is fired
         again by the retry, so a frontend must accept a repeated open or
         close for the same grid_id. */
    void (*on_flush_begin)(void* ctx);
    void (*on_flush_end)(void* ctx);

    /* Neovim default_colors_set notification.
       Called when Neovim sends a default_colors_set redraw event (colorscheme change).
       fg/bg are 24-bit RGB (0x00RRGGBB), or 0xFFFFFFFF if not set.
       Runs on the core/redraw thread with grid_mu held. */
    void (*on_default_colors_set)(void* ctx, uint32_t fg, uint32_t bg);

    /* ext_windows layout operation callbacks */
    zonvie_on_win_move_fn on_win_move;
    zonvie_on_win_exchange_fn on_win_exchange;
    zonvie_on_win_rotate_fn on_win_rotate;
    zonvie_on_win_resize_equal_fn on_win_resize_equal;
    zonvie_on_win_move_cursor_fn on_win_move_cursor;

    /* Text-run shaping callback (NULL = per-cell fallback, no ligatures). */
    zonvie_shape_text_run_fn on_shape_text_run;

    /* Glyph-ID rasterize callback (NULL = per-cell fallback). */
    zonvie_rasterize_glyph_by_id_fn on_rasterize_glyph_by_id;

    /* ASCII fast path table callback (NULL = no fast path, always use shaping). */
    zonvie_get_ascii_table_fn on_get_ascii_table;

    /* Grid row-shift notification: a mandatory shift, after which only the
       vacated rows are sent. See zonvie_on_grid_row_scroll_fn. */
    zonvie_on_grid_row_scroll_fn on_grid_row_scroll;

    /* Restart UI event observer (informational; core handles reconnect).
       Appended at the end of the struct to preserve ABI for older callers
       that pass a smaller callbacks_size to zonvie_core_create. */
    zonvie_on_restart_fn on_restart;

    /* Connect UI event observer (informational; core handles reconnect).
       Appended after on_restart for the same ABI-compat reason. */
    zonvie_on_connect_fn on_connect;

    /* AI-agent work state per tab. Appended at the end for ABI compat. */
    zonvie_on_agent_status_fn on_agent_status;

    /* Neovim-initiated main grid resize (`:set columns=` / `:set lines=`).
       Fired only when grid 1's reported size differs from the size the
       frontend last supplied via zonvie_core_update_layout_px, i.e. Neovim
       changed it rather than echoing the UI's own resize request.
       The frontend should resize its main window so the terminal area becomes
       cols x rows cells. The resulting zonvie_core_update_layout_px is what
       makes Neovim repaint at the new size, so the frontend must keep
       reporting the layout as usual after the resize.
       Runs on the core thread with grid_mu held: frontends must not perform
       blocking window work inline (post/dispatch to the UI thread instead).
       Appended at the end for ABI compat. */
    void (*on_main_grid_size)(void* ctx, uint32_t rows, uint32_t cols);

    /* Per-surface layer placement, and grid buffer lifetime. A consumer
       built before these existed has a function pointer where abi_version
       now sits, so it cannot pass the current version and the core refuses
       it rather than read pointers at shifted offsets. */
    zonvie_on_surface_layout_fn on_surface_layout;
    zonvie_on_grid_destroy_fn on_grid_destroy;

    /* Callback error reporting (ZONVIE_CALLBACK_ERROR_REPORTING gate).
       Optional: NULL disables error reporting. Core continues after error;
       this is informational. Appended at the end for ABI compat. */
    zonvie_on_callback_error_fn on_callback_error;

    /* Cells the core stamped as "just edited" during this flush, for the
       iCellAge texture a custom shader samples. Called at most once per
       flush, after all vertices are submitted and before on_flush_end, and
       ONLY after the frontend opted in with
       ZONVIE_SHADER_INPUT_CELL_AGE via zonvie_core_set_shader_inputs_enabled — a frontend without a custom
       shader never sees this callback and the core never builds the list.

       When `clear` is non-zero the frontend must zero EVERY cell-age
       texture it keeps (main and per-external-window alike); `stamps` may
       be empty in that case. Otherwise the entries are processed in order:
       an entry with `count == 0` means "zero the texture `grid` selects"
       (row/col are 0 and meaningless), and any other entry is a run of
       `count` cells starting at (row, col) on that texture whose age must
       be set to "now". Clear markers precede the stamps of one flush, and
       a stamp never targets a texture cleared in the same call.

       Runs on the core thread with grid_mu held. Appended at the end of the
       struct for ABI compat. */
    void (*on_cell_age_stamps)(void* ctx, const zonvie_cell_stamp* stamps,
                               size_t n, int clear);

    /* Per-grid fonts (vim.w.zonvie_guifont / zonvie_font_scale /
       neovide_font_scale). All six must be set, or the core ignores the
       window variables. Appended at the end for ABI compat. */
    zonvie_on_font_slot_load_fn on_font_slot_load;
    zonvie_on_font_slot_release_fn on_font_slot_release;
    zonvie_on_grid_font_fn on_grid_font;
    zonvie_shape_text_run_ex_fn on_shape_text_run_ex;
    zonvie_rasterize_glyph_ex_fn on_rasterize_glyph_ex;
    zonvie_rasterize_glyph_by_id_ex_fn on_rasterize_glyph_by_id_ex;
    /* The cell texels of a row the flush just sent, for the iCellText texture
       a custom shader samples: one call per run of the row no higher layer
       covers (none when it is all covered), or one for a band row (see
       zonvie_cell_text_row). Also for rows the frontend keeps across a row
       shift, at their new place. ONLY after the frontend opted in with
       ZONVIE_SHADER_INPUT_CELL_TEXT via zonvie_core_set_shader_inputs_enabled;
       the first flush after each call that sets that bit delivers every row of every surface, so a
       frontend may start its texture blank there. Rows not resent keep their
       previous codepoints, as with on_vertices_row. Runs on the core thread
       with grid_mu held. Appended at the end for ABI compat. */
    void (*on_cell_text_row)(void* ctx, const zonvie_cell_text_row* row);

    /* The shader chain registry or the active chain changed (a Lua define /
       undefine / use, a recorded compile result that changes what should be
       shown, or a session reset). Carries no data: read zonvie_core_shader_state.
       Runs on the core's RPC thread with no core lock held; the frontend must
       only hand off to its UI thread. A compile result fires it on the thread
       that called zonvie_core_shader_chain_result, after that call released
       the core's locks. Appended at the end for ABI compat. */
    void (*on_shader_chains_changed)(void* ctx);

    /* Split islands (zonvie_config_values.window_split_islands, metrics from
       zonvie_core_set_split_islands): the main surface's cards in surface
       pixels (the space of zonvie_layer x_px / y_px). Cards never overlap,
       the gap between two neighbours is the gap the frontend set, and the
       outermost cards and full-width rows end the frontend's margin from
       each edge of the drawable.
       While split islands are on and grid 1 has cells, `count` >= 1 and
       `map` is not NULL:
         - one card per split window (grid_id > 1), or
         - the one editor card (grid_id 1) when the windows cannot have
           their own: more than ZONVIE_SPLIT_MAX of them, a window layout
           the core cannot map, or no window yet. It is laid out by the same
           rules and drawn by the same code: a card, one segment (grid 1
           whole), the layers at their zonvie_layer x_px / y_px.
       `count` 0 and `map` NULL: split islands are off (or the metrics were
       refused, or grid 1 is empty). The frontend then draws as it does with
       zonvie_config_values.window_split_islands false. There is no other
       fallback for a frontend to implement.
       `map` is the layout's pixel map (zonvie_split_map), valid for the
       call: copy it.
       `extent_w_px` x `extent_h_px` is informational: the pixels grid 1 as
       laid out takes from the surface's origin, margins included (the
       drawable's size once the grid has settled for it). It is no size to
       draw or clip to: draw to the drawable, and cut layers at
       map->root_bottom_px.
       A consumer:
         - draws each card, then each segment of grid 1 at its place (rows
           outside the cards run on to the cards' outer edges in their edge
           cells' backgrounds), then the layers where on_surface_layout puts
           them; it draws no grid 1 cell outside the segments;
         - takes every pixel <-> cell conversion on the main surface from
           zonvie_split_map_cell_at / zonvie_split_map_cell_px, and every
           drawable <-> grid size conversion from zonvie_split_map_grid_size
           / zonvie_split_map_size_px, with the map of the frame it shows;
         - keeps passing the whole grid area to
           zonvie_core_update_layout_px and takes grid 1's size from the
           core, never from its own px / cell division.
       Fired when the cards, the windows' cells or grid 1's size change,
       after the flush's on_surface_layout for the same surface. Runs on
       the core thread with grid_mu held. Appended at the end for ABI
       compat. */
    void (*on_surface_cards)(void* ctx, int64_t surface_id, const zonvie_card* cards,
                             size_t count, int32_t extent_w_px, int32_t extent_h_px,
                             const zonvie_split_map* map);
} zonvie_callbacks;

ZONVIE_API void zonvie_core_set_log_enabled(zonvie_core *core, int enabled);

/* When enabled is non-zero, only [perf...] tagged log lines are emitted via
 * the on_log callback; all other debug logs are dropped at the Logger.write
 * boundary. Independent of zonvie_core_set_log_enabled — caller must still
 * enable logging for any output to appear. Intended for low-noise hot-path
 * profiling. */
ZONVIE_API void zonvie_core_set_log_perf_only(zonvie_core *core, int enabled);

/* Scroll-pipeline analysis mode: when enabled is non-zero, only [perf...]
 * and [scroll_debug] log lines are emitted, so the input -> grid_scroll ->
 * flush -> commit -> draw chain can be traced without other debug noise.
 * Takes precedence over zonvie_core_set_log_perf_only when both are set.
 * Independent of zonvie_core_set_log_enabled — caller must still enable
 * logging for any output to appear. */
ZONVIE_API void zonvie_core_set_log_scroll_only(zonvie_core *core, int enabled);

/* Verbose tier: when enabled is non-zero, the highest-frequency per-row /
 * per-glyph log lines ([perf] row_mode / row_mode_post, [shape_dump],
 * [glyph_quad]) are also emitted. Off by default because their formatting
 * and I/O cost is heavy enough to perturb the measured pipeline (~1-2ms per
 * flush). Independent of zonvie_core_set_log_enabled — caller must still
 * enable logging for any output to appear. */
ZONVIE_API void zonvie_core_set_log_verbose(zonvie_core *core, int enabled);

/* Enable ext_cmdline UI extension (must call before zonvie_core_start).
 * When enabled, cmdline is rendered as a separate external window. */
ZONVIE_API void zonvie_core_set_ext_cmdline(zonvie_core *core, int enabled);

/* Enable ext_popupmenu UI extension (must call before zonvie_core_start).
 * When enabled, popup menu events are sent to frontend callbacks. */
ZONVIE_API void zonvie_core_set_ext_popupmenu(zonvie_core *core, int enabled);

/* Enable ext_messages UI extension (must call before zonvie_core_start).
 * When enabled, message events are sent to frontend callbacks instead of
 * being rendered in the global grid. Messages are displayed as external
 * floating windows. */
ZONVIE_API void zonvie_core_set_ext_messages(zonvie_core *core, int enabled);

/* Enable ext_tabline UI extension (must call before zonvie_core_start).
 * When enabled, tabline_update events are sent to frontend callbacks
 * for Chrome-style tab rendering in titlebar. */
ZONVIE_API void zonvie_core_set_ext_tabline(zonvie_core *core, int enabled);

/* Enable ext_windows UI extension (must call before zonvie_core_start).
 * When enabled, Neovim external windows are rendered as separate OS windows. */
ZONVIE_API void zonvie_core_set_ext_windows(zonvie_core *core, int enabled);

/* Shader-input opt-in bits for zonvie_core_set_shader_inputs_enabled. */
#define ZONVIE_SHADER_INPUT_CELL_AGE  (1u << 0)
#define ZONVIE_SHADER_INPUT_CELL_TEXT (1u << 1)

/* Opt in to the shader cell inputs. `flags` is a bit set; 0 (the default)
   is off, and unknown bits are ignored. Each call replaces the whole set.
     ZONVIE_SHADER_INPUT_CELL_AGE  - the per-flush cell-age stamp list,
       delivered via on_cell_age_stamps (what a non-zero value meant before
       the bits existed).
     ZONVIE_SHADER_INPUT_CELL_TEXT - the per-row codepoints delivered via
       on_cell_text_row. The first flush after a call that sets this bit
       delivers every row of every surface.
   With a bit clear the core builds nothing for it and never fires its
   callback, so a shader that reads only iCellAge pays nothing for cell
   text. A shader that reads iCellText passes both bits. Frontends toggle
   this when a shader that reads the inputs is loaded or unloaded.
   `flags` are the frontend's own (its config.toml chain's). The core
   produces those ORed with the inputs of every chain defined from Neovim
   that was used: selected as the whole-surface chain or assigned to a
   window at least once since its name was defined
   (zonvie_shader_state.registry_input_flags). A chain that is only defined
   costs nothing; one that was used keeps its inputs on, so switching
   between chains does not switch them off and on. The core keeps that
   union itself:
   when a define, a first use, undefine or session reset changes it, the core switches
   its callbacks on or off, and when an input turns on it resends every row
   of every surface in a flush it runs itself on its RPC thread (no core
   lock held by the caller; the usual flush callbacks, grid lock held),
   before on_shader_chains_changed reports the change. A frontend therefore
   stores every on_cell_text_row / on_cell_age_stamps it receives and need
   not call this, force a resend or drive a flush when a defined chain
   changes the union. This call itself runs no flush: when it turns an
   input on, the rows go out at the next flush, so a frontend that wants
   them now calls zonvie_core_retry_flush after it. Every call makes the
   next flush resend every row's cell text, so call it only when the
   frontend's own flags changed. Takes the grid lock: not from inside a
   core callback. */
ZONVIE_API void zonvie_core_set_shader_inputs_enabled(zonvie_core *core, int32_t flags);

/* Process due message timeouts (including the throttled message float scroll)
 * and render-maintenance retries. Frontends
 * normally drive this from the one-shot deadline returned below so messages
 * and transient glyph failures recover while Neovim is idle. */
ZONVIE_API void zonvie_core_tick_msg_throttle(zonvie_core *core);

/* Returns milliseconds until the earliest pending message or render-
 * maintenance deadline, clamped to >= 0. Returns -1 if no timeout is armed.
 * Lets the frontend schedule a single one-shot timer instead of calling the
 * tick function every frame.
 * Non-blocking: returns -2 if the core's grid lock could
 * not be acquired without blocking. -2 must NOT be treated as "nothing
 * pending" (that is -1, a real answer) -- on -2 the caller should re-arm
 * its timer for a short fixed retry instead of trusting a stale value. */
ZONVIE_API int64_t zonvie_core_try_next_msg_timeout_ms(zonvie_core *core);

/* Report whether the pointer rests on a message ext_float window (grid -102 or
 * -103; any other grid_id is ignored). While hovered the view's auto-hide
 * countdown is stopped -- the user is reading it, or reaching for its copy
 * button -- and leaving restarts it at full length.
 * Both transitions move the earliest pending deadline, so the caller must
 * re-arm its one-shot timer from zonvie_core_try_next_msg_timeout_ms afterwards. */
ZONVIE_API void zonvie_core_set_msg_hover(zonvie_core *core, int64_t grid_id, int hovered);

/* The msg_show float's close button: hide it now, through the same path as
 * an expired auto-hide (on_external_window_close, on_msg_clear), including a
 * float with timeout 0 or one whose countdown the hovering pointer holds.
 * Runs the tick itself, so the callbacks fire inside this call under the
 * same rules as zonvie_core_tick_msg_throttle. No-op while nothing shows. */
ZONVIE_API void zonvie_core_dismiss_msg_show(zonvie_core *core);

/* Blur mode for the default background. When enabled:
 *  - default-background cells get alpha 0.5 (0 on the cmdline grid) instead
 *    of the zonvie_core_set_background_opacity value;
 *  - a surface root that hosts split/float layers stops emitting its
 *    default-background runs, so layers do not composite one translucent
 *    background over another.
 * Windows passes config window.blur; macOS always enables it for the second
 * effect, whatever window.blur is. */
ZONVIE_API void zonvie_core_set_blur_enabled(zonvie_core *core, int enabled);

/* Set inherit_cwd flag (must call before zonvie_core_start).
 * When enabled, child process inherits parent's CWD instead of $HOME. */
ZONVIE_API void zonvie_core_set_inherit_cwd(zonvie_core *core, int enabled);

/* Set the window background opacity used for the default background colour.
 * Clamped to [0.0, 1.0]; 1.0 (fully opaque) is the default. */
ZONVIE_API void zonvie_core_set_background_opacity(zonvie_core *core, float opacity);

/* Set glyph cache sizes for performance tuning.
 * ascii_size: cache size for ASCII chars (0-127) × 4 style combinations (default: 512, min: 128)
 * non_ascii_size: hash table size for non-ASCII chars (default: 256, min: 64)
 * Must be called before zonvie_core_start(). Ignored after start: resizing
 * frees caches the core thread reads during a flush. */
ZONVIE_API void zonvie_core_set_glyph_cache_size(zonvie_core *core, unsigned ascii_size, unsigned non_ascii_size);

/* Set glyph atlas texture size (square, both width and height).
 * size: atlas dimension in pixels (default: 2048, range: 1024-4096)
 * Must be called before zonvie_core_start(). Ignored after start. */
ZONVIE_API void zonvie_core_set_atlas_size(zonvie_core *core, unsigned size);

/* Create a new core instance.
   cb:             pointer to callback struct (may be NULL).
   callbacks_size: sizeof(zonvie_callbacks) as seen by the caller.
                   Allows the core to safely handle callers compiled
                   against an older (smaller) struct layout.
                   Must be non-zero when cb is non-NULL: a zero size cannot
                   bound the read, so the core installs no callbacks at all.
                   It cannot detect a layout change -- see abi_version.
   ctx:            opaque frontend context forwarded to all callbacks.
   Returns NULL when cb is non-NULL and cb->abi_version is not
   ZONVIE_CALLBACKS_ABI_VERSION. Nothing is logged in that case: on_log lives
   in the very struct whose layout is in doubt. */
ZONVIE_API zonvie_core *zonvie_core_create(zonvie_callbacks *cb, size_t callbacks_size, void *ctx);
/* Must be called from a lifecycle thread which is not currently executing a
   Zonvie callback. Calling destroy re-entrantly from a callback only requests
   shutdown and retains the handle to avoid self-join and callback-context
   use-after-free; the frontend must call destroy again later from its
   lifecycle thread to release the handle. That final call must occur only
   after the callback and the enclosing Core API invocation have both fully
   returned, with no other Core API call in flight. It must have exactly one
   externally serialized owner; concurrent lifecycle destroy calls are
   unsupported. No new API call may start after the callback-thread request,
   and no API may use the handle after a valid lifecycle-thread destroy
   returns. */
ZONVIE_API void zonvie_core_destroy(zonvie_core *core);

ZONVIE_API int zonvie_core_start(zonvie_core *core, const char *nvim_path, unsigned rows, unsigned cols);

/* Start in connect mode: attach to a running Neovim server at
   `listen_addr` instead of spawning a child. Same lifecycle and
   callbacks as `zonvie_core_start`; the only difference is the
   initial transport.

   Address formats by platform:
       POSIX (macOS, Linux): TCP "host:port" or Unix socket path
       Windows:              named pipe path, e.g. "\\\\.\\pipe\\nvim.31920.0"
                             (TCP and Unix sockets are not yet supported)

   Returns 0 on success, negative on error:
       -1 invalid handle, -2 thread spawn failed, -3 invalid address.
   Address validity is checked synchronously: parse failures and
   platform-unsupported forms (e.g. TCP on Windows) return -3 before
   the run loop is started. */
ZONVIE_API int zonvie_core_start_connect(
    zonvie_core *core,
    const uint8_t *listen_addr, size_t listen_addr_len,
    unsigned rows, unsigned cols);

/* Callback-safe. A callback-thread call requests shutdown without waiting;
   resource teardown is completed by a later lifecycle-thread stop/destroy. */
ZONVIE_API void zonvie_core_stop(zonvie_core *core);

/* Notify the core that actual layout dimensions are ready.
   Must be called from the UI thread after the renderer is initialized and the
   real rows/cols are computed. This unblocks the RPC thread so it sends
   nvim_ui_attach with the correct size, preventing Neovim from rendering the
   initial splash at the wrong position before a subsequent resize corrects it.
   Must be called after zonvie_core_start() (including devcontainer restarts). */
ZONVIE_API void zonvie_core_notify_layout_ready(zonvie_core *core, unsigned rows, unsigned cols);

/* Acquire / release the core's grid mutex from a frontend (UI) thread.
   Lets a frontend run a multi-step state mutation (e.g. font change +
   layout update + glyph cache invalidation) atomically with respect to
   the RPC thread's redraw cycle, in the same way that the in-flush
   onGuifont path is atomic.
   Every lock MUST be balanced with an unlock; while holding the lock,
   the caller MUST NOT call any core API that itself acquires grid_mu
   (use zonvie_core_update_layout_px_locked instead of the regular
   updateLayoutPx wrapper, etc.). */
ZONVIE_API void zonvie_core_lock_grid(zonvie_core *core);
ZONVIE_API void zonvie_core_unlock_grid(zonvie_core *core);

/* updateLayoutPx variant for callers that already hold grid_mu via
   zonvie_core_lock_grid. Skips the redraw_thread_id check and the
   internal grid_mu acquisition that the regular API performs. A standalone
   caller must request a full core flush after releasing grid_mu. */
ZONVIE_API void zonvie_core_update_layout_px_locked(
    zonvie_core *core,
    unsigned drawable_w_px,
    unsigned drawable_h_px,
    unsigned cell_w_px,
    unsigned cell_h_px
);

ZONVIE_API void zonvie_core_send_input(zonvie_core *core, const unsigned char *data, size_t len);

/* Monotonic timestamp (ns, unspecified origin) for perf-log correlation
 * across frontend/core stages. Only differences are meaningful. */
ZONVIE_API int64_t zonvie_core_perf_now_ns(void);

/* Build-time version string (from `git describe`), e.g. "v0.3.21" or
   "v0.3.21-9-g4eb0177". The returned pointer is static and null-terminated;
   never null. Not tied to a core instance. */
ZONVIE_API const char *zonvie_version(void);

/* Record the latest frontend input trace marker for redraw/flush correlation,
   without blocking. Drops the sample
   (no [perf_input] trace line for this seq) if the core's grid lock could
   not be acquired without blocking, rather than blocking the input-send
   path with the very lock this trace exists to measure contention on.
   Returns true if the sample was recorded. */
ZONVIE_API bool zonvie_core_try_note_input_trace(
    zonvie_core *core,
    uint64_t seq,
    int64_t sent_ns
);

/* Notify Neovim of window focus change via nvim_ui_set_focus.
   Triggers FocusGained/FocusLost autocommands in Neovim.
   gained: true when window gains focus, false when it loses focus */
ZONVIE_API void zonvie_core_set_focus(zonvie_core *core, bool gained);

/* Set a global Neovim option via nvim_set_option_value.
   Used by frontends to sync the effective `guifont` back to Neovim so
   `:set guifont?` reports what the frontend is actually rendering.
   name: option name (e.g. "guifont")
   value: option value string */
ZONVIE_API void zonvie_core_set_option_value(
    zonvie_core *core,
    const unsigned char *name,
    size_t name_len,
    const unsigned char *value,
    size_t value_len);

/* Send a command to Neovim via nvim_command RPC (does not show in cmdline).
   cmd: command string (e.g., "lua vim.notify('hello')")
   len: length of command string */
ZONVIE_API void zonvie_core_send_command(zonvie_core *core, const unsigned char *cmd, size_t len);

/* Open files: `:drop` with every path in one command, or with tab_per_file
   one `:tab drop` per path. `paths[i]` is `lens[i]` bytes of UTF-8, not
   escaped: the server escapes each with its own fnameescape(), so the rules
   are the server OS's (a remote or Windows nvim included). */
ZONVIE_API void zonvie_core_drop_paths(zonvie_core *core,
                                       const unsigned char *const *paths,
                                       const size_t *lens,
                                       size_t count,
                                       int tab_per_file);

/* Ask Neovim to close the window shown in grid_id, as a user closing an
   external OS window does (nvim_win_close under pcall, so a window that is
   already gone or is the last one raises nothing). The OS window itself is
   torn down when Neovim confirms, through on_external_window_close.
   Returns 1 when a request was sent, 0 when the grid has no Neovim window. */
ZONVIE_API int zonvie_core_request_win_close(zonvie_core *core, int64_t grid_id);

/* Set/update IME preedit (composition) text.
   text: UTF-8 preedit string; len: its byte length.
   target_start/target_end: UTF-8 byte offsets into text marking the clause
   being converted (highlighted distinctly). Pass target_start >= target_end
   when there is no target clause.
   Returns 1 if the core placed the preedit as an inline extmark (frontend
   should hide its own preedit overlay), 0 if the frontend should display the
   preedit itself (extmark mode disabled, or not in insert/replace mode). */
ZONVIE_API int zonvie_core_set_preedit(zonvie_core *core, const unsigned char *text, size_t len,
                                       size_t target_start, size_t target_end);

/* Clear any inline preedit extmark (call on IME commit or cancel). */
ZONVIE_API void zonvie_core_clear_preedit(zonvie_core *core);

/* Request graceful quit (called by frontend on window close button).
   This checks for unsaved buffers and calls on_quit_requested callback. */
ZONVIE_API void zonvie_core_request_quit(zonvie_core *core);

/* Confirm quit after user dialog (called after on_quit_requested).
   force: if non-zero, use :qa! (discard changes), otherwise :qa */
ZONVIE_API void zonvie_core_quit_confirmed(zonvie_core *core, int force);

/* Send raw data to child process stdin (for SSH password input).
   data: raw bytes to send (password + newline)
   len: number of bytes
   Used when on_ssh_auth_prompt callback is triggered. */
ZONVIE_API void zonvie_core_send_stdin_data(zonvie_core *core, const unsigned char *data, int len);



ZONVIE_API void zonvie_core_send_key_event(
    zonvie_core *core,
    uint32_t keycode,
    uint32_t mods,
    const unsigned char *chars_utf8, int chars_len,
    const unsigned char *chars_ignoring_mods_utf8, int chars_ign_len
);

ZONVIE_API void zonvie_core_resize(zonvie_core *core, unsigned rows, unsigned cols);

/* An external window's OS size, in its grid's cells: call on every OS resize.
 * The core keeps one nvim_ui_try_resize_grid out per window and sends the
 * newest size when Neovim answers the last, so a drag never queues stale
 * sizes. Up to 8 windows are coalesced at once; a 9th resizing at the same
 * time is sent as is, and zonvie_core_external_resize_outstanding answers 0
 * for it. Any thread; takes no core lock the core thread holds across a batch. */
ZONVIE_API void zonvie_core_try_resize_grid(zonvie_core *core, int64_t grid_id, unsigned rows, unsigned cols);

/* 1 when an OS size other than rows x cols is queued or unanswered for
 * grid_id: the window is at a size its grid has not reached, and framing it
 * to rows x cols (a grid_resize that answered an older request) would make it
 * jump back. Pass the grid's current size to ask "is any resize pending". */
ZONVIE_API int zonvie_core_external_resize_outstanding(zonvie_core *core, int64_t grid_id, unsigned rows, unsigned cols);

/* --- Smooth scrolling support --- */

/* Grid info for hit-testing (which grid is under the cursor) */
typedef struct zonvie_grid_info {
    int64_t grid_id;
    int64_t zindex;
    /* The surface cell holding the layer's drawn top-left corner: its
     * placement, except an east-anchored scale_view float (on_grid_font)
     * keeps its placed right edge, so start_col is the column its drawn
     * left edge falls in. */
    int32_t start_row;
    int32_t start_col;
    int32_t rows;
    int32_t cols;
    /* Viewport margins (rows/cols NOT part of scrollable area, e.g. winbar) */
    int32_t margin_top;
    int32_t margin_bottom;
    int32_t margin_left;
    int32_t margin_right;
    /* Total buffer line count for this grid (from win_viewport), 0 if unknown.
     * Lets a frontend decide logical scrollability (line_count > content rows)
     * without a blocking viewport query on the input path. */
    int64_t line_count;
    /* For float sub-grids, the grid this float is anchored to (1 = editor/global).
     * Lets a frontend route smooth-scroll following: a window-anchored float
     * follows only that window, not any window it merely overlaps. */
    int64_t anchor_grid;
    /* 1 if this float tracks the buffer, so it may pixel-shift with the parent's
     * smooth scroll: nvim_win_get_config reports relative='win' with a bufpos
     * (Neovim re-places exactly those floats as their window scrolls). 0 until
     * the core has that answer, and for every other float, which must not
     * pixel-shift. */
    int32_t follows_scroll;
    /* 1 if this grid is an external (separate top-level) window. Such grids are
     * reported with start (0,0) and must be excluded from main-window hit-testing. */
    int32_t is_external;
    /* win_float_pos' mouse_enabled: 0 for a float that refuses the mouse. A
     * hit test MUST skip such a grid — Neovim rejects an event addressed to it
     * without re-resolving, so naming it swallows the event. */
    int32_t mouse_enabled;
    /* Which surface composites this grid: 1 for the main window, its own id
     * for an external window, and the HOST's id for a float anchored inside
     * one; 0 when no surface draws it (a broken anchor chain). A grid placed
     * by another surface reports start_row/start_col in that surface's space,
     * so a frontend must not hit-test it as its own. */
    int64_t placed_by_surface;
    /* This grid's `z` in the layer list its surface last published through
     * on_surface_layout (0 for a surface root, and for a grid not yet
     * published). Larger is drawn on top: the one answer to which of two
     * grids is in front, so no consumer re-derives the draw order. */
    int64_t layer_z;
    /* The grid's own rows: the unit margin_* and the scrollability rule
     * (line_count > grid_rows - margins) are in. Equal to `rows` unless the
     * grid is drawn in its own font (on_grid_font), when `rows`/`cols` are its
     * footprint in surface cells, the unit start_row/start_col and hit tests
     * use. */
    int32_t grid_rows;
    /* Where the grid's layer is drawn on the surface that places it, in
     * surface pixels: the x_px / y_px of its zonvie_layer, from the state of
     * this snapshot. 0 for a surface root. On the plain cell lattice this is
     * start_col / start_row in cells; under split islands a float sits where
     * its anchor puts it, which no cell of grid 1 names, so a hit test of a
     * float there uses this rect (x_px, y_px, cols x rows cells):
     * zonvie_core_resolve_pointer_px. */
    int32_t x_px;
    int32_t y_px;
} zonvie_grid_info;

/* Where message boxes (ext-float messages, the toast, the minis) are placed.
   Surfaces are 1 for the main window, else an external window's root grid id.
   `cursor_surface` draws the cursor's grid (msg_pos = window). The anchor is
   the cursor's grid walked out of floats to the window it hangs off, grid 1
   when that chain breaks; its cells are on `anchor_surface` (msg_pos = grid). */
typedef struct zonvie_msg_anchor {
    int64_t cursor_surface;
    int64_t anchor_surface;
    int64_t anchor_grid;
    int32_t start_row;
    int32_t start_col;
    int32_t rows;
    int32_t cols;
} zonvie_msg_anchor;

/* The anchor the last flush published, from the state that flush held, so a
   message is placed against the layout it was sent with. Takes a lock of its
   own, never the grid lock: safe from the UI thread while a flush runs.
   False before the first flush of a session. */
ZONVIE_API bool zonvie_core_msg_anchor(zonvie_core *core, zonvie_msg_anchor *out);

/* Where the main surface draws the anchor of the buffer-completion popup
   that is showing (ZONVIE_GRID_ID_POPUPMENU), in surface pixels, while split
   islands lay that surface out. The popup's on_external_window gives the
   anchor as a global cell (start_row, start_col), which a frontend turns
   into start_col * cell_w, start_row * cell_h; under split islands the
   surface is off that lattice, and an anchor in a float is on no cell of the
   split map either (a float is drawn in plain cells from where its own
   anchor puts it). This is the pixel to use in place of that product: the
   top-left of a global cell whose left and bottom edges are the anchor
   cell's (the anchor cell's own top-left, unless its grid has a font of its
   own), where the anchor's layer draws it. Everything else about the
   placement (below the cell or flipped above it, the horizontal shift) is
   unchanged.

   Returns 1 and fills the outputs only while such a popup is showing, its
   anchor is on the main surface, and split islands are on. Returns 0,
   outputs untouched, otherwise (split islands off, cmdline completion, an
   anchor in an external window, no popup): place from the cell as before.

   The value is set in the flush that shows the popup, before its
   on_external_window, from that flush's layout, and cleared when the popup
   hides. Lock-free; any thread. Read it when on_external_window for the
   popup arrives to pair it with that placement. */
ZONVIE_API int zonvie_core_popupmenu_anchor_px(zonvie_core *core, int32_t *out_x_px, int32_t *out_y_px);

/* Move the tab at from_idx (0-based) to the drop insertion index drop_idx of
   the tab list before the move, as one command that also makes it current.
   Returns false, sending nothing, when the drop leaves it where it is. */
ZONVIE_API bool zonvie_core_tab_move(zonvie_core *core, uint32_t from_idx, uint32_t drop_idx, uint32_t tab_count);

/* Move the only window of tab tab_idx (0-based) into an external window. A
   tab with a split is refused with a warning from Neovim. */
ZONVIE_API void zonvie_core_externalize_tab(zonvie_core *core, uint32_t tab_idx);

/* The grid a surface's scrollbar should show: the cursor's grid when this
   surface composites it, and the surface's own root otherwise. `surface_id` is
   1 for the main window and the grid id of an external window for its own.
   The main window's root, grid 1, has no viewport under multigrid, so with the
   cursor elsewhere the main window gets the last of its window grids the
   cursor was in, while that grid is still shown there.

   Both frontends used to ask for grid -1 on the main window — the cursor's
   grid, wherever it was — so moving the cursor into an external window made
   the main window's knob follow content it does not draw. Both asked an
   external window for its own root, so a float that window hosts scrolled
   without moving the knob beside it.

   Returns 1 and fills `out_grid` on success, 0 when the core's grid lock was
   held; on 0 the caller leaves its knob where it is. */
ZONVIE_API int zonvie_core_try_scrollbar_grid(
    zonvie_core *core,
    int64_t surface_id,
    int64_t *out_grid);

/* Viewport info for scrollbar rendering */
typedef struct zonvie_viewport_info {
    int64_t grid_id;      /* Grid ID (1 = global grid) */
    int64_t topline;      /* First visible line (0-based) */
    int64_t botline;      /* First line below window (exclusive) */
    int64_t line_count;   /* Total lines in buffer */
    int64_t curline;      /* Current cursor line */
    int64_t curcol;       /* Current cursor column */
    int64_t scroll_delta; /* Screen rows scrolled since last update. Counts
                             displayed rows, not buffer lines: with 'wrap' a
                             one-line scroll reports every row the view moved,
                             and under 'smoothscroll' it reports single rows
                             while topline stays put. Positive = scrolled down. */
} zonvie_viewport_info;

/* Get viewport info for a specific grid (for scrollbar rendering).
   Returns 1 if found, 0 if not found or grid has no viewport info. */
ZONVIE_API int zonvie_core_get_viewport(
    zonvie_core *core,
    int64_t grid_id,
    zonvie_viewport_info *out_viewport
);

/* Non-blocking version of zonvie_core_get_viewport for input/render paths.
   Returns 1 if found, 0 if not found, or -1 if the grid lock could not be
   acquired (caller should reuse its last cached value). */
ZONVIE_API int32_t zonvie_core_try_get_viewport(
    zonvie_core *core,
    int64_t grid_id,
    zonvie_viewport_info *out_viewport
);

/* zonvie_core_try_scrollbar_grid and zonvie_core_get_viewport for a callback
   the core runs inside a flush (on_flush_end), where its grid lock is held:
   they read without locking, so they always answer, and with the state that
   flush commits. A frontend that takes the scrollbar's viewport there draws
   the knob with the rows it belongs to, with no second frame for it.
   Call ONLY from such a callback. _scrollbar_grid_locked returns the grid;
   _get_viewport_locked returns 1 if found, 0 if the grid has no viewport. */
ZONVIE_API int64_t zonvie_core_scrollbar_grid_locked(zonvie_core *core, int64_t surface_id);
ZONVIE_API int32_t zonvie_core_get_viewport_locked(
    zonvie_core *core,
    int64_t grid_id,
    zonvie_viewport_info *out_viewport
);

/* Whether the view of grid_id moved in the batch being flushed: a win_viewport
   of the batch carried a nonzero scroll_delta. A row shift that arrives
   without it is an edit moving rows (a line deleted or opened) rather than a
   scroll, which a frontend easing its scrolls should land at once.
   Reads grid state without locking: call ONLY from a callback the core runs
   inside a flush (on_grid_scroll, on_grid_row_scroll). */
ZONVIE_API bool zonvie_core_grid_view_moved_locked(zonvie_core *core, int64_t grid_id);

/* A window's text area in its grid, in cells: below a winbar and a float's
   top border, right of the gutter and a float's left border. */
typedef struct zonvie_hscroll_region {
    uint32_t row;
    uint32_t rows;
    uint32_t col;
    uint32_t cols;
} zonvie_hscroll_region;

/* What a flush did to a grid's sideways view. cols_delta > 0: 'leftcol' grew,
   the content moved left. */
typedef struct zonvie_hscroll_shift {
    int32_t cols_delta;
    zonvie_hscroll_region region;
} zonvie_hscroll_shift;

/* What the flush being committed shifted grid_id's text area sideways by.
   Neovim scrolls sideways by resending rows, so no row shift announces it:
   a frontend easing the scroll (zonvie_hscroll_ease, zonvie_frontend.h) asks
   here before it replaces the grid's rows. False, *out untouched, when
   'leftcol' did not move, the text area changed with it, 'wrap' is on, or
   zonvie_core_set_horizontal_scroll_report is off.
   The shift is known from a report Neovim sends ahead of the rows. Where
   Neovim redraws before its WinScrolled autocmd runs (a redraw forced from
   a script), the report trails the rows and the shift is attributed to the
   flush after them.
   Reads grid state without locking: call ONLY from a callback the core runs
   inside a flush. */
ZONVIE_API bool zonvie_core_grid_horizontal_shift_locked(zonvie_core *core, int64_t grid_id, zonvie_hscroll_shift *out);

/* Borrow 'smoothscroll' for a grid's window while a trackpad gesture runs, and
   hand it back when it ends (enable=0).

   A 'wrap'ped window can otherwise only move a whole buffer line at a time,
   however many screen rows that line occupies — one wheel event books
   'mousescroll' rows and moves every row those lines span. With 'smoothscroll'
   the quantum is one screen row and a wheel event moves exactly the
   'mousescroll' count, so a sub-cell scroll model's booking and the movement it
   gets back agree.

   The previous value is stashed in a window variable and restored from it, so a
   restore arriving twice is harmless. Windows without 'wrap' are skipped: the
   option does nothing there.

   No-op off macOS and Linux (the frontends with sub-cell trackpad scrolling).
   Returns 1 when the request was issued, 0 when it could not be (grid lock
   busy, or no window known for the grid yet) — the caller must try again, which
   matters most for the restore. */
ZONVIE_API int32_t zonvie_core_set_gesture_smooth_scroll(
    zonvie_core *core,
    int64_t grid_id,
    bool enable
);

/* Get list of visible grids for hit-testing.
   Returns number of grids written (up to max_count).
   Global grid (id=1) is always included first. */
ZONVIE_API size_t zonvie_core_get_visible_grids(
    zonvie_core *core,
    zonvie_grid_info *out_grids,
    size_t max_count
);

/* Non-blocking complete visible-grid snapshot for fixed-capacity caches.
   On success, returns the number of initialized entries in out_grids and
   writes the total visible-grid count from the same grid-lock snapshot to
   out_total_count. A return value smaller than *out_total_count means the
   output was truncated. max_count may be zero with out_grids=NULL for a
   count-only query, and must not exceed INT32_MAX.

   Returns -1 when the grid lock is busy or any argument is invalid. On -1,
   out_grids and *out_total_count are left unchanged. There is deliberately no
   blocking counterpart: render/input callers should retain their last complete
   cache rather than stall behind redraw. */
ZONVIE_API int32_t zonvie_core_try_get_visible_grids_complete(
    zonvie_core *core,
    zonvie_grid_info *out_grids,
    size_t max_count,
    size_t *out_total_count
);

/* Get current cursor position.
   Returns cursor row and column (0-based) in out_row and out_col.
   Returns the grid_id of the cursor: 1 = global grid, a window grid, or
   ZONVIE_GRID_ID_CMDLINE while the cursor is on the external cmdline. */
ZONVIE_API int64_t zonvie_core_get_cursor_position(
    zonvie_core *core,
    int32_t *out_row,
    int32_t *out_col
);

/* Non-blocking version of zonvie_core_get_cursor_position.
   Returns the grid_id of the cursor on success, or -2 if the core's grid
   lock could not be acquired without blocking, or if core is null
   (a cursor grid_id may be negative -- ZONVIE_GRID_ID_CMDLINE -- but is
   never -2, so compare against -2 exactly, not < 0). Note this
   differs from the blocking zonvie_core_get_cursor_position above, which
   reserves -1 specifically for a null core. */
ZONVIE_API int64_t zonvie_core_try_get_cursor_position(
    zonvie_core *core,
    int32_t *out_row,
    int32_t *out_col
);

/* Get Neovim window handle (winid) for a grid.
   Pass grid_id=-1 to get the winid for the cursor's current grid.
   Returns 0 if the mapping is not available. */
ZONVIE_API int64_t zonvie_core_get_win_id(zonvie_core *core, int64_t grid_id);

/* Get current mode name (e.g., "normal", "insert", "terminal").
   Returns a thread-local null-terminated snapshot. Do not free. The pointer
   remains valid until the next call on the same thread.
   Returns empty string if core is null. */
ZONVIE_API const char* zonvie_core_get_current_mode(zonvie_core *core);

/* Get/set option_as_meta value (0=both, 1=none, 2=only_left, 3=only_right).
   Settable via config (initial) or RPC notification "zonvie_option_as_meta" (runtime). */
ZONVIE_API uint8_t zonvie_core_get_option_as_meta(zonvie_core *core);
ZONVIE_API void zonvie_core_set_option_as_meta(zonvie_core *core, uint8_t value);

/* Rows one mouse-wheel event scrolls: the 'ver' component of Neovim's
   'mousescroll'. Reported by an auto-injected reporter and refreshed when the
   option changes, so sub-cell scrolling can account an event as the N rows it
   is actually worth. 'ver:0' disables mouse scrolling in Neovim altogether —
   it is not a page-relative setting — and reports 0, as does a null core.
   The reporter is installed on every platform. */
ZONVIE_API uint32_t zonvie_core_get_mousescroll_ver(zonvie_core *core);

/* Columns one horizontal wheel event scrolls: the 'hor' component of
   'mousescroll', from the same reporter. 'hor:0' reports 0, as does a null
   core. */
ZONVIE_API uint32_t zonvie_core_get_mousescroll_hor(zonvie_core *core);

/* Check if cursor is visible.
   Returns false during busy_start, true after busy_stop. */
ZONVIE_API bool zonvie_core_is_cursor_visible(zonvie_core *core);

/* Non-blocking combined read of current mode name + cursor visibility.
   Copies the null-terminated mode name into out_mode_buf (truncated to fit
   buf_len, including the terminator) and writes cursor visibility to
   *out_cursor_visible. Unlike zonvie_core_get_current_mode, the string is
   copied while the lock is held rather than returning a pointer into core
   memory that could be concurrently rewritten after unlock.
   Returns 1 on success, -1 if the core's grid lock could not be acquired
   without blocking (caller should keep using its last-known cached
   mode/visibility in that case). -1 is also returned for invalid arguments
   (null core, null out_mode_buf, buf_len == 0, or null out_cursor_visible)
   -- these share the busy sentinel rather than a distinct value since no
   caller is expected to pass invalid arguments in practice. */
ZONVIE_API int32_t zonvie_core_try_get_mode_state(
    zonvie_core *core,
    char *out_mode_buf,
    size_t buf_len,
    bool *out_cursor_visible
);

/* Get current cursor blink parameters (in milliseconds).
   Blinks when blink_on and blink_off are both non-zero (see zonvie_blink).
   blink_wait: time before blink starts (0 = start at once)
   blink_on: cursor visible time during blink cycle
   blink_off: cursor hidden time during blink cycle
   Non-blocking. On success, fills
   all three out params and returns true. On busy, leaves every out param
   UNTOUCHED (no "safe default" is written) -- callers should pre-seed the
   out params with their own last-known values before calling, so an
   untouched param naturally means "serve the cached value". Returns false
   if the lock could not be acquired without blocking, or core is null. */
ZONVIE_API bool zonvie_core_try_get_cursor_blink(
    zonvie_core *core,
    uint32_t *out_blink_wait_ms,
    uint32_t *out_blink_on_ms,
    uint32_t *out_blink_off_ms
);

/* Send mouse scroll event to Neovim.
   direction: "up", "down", "left", or "right"
   modifier: "" or combination of "S" (shift), "C" (ctrl), "A" (alt), "D" (super/command)
   grid_id: target grid (1 = global grid). Grids -102 and -103 (the message
   floats) are scrolled by the core, not sent. A -102 scroll can be throttled
   into a message deadline, so re-arm the one-shot timer from
   zonvie_core_try_next_msg_timeout_ms afterwards.
   row, col: position within the grid */
ZONVIE_API void zonvie_core_send_mouse_scroll(
    zonvie_core *core,
    int64_t grid_id,
    int32_t row,
    int32_t col,
    const char *direction,
    const char *modifier
);

/* Scroll view to specified line number (1-based).
   If use_bottom is true, positions line at screen bottom (zb), otherwise at top (zt).
   Used for scrollbar dragging.
   grid_id: the window to scroll — the surface whose scrollbar was dragged, not
   whichever one holds the cursor. Pass -1 for the cursor's window. */
ZONVIE_API void zonvie_core_scroll_to_line(
    zonvie_core *core,
    int64_t grid_id,
    int64_t line,
    bool use_bottom
);

/* --- Horizontal scrollbar support --- */

/* Ask the core to keep every window's sideways view (zonvie_horizontal_view_info)
   up to date, by a reporter it installs in Neovim. `level`:
     ZONVIE_HSCROLL_REPORT_OFF    no reporter.
     ZONVIE_HSCROLL_REPORT_VIEW   for a horizontal scrollbar: content_cols is
                                  the longest shown line, a line past 4096
                                  bytes counting by its first 4096. A text
                                  change measures the lines it changed. A
                                  scroll measures nothing: content_cols keeps
                                  its last value until the view has been still
                                  for ZONVIE_HSCROLL_SETTLE_MS. No flush follows
                                  that late report: a frontend drawing the bar
                                  reads the view again ZONVIE_HSCROLL_REREAD_MS
                                  after it last updated the bar.
     ZONVIE_HSCROLL_REPORT_SHIFT  for easing a sideways scroll without the bar:
                                  nothing is measured and text changes are not
                                  followed. content_cols is then only a lower
                                  bound, leftcol + text_cols; the shift
                                  (zonvie_core_grid_horizontal_shift_locked) is
                                  reported as under VIEW.
   Any other value reads as VIEW. Call before zonvie_core_start; the value is
   read when the UI attaches. Off by default. */
#define ZONVIE_HSCROLL_REPORT_OFF 0
#define ZONVIE_HSCROLL_REPORT_VIEW 1
#define ZONVIE_HSCROLL_REPORT_SHIFT 2
#define ZONVIE_HSCROLL_SETTLE_MS 120
#define ZONVIE_HSCROLL_REREAD_MS 200
ZONVIE_API void zonvie_core_set_horizontal_scroll_report(zonvie_core *core, int level);

/* A window's sideways view, all in display columns. */
typedef struct zonvie_horizontal_view_info {
    int64_t grid_id;
    int64_t leftcol;      /* First text column shown, 0-based. */
    int64_t text_cols;    /* Columns of the window that show text: its width
                             less the gutter. */
    int64_t content_cols; /* Display width of the longest line the window
                             shows (topline..botline); 0 under 'wrap', where
                             nothing scrolls sideways. */
    int64_t textoff_cols; /* The gutter (number, sign, fold columns). */
} zonvie_horizontal_view_info;

/* The sideways view of grid_id's window (-1: the cursor's grid). Returns 1
   and fills *out when known; 0 when the grid has no window, the reporter has
   not described it yet, or zonvie_core_set_horizontal_scroll_report is off;
   -1 when the grid lock is busy (reuse the last value). On 0 and -1 *out is
   untouched. A report reaches the core before the flush whose rows it
   describes. */
ZONVIE_API int32_t zonvie_core_try_get_horizontal_view(
    zonvie_core *core,
    int64_t grid_id,
    zonvie_horizontal_view_info *out);

/* zonvie_core_try_get_horizontal_view for a callback the core runs inside a
   flush (see zonvie_core_get_viewport_locked): no lock taken, never -1. */
ZONVIE_API int32_t zonvie_core_get_horizontal_view_locked(
    zonvie_core *core,
    int64_t grid_id,
    zonvie_horizontal_view_info *out);

/* Scroll grid_id's window (-1: the cursor's) sideways so display column
   `leftcol` (0-based, negative taken as 0) is its first text column. Used for
   horizontal scrollbar dragging and paging; pass
   zonvie_core_hscrollbar_drag_leftcol's or _page_leftcol's result.
   Neovim keeps the cursor in view, so the cursor moves as it does under
   Neovim's own horizontal wheel: to the longest shown line when its own line
   ends left of the new view, then to the nearest column inside the view.
   No effect on a window under 'wrap'. */
ZONVIE_API void zonvie_core_scroll_to_leftcol(zonvie_core *core, int64_t grid_id, int64_t leftcol);

/* Scroll a window by one page using Neovim's native <C-f>/<C-b>.
   grid_id: target grid (-1 for cursor grid / current window).
   forward: true for page down, false for page up. */
ZONVIE_API void zonvie_core_page_scroll(
    zonvie_core *core,
    int64_t grid_id,
    bool forward
);

/* Legacy: the message float scroll retry is a core deadline served by
   zonvie_core_tick_msg_throttle, and frontends no longer call this.
   Sends the pending scroll if due; returns true while one is still pending. */
ZONVIE_API bool zonvie_core_process_pending_msg_scroll_retry_needed(
    zonvie_core *core
);

/* Send mouse input event to Neovim (click, drag, release).
   button: "left", "right", "middle", "x1", "x2"
   action: "press", "drag", "release"
   modifier: "" or combination of "S" (shift), "C" (ctrl), "A" (alt), "D" (super/command)
   grid_id: target grid (1 = global grid)
   row, col: position within the grid */
ZONVIE_API void zonvie_core_send_mouse_input(
    zonvie_core *core,
    const char *button,
    const char *action,
    const char *modifier,
    int64_t grid_id,
    int32_t row,
    int32_t col
);

/* 1 while 'mousemoveevent' is on, else 0: lets a caller skip working out the
   cell of a motion zonvie_core_send_mouse_move would drop. A 0 forgets the
   last cell, as that call does while the option is off, so ask once per
   motion and skip the call on 0. Lock-free; any thread. */
ZONVIE_API int32_t zonvie_core_wants_mouse_move(zonvie_core *core);

/* Pointer motion with no mouse button held, for Neovim's 'mousemoveevent'.
   Call on every such motion over a grid cell; the core sends
   nvim_input_mouse("move", "", modifier, grid_id, row, col) only while
   'mousemoveevent' is on (tracked from option_set) and only when
   (grid_id, row, col) differs from the last cell it sent, so the caller
   need not filter. A motion while the option is off, any button event sent
   with zonvie_core_send_mouse_input, and a new Neovim session forget that
   cell.
   grid_id / row / col: the cell a press at the pointer would name
   (zonvie_core_resolve_pointer_px, then the grid's cell as for a press).
   Do not call while any button is held, whoever took its press (motion under
   a press sent to Neovim is a "drag" via zonvie_core_send_mouse_input), nor
   over frontend chrome (tabline, sidebar, a scrollbar while it takes
   presses). A gap between split cards is no chrome: it names the separator
   or statusline cell of grid 1, as for a press.
   modifier: as for zonvie_core_send_mouse_input; NULL is "".
   Lock-free and allocation-free until a send; any thread. */
ZONVIE_API void zonvie_core_send_mouse_move(
    zonvie_core *core,
    const char *modifier,
    int64_t grid_id,
    int32_t row,
    int32_t col
);

// Notify view/cell pixel metrics to core.
// Core computes rows/cols and sends nvim_ui_try_resize internally (with suppression).
ZONVIE_API void zonvie_core_update_layout_px(
    zonvie_core *core,
    uint32_t drawable_w_px,
    uint32_t drawable_h_px,
    uint32_t cell_w_px,
    uint32_t cell_h_px
);

// Non-blocking version of zonvie_core_update_layout_px, for callers that must
// not stall (e.g. drag-resize on the UI thread) if the core thread is
// mid-flush holding grid_mu. Returns false ("busy", grid_mu not acquired) if
// the caller must retry shortly -- unlike a read-only trace, a resize is a
// write that must not be silently dropped on contention. A NULL core returns
// true (nothing to do); "busy" is reserved for genuine lock contention, so a
// caller can retry on false without risking an infinite loop.
//
// screen_cols folds zonvie_core_set_screen_cols into the same lock: pass 0 to
// keep the value last supplied, or a display-derived cell count to replace
// it. Calling the blocking
// zonvie_core_set_screen_cols afterwards would re-acquire grid_mu and negate
// the non-blocking guarantee. cmdline_default_cols folds
// zonvie_core_set_cmdline_default_cols in for the same reason; 0 keeps the
// current value.
//
// Safe to call from a redraw callback on the core thread: that path applies
// the layout under the already-held grid_mu and skips the flush retry, which
// the in-progress batch performs anyway.
ZONVIE_API bool zonvie_core_try_update_layout_px(
    zonvie_core *core,
    uint32_t drawable_w_px,
    uint32_t drawable_h_px,
    uint32_t cell_w_px,
    uint32_t cell_h_px,
    uint32_t screen_cols,
    uint32_t cmdline_default_cols
);

// Set screen width in cells (for cmdline max width).
// This should be called when screen size or cell size changes. The value
// survives layout updates and sessions; until one is supplied, or after 0,
// the main grid's cols stand in.
ZONVIE_API void zonvie_core_set_screen_cols(zonvie_core *core, uint32_t cols);

/* Split islands' card sizes in device pixels (zonvie_config_values.
   window_split_islands): the margin round the cards, the padding between a
   card's edge and its grid, and the gap between two cards. */
typedef struct zonvie_split_islands_metrics {
    int32_t margin_px;
    int32_t padding_px;
    int32_t gap_px;
} zonvie_split_islands_metrics;

/* Turn split islands on with `m`, or off with NULL; call again when the
   scale changes. The main grid is then sized from the drawable less the
   cards' gaps, margin and padding (the frontend keeps passing the full grid
   area to zonvie_core_update_layout_px), split layers are placed in their
   cards, and on_surface_cards reports the cards. A negative metric, or
   gap + 2 * padding <= 0, turns them off. Any thread but a callback's. */
ZONVIE_API void zonvie_core_set_split_islands(zonvie_core *core, const zonvie_split_islands_metrics *m);

// Set the cmdline's default width in cells: the width it shows before its
// content needs more, clamped up by zonvie_core_set_screen_cols. Only the
// frontend knows the window chrome beside the cmdline grid, so it derives this
// from the main window width. Pass 0 to fall back to the main grid's width.
ZONVIE_API void zonvie_core_set_cmdline_default_cols(zonvie_core *core, uint32_t cols);

// Get highlight colors by group name (e.g., "Search", "Normal").
// Returns 1 if found, 0 if not found.
// fg_rgb and bg_rgb are output parameters (0x00RRGGBB format).
ZONVIE_API int zonvie_core_get_hl_by_name(
    zonvie_core *core,
    const char* name,
    uint32_t* fg_rgb,
    uint32_t* bg_rgb
);

// Batched version of zonvie_core_get_hl_by_name: looks up `count` group
// names under a single grid_mu acquisition instead of one lock round-trip
// per name. names/out_fg_rgb/out_bg_rgb/out_found must each have length
// count. A null entry in names writes 0/0/0 to its out slots rather than
// leaving them untouched, so the out arrays may be passed uninitialized.
// Returns 1 on success, 0 if core/arrays are null.
ZONVIE_API int zonvie_core_get_hl_by_names_batch(
    zonvie_core *core,
    const char *const *names,
    uint32_t *out_fg_rgb,
    uint32_t *out_bg_rgb,
    int *out_found,
    size_t count
);

// Return Neovim default background color as 0x00RRGGBB.
// Safe to call from within callbacks (no lock acquisition).
ZONVIE_API uint32_t zonvie_core_get_default_bg(zonvie_core *core);

// Check whether an external grid originated from a floating window
// (nvim_open_win with external=true) vs a regular split externalized by ext_windows.
// Returns 1 if float-origin external, 0 otherwise.
ZONVIE_API int zonvie_core_is_float_external(zonvie_core *core, int64_t grid_id);

// Get the current emoji cluster context during flush.
// Returns a pointer to the cluster scalars (uint32_t codepoints) and writes the
// count to *out_len.  Valid only during on_rasterize_glyph callbacks.
// Returns NULL with *out_len=0 when no cluster context is active, and while a
// text cluster (below) is active.
ZONVIE_API const uint32_t *zonvie_core_get_emoji_cluster(zonvie_core *core, uint8_t *out_len);

// Get the current text cluster context during flush: the scalar passed to
// on_rasterize_glyph (a base the primary font lacks) followed by its combining
// marks. Rasterize the whole cluster as one glyph image, shaped with the font
// chosen for the base scalar, so the marks land where that font places them.
// Valid only during on_rasterize_glyph callbacks. Returns NULL with *out_len=0
// when no text cluster context is active.
ZONVIE_API const uint32_t *zonvie_core_get_text_cluster(zonvie_core *core, uint8_t *out_len);

// Query whether post-process bloom glow is currently enabled (lock-free atomic read).
// Safe to call from any thread (including the draw thread) without locking grid_mu.
ZONVIE_API bool zonvie_core_get_glow_enabled(zonvie_core *core);

// Query the glow bloom intensity (0.0–1.0) for the post-process composite pass (lock-free atomic read).
// Safe to call from any thread.
ZONVIE_API float zonvie_core_get_glow_intensity(zonvie_core *core);

// Query `vim.g.zonvie_glow.radius` as a multiplier (0.33–2.0) on the blur's
// tap offsets. A Dual Kawase chain has a fixed depth, so a radius can only
// change how far each tap reaches; multiply the half-pixel offset of every
// downsample and upsample tap by this. The default radius returns exactly 1.0.
// Safe to call from any thread.
ZONVIE_API float zonvie_core_get_glow_radius_scale(zonvie_core *core);

// Read the current drawable/cell layout stored in core.
// Intended for use from on_flush_end callback (grid_mu is held, so the
// returned values match exactly what was used for the flush's NDC computation).
// Any output pointer may be NULL if the caller does not need that value.
ZONVIE_API void zonvie_core_get_layout(
    zonvie_core *core,
    uint32_t *out_drawable_w_px,
    uint32_t *out_drawable_h_px,
    uint32_t *out_cell_w_px,
    uint32_t *out_cell_h_px
);

// ========================================================================
// Message routing API
// ========================================================================

// Message event type
typedef enum {
    ZONVIE_MSG_EVENT_MSG_SHOW = 0,
    ZONVIE_MSG_EVENT_MSG_SHOWMODE = 1,
    ZONVIE_MSG_EVENT_MSG_SHOWCMD = 2,
    ZONVIE_MSG_EVENT_MSG_RULER = 3,
    ZONVIE_MSG_EVENT_MSG_HISTORY_SHOW = 4,
} zonvie_msg_event;

// Result of routing a message
typedef struct {
    zonvie_msg_view_type view;
    float timeout;  // auto-hide after this many seconds; 0 = no auto-hide
} zonvie_route_result;

// Load config from file path, and apply what the core owns: [performance]
// cache and atlas sizes (only before zonvie_core_start; ignored after) and
// [input] option_as_meta.
// Returns 1 on success, 0 on failure.
ZONVIE_API int zonvie_core_load_config(
    zonvie_core *core,
    const char* path
);

// Route a message to the appropriate view based on config.
// Returns the view type and timeout for the given event, kind, and line count.
// line_count is used for min_lines/max_lines filters in routing rules.
ZONVIE_API zonvie_route_result zonvie_core_route_message(
    zonvie_core *core,
    zonvie_msg_event event,
    const char* kind,
    unsigned line_count
);

// ========================================================================
// Standalone config API (independent of zonvie_core)
// ========================================================================

typedef struct zonvie_config zonvie_config;

typedef struct zonvie_config_values {
    // font
    /* Newline-separated candidate list in the same form the
       `on_guifont` callback delivers:
           "<name>\t<size>[\t<features>]\n<name>\t<size>...".
       Built from [font] family with the same parsing rules as nvim's
       `guifont` (comma-separated, backslash escapes, per-entry `:hN`
       for size, `+ss01`/`-liga`/`cv02=3` for OpenType features).
       Entries without `:hN` inherit `font_size`. The frontend should
       try each candidate in order and pick the first one that loads
       on the system. */
    const char* font_family;
    float font_size;
    int32_t font_linespace;
    /* True when the user explicitly set [font] family / size in config.toml.
       Frontends should prefer config over nvim's default `guifont` (which
       nvim sends at ui_attach even when the user hasn't set one). */
    bool font_family_explicit;
    bool font_size_explicit;
    // window
    bool window_blur;
    float window_opacity;
    int32_t window_blur_radius;
    // scrollbar
    bool scrollbar_enabled;
    const char* scrollbar_show_mode;
    float scrollbar_opacity;
    float scrollbar_delay;
    // ext features
    bool cmdline_external;
    bool cmdline_copy_button;
    bool popup_external;
    bool messages_external;
    bool messages_copy_button;
    int32_t messages_ext_float_pos; // 0=window, 1=grid, 2=display
    int32_t messages_mini_pos;      // 0=window, 1=grid, 2=display
    bool tabline_external;
    const char* tabline_style;
    const char* tabline_sidebar_position;
    int32_t tabline_sidebar_width;
    bool tabline_agent_indicator;
    bool tabline_agent_notification;
    bool tabline_cards;
    bool tabline_card_provider;
    bool windows_external;
    // neovim
    const char* neovim_path;
    bool neovim_ssh;
    const char* neovim_ssh_host;      /* NULL if not set */
    int32_t neovim_ssh_port;          /* 0 if not set */
    const char* neovim_ssh_identity;  /* NULL if not set */
    // log
    bool log_enabled;
    const char* log_path;             /* NULL if not set */
    bool log_perf_only;               /* true = drop non-[perf...] lines */
    bool log_scroll_only;             /* true = [perf...] + [scroll_debug] only */
    bool log_verbose;                 /* true = also emit per-row/per-glyph lines */
    // performance
    int32_t perf_glyph_cache_ascii;
    int32_t perf_glyph_cache_non_ascii;
    int32_t perf_hl_cache_size;
    int32_t perf_shape_cache_size;
    int32_t perf_atlas_size;
    // ime
    bool ime_disable_on_activate;
    bool ime_disable_on_modechange;
    uint8_t ime_option_as_meta;  // 0=both, 1=none, 2=only_left, 3=only_right
    // shaders (custom post-process). Path array accessed via
    // zonvie_config_get_shader_count / zonvie_config_get_shader_path.
    bool shader_enabled;
    uint8_t shader_post_process;  // 0=after_bloom, 1=before_bloom, 2=replace_bloom
    bool shader_preserve_alpha;   // keep terminal alpha through the shader bridge
    // input
    bool input_swap_colon_semicolon;  // swap `:` and `;` on single keypresses
    // server (single-instance file open). single_instance is Windows-only and
    // read directly from the parsed config by the Windows frontend, so it is
    // not exposed here.
    const char* server_open_mode;  // "tab" or "current"
    // scroll
    uint8_t scroll_large_jump;  // ZONVIE_LARGE_JUMP_PARTIAL or ZONVIE_LARGE_JUMP_SNAP
    // window: 0 = native titlebar, 1 = hidden (no band, buttons on hover,
    // editor edge to edge), 2 = unified (band kept, drawn by the frontend).
    // 0 and 2 draw the main window's grid in a rounded card on a ground colour.
    uint8_t window_titlebar_style;
    // scrollbar: 0 = overlay (drawn over the grid), 1 = column (a strip beside it)
    uint8_t scrollbar_layout;
    // window: island_mode = "split" under a unified titlebar (any other style
    // keeps one editor card, or none): every split window of the main window
    // in a card of its own. The frontend then hands the core its card metrics
    // (zonvie_core_set_split_islands) and draws the cards on_surface_cards gives.
    bool window_split_islands;
    // scrollbar: horizontal = true with the bar enabled. A second bar along
    // the bottom of each surface shows the sideways view of a 'nowrap' window
    // (zonvie_horizontal_view_info). It always stands in a strip of its own
    // under the grid, whatever scrollbar_layout says. The frontend then calls
    // zonvie_core_set_horizontal_scroll_report before starting the core.
    bool scrollbar_horizontal;
    // scroll: ease the rows a key, the wheel or a command scrolls. False: land
    // them at once. On macOS and Linux a trackpad gesture follows the finger
    // either way.
    bool scroll_animation;
} zonvie_config_values;

/* Load config from TOML file. path may be NULL for defaults only.
   Returns opaque handle; call zonvie_config_destroy when done.
   Strings in zonvie_config_values are valid until zonvie_config_destroy. */
ZONVIE_API zonvie_config* zonvie_config_load(const char* path);

/* Get flat config values from handle. */
ZONVIE_API zonvie_config_values zonvie_config_get_values(const zonvie_config* config);

/* Free config handle and all associated memory. */
ZONVIE_API void zonvie_config_destroy(zonvie_config* config);

/* Number of custom shader passes configured in [shaders].paths. */
ZONVIE_API uint32_t zonvie_config_get_shader_count(const zonvie_config* config);

/* Get the i-th custom shader path. Returns NULL if index is out of range.
   String is valid until zonvie_config_destroy. */
ZONVIE_API const char* zonvie_config_get_shader_path(const zonvie_config* config, uint32_t index);

/* Non-blocking check whether a cell's highlight has a URL attribute.
   Returns: 1 = has url, 0 = no url, -1 = lock unavailable.
   Use from UI thread to avoid blocking when core is in handleRedraw. */
ZONVIE_API int32_t zonvie_core_try_cell_has_url(
    zonvie_core *core, int64_t grid_id, int32_t row, int32_t col);

/* Non-blocking extraction of a grid's rendered text as UTF-8 (no NUL is
   written). Rows are joined with '\n', each row is trimmed of trailing
   blanks, leading/trailing blank rows are dropped, and a wide glyph's
   continuation cell contributes nothing.
   Returns the byte length the full text needs, or -1 when the grid lock is
   unavailable. When the return value is <= out_cap, out_buf holds the
   complete text; otherwise retry with a buffer of the returned size.
   Use from the UI thread: a blocking lock would deadlock against
   handleRedraw callbacks that wait on the UI thread. */
ZONVIE_API intptr_t zonvie_core_try_get_grid_text(
    zonvie_core *core, int64_t grid_id, uint8_t *out_buf, size_t out_cap);

/* Invalidate glyph cache, shape cache, and atlas state.
   Call when frontend font/scale parameters change outside of guifont flow.
   Precondition: the caller holds the core's grid lock -- either on the core
   thread inside a flush callback (e.g. on_flush_begin, on_atlas_upload), or
   on another thread holding it via zonvie_core_lock_grid. Mutates the atlas
   packer, the glyph caches and grid dirty state.
   Triggers on_atlas_create callback to recreate atlas texture. */
ZONVIE_API void zonvie_core_invalidate_glyph_cache(zonvie_core *core);

/* Abort the current flush cycle.
   Call from on_flush_begin or on_flush_end when the frontend cannot accept
   this flush (e.g. no free buffer set, or a late buffer commit failed), or
   from any callback invoked within the flush (on_atlas_create,
   on_atlas_upload, on_rasterize_glyph*, on_shape_text_run) when it failed to
   do its work. Always on the core thread, during a flush.
   Sets an internal flag that causes the flush pipeline to skip vertex generation,
   atlas operations, and vertex submission when called before those stages.
   on_flush_end is still called (via defer) so the frontend can clean up.
   The frontend must keep its last committed frame: the core does not resend
   everything. An on_flush_begin abort sends nothing and changes no accounting.
   A later abort restores the row accounting of the committed frame, and the
   next flush resends only the rows this attempt sent plus rows changed since.
   If that accounting could not be journaled (allocation failure), and on a
   core-side hard failure (atlas corruption, vertex budget violation) instead
   invalidates all accounting and marks every grid dirty. */
ZONVIE_API void zonvie_core_abort_flush(zonvie_core *core);

/* Mark the current UI session failed after a frontend-side fixed physical
   rendering-resource budget rejects capacity provisioning. Frontend physical
   storage is independent of the core's logical vertex budgets because
   buffering and copy-on-write may retain multiple copies. A core-valid frame
   is therefore not guaranteed to fit every frontend's physical representation.
   This is terminal for the session; callers must not schedule another flush
   retry. */
ZONVIE_API void zonvie_core_fail_render_budget(zonvie_core *core);

/* Returns true when the flush that JUST ran could not recover from an atlas
   reset: rows already dispatched in this bracket carry pre-reset UVs. The
   first reset during any grid's rows or cursor restarts the emission of
   every grid (rows and cursor) inside the same bracket, so a row may be
   sent more than once per bracket and the last send wins; only a second
   reset in the same flush, or one left pending by an abort, sets this.
   Call from on_flush_end, BEFORE committing, while grid_mu is still held.
   When true, the frontend must cancel this flush's commit entirely (same
   handling as an allocation failure: cancel brackets instead of
   publishing) — committing would present vertices sampling the wrong
   (freshly repacked) atlas for one frame. The core has already scheduled a
   corrected full resend for the next flush; cancelling here only prevents
   showing the corrupted frame, no data is lost. */
ZONVIE_API bool zonvie_core_flush_had_atlas_corruption(zonvie_core *core);

/* Returns true when the flush that JUST ran was aborted — either by an
   explicit frontend zonvie_core_abort_flush() call, or by an internal Zig
   error (e.g. OOM growing a persistent composition buffer) caught inside
   onFlush itself. Call from on_flush_end, BEFORE committing, while grid_mu
   is still held. When true, the frontend must cancel this flush's commit —
   whatever partial write-set was composed before the abort is incomplete
   and must not be presented as a full frame. Dirty state is preserved
   either way, so cancelling loses no data; call zonvie_core_retry_flush
   once frontend capacity recovers (or after an internal-error backoff) to
   resend it. */
ZONVIE_API bool zonvie_core_flush_was_aborted(zonvie_core *core);

/* Returns false when the last abort was a fixed resource-limit violation.
   Such a flush must be cancelled but not scheduled for automatic retry. */
ZONVIE_API bool zonvie_core_flush_is_retryable(zonvie_core *core);

/* Retry a flush that was previously aborted via zonvie_core_abort_flush.
   Flushes are normally driven by incoming Neovim redraw batches; an abort
   preserves dirty state but does NOT by itself cause another flush attempt.
   If the condition that caused the abort (no free buffer set, OOM) clears
   with no further redraw event arriving, content would stay unflushed
   forever without this. Call once frontend capacity is recovered — a
   one-shot retry timer armed right after the abort (matching the existing
   grid_mu-contention retry idiom) is the expected usage pattern.
   Calls onFlush() unconditionally — it already short-circuits into
   near-zero work when nothing is actually dirty (main, cursor, or any
   subgrid/external state), same as any no-op Neovim redraw batch. */
ZONVIE_API void zonvie_core_retry_flush(zonvie_core *core);

/* Same effect as zonvie_core_retry_flush, for a caller that ALREADY holds
   grid_mu via zonvie_core_lock_grid. This allows a frontend retry timer to
   acquire grid_mu, revalidate that its retry generation is still current,
   and execute the flush without reopening a race against a normal redraw.
   The caller must release grid_mu with zonvie_core_unlock_grid afterward.
   MUST NOT be called from any callback inside on_flush_begin/on_flush_end:
   the nested flush would close the outer one's vertex budget transaction. */
ZONVIE_API void zonvie_core_retry_flush_locked(zonvie_core *core);

/* Force every grid to be treated as dirty on the next flush attempt.
   For failures discovered outside the on_flush_begin/on_flush_end transaction,
   after onFlush has returned and already cleared its dirty state. Call
   zonvie_core_retry_flush afterward (or rely on the next Neovim redraw) to
   actually drive the next attempt.
   Takes grid_mu itself — call ONLY from a context that does not already
   hold it (e.g. a main-thread retry timer). Do NOT call from
   on_flush_begin/on_flush_end, on_grid_row_scroll or any other callback run
   inside a flush (core/RPC thread, grid_mu held for the entire handleRedraw
   duration) — use zonvie_core_force_resend_locked there instead, or this
   self-deadlocks on the non-recursive grid_mu. */
ZONVIE_API void zonvie_core_force_resend(zonvie_core *core);

/* Same effect as zonvie_core_force_resend, for callers that ALREADY hold
   grid_mu: on_flush_begin/on_flush_end, on_grid_row_scroll, and the other
   callbacks the core runs inside a flush. */
ZONVIE_API void zonvie_core_force_resend_locked(zonvie_core *core);

/* zonvie_core_force_resend for one surface (1 = the main window, otherwise
   an external grid id): for a frontend that just created the window for
   `surface_id` after the on_external_window flush, whose rows and layout it
   could not place. Other surfaces keep their dirty state. Takes grid_mu, with
   the same calling restrictions as zonvie_core_force_resend. */
ZONVIE_API void zonvie_core_force_resend_surface(zonvie_core *core, int64_t surface_id);

#ifdef __cplusplus
}
#endif
