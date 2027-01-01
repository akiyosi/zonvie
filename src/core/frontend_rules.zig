//! Rules both frontends applied with their own copies: the commands a tab drag
//! sends, whether a custom shader animates, where the message floats and the
//! cmdline sit, and the cursor blink cadence. Pure; the frontends keep the
//! windows, timers and events.

const std = @import("std");

// ---------------------------------------------------------------------------
// Tabs

/// The command that moves the tab at `from_idx` (0-based) to the drop
/// insertion index `drop_idx` of the list before the move, or null when the
/// drop leaves it where it is. `:tabmove N` acts on the current tab and moves
/// it after tab page N of that same list (1-based, 0 = front), so the dragged
/// tab is made current in the same command: sent as two commands, a tab switch
/// landing between them (an autocmd, a job opening a tab) moved another tab.
pub fn tabMoveCommand(buf: []u8, from_idx: u32, drop_idx: u32, tab_count: u32) ?[]const u8 {
    if (from_idx >= tab_count) return null;
    // Onto its own slot, or just past it, is where it already is.
    if (drop_idx == from_idx or drop_idx == from_idx + 1) return null;
    const pos = @min(drop_idx, tab_count);
    return std.fmt.bufPrint(buf, "{d}tabnext | tabmove {d}", .{ from_idx + 1, pos }) catch null;
}

/// The insertion index a tab drag at `pos` drops on: the first of `count`
/// equal tabs (tab i starts at origin + i*stride and is `size` long) whose
/// centre is past `pos`, else `count`. One axis: x on a tab bar, y down a
/// sidebar.
pub fn tabDropIndex(pos: f64, count: u32, origin: f64, stride: f64, size: f64) u32 {
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        if (pos < origin + @as(f64, @floatFromInt(i)) * stride + size / 2) return i;
    }
    return count;
}

test "tabDropIndex is the first tab whose centre is past the pointer" {
    // Tabs at 10, 110, 210, each 90 long: centres 55, 155, 255.
    try std.testing.expectEqual(@as(u32, 0), tabDropIndex(54, 3, 10, 100, 90));
    try std.testing.expectEqual(@as(u32, 1), tabDropIndex(55, 3, 10, 100, 90));
    try std.testing.expectEqual(@as(u32, 2), tabDropIndex(200, 3, 10, 100, 90));
    try std.testing.expectEqual(@as(u32, 3), tabDropIndex(900, 3, 10, 100, 90));
    try std.testing.expectEqual(@as(u32, 0), tabDropIndex(0, 0, 10, 100, 90));
}

/// The command that moves the only window of tab `tab_idx` (0-based) into an
/// external window, leaving a scratch buffer in the tab. Refuses a tab with a
/// split. nvim_open_win rather than a split: under ext_windows a split would
/// open another external window.
pub fn externalizeTabCommand(buf: []u8, tab_idx: u32) ?[]const u8 {
    return std.fmt.bufPrint(buf, "lua vim.cmd('{d}tabnext'); local tp=vim.api.nvim_get_current_tabpage(); local ws=vim.api.nvim_tabpage_list_wins(tp); if #ws>1 then vim.notify('Cannot externalize: split window',vim.log.levels.WARN); return end; local w=ws[1]; local buf=vim.api.nvim_win_get_buf(w); local cur=vim.api.nvim_win_get_cursor(w); local W=vim.api.nvim_win_get_width(w); local H=vim.api.nvim_win_get_height(w); local ew=vim.api.nvim_open_win(buf,true,{{external=true,width=W,height=H}}); vim.api.nvim_win_set_cursor(ew,cur); vim.api.nvim_win_set_buf(w,vim.api.nvim_create_buf(true,true))", .{tab_idx + 1}) catch null;
}

test "a tab move is one command that selects the dragged tab first" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("1tabnext | tabmove 3", tabMoveCommand(&buf, 0, 3, 4).?);
    try std.testing.expectEqualStrings("4tabnext | tabmove 0", tabMoveCommand(&buf, 3, 0, 4).?);
    // Past the end clamps to the last position.
    try std.testing.expectEqualStrings("1tabnext | tabmove 4", tabMoveCommand(&buf, 0, 9, 4).?);
}

test "a tab dropped onto or just past itself does not move" {
    var buf: [64]u8 = undefined;
    try std.testing.expect(tabMoveCommand(&buf, 2, 2, 4) == null);
    try std.testing.expect(tabMoveCommand(&buf, 2, 3, 4) == null);
    try std.testing.expect(tabMoveCommand(&buf, 4, 0, 4) == null);
}

test "externalizing selects the tab by its 1-based number" {
    var buf: [1024]u8 = undefined;
    const cmd = externalizeTabCommand(&buf, 2).?;
    try std.testing.expect(std.mem.startsWith(u8, cmd, "lua vim.cmd('3tabnext');"));
    try std.testing.expect(std.mem.indexOf(u8, cmd, "{external=true,width=W,height=H}") != null);
}

// ---------------------------------------------------------------------------
// on_vertices_row

/// Which layer one on_vertices_row callback updates (zonvie_core.h): MAIN
/// replaces the row, CURSOR without MAIN is cursor-only and leaves the row.
/// The core sets exactly one, from an enum; `none` (neither set) and MAIN for
/// both set are only the decode of a word the core never sends.
pub const RowUpdate = enum(u8) { none = 0, main = 1, cursor_only = 2 };

/// The on_vertices_row flag bits (ZONVIE_VERT_UPDATE_*); c_api re-exports them.
pub const VERT_UPDATE_MAIN: u32 = 1 << 0;
pub const VERT_UPDATE_CURSOR: u32 = 1 << 1;

pub fn rowUpdate(flags: u32) RowUpdate {
    if (flags & VERT_UPDATE_MAIN != 0) return .main;
    if (flags & VERT_UPDATE_CURSOR != 0) return .cursor_only;
    return .none;
}

/// What a MAIN callback for a surface root means for the stored rows.
pub const RootRowDisposition = enum(u8) {
    /// MAIN not set: existing row contents are retained.
    retain_rows = 0,
    /// The zero-cell transition: no row content survives, only the layout.
    layout_only = 1,
    /// A row the authoritative total_rows does not contain.
    out_of_range = 2,
    single_row = 3,
    /// Never sent by the core (row_count is 0 or 1); a consumer keeps its
    /// rows and re-seeds.
    multi_row = 4,
    /// No row payload with a non-zero shape; only the layout is applied.
    no_row = 5,
};

/// From the zonvie_core.h on_vertices_row contract: the layout-only shape is
/// row_count 0, no vertices and a zero dimension; total_rows is authoritative
/// so a row at or past it is not row content; otherwise the row count says.
pub fn rootRowDisposition(update: RowUpdate, row_start: u32, row_count: u32, vert_count: usize, total_rows: u32, total_cols: u32) RootRowDisposition {
    if (update != .main) return .retain_rows;
    if (row_count == 0 and vert_count == 0 and (total_rows == 0 or total_cols == 0)) return .layout_only;
    if (total_rows != 0 and row_start >= total_rows) return .out_of_range;
    return switch (row_count) {
        0 => .no_row,
        1 => .single_row,
        else => .multi_row,
    };
}

test "a row update is MAIN, cursor-only, or neither; MAIN wins the never-sent both" {
    try std.testing.expectEqual(RowUpdate.none, rowUpdate(0));
    try std.testing.expectEqual(RowUpdate.main, rowUpdate(VERT_UPDATE_MAIN));
    try std.testing.expectEqual(RowUpdate.cursor_only, rowUpdate(VERT_UPDATE_CURSOR));
    try std.testing.expectEqual(RowUpdate.main, rowUpdate(VERT_UPDATE_MAIN | VERT_UPDATE_CURSOR));
    // Foreign bits never promote a send.
    const foreign: u32 = ~(VERT_UPDATE_MAIN | VERT_UPDATE_CURSOR);
    try std.testing.expectEqual(RowUpdate.none, rowUpdate(foreign));
    try std.testing.expectEqual(RowUpdate.cursor_only, rowUpdate(foreign | VERT_UPDATE_CURSOR));
}

test "root row disposition follows the on_vertices_row contract" {
    const D = RootRowDisposition;
    const Case = struct { update: RowUpdate, row_start: u32, row_count: u32, vert_count: usize, rows: u32, cols: u32, want: D };
    const cases = [_]Case{
        // "When MAIN is not set, existing row contents must be retained."
        .{ .update = .cursor_only, .row_start = 0, .row_count = 1, .vert_count = 6, .rows = 4, .cols = 10, .want = .retain_rows },
        .{ .update = .none, .row_start = 0, .row_count = 0, .vert_count = 0, .rows = 0, .cols = 0, .want = .retain_rows },
        // Layout-only zero-cell transition: row_count 0, no verts, a zero dimension.
        .{ .update = .main, .row_start = 0, .row_count = 0, .vert_count = 0, .rows = 0, .cols = 10, .want = .layout_only },
        .{ .update = .main, .row_start = 0, .row_count = 0, .vert_count = 0, .rows = 4, .cols = 0, .want = .layout_only },
        .{ .update = .main, .row_start = 0, .row_count = 0, .vert_count = 0, .rows = 0, .cols = 0, .want = .layout_only },
        // Both dimensions non-zero: not a zero-cell layout.
        .{ .update = .main, .row_start = 0, .row_count = 0, .vert_count = 0, .rows = 4, .cols = 10, .want = .no_row },
        // total_rows is authoritative: a row outside it is not row content.
        .{ .update = .main, .row_start = 4, .row_count = 1, .vert_count = 6, .rows = 4, .cols = 10, .want = .out_of_range },
        .{ .update = .main, .row_start = 9, .row_count = 0, .vert_count = 0, .rows = 4, .cols = 10, .want = .out_of_range },
        // No row count yet (first seed): a row payload is still row content.
        .{ .update = .main, .row_start = 0, .row_count = 1, .vert_count = 6, .rows = 0, .cols = 10, .want = .single_row },
        .{ .update = .main, .row_start = 3, .row_count = 1, .vert_count = 6, .rows = 4, .cols = 10, .want = .single_row },
        // An empty row is still a row: it replaces the old contents.
        .{ .update = .main, .row_start = 0, .row_count = 1, .vert_count = 0, .rows = 4, .cols = 10, .want = .single_row },
        .{ .update = .main, .row_start = 0, .row_count = 2, .vert_count = 12, .rows = 4, .cols = 10, .want = .multi_row },
    };
    for (cases) |cs| {
        try std.testing.expectEqual(cs.want, rootRowDisposition(cs.update, cs.row_start, cs.row_count, cs.vert_count, cs.rows, cs.cols));
    }
}

// ---------------------------------------------------------------------------
// Surface frame decision

/// What a surface knows about one frame, after its scroll blit ran and before
/// its render pass is described. Both macOS draw drivers and both Windows
/// paint drivers decided from these facts whether the frame may keep the
/// previous back buffer, which rows it draws and what alpha backgrounds take.
/// A surface that lacks a concept leaves the term at the value that cannot
/// change its own answer. Plain bools and one float, laid out for the C ABI.
pub const SurfaceFrameTerms = extern struct {
    /// Row vertices are in use, so dirty rows describe the frame.
    row_mode: bool = true,
    /// Row mode is a precondition of skipping the pass. A surface whose
    /// whole-grid gate already returned passes true regardless of row_mode.
    row_mode_satisfied: bool = true,
    /// Pixels at these coordinates exist from a previous frame (macOS: has
    /// presented once; Windows: back_tex is valid).
    has_presented_once: bool = false,
    drawable_size_changed: bool = false,
    is_smooth_scrolling: bool = false,
    /// The surface composites translucently, so blending a partial redraw over
    /// the previous frame accumulates alpha (macOS blur; Windows opacity < 1).
    blur_enabled: bool = false,
    /// Blur's two-pass background/glyph pipelines exist, so a dirty-only
    /// redraw overwrites instead of blending. Windows has none.
    use_two_pass: bool = false,
    glow_enabled: bool = false,
    /// ext-cmdline and friends: a viewport origin offset means partial scissor
    /// rects do not line up, so they never reuse the back texture.
    is_decorated_surface: bool = false,
    /// The popupmenu keeps every cell's own opaque background.
    is_popupmenu: bool = false,
    /// The back texture goes through the decorated custom-shader chain, which
    /// discards alpha.
    shader_chain_consumes_surface: bool = false,
    /// The committed rows were generated with the font metrics in force now.
    font_is_current: bool = true,
    /// The layout moved under this surface.
    has_layout_damage: bool = false,
    /// A damaged pixel rectangle no row expresses.
    has_dirty_rect: bool = false,
    /// The pass has rows to draw this frame.
    has_dirty_rows: bool = false,
    /// A layer drawn from this surface's own pass owes work.
    has_layer_work: bool = false,
    /// The commit this frame draws changed no back-texture pixel.
    commit_changes_no_pixels: bool = true,
    has_staged_scroll: bool = false,
    scroll_offset_changed: bool = false,
    /// This surface hosts layers whose contents are not in its dirty-row set.
    hosts_layers_outside_dirty_set: bool = false,
    /// A GPU scroll blit shifted pixels in the back texture this frame.
    scroll_blit_kept_back_texture: bool = false,
    /// The blit shifted the root pass's own rows.
    root_scroll_blit_vacated_band: bool = false,
    /// The driver's own "repaint everything" request (a seed, a resize, the
    /// cursor moving to another grid). Refuses every reuse arm.
    refuses_reuse: bool = false,
    /// The configured background alpha for a blurred, undecorated surface.
    configured_blur_alpha: f32 = 1,
};

/// Which rows a surface's own pass draws (zonvie_frontend.h ZONVIE_ROW_PASS_*).
pub const RowPassPlan = enum(u8) {
    dirty_rows_only = 0,
    dirty_rows_after_scroll_blit = 1,
    all_rows_with_retained = 2,
    all_rows = 3,
};

pub const SurfaceFrameDecision = extern struct {
    /// Nothing draws into the back texture and no hosted layer is outside the
    /// dirty set: the whole pass is skipped.
    reuses_root_contents: bool,
    /// Nothing draws and the hosted layers outside the dirty set are unchanged.
    reuses_hosted_contents: bool,
    /// Hosted layers unchanged but some rows dirty: recompose those bands.
    partial_hosted_contents: bool,
    skips_surface_pass: bool,
    /// Under blur, a dirty-only redraw is still safe (two-pass overwrites).
    can_dirty_only_with_blur: bool,
    /// The render pass loads (keeps) the previous back buffer instead of
    /// clearing it. Windows: preserve_back.
    loads_previous_contents: bool,
    /// No reuse arm is open to this frame's rows: a guard refused, or the
    /// surface blends and has no two-pass path. Meaningful only when
    /// skips_surface_pass is false; under blur without two-pass it can be set
    /// together with skips_surface_pass and loads_previous_contents.
    /// Windows: force_full_rows. On macOS the same fact reaches the plan.
    redraws_everything: bool,
    row_pass_plan: RowPassPlan,
    /// The alpha the row shader multiplies background colours by.
    background_alpha: f32,
};

fn dirtyOnlyWithBlur(t: SurfaceFrameTerms, has_any_dirty_in_row_mode: bool) bool {
    return t.row_mode and t.use_two_pass and has_any_dirty_in_row_mode and
        t.has_presented_once and !t.is_smooth_scrolling and !t.drawable_size_changed and !t.glow_enabled;
}

pub fn surfaceBackgroundAlpha(blur_enabled: bool, is_decorated_surface: bool, shader_chain_consumes_surface: bool, is_popupmenu: bool, configured_blur_alpha: f32) f32 {
    if (is_popupmenu) return 1.0;
    if (is_decorated_surface) {
        if (shader_chain_consumes_surface) return 1.0;
        return if (blur_enabled) 0.0 else 1.0;
    }
    return if (blur_enabled) configured_blur_alpha else 1.0;
}

pub fn surfaceFrameDecision(t: SurfaceFrameTerms) SurfaceFrameDecision {
    // Guards: any one refuses reuse outright.
    const guards_allow = !t.glow_enabled and t.font_is_current and !t.has_layout_damage and
        !t.is_decorated_surface and !t.refuses_reuse;
    const reuse_guards = guards_allow and t.row_mode_satisfied and t.has_presented_once and
        !t.has_staged_scroll and !t.drawable_size_changed and !t.scroll_offset_changed and
        !t.is_smooth_scrolling;
    const no_surface_work = reuse_guards and t.commit_changes_no_pixels and
        !t.has_dirty_rows and !t.has_layer_work and !t.has_dirty_rect;
    const reuses_root = no_surface_work and !t.hosts_layers_outside_dirty_set;
    const reuses_hosted = no_surface_work and t.hosts_layers_outside_dirty_set;
    // Under blur the recompose is only safe as the two passes; fail closed.
    const partial_hosted = reuse_guards and t.hosts_layers_outside_dirty_set and t.has_dirty_rows and
        (!t.blur_enabled or t.use_two_pass);

    const has_any_dirty_in_row_mode = t.row_mode and (t.has_dirty_rows or t.has_layer_work);
    const dirty_blur = dirtyOnlyWithBlur(t, has_any_dirty_in_row_mode);

    // Arms: any one permits reuse. A forced arm holds even under blur.
    const layers_ok = !t.hosts_layers_outside_dirty_set or reuses_hosted or partial_hosted;
    const reuses = guards_allow and layers_ok and
        (t.scroll_blit_kept_back_texture or dirty_blur or reuses_hosted or reuses_root or partial_hosted or
            (!t.is_smooth_scrolling and (t.has_dirty_rect or has_any_dirty_in_row_mode)));
    const forces = guards_allow and
        (t.scroll_blit_kept_back_texture or dirty_blur or reuses_hosted or reuses_root);
    const frame_present = t.has_presented_once and !t.drawable_size_changed;
    const loads = frame_present and (forces or (!t.blur_enabled and reuses));

    const plan: RowPassPlan = blk: {
        const has_dirty = t.has_dirty_rows or t.has_layer_work;
        if (t.use_two_pass) {
            if (t.root_scroll_blit_vacated_band) break :blk .dirty_rows_after_scroll_blit;
            if (dirty_blur and loads) break :blk .dirty_rows_only;
            break :blk .all_rows_with_retained;
        }
        if (t.is_smooth_scrolling) break :blk .all_rows_with_retained;
        if (t.root_scroll_blit_vacated_band) break :blk .dirty_rows_after_scroll_blit;
        if (!t.is_decorated_surface and !t.glow_enabled and has_dirty and !t.drawable_size_changed and loads) {
            break :blk .dirty_rows_only;
        }
        break :blk .all_rows;
    };

    return .{
        .reuses_root_contents = reuses_root,
        .reuses_hosted_contents = reuses_hosted,
        .partial_hosted_contents = partial_hosted,
        .skips_surface_pass = reuses_root or reuses_hosted,
        .can_dirty_only_with_blur = dirty_blur,
        .loads_previous_contents = loads,
        .redraws_everything = !guards_allow or (t.blur_enabled and !t.use_two_pass),
        .row_pass_plan = plan,
        .background_alpha = surfaceBackgroundAlpha(t.blur_enabled, t.is_decorated_surface, t.shader_chain_consumes_surface, t.is_popupmenu, t.configured_blur_alpha),
    };
}

fn termBit(mask: usize, i: u6) bool {
    return (mask >> i) & 1 == 1;
}

