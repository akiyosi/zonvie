#pragma once
/* Helpers both frontends call to share an implementation, not part of the
   contract between the core and a frontend (zonvie_core.h). They take no core
   handle and hold no state of the core's: geometry, layout, parsing and the
   small per-surface state machines that both frontends used to write out
   themselves. The Windows frontend calls the same code as Zig. */
#include "zonvie_core.h"

#ifdef __cplusplus
extern "C" {
#endif

/* ---------------------------------------------------------------------------
   Row-scroll blit arithmetic.

   Where a GPU row-scroll copy reads and writes, how far it may go inside the
   frontend's back texture, which band it vacates, and which rows the caller
   must redraw. Stateless: the answer depends only on the geometry passed in,
   so these take no core handle.

   The scrolled rectangle is a sub-rectangle of the back texture at
   (origin_x_px, origin_y_px), width_px wide: origin zero and the full drawable
   width for a whole surface, the layer's own origin and width for one layer.

   The row count a scroll callback reports can outlive the texture -- a window
   shrink, or a guifont/linespace change growing the cell height before
   try_resize round-trips -- so row_end is clamped to the rows that fit below
   the origin, and the copy, the vacated band and the dirty expansion all stop
   at that same clamped row. Getting that wrong leaves part of the band the
   blit cleared blank until the next full redraw. */
typedef struct zonvie_row_scroll_plan {
    /* The scrolled rectangle's left edge, which the encoder copies at. */
    int32_t origin_x_px;
    /* The top edge, already folded into every Y below. Subtract it to draw
       under a layer transform, whose pixel space starts at the origin. */
    int32_t origin_y_px;
    int32_t src_y_px;
    int32_t dst_y_px;
    int32_t copy_w_px;
    int32_t copy_h_px;
    /* The band the copy vacated, which the caller clears to the background. */
    int32_t clear_top_px;
    int32_t clear_bottom_px;
    /* row_end clamped to the texture: where the blit stopped. */
    uint32_t clamped_row_end;
    /* Rows the caller must redraw: the band vacated by an accumulated delta D,
       plus another D for rows an intermediate scroll step copied and a later
       one overwrote, which are stale in the back buffer. Half-open and
       grid-local -- rows are numbered within the scroll region, which
       origin_y_px moves the pixels of but does not renumber. */
    uint32_t dirty_row_start;
    uint32_t dirty_row_end;
} zonvie_row_scroll_plan;

/* Fills *out and returns true when a blit is worth encoding. False means the
   caller redraws the region from scratch instead: no shift, a shift that fills
   or exceeds the region, a degenerate geometry, or a rectangle with nothing
   left inside the texture. *out is untouched when false. */
ZONVIE_API bool zonvie_core_row_scroll_plan_make(
    uint32_t row_start,
    uint32_t row_end,
    int32_t rows_delta,
    int32_t origin_x_px,
    int32_t origin_y_px,
    int32_t width_px,
    int32_t texture_width_px,
    int32_t texture_height_px,
    int32_t row_height_px,
    zonvie_row_scroll_plan *out
);

/* The rows to redraw when the blit never ran: nothing was shifted, so every
   row of the scroll region is stale and the core will not re-send them (it
   vacates only the band, assuming the frontend shifts the rest). Half-open and
   grid-local like dirty_row_start/dirty_row_end, still stopping at the rows
   that fit below origin_y_px. False when nothing of the region is inside the
   texture; the out params are untouched then. */
ZONVIE_API bool zonvie_core_row_scroll_dirty_rows_without_blit(
    uint32_t row_start,
    uint32_t row_end,
    int32_t origin_y_px,
    int32_t texture_height_px,
    int32_t row_height_px,
    uint32_t *out_row_start,
    uint32_t *out_row_end
);

/* A vertical span of surface pixels, [top_px, bottom_px). */
typedef struct zonvie_damage_band {
    int32_t top_px;
    int32_t bottom_px;
} zonvie_damage_band;

/* The bands a partial frame redraws. `spans` are the surface pixels owed (a
   layer's changed rows, a moved layer's old and new extent, the rows a row
   scroll left stale), clamped to [0, surface_height_px). Spans are widened by
   one row each way and joined into bands written to `out`; the count is
   returned. A frame repaints each band whole: every layer that meets it, back
   to front, draws the rows zonvie_core_damage_band_layer_rows names, clipped
   to the band. That equals a full redraw for glyph ink crossing at most one
   row boundary. Bands span the whole surface width, so a lower layer's repaint
   needs no separate propagation to the layers over it. Bands closer than
   three rows are joined, so no layer row reaches two of them. When
   `out_capacity` is too small the last band absorbs the rest. `out` must be
   non-NULL with `out_capacity` >= 1: otherwise 0 is returned, which reads as
   "nothing damaged". */
ZONVIE_API size_t zonvie_core_damage_bands(
    const zonvie_damage_band *spans,
    size_t span_count,
    int32_t row_height_px,
    int32_t surface_height_px,
    zonvie_damage_band *out,
    size_t out_capacity
);

/* The rows of a layer one band repaints, inclusive: those meeting the band
   widened by one row each way. False when none; the out params are untouched
   then. */
ZONVIE_API bool zonvie_core_damage_band_layer_rows(
    zonvie_damage_band band,
    int32_t origin_y_px,
    uint32_t layer_rows,
    int32_t row_height_px,
    uint32_t *out_first_row,
    uint32_t *out_last_row
);

/* The band of `bands` a layer's `row` is drawn in, the one
   zonvie_core_damage_band_layer_rows names it for. False when none. */
ZONVIE_API bool zonvie_core_damage_band_for_layer_row(
    const zonvie_damage_band *bands,
    size_t band_count,
    int32_t origin_y_px,
    uint32_t row,
    int32_t row_height_px,
    zonvie_damage_band *out_band
);

/* Inclusive row ranges naming the damage an accepted per-layer row-scroll blit
   does to a layer drawn on top of it. Each range is valid only when its
   has_* flag is non-zero.

   The blit rewrites every pixel of its rectangle R. For a layer M above it:
   M's own pixels inside R moved, so every row of M meeting R is redrawn
   (above_*); and what they covered moved with them, so the rows of the
   scrolled layer they were dragged into (under_*) plus the rows those pixels
   came from (shifted_*, the same rows shifted back by rows_delta) are redrawn
   from the scrolled layer's vertices. Both ranges come from a pixel
   intersection, so a layer off the cell grid gets both rows a boundary
   straddles. Only layers ABOVE need this: R lies inside the scrolled layer's
   own rectangle, and a marked layer repaints after it, which is screen order. */
typedef struct zonvie_over_blit_rows {
    uint32_t above_first;
    uint32_t above_last;
    uint32_t under_first;
    uint32_t under_last;
    uint32_t shifted_first;
    uint32_t shifted_last;
    uint32_t has_above;
    uint32_t has_under;
    uint32_t has_shifted;
} zonvie_over_blit_rows;

/* Fills *out and returns true when the covering layer's rectangle meets the
   blit's. False means it does not and there is nothing to mark; *out is
   untouched then. `plan` is a plan zonvie_core_row_scroll_plan_make filled,
   and the covering layer's origin is in the same pixel space as its
   origin_x_px/origin_y_px. */
ZONVIE_API bool zonvie_core_row_scroll_over_blit_rows(
    const zonvie_row_scroll_plan *plan,
    int32_t rows_delta,
    int32_t above_left_px,
    int32_t above_top_px,
    uint32_t above_rows,
    uint32_t above_cols,
    int32_t cell_width_px,
    int32_t row_height_px,
    zonvie_over_blit_rows *out
);

/* A row scroll staged for one grid, waiting for the flush that will spend it.
   col_start/col_end are the columns the shift covers: the macOS main surface
   stages a shift only when it spans the full width and redraws otherwise, and
   a caller that does not track columns passes the whole grid. */
typedef struct zonvie_row_scroll {
    int32_t row_start;
    int32_t row_end;
    int32_t col_start;
    int32_t col_end;
    int32_t rows_delta;
    int32_t total_rows;
    int32_t total_cols;
} zonvie_row_scroll;

typedef struct zonvie_row_scroll_merge {
    /* What the caller stages in place of whatever it held. */
    zonvie_row_scroll staged;
    /* A region the staged one displaced, whose rows the caller must mark dirty
       because nothing will move their pixels now. Meaningful only when
       has_superseded is non-zero: that is false when the incoming shift
       continued the staged one, and when the displaced region was empty. */
    zonvie_row_scroll superseded;
    uint32_t has_superseded;
    uint32_t reserved;
} zonvie_row_scroll_merge;

/* Fold a new row scroll into whatever is already staged for the same grid.
   Two shifts of the SAME region in one flush are one shift and their deltas
   add; two shifts of DIFFERENT regions are not, and the displaced one's rows
   come back in `superseded` for the caller to repaint.

   `existing` is null when nothing is staged. Returns false, leaving *out
   untouched, only when `incoming` or `out` is null. */
ZONVIE_API bool zonvie_core_row_scroll_merge(
    const zonvie_row_scroll *existing,
    const zonvie_row_scroll *incoming,
    zonvie_row_scroll_merge *out
);

/* The cursor's rectangle on a surface, in surface pixels with y down; right
   and bottom are exclusive. Both frontends computed this from the cursor's
   grid-local vertices themselves, and the Windows main driver twice (an
   integer rectangle for present damage, a float one for the shader uniform);
   one bounds now. */
typedef struct zonvie_cursor_rect {
    float left;
    float top;
    float right;
    float bottom;
} zonvie_cursor_rect;

/* Fills *out with the vertex box moved by (origin_x_px, origin_y_px) -- the
   origin that places the cursor's grid on the surface, a layer origin plus
   any viewport offset. False, leaving *out untouched, when count is 0. */
ZONVIE_API bool zonvie_core_cursor_rect(
    const zonvie_vertex *verts,
    size_t count,
    float origin_x_px,
    float origin_y_px,
    zonvie_cursor_rect *out
);

/* Where a pointer lands, filled by zonvie_core_resolve_pointer_grid. `row`
   and `col` are in the named grid's own cells. */
typedef struct zonvie_pointer_hit {
    int64_t grid_id;
    int32_t row;
    int32_t col;
} zonvie_pointer_hit;

/* Which grid a pointer at (row, col) of `surface_id` names, out of the grids
   the caller already has. `surface_id` is 1 for the main window and the grid
   id of an external window for its own surface.

   The rule this applies was written out in each frontend and the two drifted:
   one hit-tested floats another surface hosts, the other ignored the mouse
   flag and the scrollability rule. It skips an external grid, a grid some
   other surface composites, and a grid that refuses the mouse; it takes the
   front-most of what is left by (layer_z, grid_id): the order its surface
   last published.

   `require_scrollable` is the wheel's extra rule: a float showing all of its
   content does not capture scroll, and is skipped so a scrollable grid beneath
   it still takes the event. Pass 0 for a click.

   Pure — no core pointer, no lock — so it is safe on the input path with the
   non-blocking cached grid snapshot. Returns 1 and fills `out` on a hit, 0
   when nothing matches; on 0 the caller keeps its own surface's grid and the
   position it was given. */
ZONVIE_API int zonvie_core_resolve_pointer_grid(
    const zonvie_grid_info *grids,
    size_t count,
    int64_t surface_id,
    int32_t row,
    int32_t col,
    int require_scrollable,
    zonvie_pointer_hit *out);

/* Which grid is under surface pixel (x_px, y_px) of `surface_id`: one call
   for the pixel -> grid step of a click or a wheel event, on the cell
   lattice and under split islands.

   `map` is the main surface's split map (on_surface_cards) while split
   islands lay that surface out and `surface_id` is 1; NULL otherwise (an
   external window, split islands off). `cell_w_px` x `cell_h_px` is the cell
   the surface's layers are drawn in.

     - map NULL: the pixel's cell is (floor(y_px / cell_h_px),
       floor(x_px / cell_w_px)) and the answer is exactly
       zonvie_core_resolve_pointer_grid's for that cell.
     - map given: each grid is hit where it is drawn. A float
       (zonvie_grid_info.zindex > 0) is hit inside its layer's rect, exactly
       cols x rows cells from (zonvie_grid_info.x_px, y_px), half-open: it is
       drawn in plain cells from where its anchor puts it, so over a gap its
       cell box (start_row / start_col) and its drawn box are a gap apart.
       A split window and the root are hit by the cell that owns the pixel:
         * inside a window's card (its grid, its statusline row when that
           is in the card, its four paddings, the slack a stretched card
           covers, and the margin beyond a card at the surface's edge): a
           cell of that window, the nearest to the pixel; from its
           statusline row down, the statusline cell. Every pixel of a card's
           drawn rect belongs to the card's own window, never to the
           neighbour across the gap.
         * anywhere else: zonvie_split_map_cell_at's cell. The gap between
           two cards is the separator or statusline cell that parts them
           (grid 1), so a press there starts Neovim's window resize; the
           drag that follows reports zonvie_split_map_drag_cell_at's cell.
           Needs a gap > 0 px: with none, no pixel is the separator's.
       Skipped grids, the wheel's rule and the front-most choice are
       zonvie_core_resolve_pointer_grid's.

   `out` names the grid and the pointer's cell in it: for a float under a
   map, its plain cell under the pixel; otherwise the cell less the grid's
   start_row / start_col. Under a map the pixel may lie outside the named
   window's layer (in its card's padding): `out` is then the window's edge
   cell, always inside the grid. A caller that eases scrolls or draws the
   grid in its own font still takes the cell from the grid's layer
   (zonvie_core_pointer_cell_in_grid), and must then keep a press, a release
   or a wheel event at row / col >= 0: Neovim reads a negative row as a drag
   past the window's edge and scrolls.

   Pure, no lock. Returns 1 and fills `out` on a hit; 0, `out` untouched,
   when nothing matches or a cell size is 0. */
ZONVIE_API int zonvie_core_resolve_pointer_px(
    const zonvie_grid_info *grids,
    size_t count,
    int64_t surface_id,
    const zonvie_split_map *map,
    int32_t x_px,
    int32_t y_px,
    uint32_t cell_w_px,
    uint32_t cell_h_px,
    int require_scrollable,
    zonvie_pointer_hit *out);

/* The cell a pixel names inside a grid drawn in its own font. local_* is
   relative to the layer's origin. The layer is extent_* large; the grid on it
   is rows x cols of cell_* cells (pass 0 for a size the caller does not have:
   the layer decides, rows = extent_h / cell_h). scroll_offset_px is how far
   down the grid's rows are drawn by a sub-row scroll ease: it is undone only
   inside the scrolling band, the rows between margin_top and margin_bottom.
   A point in the leftover margin clamps to the last row/column. A negative
   coordinate stays negative so a drag past the edge keeps its meaning.
   Pure, no lock. */
ZONVIE_API void zonvie_core_pointer_cell_in_grid(
    float local_x_px, float local_y_px, float scroll_offset_px,
    uint32_t cell_w_px, uint32_t cell_h_px,
    uint32_t extent_w_px, uint32_t extent_h_px,
    int32_t rows, int32_t cols,
    int32_t margin_top, int32_t margin_bottom,
    int32_t *out_row, int32_t *out_col);

/* How a viewport's scrollbar should look, filled by
   zonvie_core_scrollbar_metrics. Fractions, not pixels: the track rectangle
   and a minimum knob height are chrome and stay with the frontend. */
typedef struct zonvie_scrollbar_metrics {
    /* 1 when the buffer holds more lines than the viewport shows. */
    uint8_t is_scrollable;
    /* Where the knob sits along its travel: 0 at the top, 1 at the bottom.
       Defined even when nothing scrolls, where it is 0. */
    double scroll_position;
    /* How much of the track the knob covers, 0..1. */
    double knob_proportion;
} zonvie_scrollbar_metrics;

/* Whether a viewport needs a scrollbar and where its knob sits.

   `botline` is exclusive, and Neovim reports it past `line_count` for a window
   showing the region beyond the last line.

   Both frontends had this arithmetic written out and their answers differed at
   three corners: a zero-row viewport (one called it scrollable), a window
   showing its whole buffer (one reported `topline` as the position rather than
   0), and a window scrolled past EOF (neither clamped, and one drew its knob
   below the bottom of its own track).

   Pure — no core pointer, no lock. */
ZONVIE_API void zonvie_core_scrollbar_metrics(
    int64_t topline,
    int64_t botline,
    int64_t line_count,
    zonvie_scrollbar_metrics *out);

/* Where a knob dragged to `ratio` of its travel (0 top, 1 bottom) asks the
   window to scroll, filled by zonvie_core_scrollbar_drag_target. */
typedef struct zonvie_scrollbar_drag_target {
    /* 1-based buffer line to bring to the edge `use_bottom` names. */
    int64_t line;
    /* 1 to align `line` with the window's bottom (zb), 0 with its top (zt).
       The lower half of the travel aligns to the bottom, the only way the
       last line of the buffer can be reached. */
    uint8_t use_bottom;
} zonvie_scrollbar_drag_target;

/* The line a knob at `ratio` of its travel names, for a viewport reported as
   (topline, botline exclusive, line_count). `ratio` is clamped to 0..1.
   Pass the result to zonvie_core_scroll_to_line.

   Pure — no core pointer, no lock. */
ZONVIE_API void zonvie_core_scrollbar_drag_target(
    double ratio,
    int64_t topline,
    int64_t botline,
    int64_t line_count,
    zonvie_scrollbar_drag_target *out);

/* The horizontal bar's knob for a window whose text area is text_cols wide,
   shows from display column leftcol (0-based) and whose longest shown line is
   content_cols wide (zonvie_horizontal_view_info). scroll_position is 0 at
   the left end of the travel, 1 at the right.
   Not scrollable exactly when the longest line fits and the view is at column
   0, and for text_cols <= 0. Neovim lets a view scroll past the longest line;
   the track then stands for the columns up to the view's right edge, so the
   knob stays inside it, at the right end.

   Pure — no core pointer, no lock. */
ZONVIE_API void zonvie_core_hscrollbar_metrics(
    int64_t leftcol,
    int64_t text_cols,
    int64_t content_cols,
    zonvie_scrollbar_metrics *out);

/* The leftcol a horizontal knob at `ratio` of its travel (0 left, 1 right;
   clamped, NaN is 0) names, for the view zonvie_core_hscrollbar_metrics
   describes: the knob drawn at that call's scroll_position names the leftcol
   it was given. Pass the result to zonvie_core_scroll_to_leftcol.

   Pure — no core pointer, no lock. */
ZONVIE_API int64_t zonvie_core_hscrollbar_drag_leftcol(
    double ratio, int64_t leftcol, int64_t text_cols, int64_t content_cols);

/* The leftcol a press on the track beside the knob asks for: the text width
   less two columns toward `forward` (right), never below 0 and never past
   the column that brings the longest line's end to the right edge (a view
   already past it stays).

   Pure — no core pointer, no lock. */
ZONVIE_API int64_t zonvie_core_hscrollbar_page_leftcol(
    bool forward, int64_t leftcol, int64_t text_cols, int64_t content_cols);

/* One OS window for the window-layout plan: top-left origin, Y growing down,
   in whatever unit the frontend uses (only comparisons and top-left positions
   matter, so a Y-up frontend passes y = -maxY). `id` is the frontend's own. */
typedef struct zonvie_win_frame {
    int64_t id;
    double x;
    double y;
    double w;
    double h;
} zonvie_win_frame;

enum {
    ZONVIE_WIN_LAYOUT_MOVE = 0,         /* arg: direction 0=down 1=up 2=right 3=left */
    ZONVIE_WIN_LAYOUT_EXCHANGE = 1,     /* count: Nth in reading order (1-based); 0 = next, or previous from the last */
    ZONVIE_WIN_LAYOUT_ROTATE = 2,       /* arg: 0 = forward; count < 0 refused, reduced mod n */
    ZONVIE_WIN_LAYOUT_RESIZE_EQUAL = 3, /* average sizes, top-left corners kept */
};

/* Plan a window-layout operation (win_move / win_exchange / win_rotate /
   win_resize_equal) over `frames` IN PLACE: each frame keeps its id and gets
   the position and size it should take. Returns true when the frontend should
   apply them. `row_band` is how far apart two centres may be and still read as
   one row in reading order (macOS uses 20pt; Windows the same scaled).
   At most 64 frames; more is refused.

   Pure — no core pointer, no lock — so it may be called from the callback that
   delivered the event, grid_mu held or not. */
ZONVIE_API bool zonvie_core_win_layout_plan(
    int32_t op,
    int32_t arg,
    int32_t count,
    int64_t source_id,
    double row_band,
    zonvie_win_frame *frames,
    size_t frame_count);

/* The index into `frames` of the window win_move_cursor lands on from
   `source_id`: the count-th nearest in `direction` (count 0 = 1; past the last
   candidate, the nearest), else the nearest overall. -1 when none. Pure. */
ZONVIE_API int64_t zonvie_core_win_layout_find(
    int64_t source_id,
    int32_t direction,
    int32_t count,
    const zonvie_win_frame *frames,
    size_t frame_count);

/* The top edge of an external popupmenu window, Y growing downward: below
   the anchor cell (anchor_top + anchor_height) when the popup ends at or
   above ref_bottom — the bottom of the window the anchor is in — else above
   the anchor (anchor_top - popup_height) when that starts at or below
   screen_top, else below. Neovim's own popupmenu flips on the editor's room,
   not the screen's.

   Pure — no core pointer, no lock. */
ZONVIE_API int32_t zonvie_core_popupmenu_top(
    int32_t anchor_top,
    int32_t anchor_height,
    int32_t popup_height,
    int32_t ref_bottom,
    int32_t screen_top);

/* Parse a comma-separated OpenType feature list ("+liga,-calt,ss01=2,zero")
   into out_features, whose entries have the layout of zonvie_font_feature
   (zonvie_hbft.h: char tag[4]; int32_t value). Writes at most cap entries and
   returns how many. Tokens that are not a feature are skipped.

   Pure — no core pointer, no lock. */
ZONVIE_API size_t zonvie_core_parse_font_features(
    const char *list, size_t len, void *out_features, size_t cap);

/* Read one "<name>\t<size>[\t<features>]" line of a font candidate list (the
   on_guifont payload, or the config font_family list): the name is
   line[0..*out_name_len], the feature list line[*out_features_offset..] of
   *out_features_len bytes. The size is the line's unless size_explicit
   ([font] size wins over guifont) or the line carries none, then default_pt.
   Returns false for a line with no name or no size field.

   Pure — no core pointer, no lock. */
ZONVIE_API bool zonvie_core_parse_font_candidate(
    const char *line, size_t len, float default_pt, bool size_explicit,
    size_t *out_name_len, float *out_point_size,
    size_t *out_features_offset, size_t *out_features_len);

/* A saved window origin kept inside an area (the work area of the monitor
   holding it): each axis clamped to [area_min, area_max - size]. The axes
   carry no direction, so Y may grow up or down.

   Pure — no core pointer, no lock. */
ZONVIE_API void zonvie_core_clamp_window_origin(
    int32_t x, int32_t y, int32_t w, int32_t h,
    int32_t area_min_x, int32_t area_min_y,
    int32_t area_max_x, int32_t area_max_y,
    int32_t *out_x, int32_t *out_y);

/* The left edge of an external popupmenu window: anchor_left - text_inset
   (so the popup's text lines up with the anchor column), shifted left to end
   at screen_right when it would run past it -- as Neovim's own popupmenu
   does -- and never left of screen_left. Any unit, X growing rightward.

   Pure — no core pointer, no lock. */
ZONVIE_API int32_t zonvie_core_popupmenu_left(
    int32_t anchor_left,
    int32_t popup_width,
    int32_t text_inset,
    int32_t screen_left,
    int32_t screen_right);

/* How one msg_show changes a frontend's stack of `stack_len` messages shown
   together: returns ZONVIE_MSG_STACK_PUSH (add at the end),
   ZONVIE_MSG_STACK_REPLACE_LAST (put it in place of the last entry; the other
   visible messages stay, per the UI spec's replace_last) or
   ZONVIE_MSG_STACK_APPEND_TO_LAST (append its text to the last entry), and
   writes how many oldest entries to drop afterwards (the stack holds 5).

   Pure — no core pointer, no lock. */
enum {
    ZONVIE_MSG_STACK_PUSH = 0,
    ZONVIE_MSG_STACK_REPLACE_LAST = 1,
    ZONVIE_MSG_STACK_APPEND_TO_LAST = 2,
};
ZONVIE_API int zonvie_core_msg_stack_plan(
    size_t stack_len,
    int replace_last,
    int append,
    size_t *out_evict_oldest);

/* The top edge of the cmdline completion popup, Y growing downward: `gap`
   above the cmdline window (cmdline_top - gap - popup_height) when that starts
   at or below screen_top, else `gap` below it (cmdline_bottom + gap).

   Pure — no core pointer, no lock. */
ZONVIE_API int32_t zonvie_core_cmdline_popupmenu_top(
    int32_t cmdline_top,
    int32_t cmdline_bottom,
    int32_t popup_height,
    int32_t gap,
    int32_t screen_top);

/* Where an open cmdline window goes when its size changes, Y growing
   downward: it keeps the centre of `old_*`, is centred in the area once it is
   90% of the area's width, and stays inside the area.

   Pure — no core pointer, no lock. */
ZONVIE_API void zonvie_core_cmdline_origin(
    int32_t old_left, int32_t old_top, int32_t old_right, int32_t old_bottom,
    int32_t new_w, int32_t new_h,
    int32_t area_left, int32_t area_top, int32_t area_right, int32_t area_bottom,
    int32_t *out_x, int32_t *out_y);

/* The cmdline's width budget in cells, for zonvie_core_set_screen_cols and
   zonvie_core_set_cmdline_default_cols (or try_update_layout_px): the work
   area less `chrome_px` (beside the grid in the cmdline window) and
   `margin_px`, at least 40; and 95% of the main window less the chrome, at
   least 20. Widths are in the caller's pixels; a zero width gives 0.

   Pure — no core pointer, no lock. */
ZONVIE_API void zonvie_core_cmdline_cols(
    uint32_t work_w_px, uint32_t main_w_px, uint32_t chrome_px,
    uint32_t margin_px, uint32_t cell_w_px,
    uint32_t *out_screen_cols, uint32_t *out_default_cols);

/* The top-left corner of msg_show / msg_history, Y growing downward: `margin`
   in from the target rect's top-right corner, or, for msg_show while
   msg_history is up (has_history), `gap` below history_bottom. Margins are in
   the caller's (scaled) pixels.

   Pure — no core pointer, no lock. */
ZONVIE_API void zonvie_core_msg_float_origin(
    int32_t target_left, int32_t target_top, int32_t target_right, int32_t target_bottom,
    int32_t window_w, bool has_history, int32_t history_bottom,
    int32_t margin, int32_t gap,
    int32_t *out_x, int32_t *out_y);

/* ---------------------------------------------------------------------------
   The msg_show close badge: a small disc with a cross in the window's top-left
   corner, shown while the pointer is on the window and filled in while it is
   on the badge. Lengths are scaled pixels: `scale` is 1 on macOS (points) and
   the DPI factor on Windows. Every function refuses a broken precondition
   (scale <= 0, a NULL pointer, an unknown look, on_badge without on_surface)
   by returning false / 0 and leaving its state untouched.

   Pure — no core pointer, no lock. */

/* Leading width the msg_show window adds so the badge clears the text. */
ZONVIE_API float zonvie_msg_close_badge_reserve_px(float scale);

/* Top-left origin, y down. */
typedef struct zonvie_rectf {
    float left, top, right, bottom;
} zonvie_rectf;

/* The badge's box in a container of the given size, top-left origin, y down.
   False when the container cannot hold it. */
ZONVIE_API bool zonvie_msg_close_badge_rect(
    float container_w, float container_h, float scale, zonvie_rectf *out);

#define ZONVIE_MSG_BADGE_HIDDEN  0u
#define ZONVIE_MSG_BADGE_RESTING 1u
#define ZONVIE_MSG_BADGE_ACTIVE  2u

/* How one look is painted: the disc at fill_alpha over the tint, the cross at
   full tint alpha with arms cross_inset_px in from each badge edge,
   cross_stroke_px wide. HIDDEN is all zeros. */
typedef struct zonvie_msg_badge_paint {
    float fill_alpha;
    float cross_inset_px;
    float cross_stroke_px;
} zonvie_msg_badge_paint;

ZONVIE_API bool zonvie_msg_close_badge_paint(uint8_t look, float scale, zonvie_msg_badge_paint *out);

/* The msg_show window's chrome state. Zero it to start. Invariant: on_badge
   implies on_surface. Read the fields only through the functions below. */
typedef struct zonvie_msg_show_chrome {
    bool on_surface;
    bool on_badge;
    bool user_placed;
} zonvie_msg_show_chrome;

/* The pointer moved: returns true when the badge's look changed (repaint). */
ZONVIE_API bool zonvie_msg_show_chrome_pointer(zonvie_msg_show_chrome *chrome, bool on_surface, bool on_badge);
/* A press on the window ended; `moved` says whether it moved the window. Only
   a real move makes placement leave the window where it is until reset; a
   click that moved nothing changes nothing. */
ZONVIE_API void zonvie_msg_show_chrome_drag_ended(zonvie_msg_show_chrome *chrome, bool moved);
/* The window closed: forget the pointer and the placement. */
ZONVIE_API void zonvie_msg_show_chrome_reset(zonvie_msg_show_chrome *chrome);
/* ZONVIE_MSG_BADGE_*. */
ZONVIE_API uint8_t zonvie_msg_show_chrome_look(const zonvie_msg_show_chrome *chrome);
/* Whether placement may move the window back to its top-right slot. While
   false, every re-placement (a resize included) keeps the window's top-left
   corner where the user left it. */
ZONVIE_API bool zonvie_msg_show_chrome_follows_anchor(const zonvie_msg_show_chrome *chrome);

/* Whether a key code from send_key_event's encoding (a macOS virtual key
   code, or 0x10000 | Windows VK) is a special key the core names (<Left>,
   <CR>, <F1>, ...): such keys go straight to send_key_event rather than
   through the platform's text input.

   Pure — no core pointer, no lock. */
ZONVIE_API bool zonvie_core_key_is_special(uint32_t keycode);

/* The modifier string of a mouse event ("S", "C", "A", "D", in that order)
   for a ZONVIE_MOD_* bitmask, NUL-terminated into out (5 bytes). Returns its
   length.

   Pure — no core pointer, no lock. */
ZONVIE_API size_t zonvie_core_mouse_modifiers(uint32_t mods, char out[5]);

/* Split a `--ssh user@host[:port]` value: the host is value[0..*out_host_len]
   and *out_port the port after the last colon, or -1 when what follows it is
   not a port number (the colon then stays in the host).

   Pure — no core pointer, no lock. */
ZONVIE_API void zonvie_core_parse_ssh_target(
    const char *value, size_t len, size_t *out_host_len, int32_t *out_port);

/* Whether a bare flag (`--ssh host`) takes the token after it as its value:
   true for a token that is not itself a flag; false for a flag or for NULL
   (no next token).

   Pure — no core pointer, no lock. */
ZONVIE_API bool zonvie_core_cli_next_is_value(const char *next, size_t len);

/* A surface's pointer claim: which buttons have had a press sent, and which
   one's press chose the grid every release and drag goes to. Buttons are 1
   left, 2 right, 3 middle, 4 x1, 5 x2. A left press takes the claim, another
   button's unless left holds it; every sent press gets its release, to the
   claim's grid, in any release order; the claim ends with the last held
   button. `owner` is the button drags are reported as, 0 when none. Zero it
   to start (or when the platform cancels the capture).

   Pure — no core pointer, no lock. */
typedef struct zonvie_press_claim {
    uint8_t held_mask;
    uint8_t owner;
} zonvie_press_claim;

/* Records a sent press; true when it takes the claim (pin its grid). */
ZONVIE_API bool zonvie_core_press_claim_press(zonvie_press_claim *claim, uint8_t button);

#define ZONVIE_PRESS_RELEASE_SEND 1u
#define ZONVIE_PRESS_RELEASE_ENDS 2u
/* A release: SEND when its press was sent (send it to the claim's grid),
   ENDS when no button is held after it. */
ZONVIE_API uint8_t zonvie_core_press_claim_release(zonvie_press_claim *claim, uint8_t button);

/* Which layer one on_vertices_row callback updates (the zonvie_core.h
   contract): MAIN replaces the row, CURSOR_ONLY leaves it, NONE leaves both
   layers. Both bits set never occurs; it decodes as MAIN.

   Pure — no core pointer, no lock. */
#define ZONVIE_ROW_UPDATE_NONE 0u
#define ZONVIE_ROW_UPDATE_MAIN 1u
#define ZONVIE_ROW_UPDATE_CURSOR_ONLY 2u
ZONVIE_API uint8_t zonvie_core_row_update(uint32_t flags);

/* What a surface root's on_vertices_row callback means for its stored rows:
   RETAIN_ROWS when MAIN is not set; LAYOUT_ONLY for the zero-cell transition
   (row_count 0, no vertices, a zero dimension); OUT_OF_RANGE for a row at or
   past the authoritative total_rows; else by row_count: NO_ROW (0),
   SINGLE_ROW (1), MULTI_ROW (more, which the core never sends).

   Pure — no core pointer, no lock. */
#define ZONVIE_ROOT_ROW_RETAIN_ROWS 0u
#define ZONVIE_ROOT_ROW_LAYOUT_ONLY 1u
#define ZONVIE_ROOT_ROW_OUT_OF_RANGE 2u
#define ZONVIE_ROOT_ROW_SINGLE_ROW 3u
#define ZONVIE_ROOT_ROW_MULTI_ROW 4u
#define ZONVIE_ROOT_ROW_NO_ROW 5u
ZONVIE_API uint8_t zonvie_core_root_row_disposition(
    uint32_t flags, uint32_t row_start, uint32_t row_count, size_t vert_count,
    uint32_t total_rows, uint32_t total_cols);

/* What a surface knows about one frame, after its scroll blit ran and before
   its render pass is described. Every draw/paint driver decides from these
   whether the frame keeps the previous back buffer, which rows it draws and
   what alpha backgrounds take. A surface without a concept leaves the term at
   the value that cannot change its own answer (the defaults noted). */
typedef struct zonvie_surface_frame_terms {
    bool row_mode;                       /* default true */
    bool row_mode_satisfied;             /* default true */
    bool has_presented_once;             /* previous pixels exist (back_tex valid) */
    bool drawable_size_changed;
    bool is_smooth_scrolling;
    bool blur_enabled;                   /* translucent compositing (opacity < 1) */
    bool use_two_pass;                   /* blur's overwrite path exists */
    bool glow_enabled;
    bool is_decorated_surface;
    bool is_popupmenu;
    bool shader_chain_consumes_surface;
    bool font_is_current;                /* default true */
    bool has_layout_damage;
    bool has_dirty_rect;
    bool has_dirty_rows;
    bool has_layer_work;
    bool commit_changes_no_pixels;       /* default true */
    bool has_staged_scroll;
    bool scroll_offset_changed;
    bool hosts_layers_outside_dirty_set;
    bool scroll_blit_kept_back_texture;
    bool root_scroll_blit_vacated_band;
    bool refuses_reuse;                  /* the driver's own repaint-everything */
    float configured_blur_alpha;         /* default 1 */
} zonvie_surface_frame_terms;

#define ZONVIE_ROW_PASS_DIRTY_ROWS_ONLY 0u
#define ZONVIE_ROW_PASS_DIRTY_ROWS_AFTER_SCROLL_BLIT 1u
#define ZONVIE_ROW_PASS_ALL_ROWS_WITH_RETAINED 2u
#define ZONVIE_ROW_PASS_ALL_ROWS 3u

typedef struct zonvie_surface_frame_decision {
    bool reuses_root_contents;
    bool reuses_hosted_contents;
    bool partial_hosted_contents;
    bool skips_surface_pass;
    bool can_dirty_only_with_blur;
    /* The pass loads (keeps) the previous back buffer instead of clearing it. */
    bool loads_previous_contents;
    /* No reuse arm is open at all: every row is redrawn. */
    bool redraws_everything;
    uint8_t row_pass_plan;               /* ZONVIE_ROW_PASS_* */
    float background_alpha;
} zonvie_surface_frame_decision;

/* Pure — no core pointer, no lock. */
ZONVIE_API void zonvie_core_surface_frame_decision(
    const zonvie_surface_frame_terms *terms, zonvie_surface_frame_decision *out);

/* Mini window content as shown: a trailing newline dropped, and past ten
   lines the first nine plus a "…(N more lines)" line. Written to `out`
   (UTF-8, not NUL-terminated), cut at a UTF-8 boundary with '…' when it does
   not fit `cap`; returns the bytes written. `len + 48` always fits.

   Pure — no core pointer, no lock. */
ZONVIE_API size_t zonvie_core_clamp_mini_content(const char *content, size_t len, char *out, size_t cap);

/* A message or cmdline panel's background from Normal's (sRGB, 0..1): HSB
   brightness moved 0.05 toward the middle, hue and saturation kept. `out`
   receives r, g, b.

   Pure — no core pointer, no lock. */
ZONVIE_API void zonvie_core_panel_bg(float r, float g, float b, float out[3]);

/* The colour family a message panel draws a msg_show `kind` in; the RGB of
   each is the frontend's, NORMAL meaning Normal's foreground. Errors (emsg,
   echoerr, lua_error, rpc_error), wmsg, prompts (confirm, confirm_sub,
   number_prompt, return_prompt) and search_count.

   Pure — no core pointer, no lock. */
#define ZONVIE_MSG_TONE_NORMAL 0u
#define ZONVIE_MSG_TONE_ERROR 1u
#define ZONVIE_MSG_TONE_WARN 2u
#define ZONVIE_MSG_TONE_PROMPT 3u
#define ZONVIE_MSG_TONE_SEARCH 4u
ZONVIE_API uint8_t zonvie_core_msg_kind_tone(const char *kind, size_t len);

/* Whether msg_show `kind` blocks Neovim until the user answers (confirm,
   confirm_sub, number_prompt): the kinds the core pins to the confirm view.
   Unlike the PROMPT tone, excludes return_prompt, which the core answers.
   Pure — no core pointer, no lock. */
ZONVIE_API bool zonvie_core_msg_kind_is_interactive(const char *kind, size_t len);

/* Whether `arg` is a file argument to nvim: not a flag (`-`), not a command
   (`+`), not the value of the option `prev` names (`-u NONE`, `--cmd x`);
   `prev` may be NULL. After `--` every token but `-` (stdin) is a file.

   Pure — no core pointer, no lock. */
ZONVIE_API bool zonvie_core_nvim_arg_is_file(const char *prev, size_t prev_len,
                                             const char *arg, size_t arg_len,
                                             bool after_dash_dash);

/* Whether `arg`, the value of the option `prev` names, is a path nvim reads
   against its own cwd (`-u init.lua`, `-S Session.vim`); not nvim's special
   values (`-u NONE`) or a URL. `prev` may be NULL. False after nvim's `--`.

   Pure — no core pointer, no lock. */
ZONVIE_API bool zonvie_core_nvim_option_value_is_path(const char *prev, size_t prev_len,
                                                      const char *arg, size_t arg_len,
                                                      bool after_dash_dash);

/* The cells UTF-8 `text` takes on the grid: 2 per wide (CJK, Hangul,
   fullwidth) character and per emoji cluster, 2 per control character (^X,
   a TAB included), 1 otherwise. The rule the core lays out the cmdline with;
   its message panels run a TAB to the next multiple of 8 and its popupmenu
   draws it as two spaces.

   Pure — no core pointer, no lock. */
ZONVIE_API uint32_t zonvie_core_display_width(const char *text, size_t len);

/* How one argument goes into the command string zonvie_core_start takes, so
   its tokenizer hands it back unchanged: 0 bare, else the quote character
   (' or ") to wrap it in; -1 when it needs quoting (a space or a leading
   quote) and neither quote can carry it (empty, both quote kinds, or a
   trailing backslash that would escape the closing quote).

   Pure — no core pointer, no lock. */
ZONVIE_API int32_t zonvie_core_spawn_arg_quote(const char *arg, size_t len);

/* The window's terminal-area size in `desired_px`, in pixels along one axis,
   shrunk to the largest multiple of `cell_px` that still fits (at least one
   cell when desired_px > 0). Apply it to a size that only a user or system
   resize updates, never to the frontend's own snap result: snapping a snap
   is not idempotent across two different cell sizes, and would lose a strip
   on every reapply.

   Pure — no core pointer, no lock. */
ZONVIE_API uint32_t zonvie_core_snap_terminal_px(uint32_t desired_px, uint32_t cell_px);

/* The CONFIG section of `--help` (every key this platform reads, with its
   defaults; lines indented four spaces) and the commented-out config.toml
   `--install` writes (each value this platform's default). Static,
   NUL-terminated.

   Pure — no core pointer, no lock. */
ZONVIE_API const char *zonvie_core_config_help(void);
ZONVIE_API const char *zonvie_core_default_config_toml(void);

/* The `devcontainer exec --workspace-folder "<workspace>" [--config
   "<config>"] --remote-env XDG_CONFIG_HOME=/nvim-config nvim --embed` command
   line, NUL-terminated into out (cap bytes); returns its length. Each path
   loses one pair of surrounding quotes and any trailing backslashes (a drive
   root becomes `C:\.`), so it survives its own quotes. config_path may be
   NULL. A command that does not fit is cut short and fails at the spawn.

   Pure — no core pointer, no lock. */
ZONVIE_API size_t zonvie_core_devcontainer_exec_cmd(
    char *out, size_t cap,
    const char *workspace, size_t workspace_len,
    const char *config_path, size_t config_len);

/* The `devcontainer up` arguments that follow `--workspace-folder` and
   `--config`: `--additional-features <neovim feature json>`, `--mount
   type=bind,source=<nvim_config_dir>,target=/nvim-config/nvim` and, with
   rebuild, `--remove-existing-container`. Each argument is written to out
   NUL-terminated, in order, for the caller's own shell quoting; returns the
   total length. A list that does not fit in cap is cut short.

   Pure — no core pointer, no lock. */
ZONVIE_API size_t zonvie_core_devcontainer_up_args(
    char *out, size_t cap,
    const char *nvim_config_dir, size_t dir_len, bool rebuild);

/* Whether a file drop inserts the path into the command line rather than
   opening the file: always on the external cmdline window itself (force);
   never on a buffer surface while the cmdline has its own window
   (has_external_cmdline); otherwise while mode (zonvie_core_get_current_mode)
   starts with "cmdline".

   Pure — no core pointer, no lock. */
ZONVIE_API bool zonvie_core_drop_inserts_path(const char *mode, size_t len, bool has_external_cmdline, bool force);

/* path (len bytes) escaped as Neovim's fnameescape() escapes a `:e`
   argument: space, tab, newline and `*?[{`$\%#'"|!<` backslashed, plus a
   leading `>`, `+` or lone `-`. With backslash_is_separator (a Windows
   server) `$`, `\`, `[`, `{` and `!` are plain path bytes. Written to out,
   NOT NUL-terminated; returns the length, or 0 when cap is too small (cap >=
   2 * len + 1 always fits) or the path is empty.

   Pure — no core pointer, no lock. */
ZONVIE_API size_t zonvie_core_escape_path_for_cmdline(
    const char *path, size_t len, bool backslash_is_separator,
    char *out, size_t cap);

/* Whether a custom shader's source reads a uniform that changes every frame
   (iTime, iTimeDelta, iFrame, iFrameRate, iDate), so its surface keeps
   drawing while nothing else changes.

   Pure — no core pointer, no lock. */
ZONVIE_API bool zonvie_core_shader_needs_animation(const char *source, size_t len);

/* Whether a custom shader's source reads the cell-age inputs (iCellAge, the
   zonvieCellAge wrapper, iCellSize, iGridOrigin, iTimeLastEdit). Frontends
   allocate the cell-age texture, and set ZONVIE_SHADER_INPUT_CELL_AGE with
   zonvie_core_set_shader_inputs_enabled, only when a loaded shader does
   (ZONVIE_SHADER_INPUT_CELL_TEXT is the cell-text opt-in, below).

   Pure — no core pointer, no lock. */
ZONVIE_API bool zonvie_core_shader_uses_edit_inputs(const char *source, size_t len);

/* Whether a custom shader's source reads the cell-text texture (iCellText,
   or the zonvieCellText / zonvieCellTextAt wrappers). Frontends keep the
   cell-text stores and texture only when a loaded shader does; such a
   shader also counts as using the edit inputs above.

   Pure — no core pointer, no lock. */
ZONVIE_API bool zonvie_core_shader_uses_cell_text(const char *source, size_t len);

/* Most names a shader can declare with @zonvie-hl-groups: one bit each in a
   cell texel's w. */
#define ZONVIE_SHADER_HL_GROUPS_MAX 32

/* Declare the highlight groups the loaded shader names. `source` is the
   shader text (NULL with len 0 declares none); every line containing
   `@zonvie-hl-groups:` contributes the whitespace-separated names after the
   colon, to the end of the line. Name i, in order, is bit i of the cell
   texels' w (zonvie_cell_text_row). Duplicates keep their first index;
   names past ZONVIE_SHADER_HL_GROUPS_MAX are ignored.
   Post: the core's per-attr mask table follows the declaration and every
   later redefinition of an attr; when a mask that cells may show changes
   while cell text is on, every surface's rows are redelivered by the next
   flush. With no name declared the core keeps no table and texels carry
   w == 0.
   Neovim side effect: once attached, each declared group that is a `:hi
   link` (or, for a dotted Treesitter name, undefined) is redefined in
   Neovim with its resolved attributes, so cells report it by its own name.
   It looks the same, `:hi` shows a direct definition, and a later `:hi`
   change to the old link target is not followed until the next
   ColorScheme, which re-applies. A group the user or a plugin defines
   directly is left alone. Declaring no names (after some) only removes the
   ColorScheme autocmd; links are not restored. Lookups never create a
   group; the state lives in the Lua global `zonvie_shader_hl` and the
   augroup `ZonvieShaderHlGroups`.
   A name starting with `ZonvieTs` is a marker: while one is declared the
   core also runs its Tree-sitter layer in Neovim (src/core/shader_ts_layer.lua
   lists the markers), which defines those groups and places them from each
   buffer's syntax tree; a declaration without any tears the layer down. Its
   state lives in the Lua global `zonvie_shader_ts`, the augroup
   `ZonvieShaderTs` and the namespaces `zonvie_shader_ts_*`. The layer
   reports the ids of the function and scope holding the cursor with the
   `zonvie_ts_cursor` notification; zonvie_shader_fill_colors hands them to
   the shader, and a change has every surface drawn again.
   Same thread rules as zonvie_core_set_shader_inputs_enabled: not
   from inside a core callback. */
ZONVIE_API void zonvie_core_set_shader_hl_groups(zonvie_core *core, const char *source, size_t len);

/* Whether a custom shader's source reads iPrevFrame. Frontends allocate the
   feedback pair, and render the last pass into it plus a copy to the
   drawable, only when a loaded shader does.

   Pure — no core pointer, no lock. */
ZONVIE_API bool zonvie_core_shader_uses_prev_frame(const char *source, size_t len);

/* Whether a custom shader's source names iBelowFloats (whole word).
   Frontends create the below-floats texture and fill it only when a loaded
   shader does, and release it once none does.
   iBelowFloats (sampler slot 6: Metal texture/sampler 6, HLSL t6/s6, GL
   uniform `zonvie_iBelowFloatsTex` on unit 6), sampled through the same
   screen-space wrapper as iChannel0:
   Pre: the frontend has drawn, this frame, the surface's root rows, its
   splits and its msg grid (every layer without ZONVIE_SHADER_LAYER_FLOAT,
   plus those with ZONVIE_SHADER_LAYER_MSG), and none of: win_float_pos
   floats, the cursor, the scrollbar, ext UI overlays (popupmenu, cmdline,
   messages windows).
   Post: same size and pixel space as iChannel0. Reads black (0) when the
   frontend has no below-floats content for the frame: a failed pass, or on
   Windows a frame drawn before the first row commit (background only).

   Pure — no core pointer, no lock. */
ZONVIE_API bool zonvie_core_shader_uses_below_floats(const char *source, size_t len);

/* Whether a custom shader's source carries the `@zonvie-owns-cursor` token:
   once iCurrentCursor holds a non-empty rect, the frontend skips its native
   cursor pass and cursor glow for every shape, block included, and leaves
   the cursor to the shader.

   Pure — no core pointer, no lock. */
ZONVIE_API bool zonvie_core_shader_owns_cursor(const char *source, size_t len);

/* The insertion index a tab drag at `pos` drops on: the first of `count`
   equal tabs (tab i starts at origin + i*stride and is `size` long) whose
   centre is past `pos`, else `count`. One axis: x on a tab bar, y down a
   sidebar.

   Pure — no core pointer, no lock. */
ZONVIE_API uint32_t zonvie_core_tab_drop_index(double pos, uint32_t count, double origin, double stride, double size);

/* Where the next external window goes, in the frontend's screen units. A tab
   drag's drop point (set_pending) is good for 500 ms and beats the origin the
   grid's window had when it closed (save), which is kept only while the
   session generation that created the window is current: grid ids restart
   per server. take consumes a pending point, keeps a saved origin for the
   next reopen, and drops one from another session; it returns
   ZONVIE_PLACEMENT_NONE, _PENDING or _SAVED and writes the point. 100 saved
   origins are held; a new one past that evicts the smallest grid id.
   Zero-initialise the struct and never read its fields.

   Pure — no core pointer, no lock. */
typedef struct {
    int64_t grid_id;
    double x;
    double y;
    uint64_t generation;
} zonvie_saved_origin;
typedef struct {
    zonvie_saved_origin saved[101];
    size_t saved_len;
    double pending_x;
    double pending_y;
    int64_t pending_set_ms;
    bool has_pending;
} zonvie_placement_memory;
enum {
    ZONVIE_PLACEMENT_NONE = 0,
    ZONVIE_PLACEMENT_PENDING = 1,
    ZONVIE_PLACEMENT_SAVED = 2,
};
ZONVIE_API void zonvie_placement_set_pending(zonvie_placement_memory *m, double x, double y, int64_t now_ms);
ZONVIE_API void zonvie_placement_save(
    zonvie_placement_memory *m, int64_t grid_id, double x, double y,
    uint64_t generation, uint64_t current_generation);
ZONVIE_API int zonvie_placement_take(
    zonvie_placement_memory *m, int64_t grid_id, uint64_t generation, int64_t now_ms,
    double *out_x, double *out_y);

/* A surface's cursor blink cadence from guicursor's blinkwait/blinkon/blinkoff.
   Blinks when blinkon and blinkoff are both non-zero; a zero blinkwait (what
   Neovim sends for an entry guicursor leaves out) starts the cycle at once.
   Each call returns the delay in ms to the next zonvie_blink_tick, or 0 for no
   timer. `visible` is whether the cursor is drawn. Initialise every field
   to zero except visible = true (the cursor starts drawn).

   Pure — no core pointer, no lock. */
typedef struct {
    uint32_t wait_ms;
    uint32_t on_ms;
    uint32_t off_ms;
    uint8_t phase;
    bool visible;
} zonvie_blink;
ZONVIE_API uint32_t zonvie_blink_start(zonvie_blink *blink, uint32_t wait_ms, uint32_t on_ms, uint32_t off_ms);
ZONVIE_API uint32_t zonvie_blink_tick(zonvie_blink *blink);
ZONVIE_API void zonvie_blink_stop(zonvie_blink *blink);

/* One grid's pixel-smooth scroll: how far its content is still drawn below
   where its committed rows put it (offset_px, positive = lower), brought back
   to zero by a critically damped spring that settles in about 200 ms. Seed it
   with every grid_scroll the grid commits; tick it once per frame, BEFORE that
   frame's seed, with a monotonic clock. The offset is at rest when offset_px
   and velocity_px_s are both 0. Zero-initialise.

   seed gives back a scroll of rows_delta rows (positive = content moved up)
   as offset, keeping the velocity unless the offset changes sign, and clamps
   the sum to min(mousescroll_ver, 8) rows. It refuses (returns false, leaving
   any ease in flight alone) a zero delta, ver 0, and with large_jump
   ZONVIE_LARGE_JUMP_SNAP a scroll larger than mousescroll_ver rows.
   ZONVIE_LARGE_JUMP_PARTIAL admits any delta and eases its capped part. An
   unknown large_jump is SNAP.

   zonvie_scroll_ease_admits is the rule for whether a committed row shift
   (on_grid_row_scroll) is seeded at all. view_moved is what
   zonvie_core_grid_view_moved_locked reported for the shift's batch: false
   means the rows moved under an edit (a line deleted or opened) while the
   view stayed, and the shift lands at once. With view_moved true it refuses
   exactly what seed refuses. Decide every seed through it.

   Pure — no core pointer, no lock. */
#define ZONVIE_LARGE_JUMP_PARTIAL 0u
#define ZONVIE_LARGE_JUMP_SNAP 1u
typedef struct {
    double offset_px;
    double velocity_px_s;
    int64_t last_tick_ns;
} zonvie_scroll_spring;
ZONVIE_API void zonvie_scroll_spring_tick(zonvie_scroll_spring *spring, int64_t now_ns);
ZONVIE_API bool zonvie_scroll_spring_seed(
    zonvie_scroll_spring *spring, int64_t now_ns, int32_t rows_delta,
    int32_t row_h_px, int32_t mousescroll_ver, uint8_t large_jump);
ZONVIE_API bool zonvie_scroll_ease_admits(bool view_moved, int32_t rows_delta, int32_t mousescroll_ver, uint8_t large_jump);

/* ---------------------------------------------------------------------------
   Smooth sideways scrolling of a window's text area (src/core/hscroll_ease.zig).

   A sideways scroll arrives as resent rows plus zonvie_core_grid_horizontal_shift_locked.
   The frontend keeps one zonvie_hscroll_ease per grid, zero-initialised, and:
     - at a commit that carries a shift, before the new rows replace the old,
       calls seed. A return of 0 or 1 names the slot the region's outgoing
       rows must be kept in, replacing what the slot held; -1 keeps nothing.
     - zeroes the struct when the grid's rows stop being the kept frames
       moved sideways: a row shift, a resize, a clear.
     - each frame calls tick, then passes, and draws the region's rows as
       zonvie_hscroll_passes says. Rows and columns outside the region are
       drawn where they are. While offset_px or velocity_px_s of `spring` is
       nonzero, frames must keep coming.

   zonvie_hscroll_passes: x in pixels from the grid's left edge, clips
   half-open, together covering the text area's width. The committed rows go
   translated by new_dx_px under [new_clip_x0_px, new_clip_x1_px); the rows
   kept in old_slot go translated by old_dx_px under
   [old_clip_x0_px, old_clip_x1_px). old_slot < 0: nothing kept covers that
   strip. At rest new_dx_px is 0, the new clip is the whole text area and the
   old clip is empty.
--------------------------------------------------------------------------- */
#define ZONVIE_HSCROLL_SLOT_COUNT 2
typedef struct zonvie_hscroll_ease {
    zonvie_scroll_spring spring;
    int32_t cell_w_px;
    zonvie_hscroll_region region;
    int32_t lead_cols[ZONVIE_HSCROLL_SLOT_COUNT];
} zonvie_hscroll_ease;
typedef struct zonvie_hscroll_passes {
    int32_t new_dx_px;
    int32_t new_clip_x0_px;
    int32_t new_clip_x1_px;
    int32_t old_slot;
    int32_t old_dx_px;
    int32_t old_clip_x0_px;
    int32_t old_clip_x1_px;
} zonvie_hscroll_passes;
ZONVIE_API void zonvie_hscroll_ease_tick(zonvie_hscroll_ease *ease, int64_t now_ns);
/* mousescroll_hor: 'mousescroll' hor (zonvie_core_get_mousescroll_hor), the
   columns one wheel event is worth; it caps what animates. large_jump as
   zonvie_scroll_spring_seed. */
ZONVIE_API int32_t zonvie_hscroll_ease_seed(
    zonvie_hscroll_ease *ease, int64_t now_ns, const zonvie_hscroll_shift *shift,
    int32_t cell_w_px, int32_t mousescroll_hor, uint8_t large_jump);
ZONVIE_API void zonvie_hscroll_ease_passes(const zonvie_hscroll_ease *ease, zonvie_hscroll_passes *out);

/* ---------------------------------------------------------------------------
   Bloom chain geometry.

   How large each of the bloom's scratch textures is, and which one every pass
   reads and writes. The chain runs at half the surface's resolution and halves
   again at each level, down and then back up to the extract texture the
   composite samples. Stateless: it depends only on the surface size and the
   radius scale, so it takes no core handle.

   How deep it goes is the radius's call: a tight radius stops one level short,
   because reaching a sixteenth of the surface makes the light redistribute on
   every pixel of content motion. Run exactly `level_count` of `down` and then
   `level_count` of `up`; the entries past that are padding. The extents never
   move with the radius, so the textures need no resize when it changes.

   `src` and `dst` name a texture: ZONVIE_GLOW_TARGET_EXTRACT for the
   half-resolution extract texture, otherwise a mip index in
   [0, ZONVIE_GLOW_MIP_COUNT). Every extent is floored at one pixel, because a
   surface narrow enough for a level to round to zero still has to produce a
   texture the passes can bind. */
#define ZONVIE_GLOW_MIP_COUNT 3
#define ZONVIE_GLOW_TARGET_EXTRACT (-1)

typedef struct zonvie_glow_pass {
    int32_t src;
    int32_t dst;
    uint32_t dst_w_px;
    uint32_t dst_h_px;
} zonvie_glow_pass;

typedef struct zonvie_glow_chain {
    uint32_t half_w_px;
    uint32_t half_h_px;
    uint32_t mip_w_px[ZONVIE_GLOW_MIP_COUNT];
    uint32_t mip_h_px[ZONVIE_GLOW_MIP_COUNT];
    zonvie_glow_pass down[ZONVIE_GLOW_MIP_COUNT];
    zonvie_glow_pass up[ZONVIE_GLOW_MIP_COUNT];
    /* How many of down/up to run, in [1, ZONVIE_GLOW_MIP_COUNT]. */
    uint32_t level_count;
} zonvie_glow_chain;

/* Fills *out. Does nothing when out is null.
   radius_scale is zonvie_core_get_glow_radius_scale()'s value. */
ZONVIE_API void zonvie_core_glow_chain_plan(
    uint32_t surface_w_px,
    uint32_t surface_h_px,
    float radius_scale,
    zonvie_glow_chain *out
);

/* ========================================================================
   Custom shader cross-compilation (Shadertoy / Ghostty compatible GLSL)
   ======================================================================== */

typedef enum {
    ZONVIE_SHADER_TARGET_MSL  = 0, /* Metal Shading Language (macOS) */
    ZONVIE_SHADER_TARGET_HLSL = 1, /* High-Level Shading Language (D3D11 on Windows) */
    ZONVIE_SHADER_TARGET_GLSL = 2, /* GLSL 330 core (OpenGL 3.3 on Linux); resources bind by name */
} zonvie_shader_target;

/* Entries of iLayers, three vec4 each. */
#define ZONVIE_SHADER_LAYERS_MAX 16

/* iLayers entry flags: the .w word of [3i+2], as a float holding a small
   integer. FLOAT: placed by win_float_pos. FONT_GRID: the layer has its own
   font (the cell in [3i+1] is that font's). FOCUSABLE: the layer takes
   mouse input (its zonvie_layer MOUSE_ENABLED flag); the frontend passes it.
   BORDER: reserved and never set, because Neovim's UI protocol does not
   report a float's border; zonvie_shader_fill_layers clears it.
   LOCAL_ROWS: the entry is a window chain's own layer
   (zonvie_shader_fill_window_layer sets it, zonvie_shader_fill_layers
   clears it); iRowOffset is then that window's cells, and the preamble
   finds a pixel's row after that cell's row offset. */
#define ZONVIE_SHADER_LAYER_FLOAT      (1u << 0)
#define ZONVIE_SHADER_LAYER_FONT_GRID  (1u << 1)
#define ZONVIE_SHADER_LAYER_FOCUSABLE  (1u << 2)
#define ZONVIE_SHADER_LAYER_BORDER     (1u << 3)
#define ZONVIE_SHADER_LAYER_LOCAL_ROWS (1u << 4)

/* Per-frame uniforms made available to custom shaders. Layout mirrors the
   `layout(std140, binding = 1) uniform ZonvieShaderUniforms { ... }` block
   declared by the Shadertoy preamble in `src/core/shader_compiler.zig`.
   Frontends populate this struct in place and upload
   sizeof(zonvie_shader_uniforms) bytes to the uniform buffer each frame.

   Field order and offsets are load-bearing; do not reorder. std140 lays
   iTime into the trailing 4 bytes of iResolution's 16-byte slot.

   iResolution is the MAIN window's drawable size for every view (so the
   shader sees one unified coordinate space across windows). iWindowOffset
   and iWindowSize describe the view's rectangle within that coordinate
   space in pixels, with top-left origin. For the main window itself,
   iWindowOffset is (0,0) and iWindowSize equals iResolution.xy. */
typedef struct zonvie_shader_uniforms {
    float    iResolution[3];          /* 0..11   xy = main window drawable px, z = pixel aspect */
    float    iTime;                   /* 12..15  seconds since shader start */
    float    iMouse[4];               /* 16..31  Shadertoy iMouse (xy = cursor px, zw = click px).
                                                   NOT implemented — always zero. Mouse plumbing
                                                   lands in a later revision; shaders that read iMouse
                                                   see (0, 0, 0, 0) today. */
    float    iDate[4];                /* 32..47  year, month, day, seconds in day */
    float    iTimeDelta;              /* 48..51  seconds since previous frame */
    int32_t  iFrame;                  /* 52..55  frame counter */
    float    iSampleRate;             /* 56..59  not used; always 44100 */
    float    iFrameRate;              /* 60..63  frames per second (running average) */
    float    iWindowOffset[2];        /* 64..71  this view's top-left in main drawable px */
    float    iWindowSize[2];          /* 72..79  this view's own drawable size in px */
    /* Ghostty 1.1+ cursor uniforms.
       iCurrentCursor/iPreviousCursor: (x, y, w, h) in drawable px.
       iCurrentCursorColor/iPreviousCursorColor: straight RGBA in [0, 1].
       iTimeCursorChange: iTime value at the last cursor move/change. */
    float    iCurrentCursor[4];       /*  80..95  */
    float    iPreviousCursor[4];      /*  96..111 */
    float    iCurrentCursorColor[4];  /* 112..127 */
    float    iPreviousCursorColor[4]; /* 128..143 */
    float    iTimeCursorChange;       /* 144..147 */
    float    _pad_cursor[3];          /* 148..159 — UBO size must be 16-aligned.
                                         The shader reads them as
                                         iTsCursorFn, iTsCursorScope and
                                         iTsCursorNested; written by
                                         zonvie_shader_fill_colors */
    /* Zonvie edit-effect extensions. Appended after the Ghostty-compatible
       block so shaders compiled against the 160-byte layout keep reading the
       same offsets.
       iCellSize/iGridOrigin let a shader map fragCoord to a grid cell, which
       is what the iCellAge sampler is indexed by:
       cell = floor((fragCoord - iGridOrigin) / iCellSize). iGridOrigin is
       the surface's grid top-left in the same drawable space as fragCoord
       and iCurrentCursor, so cursor maths needs no iGridOrigin term.
       iTimeLastEdit is the iTime of the most recent cell stamp, so a shader
       can skip all per-cell work outside its effect window.
       iCursorVisible/iCurrentCursorStyle/iPreviousCursorStyle mirror
       Ghostty's uniforms of the same name and type. Style values match
       Ghostty's renderer cursor style enum: 0 block, 1 block_hollow, 2 bar,
       3 underline, 4 lock. Zonvie emits only 0/2/3. */
    float    iCellSize[2];            /* 160..167  cell (w, h) in drawable px */
    float    iGridOrigin[2];          /* 168..175  surface grid top-left, drawable px */
    float    iTimeLastEdit;           /* 176..179 */
    int32_t  iCursorVisible;          /* 180..183  0 while blink-off */
    int32_t  iCurrentCursorStyle;     /* 184..187 */
    int32_t  iPreviousCursorStyle;    /* 188..191 */
    /* Cell geometry per grid (the preamble's zonvieCellGeom). iCellSize is
       the surface root's cell; iCursorCellSize is the cell of the grid the
       cursor is in, which the cursor styles are classified against.
       iLayers lists, topmost first, every non-root layer (at most
       ZONVIE_SHADER_LAYERS_MAX), three vec4 each; see
       zonvie_shader_fill_layers. */
    float    iCursorCellSize[2];      /* 192..199 */
    int32_t  iLayerCount;             /* 200..203 */
    int32_t  iRootRows;               /* 204..207  rows of the surface lattice */
    float    iLayers[ZONVIE_SHADER_LAYERS_MAX * 3][4]; /* 208..975 */
    /* Ghostty's colour uniforms, vec3 rgb in 0..1 in a 16-byte std140
       slot ([3] is padding, 0); see zonvie_shader_fill_colors. Their
       names are declared by the preamble, so a user shader that declares
       its own iCursorColor (etc.) fails to compile, as in Ghostty. */
    float    iBackgroundColor[4];     /* 976..991   default background */
    float    iForegroundColor[4];     /* 992..1007  default foreground */
    float    iCursorColor[4];         /* 1008..1023 cursor fill */
    float    iCursorText[4];          /* 1024..1039 text drawn on the cursor */
} zonvie_shader_uniforms;

/* One layer of a surface for zonvie_shader_fill_layers. The rect is in
   fragCoord space: the surface's iGridOrigin plus the layer's origin. A grid
   in its own font gives its cell and its extent (margin included); any
   other layer cell 0 and rows x cols global cells, except under a root in
   its own font, where every layer gives a cell (its text has a band), and
   a layer flagged ZONVIE_LAYER_SHADER_CHAIN, which gives its cell (its text
   has a band too). z is
   the layer's back-to-front rank (zonvie_layer.z), unique per surface. */
typedef struct zonvie_shader_layer {
    int64_t  grid_id;
    float    x_px, y_px, w_px, h_px;
    float    cell_w_px, cell_h_px;
    uint32_t rows, cols;
    uint32_t z;
    uint32_t flags;      /* ZONVIE_SHADER_LAYER_*; FONT_GRID is ignored here */
} zonvie_shader_layer;

/* ---------------------------------------------------------------------------
   iCellAge stores.

   The CPU side of every surface's iCellAge texture: one r32float mirror per
   zonvie_cell_stamp.grid value (1 for the main window, otherwise an external
   window's grid id). A frontend creates one store set, feeds it every
   on_cell_age_stamps list with zonvie_cell_age_apply (core thread), and each
   shaded draw calls zonvie_cell_age_sync for its own grid:
     0  nothing to bind (zero size or out of memory);
     1  the texture already holds the mirror;
     2  *out_values is the cols x rows mirror to upload, and the store's
        lock stays held until zonvie_cell_age_end_upload.
   `cache` is the caller's, one per texture, zero-initialised and otherwise
   opaque: while that grid's store is unchanged since its last sync, the
   call returns 1 without taking the lock (for the first 16 live stores).
   Its last_edit is that texture's iTimeLastEdit as of the sync.
   `force` marks the mirror dirty first, for a texture just (re)created. A
   size change starts the store clean. Stamps for a grid not yet sized are
   held (16 per grid) and applied by its first sync. Drop a grid's store
   when its window closes. The lock is a leaf: call nothing between sync and
   end_upload but the upload itself. */
typedef struct zonvie_cell_age_stores zonvie_cell_age_stores;
typedef struct {
    uint64_t version;
    uint32_t slot;
    uint32_t cols;
    uint32_t rows;
    float    last_edit;
} zonvie_cell_age_cache;
ZONVIE_API zonvie_cell_age_stores *zonvie_cell_age_create(void);
ZONVIE_API void zonvie_cell_age_destroy(zonvie_cell_age_stores *stores);
ZONVIE_API void zonvie_cell_age_apply(zonvie_cell_age_stores *stores,
    const zonvie_cell_stamp *stamps, size_t n, bool clear, float now);
ZONVIE_API int32_t zonvie_cell_age_sync(zonvie_cell_age_stores *stores,
    int64_t grid, uint32_t cols, uint32_t rows, bool force,
    zonvie_cell_age_cache *cache, const float **out_values);
ZONVIE_API void zonvie_cell_age_end_upload(zonvie_cell_age_stores *stores);
ZONVIE_API void zonvie_cell_age_drop(zonvie_cell_age_stores *stores, int64_t grid);
ZONVIE_API void zonvie_cell_age_remove_all(zonvie_cell_age_stores *stores);

/* A shader that reads any edit input also reads iRowOffset (binding 5): one
   r32float texel per screen cell of the surface, holding how many pixels
   down that cell's content is drawn from its grid rect this frame (a smooth
   scroll in progress; 0 at rest). Per cell because side-by-side windows
   share rows and scroll apart. The preamble's zonvieCellAt subtracts it
   before indexing iCellAge / iCellText, and zonvieRowOffset hands it to a
   shader that draws in cell space; a frontend that displaces rows must
   bind it, sized like those textures and indexed the same way. */

/* ---------------------------------------------------------------------------
   iCellText stores.

   The CPU side of every surface's iCellText texture: one rgba32ui mirror
   (ZONVIE_CELL_TEXEL_STRIDE uint32_t per cell, the texel of
   zonvie_cell_text_row) per
   zonvie_cell_text_row.grid value, sized by the rows delivered to it. A
   frontend creates one store set, feeds it every on_cell_text_row with
   zonvie_cell_text_apply_row (core thread), which only STAGES the row.
   Each surface calls zonvie_cell_text_commit for its grid from its own
   flush commit, under the lock its draw takes to snapshot rows and sync
   this texture, so a frame never pairs one flush's rows with another's
   text; a refused flush calls zonvie_cell_text_discard, which drops the
   staged rows of EVERY grid. That is correct only because a refused flush
   is all-or-nothing across surfaces: no surface commits a flush that
   another refused, so no grid's staged rows belong to a committed flush.
   Each shaded draw calls zonvie_cell_text_sync for its own grid:
     0  nothing to bind (no row delivered yet, or out of memory);
     1  the texture already holds the mirror;
     2  *out_values is the cache->cols x cache->rows mirror to upload
        (cols * rows * ZONVIE_CELL_TEXEL_STRIDE uint32_t, row pitch
        cols * 16 bytes), and
        the store's lock stays held until zonvie_cell_text_end_upload.
   `cache` is the caller's, one per texture, zero-initialised and otherwise
   opaque: while that grid's store is unchanged since its last sync, the
   call returns 1 without taking the lock (for the first 16 live stores).
   Its cols/rows are the texture size as of the sync; (re)create the texture
   when they differ from the one bound. `force` marks the mirror dirty
   first, for a texture just created. Drop a grid's store when its window
   closes. The lock is a leaf: call nothing between sync and end_upload but
   the copy out of *out_values. */
typedef struct zonvie_cell_text_stores zonvie_cell_text_stores;
typedef struct {
    uint64_t version;
    uint32_t slot;
    uint32_t cols;
    uint32_t rows;
} zonvie_cell_text_cache;
ZONVIE_API zonvie_cell_text_stores *zonvie_cell_text_create(void);
ZONVIE_API void zonvie_cell_text_destroy(zonvie_cell_text_stores *stores);
ZONVIE_API void zonvie_cell_text_apply_row(zonvie_cell_text_stores *stores,
    const zonvie_cell_text_row *row);
ZONVIE_API int32_t zonvie_cell_text_sync(zonvie_cell_text_stores *stores,
    int64_t grid, bool force, zonvie_cell_text_cache *cache,
    const uint32_t **out_values);
ZONVIE_API void zonvie_cell_text_commit(zonvie_cell_text_stores *stores, int64_t grid);
ZONVIE_API void zonvie_cell_text_discard(zonvie_cell_text_stores *stores);
ZONVIE_API void zonvie_cell_text_end_upload(zonvie_cell_text_stores *stores);
ZONVIE_API void zonvie_cell_text_drop(zonvie_cell_text_stores *stores, int64_t grid);
ZONVIE_API void zonvie_cell_text_remove_all(zonvie_cell_text_stores *stores);

/* The cells a screen-space iCellAge texture needs to cover a surface:
   ceil(surface / cell) per axis, 0 x 0 while either metric is 0.
   `row_h_px` is the grid row height with 'linespace' included — the height
   given to zonvie_core_update_layout_px. Pure. */
ZONVIE_API void zonvie_cell_age_surface_grid(float surface_w_px, float surface_h_px,
    float cell_w_px, float row_h_px, uint32_t *out_cols, uint32_t *out_rows);

/* Fill iCellSize, iGridOrigin, iTimeLastEdit, iCursorVisible and both
   cursor styles of `u` for one surface. Call after iCurrentCursor and
   iPreviousCursor are set; the styles are classified from those rects
   against the cursor grid's cell (cursor_cell_w_px, cursor_row_h_px).
   iCellSize is the surface root's (cell_w_px, row_h_px), the row height
   with 'linespace' included, so cell lookups track the drawn rows.
   iTimeLastEdit is `time_last_edit` (the surface's
   zonvie_cell_age_cache.last_edit) when `wants_edit_inputs`, else 0. Pure. */
ZONVIE_API void zonvie_shader_fill_edit_uniforms(zonvie_shader_uniforms *u,
    float cell_w_px, float row_h_px, float cursor_cell_w_px, float cursor_row_h_px,
    float grid_origin_x_px, float grid_origin_y_px,
    float time_last_edit, bool cursor_visible, bool wants_edit_inputs);

/* Fill iRootRows and iLayers of `u` from a surface's `n` layers, which
   must be every layer of the surface but its root: band rows are summed
   over them. Topmost first, every layer, cell or not, at most
   ZONVIE_SHADER_LAYERS_MAX. The lowest layers past that have no entry:
   where no listed layer covers them the shader reads the surface lattice,
   which holds what lies under a layer in its own font (under a root in its
   own font, the root's text), not that layer's. [3i] the rect; [3i+1] cell w, h and the first
   iCellText row of the grid's band, all zero for a layer on the surface
   lattice, .w unused; [3i+2] rows, cols, grid id, flags. Bands follow the
   root's rows in grid-id order, the rule the core writes on_cell_text_row
   by. Pure.
   Pre: every |grid_id| < 1 << 24 (exact in a float; negative ids of the
   core's special grids are valid; checked by a debug assert before any write);
   rects may be NULL only when n == 0; ids and z are unique per surface.
   Post: iRootRows == root_rows; iLayerCount in [0, MAX]; entries past
   iLayerCount are untouched and must not be read; iLayerCount ==
   min(n, MAX); flags word = the caller's flags with FONT_GRID set exactly
   when the layer has a cell, BORDER and LOCAL_ROWS always cleared. */
ZONVIE_API void zonvie_shader_fill_layers(zonvie_shader_uniforms *u,
    const zonvie_shader_layer *layers, size_t n, uint32_t root_rows);

/* A window chain's layer table: one entry for `grid_id`, taken from the
   surface's own list `layers` (the list zonvie_shader_fill_layers gets, with
   a non-zero cell for every band layer). The entry's rect becomes
   (0, 0, w_px, h_px), its band row is the one zonvie_shader_fill_layers
   computes over all of `layers`, and iRootRows is that layer's rows. Its
   flags are the caller's with FONT_GRID and LOCAL_ROWS set and BORDER
   cleared. Returns false, with iLayerCount 0 and iRootRows 0, when `grid_id`
   is not in `layers` or its cell is zero. Pure.
   Pre: layers may be NULL only when n == 0; |grid_id| < 1 << 24. */
ZONVIE_API bool zonvie_shader_fill_window_layer(zonvie_shader_uniforms *u,
    const zonvie_shader_layer *layers, size_t n, uint32_t root_rows, int64_t grid_id);

/* A window chain's cursor: iCurrentCursor / iPreviousCursor in the window's
   pixels, and whether the cursor was on the window in the last frame drawn.
   Zero-initialise one per window chain; the frontend keeps it and passes it
   back each frame. */
typedef struct zonvie_window_cursor {
    float current[4];   /* x, y, w, h */
    float previous[4];
    bool  inside;
} zonvie_window_cursor;

/* This frame's window cursor from the last frame's `*prev`. (x, y, w, h)_px
   is the surface's cursor rect in the space origin_px is in (where the
   window's input starts), read only while `inside`.
   Post: !inside -> *prev with inside false (rects kept).
         inside && !prev->inside -> current == previous == rect - origin
           (entering: no trail from the window the cursor came from).
         inside && prev->inside -> current == rect - origin; previous ==
           prev->current when any component moved by >= 0.5 px, else
           prev->previous (sub-pixel ease movement is not a change).
   The rect is translated, never clipped to the window. Pure. */
ZONVIE_API zonvie_window_cursor zonvie_shader_window_cursor_step(const zonvie_window_cursor *prev,
    bool inside, float x_px, float y_px, float w_px, float h_px, float origin_x_px, float origin_y_px);

/* Make the surface uniform block `u` a window chain's: iResolution =
   (w_px, h_px, 1), iWindowSize = (w_px, h_px), iWindowOffset = iGridOrigin =
   0, iCellSize = iCursorCellSize = (cell_w_px, cell_h_px), iLayerCount = 0,
   iRootRows = rows (clamped to INT32_MAX), iCurrentCursor / iPreviousCursor
   = cursor's, iCursorVisible = 0 when !cursor->inside (kept otherwise).
   Every other field (time, frame, colours, cursor colours, iTimeCursorChange,
   iTimeLastEdit) is left as the caller set it. Call before
   zonvie_shader_fill_window_layer. Pure.
   Pre: u and cursor non-NULL. */
ZONVIE_API void zonvie_shader_fill_window_uniforms(zonvie_shader_uniforms *u,
    uint32_t w_px, uint32_t h_px, float cell_w_px, float cell_h_px, uint32_t rows,
    const zonvie_window_cursor *cursor);

typedef struct zonvie_window_chain_layer {
    int64_t  grid_id;
    int32_t  x_px, y_px, w_px, h_px;  /* where this frame draws it, surface px */
    int32_t  z;                       /* zonvie_layer.z; the root is 0 */
    uint32_t chained;                 /* non-zero: run its chain */
} zonvie_window_chain_layer;

#define ZONVIE_WINDOW_CHAIN_STEP_RUN    0u  /* render layers[layer] alone, run its chain, paste it */
#define ZONVIE_WINDOW_CHAIN_STEP_REDRAW 1u  /* redraw layers[layer] whole, clipped to `clip` */

typedef struct zonvie_window_chain_step {
    uint32_t kind;
    uint32_t layer;                                       /* index into the input */
    int32_t  clip_x_px, clip_y_px, clip_w_px, clip_h_px;  /* REDRAW only */
} zonvie_window_chain_step;

/* The order a surface composes its window chains in. Walks `layers` by
   ascending z. A chained layer gives one RUN step. A layer that is not
   chained gives one REDRAW step for each chained layer below it whose rect
   it intersects, clipped to that intersection (in ascending z of the
   chained layer). Layers with z above `z_limit` are left out (pass
   INT32_MAX for the whole surface). Returns the number of steps the plan
   has; writes the first `cap`. Pure.
   Pre: z unique per surface; layers may be NULL only when n == 0, out only
   when cap == 0. */
ZONVIE_API size_t zonvie_shader_window_plan(const zonvie_window_chain_layer *layers, size_t n,
    int32_t z_limit, zonvie_window_chain_step *out, size_t cap);

/* The key of a set of grids whose layer carries ZONVIE_LAYER_SHADER_CHAIN
   but which zonvie_core_shader_window_chains did not list (the names are
   older than the layout): 0 for none, otherwise the same key for the same
   set in any order (frontend_rules.windowChainUnnamedKey). A frontend reads
   the names again only when the key differs from the one it last read them
   for, so a window still unnamed after that read costs no read per frame.
   Pure. Pre: grid_ids may be NULL only when n == 0. */
ZONVIE_API uint64_t zonvie_window_chain_unnamed_key(const int64_t *grid_ids, size_t n);

/* One layer of a surface as a window-chain state would be made for it.
   w_px / h_px: the layer's draw size (a grid in its own font: its extent),
   the size of every texture of its state. flagged: the layer carries
   ZONVIE_LAYER_SHADER_CHAIN. cols / rows: its cell grid. */
typedef struct zonvie_window_chain_candidate {
    int64_t  grid_id;
    int32_t  z;
    uint32_t w_px, h_px;
    bool     flagged;
    uint32_t cols, rows;
} zonvie_window_chain_candidate;

/* Which layers of a surface get a window-chain state
   (frontend_rules.windowChainWants, the rule every frontend applies): a
   layer that is flagged, whose grid is one of `named_grid_ids` (the grids
   zonvie_core_shader_window_chains listed), and whose draw size is not
   empty. `out` gets their indices into `layers` in ascending z; when more
   qualify than `cap`, the lowest z are kept. Returns how many were
   written. Pure.
   Pre: a pointer may be NULL only when its count is 0. */
ZONVIE_API size_t zonvie_window_chain_wants(const zonvie_window_chain_candidate *layers, size_t n,
    const int64_t *named_grid_ids, size_t named_count, uint32_t *out, size_t cap);

#define ZONVIE_WINDOW_CHAIN_NEED_PONG             (1u << 0)  /* the two textures between passes */
#define ZONVIE_WINDOW_CHAIN_NEED_FEEDBACK         (1u << 1)  /* iPrevFrame */
#define ZONVIE_WINDOW_CHAIN_NEED_BELOW            (1u << 2)  /* the frame under the window */
#define ZONVIE_WINDOW_CHAIN_NEED_CELLS            (1u << 3)  /* iCellAge and iRowOffset */
#define ZONVIE_WINDOW_CHAIN_NEED_PASTE_OVER_BELOW (1u << 4)  /* the translucent paste */

/* What one window's state holds besides its input and output, for a chain
   of `passes` passes on a window of that kind
   (frontend_rules.windowChainNeeds), as ZONVIE_WINDOW_CHAIN_NEED_* bits.
   uses_edit_inputs: the chain reads iCellAge, iRowOffset or iCellText.
   BELOW is set for a translucent window, and for a float whose chain reads
   iBelowFloats. CELLS is set only when uses_edit_inputs and cols and rows
   are both non-zero. Pure. */
ZONVIE_API uint32_t zonvie_window_chain_needs(uint32_t passes, bool uses_prev_frame,
    bool uses_below_floats, bool uses_edit_inputs, bool is_float, bool translucent,
    uint32_t cols, uint32_t rows);

#define ZONVIE_WINDOW_CHAIN_CURSOR_DRAW_NATIVE (1u << 0)  /* draw the native cursor into the chain's input */
#define ZONVIE_WINDOW_CHAIN_CURSOR_TAKEN       (1u << 1)  /* the window's chain has the cursor this frame */

/* The cursor rule of a window chain's RUN step
   (frontend_rules.windowChainCursor). inside: the cursor is on this window.
   owns_vertices: the surface's native cursor belongs to this window.
   chain_draws_cursor: the window's chain draws a cursor itself and has a
   rect to draw. surface_chain_draws_cursor: the whole-surface chain draws
   it. Post: TAKEN exactly when inside, the whole-surface chain does not
   draw it, and (chain_draws_cursor or owns_vertices); DRAW_NATIVE exactly
   when TAKEN and not chain_draws_cursor. Pure. */
ZONVIE_API uint32_t zonvie_window_chain_cursor(bool inside, bool owns_vertices,
    bool chain_draws_cursor, bool surface_chain_draws_cursor);

#define ZONVIE_WINDOW_CHAIN_LIMIT_FLAGGED_LAYERS 0u  /* flagged layers a reconcile looks at */
#define ZONVIE_WINDOW_CHAIN_LIMIT_STAGE_LAYERS   1u  /* layers the stage plans */
#define ZONVIE_WINDOW_CHAIN_LIMIT_STAGE_STEPS    2u  /* steps of the stage's plan */
#define ZONVIE_WINDOW_CHAIN_FLAGGED_LAYERS_MAX 32
#define ZONVIE_WINDOW_STAGE_LAYERS_MAX 128
#define ZONVIE_WINDOW_STAGE_STEPS_MAX 256

/* The limits are the same on every frontend: a surface with more layers or
   plan steps than the stage's maximum draws that frame without its window
   chains, and a reconcile looks at the first FLAGGED_LAYERS_MAX flagged
   layers. Call this with each count a frame or reconcile has. `logged` is
   the surface's own, zero at first. Returns the length of the line to log,
   written to `buf` without a NUL (the same text on every frontend), the
   first time the count is over the limit since it was last within it; 0
   otherwise. A buf too small for the line returns 0 and the line is offered
   again at the next call (128 bytes hold any line). Pure.
   Pre: logged non-NULL; buf may be NULL only when cap == 0. */
ZONVIE_API size_t zonvie_window_chain_limit_note(uint32_t *logged, uint32_t limit, size_t count,
    char *buf, size_t cap);

/* The ZONVIE_SHADER_LAYER_* flags a frontend passes in zonvie_shader_layer
   for a zonvie_layer with `layer_flags`. Pure.
   Post: FLOAT exactly when ZONVIE_LAYER_FLOAT is set and ZONVIE_LAYER_MSG is
   not; FOCUSABLE exactly when ZONVIE_LAYER_MOUSE_ENABLED is set; no other
   bit. */
ZONVIE_API uint32_t zonvie_shader_layer_flags(uint32_t layer_flags);

/* Fill iBackgroundColor, iForegroundColor, iCursorColor and iCursorText of
   `u` from the core's latest colour snapshot: Neovim's default colours,
   and the cursor attr's bg (fill) and fg (text), or default fg and bg
   when the cursor has attr 0 (the Nvim swap the drawn cursor uses). The
   snapshot is republished once per flush, and is read whole (never a mix of two). Any thread.
   Pre: u non-NULL; core NULL leaves u unchanged.
   Post: only bytes 976..1039 written; each channel = byte/255, [3] = 0. */
ZONVIE_API void zonvie_shader_fill_colors(const zonvie_core *core, zonvie_shader_uniforms *u);

/* Result of a GLSL -> target shading language compile.
   Owns an internal allocation; pass to zonvie_shader_result_destroy. */
typedef struct zonvie_shader_result {
    const char *data;        /* Null-terminated compiled source; NULL on error. */
    size_t      data_len;    /* Length of data, excluding null terminator. */
    const char *error_msg;   /* Null-terminated error message; NULL on success. */
    void       *internal;    /* Opaque cleanup pointer. */
} zonvie_shader_result;

/* Compile a Shadertoy/Ghostty style GLSL fragment shader to the target
   shading language. Caller must release the result with
   zonvie_shader_result_destroy. */
ZONVIE_API zonvie_shader_result zonvie_shader_compile_glsl(
    const char *glsl_source,
    size_t      glsl_len,
    zonvie_shader_target target
);

/* Release all memory owned by a zonvie_shader_result. Safe to call on a
   zero-initialized or already-destroyed result. */
ZONVIE_API void zonvie_shader_result_destroy(zonvie_shader_result *result);

/* ---- Shader chains defined from Neovim ----
   The core keeps a registry of named chains (GLSL sources per pass) that
   Neovim defines at runtime, and which chain is active: a named one, the
   [shaders] chain (DEFAULT) or none. on_shader_chains_changed tells the
   frontend to read it again. Each chain owns a contiguous range of the
   32-bit cell group mask; compile its passes with
   zonvie_shader_compile_glsl_ex and that range. */

#define ZONVIE_SHADER_NAME_MAX 63
#define ZONVIE_SHADER_ACTIVE_DEFAULT 0u
#define ZONVIE_SHADER_ACTIVE_NONE    1u
#define ZONVIE_SHADER_ACTIVE_NAMED   2u

typedef struct zonvie_shader_state {
    uint32_t revision;          /* changes whenever anything below or any chain changes */
    uint32_t active_kind;       /* ZONVIE_SHADER_ACTIVE_* */
    char     active_name[ZONVIE_SHADER_NAME_MAX + 1]; /* NUL-terminated; "" unless NAMED */
    uint32_t chain_count;
    uint32_t registry_input_flags; /* OR of ZONVIE_SHADER_INPUT_* over the defined chains that were used */
    uint8_t  default_hl_shift;  /* the [shaders] chain's bit range */
    uint8_t  default_hl_count;
} zonvie_shader_state;

typedef struct zonvie_shader_chain_info {
    char     name[ZONVIE_SHADER_NAME_MAX + 1];
    uint32_t generation;        /* latest definition */
    uint32_t state;             /* 0 pending, 1 ok, 2 failed -- of `generation` */
    uint32_t good_generation;   /* newest generation that compiled; 0 = none */
    uint32_t pass_count;        /* of `generation` */
    uint8_t  preserve_alpha;    /* 0 off, 1 on, 2 = use [shaders] preserve_alpha */
    uint8_t  hl_shift;
    uint8_t  hl_count;
} zonvie_shader_chain_info;

/* Any thread, not from inside a core callback. Copies out under the registry lock.
   zonvie_core_shader_chain_info returns false (out zeroed) for an index at
   or past chain_count.
   The two together are not one snapshot: a change between calls can shift
   the indices. A frontend that drops cached chains the listing did not name
   reads the state again after the listing and drops nothing when
   `revision` moved (frontend_rules.shaderChainsPrunable); the change fires
   on_shader_chains_changed after it is made, so the next sync lists again.
   registry_input_flags is informational: the core enables those inputs and
   fills them itself (zonvie_core_set_shader_inputs_enabled). */
ZONVIE_API void zonvie_core_shader_state(zonvie_core *core, zonvie_shader_state *out);
ZONVIE_API bool zonvie_core_shader_chain_info(zonvie_core *core, uint32_t index, zonvie_shader_chain_info *out);

/* An owned copy of one generation's sources (the latest or the last good
   one); NULL when that generation is no longer held. Same thread rule as
   zonvie_core_shader_state. The handle is the caller's until
   zonvie_shader_sources_destroy; zonvie_shader_sources_get's pointer lives
   as long as the handle and is not NUL-terminated. */
typedef struct zonvie_shader_sources zonvie_shader_sources;
ZONVIE_API zonvie_shader_sources *zonvie_core_shader_chain_sources(zonvie_core *core, const char *name, size_t name_len, uint32_t generation);
ZONVIE_API uint32_t zonvie_shader_sources_count(const zonvie_shader_sources *s);
ZONVIE_API const char *zonvie_shader_sources_get(const zonvie_shader_sources *s, uint32_t pass, size_t *len);
ZONVIE_API uint8_t zonvie_shader_sources_preserve_alpha(const zonvie_shader_sources *s); /* 0, 1 or 2, of that generation */
ZONVIE_API void zonvie_shader_sources_destroy(zonvie_shader_sources *s);

/* Report the compile of (name, generation). Only the first report for a
   generation is recorded and forwarded to Neovim; later ones (another
   window, a device rebuild) are ignored, whatever their result. A report
   for a generation that is no longer the latest is ignored. Generations are
   never reused within a core, even for a name undefined and defined again. msg may be NULL when ok. Not from inside a core callback.
   The first report fires on_shader_chains_changed on the calling thread,
   after the core's locks are released. */
ZONVIE_API void zonvie_core_shader_chain_result(zonvie_core *core, const char *name, size_t name_len, uint32_t generation, bool ok, const char *msg, size_t msg_len);

#define ZONVIE_SHADER_WINDOW_CHAINS_MAX 16

typedef struct zonvie_shader_window_chain {
    int64_t grid_id;                          /* the window's grid */
    char    name[ZONVIE_SHADER_NAME_MAX + 1]; /* NUL-terminated chain name */
} zonvie_shader_window_chain;

/* The windows that have a chain and a grid right now, in no particular
   order. Writes at most `cap` entries and returns how many it wrote. A
   window with no grid yet is left out; it shows up in a later layout with
   ZONVIE_LAYER_SHADER_CHAIN, and no on_shader_chains_changed comes with it.
   A frontend that sees a layer with ZONVIE_LAYER_SHADER_CHAIN whose grid
   the list it last read does not contain must call this again, and must
   not repeat that call for the same set of such layers
   (frontend_rules.windowChainUnnamedKey). Takes the core's grid lock: any
   thread, never from inside a core callback. */
ZONVIE_API uint32_t zonvie_core_shader_window_chains(zonvie_core *core, zonvie_shader_window_chain *out, uint32_t cap);

/* zonvie_shader_compile_glsl with the chain's highlight bit range: the
   preamble's cell readers return (w >> hl_shift) masked to hl_count bits.
   hl_shift 0 and hl_count 32 is zonvie_shader_compile_glsl. A range past
   bit 31 fails with an error result. */
ZONVIE_API zonvie_shader_result zonvie_shader_compile_glsl_ex(const char *glsl_source, size_t glsl_len, zonvie_shader_target target, uint8_t hl_shift, uint8_t hl_count);

#ifdef __cplusplus
}
#endif