// GridSurfaceRenderer.draw as it stood before the decision was shared (the
// oracle D3 transcribed): every assignment of its 13 terms. A skipped pass
// answers "load" (the texture is kept); every other frame must agree exactly.
test "surface frame decision agrees with the main window's original logic" {
    var skip_seen = [2]usize{ 0, 0 };
    var load_seen = [2]usize{ 0, 0 };
    var mask: usize = 0;
    while (mask < (1 << 13)) : (mask += 1) {
        const row_mode = termBit(mask,0);
        const blur = termBit(mask,1);
        const use2pass = blur and termBit(mask, 2);
        const dirty = termBit(mask,3);
        const layer_work = termBit(mask,4);
        const presented = termBit(mask,5);
        const smooth = termBit(mask,6);
        const size_chg = termBit(mask,7);
        const glow = termBit(mask,8);
        const gpu_scroll = termBit(mask,9);
        const rect = termBit(mask,10);
        const new_commit = termBit(mask,11);
        const cursor_only = termBit(mask,12);

        const no_main_work = (!new_commit or cursor_only) and !dirty and !layer_work and !rect and !smooth and !size_chg and presented;
        const skip_main_pass = no_main_work and !glow;
        const has_any_dirty = row_mode and (dirty or layer_work);
        const dirty_blur = row_mode and use2pass and has_any_dirty and presented and !smooth and !size_chg and !glow;
        const should_reuse = !glow and (gpu_scroll or dirty_blur or (!smooth and (rect or has_any_dirty)));
        const force_reuse = !glow and (gpu_scroll or dirty_blur);
        const load = (presented and !size_chg and force_reuse) or (!blur and presented and !size_chg and should_reuse);
        const plan: RowPassPlan = if (use2pass)
            (if (dirty_blur and load) .dirty_rows_only else .all_rows_with_retained)
        else if (smooth)
            .all_rows_with_retained
        else if (!glow and (dirty or layer_work) and !size_chg and load)
            .dirty_rows_only
        else
            .all_rows;

        const d = surfaceFrameDecision(.{
            .row_mode = row_mode,
            .has_presented_once = presented,
            .drawable_size_changed = size_chg,
            .is_smooth_scrolling = smooth,
            .blur_enabled = blur,
            .use_two_pass = use2pass,
            .glow_enabled = glow,
            .has_dirty_rect = rect,
            .has_dirty_rows = dirty,
            .has_layer_work = layer_work,
            .commit_changes_no_pixels = !new_commit or cursor_only,
            .scroll_blit_kept_back_texture = gpu_scroll,
        });
        try std.testing.expectEqual(skip_main_pass, d.skips_surface_pass);
        try std.testing.expect(!d.reuses_hosted_contents);
        try std.testing.expect(!d.partial_hosted_contents);
        try std.testing.expectEqual(dirty_blur, d.can_dirty_only_with_blur);
        if (skip_main_pass) {
            try std.testing.expect(d.loads_previous_contents);
        } else {
            try std.testing.expectEqual(load, d.loads_previous_contents);
            try std.testing.expectEqual(plan, d.row_pass_plan);
        }
        try std.testing.expect(d.row_pass_plan != .dirty_rows_after_scroll_blit);
        skip_seen[@intFromBool(d.skips_surface_pass)] += 1;
        load_seen[@intFromBool(d.loads_previous_contents)] += 1;
    }
    // Every decision took both values, or a loop above asserted nothing.
    try std.testing.expect(skip_seen[0] > 0 and skip_seen[1] > 0);
    try std.testing.expect(load_seen[0] > 0 and load_seen[1] > 0);
}

// ExternalGridView.draw as it stood: every assignment of its 15 terms.
test "surface frame decision agrees with the external window's original logic" {
    var plans_seen = [4]usize{ 0, 0, 0, 0 };
    var mask: usize = 0;
    while (mask < (1 << 15)) : (mask += 1) {
        const row_mode = termBit(mask,0);
        const has_layers = termBit(mask,1);
        const font_current = termBit(mask,2);
        const presented = termBit(mask,3);
        const layout_damage = termBit(mask,4);
        const dirty = termBit(mask,5);
        const pending_scroll = termBit(mask,6);
        const size_chg = termBit(mask,7);
        const scroll_off = termBit(mask,8);
        const smooth = termBit(mask,9);
        const glow = termBit(mask,10);
        const decorated = termBit(mask,11);
        const blur = termBit(mask,12);
        const use2pass = blur and termBit(mask, 13);
        const gpu_scroll = termBit(mask,14);

        const guards = font_current and presented and !layout_damage and !pending_scroll and !size_chg and !scroll_off and !smooth and !glow and !decorated;
        const reuse_hosted = row_mode and has_layers and guards and !dirty;
        const reuse_root = row_mode and !has_layers and !dirty and guards;
        const partial_hosted = row_mode and has_layers and dirty and guards and (!blur or use2pass);
        const skip = row_mode and (reuse_root or reuse_hosted);
        const has_any_dirty = row_mode and dirty;
        const dirty_blur = row_mode and use2pass and has_any_dirty and presented and !smooth and !size_chg and !glow;
        const should_reuse = font_current and !layout_damage and (!has_layers or reuse_hosted or partial_hosted) and !decorated and !glow and
            (partial_hosted or reuse_hosted or reuse_root or gpu_scroll or dirty_blur or (!smooth and has_any_dirty));
        const force_reuse = font_current and !layout_damage and !decorated and !glow and (reuse_hosted or reuse_root or gpu_scroll or dirty_blur);
        const load = (presented and !size_chg and force_reuse) or (!blur and presented and !size_chg and should_reuse);
        const plan: RowPassPlan = if (use2pass)
            (if (gpu_scroll) .dirty_rows_after_scroll_blit else if (dirty_blur and load) .dirty_rows_only else .all_rows_with_retained)
        else if (smooth)
            .all_rows_with_retained
        else if (gpu_scroll)
            .dirty_rows_after_scroll_blit
        else if (!decorated and !glow and dirty and !size_chg and load)
            .dirty_rows_only
        else
            .all_rows;

        const d = surfaceFrameDecision(.{
            .row_mode = row_mode,
            .row_mode_satisfied = row_mode,
            .has_presented_once = presented,
            .drawable_size_changed = size_chg,
            .is_smooth_scrolling = smooth,
            .blur_enabled = blur,
            .use_two_pass = use2pass,
            .glow_enabled = glow,
            .is_decorated_surface = decorated,
            .font_is_current = font_current,
            .has_layout_damage = layout_damage,
            .has_dirty_rows = dirty,
            .has_staged_scroll = pending_scroll,
            .scroll_offset_changed = scroll_off,
            .hosts_layers_outside_dirty_set = has_layers,
            .scroll_blit_kept_back_texture = gpu_scroll,
            .root_scroll_blit_vacated_band = gpu_scroll,
        });
        try std.testing.expectEqual(reuse_hosted, d.reuses_hosted_contents);
        try std.testing.expectEqual(reuse_root, d.reuses_root_contents);
        try std.testing.expectEqual(partial_hosted, d.partial_hosted_contents);
        try std.testing.expectEqual(skip, d.skips_surface_pass);
        try std.testing.expectEqual(dirty_blur, d.can_dirty_only_with_blur);
        try std.testing.expectEqual(load, d.loads_previous_contents);
        try std.testing.expectEqual(plan, d.row_pass_plan);
        plans_seen[@intFromEnum(d.row_pass_plan)] += 1;
    }
    for (plans_seen) |n| try std.testing.expect(n > 0);
}

// The Windows paint policy as it stood: force_full_rows = force_full or
// cursor_grid_changed or glow or opacity < 1; preserve_back = !force_full_rows
// and back_tex_valid. Its terms map onto the shared ones (translucency is
// blur without a two-pass path; a seed or cursor-grid change refuses reuse).
test "surface frame decision reproduces the Windows paint policy" {
    var mask: usize = 0;
    while (mask < (1 << 5)) : (mask += 1) {
        const force_full = termBit(mask,0);
        const cursor_grid_changed = termBit(mask,1);
        const glow = termBit(mask,2);
        const translucent = termBit(mask,3);
        const back_tex_valid = termBit(mask,4);
        const force_full_rows = force_full or cursor_grid_changed or glow or translucent;
        const preserve_back = !force_full_rows and back_tex_valid;

        const d = surfaceFrameDecision(.{
            .has_presented_once = back_tex_valid,
            .blur_enabled = translucent,
            .glow_enabled = glow,
            .has_dirty_rows = true,
            .refuses_reuse = force_full or cursor_grid_changed,
        });
        try std.testing.expectEqual(force_full_rows, d.redraws_everything);
        try std.testing.expectEqual(preserve_back, d.loads_previous_contents);
    }
}

test "background alpha: popupmenu opaque, decorated transparent under blur unless a shader chain consumes it" {
    var mask: usize = 0;
    while (mask < (1 << 4)) : (mask += 1) {
        const blur = termBit(mask,0);
        const decorated = termBit(mask,1);
        const shader = termBit(mask,2);
        const pmenu = termBit(mask,3);
        for ([_]f32{ 0, 0.35, 0.8, 1 }) |cfg| {
            const want: f32 = if (pmenu) 1 else if (decorated) (if (shader) 1 else if (blur) 0 else 1) else if (blur) cfg else 1;
            try std.testing.expectEqual(want, surfaceBackgroundAlpha(blur, decorated, shader, pmenu, cfg));
        }
    }
}

// ---------------------------------------------------------------------------
// Mouse modifiers

/// The modifier string of nvim_input_mouse ("S", "C", "A", "D" in that
/// order) for the send_key_event bitmask: 1<<0 Ctrl, 1<<1 Alt, 1<<2 Shift,
/// 1<<3 Super. NUL-terminated in `buf`.
pub fn mouseModifierString(buf: *[5]u8, mods: u32) [:0]const u8 {
    var len: usize = 0;
    const order = [_]struct { bit: u32, letter: u8 }{
        .{ .bit = 1 << 2, .letter = 'S' },
        .{ .bit = 1 << 0, .letter = 'C' },
        .{ .bit = 1 << 1, .letter = 'A' },
        .{ .bit = 1 << 3, .letter = 'D' },
    };
    for (order) |m| {
        if (mods & m.bit == 0) continue;
        buf[len] = m.letter;
        len += 1;
    }
    buf[len] = 0;
    return buf[0..len :0];
}

test "mouse modifiers come out as S, C, A, D in that order" {
    var buf: [5]u8 = undefined;
    try std.testing.expectEqualStrings("", mouseModifierString(&buf, 0));
    try std.testing.expectEqualStrings("S", mouseModifierString(&buf, 1 << 2));
    try std.testing.expectEqualStrings("CA", mouseModifierString(&buf, (1 << 0) | (1 << 1)));
    try std.testing.expectEqualStrings("SCAD", mouseModifierString(&buf, 0xF));
    try std.testing.expectEqualStrings("D", mouseModifierString(&buf, (1 << 3) | (1 << 8)));
}

/// The pointer claim of a surface: which buttons have had a press sent to the
/// editor, and which one's press chose the grid every release and drag goes
/// to. Buttons are 1 left, 2 right, 3 middle, 4 x1, 5 x2 (as in zonvie_core.h).
/// A left press takes the claim; another button's takes it unless left holds
/// it. Every sent press gets its release, to the claim's grid, whatever the
/// order they are let go in; the claim ends with the last held button.
pub const PressClaim = extern struct {
    held_mask: u8 = 0,
    /// The button drags are reported as; 0 once nothing is held.
    owner: u8 = 0,

    pub const Release = struct { send: bool, ends: bool };

    fn bit(button: u8) u8 {
        return @as(u8, 1) << @intCast(button & 7);
    }

    /// Whether this press takes the claim (the caller pins its grid).
    pub fn press(self: *PressClaim, button: u8) bool {
        self.held_mask |= bit(button);
        if (self.owner == 1 and button != 1) return false;
        self.owner = button;
        return true;
    }

    /// Whether to send this release (to the claim's grid), and whether it
    /// ends the claim. A release whose press was never sent is dropped.
    pub fn release(self: *PressClaim, button: u8) Release {
        if (self.held_mask & bit(button) == 0) return .{ .send = false, .ends = self.held_mask == 0 };
        self.held_mask &= ~bit(button);
        if (self.held_mask == 0) {
            self.owner = 0;
        } else if (button == self.owner) {
            self.owner = @ctz(self.held_mask); // bit n is button n
        }
        return .{ .send = true, .ends = self.held_mask == 0 };
    }
};

test "every sent press gets its release, in any release order" {
    var c = PressClaim{};
    // Right, then middle (which takes the claim), let go last-in first-out.
    try std.testing.expect(c.press(2));
    try std.testing.expect(c.press(3));
    try std.testing.expectEqual(PressClaim.Release{ .send = true, .ends = false }, c.release(3));
    try std.testing.expectEqual(@as(u8, 2), c.owner);
    try std.testing.expectEqual(PressClaim.Release{ .send = true, .ends = true }, c.release(2));
    // Left holds the claim against a right press; left let go first.
    try std.testing.expect(c.press(1));
    try std.testing.expect(!c.press(2));
    try std.testing.expectEqual(@as(u8, 1), c.owner);
    try std.testing.expectEqual(PressClaim.Release{ .send = true, .ends = false }, c.release(1));
    try std.testing.expectEqual(PressClaim.Release{ .send = true, .ends = true }, c.release(2));
    // A left press takes over a right claim; the right release keeps it.
    try std.testing.expect(c.press(2));
    try std.testing.expect(c.press(1));
    try std.testing.expectEqual(PressClaim.Release{ .send = true, .ends = false }, c.release(2));
    try std.testing.expectEqual(@as(u8, 1), c.owner);
    try std.testing.expectEqual(PressClaim.Release{ .send = true, .ends = true }, c.release(1));
    // A release whose press never reached the editor is not sent.
    try std.testing.expectEqual(PressClaim.Release{ .send = false, .ends = true }, c.release(3));
    try std.testing.expectEqual(@as(u8, 0), c.held_mask);
}

// ---------------------------------------------------------------------------
// CLI

pub const SshTarget = struct { host: []const u8, port: ?u16 };

/// `user@host[:port]`: the port is what follows the last colon, and only when
/// that is a port number; otherwise the whole value is the host.
pub fn sshTarget(value: []const u8) SshTarget {
    const colon = std.mem.lastIndexOfScalar(u8, value, ':') orelse return .{ .host = value, .port = null };
    const port = std.fmt.parseInt(u16, value[colon + 1 ..], 10) catch return .{ .host = value, .port = null };
    return .{ .host = value[0..colon], .port = port };
}

/// Whether a bare flag (`--ssh host`) takes the token after it as its value:
/// only when there is one and it is not itself a flag, so `--ssh --dialog`
/// does not take "--dialog" as the host.
pub fn cliNextIsValue(next: ?[]const u8) bool {
    const n = next orelse return false;
    return !std.mem.startsWith(u8, n, "-");
}

/// Where in `arg` a path begins that zonvie itself reads against the shell's
/// cwd: the value of `--devcontainer` or `--devcontainer-config`, given as
/// `--opt=value` or as the token after a bare `--opt` (`prev`). Null when
/// `arg` holds no such path, or the path needs no cwd (absolute, or `~`,
/// which the frontend expands). The frontends start the container's command
/// from another directory (HOME), so they make this path absolute first.
pub fn cliRelativePathOffset(prev: ?[]const u8, arg: []const u8) ?usize {
    const opts = [_][]const u8{ "--devcontainer", "--devcontainer-config" };
    var at: ?usize = null;
    for (opts) |o| {
        if (std.mem.startsWith(u8, arg, o) and arg.len > o.len and arg[o.len] == '=') at = o.len + 1;
        if (prev) |p| {
            if (std.mem.eql(u8, p, o) and cliNextIsValue(arg)) at = 0;
        }
    }
    const off = at orelse return null;
    const value = arg[off..];
    if (value.len == 0 or value[0] == '/' or value[0] == '~') return null;
    return off;
}

test "cliRelativePathOffset: a relative devcontainer path is found in either spelling" {
    try std.testing.expectEqual(@as(?usize, 15), cliRelativePathOffset(null, "--devcontainer=./devc"));
    try std.testing.expectEqual(@as(?usize, 15), cliRelativePathOffset("--nofork", "--devcontainer=devc"));
    try std.testing.expectEqual(@as(?usize, 22), cliRelativePathOffset(null, "--devcontainer-config=.devcontainer/a.json"));
    try std.testing.expectEqual(@as(?usize, 0), cliRelativePathOffset("--devcontainer", "devc"));
    try std.testing.expectEqual(@as(?usize, 0), cliRelativePathOffset("--devcontainer-config", "a.json"));
}

test "cliRelativePathOffset: paths that need no cwd, and other arguments, are left alone" {
    try std.testing.expectEqual(@as(?usize, null), cliRelativePathOffset(null, "--devcontainer=/w/devc"));
    try std.testing.expectEqual(@as(?usize, null), cliRelativePathOffset(null, "--devcontainer=~/devc"));
    try std.testing.expectEqual(@as(?usize, null), cliRelativePathOffset(null, "--devcontainer="));
    try std.testing.expectEqual(@as(?usize, null), cliRelativePathOffset("--devcontainer", "/w/devc"));
    // A bare flag followed by another flag has no value.
    try std.testing.expectEqual(@as(?usize, null), cliRelativePathOffset("--devcontainer", "--dialog"));
    try std.testing.expectEqual(@as(?usize, null), cliRelativePathOffset(null, "--devcontainer-rebuild"));
    try std.testing.expectEqual(@as(?usize, null), cliRelativePathOffset("--ssh", "host"));
    try std.testing.expectEqual(@as(?usize, null), cliRelativePathOffset(null, "README.md"));
}

/// The longest prefix of `bytes` at most `max` long that does not end inside a
/// UTF-8 sequence, for copies into fixed-size message buffers. A cut in the
/// middle of a character left a truncated sequence that macOS decodes as an
/// empty string.
pub fn utf8PrefixLen(bytes: []const u8, max: usize) usize {
    if (bytes.len <= max) return bytes.len;
    var n = max;
    while (n > 0 and (bytes[n] & 0xC0) == 0x80) n -= 1;
    return n;
}

test "utf8PrefixLen never cuts a character" {
    const s = "a\u{3042}b"; // 'a', 3-byte hiragana, 'b'
    try std.testing.expectEqual(@as(usize, 1), utf8PrefixLen(s, 2));
    try std.testing.expectEqual(@as(usize, 1), utf8PrefixLen(s, 3));
    try std.testing.expectEqual(@as(usize, 4), utf8PrefixLen(s, 4));
    try std.testing.expectEqual(s.len, utf8PrefixLen(s, 99));
}

/// Copy `src` into `dst`; when it does not fit, cut at a UTF-8 boundary and
/// end with '…' so the reader sees text is missing. Returns the bytes written.
pub fn copyUtf8Truncated(dst: []u8, src: []const u8) usize {
    if (src.len <= dst.len) {
        @memcpy(dst[0..src.len], src);
        return src.len;
    }
    const marker = "\u{2026}";
    if (dst.len < marker.len) return 0;
    const cut = utf8PrefixLen(src, dst.len - marker.len);
    @memcpy(dst[0..cut], src[0..cut]);
    @memcpy(dst[cut..][0..marker.len], marker);
    return cut + marker.len;
}

/// Lines a mini window shows; noice.nvim's views.mini max_height.
pub const mini_max_lines = 10;

/// Mini content as shown: a trailing newline dropped, and past
/// `mini_max_lines` lines the first nine plus a "…(N more lines)" summary
/// line. Content past `dst` is cut by copyUtf8Truncated. Returns the bytes
/// written.
pub fn clampMiniContent(dst: []u8, content: []const u8) usize {
    const src = if (content.len > 0 and content[content.len - 1] == '\n') content[0 .. content.len - 1] else content;
    const lines = std.mem.count(u8, src, "\n") + 1;
    if (lines <= mini_max_lines) return copyUtf8Truncated(dst, src);
    const kept = mini_max_lines - 1;
    var head_end: usize = 0;
    for (0..kept) |n| {
        const nl = std.mem.indexOfScalarPos(u8, src, head_end, '\n').?;
        head_end = if (n + 1 == kept) nl else nl + 1;
    }
    var summary_buf: [48]u8 = undefined;
    const summary = std.fmt.bufPrint(&summary_buf, "\n\u{2026}({d} more lines)", .{lines - kept}) catch unreachable;
    if (dst.len < summary.len) return copyUtf8Truncated(dst, src[0..head_end]);
    const head_len = copyUtf8Truncated(dst[0 .. dst.len - summary.len], src[0..head_end]);
    @memcpy(dst[head_len..][0..summary.len], summary);
    return head_len + summary.len;
}

/// A message or cmdline panel's background from Normal's (sRGB 0..1): HSB
/// brightness moved 0.05 toward the middle, hue and saturation kept. With
/// both kept, that is RGB scaled by the brightness ratio.
pub fn panelBg(r: f32, g: f32, b: f32) [3]f32 {
    const v = @max(r, @max(g, b));
    const v2 = if (v < 0.5) @min(v + 0.05, 1.0) else @max(v - 0.05, 0.0);
    if (v == 0) return .{ v2, v2, v2 };
    const k = v2 / v;
    return .{ r * k, g * k, b * k };
}

test "panelBg moves brightness toward the middle and keeps hue and saturation" {
    const tol = 1e-6;
    const dark = panelBg(0.1, 0.2, 0.3);
    try std.testing.expectApproxEqAbs(@as(f32, 0.35), dark[2], tol);
    try std.testing.expectApproxEqAbs(@as(f32, 0.35) / 3.0, dark[0], tol);
    const light = panelBg(1.0, 1.0, 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.95), light[0], tol);
    const black = panelBg(0, 0, 0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.05), black[1], tol);
}

// ---------------------------------------------------------------------------
// Editor card (Config.TitlebarLayout.island)

/// Ground between the editor card and the window edges or the sidebar.
pub const island_margin_pt: i32 = 6;
/// Background between the card's edge and the grid; at least (1 - 1/sqrt 2)
/// of the corner radius, so no cell reaches into a corner.
pub const island_padding_pt: i32 = 6;
pub const island_radius_pt: i32 = 10;

/// The width a frontend hands the core to lay split islands' cards out in,
/// for a main view `w_px` wide whose scrollbar takes a strip of `strip_px`
/// (the bar and its own margins) at its right edge. An overlay bar draws over
/// the cards, as it draws over the grid without split islands, so the cards
/// keep the same margin on all four sides. A column bar stands beside them:
/// its strip comes off and the core's margin after the last card
/// (`core_margin_px`) is handed back, so the cards stop the bar's margin short
/// of its track. At least 1 px.
pub fn splitLayoutWidthPx(w_px: u32, column_bar: bool, strip_px: u32, core_margin_px: u32) u32 {
    if (!column_bar) return w_px;
    if (w_px <= strip_px) return @min(w_px, 1);
    return w_px - strip_px + @min(core_margin_px, strip_px);
}

test "splitLayoutWidthPx: an overlay bar keeps the margins equal, a column bar stands beside" {
    // Windows at 1x: client 1440, strip 12 + 2 * 2, margin 6.
    try std.testing.expectEqual(@as(u32, 1440), splitLayoutWidthPx(1440, false, 16, 6));
    try std.testing.expectEqual(@as(u32, 1440 - 16 + 6), splitLayoutWidthPx(1440, true, 16, 6));
    try std.testing.expectEqual(@as(u32, 1), splitLayoutWidthPx(10, true, 16, 6));
}
/// How far the card's border moves from the bg toward white (dark bg) or
/// black (light bg). The renderers that draw the card in a shader hold the
/// same value and rule: ISLAND_BORDER_MIX in windows/shaders/main.hlsl and
/// macos/Sources/Rendering/Shaders.metal.
pub const island_border_mix: f32 = 0.12;

/// Insets from a surface's edges, in device px.
pub const EdgeInsetsPx = struct { left: i32 = 0, top: i32 = 0, right: i32 = 0, bottom: i32 = 0 };

/// Where the editor card and its grid sit in a surface.
pub const CardLayoutPx = struct { card: EdgeInsetsPx, grid: EdgeInsetsPx };

/// The editor card in what the chrome leaves of a surface (`area`).
/// Pre: every inset and `margin_px`, `padding_px` are >= 0.
/// Post: the card is `area` less `margin_px` on the left, right and bottom; on
/// top a chrome band already holds it off, so it is `max(area.top,
/// margin_px)`. The grid is the card less `padding_px` on every side. A
/// frontend whose scrollbar strip takes the right padding's place replaces
/// `grid.right` itself.
pub fn cardLayoutPx(area: EdgeInsetsPx, margin_px: i32, padding_px: i32) CardLayoutPx {
    std.debug.assert(area.left >= 0 and area.top >= 0 and area.right >= 0 and area.bottom >= 0);
    std.debug.assert(margin_px >= 0 and padding_px >= 0);
    const card: EdgeInsetsPx = .{
        .left = area.left + margin_px,
        .top = @max(area.top, margin_px),
        .right = area.right + margin_px,
        .bottom = area.bottom + margin_px,
    };
    return .{ .card = card, .grid = .{
        .left = card.left + padding_px,
        .top = card.top + padding_px,
        .right = card.right + padding_px,
        .bottom = card.bottom + padding_px,
    } };
}

test "cardLayoutPx: margin round a bare surface, padding inside the card" {
    const l = cardLayoutPx(.{}, 12, 12);
    try std.testing.expectEqual(EdgeInsetsPx{ .left = 12, .top = 12, .right = 12, .bottom = 12 }, l.card);
    try std.testing.expectEqual(EdgeInsetsPx{ .left = 24, .top = 24, .right = 24, .bottom = 24 }, l.grid);
}

test "cardLayoutPx: a band above holds the card off the top without extra margin" {
    const l = cardLayoutPx(.{ .top = 56, .left = 200 }, 12, 6);
    try std.testing.expectEqual(@as(i32, 56), l.card.top);
    try std.testing.expectEqual(@as(i32, 212), l.card.left);
    try std.testing.expectEqual(@as(i32, 62), l.grid.top);
    // A band thinner than the margin still leaves the margin.
    try std.testing.expectEqual(@as(i32, 12), cardLayoutPx(.{ .top = 4 }, 12, 6).card.top);
}

fn srgbToLinear(v: f32) f32 {
    return if (v <= 0.04045) v / 12.92 else std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
}

fn linearToSrgb(v_in: f32) f32 {
    const v = std.math.clamp(v_in, 0.0, 1.0);
    return if (v <= 0.0031308) v * 12.92 else 1.055 * std.math.pow(f32, v, 1.0 / 2.4) - 0.055;
}

pub const LightnessShift = enum { sidebar_darker, sidebar_lighter, island_ground };

/// `rgb` (sRGB 0-1) with its OKLab L moved, hue and chroma kept. The island
/// ground goes darker, or lighter when darker would clip to black.
pub fn oklabLightnessShifted(rgb: [3]f32, shift: LightnessShift) [3]f32 {
    const lr = srgbToLinear(rgb[0]);
    const lg = srgbToLinear(rgb[1]);
    const lb = srgbToLinear(rgb[2]);
    const l_ = std.math.cbrt(0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb);
    const m_ = std.math.cbrt(0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb);
    const s_ = std.math.cbrt(0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb);
    var L = 0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_;
    const A = 1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_;
    const B = 0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_;
    const delta: f32 = switch (shift) {
        .sidebar_darker => -0.07,
        .sidebar_lighter => 0.04,
        .island_ground => if (L >= 0.2) -0.06 else 0.06,
    };
    L = std.math.clamp(L + delta, 0.0, 1.0);
    const l2 = std.math.pow(f32, L + 0.3963377774 * A + 0.2158037573 * B, 3);
    const m2 = std.math.pow(f32, L - 0.1055613458 * A - 0.0638541728 * B, 3);
    const s2 = std.math.pow(f32, L - 0.0894841775 * A - 1.2914855480 * B, 3);
    return .{
        linearToSrgb(4.0767416621 * l2 - 3.3077115913 * m2 + 0.2309699292 * s2),
        linearToSrgb(-1.2684380046 * l2 + 2.6097574011 * m2 - 0.3413193965 * s2),
        linearToSrgb(-0.0041960863 * l2 - 0.7034186147 * m2 + 1.7076147010 * s2),
    };
}

/// The editor card's border from the default bg (sRGB 0-1).
pub fn islandBorder(bg: [3]f32) [3]f32 {
    const toward: f32 = if (0.299 * bg[0] + 0.587 * bg[1] + 0.114 * bg[2] < 0.5) 1.0 else 0.0;
    return .{
        bg[0] + (toward - bg[0]) * island_border_mix,
        bg[1] + (toward - bg[1]) * island_border_mix,
        bg[2] + (toward - bg[2]) * island_border_mix,
    };
}

test "island ground: a step darker, lighter for a near-black bg, grey stays grey" {
    const mid = oklabLightnessShifted(.{ 0.5, 0.5, 0.5 }, .island_ground);
    try std.testing.expect(mid[0] < 0.5);
    try std.testing.expectApproxEqAbs(mid[0], mid[1], 1e-3);
    try std.testing.expectApproxEqAbs(mid[1], mid[2], 1e-3);
    const black = oklabLightnessShifted(.{ 0, 0, 0 }, .island_ground);
    try std.testing.expect(black[0] > 0);
}

test "island border: toward white on a dark bg, black on a light one" {
    try std.testing.expectApproxEqAbs(@as(f32, 0.12), islandBorder(.{ 0, 0, 0 })[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.88), islandBorder(.{ 1, 1, 1 })[0], 1e-6);
}

// ---------------------------------------------------------------------------
// Ext UI panel chrome and tabline geometry, unscaled

/// Padding around the cmdline panel's content.
pub const cmdline_padding_pt: u32 = 12;
/// The cmdline icon's box. Its margins are measured from the content
/// padding, so the icon sits at x = 12 and the text at x = 44.
pub const cmdline_icon_size_pt: u32 = 18;
pub const cmdline_icon_margin_left_pt: u32 = 0;
pub const cmdline_icon_margin_right_pt: u32 = 14;
/// The cmdline panel's margin from the screen edges.
pub const cmdline_screen_margin_pt: u32 = 40;
/// Padding around a message panel's content.
pub const msg_padding_pt: u32 = 8;
/// The copy-content button: its box (also the hit area), the gap from the
/// grid content and the gap from the trailing edge.
pub const copy_button_size_pt: u32 = 18;
pub const copy_button_margin_left_pt: u32 = 4;
pub const copy_button_margin_right_pt: u32 = 8;

/// The bounds a titlebar tab's width is held to.
pub const tab_min_width_pt: i32 = 100;
pub const tab_max_width_pt: i32 = 200;

/// One titlebar tab's width: the strip's `available_px` shared out among
/// `tab_count` tabs, held to [min_px, max_px] (the tab_*_width_pt bounds in
/// the caller's pixels). 0 with no tabs.
pub fn titlebarTabWidth(available_px: i32, tab_count: i32, min_px: i32, max_px: i32) i32 {
    if (tab_count <= 0) return 0;
    return @min(max_px, @max(min_px, @divTrunc(available_px, tab_count)));
}

test "a titlebar tab shares the strip within its bounds" {
    try std.testing.expectEqual(@as(i32, 0), titlebarTabWidth(900, 0, 100, 200));
    try std.testing.expectEqual(@as(i32, 200), titlebarTabWidth(900, 2, 100, 200));
    try std.testing.expectEqual(@as(i32, 150), titlebarTabWidth(900, 6, 100, 200));
    try std.testing.expectEqual(@as(i32, 100), titlebarTabWidth(900, 20, 100, 200));
    try std.testing.expectEqual(@as(i32, 100), titlebarTabWidth(-40, 3, 100, 200));
}

/// The sidebar tabline's colours (sRGB 0..1; a channel may leave the range
/// and the caller clamps).
pub const SidebarPalette = struct {
    is_dark: bool,
    bg: [3]f32,
    selected: [3]f32,
    hover: [3]f32,
    text: [3]f32,
    text_selected: [3]f32,
    separator: [3]f32,
    close: [3]f32,
    close_hi: [3]f32,
    indicator: [3]f32,
};

/// The sidebar's colours from the colorscheme's fg and bg: the strip a
/// little darker than a dark bg or lighter than a light one, the selected
/// and hovered rows stepped the other way, the text dimmed fg, and the
/// separator 10% white (dark) or black (light) over the strip. `strip_bg`
/// replaces the derived strip colour where a frontend tints it itself.
pub fn sidebarPalette(fg: [3]f32, bg: [3]f32, strip_bg: ?[3]f32) SidebarPalette {
    const is_dark = 0.299 * bg[0] + 0.587 * bg[1] + 0.114 * bg[2] < 0.5;
    const dim: f32 = if (is_dark) 0.6 else 0.5;
    var p: SidebarPalette = undefined;
    p.is_dark = is_dark;
    p.text_selected = fg;
    for (0..3) |i| {
        const b = bg[i];
        const strip = if (strip_bg) |s| s[i] else if (is_dark) b * 0.85 else @min(@as(f32, 1.0), b + 0.03);
        p.bg[i] = strip;
        p.selected[i] = if (is_dark) b + 0.06 else @max(@as(f32, 0.0), b - 0.06);
        p.hover[i] = if (is_dark) b + 0.03 else @max(@as(f32, 0.0), b - 0.03);
        p.text[i] = fg[i] * dim;
        p.separator[i] = if (is_dark) strip * 0.9 + 0.1 else strip * 0.9;
        p.close[i] = fg[i] * 0.5;
        p.close_hi[i] = fg[i] * 0.8;
        p.indicator[i] = fg[i] * 0.7;
    }
    return p;
}

test "the sidebar strip is darker on a dark theme and lighter on a light one" {
    const tol = 1e-6;
    const dark = sidebarPalette(.{ 1, 1, 1 }, .{ 0.2, 0.2, 0.2 }, null);
    try std.testing.expect(dark.is_dark);
    try std.testing.expectApproxEqAbs(@as(f32, 0.17), dark.bg[0], tol);
    try std.testing.expectApproxEqAbs(@as(f32, 0.26), dark.selected[1], tol);
    try std.testing.expectApproxEqAbs(@as(f32, 0.23), dark.hover[2], tol);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), dark.text[0], tol);
    try std.testing.expectApproxEqAbs(@as(f32, 0.253), dark.separator[0], tol);
    try std.testing.expectApproxEqAbs(@as(f32, 0.7), dark.indicator[0], tol);

    const light = sidebarPalette(.{ 0, 0, 0 }, .{ 0.99, 0.9, 0.9 }, null);
    try std.testing.expect(!light.is_dark);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), light.bg[0], tol);
    try std.testing.expectApproxEqAbs(@as(f32, 0.84), light.selected[1], tol);
    try std.testing.expectApproxEqAbs(@as(f32, 0.9), light.separator[0], tol);

    // A frontend's own strip colour also carries the separator.
    const tinted = sidebarPalette(.{ 1, 1, 1 }, .{ 0.2, 0.2, 0.2 }, .{ 0.5, 0.5, 0.5 });
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), tinted.bg[0], tol);
    try std.testing.expectApproxEqAbs(@as(f32, 0.55), tinted.separator[0], tol);
    try std.testing.expectApproxEqAbs(@as(f32, 0.26), tinted.selected[0], tol);
}

/// How one argument goes into a spawn command so the core's tokenizer
/// (rpc_session.zig tokenizeCommand) hands it back unchanged: 0 bare, or the
/// quote to wrap it in. The tokenizer splits on spaces, takes a leading quote
/// as grouping, never unescapes, and ends a quoted token at its quote (a
/// backslash before it stays in the token). Null when neither quote can
/// carry the argument (an empty one, or one with a space and both quote
/// kinds).
pub fn spawnArgQuote(arg: []const u8) ?u8 {
    if (arg.len == 0) return null;
    const needs_quote = std.mem.indexOfScalar(u8, arg, ' ') != null or arg[0] == '"' or arg[0] == '\'';
    if (!needs_quote) return 0;
    for ([_]u8{ '"', '\'' }) |q| {
        if (std.mem.indexOfScalar(u8, arg, q) == null) return q;
    }
    return null;
}

test "spawnArgQuote picks a quote the core's tokenizer gives back unchanged" {
    try std.testing.expectEqual(@as(?u8, 0), spawnArgQuote("notes.txt"));
    try std.testing.expectEqual(@as(?u8, 0), spawnArgQuote("a\"b"));
    try std.testing.expectEqual(@as(?u8, '"'), spawnArgQuote("my notes.txt"));
    // `-c "echo \"hi there\""` arrives as `echo "hi there"`: double quotes
    // would end the token at the first inner one.
    try std.testing.expectEqual(@as(?u8, '\''), spawnArgQuote("echo \"hi there\""));
    try std.testing.expectEqual(@as(?u8, '"'), spawnArgQuote("'quoted'"));
    try std.testing.expectEqual(@as(?u8, null), spawnArgQuote("it's \"x\""));
    try std.testing.expectEqual(@as(?u8, '"'), spawnArgQuote("C:\\My Dir\\"));
    try std.testing.expectEqual(@as(?u8, null), spawnArgQuote(""));
}

/// Whether `arg` is a file argument to nvim: not a flag (`-`), not a command
/// (`+`), not the value of the option `prev` names (`-u NONE`). After `--`
/// every token but `-` (stdin) is a file. A URL (`scp://host/f`, `oil://`)
/// is no file path either: nvim hands it to a BufReadCmd handler as is.
pub fn nvimArgIsFile(prev: ?[]const u8, arg: []const u8, after_dash_dash: bool) bool {
    if (arg.len == 0) return false;
    if (pathIsUrl(arg)) return false;
    if (after_dash_dash) return !std.mem.eql(u8, arg, "-");
    if (arg[0] == '-' or arg[0] == '+') return false;
    const takes_value = [_][]const u8{ "-u", "-i", "-c", "-S", "-s", "-t", "-w", "-W", "-l", "--cmd", "--listen", "--server", "--startuptime" };
    if (prev) |p| for (takes_value) |o| if (std.mem.eql(u8, p, o)) return false;
    return true;
}

/// Whether `arg`, the value of the option `prev` names, is a path nvim reads
/// against its own cwd, which is not the shell's (the frontends start nvim in
/// HOME): `-u init.lua`, `-S Session.vim`. nvim's special values
/// (`-u NONE`, `-u NORC`, `-i NONE`) and URLs are no paths. After nvim's own
/// `--` nothing is an option value.
pub fn nvimOptionValueIsPath(prev: ?[]const u8, arg: []const u8, after_dash_dash: bool) bool {
    const p = prev orelse return false;
    if (after_dash_dash or arg.len == 0 or pathIsUrl(arg)) return false;
    for ([_][]const u8{ "NONE", "NORC", "NOPLUGIN" }) |s| if (std.mem.eql(u8, arg, s)) return false;
    for ([_][]const u8{ "-u", "-i", "-S", "-s", "-w", "-W", "--startuptime" }) |o| if (std.mem.eql(u8, p, o)) return true;
    return false;
}

test "path values of nvim's options are told from the special ones" {
    try std.testing.expect(nvimOptionValueIsPath("-u", "init.lua", false));
    try std.testing.expect(nvimOptionValueIsPath("-S", "Session.vim", false));
    try std.testing.expect(nvimOptionValueIsPath("--startuptime", "t.log", false));
    try std.testing.expect(!nvimOptionValueIsPath("-u", "NONE", false));
    try std.testing.expect(!nvimOptionValueIsPath("-i", "NONE", false));
    try std.testing.expect(!nvimOptionValueIsPath("-c", "set nu", false));
    try std.testing.expect(!nvimOptionValueIsPath("--listen", "nvim.sock", false));
    try std.testing.expect(!nvimOptionValueIsPath("-u", "init.lua", true));
    try std.testing.expect(!nvimOptionValueIsPath(null, "init.lua", false));
}

/// nvim's path_with_url(): a letter, letters, digits or `-`, then `://` or
/// `:\\`. A drive letter (`C:\\x`) is one letter before the colon.
fn pathIsUrl(arg: []const u8) bool {
    if (arg.len == 0 or !std.ascii.isAlphabetic(arg[0])) return false;
    var p: usize = 1;
    while (p < arg.len and (std.ascii.isAlphanumeric(arg[p]) or arg[p] == '-')) p += 1;
    if (p == 1 or p + 3 > arg.len or arg[p] != ':') return false;
    return (arg[p + 1] == '/' and arg[p + 2] == '/') or (arg[p + 1] == '\\' and arg[p + 2] == '\\');
}

test "a URL argument is not a file path" {
    try std.testing.expect(!nvimArgIsFile(null, "scp://host/notes.txt", false));
    try std.testing.expect(!nvimArgIsFile(null, "oil:///tmp", false));
    try std.testing.expect(!nvimArgIsFile(null, "term://bash", true));
    try std.testing.expect(nvimArgIsFile(null, "C:\\\\share\\x", false));
    try std.testing.expect(nvimArgIsFile(null, "a:b", false));
    try std.testing.expect(nvimArgIsFile(null, "my-dir/x://y", false));
}

test "nvimArgIsFile keeps flags, commands and option values out of the file list" {
    try std.testing.expect(nvimArgIsFile(null, "foo.txt", false));
    try std.testing.expect(nvimArgIsFile("-p", "foo.txt", false));
    try std.testing.expect(nvimArgIsFile(null, "C:foo.txt", false));
    try std.testing.expect(!nvimArgIsFile(null, "-p", false));
    try std.testing.expect(!nvimArgIsFile(null, "+10", false));
    try std.testing.expect(!nvimArgIsFile("-u", "NONE", false));
    try std.testing.expect(!nvimArgIsFile("--cmd", "set nu", false));
    try std.testing.expect(!nvimArgIsFile("-t", "main", false));
    try std.testing.expect(!nvimArgIsFile(null, "", false));
    try std.testing.expect(nvimArgIsFile(null, "-u", true));
    try std.testing.expect(nvimArgIsFile(null, "+10", true));
    try std.testing.expect(!nvimArgIsFile(null, "-", true));
}

/// Walks nvim's own command line — what follows zonvie's `--` — token by
/// token, saying which are files. Its `after_dash_dash` is nvim's `--`, not
/// zonvie's: treating zonvie's as nvim's made `zonvie -- -u init.lua` hand
/// nvim `<cwd>/-u <cwd>/init.lua`. nvim's `--` itself is no file.
pub const NvimArgScan = struct {
    prev: ?[]const u8 = null,
    after_dash_dash: bool = false,

    pub fn isFile(self: *NvimArgScan, arg: []const u8) bool {
        defer self.prev = arg;
        if (!self.after_dash_dash and std.mem.eql(u8, arg, "--")) {
            self.after_dash_dash = true;
            return false;
        }
        return nvimArgIsFile(self.prev, arg, self.after_dash_dash);
    }
};

test "nvim's command line keeps its flags until its own --" {
    var scan: NvimArgScan = .{};
    const args = [_][]const u8{ "-u", "init.lua", "+10", "a.txt", "--", "-b.txt", "-" };
    const want = [_]bool{ false, false, false, true, false, true, false };
    for (args, want) |a, w| try std.testing.expectEqual(w, scan.isFile(a));
}

/// A devcontainer workspace or config path as the devcontainer commands can
/// quote it: one pair of Explorer "Copy as path" quotes dropped, and trailing
/// backslashes dropped (`C:\proj\` is `C:\proj`); a root keeps its backslash
/// and gets a `.` after it (`C:\.`). Inside `"..."` a trailing backslash
/// escapes the closing quote, and the rest of the command becomes part of
/// the path. A POSIX path passes through unchanged.
pub fn writeDevcontainerPath(w: *std.Io.Writer, raw: []const u8) !void {
    var p = raw;
    if (p.len >= 2 and p[0] == '"' and p[p.len - 1] == '"') p = p[1 .. p.len - 1];
    while (p.len > 1 and p[p.len - 1] == '\\' and p[p.len - 2] != ':') p = p[0 .. p.len - 1];
    try w.writeAll(p);
    if (p.len > 0 and p[p.len - 1] == '\\') try w.writeByte('.');
}

/// The `devcontainer exec ... nvim --embed` command line, as much of it as
/// fits in `buf`: a truncated command fails at the spawn.
pub fn devcontainerExecCmd(buf: []u8, workspace: []const u8, config_path: ?[]const u8) []const u8 {
    var w = std.Io.Writer.fixed(buf);
    w.writeAll("devcontainer exec --workspace-folder \"") catch {};
    writeDevcontainerPath(&w, workspace) catch {};
    w.writeAll("\"") catch {};
    if (config_path) |cfg| {
        w.writeAll(" --config \"") catch {};
        writeDevcontainerPath(&w, cfg) catch {};
        w.writeAll("\"") catch {};
    }
    w.writeAll(" --remote-env XDG_CONFIG_HOME=/nvim-config nvim --embed") catch {};
    return buf[0..w.end];
}

/// The `devcontainer up` arguments after the workspace and config paths, each
/// NUL-terminated in `buf` so the frontends can apply their own shell quoting
/// per argument: the Neovim feature pinned to its stable release (nightly
/// builds with assertions on and aborts in msg_scroll_flush; the pin also
/// changes the feature hash, so a rebuild drops a cached nightly layer), the
/// bind mount of the user's nvim config where devcontainerExecCmd's
/// XDG_CONFIG_HOME finds it, and the rebuild flag.
pub fn devcontainerUpArgs(buf: []u8, nvim_config_dir: []const u8, rebuild: bool) []const u8 {
    var w = std.Io.Writer.fixed(buf);
    w.writeAll("--additional-features\x00{\"ghcr.io/duduribeiro/devcontainer-features/neovim:1\":{\"version\":\"stable\"}}\x00") catch {};
    w.writeAll("--mount\x00type=bind,source=") catch {};
    w.writeAll(nvim_config_dir) catch {};
    w.writeAll(",target=/nvim-config/nvim\x00") catch {};
    if (rebuild) w.writeAll("--remove-existing-container\x00") catch {};
    return buf[0..w.end];
}

test "the devcontainer up arguments pin the stable feature and mount the nvim config" {
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        "--additional-features\x00{\"ghcr.io/duduribeiro/devcontainer-features/neovim:1\":{\"version\":\"stable\"}}\x00" ++
            "--mount\x00type=bind,source=/home/me/.config/nvim,target=/nvim-config/nvim\x00--remove-existing-container\x00",
        devcontainerUpArgs(&buf, "/home/me/.config/nvim", true),
    );
    // Without a rebuild the existing container is kept.
    const keep = devcontainerUpArgs(&buf, "C:\\Users\\me\\AppData\\Local\\nvim", false);
    try std.testing.expect(std.mem.indexOf(u8, keep, "--remove-existing-container") == null);
    try std.testing.expect(std.mem.indexOf(u8, keep, "source=C:\\Users\\me\\AppData\\Local\\nvim,target=/nvim-config/nvim\x00") != null);
    // The mount lands where the exec command's XDG_CONFIG_HOME looks.
    var exec_buf: [256]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, devcontainerExecCmd(&exec_buf, "/w", null), "XDG_CONFIG_HOME=/nvim-config ") != null);
}

test "a devcontainer path drops what would break the quoted argument" {
    const cases = [_]struct { raw: []const u8, want: []const u8 }{
        .{ .raw = ".\\proj\\", .want = ".\\proj" },
        .{ .raw = "C:\\My Dir\\\\", .want = "C:\\My Dir" },
        .{ .raw = "\"C:\\proj\"", .want = "C:\\proj" },
        .{ .raw = "C:\\", .want = "C:\\." },
        .{ .raw = "\"D:\\\"", .want = "D:\\." },
        .{ .raw = "/work/app", .want = "/work/app" },
        .{ .raw = "/work/app/", .want = "/work/app/" },
        .{ .raw = "\\", .want = "\\." },
    };
    for (cases) |case| {
        var buf: [64]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try writeDevcontainerPath(&w, case.raw);
        try std.testing.expectEqualStrings(case.want, buf[0..w.end]);
    }
}

test "the devcontainer exec command quotes both paths and embeds nvim" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "devcontainer exec --workspace-folder \"/work/app\" --remote-env XDG_CONFIG_HOME=/nvim-config nvim --embed",
        devcontainerExecCmd(&buf, "/work/app", null),
    );
    try std.testing.expectEqualStrings(
        "devcontainer exec --workspace-folder \"C:\\proj\" --config \"C:\\proj\\.devcontainer\\devcontainer.json\" --remote-env XDG_CONFIG_HOME=/nvim-config nvim --embed",
        devcontainerExecCmd(&buf, "\"C:\\proj\\\"", "C:\\proj\\.devcontainer\\devcontainer.json"),
    );
}

test "an ssh target splits its port off the last colon, only when numeric" {
    const plain = sshTarget("me@host");
    try std.testing.expectEqualStrings("me@host", plain.host);
    try std.testing.expect(plain.port == null);
    const with_port = sshTarget("me@host:2222");
    try std.testing.expectEqualStrings("me@host", with_port.host);
    try std.testing.expectEqual(@as(?u16, 2222), with_port.port);
    // Not a port: the colon stays in the host.
    const alias = sshTarget("me@host:dev");
    try std.testing.expectEqualStrings("me@host:dev", alias.host);
    try std.testing.expect(alias.port == null);
    try std.testing.expectEqualStrings("host:", sshTarget("host:").host);
    try std.testing.expectEqualStrings("host:99999", sshTarget("host:99999").host);
}

test "a bare flag takes the next token only when it is a value" {
    try std.testing.expect(cliNextIsValue("me@host"));
    try std.testing.expect(!cliNextIsValue("--dialog"));
    try std.testing.expect(!cliNextIsValue("-u"));
    try std.testing.expect(!cliNextIsValue(null));
}

// ---------------------------------------------------------------------------
// File drops

/// Whether a drop inserts the path into the command line rather than opening
/// the file: always on the external cmdline window itself (`force`); never on
/// a buffer surface while the cmdline has its own window; otherwise while the
/// built-in cmdline is up.
pub fn dropInsertsPath(mode: []const u8, has_external_cmdline: bool, force: bool) bool {
    if (force) return true;
    if (has_external_cmdline) return false;
    return std.mem.startsWith(u8, mode, "cmdline");
}

/// What a file drag shows over a surface: the "link" badge when the drop
/// will insert its paths (`dropInsertsPath`), "copy" when it will open them
/// (windows/ui/drop_target.zig effectFor). An action the source does not
/// offer must not be answered, so the other one stands in rather than the
/// drop being refused.
pub const DropFeedback = enum { none, copy, link };

pub fn dropFeedback(inserts_path: bool, offers_copy: bool, offers_link: bool) DropFeedback {
    if (inserts_path and offers_link) return .link;
    if (!inserts_path and offers_copy) return .copy;
    if (offers_copy) return .copy;
    if (offers_link) return .link;
    return .none;
}

/// `path` as Neovim's fnameescape() writes it for a `:e`-style argument: its
/// PATH_ESC_CHARS backslashed, plus a leading `>`, `+` or lone `-`, which are
/// special at the start of :edit/:write/:cd. With `backslash_is_separator`
/// (a Windows server) `$` and `\` are plain path bytes and `[{!` are in the
/// default 'isfname', so none of them is escaped. Needs
/// `out.len >= 2 * path.len + 1`; null when the result does not fit.
pub fn escapePathForCmdline(out: []u8, path: []const u8, backslash_is_separator: bool) ?[]const u8 {
    const special: []const u8 = if (backslash_is_separator) " \t\n*?`%#'\"|<" else " \t\n*?[{`$\\%#'\"|!<";
    var n: usize = 0;
    if (path.len > 0 and (path[0] == '>' or path[0] == '+' or (path[0] == '-' and path.len == 1))) {
        if (n >= out.len) return null;
        out[n] = '\\';
        n += 1;
    }
    for (path) |ch| {
        if (std.mem.indexOfScalar(u8, special, ch) != null) {
            if (n >= out.len) return null;
            out[n] = '\\';
            n += 1;
        }
        if (n >= out.len) return null;
        out[n] = ch;
        n += 1;
    }
    return out[0..n];
}

test "a drop inserts the path only onto a command line" {
    try std.testing.expect(dropInsertsPath("cmdline_normal", false, false));
    try std.testing.expect(!dropInsertsPath("cmdline_normal", true, false));
    try std.testing.expect(dropInsertsPath("normal", true, true));
    try std.testing.expect(!dropInsertsPath("normal", false, false));
    try std.testing.expect(!dropInsertsPath("", false, false));
}

test "a drag shows link over a command line and copy elsewhere, within what the source offers" {
    try std.testing.expectEqual(DropFeedback.link, dropFeedback(true, true, true));
    try std.testing.expectEqual(DropFeedback.copy, dropFeedback(false, true, true));
    try std.testing.expectEqual(DropFeedback.copy, dropFeedback(true, true, false));
    try std.testing.expectEqual(DropFeedback.link, dropFeedback(false, false, true));
    try std.testing.expectEqual(DropFeedback.none, dropFeedback(true, false, false));
}

test "a cmdline path is escaped as fnameescape escapes it" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("a\\*b\\ c\\?.txt", escapePathForCmdline(&buf, "a*b c?.txt", false).?);
    try std.testing.expectEqualStrings(
        "\\%\\#\\|\\\"\\'\\[\\{\\$\\`\\!\\<\\\\\\\t\\\n",
        escapePathForCmdline(&buf, "%#|\"'[{$`!<\\\t\n", false).?,
    );
    // `]` and `}` are not special; `>`, `+` and a lone `-` only lead.
    try std.testing.expectEqualStrings("a]}>+-", escapePathForCmdline(&buf, "a]}>+-", false).?);
    try std.testing.expectEqualStrings("\\+x", escapePathForCmdline(&buf, "+x", false).?);
    try std.testing.expectEqualStrings("\\>x", escapePathForCmdline(&buf, ">x", false).?);
    try std.testing.expectEqualStrings("\\-", escapePathForCmdline(&buf, "-", false).?);
    try std.testing.expectEqualStrings("-x", escapePathForCmdline(&buf, "-x", false).?);
    try std.testing.expectEqualStrings("", escapePathForCmdline(&buf, "", false).?);
}

test "a Windows server keeps backslashes, dollars and the isfname brackets" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "C:\\Users\\me\\[a]\\ $b\\*!.txt",
        escapePathForCmdline(&buf, "C:\\Users\\me\\[a] $b*!.txt", true).?,
    );
}

test "a cmdline path that does not fit is refused, not cut" {
    var buf: [3]u8 = undefined;
    try std.testing.expect(escapePathForCmdline(&buf, "a b", false) == null);
    try std.testing.expectEqualStrings("a\\ ", escapePathForCmdline(&buf, "a ", false).?);
}

// ---------------------------------------------------------------------------
// Custom shaders

/// Whether a Shadertoy-style shader reads a uniform that changes every frame,
/// so its surface has to keep drawing while nothing else changes. Whole words
/// only. iResolution, iSampleRate and iChannel0 are constant, and iMouse is
/// not implemented (always zero), so none of them animates.
pub fn shaderNeedsAnimation(source: []const u8) bool {
    return containsAnyWord(source, &.{ "iTime", "iTimeDelta", "iFrame", "iFrameRate", "iDate" });
}

/// Whether a shader reads the cell-age inputs. Gates the core's stamp lists
/// and the cell-age texture. `zonvieCellAge` is the preamble's wrapper around
/// iCellAge, so a shader that only calls it still needs the texture bound.
pub fn shaderUsesEditInputs(source: []const u8) bool {
    return containsAnyWord(source, &.{
        "iCellAge",       "zonvieCellAge",  "iCellSize",      "iGridOrigin", "iTimeLastEdit",
        "zonvieCellAt",   "zonvieCellGeom", "iCursorCellSize", "iLayers", "iLayerCount",
        "zonvieLayerCount", "zonvieLayerRect", "zonvieLayerGrid", "zonvieLayerFlags",
        "iRootRows",
    }) or shaderUsesCellText(source);
}

/// Whether a shader reads the cell-text texture (iCellText, or the
/// preamble's zonvieCellText wrappers). Gates the row deliveries and the
/// texture, which an age-only shader never pays for.
pub fn shaderUsesCellText(source: []const u8) bool {
    return containsAnyWord(source, &.{
        "iCellText",          "zonvieCellText",     "zonvieCellTextAt",  "zonvieCellAt4",
        "zonvieCellFg",       "zonvieCellFgAt",     "zonvieCellBg",      "zonvieCellBgAt",
        "zonvieCellAttr",     "zonvieCellAttrAt",   "zonvieCellGroups",  "zonvieCellGroupsAt",
        "zonvieCellHasGroup", "zonvieCellHasGroupAt",
    });
}

/// Whether a shader reads iPrevFrame. Gates the feedback pair and the copy
/// pass it costs, so a cell-age-only shader still renders straight into the
/// drawable.
pub fn shaderUsesPrevFrame(source: []const u8) bool {
    return containsAnyWord(source, &.{"iPrevFrame"});
}

/// Whether a shader reads iBelowFloats. Gates the below-floats texture and
/// the extra non-float pass that fills it.
pub fn shaderUsesBelowFloats(source: []const u8) bool {
    return containsAnyWord(source, &.{"iBelowFloats"});
}

/// Whether a shader opts into drawing the cursor itself with the
/// `@zonvie-owns-cursor` comment token. The frontend then skips its native
/// cursor pass and glow for every shape, block included.
pub fn shaderOwnsCursor(source: []const u8) bool {
    return std.mem.indexOf(u8, source, "@zonvie-owns-cursor") != null;
}

/// Highest number of groups a shader can declare: one bit each in a texel's w.
pub const max_hl_groups = 32;

/// Shader input classes a frontend must serve. C ABI values: they cross
/// zonvie_core.h, so they must not change.
pub const SHADER_INPUT_CELL_AGE: u32 = 1 << 0;
pub const SHADER_INPUT_CELL_TEXT: u32 = 1 << 1;

/// zonvie_shader_state.active_kind values (ZONVIE_SHADER_ACTIVE_*). C ABI
/// values, re-exported by c_api.zig; they must not change.
pub const SHADER_ACTIVE_DEFAULT: u32 = 0;
pub const SHADER_ACTIVE_NONE: u32 = 1;
pub const SHADER_ACTIVE_NAMED: u32 = 2;

/// Which compiled chain a frontend draws for the core's active selection.
pub const ShaderActiveChoice = union(enum) {
    /// The named chain is not compiled (pending or failed): keep drawing
    /// whatever is drawn now.
    keep_current,
    none,
    /// The [shaders] chain.
    default,
    /// Index into `cached_names`.
    named: usize,
};

/// `cached_names` are the named chains the frontend holds compiled;
/// `has_default` whether the [shaders] chain compiled at least one pass.
pub fn shaderActiveChoice(active_kind: u32, active_name: []const u8, cached_names: []const []const u8, has_default: bool) ShaderActiveChoice {
    return switch (active_kind) {
        SHADER_ACTIVE_NAMED => for (cached_names, 0..) |name, i| {
            if (std.mem.eql(u8, name, active_name)) break .{ .named = i };
        } else .keep_current,
        SHADER_ACTIVE_NONE => .none,
        else => if (has_default) .default else .none,
    };
}

/// Whether a frontend may drop the cached chains its listing did not name.
/// The listing (zonvie_core_shader_state, then zonvie_core_shader_chain_info
/// per index) is not atomic: an undefine and a define between two reads can
/// shift a live chain past the indices read. `rev_before` is the state's
/// revision read before the listing and `rev_after` one read after it; a
/// changed revision means the list may be wrong, so nothing is dropped this
/// round. Every registry change fires on_shader_chains_changed after it, so
/// the next sync lists again. `complete`: every index was read and fit.
pub fn shaderChainsPrunable(rev_before: u32, rev_after: u32, complete: bool) bool {
    return complete and rev_before == rev_after;
}

test "shader chains prunable: only a complete listing at one revision" {
    try std.testing.expect(shaderChainsPrunable(7, 7, true));
    try std.testing.expect(!shaderChainsPrunable(7, 8, true));
    try std.testing.expect(!shaderChainsPrunable(7, 7, false));
    try std.testing.expect(!shaderChainsPrunable(0xFFFF_FFFF, 0, true));
}

/// One layer of a surface for windowChainPlan (zonvie_window_chain_layer).
pub const WindowChainLayer = extern struct {
    grid_id: i64,
    /// Where this frame draws the layer, surface px.
    x_px: i32,
    y_px: i32,
    w_px: i32,
    h_px: i32,
    /// zonvie_layer.z; the root is 0.
    z: i32,
    /// Non-zero: the layer's window has a shader chain to run.
    chained: u32,
};

/// zonvie_window_chain_step.kind values. C ABI values; they must not change.
pub const WINDOW_CHAIN_STEP_RUN: u32 = 0;
pub const WINDOW_CHAIN_STEP_REDRAW: u32 = 1;

/// One step of a surface's window-chain composition (zonvie_window_chain_step).
pub const WindowChainStep = extern struct {
    kind: u32,
    /// Index into the layers the plan was made from.
    layer: u32,
    /// REDRAW only: the part of the layer to redraw, surface px.
    clip_x_px: i32,
    clip_y_px: i32,
    clip_w_px: i32,
    clip_h_px: i32,
};

/// The index of the layer with the lowest z above `above` and at most
/// `z_limit`, or null. z is unique per surface.
fn nextLayerByZ(layers: []const WindowChainLayer, above: ?i32, z_limit: i32) ?usize {
    var pick: ?usize = null;
    for (layers, 0..) |l, i| {
        if (l.z > z_limit) continue;
        if (above) |a| if (l.z <= a) continue;
        if (pick == null or l.z < layers[pick.?].z) pick = i;
    }
    return pick;
}

/// The order a surface composes its window chains in, the same on every
/// frontend. Walks `layers` by ascending z, leaving out those above
/// `z_limit`. A chained layer gives one RUN step. A layer that is not chained
/// gives one REDRAW step for each chained layer below it whose rect it
/// intersects, clipped to that intersection (in ascending z of the chained
/// layer). A chained layer over another needs no redraw: its own RUN pastes
/// it. Returns the number of steps the plan has; writes the first
/// `out.len`. Pure; no allocation (n is a surface's layer count).
pub fn windowChainPlan(layers: []const WindowChainLayer, z_limit: i32, out: []WindowChainStep) usize {
    // Pre: z unique per surface. nextLayerByZ walks by strictly ascending z,
    // so a second layer at a z already taken would get no step at all.
    if (@import("builtin").mode == .Debug) {
        for (layers, 0..) |a, i| for (layers[i + 1 ..]) |b| std.debug.assert(a.z != b.z);
    }
    var n: usize = 0;
    var z: ?i32 = null;
    while (nextLayerByZ(layers, z, z_limit)) |i| {
        const l = layers[i];
        z = l.z;
        if (l.chained != 0) {
            if (n < out.len) out[n] = .{ .kind = WINDOW_CHAIN_STEP_RUN, .layer = @intCast(i), .clip_x_px = 0, .clip_y_px = 0, .clip_w_px = 0, .clip_h_px = 0 };
            n += 1;
            continue;
        }
        var below: ?i32 = null;
        while (nextLayerByZ(layers, below, l.z -| 1)) |j| {
            const c = layers[j];
            below = c.z;
            if (c.chained == 0) continue;
            const x0 = @max(l.x_px, c.x_px);
            const y0 = @max(l.y_px, c.y_px);
            const x1 = @min(l.x_px +| l.w_px, c.x_px +| c.w_px);
            const y1 = @min(l.y_px +| l.h_px, c.y_px +| c.h_px);
            if (x1 <= x0 or y1 <= y0) continue;
            if (n < out.len) out[n] = .{ .kind = WINDOW_CHAIN_STEP_REDRAW, .layer = @intCast(i), .clip_x_px = x0, .clip_y_px = y0, .clip_w_px = x1 - x0, .clip_h_px = y1 - y0 };
            n += 1;
        }
    }
    return n;
}

/// One (grid, chain name) of zonvie_core_shader_window_chains
/// (zonvie_shader_window_chain): the name is NUL-terminated in
/// SHADER_NAME_MAX + 1 bytes. C ABI layout; it must not change.
pub const ShaderWindowChain = extern struct {
    grid_id: i64,
    name: [64]u8,
};

/// One layer of a surface as a window-chain state would be made for it.
/// `w_px` / `h_px`: the layer's draw size (a grid in its own font: its
/// extent), which is the size of every texture of its state. `cols` /
/// `rows`: its cell grid, the size of its iCellAge and iRowOffset.
/// C ABI layout (zonvie_window_chain_candidate); it must not change.
pub const WindowChainCandidate = extern struct { grid_id: i64, z: i32, w_px: u32, h_px: u32, flagged: bool, cols: u32 = 0, rows: u32 = 0 };

/// A layer that gets a window-chain state: its grid, texture size, cell
/// grid and the chain name, which points into the `names` it was made from.
pub const WindowChainWant = struct { grid_id: i64, w: u32, h: u32, name: []const u8, cols: u32 = 0, rows: u32 = 0 };

/// Which layers of a surface get a window-chain state. A layer does when it
/// carries ZONVIE_LAYER_SHADER_CHAIN (`flagged`), `names` (what
/// zonvie_core_shader_window_chains returned) lists its grid, and its draw
/// size is not empty. A flagged layer without a name is one whose names are
/// older than the layout; it gets none until they are read again
/// (windowChainUnnamedKey tells the caller to). When more
/// qualify than `out` holds, the lowest z are kept. Written in ascending z.
/// Returns how many of `out` were written. Pure; no allocation.
pub fn windowChainWants(layers: []const WindowChainCandidate, names: []const ShaderWindowChain, out: []WindowChainWant) usize {
    var n: usize = 0;
    var above: ?i32 = null;
    while (n < out.len) {
        const pick = nextWindowChainWant(layers, above, names) orelse break;
        const l = layers[pick.layer];
        above = l.z;
        const raw = &names[pick.name].name;
        out[n] = .{ .grid_id = l.grid_id, .w = l.w_px, .h = l.h_px, .name = std.mem.sliceTo(raw, 0), .cols = l.cols, .rows = l.rows };
        n += 1;
    }
    return n;
}

/// windowChainWants for a caller that keeps the names itself
/// (zonvie_window_chain_wants): `named` are the grids
/// zonvie_core_shader_window_chains listed, and `out` gets the indices into
/// `layers` of those that get a state, by the same rule and in the same
/// order. Returns how many of `out` were written. Pure; no allocation.
pub fn windowChainWantIndices(layers: []const WindowChainCandidate, named: []const i64, out: []u32) usize {
    var n: usize = 0;
    var above: ?i32 = null;
    while (n < out.len) {
        const pick = nextWindowChainWant(layers, above, named) orelse break;
        above = layers[pick.layer].z;
        out[n] = @intCast(pick.layer);
        n += 1;
    }
    return n;
}

/// The layer with the lowest z above `above` that gets a state, and where
/// `names` lists its grid. `names` is a slice of ShaderWindowChain or of
/// grid ids.
fn nextWindowChainWant(layers: []const WindowChainCandidate, above: ?i32, names: anytype) ?struct { layer: usize, name: usize } {
    var pick: ?usize = null;
    var pick_name: usize = 0;
    for (layers, 0..) |l, i| {
        if (!l.flagged or l.w_px == 0 or l.h_px == 0) continue;
        if (above) |a| if (l.z <= a) continue;
        if (pick != null and l.z >= layers[pick.?].z) continue;
        const ni = for (names, 0..) |nm, k| {
            const id: i64 = if (@TypeOf(nm) == i64) nm else nm.grid_id;
            if (id == l.grid_id) break k;
        } else continue;
        pick = i;
        pick_name = ni;
    }
    return .{ .layer = pick orelse return null, .name = pick_name };
}

/// What of a chain decides which textures a window's state holds.
pub const WindowChainTraits = struct {
    passes: usize,
    uses_prev_frame: bool,
    uses_below_floats: bool,
    /// The chain reads iCellAge, iRowOffset or iCellText.
    uses_edit_inputs: bool,
};

/// What the window of a WindowChainWant is, for the textures its state holds.
pub const WindowChainKind = struct { is_float: bool, translucent: bool };

/// What a window-chain state holds besides its input and output, for one
/// chain on one window. The same on every frontend.
pub const WindowChainNeeds = struct {
    /// The two textures the passes between the first and the last write.
    pong: bool,
    /// iPrevFrame.
    feedback: bool,
    /// The frame under the window: a translucent window's paste lays the
    /// result over it, and a float's chain reads it as iBelowFloats (a
    /// split's reads the background texel).
    below: bool,
    /// iCellAge and iRowOffset, one texel per cell.
    cells: bool,
    /// The translucent paste: the result laid over `below`.
    paste_over_below: bool,
};

/// WindowChainNeeds as bits (zonvie_window_chain_needs). C ABI values; they
/// must not change.
pub const WINDOW_CHAIN_NEED_PONG: u32 = 1 << 0;
pub const WINDOW_CHAIN_NEED_FEEDBACK: u32 = 1 << 1;
pub const WINDOW_CHAIN_NEED_BELOW: u32 = 1 << 2;
pub const WINDOW_CHAIN_NEED_CELLS: u32 = 1 << 3;
pub const WINDOW_CHAIN_NEED_PASTE_OVER_BELOW: u32 = 1 << 4;

/// What one window's state holds for `chain`. Pure.
pub fn windowChainNeeds(chain: WindowChainTraits, kind: WindowChainKind, cols: u32, rows: u32) WindowChainNeeds {
    return .{
        .pong = chain.passes >= 2,
        .feedback = chain.uses_prev_frame,
        .below = kind.translucent or (kind.is_float and chain.uses_below_floats),
        .cells = chain.uses_edit_inputs and cols != 0 and rows != 0,
        .paste_over_below = kind.translucent,
    };
}

pub fn windowChainNeedBits(needs: WindowChainNeeds) u32 {
    return (if (needs.pong) WINDOW_CHAIN_NEED_PONG else 0) |
        (if (needs.feedback) WINDOW_CHAIN_NEED_FEEDBACK else 0) |
        (if (needs.below) WINDOW_CHAIN_NEED_BELOW else 0) |
        (if (needs.cells) WINDOW_CHAIN_NEED_CELLS else 0) |
        (if (needs.paste_over_below) WINDOW_CHAIN_NEED_PASTE_OVER_BELOW else 0);
}

test "windowChainNeeds: what each kind of window holds" {
    const plain: WindowChainTraits = .{ .passes = 1, .uses_prev_frame = false, .uses_below_floats = false, .uses_edit_inputs = false };
    const split: WindowChainKind = .{ .is_float = false, .translucent = false };
    const float: WindowChainKind = .{ .is_float = true, .translucent = false };
    const glass: WindowChainKind = .{ .is_float = true, .translucent = true };
    try std.testing.expectEqual(WindowChainNeeds{ .pong = false, .feedback = false, .below = false, .cells = false, .paste_over_below = false }, windowChainNeeds(plain, split, 80, 24));
    try std.testing.expectEqual(@as(u32, 0), windowChainNeedBits(windowChainNeeds(plain, split, 80, 24)));
    // Only a float's chain reads the frame under it; a split's reads the
    // background texel.
    var below = plain;
    below.uses_below_floats = true;
    try std.testing.expect(!windowChainNeeds(below, split, 80, 24).below);
    try std.testing.expect(windowChainNeeds(below, float, 80, 24).below);
    // A translucent window holds it whatever its chain reads.
    const g = windowChainNeeds(plain, glass, 80, 24);
    try std.testing.expect(g.below and g.paste_over_below);
    try std.testing.expectEqual(WINDOW_CHAIN_NEED_BELOW | WINDOW_CHAIN_NEED_PASTE_OVER_BELOW, windowChainNeedBits(g));
    var full = plain;
    full.passes = 2;
    full.uses_prev_frame = true;
    full.uses_edit_inputs = true;
    const f = windowChainNeeds(full, split, 80, 24);
    try std.testing.expect(f.pong and f.feedback and f.cells);
    try std.testing.expectEqual(WINDOW_CHAIN_NEED_PONG | WINDOW_CHAIN_NEED_FEEDBACK | WINDOW_CHAIN_NEED_CELLS, windowChainNeedBits(f));
    // No cells, no cell textures.
    try std.testing.expect(!windowChainNeeds(full, split, 0, 24).cells);
}

/// Where the native cursor goes when it may be on a window with a chain.
pub const WindowChainCursor = struct {
    /// Draw the native cursor into the window chain's input, after the
    /// layer, so it goes through the chain and a layer redrawn above the
    /// window covers it.
    draw_native: bool,
    /// The window's chain has the cursor this frame: the surface draws it
    /// nowhere else.
    taken: bool,
};

/// zonvie_window_chain_cursor bits. C ABI values; they must not change.
pub const WINDOW_CHAIN_CURSOR_DRAW_NATIVE: u32 = 1 << 0;
pub const WINDOW_CHAIN_CURSOR_TAKEN: u32 = 1 << 1;

/// The cursor rule of a window chain's RUN step, the same on every frontend.
/// - `inside`: the cursor is on this window.
/// - `owns_vertices`: the surface's native cursor belongs to this window.
/// - `chain_draws_cursor`: the window's chain draws a cursor itself
///   (`@zonvie-owns-cursor`) and has a rect to draw.
/// - `surface_chain_draws_cursor`: the whole-surface chain draws it.
/// A cursor elsewhere, or one the whole-surface chain draws, is left to the
/// surface. Otherwise the window's chain has it: drawn by the chain when it
/// draws one, natively into its input when not. Pure.
pub fn windowChainCursor(inside: bool, owns_vertices: bool, chain_draws_cursor: bool, surface_chain_draws_cursor: bool) WindowChainCursor {
    const taken = inside and !surface_chain_draws_cursor and (chain_draws_cursor or owns_vertices);
    return .{ .draw_native = taken and !chain_draws_cursor, .taken = taken };
}

test "windowChainCursor: native into the input unless a chain draws the cursor" {
    // On the window, no chain draws it: native, into the input.
    try std.testing.expectEqual(WindowChainCursor{ .draw_native = true, .taken = true }, windowChainCursor(true, true, false, false));
    // The window's chain draws it.
    try std.testing.expectEqual(WindowChainCursor{ .draw_native = false, .taken = true }, windowChainCursor(true, true, true, false));
    try std.testing.expectEqual(WindowChainCursor{ .draw_native = false, .taken = true }, windowChainCursor(true, false, true, false));
    // The whole-surface chain draws it: the window leaves it alone.
    try std.testing.expectEqual(WindowChainCursor{ .draw_native = false, .taken = false }, windowChainCursor(true, true, false, true));
    try std.testing.expectEqual(WindowChainCursor{ .draw_native = false, .taken = false }, windowChainCursor(true, true, true, true));
    // Elsewhere, or with no native cursor of this window to draw.
    try std.testing.expectEqual(WindowChainCursor{ .draw_native = false, .taken = false }, windowChainCursor(false, false, true, false));
    try std.testing.expectEqual(WindowChainCursor{ .draw_native = false, .taken = false }, windowChainCursor(true, false, false, false));
}

/// The limits a surface's window chains can pass. A surface past one draws
/// without its window chains (flagged_layers: without those past the
/// limit), the same on every frontend, and says so in the log
/// (windowChainLimitNote). C ABI values; they must not change.
pub const WindowChainLimit = enum(u32) {
    /// Layers flagged as having a chain that a reconcile looks at.
    flagged_layers = 0,
    /// Layers of the surface the stage plans.
    stage_layers = 1,
    /// Steps of the stage's plan.
    stage_steps = 2,
};

pub const window_chain_flagged_layers_max: usize = 32;
pub const window_stage_layers_max: usize = 128;
pub const window_stage_steps_max: usize = 256;

pub fn windowChainLimitMax(limit: WindowChainLimit) usize {
    return switch (limit) {
        .flagged_layers => window_chain_flagged_layers_max,
        .stage_layers => window_stage_layers_max,
        .stage_steps => window_stage_steps_max,
    };
}

/// Record that a surface has `count` of what `limit` bounds. `logged` is the
/// surface's own, zero at first: one bit per limit, set while the surface
/// is over it. Returns the line to log, in `buf`, the first time the count
/// is over the limit since it was last within it; null otherwise. So a
/// surface that stays over a limit logs once. A `buf` too small for the
/// line (128 bytes hold any) returns null and leaves the bit clear. Pure.
pub fn windowChainLimitNote(logged: *u32, limit: WindowChainLimit, count: usize, buf: []u8) ?[]const u8 {
    const bit = @as(u32, 1) << @intCast(@intFromEnum(limit));
    const max = windowChainLimitMax(limit);
    if (count <= max) {
        logged.* &= ~bit;
        return null;
    }
    if (logged.* & bit != 0) return null;
    const effect = switch (limit) {
        .flagged_layers => "the windows past it are drawn without their chains",
        .stage_layers, .stage_steps => "drawn without window chains",
    };
    const line = std.fmt.bufPrint(buf, "[WindowChain] {t}: {d} over the limit of {d}; {s}", .{ limit, count, max, effect }) catch return null;
    logged.* |= bit;
    return line;
}

test "windowChainLimitNote: one line each time a limit is passed" {
    var logged: u32 = 0;
    var buf: [128]u8 = undefined;
    try std.testing.expect(windowChainLimitNote(&logged, .stage_layers, 128, &buf) == null);
    try std.testing.expectEqualStrings(
        "[WindowChain] stage_layers: 129 over the limit of 128; drawn without window chains",
        windowChainLimitNote(&logged, .stage_layers, 129, &buf).?,
    );
    // Still over: nothing more.
    try std.testing.expect(windowChainLimitNote(&logged, .stage_layers, 200, &buf) == null);
    // Another limit has its own bit.
    try std.testing.expect(windowChainLimitNote(&logged, .stage_steps, 257, &buf) != null);
    // Back within it and over again: a new line.
    try std.testing.expect(windowChainLimitNote(&logged, .stage_layers, 3, &buf) == null);
    try std.testing.expect(windowChainLimitNote(&logged, .stage_layers, 129, &buf) != null);
    try std.testing.expectEqualStrings(
        "[WindowChain] flagged_layers: 33 over the limit of 32; the windows past it are drawn without their chains",
        windowChainLimitNote(&logged, .flagged_layers, 33, &buf).?,
    );
    // A buffer too small for the line logs nothing and does not count as logged.
    var fresh: u32 = 0;
    var small: [8]u8 = undefined;
    try std.testing.expect(windowChainLimitNote(&fresh, .stage_steps, 257, &small) == null);
    try std.testing.expectEqual(@as(u32, 0), fresh);
    try std.testing.expect(windowChainLimitNote(&fresh, .stage_steps, 257, &buf) != null);
}

test "window chain want indices: the same picks as windowChainWants" {
    var layers: [20]WindowChainCandidate = undefined;
    var names: [20]ShaderWindowChain = undefined;
    var named: [20]i64 = undefined;
    for (0..20) |i| {
        const g: i64 = @intCast(100 + i);
        layers[i] = .{ .grid_id = g, .z = @intCast(40 - i), .w_px = 10, .h_px = if (i == 19) 0 else 10, .flagged = i != 18 };
        names[i] = wname(g, "x");
        named[i] = g;
    }
    var wants: [16]WindowChainWant = undefined;
    var idx: [16]u32 = undefined;
    // Grid 100 is not named.
    const n = windowChainWants(&layers, names[1..], &wants);
    try std.testing.expectEqual(n, windowChainWantIndices(&layers, named[1..], &idx));
    try std.testing.expectEqual(@as(usize, 16), n);
    for (wants[0..n], idx[0..n]) |w, i| try std.testing.expectEqual(w.grid_id, layers[i].grid_id);
    try std.testing.expectEqual(@as(usize, 0), windowChainWantIndices(&layers, &.{}, &idx));
}

/// The flagged layers of `layers` whose grid `names` does not list: 0 when
/// there is none, otherwise a key that identifies that set of grids. Such a
/// layer belongs to a window that got its grid after the names were read, so
/// the caller must read the names again (zonvie_core_shader_window_chains).
/// A caller re-reads only when the key differs from the one it last re-read
/// for: a window the core still lists no name for after that read does not
/// cause a read on every frame. Pure; no allocation.
pub fn windowChainUnnamedKey(layers: []const WindowChainCandidate, names: []const ShaderWindowChain) u64 {
    var key: u64 = 0;
    for (layers) |l| {
        if (!l.flagged) continue;
        const named = for (names) |nm| {
            if (nm.grid_id == l.grid_id) break true;
        } else false;
        if (named) continue;
        key +%= unnamedGridTerm(l.grid_id);
    }
    return key;
}

/// windowChainUnnamedKey for a caller that already has the unnamed flagged
/// grids (zonvie_window_chain_unnamed_key). Same key for the same set.
pub fn windowChainUnnamedKeyOfGrids(grid_ids: []const i64) u64 {
    var key: u64 = 0;
    for (grid_ids) |id| key +%= unnamedGridTerm(id);
    return key;
}

/// Order-independent sum term; `| 1` keeps a non-empty set off 0.
fn unnamedGridTerm(grid_id: i64) u64 {
    return (@as(u64, @bitCast(grid_id)) *% 0x9E3779B97F4A7C15) | 1;
}

test "window chain unnamed key: the grid-list form agrees with the layer form" {
    const layers = [_]WindowChainCandidate{
        .{ .grid_id = 2, .z = 1, .w_px = 4, .h_px = 4, .flagged = true },
        .{ .grid_id = 3, .z = 2, .w_px = 4, .h_px = 4, .flagged = true },
        .{ .grid_id = 4, .z = 3, .w_px = 4, .h_px = 4, .flagged = false },
    };
    try std.testing.expectEqual(windowChainUnnamedKey(&layers, &.{}), windowChainUnnamedKeyOfGrids(&.{ 3, 2 }));
    try std.testing.expectEqual(@as(u64, 0), windowChainUnnamedKeyOfGrids(&.{}));
}

test "window chain unnamed key: 0 when every flagged layer is named, stable per set" {
    const layers = [_]WindowChainCandidate{
        .{ .grid_id = 1, .z = 0, .w_px = 800, .h_px = 600, .flagged = false },
        .{ .grid_id = 2, .z = 1, .w_px = 400, .h_px = 600, .flagged = true },
        .{ .grid_id = 3, .z = 2, .w_px = 400, .h_px = 600, .flagged = true },
    };
    const both = [_]ShaderWindowChain{ wname(2, "tint"), wname(3, "wave") };
    try std.testing.expectEqual(@as(u64, 0), windowChainUnnamedKey(&layers, &both));
    try std.testing.expectEqual(@as(u64, 0), windowChainUnnamedKey(layers[0..1], &.{}));
    // Grid 3 got its grid after the names were read.
    const old = [_]ShaderWindowChain{wname(2, "tint")};
    const k3 = windowChainUnnamedKey(&layers, &old);
    try std.testing.expect(k3 != 0);
    // Same set, same key: a caller that re-read for it does not again.
    try std.testing.expectEqual(k3, windowChainUnnamedKey(&layers, &old));
    // Another set, another key.
    const k23 = windowChainUnnamedKey(&layers, &.{});
    try std.testing.expect(k23 != 0 and k23 != k3);
}

test "shader active: a named chain not compiled yet keeps the current one" {
    const cached = [_][]const u8{"blue"};
    try std.testing.expectEqual(ShaderActiveChoice.keep_current, shaderActiveChoice(SHADER_ACTIVE_NAMED, "green", &cached, true));
}

test "shader active: none wins over a loaded default" {
    try std.testing.expectEqual(ShaderActiveChoice.none, shaderActiveChoice(SHADER_ACTIVE_NONE, "", &.{}, true));
}

test "shader active: default with no [shaders] chain is none" {
    try std.testing.expectEqual(ShaderActiveChoice.none, shaderActiveChoice(SHADER_ACTIVE_DEFAULT, "", &.{}, false));
    try std.testing.expectEqual(ShaderActiveChoice.default, shaderActiveChoice(SHADER_ACTIVE_DEFAULT, "", &.{}, true));
}

test "shader active: a named chain present in the cache is chosen by index" {
    const cached = [_][]const u8{ "blue", "green" };
    try std.testing.expectEqual(ShaderActiveChoice{ .named = 1 }, shaderActiveChoice(SHADER_ACTIVE_NAMED, "green", &cached, false));
}

fn wcl(grid_id: i64, x: i32, y: i32, w: i32, h: i32, z: i32, chained: bool) WindowChainLayer {
    return .{ .grid_id = grid_id, .x_px = x, .y_px = y, .w_px = w, .h_px = h, .z = z, .chained = @intFromBool(chained) };
}

fn runStep(layer: u32) WindowChainStep {
    return .{ .kind = WINDOW_CHAIN_STEP_RUN, .layer = layer, .clip_x_px = 0, .clip_y_px = 0, .clip_w_px = 0, .clip_h_px = 0 };
}

fn redrawStep(layer: u32, x: i32, y: i32, w: i32, h: i32) WindowChainStep {
    return .{ .kind = WINDOW_CHAIN_STEP_REDRAW, .layer = layer, .clip_x_px = x, .clip_y_px = y, .clip_w_px = w, .clip_h_px = h };
}

test "windowChainPlan: a chained split with a float over it runs, then redraws the float in the overlap" {
    // Input out of z order on purpose: the plan walks by z, indices stay the input's.
    const layers = [_]WindowChainLayer{
        wcl(4, 50, 20, 100, 40, 3, false), // float F
        wcl(1, 0, 0, 200, 100, 0, false), // root
        wcl(3, 100, 0, 100, 100, 2, false), // split B
        wcl(2, 0, 0, 100, 100, 1, true), // split A
    };
    var out: [8]WindowChainStep = undefined;
    const n = windowChainPlan(&layers, std.math.maxInt(i32), &out);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(runStep(3), out[0]);
    try std.testing.expectEqual(redrawStep(0, 50, 20, 50, 40), out[1]);
}

test "windowChainPlan: nothing chained gives no steps" {
    const layers = [_]WindowChainLayer{
        wcl(1, 0, 0, 200, 100, 0, false),
        wcl(2, 0, 0, 100, 100, 1, false),
        wcl(4, 50, 20, 100, 40, 3, false),
    };
    var out: [8]WindowChainStep = undefined;
    try std.testing.expectEqual(@as(usize, 0), windowChainPlan(&layers, std.math.maxInt(i32), &out));
    try std.testing.expectEqual(@as(usize, 0), windowChainPlan(&.{}, std.math.maxInt(i32), &out));
}

test "windowChainPlan: a chained float over a chained split gives two runs in z order and no redraw between them" {
    const layers = [_]WindowChainLayer{
        wcl(4, 50, 20, 100, 40, 3, true),
        wcl(1, 0, 0, 200, 100, 0, false),
        wcl(2, 0, 0, 100, 100, 1, true),
    };
    var out: [8]WindowChainStep = undefined;
    const n = windowChainPlan(&layers, std.math.maxInt(i32), &out);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(runStep(2), out[0]);
    try std.testing.expectEqual(runStep(0), out[1]);
}

test "windowChainPlan: z_limit leaves out the layers above it" {
    const layers = [_]WindowChainLayer{
        wcl(1, 0, 0, 200, 100, 0, false),
        wcl(2, 0, 0, 100, 100, 1, true),
        wcl(4, 50, 20, 100, 40, 3, false),
        wcl(5, 0, 0, 20, 20, 4, true),
    };
    var out: [8]WindowChainStep = undefined;
    // z 1 only: the chained split runs, the float (z 3) and the chained z 4 are out.
    try std.testing.expectEqual(@as(usize, 1), windowChainPlan(&layers, 2, &out));
    try std.testing.expectEqual(runStep(1), out[0]);
    // z_limit is inclusive: at 3 the float's redraw is in, z 4 still out.
    try std.testing.expectEqual(@as(usize, 2), windowChainPlan(&layers, 3, &out));
    try std.testing.expectEqual(redrawStep(2, 50, 20, 50, 40), out[1]);
    // Below every chained layer: nothing.
    try std.testing.expectEqual(@as(usize, 0), windowChainPlan(&layers, 0, &out));
}

test "windowChainPlan: a chained root is run and every layer over it redrawn whole" {
    const layers = [_]WindowChainLayer{
        wcl(1, 0, 0, 200, 100, 0, true),
        wcl(2, 0, 0, 100, 100, 1, false),
        wcl(4, 50, 20, 100, 40, 3, false),
    };
    var out: [8]WindowChainStep = undefined;
    const n = windowChainPlan(&layers, std.math.maxInt(i32), &out);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqual(runStep(0), out[0]);
    try std.testing.expectEqual(redrawStep(1, 0, 0, 100, 100), out[1]);
    try std.testing.expectEqual(redrawStep(2, 50, 20, 100, 40), out[2]);
}

test "windowChainPlan: the return value counts steps past cap" {
    const layers = [_]WindowChainLayer{
        wcl(1, 0, 0, 200, 100, 0, true),
        wcl(2, 0, 0, 100, 100, 1, false),
        wcl(4, 50, 20, 100, 40, 3, false),
    };
    var out: [2]WindowChainStep = undefined;
    out[1] = redrawStep(99, 1, 1, 1, 1);
    try std.testing.expectEqual(@as(usize, 3), windowChainPlan(&layers, std.math.maxInt(i32), out[0..1]));
    try std.testing.expectEqual(runStep(0), out[0]);
    // Nothing past cap is written.
    try std.testing.expectEqual(redrawStep(99, 1, 1, 1, 1), out[1]);
    try std.testing.expectEqual(@as(usize, 3), windowChainPlan(&layers, std.math.maxInt(i32), out[0..0]));
}

fn wname(grid_id: i64, name: []const u8) ShaderWindowChain {
    var out: ShaderWindowChain = .{ .grid_id = grid_id, .name = @splat(0) };
    @memcpy(out.name[0..name.len], name);
    return out;
}

test "window chain wants: only flagged layers that have a name" {
    const layers = [_]WindowChainCandidate{
        .{ .grid_id = 1, .z = 0, .w_px = 800, .h_px = 600, .flagged = false },
        .{ .grid_id = 2, .z = 1, .w_px = 400, .h_px = 600, .flagged = true },
        // Flagged, but the names read from the core do not list it yet.
        .{ .grid_id = 3, .z = 2, .w_px = 400, .h_px = 600, .flagged = true },
        // Named, but not flagged in this layout.
        .{ .grid_id = 4, .z = 3, .w_px = 200, .h_px = 100, .flagged = false },
    };
    const names = [_]ShaderWindowChain{ wname(2, "tint"), wname(4, "wave") };
    var out: [16]WindowChainWant = undefined;
    const n = windowChainWants(&layers, &names, &out);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(i64, 2), out[0].grid_id);
    try std.testing.expectEqualStrings("tint", out[0].name);
    try std.testing.expectEqual(@as(u32, 400), out[0].w);
    try std.testing.expectEqual(@as(u32, 600), out[0].h);
    try std.testing.expectEqual(@as(usize, 0), windowChainWants(&layers, &.{}, &out));
}

test "window chain wants: size is the layer's draw size, font extent included" {
    // A grid in its own font: 20 cols x 5 rows of a 13x27 cell plus its
    // margin, so the draw size is the extent the caller passes, not
    // cols x the surface cell.
    const layers = [_]WindowChainCandidate{
        .{ .grid_id = 7, .z = 4, .w_px = 266, .h_px = 140, .flagged = true, .cols = 20, .rows = 5 },
        // Nothing to draw into: no state.
        .{ .grid_id = 8, .z = 5, .w_px = 0, .h_px = 140, .flagged = true },
    };
    const names = [_]ShaderWindowChain{ wname(7, "glow"), wname(8, "glow") };
    var out: [16]WindowChainWant = undefined;
    const n = windowChainWants(&layers, &names, &out);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(WindowChainWant{ .grid_id = 7, .w = 266, .h = 140, .name = out[0].name, .cols = 20, .rows = 5 }, out[0]);
    try std.testing.expectEqualStrings("glow", out[0].name);
}

test "window chain wants: more than 16 flagged layers keep the 16 lowest z" {
    var layers: [20]WindowChainCandidate = undefined;
    var names: [20]ShaderWindowChain = undefined;
    for (0..20) |i| {
        // z descending with the index, so the 16 kept are not the first 16.
        const g: i64 = @intCast(100 + i);
        layers[i] = .{ .grid_id = g, .z = @intCast(40 - i), .w_px = 10, .h_px = 10, .flagged = true };
        names[i] = wname(g, "x");
    }
    var out: [16]WindowChainWant = undefined;
    const n = windowChainWants(&layers, &names, &out);
    try std.testing.expectEqual(@as(usize, 16), n);
    // Ascending z: z 21 (index 19, grid 119) first, z 36 (index 4, grid 104) last.
    for (out[0..n], 0..) |w, k| try std.testing.expectEqual(@as(i64, 119 - @as(i64, @intCast(k))), w.grid_id);
    // Fewer slots than wants: the lowest z fill them.
    var small: [2]WindowChainWant = undefined;
    try std.testing.expectEqual(@as(usize, 2), windowChainWants(&layers, &names, &small));
    try std.testing.expectEqual(@as(i64, 119), small[0].grid_id);
    try std.testing.expectEqual(@as(i64, 118), small[1].grid_id);
}

/// The highlight-group names a shader declares with
/// `@zonvie-hl-groups: name name ...` (a comment line; the colon must follow
/// the token directly). Names are whitespace-separated up to the end of the
/// line; several declarations append. Bit i of a texel's w is out[i].
/// Duplicates keep their first index; names past max_hl_groups are dropped.
/// Returns the count; the slices point into `source`.
pub fn parseHlGroups(source: []const u8, out: *[max_hl_groups][]const u8) u8 {
    const token = "@zonvie-hl-groups:";
    var n: u8 = 0;
    var search: usize = 0;
    while (std.mem.indexOfPos(u8, source, search, token)) |pos| {
        const line_end = std.mem.indexOfScalarPos(u8, source, pos, '\n') orelse source.len;
        search = line_end;
        var it = std.mem.tokenizeAny(u8, source[pos + token.len .. line_end], " \t\r");
        while (it.next()) |name| {
            if (n == max_hl_groups) return n;
            var dup = false;
            for (out[0..n]) |seen| {
                if (std.mem.eql(u8, seen, name)) dup = true;
            }
            if (dup) continue;
            out[n] = name;
            n += 1;
        }
    }
    return n;
}

test "parseHlGroups reads names in order after the token" {
    var out: [max_hl_groups][]const u8 = undefined;
    const n = parseHlGroups("// @zonvie-hl-groups: @markup.heading.1 @markup.quote  @markup.raw.block  \r\nvoid main() {}\n", &out);
    try std.testing.expectEqual(@as(u8, 3), n);
    try std.testing.expectEqualStrings("@markup.heading.1", out[0]);
    try std.testing.expectEqualStrings("@markup.quote", out[1]);
    try std.testing.expectEqualStrings("@markup.raw.block", out[2]);
}

test "parseHlGroups caps at 32, keeps first of duplicates, ignores a token without colon" {
    var out: [max_hl_groups][]const u8 = undefined;
    try std.testing.expectEqual(@as(u8, 0), parseHlGroups("// @zonvie-hl-groups Comment\n", &out));
    try std.testing.expectEqual(@as(u8, 0), parseHlGroups("// @zonvie-hl-groups :Comment\n", &out));
    const dup = parseHlGroups("// @zonvie-hl-groups: A B A\n// @zonvie-hl-groups: C B\n", &out);
    try std.testing.expectEqual(@as(u8, 3), dup);
    try std.testing.expectEqualStrings("A", out[0]);
    try std.testing.expectEqualStrings("B", out[1]);
    try std.testing.expectEqualStrings("C", out[2]);
    var src: [40 * 4 + 32]u8 = undefined;
    var w: usize = 0;
    for ("// @zonvie-hl-groups:") |ch| {
        src[w] = ch;
        w += 1;
    }
    for (0..40) |i| {
        src[w] = ' ';
        src[w + 1] = 'g';
        src[w + 2] = '0' + @as(u8, @intCast(i / 10));
        src[w + 3] = '0' + @as(u8, @intCast(i % 10));
        w += 4;
    }
    try std.testing.expectEqual(@as(u8, 32), parseHlGroups(src[0..w], &out));
    try std.testing.expectEqualStrings("g00", out[0]);
    try std.testing.expectEqualStrings("g31", out[31]);
}

fn containsAnyWord(source: []const u8, tokens: []const []const u8) bool {
    for (tokens) |tok| {
        var search: usize = 0;
        while (std.mem.indexOfPos(u8, source, search, tok)) |pos| {
            const before_ok = pos == 0 or !isWordPart(source[pos - 1]);
            const after_idx = pos + tok.len;
            const after_ok = after_idx >= source.len or !isWordPart(source[after_idx]);
            if (before_ok and after_ok) return true;
            search = after_idx;
        }
    }
    return false;
}

fn isWordPart(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

test "a shader animates when it reads a per-frame uniform as a whole word" {
    try std.testing.expect(shaderNeedsAnimation("fragColor = vec4(sin(iTime));"));
    try std.testing.expect(shaderNeedsAnimation("float f = float(iFrame);"));
    try std.testing.expect(shaderNeedsAnimation("x = iTimeDelta;"));
    try std.testing.expect(!shaderNeedsAnimation("vec2 uv = fragCoord / iResolution.xy;"));
    try std.testing.expect(!shaderNeedsAnimation("vec4 m = iMouse;"));
    try std.testing.expect(!shaderNeedsAnimation("float myiTime = 1.0; float iTimes = 2.0;"));
}

test "a shader uses the edit inputs only when it names one as a whole word" {
    try std.testing.expect(shaderUsesEditInputs("float a = texelFetch(iCellAge, c, 0).r;"));
    try std.testing.expect(shaderUsesEditInputs("vec2 cs = iCellSize;"));
    try std.testing.expect(shaderUsesEditInputs("vec4 r = iLayers[0];"));
    try std.testing.expect(shaderUsesEditInputs("vec4 r = zonvieLayerRect(0);"));
    try std.testing.expect(shaderUsesEditInputs("float a = zonvieCellAge(fragCoord) + iTime;"));
    try std.testing.expect(!shaderUsesEditInputs("float myiCellAge = 1.0;"));
    try std.testing.expect(!shaderUsesEditInputs("fragColor = vec4(sin(iTime));"));
    try std.testing.expect(!shaderUsesEditInputs("vec4 p = texture(iPrevFrame, uv);"));
}

test "a shader uses the cell text only when it names the texture or a wrapper" {
    try std.testing.expect(shaderUsesCellText("uint c = texelFetch(iCellText, idx, 0).r;"));
    try std.testing.expect(shaderUsesCellText("if (zonvieCellText(fragCoord) == 0x5Bu) {}"));
    try std.testing.expect(shaderUsesCellText("uint c = zonvieCellTextAt(cell + ivec2(1, 0));"));
    try std.testing.expect(!shaderUsesCellText("float a = texelFetch(iCellAge, c, 0).r;"));
    try std.testing.expect(!shaderUsesCellText("uint myiCellText = 1u;"));
    try std.testing.expect(shaderUsesCellText("vec3 b = zonvieCellBg(fragCoord);"));
    try std.testing.expect(shaderUsesCellText("vec3 f = zonvieCellFgAt(c);"));
    try std.testing.expect(shaderUsesCellText("uint a = zonvieCellAttr(fragCoord);"));
    try std.testing.expect(shaderUsesCellText("bool h = zonvieCellHasGroupAt(c, 0);"));
    try std.testing.expect(shaderUsesCellText("uint g = zonvieCellGroups(fragCoord);"));
    try std.testing.expect(shaderUsesCellText("uvec4 t = zonvieCellAt4(c);"));
    // The colour uniforms need no cell text.
    try std.testing.expect(!shaderUsesCellText("vec3 c = iCursorText + iBackgroundColor;"));
    // The text is an edit input: reading it alone must switch the core on.
    try std.testing.expect(shaderUsesEditInputs("if (zonvieCellText(fragCoord) == 0x5Bu) {}"));
}

test "a shader uses iPrevFrame only when it names it" {
    try std.testing.expect(shaderUsesPrevFrame("vec4 p = texture(iPrevFrame, uv);"));
    try std.testing.expect(!shaderUsesPrevFrame("float a = texelFetch(iCellAge, c, 0).r;"));
    try std.testing.expect(!shaderUsesPrevFrame("vec4 myiPrevFrame;"));
}

test "a shader uses iBelowFloats only when it names it" {
    try std.testing.expect(shaderUsesBelowFloats("vec4 b = texture(iBelowFloats, uv);"));
    try std.testing.expect(!shaderUsesBelowFloats("vec4 iBelowFloatsX;"));
    try std.testing.expect(!shaderUsesBelowFloats("void mainImage(out vec4 c, in vec2 p) { c = texture(iChannel0, p); }"));
}

test "a shader owns the cursor only with the opt-in token" {
    try std.testing.expect(shaderOwnsCursor("// @zonvie-owns-cursor\nvoid main() {}"));
    try std.testing.expect(!shaderOwnsCursor("vec4 c = iCurrentCursor;"));
}

// ---------------------------------------------------------------------------
// Message floats

pub const Rect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
pub const Point = extern struct { x: i32, y: i32 };

/// Where msg_show or msg_history puts its top-left corner: `margin` in from
/// the target's top-right corner, and msg_show `gap` below msg_history when
/// that is up (`history_bottom`, screen coordinates, y down). The core
/// registers these grids with the "top-right" sentinel position, so x follows
/// the window's current width and never a previous position: reusing that made
/// a short message keep a long one's left edge. Margins are the caller's
/// pixels, already scaled.
pub fn msgFloatTopRight(target: Rect, window_w: i32, history_bottom: ?i32, margin: i32, gap: i32) Point {
    return .{
        .x = target.right - window_w - margin,
        .y = if (history_bottom) |bottom| bottom + gap else target.top + margin,
    };
}

test "msg_show sits in from the top-right corner, below msg_history when shown" {
    const target: Rect = .{ .left = 0, .top = 100, .right = 800, .bottom = 600 };
    try std.testing.expectEqual(Point{ .x = 800 - 200 - 15, .y = 115 }, msgFloatTopRight(target, 200, null, 15, 6));
    try std.testing.expectEqual(Point{ .x = 800 - 200 - 15, .y = 300 + 6 }, msgFloatTopRight(target, 200, 300, 15, 6));
}

const msg_test_screen: Rect = .{ .left = 0, .top = 0, .right = 1920, .bottom = 1080 };

test "a message float's right edge is invariant across every width" {
    // The regression: a resize in place (SWP_NOMOVE) kept the previous long
    // message's left edge. The right edge is the contract; the left edge must
    // move whenever the width does.
    const widths = [_]i32{ 1, 80, 400, 401, 1200, 1910 };
    var previous_x: ?i32 = null;
    for (widths) |w| {
        const p = msgFloatTopRight(msg_test_screen, w, null, 10, 4);
        try std.testing.expectEqual(msg_test_screen.right - 10, p.x + w);
        try std.testing.expectEqual(@as(i32, 10), p.y);
        if (previous_x) |prev| try std.testing.expect(p.x != prev);
        previous_x = p.x;
    }
}

test "a short message after a long one is not left where the long one was" {
    const long = msgFloatTopRight(msg_test_screen, 900, null, 10, 4);
    const short = msgFloatTopRight(msg_test_screen, 120, null, 10, 4);
    try std.testing.expect(short.x > long.x);
    try std.testing.expectEqual(long.x + 900, short.x + 120);
}

test "msg_show stacks below msg_history without changing its right edge" {
    const history = msgFloatTopRight(msg_test_screen, 600, null, 10, 4);
    const history_bottom = history.y + 300;
    const show = msgFloatTopRight(msg_test_screen, 240, history_bottom, 10, 4);
    try std.testing.expectEqual(history_bottom + 4, show.y);
    try std.testing.expectEqual(msg_test_screen.right - 10, show.x + 240);
}

test "message placement follows a target rect off the screen origin" {
    // msg_pos = window/grid hands over the cursor window's rect in screen
    // coordinates, offset on both axes.
    const windowed: Rect = .{ .left = 300, .top = 150, .right = 1400, .bottom = 900 };
    try std.testing.expectEqual(Point{ .x = 1400 - 500 - 10, .y = 160 }, msgFloatTopRight(windowed, 500, null, 10, 4));
}

test "a message float wider than the target overhangs the left, never the right" {
    const p = msgFloatTopRight(msg_test_screen, 2400, null, 10, 4);
    try std.testing.expectEqual(msg_test_screen.right - 10, p.x + 2400);
    try std.testing.expect(p.x < msg_test_screen.left);
}

// The msg_show close badge: a small disc with a cross in the window's top-left
// corner, shown while the pointer is on the window and filled in while it is
// on the badge, as a macOS notification's. Lengths are in points; a frontend
// passes its own scale (1 on macOS, the DPI factor on Windows) and gets its
// own pixels back, rounded as Windows rounds every other chrome length.

pub const msg_close_badge_size_pt: f32 = 13.0;
pub const msg_close_badge_inset_pt: f32 = 2.0;
/// Extra leading width the window reserves so the badge clears the text.
pub const msg_close_badge_reserve_pt: f32 = 10.0;
/// Where the cross's arms end, as a fraction of the badge from each edge.
pub const msg_close_badge_cross_inset: f32 = 0.32;
pub const msg_close_badge_cross_stroke_pt: f32 = 1.25;

pub const RectF = extern struct { left: f32, top: f32, right: f32, bottom: f32 };

fn scaledPt(pt: f32, scale: f32) f32 {
    return @round(pt * scale);
}

/// Leading width the msg_show window adds for the badge, in scaled pixels.
/// Pre: scale > 0.
pub fn msgCloseBadgeReservePx(scale: f32) f32 {
    std.debug.assert(scale > 0);
    return scaledPt(msg_close_badge_reserve_pt, scale);
}

/// The badge's box in a container of `container_w` x `container_h` scaled
/// pixels, top-left origin, y down. Null when the container cannot hold it.
/// Pre: scale > 0. Post: a square of the scaled badge size, `inset` in from
/// the top and leading edges, inside the container.
pub fn msgCloseBadgeRect(container_w: f32, container_h: f32, scale: f32) ?RectF {
    std.debug.assert(scale > 0);
    const size = scaledPt(msg_close_badge_size_pt, scale);
    const inset = scaledPt(msg_close_badge_inset_pt, scale);
    if (container_w < size + inset or container_h < size + inset) return null;
    return .{ .left = inset, .top = inset, .right = inset + size, .bottom = inset + size };
}

pub const MsgCloseBadgeLook = enum(u8) { hidden = 0, resting = 1, active = 2 };

/// How the badge is painted in one look, in scaled pixels.
pub const MsgCloseBadgePaint = extern struct {
    /// The disc's alpha over the tint; 0 when hidden.
    fill_alpha: f32,
    /// The cross is drawn at full tint alpha, arms `cross_inset_px` in from
    /// each edge of the badge, `cross_stroke_px` wide. Zero when hidden.
    cross_inset_px: f32,
    cross_stroke_px: f32,
};

/// Pre: scale > 0. Post: hidden paints nothing; active fills more than resting.
pub fn msgCloseBadgePaint(look: MsgCloseBadgeLook, scale: f32) MsgCloseBadgePaint {
    std.debug.assert(scale > 0);
    if (look == .hidden) return .{ .fill_alpha = 0, .cross_inset_px = 0, .cross_stroke_px = 0 };
    return .{
        .fill_alpha = if (look == .active) 0.6 else 0.2,
        .cross_inset_px = msg_close_badge_cross_inset * scaledPt(msg_close_badge_size_pt, scale),
        .cross_stroke_px = msg_close_badge_cross_stroke_pt * scale,
    };
}

/// The msg_show window's chrome state: where the pointer is, and whether the
/// user has dragged the window off its top-right slot. One per msg_show
/// window; zero it to start.
///
/// Invariant: `on_badge` implies `on_surface` -- the badge is part of the
/// window. Every transition preserves it.
pub const MsgShowChrome = extern struct {
    on_surface: bool = false,
    on_badge: bool = false,
    user_placed: bool = false,

    pub fn invariant(self: MsgShowChrome) bool {
        return !self.on_badge or self.on_surface;
    }

    /// The badge's look, from the pointer alone.
    pub fn look(self: MsgShowChrome) MsgCloseBadgeLook {
        std.debug.assert(self.invariant());
        if (self.on_badge) return .active;
        return if (self.on_surface) .resting else .hidden;
    }

    /// Whether placement may move the window back to its top-right slot.
    /// While false, every re-placement -- a resize included -- keeps the
    /// window's top-left corner where the user left it.
    pub fn followsAnchor(self: MsgShowChrome) bool {
        return !self.user_placed;
    }

    /// The pointer is now on the window (`on_surface`) and on the badge
    /// (`on_badge`). Returns whether the badge's look changed, so a caller
    /// repaints only then.
    /// Pre: on_badge implies on_surface.
    pub fn pointer(self: *MsgShowChrome, on_surface: bool, on_badge: bool) bool {
        std.debug.assert(!on_badge or on_surface);
        const before = self.look();
        self.on_surface = on_surface;
        self.on_badge = on_badge;
        std.debug.assert(self.invariant());
        return self.look() != before;
    }

    /// A press on the window ended; `moved` says whether it moved the window.
    /// Only a real move makes placement leave the window alone until it
    /// closes: a click that moved nothing must not unpin it from its anchor.
    /// A later still click does not re-anchor a moved window either.
    pub fn dragEnded(self: *MsgShowChrome, moved: bool) void {
        if (moved) self.user_placed = true;
    }

    /// The window closed. A window gone under a still pointer gets no leave
    /// event, so the pointer is forgotten too; the next show starts anchored.
    pub fn reset(self: *MsgShowChrome) void {
        self.* = .{};
    }
};

test "the close badge sits in the top-left corner at every scale" {
    for ([_]f32{ 1.0, 1.25, 1.5, 2.0 }) |scale| {
        const r = msgCloseBadgeRect(400, 40, scale).?;
        const size = @round(msg_close_badge_size_pt * scale);
        const inset = @round(msg_close_badge_inset_pt * scale);
        try std.testing.expectEqual(inset, r.left);
        try std.testing.expectEqual(inset, r.top);
        try std.testing.expectEqual(size, r.right - r.left);
        try std.testing.expectEqual(size, r.bottom - r.top);
    }
}

test "the close badge never leaves a container too small for it" {
    try std.testing.expect(msgCloseBadgeRect(14, 40, 1.0) == null);
    try std.testing.expect(msgCloseBadgeRect(400, 14, 1.0) == null);
    const fits = msgCloseBadgeRect(15, 15, 1.0).?;
    try std.testing.expect(fits.right <= 15 and fits.bottom <= 15);
}

test "the close badge cross matches the one windows/shaders/main.hlsl hardcodes" {
    // ICON_CROSS cannot read these constants: a change here must be made in
    // the shader too (arm inset 0.32, half-stroke 0.048 of the badge).
    try std.testing.expectEqual(@as(f32, 0.32), msg_close_badge_cross_inset);
    try std.testing.expectApproxEqAbs(@as(f32, 0.048), msg_close_badge_cross_stroke_pt / msg_close_badge_size_pt / 2, 0.0005);
}

test "the reserve scales with the badge" {
    try std.testing.expectEqual(@as(f32, 10), msgCloseBadgeReservePx(1.0));
    try std.testing.expectEqual(@as(f32, 15), msgCloseBadgeReservePx(1.5));
}

test "a hidden badge paints nothing and the active one fills in" {
    const hidden = msgCloseBadgePaint(.hidden, 1.0);
    try std.testing.expectEqual(@as(f32, 0), hidden.fill_alpha);
    try std.testing.expectEqual(@as(f32, 0), hidden.cross_stroke_px);
    const resting = msgCloseBadgePaint(.resting, 1.0);
    const active = msgCloseBadgePaint(.active, 1.0);
    try std.testing.expect(resting.fill_alpha > 0);
    try std.testing.expect(active.fill_alpha > resting.fill_alpha);
    try std.testing.expectEqual(resting.cross_stroke_px, active.cross_stroke_px);
    try std.testing.expect(resting.cross_inset_px * 2 < @round(msg_close_badge_size_pt));
}

test "the badge shows with the pointer on the window and fills in on the badge" {
    var c = MsgShowChrome{};
    try std.testing.expectEqual(MsgCloseBadgeLook.hidden, c.look());
    try std.testing.expect(c.pointer(true, false));
    try std.testing.expectEqual(MsgCloseBadgeLook.resting, c.look());
    try std.testing.expect(!c.pointer(true, false)); // no change, no repaint
    try std.testing.expect(c.pointer(true, true));
    try std.testing.expectEqual(MsgCloseBadgeLook.active, c.look());
    try std.testing.expect(c.pointer(false, false));
    try std.testing.expectEqual(MsgCloseBadgeLook.hidden, c.look());
}

test "a click that moves nothing leaves msg_show anchored" {
    var c = MsgShowChrome{};
    _ = c.pointer(true, false);
    c.dragEnded(false);
    try std.testing.expect(c.followsAnchor());
}

test "a dragged msg_show stays put until it closes" {
    var c = MsgShowChrome{};
    try std.testing.expect(c.followsAnchor());
    _ = c.pointer(true, false);
    c.dragEnded(true);
    try std.testing.expect(!c.followsAnchor());
    // A later click that moves nothing does not re-anchor it.
    c.dragEnded(false);
    try std.testing.expect(!c.followsAnchor());
    // Pointer moves do not release the placement.
    _ = c.pointer(false, false);
    try std.testing.expect(!c.followsAnchor());
    c.reset();
    try std.testing.expect(c.followsAnchor());
    try std.testing.expectEqual(MsgCloseBadgeLook.hidden, c.look());
}

// ---------------------------------------------------------------------------
// Cmdline

/// Where an open cmdline window goes when its size changes, screen
/// coordinates with y down: it keeps its centre, so a cmdline growing as you
/// type widens both ways, and once it takes 90% of the area's width it is
/// centred. Always kept inside `area`. Windows grew it rightward from its
/// top-left, past the monitor edge.
pub fn cmdlineOrigin(old: Rect, new_w: i32, new_h: i32, area: Rect) Point {
    const area_w = area.right - area.left;
    var x = old.left + @divTrunc(old.right - old.left, 2) - @divTrunc(new_w, 2);
    var y = old.top + @divTrunc(old.bottom - old.top, 2) - @divTrunc(new_h, 2);
    if (@as(i64, new_w) * 10 >= @as(i64, area_w) * 9) x = area.left + @divTrunc(area_w - new_w, 2);
    x = @max(area.left, @min(x, area.right - new_w));
    y = @max(area.top, @min(y, area.bottom - new_h));
    return .{ .x = x, .y = y };
}

test "a growing cmdline keeps its centre, and stays on the area" {
    const area: Rect = .{ .left = 0, .top = 0, .right = 1000, .bottom = 900 };
    const old: Rect = .{ .left = 300, .top = 280, .right = 700, .bottom = 320 };
    try std.testing.expectEqual(Point{ .x = 250, .y = 280 }, cmdlineOrigin(old, 500, 40, area));
    // Near the right edge: clamped instead of running off it.
    const right: Rect = .{ .left = 800, .top = 280, .right = 1000, .bottom = 320 };
    try std.testing.expectEqual(Point{ .x = 600, .y = 280 }, cmdlineOrigin(right, 400, 40, area));
}

test "a cmdline taking 90% of the width is centred" {
    const area: Rect = .{ .left = 100, .top = 0, .right = 1100, .bottom = 900 };
    const old: Rect = .{ .left = 150, .top = 280, .right = 550, .bottom = 320 };
    try std.testing.expectEqual(Point{ .x = 150, .y = 280 }, cmdlineOrigin(old, 900, 40, area));
}

pub const CmdlineCols = extern struct { screen_cols: u32, default_cols: u32 };

/// The cmdline's width budget in cells, from widths in the frontend's pixels.
/// `screen_cols` caps its growth: the work area less the chrome beside the
/// grid and `margin_px`, at least 40. `default_cols` is its width before the
/// content needs more: the cmdline window spans 95% of the main window, chrome
/// included, at least 20. A zero width gives 0, "not supplied" to the core.
pub fn cmdlineCols(work_w_px: u32, main_w_px: u32, chrome_px: u32, margin_px: u32, cell_w_px: u32) CmdlineCols {
    const cw = @max(1, cell_w_px);
    const target_w_px: u32 = @intCast(@as(u64, main_w_px) * 95 / 100);
    return .{
        .screen_cols = if (work_w_px == 0) 0 else @max(40, (work_w_px -| (chrome_px +| margin_px)) / cw),
        .default_cols = if (main_w_px == 0) 0 else @max(20, (target_w_px -| chrome_px) / cw),
    };
}

test "the cmdline grows to the work area less chrome and margin, from 95% of the main window" {
    // 2000 - 64 - 40 = 1896 / 8 = 237; 1000 * 95% = 950 - 64 = 886 / 8 = 110.
    try std.testing.expectEqual(CmdlineCols{ .screen_cols = 237, .default_cols = 110 }, cmdlineCols(2000, 1000, 64, 40, 8));
}

test "a narrow screen or window still gives the cmdline 40 and 20 cells" {
    try std.testing.expectEqual(CmdlineCols{ .screen_cols = 40, .default_cols = 20 }, cmdlineCols(50, 50, 64, 40, 8));
    try std.testing.expectEqual(CmdlineCols{ .screen_cols = 0, .default_cols = 0 }, cmdlineCols(0, 0, 64, 40, 8));
}

// ---------------------------------------------------------------------------
// External window placement memory

pub const SavedOrigin = extern struct { grid_id: i64, x: f64, y: f64, generation: u64 };

pub const Placement = struct {
    kind: enum(u8) { pending, saved },
    x: f64,
    y: f64,
};

/// Where the next external window goes, in the caller's screen units: the
/// drop point of a tab drag (`pending`, good for 500 ms) beats the origin the
/// grid's window had when it closed (`saved`), which is kept only for the
/// session that created it: grid ids restart per server. Holds 100 saved
/// origins; a new one past that evicts the smallest grid id.
pub const PlacementMemory = extern struct {
    pub const cap = 100;
    pub const pending_timeout_ms: i64 = 500;

    saved: [cap + 1]SavedOrigin = undefined,
    saved_len: usize = 0,
    pending_x: f64 = 0,
    pending_y: f64 = 0,
    pending_set_ms: i64 = 0,
    has_pending: bool = false,

    pub fn setPending(self: *PlacementMemory, x: f64, y: f64, now_ms: i64) void {
        self.pending_x = x;
        self.pending_y = y;
        self.pending_set_ms = now_ms;
        self.has_pending = true;
    }

    /// The window of `grid_id`, created under `generation`, closed at (x, y).
    pub fn save(self: *PlacementMemory, grid_id: i64, x: f64, y: f64, generation: u64, current_generation: u64) void {
        if (generation != current_generation) {
            self.forget(grid_id);
            return;
        }
        if (self.find(grid_id)) |i| {
            self.saved[i] = .{ .grid_id = grid_id, .x = x, .y = y, .generation = generation };
            return;
        }
        if (self.saved_len > cap) {
            var min_i: usize = 0;
            for (self.saved[0..self.saved_len], 0..) |e, i| {
                if (e.grid_id < self.saved[min_i].grid_id) min_i = i;
            }
            self.removeAt(min_i);
        }
        self.saved[self.saved_len] = .{ .grid_id = grid_id, .x = x, .y = y, .generation = generation };
        self.saved_len += 1;
    }

    /// The placement for a window of `grid_id` opening under `generation`, or
    /// null for none. A pending drop point is consumed; a saved origin stays
    /// for the next reopen; one from another session is dropped.
    pub fn take(self: *PlacementMemory, grid_id: i64, generation: u64, now_ms: i64) ?Placement {
        if (self.has_pending) {
            self.has_pending = false;
            if (now_ms - self.pending_set_ms < pending_timeout_ms) {
                return .{ .kind = .pending, .x = self.pending_x, .y = self.pending_y };
            }
        }
        const i = self.find(grid_id) orelse return null;
        const e = self.saved[i];
        if (e.generation != generation) {
            self.removeAt(i);
            return null;
        }
        return .{ .kind = .saved, .x = e.x, .y = e.y };
    }

    fn forget(self: *PlacementMemory, grid_id: i64) void {
        if (self.find(grid_id)) |i| self.removeAt(i);
    }

    fn find(self: *const PlacementMemory, grid_id: i64) ?usize {
        for (self.saved[0..self.saved_len], 0..) |e, i| {
            if (e.grid_id == grid_id) return i;
        }
        return null;
    }

    fn removeAt(self: *PlacementMemory, i: usize) void {
        self.saved_len -= 1;
        self.saved[i] = self.saved[self.saved_len];
    }
};

test "a drop point beats a saved origin and is used once, within 500 ms" {
    var m: PlacementMemory = .{};
    m.save(5, 10, 20, 1, 1);
    m.setPending(300, 400, 1000);
    const p = m.take(5, 1, 1400).?;
    try std.testing.expectEqual(@as(f64, 300), p.x);
    try std.testing.expect(p.kind == .pending);
    // Consumed: the saved origin is what remains.
    const s = m.take(5, 1, 1401).?;
    try std.testing.expect(s.kind == .saved);
    try std.testing.expectEqual(@as(f64, 10), s.x);
    try std.testing.expectEqual(@as(f64, 20), s.y);
    // A stale drop point is dropped, not used.
    m.setPending(1, 2, 2000);
    try std.testing.expect(m.take(7, 1, 2500) == null);
    try std.testing.expect(!m.has_pending);
}

test "a saved origin belongs to the session that created it" {
    var m: PlacementMemory = .{};
    // Closed after a restart: nothing kept.
    m.save(3, 1, 1, 1, 2);
    try std.testing.expect(m.take(3, 2, 0) == null);
    // Kept, then asked for under a later generation: dropped.
    m.save(3, 1, 1, 2, 2);
    try std.testing.expect(m.take(3, 2, 0) != null);
    try std.testing.expect(m.take(3, 3, 0) == null);
    try std.testing.expectEqual(@as(usize, 0), m.saved_len);
}

test "the 101st new grid evicts the smallest grid id; a re-save evicts nothing" {
    var m: PlacementMemory = .{};
    var g: i64 = 1;
    while (g <= 101) : (g += 1) m.save(g, @floatFromInt(g), 0, 1, 1);
    try std.testing.expectEqual(@as(usize, 101), m.saved_len);
    m.save(50, 0, 0, 1, 1);
    try std.testing.expectEqual(@as(usize, 101), m.saved_len);
    m.save(102, 0, 0, 1, 1);
    try std.testing.expectEqual(@as(usize, 101), m.saved_len);
    try std.testing.expect(m.take(1, 1, 0) == null);
    try std.testing.expectEqual(@as(f64, 2), m.take(2, 1, 0).?.x);
}

// ---------------------------------------------------------------------------
// Cursor blink

/// A surface's cursor blink cadence, as the frontends' timers drive it.
/// `blinkwait`/`blinkon`/`blinkoff` come from guicursor via mode_info_set.
/// Neovim sends 0 for any entry guicursor leaves out (cursor_shape.c clears
/// the table), and its default gives terminal mode blinkon/blinkoff with no
/// blinkwait, so a zero wait means "start blinking at once", not "never".
pub const Blink = extern struct {
    wait_ms: u32 = 0,
    on_ms: u32 = 0,
    off_ms: u32 = 0,
    /// 0 = not blinking, 1 = waiting out blinkwait, 2 = cycling.
    phase: u8 = 0,
    visible: bool = true,

    /// Whether these settings blink at all.
    pub fn blinks(on_ms: u32, off_ms: u32) bool {
        return on_ms > 0 and off_ms > 0;
    }

    /// (Re)start with these settings, the cursor shown. Returns the delay to
    /// the first tick, or 0 for no timer (the cursor stays shown).
    pub fn start(self: *Blink, wait_ms: u32, on_ms: u32, off_ms: u32) u32 {
        self.wait_ms = wait_ms;
        self.on_ms = on_ms;
        self.off_ms = off_ms;
        self.visible = true;
        if (!blinks(on_ms, off_ms)) {
            self.phase = 0;
            return 0;
        }
        if (wait_ms > 0) {
            self.phase = 1;
            return wait_ms;
        }
        self.phase = 2;
        return on_ms;
    }

    /// The timer fired. Returns the delay to the next tick, or 0 for none.
    pub fn tick(self: *Blink) u32 {
        switch (self.phase) {
            1 => {
                self.phase = 2;
                self.visible = true;
                return self.on_ms;
            },
            2 => {
                self.visible = !self.visible;
                return if (self.visible) self.on_ms else self.off_ms;
            },
            else => return 0,
        }
    }

    /// Stop with the cursor shown, keeping the settings.
    pub fn stop(self: *Blink) void {
        self.phase = 0;
        self.visible = true;
    }

    pub fn sameSettings(self: *const Blink, wait_ms: u32, on_ms: u32, off_ms: u32) bool {
        return self.wait_ms == wait_ms and self.on_ms == on_ms and self.off_ms == off_ms;
    }
};

test "blinkwait, then on and off in turn" {
    var b: Blink = .{};
    try std.testing.expectEqual(@as(u32, 700), b.start(700, 400, 250));
    try std.testing.expect(b.visible);
    try std.testing.expectEqual(@as(u32, 400), b.tick());
    try std.testing.expect(b.visible);
    try std.testing.expectEqual(@as(u32, 250), b.tick());
    try std.testing.expect(!b.visible);
    try std.testing.expectEqual(@as(u32, 400), b.tick());
    try std.testing.expect(b.visible);
}

test "a zero blinkwait cycles at once; a zero on or off never blinks" {
    var b: Blink = .{};
    try std.testing.expectEqual(@as(u32, 500), b.start(0, 500, 500));
    try std.testing.expectEqual(@as(u32, 500), b.tick());
    try std.testing.expect(!b.visible);
    try std.testing.expectEqual(@as(u32, 0), b.start(700, 0, 250));
    try std.testing.expectEqual(@as(u32, 0), b.tick());
    try std.testing.expect(b.visible);
}

test "stopping leaves the cursor shown" {
    var b: Blink = .{};
    _ = b.start(0, 400, 250);
    _ = b.tick();
    try std.testing.expect(!b.visible);
    b.stop();
    try std.testing.expect(b.visible);
    try std.testing.expectEqual(@as(u32, 0), b.tick());
}

// ---------------------------------------------------------------------------
// Window snap

/// The window's terminal-area pixel size shrunk to a multiple of the cell
/// size, so no `size % cell` remainder strip is left uncleared past the
/// cell-aligned viewport. Applied to a stable *desired* size, not the live
/// window: snapping a snap's own result loses a strip on every reapply
/// (snap(snap(x,c1),c2) <= snap(x,c2)), so both frontends snap a value that
/// is updated only by a user or system resize, never by the snap's own
/// setFrame/SetWindowPos echo. At least one cell when desired_px > 0; 0 (no
/// window yet, e.g. before the terminal view's first layout pass) stays 0
/// rather than being floored up to one cell.
pub fn snapTerminalPx(desired_px: u32, cell_px: u32) u32 {
    if (desired_px == 0 or cell_px == 0) return desired_px;
    const cells = desired_px / cell_px;
    return @max(cell_px, cells * cell_px);
}

test "snapping keeps the largest whole-cell size, at least one cell above zero" {
    try std.testing.expectEqual(@as(u32, 990), snapTerminalPx(999, 11));
    try std.testing.expectEqual(@as(u32, 990), snapTerminalPx(990, 11));
    try std.testing.expectEqual(@as(u32, 11), snapTerminalPx(5, 11));
    // A desired size of 0 (no window yet) is not forced up to one cell: the
    // review found this defeated the caller's own `<= 0` skip-and-retry
    // guard, resizing a not-yet-laid-out window down to a single cell.
    try std.testing.expectEqual(@as(u32, 0), snapTerminalPx(0, 11));
}

test "snapping a stable desired size is idempotent across an intermediate cell change" {
    // The bug the desired-size rule fixes: chaining a snap onto its own
    // result loses a strip. Snapping the same desired size at both cells
    // must give the same final size no matter what ran in between.
    const desired: u32 = 999;
    const direct = snapTerminalPx(desired, 9);
    const via_other_cell = snapTerminalPx(snapTerminalPx(desired, 11), 9);
    try std.testing.expect(via_other_cell <= direct);
}

/// `[log] perf_only` / `scroll_only` for one frontend line, by its leading
/// tag: the tiers src/core/log.zig applies to the core's own lines.
/// `scroll_only` passes [perf] and [scroll_debug]; `perf_only` only [perf].
pub fn logLineEmitted(line: []const u8, perf_only: bool, scroll_only: bool) bool {
    const is_perf = std.mem.startsWith(u8, line, "[perf]") or std.mem.startsWith(u8, line, "[perf_");
    const is_scroll = std.mem.startsWith(u8, line, "[scroll_debug]");
    if (scroll_only) return is_perf or is_scroll;
    if (perf_only) return is_perf;
    return true;
}

test "log tiers pass only their tags" {
    try std.testing.expect(logLineEmitted("[perf] flush", true, false));
    try std.testing.expect(logLineEmitted("[perf_input] seq=1", true, false));
    try std.testing.expect(!logLineEmitted("[performance] x", true, false));
    try std.testing.expect(!logLineEmitted("[scroll_debug] r", true, false));
    try std.testing.expect(logLineEmitted("[scroll_debug] r", false, true));
    try std.testing.expect(logLineEmitted("[perf] flush", true, true));
    try std.testing.expect(!logLineEmitted("[linux] x", false, true));
    try std.testing.expect(logLineEmitted("[linux] x", false, false));
}

/// Whether the window buttons are drawn: always without hover reveal; with
/// it while revealed, or while one is held pressed so its release lands on
/// what the user sees.
pub fn captionButtonsShown(reveal_on: bool, revealed: bool, pressed: bool) bool {
    return !reveal_on or revealed or pressed;
}

/// Client point (x, y) in the top `band_px` of a `client_w` wide client.
pub fn inCaptionBand(band_px: c_int, client_w: c_int, x: c_int, y: c_int) bool {
    return x >= 0 and x < client_w and y >= 0 and y < band_px;
}

/// The bar that drags a captionless window (`titlebar_style = "hidden"`),
/// revealed after the pointer rests in the band off the buttons. One state
/// machine for every window of every frontend; the transitions are pure and
/// the caller runs the timer.
pub const DragBar = struct {
    revealed: bool = false,
    timer_armed: bool = false,
    /// When the pending rest began; meaningful only while `timer_armed`.
    armed_at_ms: u64 = 0,

    /// How long the pointer rests in the band before the bar shows.
    pub const reveal_ms: u32 = 2000;

    pub const Timer = enum { keep, set, kill };
    pub const Step = struct { next: DragBar, timer: Timer = .keep };

    /// The pointer moved or left at `now_ms`. `in_band`: it is inside the
    /// window and in the top band; `on_button`: over a caption button;
    /// `allowed`: the window may show the bar now.
    pub fn onPointer(self: DragBar, in_band: bool, on_button: bool, allowed: bool, now_ms: u64) Step {
        if (on_button) return .{ .next = self };
        if (in_band and allowed) {
            if (self.revealed or self.timer_armed) return .{ .next = self };
            return .{ .next = .{ .timer_armed = true, .armed_at_ms = now_ms }, .timer = .set };
        }
        return .{ .next = .{}, .timer = if (self.timer_armed) .kill else .keep };
    }

    /// The reveal timer fired at `now_ms`. A timer API may deliver a fire
    /// already queued when it was killed or re-armed (Win32's WM_TIMER), so a fire is
    /// stale unless armed and a rest has nearly elapsed: a stale fire keeps
    /// the live timer. Half the delay separates the two, since a stale fire
    /// lands right after a re-arm while timer and tick resolution jitter by
    /// one clock tick.
    pub fn onTimer(self: DragBar, in_band: bool, allowed: bool, now_ms: u64) Step {
        if (!self.timer_armed) return .{ .next = self };
        if (now_ms -| self.armed_at_ms < reveal_ms / 2) return .{ .next = self };
        return .{ .next = .{ .revealed = in_band and allowed }, .timer = .kill };
    }
};

test "buttonsShown: hidden only with reveal on, not revealed and nothing pressed" {
    try std.testing.expect(captionButtonsShown(false, false, false));
    try std.testing.expect(!captionButtonsShown(true, false, false));
    try std.testing.expect(captionButtonsShown(true, true, false));
    try std.testing.expect(captionButtonsShown(true, false, true));
}

test "DragBar: arms in the band, reveals after a full rest, conceals outside" {
    const t0: u64 = 10_000;
    const due = t0 + DragBar.reveal_ms;
    const idle: DragBar = .{};
    // Off the band or not allowed: nothing to arm.
    try std.testing.expectEqual(DragBar.Step{ .next = idle }, idle.onPointer(false, false, true, t0));
    try std.testing.expectEqual(DragBar.Step{ .next = idle }, idle.onPointer(true, false, false, t0));
    // Over a button: the bar keeps whatever it had.
    try std.testing.expectEqual(DragBar.Step{ .next = idle }, idle.onPointer(true, true, true, t0));
    // In the band: arm once, stamped with the rest's start.
    const armed = idle.onPointer(true, false, true, t0);
    try std.testing.expectEqual(DragBar.Step{ .next = .{ .timer_armed = true, .armed_at_ms = t0 }, .timer = .set }, armed);
    try std.testing.expectEqual(DragBar.Step{ .next = armed.next }, armed.next.onPointer(true, false, true, t0 + 500));
    // Resting on a button edge keeps the timer running.
    try std.testing.expectEqual(DragBar.Step{ .next = armed.next }, armed.next.onPointer(true, true, true, t0 + 500));
    // Leaving while armed kills the timer.
    try std.testing.expectEqual(DragBar.Step{ .next = idle, .timer = .kill }, armed.next.onPointer(false, false, true, t0 + 500));
    // An editor drag starting while armed kills the pending reveal.
    try std.testing.expectEqual(DragBar.Step{ .next = idle, .timer = .kill }, armed.next.onPointer(true, false, false, t0 + 500));
    // A full rest reveals only while the pointer is still in the band and
    // allowed; every due fire kills the timer.
    try std.testing.expectEqual(DragBar.Step{ .next = .{ .revealed = true }, .timer = .kill }, armed.next.onTimer(true, true, due));
    try std.testing.expectEqual(DragBar.Step{ .next = idle, .timer = .kill }, armed.next.onTimer(false, true, due));
    try std.testing.expectEqual(DragBar.Step{ .next = idle, .timer = .kill }, armed.next.onTimer(true, false, due));
    // Tick jitter: a fire one clock tick early still counts.
    try std.testing.expectEqual(DragBar.Step{ .next = .{ .revealed = true }, .timer = .kill }, armed.next.onTimer(true, true, due - 16));
    // Stale fires: none armed, or queued before a re-arm, keep the live timer.
    try std.testing.expectEqual(DragBar.Step{ .next = idle }, idle.onTimer(true, true, due));
    const rearmed = idle.onPointer(true, false, true, due).next;
    try std.testing.expectEqual(DragBar.Step{ .next = rearmed }, rearmed.onTimer(true, true, due + 1));
    // A stale fire keeps the timer even out of the band: concealing is the
    // pointer's job, not a stale message's.
    try std.testing.expectEqual(DragBar.Step{ .next = rearmed }, rearmed.onTimer(false, true, due + 1));
    try std.testing.expectEqual(DragBar.Step{ .next = rearmed }, rearmed.onTimer(true, false, due + 1));
    // The rest threshold is half the delay: one ms short is stale, at it is due.
    const half = DragBar.reveal_ms / 2;
    try std.testing.expectEqual(DragBar.Step{ .next = rearmed }, rearmed.onTimer(true, true, due + half - 1));
    try std.testing.expectEqual(DragBar.Step{ .next = .{ .revealed = true }, .timer = .kill }, rearmed.onTimer(true, true, due + half));
    // Revealed: stays in the band and over buttons, conceals outside or on a drag.
    const shown: DragBar = .{ .revealed = true };
    try std.testing.expectEqual(DragBar.Step{ .next = shown }, shown.onPointer(true, false, true, due));
    try std.testing.expectEqual(DragBar.Step{ .next = shown }, shown.onPointer(true, true, true, due));
    try std.testing.expectEqual(DragBar.Step{ .next = idle }, shown.onPointer(false, false, true, due));
    try std.testing.expectEqual(DragBar.Step{ .next = idle }, shown.onPointer(true, false, false, due));
    try std.testing.expectEqual(DragBar.Step{ .next = shown }, shown.onTimer(true, true, due));
    try std.testing.expectEqual(DragBar.Step{ .next = shown }, shown.onTimer(false, true, due));
    try std.testing.expectEqual(DragBar.Step{ .next = shown }, shown.onTimer(true, false, due));
}

test "inBand: the top band_px rows across the client width" {
    try std.testing.expect(inCaptionBand(32, 400, 0, 0));
    try std.testing.expect(inCaptionBand(32, 400, 399, 31));
    try std.testing.expect(!inCaptionBand(32, 400, 399, 32));
    try std.testing.expect(!inCaptionBand(32, 400, 400, 0));
    try std.testing.expect(!inCaptionBand(32, 400, -1, 0));
    try std.testing.expect(!inCaptionBand(32, 400, 0, -1));
}

/// Narrowest a sidebar width drag goes, logical px.
pub const sidebar_min_width_pt: c_int = 120;

/// The sidebar width a width drag asks for, both in logical px: at most half
/// the client, but never below sidebar_min_width_pt even in a narrow client.
pub fn clampSidebarWidth(want_px: c_int, client_w_px: c_int) u32 {
    const max_px = @max(sidebar_min_width_pt, @divTrunc(client_w_px, 2));
    return @intCast(std.math.clamp(want_px, sidebar_min_width_pt, max_px));
}

test "clampSidebarWidth: min 120, max half the client, min wins in a narrow client" {
    try std.testing.expectEqual(@as(u32, 200), clampSidebarWidth(200, 1000));
    try std.testing.expectEqual(@as(u32, 120), clampSidebarWidth(50, 1000));
    try std.testing.expectEqual(@as(u32, 120), clampSidebarWidth(-30, 1000));
    try std.testing.expectEqual(@as(u32, 500), clampSidebarWidth(900, 1000));
    try std.testing.expectEqual(@as(u32, 500), clampSidebarWidth(500, 1000));
    try std.testing.expectEqual(@as(u32, 120), clampSidebarWidth(300, 200));
    try std.testing.expectEqual(@as(u32, 120), clampSidebarWidth(10, 200));
}

pub const MainWindowSnap = struct {
    outer_w: i32,
    outer_h: i32,
    snapped_content_w: u32,
    snapped_content_h: u32,
};

/// The main window's new outer size for WM_APP_SNAP_MAIN_WINDOW: snap the
/// *desired* content size (0 falls back to the live `content_w`/`content_h`,
/// i.e. before the first WM_SIZE) to a cell multiple, then apply the chrome
/// delta already present between `outer_w`/`outer_h` and the live content.
/// Snapping the desired size rather than the live content is what lets the
/// window grow back after it shrank on a font-size change (windows/window.zig,
/// linux/main.zig onSnap). Returns null when there is nothing to do: a
/// degenerate cell size, a content area smaller than one cell, or the window
/// already holding the snapped size.
pub fn snapMainWindowOuterSize(
    outer_w: i32,
    outer_h: i32,
    content_w: u32,
    content_h: u32,
    desired_content_w: u32,
    desired_content_h: u32,
    cell_w: u32,
    cell_h: u32,
) ?MainWindowSnap {
    if (cell_w == 0 or cell_h == 0) return null;
    if (content_w < cell_w or content_h < cell_h) return null;

    const base_w: u32 = if (desired_content_w != 0) desired_content_w else content_w;
    const base_h: u32 = if (desired_content_h != 0) desired_content_h else content_h;

    const snapped_w = snapTerminalPx(base_w, cell_w);
    const snapped_h = snapTerminalPx(base_h, cell_h);
    if (snapped_w == 0 or snapped_h == 0) return null;
    if (snapped_w == content_w and snapped_h == content_h) return null;

    const delta_w: i32 = @as(i32, @intCast(content_w)) - @as(i32, @intCast(snapped_w));
    const delta_h: i32 = @as(i32, @intCast(content_h)) - @as(i32, @intCast(snapped_h));
    return .{
        .outer_w = outer_w - delta_w,
        .outer_h = outer_h - delta_h,
        .snapped_content_w = snapped_w,
        .snapped_content_h = snapped_h,
    };
}

test "the window snaps its desired content, and holds still once snapped" {
    // 1000 desired, 11 px cells: 990, so the outer shrinks by 10.
    const s = snapMainWindowOuterSize(1020, 1040, 1000, 1000, 0, 0, 11, 11).?;
    try std.testing.expectEqual(@as(i32, 1010), s.outer_w);
    try std.testing.expectEqual(@as(u32, 990), s.snapped_content_h);
    // Back to 9 px cells: the desired 1000 regrows to 999.
    const g = snapMainWindowOuterSize(1010, 1030, 990, 990, 1000, 1000, 9, 9).?;
    try std.testing.expectEqual(@as(u32, 999), g.snapped_content_w);
    try std.testing.expect(snapMainWindowOuterSize(1000, 1000, 990, 990, 990, 990, 11, 11) == null);
}
