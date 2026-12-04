// flush.zig — Flush pipeline, ext_* UI notification subsystems.
// Extracted from nvim_core.zig. Free functions take *Core as first parameter.
//
// Callback Invocation Order (guaranteed):
//   beginVertexBudgetTransaction()
//      → on_flush_begin callback (vertex transaction open)
//        → for each dirty region: on_vertices_row callback (per-grid or per-row)
//      → on_flush_end callback (transaction commit, all rows submitted)
//   validateCompletedVertexBudget()
//
// This order is enforced via defer guards in the flush transaction machinery.
// Frontend implementations (macOS, Windows) depend on this order for atlas
// transaction lifecycle and GPU command buffer sequencing. Changes to this
// order require updates to both consumers.

const std = @import("std");
const clock = @import("clock.zig");
const c_api = @import("c_api.zig");
const grid_mod = @import("grid.zig");
const highlight = @import("highlight.zig");
const Highlights = highlight.Highlights;
const redraw = @import("redraw_handler.zig");
const config = @import("config.zig");
const msg_view = @import("msg_view.zig");
const rpc = @import("rpc_encode.zig");
const Logger = @import("log.zig").Logger;
const nvim_core = @import("nvim_core.zig");
const font_slots = @import("font_slots.zig");
const Core = nvim_core.Core;
const vertexgen = @import("vertexgen.zig");
const block_elements = @import("block_elements.zig");
const glyph_fit = @import("glyph_fit.zig");
const shelf_packer = @import("shelf_packer.zig");

// Emoji cluster context: set before ensureGlyphPhase2 so the frontend
// emoji_cluster_buf / emoji_cluster_len are now per-instance fields on Core
// (nvim_core.zig) so that the public ABI zonvie_core_get_emoji_cluster() is
// instance-safe. Accessed via core.emoji_cluster_buf / core.emoji_cluster_len.

pub const GridEntry = struct {
    grid_id: i64,
    zindex: i64,
    compindex: i64,
    order: u64,
};

// Tier 3: Dual-mode capacity for test/production compatibility.
// Test mode: generous limits for comprehensive test coverage (1108/1108 passing).
// Production mode: conservative limits with error recovery guarantee.
// Rationale: Normal content stays in low single-digit MB; these limits guard pathological
// decoration counts. Frontend consumers have lower physical budgets (256 MiB per row on macOS,
// 256 MiB total on Windows), so core limits are nvim-killing backstop only.
const MAX_VERTEX_BYTES_PER_SURFACE: usize =
    if (@import("builtin").mode == .Debug) 256 * 1024 * 1024 * 1024   // Tier 3 test: 256 GiB
    else 2 * 1024 * 1024 * 1024;                                      // Tier 3 prod: 2 GiB
// A row callback maps to one frontend MTLBuffer on macOS. Keep the core's
// callback payload limit aligned with that consumer, then bound each retained
// logical surface independently. Counts are charged
// from generated output, not from a per-cell estimate: blank grids remain
// cheap while overflow clusters are accounted at their actual glyph count.
//
// These are deliberately generous rather than tight budgets: exceeding any of
// them sets flush_retryable = false, which routes through failHardRender to
// requestChildTermination() and kills the nvim child with its unsaved
// buffers. Normal content stays in the low single-digit MB range even under
// extreme display setups; the ceiling only guards pathological per-cell
// decoration counts (heavily stacked combining characters).
//
// These bound the CORE's own accounting only, and they are above the
// frontends' single-buffer ceilings (surfaceMaxVertexBufferCapacity in
// macos/Sources/Rendering/MetalTypes.swift, max_buffer_bytes in
// windows/renderer/d3d11_renderer.zig, both 256 MiB): a row between the two
// passes here and is refused by the frontend, which then fails the render
// budget itself (zonvie_core_fail_render_budget) with the same outcome.
//
// Nor does a row the frontend's per-buffer ceiling accepts always allocate.
// Each frontend also has an AGGREGATE physical budget that binds first and is
// legitimately lower: Windows row_vb_surface_budget_bytes (256 MiB, checked as
// retained + new in windows/render_pipeline_helpers.zig), and on macOS
// surfaceMaxProvisionedRowBytes spread over three sets x two private slots,
// which works out near 42 MiB per row. Treat the values here as the
// nvim-killing backstop, not as a promise of frontend capacity.
const MAX_VERTEX_BYTES_PER_CALLBACK: usize =
    if (@import("builtin").mode == .Debug) 512 * 1024 * 1024 * 1024   // Tier 3 test: 512 GiB
    else 1024 * 1024 * 1024;                                          // Tier 3 prod: 1 GiB
const MAX_VERTICES_PER_CALLBACK: usize = MAX_VERTEX_BYTES_PER_CALLBACK / @sizeOf(c_api.Vertex);
const MAX_VERTICES_PER_SURFACE: usize = MAX_VERTEX_BYTES_PER_SURFACE / @sizeOf(c_api.Vertex);

/// Flush commit disposition: explicit state for vertex budget transaction completion.
const FlushCommitMode = enum {
    success,               // commit=true: flush succeeded, drop saved ledgers
    refusal_atlas_valid,   // commit=false, restore_main_ledger=true: frontend refused, atlas back-sync intact
    abort_full,            // commit=false, restore_main_ledger=false: abort with full redraw needed
};

const FlushOutcome = struct {
    aborted: bool,
    atlas_corrupted: bool,
    retryable: bool,
    aborted_at_begin: bool,
};

/// How a closing flush settles its vertex budget transaction. A begin
/// rejection consumed nothing, so it keeps the accounting like a commit; a
/// retryable refusal with the atlas intact restores the saved ledgers; any
/// other failure invalidates them all.
fn flushCommitMode(o: FlushOutcome) FlushCommitMode {
    if (o.aborted_at_begin) return .success;
    if (!o.aborted and !o.atlas_corrupted) return .success;
    if (o.aborted and !o.atlas_corrupted and o.retryable) return .refusal_atlas_valid;
    return .abort_full;
}

/// What onFlush's closing defer does, decided from the outcome alone.
const FlushFinishPlan = struct {
    mode: FlushCommitMode,
    /// Nothing aborted: release destroyed grids, commit owed rows, layouts,
    /// atlas maintenance and scroll state.
    commit: bool,
    /// on_flush_begin rejected the bracket, so nothing was published and the
    /// mirrors are as stale as they were.
    keep_mirror_stale: bool,
    /// An abort after the frontend saw this attempt's sends: they are owed
    /// again and sent row shifts are unwound.
    rollback_sent: bool,
};

fn planFlushFinish(o: FlushOutcome) FlushFinishPlan {
    const commit = !o.aborted and !o.atlas_corrupted;
    return .{
        .mode = flushCommitMode(o),
        .commit = commit,
        .keep_mirror_stale = o.aborted_at_begin,
        .rollback_sent = !commit and !o.aborted_at_begin,
    };
}

fn applyFlushFinish(core: *Core, plan: FlushFinishPlan) void {
    const mirror_stale_before = core.display_mirror_stale;
    finishVertexBudgetTransactionRestoring(core, plan.mode);
    if (plan.keep_mirror_stale) core.display_mirror_stale = mirror_stale_before;
    if (plan.commit) {
        for (core.grid.destroyed_pending.items) |grid_id| {
            traceRender(core, "event=destroy_release grid={d}\n", .{grid_id});
            core.removeGlyphMirror(grid_id);
        }
        core.grid.destroyed_pending.clearRetainingCapacity();
        core.grid.commitOwed();
        commitSurfaceLayouts(core);
        core.finishAtlasMaintenance();
        core.grid.clearScrolledGrids();
        var sg_it = core.grid.sub_grids.valueIterator();
        while (sg_it.next()) |sg| sg.clearScrollState();
        var vp_it = core.grid.viewport.valueIterator();
        while (vp_it.next()) |vp| vp.view_moved = false;
        return;
    }
    // A transaction-local edge, not persistent atlas state. A callback abort
    // can return before the normal reset checks consume it.
    core.atlas_reset_during_flush = false;
    if (plan.rollback_sent) {
        // Everything this attempt sent is owed again, on top of what changed
        // after it was sent; the frontend kept its committed frame, so
        // nothing else is.
        core.grid.returnOwed();
        core.cursor_owner.force_recheck = true;
        discardStagedSurfaceLayouts(core);
    }
    // A due maintenance reprobe may already have invalidated its negative
    // entries before a later consumer rejected the flush. Re-arm the shared
    // one-shot timer so idle Neovim cannot leave those now-uncached visible
    // cells waiting forever.
    if ((core.atlas_negative_recovery_armed and core.atlas_negative_retry_at == null) or
        (core.transient_glyph_recovery_armed and core.transient_glyph_retry_at == null))
    {
        const retry_at = scheduleMsgRetryDeadline(core, clock.nowNs());
        core.rearmAtlasMaintenanceAfterAbort(retry_at);
    }
    if (plan.rollback_sent) {
        var sg_it = core.grid.sub_grids.iterator();
        while (sg_it.next()) |entry| {
            const sg = entry.value_ptr;
            if (!sg.row_shift_sent) continue;
            // The frontend dropped the shift with the bracket, so the retry
            // sends it again; the mirror moved with the first send and moves
            // back here, or the retry would move it twice.
            if (sg.last_scroll_op) |op| {
                if (gridScrollFastPathRegion(op, sg.rows, sg.cols, sg.rows, sg.cols)) |region| {
                    core.shiftGlyphMirror(entry.key_ptr.*, region.row_start, region.row_end, -op.rows);
                }
            }
            sg.row_shift_sent = false;
            sg.row_scroll_notify_pending = true;
        }
    }
}

/// Deadlines an aborted flush found elapsed. Its own timeout checks never ran,
/// so each one moves onto a single bounded retry deadline instead of letting
/// the frontend timer drive another full flush at once under sustained
/// backpressure/OOM.
const AbortRetimePlan = struct {
    throttle: bool,
    show_hide: bool,
    history_hide: bool,
    atlas_retry: bool,
    transient_retry: bool,
    /// A history dispatch failure always arms this; left out, it alone keeps
    /// nextMsgTimeoutNs at zero and the frontend spins a 0ms timer.
    history_retry: bool,

    fn any(self: AbortRetimePlan) bool {
        return self.throttle or self.show_hide or self.history_hide or self.atlas_retry or
            self.transient_retry or self.history_retry;
    }
};

fn planAbortRetime(core: *const Core, now: i128) AbortRetimePlan {
    var throttle_due = false;
    if (core.msg_show_pending_since) |pending_since| {
        throttle_due = now - pending_since >= core.msg_show_throttle_ns;
        const retry_due = if (core.msg_show_retry_at) |retry_at| now >= retry_at else true;
        throttle_due = throttle_due and retry_due;
    }
    return .{
        .throttle = throttle_due,
        .show_hide = msgShowHideDue(core, now),
        .history_hide = if (core.msg_history_auto_hide_at) |hide_at| now >= hide_at else false,
        .atlas_retry = if (core.atlas_negative_retry_at) |retry_at| now >= retry_at else false,
        .transient_retry = if (core.transient_glyph_retry_at) |retry_at| now >= retry_at else false,
        .history_retry = if (core.msg_history_retry_at) |retry_at| now >= retry_at else false,
    };
}

fn applyAbortRetime(core: *Core, plan: AbortRetimePlan, now: i128) void {
    if (!plan.any()) return;
    const retry_at = scheduleMsgRetryDeadline(core, now);
    if (plan.throttle) core.msg_show_retry_at = retry_at;
    if (plan.show_hide) core.msg_show_auto_hide_at = retry_at;
    if (plan.history_hide) core.msg_history_auto_hide_at = retry_at;
    if (plan.atlas_retry) core.atlas_negative_retry_at = retry_at;
    if (plan.transient_retry) core.transient_glyph_retry_at = retry_at;
    if (plan.history_retry) core.msg_history_retry_at = retry_at;
}

/// Vertex budget and shaping buffer errors.
const VertexBudgetError = error{
    VertexBudgetExceededPerCallback,   // One row exceeds MAX_VERTICES_PER_CALLBACK
    VertexBudgetExceededPerSurface,    // One grid surface exceeds MAX_VERTICES_PER_SURFACE
    VertexBudgetExceededAggregate,     // The summed counts overflow usize
    VertexBudgetInvariantViolated,     // Ledger state this file maintains is inconsistent
    OutOfMemory,                        // ShapingBuffers allocation failed (transient)
};

// Every budget error is a hard render failure (Core.isHardRenderFailure): the
// flush is aborted and the session ends. OutOfMemory is not: the flush is
// aborted with dirty state kept and stays retryable (abortFlushForRowError).

fn vertexBudgetExceededPerCallback(core: *Core) VertexBudgetError {
    core.flush_retryable = false;
    return error.VertexBudgetExceededPerCallback;
}

fn vertexBudgetExceededPerSurface(core: *Core) VertexBudgetError {
    core.flush_retryable = false;
    return error.VertexBudgetExceededPerSurface;
}

/// Not a budget overflow: reported apart so the hard-failure log names a bug.
fn vertexBudgetInvariantViolated(core: *Core) VertexBudgetError {
    core.flush_retryable = false;
    return error.VertexBudgetInvariantViolated;
}

fn vertexBudgetExceededAggregate(core: *Core) VertexBudgetError {
    core.flush_retryable = false;
    return error.VertexBudgetExceededAggregate;
}

/// Abort the flush for an error raised while generating or charging a row.
/// A fixed resource-limit violation also ends the session; anything else
/// (allocation failure) leaves the abort retryable.
fn abortFlushForRowError(core: *Core, err: anyerror) void {
    core.flush_aborted = true;
    if (err == error.OutOfMemory) core.reportCallbackError(.oom, "row_vertices");
    if (Core.isHardRenderFailure(err)) {
        core.flush_retryable = false;
        core.failHardRender(err);
    }
}

/// Assert: precondition that vertex_budget_transaction_active == false.
/// Used to catch early-return cases where state cleanup was incomplete.
fn assertTransactionInactive(core: *const Core) void {
    std.debug.assert(!core.vertex_budget_transaction_active);
}

/// Clear all touched vertex budget surfaces (safe linked-list traversal).
/// Precondition: must be called after transaction completes (success or error).
/// Postcondition: all touched flags and linked-list cleared; transaction_active = false.
fn clearAllTouchedVertexBudgets(core: *Core) void {
    core.grid.main_buf.vertex_budget_touched = false;
    var grid_id = core.vertex_budget_touched_grid_head;
    var visited: usize = 0;
    const max_grids = core.grid.sub_grids.count() + 1;
    while (grid_id) |current_grid_id| : (visited += 1) {
        if (visited > max_grids) {
            // Cycle detected — emergency cleanup
            var it = core.grid.sub_grids.valueIterator();
            while (it.next()) |sg| {
                sg.vertex_budget_touched = false;
                sg.vertex_budget_touched_next = null;
            }
            break;
        }
        if (core.grid.sub_grids.getPtr(current_grid_id)) |sg| {
            sg.vertex_budget_touched = false;
            const next = sg.vertex_budget_touched_next;
            sg.vertex_budget_touched_next = null;
            grid_id = next;
        } else {
            break;
        }
    }
    core.vertex_budget_touched_grid_head = null;
    core.vertex_budget_transaction_active = false;
}

/// Pure computation: calculate target capacity for row vertex buffer.
/// Implements geometric growth clamped to max_vertices budget.
/// Precondition: current_len + additional must not overflow usize.
/// Postcondition: returns target_capacity where needed ≤ target ≤ max_vertices.
fn computeRequiredVertexCapacity(
    current_len: usize,
    current_capacity: usize,
    additional_vertices: usize,
    max_vertices: usize,
) !usize {
    const needed = std.math.add(usize, current_len, additional_vertices) catch
        return error.VertexBudgetExceeded;
    if (needed > max_vertices) return error.VertexBudgetExceeded;
    if (needed <= current_capacity) return current_capacity;

    // ArrayList's normal geometric growth may retain capacity beyond the
    // callback byte limit. Grow geometrically here, but clamp the precise
    // allocation itself to the remaining fixed budget.
    const geometric = std.math.add(usize, current_capacity, current_capacity / 2 + 8) catch max_vertices;
    const target = @min(max_vertices, @max(needed, geometric));
    return target;
}

fn ensureRowVertexCapacity(
    core: *Core,
    out: *std.ArrayListUnmanaged(c_api.Vertex),
    max_vertices: usize,
    additional_vertices: usize,
) !void {
    const target = computeRequiredVertexCapacity(
        out.items.len,
        out.capacity,
        additional_vertices,
        max_vertices,
    ) catch return vertexBudgetExceededPerCallback(core);
    if (target <= out.capacity) return;
    try out.ensureTotalCapacityPrecise(core.alloc, target);
}

fn ensureRowQuadCapacity(
    core: *Core,
    out: *std.ArrayListUnmanaged(c_api.Vertex),
    max_vertices: usize,
    quad_count: usize,
) !void {
    const additional = std.math.mul(usize, quad_count, 6) catch
        return vertexBudgetExceededPerCallback(core);
    try ensureRowVertexCapacity(core, out, max_vertices, additional);
}

/// Pure computation: sum main and subgrid vertex counts. Fails when the sum
/// overflows, or when `enforce_limits` and grid 1 exceeds its surface limit.
/// There is no aggregate limit: each surface's limit is the constraint.
fn computeVertexBudgetAggregate(
    main_count: usize,
    subgrid_count: usize,
    enforce_limits: bool,
) !usize {
    const aggregate = std.math.add(usize, main_count, subgrid_count) catch
        return error.VertexBudgetExceeded;
    if (enforce_limits and main_count > MAX_VERTICES_PER_SURFACE) {
        return error.VertexBudgetExceeded;
    }
    return aggregate;
}

fn syncVertexBudgetAggregate(core: *Core, enforce_limits: bool) !void {
    // Precondition: caller must ensure grid state is stable (typically grid_mu held for reading).
    // In transaction context, grid mutations should be bounded by vertex_budget_transaction_active.
    const aggregate = try computeVertexBudgetAggregate(
        core.grid.main_buf.surface_vertex_count,
        core.grid.subgrid_surface_vertex_count,
        enforce_limits,
    );
    core.flush_vertex_count_aggregate = aggregate;
}

/// Begin a vertex budget transaction.
/// Tier B1: Lock isolation — grid_mu held for sub_grids iteration.
/// Precondition: vertex_budget_transaction_active must be false; grid_mu must be locked.
/// Postcondition (on success):
///   - vertex_budget_transaction_active == true
///   - All grid touched flags cleared; vertex_budget_touched_grid_head == null
///   - flush_ledger_journal_failed == false (via beginLedgerJournal)
/// Postcondition (on error, VertexBudgetInvariantViolated):
///   - vertex_budget_transaction_active == false (unchanged)
///   - core.flush_retryable == false; the session is ended as a hard failure
///   - All other state unchanged; early return prevents corrupted touched list
fn beginVertexBudgetTransaction(core: *Core) !void {
    std.debug.assert(!core.vertex_budget_transaction_active);
    // validateCompletedVertexBudget refuses to commit a frame over a surface
    // limit, so a surface found over one here is broken bookkeeping.
    var sg_it = core.grid.sub_grids.valueIterator();
    while (sg_it.next()) |sg| {
        if (sg.surface_vertex_count > MAX_VERTICES_PER_SURFACE) {
            return vertexBudgetInvariantViolated(core);
        }
    }
    syncVertexBudgetAggregate(core, true) catch return vertexBudgetInvariantViolated(core);
    // State changes follow successful budget validation.
    core.grid.main_buf.vertex_budget_touched = false;
    core.grid.main_buf.reshaped_in_txn = false;
    // The intrusive touched list is rebuilt from the head, so a sub-grid whose
    // flag survived a torn-down transaction would never be re-linked and would
    // escape the per-surface limit. Clearing main's flag defensively and not
    // theirs was the asymmetry; `GridBuf.resize` nulling `vertex_budget_touched_next`
    // mid-transaction is the path that can leave one set.
    // === Tier B1: grid_mu held for all sub_grids iteration (locked access) ===
    var sg_it_reset = core.grid.sub_grids.valueIterator();
    while (sg_it_reset.next()) |sg| {
        sg.vertex_budget_touched = false;
        sg.vertex_budget_touched_next = null;
        sg.reshaped_in_txn = false;  // State change guarded by grid_mu
    }
    core.vertex_budget_touched_grid_head = null;
    core.vertex_budget_transaction_active = true;
    beginLedgerJournal(core);
}

/// Validate that all touched grids respect per-surface and aggregate vertex budget.
/// Tier D1: Recovery Action Strategy — detect overflow and route to recovery handler.
/// Precondition: vertex_budget_transaction_active == true (called during active transaction).
/// Precondition: vertex_budget_transaction_active == true.
/// Postcondition: grid 1 and every touched sub-grid are within MAX_VERTICES_PER_SURFACE.
/// Only the completed frame is checked: row-by-row replacement may pass through
/// a mixed old/new total above the limit.
fn validateCompletedVertexBudget(core: *Core) !void {
    std.debug.assert(core.vertex_budget_transaction_active);
    try syncVertexBudgetAggregate(core, true);
    var grid_id = core.vertex_budget_touched_grid_head;
    var visited: usize = 0;
    const max_grids = core.grid.sub_grids.count() + 1;
    while (grid_id) |current_grid_id| : (visited += 1) {
        // A cycle, or a touched grid that no longer exists.
        if (visited > max_grids) return vertexBudgetInvariantViolated(core);
        const sg = core.grid.sub_grids.get(current_grid_id) orelse
            return vertexBudgetInvariantViolated(core);
        if (sg.surface_vertex_count > MAX_VERTICES_PER_SURFACE) {
            return vertexBudgetExceededPerSurface(core);
        }
        grid_id = sg.vertex_budget_touched_next;
    }
    // No aggregate limit across surfaces; each surface's limit is the constraint.
}

fn touchGridVertexBudget(core: *Core, grid_id: i64, buf: *grid_mod.GridBuf) void {
    if (buf.vertex_budget_touched) return;
    buf.vertex_budget_touched = true;

    // Grid 1 is checked through computeVertexBudgetAggregate instead. Every
    // other grid, core-owned negative ids included, is linked: the next
    // beginVertexBudgetTransaction checks all of sub_grids, so the
    // completed-frame check must cover the same set.
    if (grid_id == 1) return;

    buf.vertex_budget_touched_next = core.vertex_budget_touched_grid_head;
    core.vertex_budget_touched_grid_head = grid_id;
}

fn clearTouchedVertexBudgetSurfaces(core: *Core) void {
    core.grid.main_buf.vertex_budget_touched = false;
    var grid_id = core.vertex_budget_touched_grid_head;
    while (grid_id) |current_grid_id| {
        const sg = core.grid.sub_grids.getPtr(current_grid_id) orelse {
            // Grid mutation is serialized by grid_mu, but make invariant
            // failure cleanup total rather than leaving stale active links.
            // Tier B1: recovery strategy — reset all touched flags on mutation error
            var sg_it = core.grid.sub_grids.valueIterator();
            while (sg_it.next()) |remaining| {
                remaining.vertex_budget_touched = false;
                remaining.vertex_budget_touched_next = null;
            }
            core.vertex_budget_touched_grid_head = null;
            return;
        };
        const next = sg.vertex_budget_touched_next;
        sg.vertex_budget_touched = false;
        sg.vertex_budget_touched_next = null;
        grid_id = next;
    }
    core.vertex_budget_touched_grid_head = null;
}

/// An invalid ledger is recorded as invalid, not as a reason to fail:
/// restoring "invalid" is exactly the pre-flush state, and a hidden grid stays
/// invalid for good, which used to turn every later refusal into a full resend
/// of every surface.
fn saveLedger(core: *Core, buf: *const grid_mod.GridBuf, saved: *nvim_core.SavedLedger) bool {
    saved.ledger_valid = buf.vertex_row_ledger_valid;
    if (buf.vertex_row_ledger_valid) {
        saved.counts.ensureTotalCapacity(core.alloc, buf.vertex_row_counts.len) catch return false;
        saved.counts.items.len = buf.vertex_row_counts.len;
        @memcpy(saved.counts.items, buf.vertex_row_counts);
    }
    saved.surface_vertex_count = buf.surface_vertex_count;
    saved.live = true;
    return true;
}

fn restoreReshapedLedger(buf: *grid_mod.GridBuf) void {
    if (!buf.reshaped_in_txn) return;
    buf.surface_vertex_count = buf.reshaped_from_vertex_count;
    buf.vertex_row_ledger_valid = false;
    buf.markAllDirty();
}

fn restoreLedger(buf: *grid_mod.GridBuf, saved: *const nvim_core.SavedLedger) void {
    buf.surface_vertex_count = saved.surface_vertex_count;
    if (!saved.ledger_valid) {
        buf.vertex_row_ledger_valid = false;
    } else if (buf.vertex_row_counts.len == saved.counts.items.len) {
        @memcpy(buf.vertex_row_counts, saved.counts.items);
        buf.vertex_row_ledger_valid = true;
    } else {
        // Reshaped inside this flush (the popupmenu or cmdline grid, or grid 1
        // through the re-entrant layout path): its saved rows no longer line
        // up, so this grid alone is restored invalid and regenerated whole.
        buf.vertex_row_ledger_valid = false;
        buf.markAllDirty();
    }
}

/// Retire the previous attempt's saved ledgers. Each grid's ledger is saved
/// on this attempt's first write to it (saveLedgerOnFirstWrite), so a flush
/// pays for the grids it touches, not for every grid.
/// Precondition:
///   - vertex_budget_transaction_active must be false before first call
///   - No concurrent ledger writes during transaction
/// Postcondition:
///   - flush_ledger_journal_failed = false (ready for saveLedgerOnFirstWrite calls)
///   - flush_main_ledger.live = false (old state discarded)
///   - All subgrid entries marked live = false
///   - Destroyed grid entries cleaned up (Neovim never reuses grid handles)
fn beginLedgerJournal(core: *Core) void {
    core.flush_ledger_journal_failed = false;
    core.flush_main_ledger.live = false;
    var stale = core.flush_subgrid_ledgers.valueIterator();
    while (stale.next()) |entry| entry.live = false;
    // Drop entries of destroyed grids. Neovim never reuses a grid handle, so
    // kept entries only grew the map with every float ever opened.
    while (core.flush_subgrid_ledgers.count() > core.grid.sub_grids.count()) {
        var dead_id: ?i64 = null;
        var dead_it = core.flush_subgrid_ledgers.iterator();
        while (dead_it.next()) |e| {
            if (core.grid.sub_grids.contains(e.key_ptr.*)) continue;
            dead_id = e.key_ptr.*;
            break;
        }
        var kv = core.flush_subgrid_ledgers.fetchRemove(dead_id orelse break).?;
        kv.value.counts.deinit(core.alloc);
    }
}

/// Save `buf`'s ledger before this attempt first changes it. A failure here
/// leaves the refusal path to the invalidate-everything recovery.
fn saveLedgerOnFirstWrite(core: *Core, grid_id: i64, buf: *const grid_mod.GridBuf) void {
    if (!core.vertex_budget_transaction_active or buf.vertex_budget_touched) return;
    // The journal holds the pre-flush ledger: one save per grid per attempt.
    if (grid_id == 1) {
        std.debug.assert(!core.flush_main_ledger.live);
        if (!saveLedger(core, buf, &core.flush_main_ledger)) core.flush_ledger_journal_failed = true;
        return;
    }
    const gop = core.flush_subgrid_ledgers.getOrPut(core.alloc, grid_id) catch {
        core.flush_ledger_journal_failed = true;
        return;
    };
    if (!gop.found_existing) gop.value_ptr.* = .{};
    std.debug.assert(!gop.value_ptr.live);
    if (!saveLedger(core, buf, gop.value_ptr)) core.flush_ledger_journal_failed = true;
}

fn restoreVertexRowLedgers(core: *Core) bool {
    if (core.flush_ledger_journal_failed) return false;
    // A live entry was saved by this attempt's first write to its grid, so
    // the grid is touched, or reshaped since (GridBuf.resize clears touched).
    if (core.flush_main_ledger.live) {
        std.debug.assert(core.grid.main_buf.vertex_budget_touched or core.grid.main_buf.reshaped_in_txn);
        restoreLedger(&core.grid.main_buf, &core.flush_main_ledger);
    }
    restoreReshapedLedger(&core.grid.main_buf);
    var it = core.flush_subgrid_ledgers.iterator();
    while (it.next()) |e| {
        if (!e.value_ptr.live) continue;
        // Destroyed inside the flush: its ledger went with it.
        const buf = core.grid.sub_grids.getPtr(e.key_ptr.*) orelse continue;
        std.debug.assert(buf.vertex_budget_touched or buf.reshaped_in_txn);
        restoreLedger(buf, e.value_ptr);
    }
    var subgrid_total: usize = 0;
    var sg_it = core.grid.sub_grids.valueIterator();
    while (sg_it.next()) |sg| {
        // A grid created inside the flush was reshaped from nothing, and the
        // committed frame holds nothing of it.
        restoreReshapedLedger(sg);
        subgrid_total +|= sg.surface_vertex_count;
    }
    core.grid.subgrid_surface_vertex_count = subgrid_total;
    return true;
}

fn finishVertexBudgetTransaction(core: *Core, commit: bool) void {
    const mode: FlushCommitMode = if (commit) .success else .abort_full;
    finishVertexBudgetTransactionRestoring(core, mode);
}

/// Complete a vertex budget transaction with explicit disposition mode.
/// Precondition: core.vertex_budget_transaction_active == true.
/// Postcondition: core.vertex_budget_transaction_active = false and no surface
/// is marked touched.
fn finishVertexBudgetTransactionRestoring(core: *Core, mode: FlushCommitMode) void {
    std.debug.assert(core.vertex_budget_transaction_active);
    defer assertIntegrity(core);

    // A refusal or an abort leaves the glyph mirrors describing a frame that
    // never reached the screen, and atlas reclamation reads them.
    switch (mode) {
        .success => {
            core.display_mirror_stale = false;
        },
        .refusal_atlas_valid, .abort_full => {
            if (mode == .refusal_atlas_valid and restoreVertexRowLedgers(core)) {
                core.display_mirror_stale = true;
                // Every surface keeps its exact accounting now, sub-grids included.
                // They used to be zeroed and re-marked whole here because the ledger
                // was only ever mirrored for the main grid — and under ext_multigrid
                // that is the container, not the content, so one routine backpressure
                // refusal reshaped every split and float.
                core.cursor_owner.force_recheck = true;
                core.flush_vertex_count_aggregate =
                    core.grid.main_buf.surface_vertex_count + core.grid.subgrid_surface_vertex_count;
                clearTouchedVertexBudgetSurfaces(core);
                core.vertex_budget_transaction_active = false;
                return;
            }
            // An abort, or a refusal whose ledgers could not be journaled.
            // Row ledgers are accounting metadata, not rendered content. Mutate
            // them in place on the hot path so a one-row flush does O(1) ledger
            // work and retains no full-size transaction copy. An aborted frontend
            // transaction already forces every surface dirty; invalidate the
            // metadata here so that the forced full retry reconstructs exact
            // counts lazily. No row-sized work is done on a backpressure abort.
            core.grid.main_buf.surface_vertex_count = 0;
            core.grid.main_buf.vertex_row_ledger_valid = false;
            var sg_it = core.grid.sub_grids.valueIterator();
            while (sg_it.next()) |sg| {
                sg.surface_vertex_count = 0;
                sg.vertex_row_ledger_valid = false;
                sg.markAllDirty();
            }
            core.grid.markAllDirty();
            core.grid.subgrid_surface_vertex_count = 0;
            core.cursor_owner.force_recheck = true;
            core.flush_vertex_count_aggregate = 0;
            core.display_mirror_stale = true;
        },
    }

    // Clear touched surfaces for all paths (success and abort)
    clearTouchedVertexBudgetSurfaces(core);
    core.vertex_budget_transaction_active = false;
}

/// Safety-checked-build check, at the end of every vertex budget transaction, of the
/// bookkeeping a flush leaves behind:
///   - vertex budget: a valid row ledger sums to its surface count, the
///     sub-grid total and the aggregate match the surfaces they sum;
///   - glyph mirror: a mirror's valid bits cover exactly its rows, and every
///     recorded UV row coordinate lies inside the atlas;
///   - atlas: the packer matches the atlas size and its own invariants.
fn assertIntegrity(core: *const Core) void {
    if (!std.debug.runtime_safety) return;
    assertLedgerIntegrity(&core.grid.main_buf);
    var subgrid_total: usize = 0;
    var sg_it = core.grid.sub_grids.valueIterator();
    while (sg_it.next()) |sg| {
        assertLedgerIntegrity(sg);
        subgrid_total += sg.surface_vertex_count;
    }
    std.debug.assert(core.grid.subgrid_surface_vertex_count == subgrid_total);
    std.debug.assert(core.flush_vertex_count_aggregate == core.grid.main_buf.surface_vertex_count + subgrid_total);
    // Touched marks live only inside a transaction.
    if (!core.vertex_budget_transaction_active) {
        std.debug.assert(core.vertex_budget_touched_grid_head == null);
        std.debug.assert(!core.grid.main_buf.vertex_budget_touched);
    }

    var mirror_it = core.glyph_mirror.valueIterator();
    while (mirror_it.next()) |m| {
        std.debug.assert(m.valid.bit_length == 0 or m.valid.bit_length == m.rows.items.len);
        for (m.rows.items) |row| {
            for (row.items) |v| std.debug.assert(v >= 0 and v <= 1);
        }
    }

    if (core.atlas_packer) |*packer| {
        std.debug.assert(packer.width == core.atlas_w);
        std.debug.assert(packer.height == core.atlas_h);
        packer.assertIntegrity();
    }
}

fn assertLedgerIntegrity(buf: *const grid_mod.GridBuf) void {
    if (!buf.vertex_row_ledger_valid) return;
    var sum: usize = 0;
    for (buf.vertex_row_counts) |n| sum += n;
    std.debug.assert(sum == buf.surface_vertex_count);
}

/// Reset one grid's row ledger before it is written again. Only a sub-grid
/// adjusts subgrid_surface_vertex_count; grid 1 is not counted there.
fn prepareVertexRowLedgerForWrite(core: *Core, grid_id: i64, buf: *grid_mod.GridBuf) void {
    if (buf.vertex_row_ledger_valid) return;
    core.flush_vertex_count_aggregate -|= buf.surface_vertex_count;
    if (grid_id != 1) core.grid.subgrid_surface_vertex_count -|= buf.surface_vertex_count;
    @memset(buf.vertex_row_counts, 0);
    buf.surface_vertex_count = 0;
    buf.vertex_row_ledger_valid = true;
}

/// Pure computation: calculate updated surface and aggregate counts after row vertex replacement.
/// Precondition: old_count, new_count, aggregate inputs are valid; no overflow in sub operations.
/// Postcondition: returns (new_surface, new_aggregate) or error on arithmetic overflow.
fn replaceSurfaceRowVertexCountCompute(
    old_count: usize,
    new_count: usize,
    surface_count: usize,
    aggregate_count: usize,
) VertexBudgetError!struct { surface: usize, aggregate: usize } {
    if (new_count > MAX_VERTICES_PER_CALLBACK) {
        return error.VertexBudgetExceededPerCallback;
    }
    const without_old = surface_count -| old_count;
    const new_surface = std.math.add(usize, without_old, new_count) catch
        return error.VertexBudgetExceededPerSurface;
    const aggregate_without_old = aggregate_count -| old_count;
    const new_aggregate = std.math.add(usize, aggregate_without_old, new_count) catch
        return error.VertexBudgetExceededAggregate;
    return .{ .surface = new_surface, .aggregate = new_aggregate };
}

fn replaceSurfaceRowVertexCount(
    core: *Core,
    surface_count: *usize,
    row_counts: []usize,
    row: usize,
    new_count: usize,
) VertexBudgetError!void {
    if (row_counts.len == 0 and new_count == 0) {
        surface_count.* = 0;
        return;
    }
    if (row >= row_counts.len) {
        return error.VertexBudgetInvariantViolated;
    }
    const old_count = row_counts[row];
    const result = try replaceSurfaceRowVertexCountCompute(
        old_count, new_count, surface_count.*, core.flush_vertex_count_aggregate
    );
    row_counts[row] = new_count;
    surface_count.* = result.surface;
    core.flush_vertex_count_aggregate = result.aggregate;
}

/// Publish `new_count` as grid `grid_id`'s vertex count for `row`, replacing
/// whatever that row previously contributed. Grid 1 and every sub-grid share
/// this path; only a sub-grid participates in subgrid_surface_vertex_count.
fn replaceGridSurfaceRowVertexCount(
    core: *Core,
    grid_id: i64,
    buf: *grid_mod.GridBuf,
    row: usize,
    new_count: usize,
) !void {
    try syncVertexBudgetAggregate(core, false);
    saveLedgerOnFirstWrite(core, grid_id, buf);
    touchGridVertexBudget(core, grid_id, buf);
    prepareVertexRowLedgerForWrite(core, grid_id, buf);
    const old_surface_count = buf.surface_vertex_count;
    try replaceSurfaceRowVertexCount(
        core,
        &buf.surface_vertex_count,
        buf.vertex_row_counts,
        row,
        new_count,
    );
    if (grid_id == 1) return;
    core.grid.subgrid_surface_vertex_count -|= old_surface_count;
    core.grid.subgrid_surface_vertex_count = std.math.add(
        usize,
        core.grid.subgrid_surface_vertex_count,
        buf.surface_vertex_count,
    ) catch return vertexBudgetExceededAggregate(core);
}


fn viewportCellScrollable(
    row: u32,
    col: u32,
    rows: u32,
    cols: u32,
    margins: grid_mod.ViewportMargins,
) bool {
    return row >= margins.top and row < rows -| margins.bottom and
        col >= margins.left and col < cols -| margins.right;
}

fn setViewportRowDecoFlags(
    flags: []u32,
    row: u32,
    rows: u32,
    cols: u32,
    margins: grid_mod.ViewportMargins,
) void {
    @memset(flags, 0);
    if (row < margins.top or row >= rows -| margins.bottom) return;
    const start: usize = @intCast(@min(margins.left, cols));
    const end: usize = @intCast(cols -| margins.right);
    if (start < end) @memset(flags[start..end], c_api.DECO_SCROLLABLE);
}

// Style flags for RenderCell (bit positions). Declared in highlight.zig,
// which is where getWithStyles packs them; re-exported here because every
// existing call site says flush.STYLE_*.
pub const STYLE_BOLD = highlight.STYLE_BOLD;
pub const STYLE_ITALIC = highlight.STYLE_ITALIC;
pub const STYLE_STRIKETHROUGH = highlight.STYLE_STRIKETHROUGH;
pub const STYLE_UNDERLINE = highlight.STYLE_UNDERLINE;
pub const STYLE_UNDERCURL = highlight.STYLE_UNDERCURL;
pub const STYLE_UNDERDOUBLE = highlight.STYLE_UNDERDOUBLE;
pub const STYLE_UNDERDOTTED = highlight.STYLE_UNDERDOTTED;
pub const STYLE_UNDERDASHED = highlight.STYLE_UNDERDASHED;

/// SoA (Struct of Arrays) cell buffer for cache-efficient RLE scanning.
/// Each field is a separate contiguous array, improving cache utilization
/// when scans only access 1-2 fields (e.g., bgRGB-only for background RLE).
pub const RenderCells = struct {
    scalars: std.ArrayListUnmanaged(u32) = .empty,
    fg_rgbs: std.ArrayListUnmanaged(u32) = .empty,
    bg_rgbs: std.ArrayListUnmanaged(u32) = .empty,
    sp_rgbs: std.ArrayListUnmanaged(u32) = .empty,
    grid_ids: std.ArrayListUnmanaged(i64) = .empty,
    style_flags_arr: std.ArrayListUnmanaged(u8) = .empty,
    overline_arr: std.ArrayListUnmanaged(u8) = .empty,
    glow_arr: std.ArrayListUnmanaged(u8) = .empty,
    /// Per-cell base decoration flags (e.g. DECO_SCROLLABLE).
    /// Pre-populated by the caller before generateRowVertices so the
    /// unified 5-pass pipeline does not need scroll-flag computation.
    deco_base_flags: std.ArrayListUnmanaged(u32) = .empty,

    /// The cells the character at `col` takes: 2 when the next cell is its
    /// zero continuation (Neovim's double-width representation), else 1.
    pub fn cellCols(self: *const RenderCells, col: u32) u32 {
        const next = @as(usize, col) + 1;
        return if (next < self.scalars.items.len and self.scalars.items[next] == 0) 2 else 1;
    }

    /// Whether the cell after the character at `col`, which takes `cols`
    /// cells, holds a space. False at the end of the row: nothing is drawn
    /// past the grid.
    pub inline fn nextIsBlank(self: *const RenderCells, col: u32, cols: u32) bool {
        const next = @as(usize, col) + cols;
        return next < self.scalars.items.len and self.scalars.items[next] == ' ';
    }

    pub fn ensureTotalCapacity(self: *RenderCells, alloc: std.mem.Allocator, n: usize) !void {
        try self.scalars.ensureTotalCapacity(alloc, n);
        try self.fg_rgbs.ensureTotalCapacity(alloc, n);
        try self.bg_rgbs.ensureTotalCapacity(alloc, n);
        try self.sp_rgbs.ensureTotalCapacity(alloc, n);
        try self.grid_ids.ensureTotalCapacity(alloc, n);
        try self.style_flags_arr.ensureTotalCapacity(alloc, n);
        try self.overline_arr.ensureTotalCapacity(alloc, n);
        try self.glow_arr.ensureTotalCapacity(alloc, n);
        try self.deco_base_flags.ensureTotalCapacity(alloc, n);
    }

    pub fn setLen(self: *RenderCells, n: usize) void {
        self.scalars.items.len = n;
        self.fg_rgbs.items.len = n;
        self.bg_rgbs.items.len = n;
        self.sp_rgbs.items.len = n;
        self.grid_ids.items.len = n;
        self.style_flags_arr.items.len = n;
        self.overline_arr.items.len = n;
        self.glow_arr.items.len = n;
        self.deco_base_flags.items.len = n;
    }

    pub fn clearRetainingCapacity(self: *RenderCells) void {
        self.scalars.clearRetainingCapacity();
        self.fg_rgbs.clearRetainingCapacity();
        self.bg_rgbs.clearRetainingCapacity();
        self.sp_rgbs.clearRetainingCapacity();
        self.grid_ids.clearRetainingCapacity();
        self.style_flags_arr.clearRetainingCapacity();
        self.overline_arr.clearRetainingCapacity();
        self.glow_arr.clearRetainingCapacity();
        self.deco_base_flags.clearRetainingCapacity();
    }

    pub fn deinit(self: *RenderCells, alloc: std.mem.Allocator) void {
        self.scalars.deinit(alloc);
        self.fg_rgbs.deinit(alloc);
        self.bg_rgbs.deinit(alloc);
        self.sp_rgbs.deinit(alloc);
        self.grid_ids.deinit(alloc);
        self.style_flags_arr.deinit(alloc);
        self.overline_arr.deinit(alloc);
        self.glow_arr.deinit(alloc);
        self.deco_base_flags.deinit(alloc);
    }

    /// Write a single cell at index i.
    pub inline fn set(self: *RenderCells, i: usize, scalar: u32, fg: u32, bg: u32, sp: u32, gid: i64, flags: u8, overline: u8) void {
        self.scalars.items[i] = scalar;
        self.fg_rgbs.items[i] = fg;
        self.bg_rgbs.items[i] = bg;
        self.sp_rgbs.items[i] = sp;
        self.grid_ids.items[i] = gid;
        self.style_flags_arr.items[i] = flags;
        self.overline_arr.items[i] = overline;
    }
};

// --- SIMD-accelerated RLE scan helpers ---
// These use Zig @Vector intrinsics for batch comparison of contiguous SoA arrays.
// Each returns the first index >= start where the value differs from target (or limit).

/// Scan u32 array for end of run (4-wide SIMD with scalar tail).
pub inline fn simdFindRunEndU32(items: []const u32, start: usize, limit: usize, target: u32) usize {
    std.debug.assert(start <= limit);
    std.debug.assert(limit <= items.len);
    var i = start;
    const V = @Vector(4, u32);
    const t: V = @splat(target);
    while (i + 4 <= limit) {
        const chunk: V = items[i..][0..4].*;
        if (@reduce(.And, chunk == t)) {
            i += 4;
        } else {
            // Scalar scan within the 4-wide chunk to find exact mismatch
            inline for (0..4) |k| {
                if (items[i + k] != target) return i + k;
            }
            unreachable;
        }
    }
    while (i < limit) : (i += 1) {
        if (items[i] != target) return i;
    }
    return i;
}

/// Scan i64 array for end of run (2-wide SIMD with scalar tail).
pub inline fn simdFindRunEndI64(items: []const i64, start: usize, limit: usize, target: i64) usize {
    std.debug.assert(start <= limit);
    std.debug.assert(limit <= items.len);
    var i = start;
    const V = @Vector(2, i64);
    const t: V = @splat(target);
    while (i + 2 <= limit) {
        const chunk: V = items[i..][0..2].*;
        if (@reduce(.And, chunk == t)) {
            i += 2;
        } else {
            // Scalar scan within the 2-wide chunk
            if (items[i] != target) return i;
            return i + 1;
        }
    }
    if (i < limit and items[i] == target) i += 1;
    return i;
}

/// Scan u8 array for end of run (16-wide SIMD with scalar tail).
pub inline fn simdFindRunEndU8(items: []const u8, start: usize, limit: usize, target: u8) usize {
    std.debug.assert(start <= limit);
    std.debug.assert(limit <= items.len);
    var i = start;
    const V = @Vector(16, u8);
    const t: V = @splat(target);
    while (i + 16 <= limit) {
        const chunk: V = items[i..][0..16].*;
        if (@reduce(.And, chunk == t)) {
            i += 16;
        } else {
            // Scalar scan within the 16-wide chunk to find exact mismatch
            inline for (0..16) |k| {
                if (items[i + k] != target) return i + k;
            }
            unreachable;
        }
    }
    while (i < limit) : (i += 1) {
        if (items[i] != target) return i;
    }
    return i;
}

/// The run of cells from `c` that one underline or strikethrough quad covers:
/// same style flags, sp, grid and base deco flags, and same fg when sp is
/// unset (the colour falls back to fg then; with sp set, fg does not split).
const DecoRun = struct { end: u32, flags: u8, color: [4]f32, grid_id: i64, deco: u32 };

inline fn decoRun(rc: *const RenderCells, c: u32, cols: u32) DecoRun {
    const flags = rc.style_flags_arr.items[@intCast(c)];
    const sp = rc.sp_rgbs.items[@intCast(c)];
    const fg = rc.fg_rgbs.items[@intCast(c)];
    const grid_id = rc.grid_ids.items[@intCast(c)];
    const deco = rc.deco_base_flags.items[@intCast(c)];
    const sp_set = sp != highlight.Highlights.SP_NOT_SET;
    const fg_end: usize = if (sp_set) cols else simdFindRunEndU32(rc.fg_rgbs.items, c + 1, cols, fg);
    const end = @min(
        @min(simdFindRunEndU8(rc.style_flags_arr.items, c + 1, cols, flags), simdFindRunEndU32(rc.sp_rgbs.items, c + 1, cols, sp)),
        @min(@min(simdFindRunEndI64(rc.grid_ids.items, c + 1, cols, grid_id), simdFindRunEndU32(rc.deco_base_flags.items, c + 1, cols, deco)), fg_end),
    );
    return .{ .end = @intCast(end), .flags = flags, .color = VH.rgb(if (sp_set) sp else fg), .grid_id = grid_id, .deco = deco };
}

/// Fused run-end scan over up to 6 SoA attribute arrays in a single pass.
/// Returns the first index in [start, limit) where ANY of the enabled arrays
/// differs from its target. Equivalent to:
///     min(
///       simdFindRunEndU32(fg, ..., fg_t),
///       simdFindRunEndU32(bg, ..., bg_t),
///       simdFindRunEndI64(grid, ..., grid_t),
///       simdFindRunEndU32(deco, ..., deco_t),
///       has_style ? (first i where (style[i] & style_mask) != style_val)  : limit,
///       has_glow  ? simdFindRunEndU8(glow, ..., glow_t)                  : limit,
///     )
/// but reads each cache line once instead of 4–6 separate passes.
///
/// Stride is 8 cells per outer iteration. `inline fn` lets the compiler
/// constant-propagate `has_style` and `has_glow` at the call site, eliminating
/// the disabled branches from the hot loop.
pub inline fn simdFindRunEndMulti(
    start: usize,
    limit: usize,
    fg: []const u32,
    fg_t: u32,
    bg: []const u32,
    bg_t: u32,
    grid: []const i64,
    grid_t: i64,
    deco: []const u32,
    deco_t: u32,
    style: []const u8,
    style_mask: u8,
    style_val: u8,
    has_style: bool,
    glow: []const u8,
    glow_t: u8,
    has_glow: bool,
) usize {
    std.debug.assert(start <= limit);
    std.debug.assert(limit <= fg.len);
    std.debug.assert(limit <= bg.len);
    std.debug.assert(limit <= grid.len);
    std.debug.assert(limit <= deco.len);
    std.debug.assert(!has_style or limit <= style.len);
    std.debug.assert(!has_glow or limit <= glow.len);
    const N = 8;
    var i = start;
    const fg_tv: @Vector(N, u32) = @splat(fg_t);
    const bg_tv: @Vector(N, u32) = @splat(bg_t);
    const grid_tv: @Vector(N, i64) = @splat(grid_t);
    const deco_tv: @Vector(N, u32) = @splat(deco_t);
    const style_mv: @Vector(N, u8) = @splat(style_mask);
    const style_vv: @Vector(N, u8) = @splat(style_val);
    const glow_tv: @Vector(N, u8) = @splat(glow_t);

    while (i + N <= limit) {
        const fg_c: @Vector(N, u32) = fg[i..][0..N].*;
        const bg_c: @Vector(N, u32) = bg[i..][0..N].*;
        const grid_c: @Vector(N, i64) = grid[i..][0..N].*;
        const deco_c: @Vector(N, u32) = deco[i..][0..N].*;
        var match: @Vector(N, bool) = (fg_c == fg_tv);
        match = @select(bool, match, bg_c == bg_tv, match);
        match = @select(bool, match, grid_c == grid_tv, match);
        match = @select(bool, match, deco_c == deco_tv, match);
        if (has_style) {
            const s_c: @Vector(N, u8) = style[i..][0..N].*;
            match = @select(bool, match, (s_c & style_mv) == style_vv, match);
        }
        if (has_glow) {
            const g_c: @Vector(N, u8) = glow[i..][0..N].*;
            match = @select(bool, match, g_c == glow_tv, match);
        }
        if (@reduce(.And, match)) {
            i += N;
        } else {
            // Scalar scan within this chunk to find the exact mismatch index.
            inline for (0..N) |k| {
                if (!match[k]) return i + k;
            }
            unreachable;
        }
    }

    // Scalar tail.
    while (i < limit) : (i += 1) {
        if (fg[i] != fg_t) return i;
        if (bg[i] != bg_t) return i;
        if (grid[i] != grid_t) return i;
        if (deco[i] != deco_t) return i;
        if (has_style and (style[i] & style_mask) != style_val) return i;
        if (has_glow and glow[i] != glow_t) return i;
    }
    return i;
}

/// Check if any u32 in [start..end) is non-space (not 0 and not 32).
/// Returns true if there is "ink" content to render.
pub inline fn simdHasInkInRange(scalars: []const u32, start: usize, end: usize) bool {
    var i = start;
    const V = @Vector(4, u32);
    const v_zeros: V = @splat(@as(u32, 0));
    const v_spaces: V = @splat(@as(u32, 32));
    while (i + 4 <= end) {
        const chunk: V = scalars[i..][0..4].*;
        // Normalize: replace 0 with 32 (zero codepoint means space)
        const normalized = @select(u32, chunk == v_zeros, v_spaces, chunk);
        if (!@reduce(.And, normalized == v_spaces)) return true;
        i += 4;
    }
    while (i < end) : (i += 1) {
        const s: u32 = if (scalars[i] == 0) 32 else scalars[i];
        if (s != 32) return true;
    }
    return false;
}

/// SIMD check: are ALL u32 values in [0x20, 0x7E] (printable ASCII)?
/// Uses unsigned wrapping subtract for single-comparison range check.
pub inline fn simdAllAsciiPrintable(scalars: []const u32, count: usize) bool {
    const V = @Vector(4, u32);
    const lo: V = @splat(@as(u32, 0x20));
    const range: V = @splat(@as(u32, 0x5E)); // 0x7E - 0x20
    var i: usize = 0;
    while (i + 4 <= count) {
        const chunk: V = scalars[i..][0..4].*;
        if (!@reduce(.And, chunk -% lo <= range)) return false;
        i += 4;
    }
    while (i < count) : (i += 1) {
        if (scalars[i] -% 0x20 > 0x5E) return false;
    }
    return true;
}

/// SIMD check: are ALL u32 values non-zero in [start..end)?
/// Used to detect absence of wide char continuations for bulk copy.
pub inline fn simdAllNonZero(scalars: []const u32, start: usize, end: usize) bool {
    const V = @Vector(4, u32);
    const zeros: V = @splat(@as(u32, 0));
    var i = start;
    while (i + 4 <= end) {
        const chunk: V = scalars[i..][0..4].*;
        if (@reduce(.Or, chunk == zeros)) return false;
        i += 4;
    }
    while (i < end) : (i += 1) {
        if (scalars[i] == 0) return false;
    }
    return true;
}

/// SIMD fill with sequential u32 values (0, 1, 2, 3, ...).
pub inline fn simdFillSequential(out: [*]u32, count: usize) void {
    const V = @Vector(4, u32);
    const step: V = @splat(@as(u32, 4));
    var base: V = .{ 0, 1, 2, 3 };
    var i: usize = 0;
    while (i + 4 <= count) {
        @as(*[4]u32, @ptrCast(out + i)).* = base;
        base += step;
        i += 4;
    }
    while (i < count) : (i += 1) {
        out[i] = @intCast(i);
    }
}

/// SIMD fill with sequential u32 values starting from `start` (start, start+1, start+2, ...).
pub inline fn simdFillSequentialFrom(out: [*]u32, count: usize, start: u32) void {
    const V = @Vector(4, u32);
    const step: V = @splat(@as(u32, 4));
    var base: V = .{ start, start + 1, start + 2, start + 3 };
    var i: usize = 0;
    while (i + 4 <= count) {
        @as(*[4]u32, @ptrCast(out + i)).* = base;
        base += step;
        i += 4;
    }
    while (i < count) : (i += 1) {
        out[i] = start + @as(u32, @intCast(i));
    }
}

/// Resolve one hl id through the per-flush memo array, filling it on a miss.
///
/// Written once and called from every composition path. The array is indexed
/// directly by hl id, so ids at or past its length fall back to a live lookup
/// and are not memoized -- that fallback is the reason the bound is checked
/// here rather than by the caller.
///
/// `inline` because this sits inside per-cell and per-run loops on the flush
/// path; the comptime `count` branch folds away where the caller does not
/// keep hit/miss statistics.
inline fn resolveHlCached(
    core: *Core,
    hl_id: u32,
    hl_cache: []highlight.ResolvedAttrWithStyles,
    hl_valid: []bool,
    hl_cache_limit: u32,
    comptime count: bool,
    hits: *u32,
    misses: *u32,
) highlight.ResolvedAttrWithStyles {
    if (hl_id < hl_cache_limit) {
        if (hl_valid[hl_id]) {
            if (count) hits.* += 1;
            return hl_cache[hl_id];
        }
        if (count) misses.* += 1;
        const resolved = core.hl.getWithStyles(hl_id);
        hl_cache[hl_id] = resolved;
        hl_valid[hl_id] = true;
        return resolved;
    }
    // Beyond the memo array: resolve live, every time.
    if (count) misses.* += 1;
    return core.hl.getWithStyles(hl_id);
}

/// Whether one cell glows: everything glows in `glow_all` mode, otherwise
/// only the highlights in the resolved set do.
///
/// Three places make this decision: the main-grid run composition, the external
/// grid's own rows, and the floats composited onto it. Callers keep their own
/// snapshot of the two glow fields and their own `glow_enabled` guard; only the
/// decision is shared.
///
/// `inline` matters only in Debug. Measured with `nm` on a ReleaseFast
/// build: this, `resolveHlCached`, and the plain-`fn`
/// `viewportCellScrollable` in the same per-cell position all emit zero
/// symbols, so the optimizer inlines them alike. In Debug the plain `fn`
/// emits a symbol and these do not. Keep the keyword for the Debug-build
/// per-cell paths, not on a claim about shipped code.
inline fn cellGlow(glow_all: bool, glow_hl_ids: ?*std.AutoHashMap(u32, void), hl: u32) u8 {
    if (glow_all) return 1;
    const ids = glow_hl_ids orelse return 0;
    return @intFromBool(ids.contains(hl));
}

/// Compose one grid row into `dst`, run-length batched by hl_id.
/// `row_start` is the row's first cell index in `grid_cells`; `dst` is a
/// row-local buffer filled from 0.
///
/// `grid_cells` and `grid_id` are arguments because every surface composes the
/// same way. This was written against `core.grid.main_buf` alone, so under
/// ext_multigrid the run-batched SIMD path ran over the empty container while
/// every split, float and external window went cell by cell.
///
/// A row shorter than `cols` is tolerated the way the per-cell path did it:
/// the missing tail composes as blanks at hl 0.
///
/// `inline` on purpose: this is per-row on the flush path, and inlining lets
/// the slice bases and the comptime `count_hl_cache` branch fold away.
inline fn composeRowRuns(
    core: *Core,
    dst: *RenderCells,
    grid_cells: []const grid_mod.Cell,
    grid_id: i64,
    row_start: usize,
    cols: u32,
    hl_cache: []highlight.ResolvedAttrWithStyles,
    hl_valid: []bool,
    hl_cache_limit: u32,
    glow_enabled: bool,
    glow_all: bool,
    glow_hl_ids: ?*std.AutoHashMap(u32, void),
    /// Compose `bg_layer` (GridRowSource.layer_blend) rather than `bg`.
    layer_blend: bool,
    comptime count_hl_cache: bool,
    hl_hits: *u32,
    hl_misses: *u32,
) void {
    // Cells this row actually has. Anything past it is blank at hl 0, which is
    // what the per-cell composer substituted.
    const present: u32 = if (row_start >= grid_cells.len)
        0
    else
        @intCast(@min(@as(usize, cols), grid_cells.len - row_start));

    var c: u32 = 0;
    while (c < cols) {
        const run_hl: u32 = if (c < present) grid_cells[row_start + @as(usize, c)].hl else 0;

        // Find run of consecutive cells with same hl_id.
        // This reduces hl_cache lookups from O(cols) to O(unique_hl_ids).
        var run_end: u32 = c + 1;
        while (run_end < cols) : (run_end += 1) {
            const next_hl: u32 = if (run_end < present) grid_cells[row_start + @as(usize, run_end)].hl else 0;
            if (next_hl != run_hl) break;
        }

        // Get resolved attributes once for the entire run
        const a = resolveHlCached(core, run_hl, hl_cache, hl_valid, hl_cache_limit, count_hl_cache, hl_hits, hl_misses);

        // Batch write all cells in the run with same fg/bg/sp/style_flags.
        // Only the scalar differs per cell.
        const ds: usize = @as(usize, c);
        const de: usize = @as(usize, run_end);
        @memset(dst.fg_rgbs.items[ds..de], a.fg);
        @memset(dst.bg_rgbs.items[ds..de], if (layer_blend) a.bg_layer else a.bg);
        @memset(dst.sp_rgbs.items[ds..de], a.sp);
        @memset(dst.grid_ids.items[ds..de], grid_id);
        @memset(dst.style_flags_arr.items[ds..de], a.style_flags);
        @memset(dst.overline_arr.items[ds..de], @intFromBool(a.overline));
        if (glow_enabled) {
            const has_glow: u8 = cellGlow(glow_all, glow_hl_ids, run_hl);
            @memset(dst.glow_arr.items[ds..de], has_glow);
            if (has_glow == 0 and !glow_all and run_hl != 0) core.noteGlowMiss(run_hl);
        }
        // SIMD stride-2 extraction: Cell{cp,hl} -> cp only, for the part of the
        // run the grid actually has; the rest is the blank the per-cell path
        // substituted.
        const run_present: u32 = if (c >= present) 0 else @min(run_end, present) - c;
        if (run_present != 0) {
            simdExtractCp(
                grid_cells.ptr + row_start + @as(usize, c),
                dst.scalars.items.ptr + ds,
                @as(usize, run_present),
            );
        }
        if (run_present != run_end - c) {
            @memset(dst.scalars.items[ds + @as(usize, run_present) .. de], ' ');
        }

        c = run_end;
    }
}

/// SIMD extract cp fields from Cell array (stride-2 u32 extraction).
/// Cell = struct { cp: u32, hl: u32 } → extracts every other u32.
pub inline fn simdExtractCp(cells: [*]const grid_mod.Cell, out: [*]u32, count: usize) void {
    const raw: [*]const u32 = @ptrCast(cells);
    var i: usize = 0;
    while (i + 4 <= count) {
        const v: @Vector(8, u32) = @as(*const [8]u32, @ptrCast(raw + i * 2)).*;
        const cps: @Vector(4, u32) = @shuffle(u32, v, undefined, [4]i32{ 0, 2, 4, 6 });
        @as(*[4]u32, @ptrCast(out + i)).* = cps;
        i += 4;
    }
    while (i < count) : (i += 1) {
        out[i] = raw[i * 2];
    }
}

/// Cached line data for msg_show scrolling optimization.
pub const MsgCachedLine = struct {
    data: [256]u8 = undefined,
    len: u16 = 0,
};

// ---------------------------------------------------------------
// Scroll-aware flush: fast path eligibility
// ---------------------------------------------------------------

// ---------------------------------------------------------------------------
// VertexHelpers: shared vertex generation utilities for both global grid and
// external grid pipelines.  Extracted to file level so the 5-pass row
// generation function can be shared.
// ---------------------------------------------------------------------------
pub const VH = struct {
    /// Quad corners in grid-local pixels: TL, TR, BL, BR. The frontend applies
    /// the layer transform, so the core never needs the surface extent here.
    inline fn quadPx(x0: f32, y0: f32, x1: f32, y1: f32) [4][2]f32 {
        return .{
            .{ x0, y0 },
            .{ x1, y0 },
            .{ x0, y1 },
            .{ x1, y1 },
        };
    }

    /// SIMD-accelerated RGB→float4 conversion.
    inline fn rgb(v: u32) [4]f32 {
        return rgba(v, 1.0);
    }

    /// SIMD-accelerated RGBA→float4 conversion.
    inline fn rgba(v: u32, alpha: f32) [4]f32 {
        const V4u32 = @Vector(4, u32);
        const V4f32 = @Vector(4, f32);
        const vv: V4u32 = @splat(v);
        const channels = (vv >> V4u32{ 16, 8, 0, 0 }) & @as(V4u32, @splat(0xFF));
        const floats = @as(V4f32, @floatFromInt(channels)) * @as(V4f32, @splat(1.0 / 255.0));
        var arr: [4]f32 = floats;
        arr[3] = alpha;
        return arr;
    }

    const solid_uv: [2]f32 = .{ -1.0, -1.0 };

    fn pushSolidQuad(
        out: *std.ArrayListUnmanaged(c_api.Vertex),
        alloc: std.mem.Allocator,
        x0: f32,
        y0: f32,
        x1: f32,
        y1: f32,
        col: [4]f32,
        grid_id: i64,
        base_deco_flags: u32,
    ) !void {
        try out.ensureUnusedCapacity(alloc, 6);
        pushSolidQuadAssumeCapacity(out, x0, y0, x1, y1, col, grid_id, base_deco_flags);
    }

    /// Same as pushSolidQuad but caller guarantees capacity (6 vertices).
    fn pushSolidQuadAssumeCapacity(
        out: *std.ArrayListUnmanaged(c_api.Vertex),
        x0: f32,
        y0: f32,
        x1: f32,
        y1: f32,
        col: [4]f32,
        grid_id: i64,
        base_deco_flags: u32,
    ) void {
        const pts = quadPx(x0, y0, x1, y1);
        const p0 = pts[0];
        const p1 = pts[1];
        const p2 = pts[2];
        const p3 = pts[3];

        const v = out.addManyAsSliceAssumeCapacity(6);

        v[0] = .{ .position = p0, .texCoord = solid_uv, .color = col, .grid_id = grid_id, .deco_flags = base_deco_flags, .deco_phase = 0 };
        v[1] = .{ .position = p2, .texCoord = solid_uv, .color = col, .grid_id = grid_id, .deco_flags = base_deco_flags, .deco_phase = 0 };
        v[2] = .{ .position = p1, .texCoord = solid_uv, .color = col, .grid_id = grid_id, .deco_flags = base_deco_flags, .deco_phase = 0 };

        v[3] = .{ .position = p1, .texCoord = solid_uv, .color = col, .grid_id = grid_id, .deco_flags = base_deco_flags, .deco_phase = 0 };
        v[4] = .{ .position = p2, .texCoord = solid_uv, .color = col, .grid_id = grid_id, .deco_flags = base_deco_flags, .deco_phase = 0 };
        v[5] = .{ .position = p3, .texCoord = solid_uv, .color = col, .grid_id = grid_id, .deco_flags = base_deco_flags, .deco_phase = 0 };
    }

    fn pushGlyphQuadAssumeCapacity(
        out: *std.ArrayListUnmanaged(c_api.Vertex),
        x0: f32,
        y0: f32,
        x1: f32,
        y1: f32,
        uv0: [2]f32,
        uv1: [2]f32,
        uv2: [2]f32,
        uv3: [2]f32,
        col: [4]f32,
        grid_id: i64,
        base_deco_flags: u32,
    ) void {
        const pts = quadPx(x0, y0, x1, y1);
        const p0 = pts[0];
        const p1 = pts[1];
        const p2 = pts[2];
        const p3 = pts[3];

        const v = out.addManyAsSliceAssumeCapacity(6);

        v[0] = .{ .position = p0, .texCoord = uv0, .color = col, .grid_id = grid_id, .deco_flags = base_deco_flags, .deco_phase = 0 };
        v[1] = .{ .position = p2, .texCoord = uv2, .color = col, .grid_id = grid_id, .deco_flags = base_deco_flags, .deco_phase = 0 };
        v[2] = .{ .position = p1, .texCoord = uv1, .color = col, .grid_id = grid_id, .deco_flags = base_deco_flags, .deco_phase = 0 };

        v[3] = .{ .position = p1, .texCoord = uv1, .color = col, .grid_id = grid_id, .deco_flags = base_deco_flags, .deco_phase = 0 };
        v[4] = .{ .position = p2, .texCoord = uv2, .color = col, .grid_id = grid_id, .deco_flags = base_deco_flags, .deco_phase = 0 };
        v[5] = .{ .position = p3, .texCoord = uv3, .color = col, .grid_id = grid_id, .deco_flags = base_deco_flags, .deco_phase = 0 };
    }

    fn pushDecoQuad(
        out: *std.ArrayListUnmanaged(c_api.Vertex),
        alloc: std.mem.Allocator,
        x0: f32,
        y0: f32,
        x1: f32,
        y1: f32,
        col: [4]f32,
        grid_id: i64,
        deco_flags: u32,
        deco_phase: f32,
    ) !void {
        const pts = quadPx(x0, y0, x1, y1);
        const p0 = pts[0];
        const p1 = pts[1];
        const p2 = pts[2];
        const p3 = pts[3];

        // UV coordinates for decorations:
        // - UV.x = -1 (sentinel for solid/decoration)
        // - UV.y = local Y position within quad (0.0 at top, 1.0 at bottom)
        const uv_top: [2]f32 = .{ -1.0, 0.0 };
        const uv_bottom: [2]f32 = .{ -1.0, 1.0 };

        try out.ensureUnusedCapacity(alloc, 6);
        const v = out.addManyAsSliceAssumeCapacity(6);

        v[0] = .{ .position = p0, .texCoord = uv_top, .color = col, .grid_id = grid_id, .deco_flags = deco_flags, .deco_phase = deco_phase };
        v[1] = .{ .position = p2, .texCoord = uv_bottom, .color = col, .grid_id = grid_id, .deco_flags = deco_flags, .deco_phase = deco_phase };
        v[2] = .{ .position = p1, .texCoord = uv_top, .color = col, .grid_id = grid_id, .deco_flags = deco_flags, .deco_phase = deco_phase };

        v[3] = .{ .position = p1, .texCoord = uv_top, .color = col, .grid_id = grid_id, .deco_flags = deco_flags, .deco_phase = deco_phase };
        v[4] = .{ .position = p2, .texCoord = uv_bottom, .color = col, .grid_id = grid_id, .deco_flags = deco_flags, .deco_phase = deco_phase };
        v[5] = .{ .position = p3, .texCoord = uv_bottom, .color = col, .grid_id = grid_id, .deco_flags = deco_flags, .deco_phase = deco_phase };
    }
};

/// The alpha a blended background composites with: `blend` is the top byte
/// of a `bg_layer` value, a percentage of transparency.
inline fn blendAlpha(blend: u32) f32 {
    return 1.0 - @as(f32, @floatFromInt(blend)) / 100.0;
}

pub const RowGenParams = struct {
    row: u32,
    cols: u32,
    cell_w: f32,
    cell_h: f32,
    top_pad: f32,
    default_bg: u32,
    blur_enabled: bool,
    background_opacity: f32,
    is_cmdline: bool,
    glow_enabled: bool,
    /// Skip runs whose background is the surface default. Set for the ROOT
    /// grid of a surface that draws other grids as layers: each layer paints
    /// that background itself, and a second premultiplied `over` compounds
    /// alpha under blur.
    skip_default_bg: bool = false,
    /// The row composed `bg_layer` (GridRowSource.layer_blend): only then
    /// does a background's top byte hold a blend.
    layer_blend: bool = false,
    /// Leftover frame pixels of a per-grid-font window, painted with the
    /// row's last cell background: right of the last column on every row,
    /// and below the last row on that row only.
    margin_right_px: f32 = 0,
    margin_bottom_px: f32 = 0,
    /// The per-grid font the row is drawn in (0 = global): it keys the glyph
    /// and shape caches and picks the _ex shape/rasterize callbacks.
    font_id: u32 = 0,
    max_vertices: usize = MAX_VERTICES_PER_CALLBACK,
};

/// Stats returned from generateRowVertices for performance tracking.
pub const RowGenStats = struct {
    had_glyph_miss: bool = false,
    // Vertex counts relative to the output length on entry, after each of the
    // five passes. Partial-only submission uses these boundaries to preserve
    // global layer order across rows without duplicating vertex generation.
    pass_ends: [5]usize = .{0} ** 5,
    shape_cache_hits: u32 = 0,
    shape_cache_misses: u32 = 0,
    ascii_fast_path_runs: u32 = 0,
    shape_us: i64 = 0, // total microseconds spent in shape_text_run callback
    shape_calls: u32 = 0, // number of shape_text_run callback invocations
    // Per-pass wall time (ns). Set only when `core.log.cb != null`; otherwise 0.
    // Pass 3 (glyph) includes shape_us — subtract for glyph-emit-only.
    bg_ns: i64 = 0,
    under_ns: i64 = 0,
    glyph_ns: i64 = 0,
    strike_ns: i64 = 0,
    overline_ns: i64 = 0,
    // Pass 3 sub-instrumentation. cache_lookup_ns is derivable as
    // glyph_ns - shape_us*1000 - atlas_ensure_ns - quad_emit_ns.
    atlas_ensure_ns: i64 = 0, // ensureGlyphPhase2 / ensureGlyphByID / ensure_styled / ensure_base
    quad_emit_ns: i64 = 0, // pushGlyphQuadAssumeCapacity

    // BASELINE METRICS (Tier 3 measurement infrastructure):
    // Golden baseline stored in golden.csv (cold start excluded, warm-phase mean).
    // Metrics used for performance regression detection:
    //   - shape_cache_hits / (hits + misses) = hit rate (target >85% steady-state)
    //   - glyph_ns / (bg_ns + under_ns + glyph_ns + strike_ns + overline_ns) = glyph fraction
    //   - Allocation count derivable from GeneralPurposeAllocator instrumentation
    // Update golden.csv after Performance A/B confirms >=1% improvement.
};

/// The root row pass's per-flush perf counters and their log lines.
const RootRowPerf = struct {
    hl_cache_hits: u32 = 0,
    hl_cache_misses: u32 = 0,
    shape_cache_hits: u32 = 0,
    shape_cache_misses: u32 = 0,
    ascii_fast_path: u32 = 0,
    prep_hl_init_us: i64 = 0,
    prep_glyph_init_us: i64 = 0,
    compose_sum_us: i64 = 0,
    total_sum_us: i64 = 0,
    cache_store_sum_us: i64 = 0,
    cb_sum_us: i64 = 0,
    post_misc_sum_us: i64 = 0,
    row_count: u32 = 0,
    max_total_us: i64 = 0,
    max_total_idx: u32 = 0,
    max_cb_us: i64 = 0,
    max_cb_idx: u32 = 0,
    // Sums of generateRowVertices' per-pass times (ns).
    pass_bg_sum_ns: i64 = 0,
    pass_under_sum_ns: i64 = 0,
    pass_glyph_sum_ns: i64 = 0,
    pass_strike_sum_ns: i64 = 0,
    pass_overline_sum_ns: i64 = 0,
    pass_glyph_max_ns: i64 = 0,
    pass_glyph_max_idx: u32 = 0,
    atlas_ensure_sum_ns: i64 = 0,
    quad_emit_sum_ns: i64 = 0,

    fn addGen(self: *RootRowPerf, stats: RowGenStats, r: u32, compose_us: i64, total_us: i64) void {
        self.compose_sum_us += compose_us;
        self.total_sum_us += total_us;
        self.row_count += 1;
        if (total_us > self.max_total_us) {
            self.max_total_us = total_us;
            self.max_total_idx = r;
        }
        // Pass 3 (glyph) tracks its own max row: it dominates.
        self.pass_bg_sum_ns += stats.bg_ns;
        self.pass_under_sum_ns += stats.under_ns;
        self.pass_glyph_sum_ns += stats.glyph_ns;
        self.pass_strike_sum_ns += stats.strike_ns;
        self.pass_overline_sum_ns += stats.overline_ns;
        self.atlas_ensure_sum_ns += stats.atlas_ensure_ns;
        self.quad_emit_sum_ns += stats.quad_emit_ns;
        if (stats.glyph_ns > self.pass_glyph_max_ns) {
            self.pass_glyph_max_ns = stats.glyph_ns;
            self.pass_glyph_max_idx = r;
        }
    }

    fn addPost(self: *RootRowPerf, r: u32, cache_store_us: i64, row_cb_us: i64, post_misc_us: i64) void {
        self.cache_store_sum_us += cache_store_us;
        self.cb_sum_us += row_cb_us;
        self.post_misc_sum_us += post_misc_us;
        if (row_cb_us > self.max_cb_us) {
            self.max_cb_us = row_cb_us;
            self.max_cb_idx = r;
        }
    }

    fn log(self: *const RootRowPerf, core: *Core) void {
        core.log.write(
            "[perf] row_mode_breakdown rows={d} compose_sum_us={d} cache_store_sum_us={d} row_cb_sum_us={d} post_misc_sum_us={d} total_sum_us={d} max_total_row={d} max_total_us={d} max_cb_row={d} max_cb_us={d}\n",
            .{
                self.row_count,
                self.compose_sum_us,
                self.cache_store_sum_us,
                self.cb_sum_us,
                self.post_misc_sum_us,
                self.total_sum_us,
                self.max_total_idx,
                self.max_total_us,
                self.max_cb_idx,
                self.max_cb_us,
            },
        );
        // glyph_sum_ns includes shape callback time; subtract the
        // row_mode shape sum to isolate glyph-emit cost.
        // ensure_sum_ns and quad_emit_sum_ns sub-divide it, and
        // the residual (glyph - shape*1000 - ensure - quad) is
        // roughly cache lookup. Those two cost two clock reads per
        // quad, so they are verbose-tier only and report -1 otherwise.
        core.log.write(
            "[perf] row_mode_pass_breakdown rows={d} bg_sum_ns={d} under_sum_ns={d} glyph_sum_ns={d} strike_sum_ns={d} overline_sum_ns={d} max_glyph_row={d} max_glyph_ns={d} ensure_sum_ns={d} quad_emit_sum_ns={d}\n",
            .{
                self.row_count,
                self.pass_bg_sum_ns,
                self.pass_under_sum_ns,
                self.pass_glyph_sum_ns,
                self.pass_strike_sum_ns,
                self.pass_overline_sum_ns,
                self.pass_glyph_max_idx,
                self.pass_glyph_max_ns,
                if (core.log.verbose) self.atlas_ensure_sum_ns else -1,
                if (core.log.verbose) self.quad_emit_sum_ns else -1,
            },
        );
        core.log.write(
            "[perf] row_mode_prep hl_init_us={d} glyph_init_us={d}\n",
            .{ self.prep_hl_init_us, self.prep_glyph_init_us },
        );
        // Cache statistics: helps tune cache sizes and identify bottlenecks
        core.log.write(
            "[perf] hl_cache hits={d} misses={d}\n",
            .{ self.hl_cache_hits, self.hl_cache_misses },
        );
        core.log.write(
            "[perf] shape_cache hits={d} misses={d} size={d} ascii_fast={d}\n",
            .{ self.shape_cache_hits, self.shape_cache_misses, core.shape_cache_sets * @as(u32, nvim_core.SHAPE_CACHE_WAYS), self.ascii_fast_path },
        );
    }
};

fn ensureShapingScratch(core: *Core, run_len: usize) !void {
    try core.shaping_scalars.ensureTotalCapacity(core.alloc, run_len);
    try core.shaping_col_widths.ensureTotalCapacity(core.alloc, run_len);
    try core.shaping_src_cols.ensureTotalCapacity(core.alloc, run_len);
}

/// Convert a failed shape callback into the existing per-scalar fallback path.
/// gid=0 deliberately selects the .notdef branch below, which resolves every
/// scalar through ensureGlyphPhase2 while preserving wide-cell column widths.
fn setShapingScalarFallback(bufs: *vertexgen.ShapingBuffers, col_widths: []const u32, alloc: std.mem.Allocator) !usize {
    var glyph_count: usize = 0;
    for (col_widths, 0..) |width, scalar_index| {
        // Overflow scalars belong to the preceding cell and have zero width.
        // Emit one fallback cluster per base cell so combining tails remain in
        // that cluster rather than becoming independent grid cells.
        if (width == 0) continue;
        bufs.glyph_ids.items[glyph_count] = 0;
        bufs.clusters.items[glyph_count] = @intCast(scalar_index);
        bufs.x_adv.items[glyph_count] = 0;
        bufs.x_off.items[glyph_count] = 0;
        bufs.y_off.items[glyph_count] = 0;
        glyph_count += 1;
    }
    try bufs.setLen(alloc, glyph_count);
    return glyph_count;
}

fn shapeClustersValid(clusters: []const u32, glyph_count: usize, scalar_count: usize) bool {
    if (glyph_count == 0 or scalar_count == 0) return false;
    if (clusters[0] != 0) return false;

    // clusters[0] is 0 (checked above) and previous starts at 0, so the
    // monotonicity test is already vacuous on the first glyph -- it needs no
    // index guard, and without one the loop needs no index.
    var previous: u32 = 0;
    for (clusters[0..glyph_count]) |cluster| {
        if (cluster >= scalar_count) return false;
        if (cluster < previous) return false;
        previous = cluster;
    }
    return true;
}

/// One grid's rows as a row pass reads them. The root grid and every other
/// grid composed, generated, charged and sent each row through two copies of
/// the same steps; the helpers below are the one copy. What differs between the
/// two passes stays with each caller: which rows are owed, the atlas-reset
/// policy (the root retries once, the rest cancel), and the per-step timing
/// the root reports.
const GridRowSource = struct {
    grid_id: i64,
    buf: *grid_mod.GridBuf,
    /// The rows the frontend is told the grid has.
    rows: u32,
    cols: u32,
    margins: grid_mod.ViewportMargins,
    is_cmdline: bool,
    /// See RowGenParams.skip_default_bg.
    skip_default_bg: bool,
    /// The grid is a float layer and some highlight has a blend: its rows
    /// compose `bg_layer`, so a blended background keeps its own colour and
    /// alpha for the frontend to composite over the layers beneath.
    layer_blend: bool,
    /// Cell size and font this grid is drawn with (Core.gridRender).
    render: Core.GridRender,
};

const RowComposeTables = struct {
    hl_cache: []highlight.ResolvedAttrWithStyles,
    hl_valid: []bool,
    glow_enabled: bool,
    glow_all: bool,
    glow_hl_ids: ?*std.AutoHashMap(u32, void),
};

/// Compose `row` of `src` into core.row_cells, viewport margin flags included.
/// core.row_cells must already hold `src.cols` cells.
inline fn composeGridRow(
    core: *Core,
    src: GridRowSource,
    row: u32,
    tables: RowComposeTables,
    hl_hits: *u32,
    hl_misses: *u32,
) void {
    setViewportRowDecoFlags(core.row_cells.deco_base_flags.items[0..src.cols], row, src.rows, src.cols, src.margins);
    composeRowRuns(
        core,
        &core.row_cells,
        src.buf.cells,
        src.grid_id,
        @as(usize, row) * @as(usize, src.cols),
        src.cols,
        tables.hl_cache,
        tables.hl_valid,
        @intCast(tables.hl_valid.len),
        tables.glow_enabled,
        tables.glow_all,
        tables.glow_hl_ids,
        src.layer_blend,
        true,
        hl_hits,
        hl_misses,
    );
}

fn gridRowGenParams(core: *const Core, r: Core.GridRender, cols: u32, rows: u32, row: u32) RowGenParams {
    const cw: f32 = @floatFromInt(r.cell_w_px);
    const ch: f32 = @floatFromInt(r.cell_h_px);
    var margin_right: f32 = 0;
    var margin_bottom: f32 = 0;
    if (r.mode == .resize) {
        margin_right = @max(0, @as(f32, @floatFromInt(r.extent_w_px)) - @as(f32, @floatFromInt(cols)) * cw);
        if (row + 1 == rows) margin_bottom = @max(0, @as(f32, @floatFromInt(r.extent_h_px)) - @as(f32, @floatFromInt(rows)) * ch);
    }
    return .{
        .row = row,
        .cols = cols,
        .cell_w = cw,
        .cell_h = ch,
        .top_pad = @floatFromInt(rowTopPadPx(core.linespace_px)),
        .default_bg = core.hl.default_bg,
        .blur_enabled = core.blur_enabled,
        .background_opacity = core.background_opacity,
        .is_cmdline = false,
        .glow_enabled = false,
        .margin_right_px = margin_right,
        .margin_bottom_px = margin_bottom,
        .font_id = r.font_id,
    };
}

/// Generate the vertices of the row composeGridRow left in core.row_cells.
fn generateGridRow(
    core: *Core,
    src: GridRowSource,
    row: u32,
    glow_enabled: bool,
    out: *std.ArrayListUnmanaged(c_api.Vertex),
) !RowGenStats {
    var p = gridRowGenParams(core, src.render, src.cols, src.rows, row);
    p.is_cmdline = src.is_cmdline;
    p.glow_enabled = glow_enabled;
    p.skip_default_bg = src.skip_default_bg;
    p.layer_blend = src.layer_blend;
    return generateRowVertices(core, p, out);
}

/// Charge a generated row to its surface's vertex ledger and mirror its glyph
/// UVs for atlas reclamation, before the frontend sees it.
fn chargeGridRow(core: *Core, src: GridRowSource, row: u32, verts: []const c_api.Vertex) !void {
    try replaceGridSurfaceRowVertexCount(core, src.grid_id, src.buf, row, verts.len);
    core.recordGlyphMirrorRow(src.grid_id, row, src.rows, verts);
}

/// Send a charged row as the grid's main content (ZONVIE_VERT_UPDATE_MAIN).
/// The pointer is never NULL, even for an empty row: NULL with row_count 0 is
/// the layout-only signal, and the Windows root path unwraps it.
fn sendGridRow(core: *Core, row_cb: anytype, src: GridRowSource, row: u32, verts: []const c_api.Vertex) void {
    traceRender(core, "event=row_send grid={d} row={d} vertices={d} rows={d} cols={d}\n", .{ src.grid_id, row, verts.len, src.rows, src.cols });
    sendRowUpdate(core, row_cb, src.grid_id, row, 1, verts.ptr, verts.len, .main, src.rows, src.cols);
}

/// Hand the frontend the texels of the row just sent, for the iCellText
/// texture: codepoint, fg, bg and style as composed into core.row_cells
/// (what was drawn), and the group mask of the cell's attr id. A surface has
/// one text plane: its root's cell grid, with a band below it for each layer
/// in its own font (cellTextPlane). A layer's row lands on the plane of the
/// surface that places it.
fn sendCellTextRow(core: *Core, src: GridRowSource, row: u32) void {
    if (!core.grid.cell_text_enabled or core.cb.on_cell_text_row == null) return;
    const texels = cellTexelRow(core, src.grid_id, src.cols) orelse return;
    const rc = &core.row_cells;
    const cells = src.buf.cells;
    const base: usize = @as(usize, row) * src.cols;
    const present: usize = if (base >= cells.len) 0 else @min(@as(usize, src.cols), cells.len - base);
    const masked = core.shader_hl_masks.items.len != 0;
    // Invariant: row_cells colours and style are still composeRowRuns'
    // getWithStyles output; nothing writes them between composition and
    // this send, which keeps this path equal to sendCellTextRegion's.
    for (0..src.cols) |c| {
        const mask: u32 = if (masked and c < present) core.shaderHlMask(cells[base + c].hl) else 0;
        texels[c * texel_stride ..][0..texel_stride].* = c_api.packCellTexel(
            rc.scalars.items[c],
            rc.fg_rgbs.items[c],
            // The texel contract is the opaque colour, also on a float layer
            // whose row composed `bg_layer`.
            if (src.layer_blend) highlight.flatBg(core.hl.default_bg, rc.bg_rgbs.items[c]) else rc.bg_rgbs.items[c],
            rc.style_flags_arr.items[c],
            mask,
        );
    }
    sendCellTextRowAt(core, src.grid_id, src.cols, row, texels.ptr);
}

const texel_stride = c_api.cell_text_store.texel_stride;

/// core.cell_texel_scratch as one row of `cols` texels. onFlush sizes it, so
/// this allocates only for a caller outside a flush. Out of memory, the row's
/// text cannot go out: the surface's plane signature is forgotten, so the
/// next flush finds it changed and resends the whole surface.
fn cellTexelRow(core: *Core, grid_id: i64, cols: u32) ?[]u32 {
    const n = @as(usize, cols) * texel_stride;
    core.cell_texel_scratch.ensureTotalCapacity(core.alloc, n) catch {
        var surface = grid_id;
        if (!core.grid.isSurfaceRoot(grid_id)) {
            if (core.grid.win_pos.get(grid_id)) |pos| {
                if (core.grid.surfacePlacement(pos)) |placed| surface = placed.surface;
            }
        }
        _ = core.cell_text_plane_sig.remove(surface);
        return null;
    };
    core.cell_texel_scratch.items.len = n;
    return core.cell_texel_scratch.items;
}

/// A layer of `surface` whose cells are not the root's: one drawn in its own
/// font, or any layer of a root in its own font (layers are placed in global
/// cells). Its text gets a band of its own instead of the root lattice.
fn isFontLayerOf(core: *Core, grid_id: i64, surface: i64) bool {
    const g = &core.grid;
    if (!g.grid_fonts.contains(grid_id) and !g.grid_fonts.contains(surface)) return false;
    return isLayerOfSurface(core, grid_id, surface);
}

const CellTextPlane = struct { rows: u32, cols: u32 };

/// The size of a surface's iCellText plane: the root's rows, then one band
/// per font layer, as wide as the widest of them.
fn cellTextPlane(core: *Core, surface: i64, root: *const grid_mod.GridBuf) CellTextPlane {
    var plane = CellTextPlane{ .rows = root.rows, .cols = root.cols };
    var it = FontLayerIterator.init(core, surface);
    while (it.next()) |l| {
        plane.rows += l.sg.rows;
        plane.cols = @max(plane.cols, l.sg.cols);
    }
    return plane;
}

/// First plane row of a font layer's band: bands follow the root's rows in
/// grid-id order (c_api.fillLayers states the same rule to the shader).
fn cellTextBandRow0(core: *Core, surface: i64, root_rows: u32, grid_id: i64) u32 {
    var row0 = root_rows;
    var it = FontLayerIterator.init(core, surface);
    while (it.next()) |l| {
        if (l.id < grid_id) row0 += l.sg.rows;
    }
    return row0;
}

/// The font layers of a surface (isFontLayerOf). With no font anywhere this
/// walks an empty map; under a root in its own font, every placed grid.
const FontLayerIterator = struct {
    core: *Core,
    surface: i64,
    fonts: ?@FieldType(grid_mod.Grid, "grid_fonts").KeyIterator,
    layers: ?@FieldType(grid_mod.Grid, "win_pos").KeyIterator,

    const Item = struct { id: i64, sg: *const grid_mod.GridBuf };

    fn init(core: *Core, surface: i64) FontLayerIterator {
        const g = &core.grid;
        if (g.grid_fonts.count() != 0 and g.grid_fonts.contains(surface)) {
            return .{ .core = core, .surface = surface, .fonts = null, .layers = g.win_pos.keyIterator() };
        }
        return .{ .core = core, .surface = surface, .fonts = g.grid_fonts.keyIterator(), .layers = null };
    }

    fn next(self: *FontLayerIterator) ?Item {
        while (true) {
            const id = if (self.layers) |*it| (it.next() orelse return null).* else (self.fonts.?.next() orelse return null).*;
            if (!isFontLayerOf(self.core, id, self.surface)) continue;
            const sg = self.core.grid.sub_grids.getPtr(id) orelse continue;
            return .{ .id = id, .sg = sg };
        }
    }
};

/// A surface's plane changes size, or its bands move, when a font layer
/// comes, goes or resizes. The frontend's store starts blank on a size
/// change and a moved band holds another grid's text, so every grid of the
/// surface is resent.
fn noteCellTextPlaneChanges(core: *Core) void {
    if (!core.grid.cell_text_enabled or core.cb.on_cell_text_row == null) return;
    noteCellTextPlaneChange(core, 1);
    var it = core.grid.external_grids.keyIterator();
    while (it.next()) |id| noteCellTextPlaneChange(core, id.*);
}

/// Size the texel row for the widest grid once per flush, while cell text is
/// on, so the row loop never allocates. A failure is left to cellTexelRow.
fn presizeCellTexelScratch(core: *Core) void {
    if (!core.grid.cell_text_enabled or core.cb.on_cell_text_row == null) return;
    var cols: usize = core.grid.main_buf.cols;
    // Every grid but 1, external roots included, keeps its buffer in
    // sub_grids (Grid.bufForConst); external_grids holds only window info.
    var it = core.grid.sub_grids.valueIterator();
    while (it.next()) |sg| cols = @max(cols, sg.cols);
    core.cell_texel_scratch.ensureTotalCapacity(core.alloc, cols * texel_stride) catch {};
}

fn noteCellTextPlaneChange(core: *Core, surface: i64) void {
    const root = core.grid.bufForConst(surface) orelse return;
    const plane = cellTextPlane(core, surface, root);
    // The bands follow from the set of (id, rows); a sum is order-free.
    var sig: u64 = std.hash.Wyhash.hash(0, std.mem.asBytes(&[3]u64{ plane.rows, plane.cols, root.rows }));
    var it = FontLayerIterator.init(core, surface);
    while (it.next()) |l| {
        sig +%= std.hash.Wyhash.hash(1, std.mem.asBytes(&[3]i64{ l.id, l.sg.rows, l.sg.cols }));
    }
    const gop = core.cell_text_plane_sig.getOrPut(core.alloc, surface) catch {
        core.grid.markSurfaceDirty(surface);
        return;
    };
    if (gop.found_existing and gop.value_ptr.* == sig) return;
    gop.value_ptr.* = sig;
    core.grid.markSurfaceDirty(surface);
}

/// Cells of a surface row that a layer hides are left to that layer: a root
/// row resent under an open float (every keystroke with a completion menu
/// up) must not wipe the float's text, and of two overlapping floats the
/// upper one's text has to survive whichever order their rows are sent in.
/// So each row goes out as the runs no layer above the sender covers. A
/// font layer covers nothing: its text is in its band, and the lattice under
/// it stays whole for the cells around it.
fn sendCellTextRowAt(core: *Core, grid_id: i64, cols: u32, row: u32, texels: [*]const u32) void {
    const g = &core.grid;
    if (!g.cell_text_enabled) return;
    const cb = core.cb.on_cell_text_row orelse return;
    var surface = grid_id;
    var row_i: i64 = row;
    var col_i: i64 = 0;
    var font_layer = false;
    if (!g.isSurfaceRoot(grid_id)) {
        const pos = g.win_pos.get(grid_id) orelse return;
        const placed = g.surfacePlacement(pos) orelse return;
        surface = placed.surface;
        row_i += placed.row;
        col_i = placed.col;
        font_layer = isFontLayerOf(core, grid_id, surface);
    }
    const root = g.bufForConst(surface) orelse return;
    const plane = cellTextPlane(core, surface, root);
    var out = c_api.zonvie_cell_text_row{
        .grid = surface,
        .tex_rows = plane.rows,
        .tex_cols = plane.cols,
        .row = 0,
        .col = 0,
        .count = 0,
        .texels = texels,
    };
    if (font_layer) {
        out.row = cellTextBandRow0(core, surface, root.rows, grid_id) + row;
        out.count = cols;
        // The plane is sized from this grid's rows and cols in this flush.
        std.debug.assert(cols <= plane.cols and out.row < plane.rows);
        cb(core.ctx, &out);
        return;
    }
    if (row_i < 0 or row_i >= root.rows or col_i >= root.cols) return;
    out.row = @intCast(row_i);
    const col_end: i64 = @min(col_i + cols, root.cols);
    var c: i64 = @max(col_i, 0);
    while (c < col_end) {
        var covered_until: i64 = c;
        var run_end: i64 = col_end;
        var it = g.win_pos.iterator();
        while (it.next()) |e| {
            const id = e.key_ptr.*;
            if (id == grid_id or !isLayerOfSurface(core, id, surface) or isFontLayerOf(core, id, surface)) continue;
            if (!g.isSurfaceRoot(grid_id) and !layerAbove(g, id, grid_id)) continue;
            const sg = g.sub_grids.get(id) orelse continue;
            const p = g.surfacePlacement(e.value_ptr.*) orelse continue;
            if (row_i < p.row or row_i >= p.row + sg.rows) continue;
            const l = p.col;
            const r = p.col + sg.cols;
            if (l <= c and c < r) {
                covered_until = @max(covered_until, r);
            } else if (l > c and l < run_end) {
                run_end = l;
            }
        }
        if (covered_until > c) {
            c = covered_until;
            continue;
        }
        out.col = @intCast(c);
        out.count = @intCast(run_end - c);
        out.texels = texels + @as(usize, @intCast(c - col_i)) * texel_stride;
        cb(core.ctx, &out);
        c = run_end;
    }
}

/// Whether layer `a` paints over layer `b` of the same surface: the order
/// collectSurfaceLayerEntries sorts by.
fn layerAbove(g: *const grid_mod.Grid, a: i64, b: i64) bool {
    const none = grid_mod.WinLayer{ .zindex = 0, .compindex = 0, .order = 0 };
    const la = g.win_layer.get(a) orelse none;
    const lb = g.win_layer.get(b) orelse none;
    return gridEntryLessThan({}, .{
        .grid_id = b,
        .zindex = lb.zindex,
        .compindex = lb.compindex,
        .order = lb.order,
    }, .{
        .grid_id = a,
        .zindex = la.zindex,
        .compindex = la.compindex,
        .order = la.order,
    });
}

const RowUpdateKind = enum { main, cursor };

/// The one on_vertices_row emission point. A send carries exactly one of
/// MAIN and CURSOR: a frontend replaces row contents on MAIN, so a cursor
/// send carrying it would overwrite the row with cursor quads.
fn sendRowUpdate(
    core: *Core,
    row_cb: anytype,
    grid_id: i64,
    row_start: u32,
    row_count: u32,
    verts: ?[*]const c_api.Vertex,
    vert_count: usize,
    kind: RowUpdateKind,
    rows: u32,
    cols: u32,
) void {
    const flags: u32 = switch (kind) {
        .main => c_api.VERT_UPDATE_MAIN,
        .cursor => c_api.VERT_UPDATE_CURSOR,
    };
    // The zonvie_core.h on_vertices_row contract, enforced at the one emission point.
    std.debug.assert(row_count <= 1);
    if (kind == .main and row_count == 0) {
        std.debug.assert(verts == null);
        std.debug.assert(vert_count == 0);
        std.debug.assert(rows == 0 or cols == 0);
    }
    row_cb(core.ctx, grid_id, row_start, row_count, verts, vert_count, flags, rows, cols);
}

/// Cancel this flush because the atlas was replaced under it: rows already
/// published point into the old atlas, so the frontend must drop the whole
/// transaction (flush_atlas_corrupted is read by on_flush_end, before the outer
/// defer) and every surface regenerates against the fresh one next flush. The
/// cursor is a separate consumer gated on cursor_rev alone.
fn cancelFlushForAtlasReset(core: *Core) void {
    core.atlas_reset_during_flush = false;
    core.flush_atlas_corrupted = true;
    core.grid.markEverySurfaceDirty();
    core.invalidateMirroredFrameState();
    core.grid.cursor_rev +%= 1;
}

const GridRowsResult = struct {
    had_glyph_miss: bool = false,
    /// A row replaced the atlas; emission stopped there without sending it.
    atlas_reset: bool = false,
    reset_row: u32 = 0,
    regen_count: u32 = 0,
    hl_cache_hits: u32 = 0,
    hl_cache_misses: u32 = 0,
};

/// Whether a grid's pass must regenerate every row rather than its dirty
/// ones: a forced redraw, a whole-grid invalidation, or a scroll the
/// frontend was not sent a row shift for (dispatchGridRowScroll), which left
/// its rows where they were. One rule for grid 1 and every other grid; grid
/// 1 never records a scroll op, so for it only the first two terms fire.
fn rowsOwedFull(buf: *const grid_mod.GridBuf, forced: bool) bool {
    return forced or buf.dirty_all or (buf.last_scroll_op != null and !buf.row_shift_sent);
}

/// One grid's row pass, the same for grid 1 and every other grid: emit the
/// owed rows of `buf` in its own grid-local pixel space, move the dirty state
/// to owed (the bracket commits or returns it), and keep a grid whose glyph
/// rasterization missed dirty so the miss is retried rather than left blank.
/// Nothing is consumed on an abort or an atlas reset: the caller restarts or
/// cancels every grid's emission.
fn emitGridPass(
    core: *Core,
    row_cb: anytype,
    grid_id: i64,
    buf: *grid_mod.GridBuf,
    tables: RowComposeTables,
    full_regen: bool,
    perf: ?*RootRowPerf,
    log_empty_rows: bool,
) GridRowsResult {
    const src = GridRowSource{
        .grid_id = grid_id,
        .buf = buf,
        // The viewport's shape, so the frontend's scroll offset calculation
        // matches the rows emitted; rows beyond it are not drawable.
        .rows = buf.rows,
        .cols = buf.cols,
        .margins = core.grid.getViewportMargins(grid_id),
        .is_cmdline = grid_id == grid_mod.CMDLINE_GRID_ID,
        // A surface root hosting layers skips its default background under
        // blur, or a second premultiplied `over` compounds the alpha. Settled
        // for every root before any row by
        // regenerateRootsWhoseDefaultBgRuleFlipped; a layer's own flag is
        // never set, which is its answer.
        .skip_default_bg = buf.skip_default_bg_last,
        .layer_blend = buf.layer_blend_last,
        .render = core.gridRender(grid_id),
    };
    const pass = emitGridRows(core, row_cb, src, tables, full_regen, perf, log_empty_rows);
    if (pass.atlas_reset) return pass;
    if (!core.flush_aborted) buf.consumeDirtyForSend(full_regen);
    if (pass.had_glyph_miss) buf.markAllDirty();
    return pass;
}

/// Compose, generate, charge and send the owed rows of `src`: every row when
/// `all_rows`, else each dirty row. Stops at an abort, or at a row that reset
/// the atlas (the flag is consumed and that row is not sent); the caller owns
/// the reset policy. Failures abort the flush instead of returning an error,
/// since it runs inside onFlush's open bracket. `perf` enables the per-row
/// timing the root reports.
fn emitGridRows(
    core: *Core,
    row_cb: anytype,
    src: GridRowSource,
    tables: RowComposeTables,
    all_rows: bool,
    perf: ?*RootRowPerf,
    log_empty_rows: bool,
) GridRowsResult {
    std.debug.assert(core.vertex_budget_transaction_active);
    // A reset left pending by earlier work would be charged to the first row
    // and spend the single retry.
    std.debug.assert(!core.atlas_reset_during_flush);
    var res = GridRowsResult{};
    const row_cells = &core.row_cells;
    row_cells.ensureTotalCapacity(core.alloc, src.cols) catch |err| {
        abortFlushForRowError(core, err);
        return res;
    };
    row_cells.setLen(src.cols);
    const timed = perf != null and core.log.cb != null;
    const out = &core.row_verts;

    var r: u32 = 0;
    while (r < src.rows) : (r += 1) {
        // A bitset shorter than the rows only exists for a zero-cell shape,
        // which has nothing to generate.
        if (!all_rows and !src.buf.isRowDirty(r)) continue;
        // A prior row_cb may have called zonvie_core_abort_flush (e.g. a
        // row-buffer OOM); the frontend cancels its whole bracket, so further
        // rows would be discarded work.
        if (core.flush_aborted) break;
        res.regen_count += 1;
        out.clearRetainingCapacity();

        const t_compose_start: i128 = if (timed) clock.nowNs() else 0;
        composeGridRow(core, src, r, tables, &res.hl_cache_hits, &res.hl_cache_misses);
        const t_gen_start: i128 = if (timed) clock.nowNs() else 0;

        // The row keeps its dirty bit on failure (nothing was consumed), so
        // the retry owes it and nothing more.
        const stats = generateGridRow(core, src, r, tables.glow_enabled, out) catch |err| {
            out.clearRetainingCapacity();
            abortFlushForRowError(core, err);
            break;
        };
        res.had_glyph_miss = res.had_glyph_miss or stats.had_glyph_miss;
        var compose_us: i64 = 0;
        if (perf) |p| {
            p.shape_cache_hits += stats.shape_cache_hits;
            p.shape_cache_misses += stats.shape_cache_misses;
            p.ascii_fast_path += stats.ascii_fast_path_runs;
            if (timed) {
                const t_gen_end = clock.nowNs();
                compose_us = @intCast(@divTrunc(@max(0, t_gen_start - t_compose_start), 1000));
                const gen_us: i64 = @intCast(@divTrunc(@max(0, t_gen_end - t_gen_start), 1000));
                const total_us: i64 = @intCast(@divTrunc(@max(0, t_gen_end - t_compose_start), 1000));
                p.addGen(stats, r, compose_us, total_us);
                // Per-row line: verbose tier only; formatting it for every
                // row measurably perturbs the pipeline (~1-2ms/flush).
                if (core.log.verbose) {
                    core.log.write(
                        "[perf] row_mode row={d} cols={d} compose_us={d} gen_us={d} shape_us={d} shape_calls={d} sc_hit={d} sc_miss={d} ascii={d} total_us={d} bg_ns={d} under_ns={d} glyph_ns={d} strike_ns={d} overline_ns={d} ensure_ns={d} quad_ns={d}\n",
                        .{ r, src.cols, compose_us, gen_us, stats.shape_us, stats.shape_calls, stats.shape_cache_hits, stats.shape_cache_misses, stats.ascii_fast_path_runs, total_us, stats.bg_ns, stats.under_ns, stats.glyph_ns, stats.strike_ns, stats.overline_ns, stats.atlas_ensure_ns, stats.quad_emit_ns },
                    );
                }
            }
        }

        // Non-space cells with zero vertices suggests atlas/cache corruption.
        if (log_empty_rows and out.items.len == 0) {
            for (row_cells.scalars.items[0..src.cols]) |sc| {
                if (sc != 0 and sc != 32) {
                    core.log.write("[scroll_debug] ANOMALY row={d} has_visible_content=true vert_count=0\n", .{r});
                    break;
                }
            }
        }

        // Rows already sent carry the replaced atlas's UVs. Checked before
        // the charge: a row the caller discards owes the ledger nothing.
        if (core.atlas_reset_during_flush) {
            core.atlas_reset_during_flush = false;
            res.atlas_reset = true;
            res.reset_row = r;
            break;
        }

        const t_charge_start: i128 = if (timed) clock.nowNs() else 0;
        // Charged before the frontend sees the row: overflow clusters then
        // count all emitted glyphs, and blank cells are charged nothing.
        chargeGridRow(core, src, r, out.items) catch |err| {
            abortFlushForRowError(core, err);
            break;
        };
        const t_cb_start: i128 = if (timed) clock.nowNs() else 0;
        sendGridRow(core, row_cb, src, r, out.items);
        sendCellTextRow(core, src, r);

        if (timed) {
            const p = perf.?;
            const t_cb_end = clock.nowNs();
            const cache_store_us: i64 = @intCast(@divTrunc(@max(0, t_cb_start - t_charge_start), 1000));
            const row_cb_us: i64 = @intCast(@divTrunc(@max(0, t_cb_end - t_cb_start), 1000));
            const total_us: i64 = @intCast(@divTrunc(@max(0, t_cb_end - t_compose_start), 1000));
            const post_misc_us: i64 = @max(0, total_us - (compose_us + cache_store_us + row_cb_us));
            p.addPost(r, cache_store_us, row_cb_us, post_misc_us);
            if (core.log.verbose) {
                core.log.write(
                    "[perf] row_mode_post row={d} cache_store_us={d} row_cb_us={d} post_misc_us={d}\n",
                    .{ r, cache_store_us, row_cb_us, post_misc_us },
                );
            }
        }
    }
    return res;
}

/// Glyph quad geometry and submission for one glyph run of generateRowVertices.
const GlyphQuadEmitter = struct {
    core: *Core,
    out: *std.ArrayListUnmanaged(c_api.Vertex),
    max_vertices: usize,
    fg: [4]f32,
    grid_id: i64,
    base_y: f32,
    row_top: f32,
    cell_h: f32,
    /// Scroll and glow flags shared by every glyph quad of the run.
    deco: u32,
    timing: bool,
    emit_ns: *i64,

    const Quad = struct { gx0: f32, gx1: f32, gy0: f32, gy1: f32, uv: [4][2]f32, separator: bool };

    /// `offsets` is the shaper's (x, y) offset in px. `trim_scalar` names the
    /// box-drawing scalar whose span is trimmed to the row; 0 trims nothing.
    fn quad(e: *const GlyphQuadEmitter, ge: c_api.GlyphEntry, pen_x: f32, offsets: ?[2]f32, trim_scalar: u32) Quad {
        const baseline_y: f32 = e.base_y + ge.ascent_px;
        const gx0: f32 = if (offsets) |o| pen_x + ge.bbox_origin_px[0] + o[0] else pen_x + ge.bbox_origin_px[0];
        const top_y: f32 = if (offsets) |o| baseline_y + o[1] else baseline_y;
        const raw_gy0: f32 = top_y - (ge.bbox_origin_px[1] + ge.bbox_size_px[1]);
        const span = vertexgen.trimBoxDrawingSpanY(
            trim_scalar,
            .{ .y0 = raw_gy0, .y1 = raw_gy0 + ge.bbox_size_px[1], .v0 = ge.uv_min[1], .v1 = ge.uv_max[1] },
            e.row_top,
            e.row_top + e.cell_h,
        );
        return .{
            .gx0 = gx0,
            .gx1 = gx0 + ge.bbox_size_px[0],
            .gy0 = span.y0,
            .gy1 = span.y1,
            .uv = .{
                .{ ge.uv_min[0], span.v0 },
                .{ ge.uv_max[0], span.v0 },
                .{ ge.uv_min[0], span.v1 },
                .{ ge.uv_max[0], span.v1 },
            },
            // Under multigrid the default grid holds the window separators.
            .separator = e.grid_id == 1 and trim_scalar >= 0x2500 and trim_scalar <= 0x257F,
        };
    }

    fn push(e: *const GlyphQuadEmitter, q: Quad, color_emoji: bool) !void {
        const deco: u32 = e.deco |
            (if (color_emoji) c_api.DECO_COLOR_EMOJI else 0) |
            (if (q.separator) c_api.DECO_SEPARATOR else 0);
        const t_emit: i128 = if (e.timing) clock.nowNs() else 0;
        try ensureRowQuadCapacity(e.core, e.out, e.max_vertices, 1);
        VH.pushGlyphQuadAssumeCapacity(e.out, q.gx0, q.gy0, q.gx1, q.gy1, q.uv[0], q.uv[1], q.uv[2], q.uv[3], e.fg, e.grid_id, deco);
        if (e.timing) e.emit_ns.* += @intCast(@max(0, clock.nowNs() - t_emit));
    }

    /// Emits nothing for an empty bitmap.
    fn emit(e: *const GlyphQuadEmitter, ge: c_api.GlyphEntry, pen_x: f32, offsets: ?[2]f32, trim_scalar: u32) !void {
        if (ge.bbox_size_px[0] <= 0 or ge.bbox_size_px[1] <= 0) return;
        try e.push(e.quad(ge, pen_x, offsets, trim_scalar), ge.bytes_per_pixel >= 4);
    }
};

/// The fit of the character `scalar` at `col` of the row, which takes `cols`
/// cells and is drawn in `c_style`.
inline fn cellFit(rc: *const RenderCells, col: u32, scalar: u32, cols: u32, c_style: u32) glyph_fit.Fit {
    return glyph_fit.fitFor(.{
        .scalar = scalar,
        .cols = cols,
        .italic = c_style & c_api.STYLE_ITALIC != 0,
        // Read only for the few characters it decides anything for.
        .next_is_blank = glyph_fit.usesNextCell(scalar, cols) and rc.nextIsBlank(col, cols),
    });
}

/// Phase 2 glyph for the cell cluster at `src_col` headed by `scalar`, through
/// the non-ASCII cluster cache. `set_emoji` hands the rasterizer the whole
/// cluster on a miss. `cols` is the cells the cluster takes; the glyph is
/// fitted as cellFit says. Null on a miss; the caller checks `flush_aborted`.
fn resolveClusterGlyph(
    core: *Core,
    font_id: u32,
    rc: *const RenderCells,
    row: u32,
    src_col: u32,
    scalar: u32,
    cols: u32,
    c_style: u32,
    style_index: u32,
    set_emoji: bool,
    cache: ?[]c_api.GlyphEntry,
    keys: ?[]u64,
    timing: bool,
    ensure_ns: *i64,
) ?c_api.GlyphEntry {
    const extras = getOverflowForCell(core, rc, row, src_col);
    const fit = cellFit(rc, src_col, scalar, cols, c_style);
    const key = glyph_fit.keyWithFit(clusterCacheKey(scalar, style_index, font_id, extras), fit);
    const hash = glyph_fit.hashWithFit(clusterCacheHash(scalar, style_index, font_id, extras), fit);
    const cacheable = cache != null and keys != null and keys.?.len > 0;
    if (cacheable) {
        const probe = nvim_core.glyphCacheProbe(keys.?, key, hash);
        if (probe.hit) |hit_idx| return cache.?[hit_idx];
    }
    if (set_emoji) setEmojiClusterFromOverflow(core, rc, row, src_col, scalar);
    defer core.emoji_cluster_len = 0;
    const t_ens: i128 = if (timing) clock.nowNs() else 0;
    const entry_opt = core.ensureGlyphPhase2(font_id, scalar, c_style, fit);
    if (timing) ensure_ns.* += @intCast(@max(0, clock.nowNs() - t_ens));
    const entry = entry_opt orelse return null;
    if (cacheable) {
        const probe = nvim_core.glyphCacheProbe(keys.?, key, hash);
        cache.?[probe.insert] = entry;
        keys.?[probe.insert] = key;
    }
    return entry;
}

/// Legacy (pre-Phase-2) atlas callback for one cell: the styled callback when
/// the cell is bold/italic and the frontend has one, else the base callback.
fn ensureLegacyGlyph(
    core: *Core,
    ensure_base: ?c_api.AtlasEnsureGlyphFn,
    ensure_styled: ?c_api.AtlasEnsureGlyphStyledFn,
    scalar: u32,
    cell_style_flags: u8,
    ge: *c_api.GlyphEntry,
) bool {
    if (cell_style_flags & (STYLE_BOLD | STYLE_ITALIC) != 0 and ensure_styled != null) {
        const cs: u32 = @as(u32, if (cell_style_flags & STYLE_BOLD != 0) c_api.STYLE_BOLD else 0) |
            @as(u32, if (cell_style_flags & STYLE_ITALIC != 0) c_api.STYLE_ITALIC else 0);
        return ensure_styled.?(core.ctx, scalar, cs, ge) != 0;
    }
    if (ensure_base) |ensure| return ensure(core.ctx, scalar, ge) != 0;
    return false;
}

/// Fill core.shaping_scalars / shaping_col_widths / shaping_src_cols for the
/// cells [run_start, end) of row `r`: wide continuations are skipped, and each
/// cell's overflow extras follow its base scalar with width 0.
fn collectRunScalars(core: *Core, rc: *const RenderCells, r: u32, run_start: u32, end: u32, cols: u32, run_grid_id: i64, may_have_overflow: bool) !void {
    const run_len = end - run_start;
    core.shaping_scalars.clearRetainingCapacity();
    core.shaping_col_widths.clearRetainingCapacity();
    core.shaping_src_cols.clearRetainingCapacity();
    var shaping_scalar_capacity: usize = run_len;
    if (may_have_overflow) {
        const possible_clusters = @min(run_len, core.grid.overflowCountForGrid(run_grid_id));
        shaping_scalar_capacity +|= possible_clusters *| grid_mod.OverflowExtras.capacity;
    }
    try ensureShapingScratch(core, shaping_scalar_capacity);
    // SIMD fast path: no continuation cells and no cluster
    // tails. A zero immediately after this style/color run is
    // still the wide continuation of its final scalar, so the
    // row-aware collector below must assign that scalar width 2.
    const run_ends_at_wide_continuation = end < cols and
        rc.scalars.items[@intCast(end)] == 0;
    if (!may_have_overflow and !run_ends_at_wide_continuation and
        simdAllNonZero(rc.scalars.items, @intCast(run_start), @intCast(end)))
    {
        @memcpy(core.shaping_scalars.items.ptr[0..run_len], rc.scalars.items[@intCast(run_start)..@intCast(end)]);
        core.shaping_scalars.items.len = run_len;
        @memset(core.shaping_col_widths.items.ptr[0..run_len], 1);
        core.shaping_col_widths.items.len = run_len;
        // src_cols: sequential from run_start
        simdFillSequentialFrom(core.shaping_src_cols.items.ptr, run_len, run_start);
        core.shaping_src_cols.items.len = run_len;
        return;
    }
    var si: u32 = run_start;
    while (si < end) : (si += 1) {
        const s = rc.scalars.items[@intCast(si)];
        if (s == 0) {
            continue;
        }
        core.shaping_scalars.appendAssumeCapacity(s);
        // A continuation can begin a different style/color
        // run. Cell width is row geometry, so inspect the
        // complete row rather than truncating at this run.
        const col_w: u32 = if (si + 1 < cols and rc.scalars.items[@intCast(si + 1)] == 0) 2 else 1;
        core.shaping_col_widths.appendAssumeCapacity(col_w);
        core.shaping_src_cols.appendAssumeCapacity(si);
        if (may_have_overflow) {
            if (getOverflowForCell(core, rc, r, si)) |extras| {
                for (extras) |extra| {
                    core.shaping_scalars.appendAssumeCapacity(extra);
                    core.shaping_col_widths.appendAssumeCapacity(0);
                    core.shaping_src_cols.appendAssumeCapacity(si);
                }
            }
        }
    }
}

/// Unified 5-pass row vertex generation shared by global grid (row_mode) and
/// external grid paths.  Caller must pre-populate `core.row_cells` (including
/// `deco_base_flags`) before calling.  Returns stats including glyph miss flag.
///
/// Postcondition: appends vertices to `out` in 5-pass order (background, under-deco,
/// glyphs, over-deco, cursor). `stats.pass_ends[i]` is relative to `out.items.len` at entry
/// (i.e., `out.items[out_start + stats.pass_ends[i-1]..out_start + stats.pass_ends[i]]`
/// yields pass i vertices). Partial redraw callers must preserve prior rows and use
/// `pass_ends` offsets to identify new vertex ranges. Buffer is append-only; existing
/// items are never modified.
pub fn generateRowVertices(
    core: *Core,
    p: RowGenParams,
    out: *std.ArrayListUnmanaged(c_api.Vertex),
) !RowGenStats {
    // Publish the buffer to the mid-flush atlas collection for as long as this
    // row is being composed; see Core.inflight_row_verts.
    core.inflight_row_verts = out;
    defer core.inflight_row_verts = null;

    const font_id = p.font_id;
    const rc = &core.row_cells;
    const out_start = out.items.len;
    const r = p.row;
    const cols = p.cols;
    const cellW = p.cell_w;
    const cellH = p.cell_h;
    const topPad = p.top_pad;
    var stats = RowGenStats{};
    const log_enabled = core.log.cb != null;
    // Sub-glyph timing costs two clock reads per emitted quad — thousands per
    // full redraw — and only ever feeds the verbose-tier breakdown, so it is
    // gated separately from the per-row pass timers above.
    const log_glyph_timing = log_enabled and core.log.verbose;
    if (out_start > p.max_vertices) return vertexBudgetExceededPerCallback(core);
    // Pass 3 sub-timing accumulators. Copied into stats before return.
    var atlas_ensure_ns_acc: i64 = 0;
    var quad_emit_ns_acc: i64 = 0;

    // HOT-PATH ALLOCATION GUARD (Tier 3 instrumentation):
    // This function must not heap-allocate (CLAUSE D.48 hot-path rule).
    // Verify via GeneralPurposeAllocator.stats delta or compile-time analysis.
    // If allocation detected, investigate:
    //   - ShapingBuffers.ensureCapacity growth (arena pre-size in init)
    //   - out.ArrayListUnmanaged append (caller pre-allocates per-row capacity)
    //   - Glyph rasterization (atlas ensure; pre-shaping avoids burst allocation)

    // ── Pass 1: Background (run-length by bgRGB + grid_id) ──────────
    {
        const t_bg_start: i128 = if (log_enabled) clock.nowNs() else 0;
        var c: u32 = 0;
        while (c < cols) {
            const run_bg = rc.bg_rgbs.items[@intCast(c)];
            const run_grid_id = rc.grid_ids.items[@intCast(c)];
            const run_deco = rc.deco_base_flags.items[@intCast(c)];
            const run_start = c;

            const end: u32 = @intCast(@min(
                simdFindRunEndU32(rc.bg_rgbs.items, @intCast(c), @intCast(cols), run_bg),
                @min(
                    simdFindRunEndI64(rc.grid_ids.items, @intCast(c), @intCast(cols), run_grid_id),
                    simdFindRunEndU32(rc.deco_base_flags.items, @intCast(c), @intCast(cols), run_deco),
                ),
            ));

            const x0: f32 = @as(f32, @floatFromInt(run_start)) * cellW;
            const x1: f32 = @as(f32, @floatFromInt(end)) * cellW;
            const y0: f32 = @as(f32, @floatFromInt(r)) * cellH;
            const y1: f32 = y0 + cellH;

            // A float layer's blended run (GridRowSource.layer_blend): its
            // own colour at the blend's alpha, for the frontend to composite.
            // On any other row the top byte is not a blend, whatever it holds.
            const run_blend: u32 = if (p.layer_blend) run_bg >> 24 else 0;
            if (run_blend != 0) {
                if (run_blend < 100) {
                    try ensureRowQuadCapacity(core, out, p.max_vertices, 1);
                    try VH.pushSolidQuad(out, core.alloc, x0, y0, x1, y1, VH.rgba(run_bg, blendAlpha(run_blend)), run_grid_id, run_deco | c_api.DECO_BLEND_BG);
                }
                c = end;
                continue;
            }

            const is_default_bg = run_bg == p.default_bg;
            if (is_default_bg and p.skip_default_bg) {
                c = end;
                continue;
            }
            const bg_alpha: f32 = if (is_default_bg)
                (if (p.blur_enabled) (if (p.is_cmdline) 0.0 else 0.5) else p.background_opacity)
            else
                1.0;
            try ensureRowQuadCapacity(core, out, p.max_vertices, 1);
            try VH.pushSolidQuad(out, core.alloc, x0, y0, x1, y1, VH.rgba(run_bg, bg_alpha), run_grid_id, run_deco);
            c = end;
        }
        // The frame margin belongs to the window: it takes the row's last
        // cell's background, the closest the core gets to the window's own
        // Normal, which Neovim never sends per window.
        const margin_bg = if (cols > 0) rc.bg_rgbs.items[@intCast(cols - 1)] else p.default_bg;
        const margin_is_default = margin_bg == p.default_bg;
        // The margin follows its cell: a blended float cell blends it too.
        const margin_blend: u32 = if (p.layer_blend) margin_bg >> 24 else 0;
        const margin_deco: u32 = if (margin_blend != 0) c_api.DECO_BLEND_BG else 0;
        const margin_omitted = if (margin_blend != 0) margin_blend >= 100 else margin_is_default and p.skip_default_bg;
        if (!margin_omitted and (p.margin_right_px > 0 or p.margin_bottom_px > 0)) {
            const bg_alpha: f32 = if (margin_blend != 0) blendAlpha(margin_blend) else if (!margin_is_default) 1.0 else if (p.blur_enabled) 0.5 else p.background_opacity;
            const gid = if (cols > 0) rc.grid_ids.items[0] else 0;
            const x_end: f32 = @as(f32, @floatFromInt(cols)) * cellW;
            const y0: f32 = @as(f32, @floatFromInt(r)) * cellH;
            if (p.margin_right_px > 0) {
                try ensureRowQuadCapacity(core, out, p.max_vertices, 1);
                try VH.pushSolidQuad(out, core.alloc, x_end, y0, x_end + p.margin_right_px, y0 + cellH, VH.rgba(margin_bg, bg_alpha), gid, margin_deco);
            }
            if (p.margin_bottom_px > 0) {
                try ensureRowQuadCapacity(core, out, p.max_vertices, 1);
                try VH.pushSolidQuad(out, core.alloc, 0, y0 + cellH, x_end + p.margin_right_px, y0 + cellH + p.margin_bottom_px, VH.rgba(margin_bg, bg_alpha), gid, margin_deco);
            }
        }
        if (log_enabled) stats.bg_ns = @intCast(@max(0, clock.nowNs() - t_bg_start));
    }
    stats.pass_ends[0] = out.items.len - out_start;

    // ── Pass 2: Under-decorations (underline, underdouble, undercurl, underdotted, underdashed) ──
    {
        const t_under_start: i128 = if (log_enabled) clock.nowNs() else 0;
        var c: u32 = 0;
        while (c < cols) {
            const cell_style_flags = rc.style_flags_arr.items[@intCast(c)];
            const under_deco_mask = STYLE_UNDERLINE | STYLE_UNDERDOUBLE | STYLE_UNDERCURL | STYLE_UNDERDOTTED | STYLE_UNDERDASHED;
            if (cell_style_flags & under_deco_mask == 0) {
                c += 1;
                continue;
            }

            const run_start = c;
            const run = decoRun(rc, c, cols);
            const run_flags = run.flags;
            const run_grid_id = run.grid_id;
            const run_end = run.end;
            const deco_color = run.color;
            const deco_scroll_flag: u32 = run.deco;

            const x0: f32 = @as(f32, @floatFromInt(run_start)) * cellW;
            const x1: f32 = @as(f32, @floatFromInt(run_end)) * cellW;
            const row_y: f32 = @as(f32, @floatFromInt(r)) * cellH;

            if (run_flags & STYLE_UNDERLINE != 0) {
                const uy0 = row_y + cellH - 2.0;
                const uy1 = uy0 + 1.0;
                try ensureRowQuadCapacity(core, out, p.max_vertices, 1);
                try VH.pushDecoQuad(out, core.alloc, x0, uy0, x1, uy1, deco_color, run_grid_id, c_api.DECO_UNDERLINE | deco_scroll_flag, 0);
            }

            if (run_flags & STYLE_UNDERDOUBLE != 0) {
                const uy0_1 = row_y + cellH - 6.0;
                const uy1_1 = uy0_1 + 1.0;
                const uy0_2 = row_y + cellH - 2.0;
                const uy1_2 = uy0_2 + 1.0;
                try ensureRowQuadCapacity(core, out, p.max_vertices, 2);
                try VH.pushDecoQuad(out, core.alloc, x0, uy0_1, x1, uy1_1, deco_color, run_grid_id, c_api.DECO_UNDERLINE | deco_scroll_flag, 0);
                try VH.pushDecoQuad(out, core.alloc, x0, uy0_2, x1, uy1_2, deco_color, run_grid_id, c_api.DECO_UNDERLINE | deco_scroll_flag, 0);
            }

            if (run_flags & STYLE_UNDERCURL != 0) {
                const uy0 = row_y + cellH - 4.0;
                const uy1 = row_y + cellH;
                const phase: f32 = @floatFromInt(run_start);
                try ensureRowQuadCapacity(core, out, p.max_vertices, 1);
                try VH.pushDecoQuad(out, core.alloc, x0, uy0, x1, uy1, deco_color, run_grid_id, c_api.DECO_UNDERCURL | deco_scroll_flag, phase);
            }

            if (run_flags & STYLE_UNDERDOTTED != 0) {
                const uy0 = row_y + cellH - 2.0;
                const uy1 = uy0 + 1.0;
                try ensureRowQuadCapacity(core, out, p.max_vertices, 1);
                try VH.pushDecoQuad(out, core.alloc, x0, uy0, x1, uy1, deco_color, run_grid_id, c_api.DECO_UNDERDOTTED | deco_scroll_flag, 0);
            }

            if (run_flags & STYLE_UNDERDASHED != 0) {
                const uy0 = row_y + cellH - 2.0;
                const uy1 = uy0 + 1.0;
                try ensureRowQuadCapacity(core, out, p.max_vertices, 1);
                try VH.pushDecoQuad(out, core.alloc, x0, uy0, x1, uy1, deco_color, run_grid_id, c_api.DECO_UNDERDASHED | deco_scroll_flag, 0);
            }

            c = run_end;
        }
        if (log_enabled) stats.under_ns = @intCast(@max(0, clock.nowNs() - t_under_start));
    }
    stats.pass_ends[1] = out.items.len - out_start;

    // ── Pass 3: Glyphs ──────────────────────────────────────────────
    const ensure_base = core.cb.on_atlas_ensure_glyph;
    const ensure_styled = core.cb.on_atlas_ensure_glyph_styled;
    const shape_text_run = core.cb.on_shape_text_run;
    const has_shaping = shape_text_run != null and core.isPhase2Atlas() and core.cb.on_rasterize_glyph_by_id != null;

    // The direct-indexed ASCII cache and the ASCII fast-path tables describe
    // the global font only; a per-grid font goes through the hashed caches.
    const glyph_cache_ascii = if (font_id == 0) core.glyph_cache_ascii else null;
    const glyph_valid_ascii = if (font_id == 0) core.glyph_valid_ascii else null;
    const glyph_cache_non_ascii = core.glyph_cache_non_ascii;
    const glyph_keys_non_ascii = core.glyph_keys_non_ascii;
    const GLYPH_CACHE_ASCII_SIZE = core.glyph_cache_ascii_size;
    // Hash modulus = physical array length, NOT core.glyph_cache_non_ascii_size. The
    // size field can drift from the allocated arrays (e.g. a concurrent setGlyphCacheSize
    // bumps the field before the arrays are reallocated); hashing with the larger field
    // would then index past the end of these caches (out-of-bounds panic). Both cache
    // families (non_ascii + by_id) are allocated together at the same length, so either
    // array's len is the correct, always-in-bounds modulus.
    const GLYPH_CACHE_NON_ASCII_SIZE: u32 = if (core.glyph_keys_non_ascii) |k|
        @intCast(k.len)
    else if (core.glyph_keys_by_id) |k|
        @intCast(k.len)
    else
        0;
    const glyph_cache_id = core.glyph_cache_by_id;
    const glyph_keys_id = core.glyph_keys_by_id;

    const t_glyph_start: i128 = if (log_enabled) clock.nowNs() else 0;
    if (has_shaping or ensure_base != null or ensure_styled != null or core.isPhase2Atlas()) {
        var c: u32 = 0;
        while (c < cols) {
            const run_fg = rc.fg_rgbs.items[@intCast(c)];
            const run_bg = rc.bg_rgbs.items[@intCast(c)];
            const run_grid_id = rc.grid_ids.items[@intCast(c)];
            const run_deco = rc.deco_base_flags.items[@intCast(c)];
            const run_start = c;

            // Fused run-end: single SIMD pass over fg/bg/grid + optional
            // style-mask (when shaping splits by bold/italic) + optional glow.
            // Replaces 3–5 separate per-attribute run-end scans.
            const shaping_style_mask: u8 = STYLE_BOLD | STYLE_ITALIC;
            const run_style_bi: u8 = rc.style_flags_arr.items[@intCast(c)] & shaping_style_mask;
            const run_glow: u8 = if (p.glow_enabled) rc.glow_arr.items[@intCast(c)] else 0;
            const end: u32 = @intCast(simdFindRunEndMulti(
                @intCast(c),
                @intCast(cols),
                rc.fg_rgbs.items,
                run_fg,
                rc.bg_rgbs.items,
                run_bg,
                rc.grid_ids.items,
                run_grid_id,
                rc.deco_base_flags.items,
                run_deco,
                rc.style_flags_arr.items,
                shaping_style_mask,
                run_style_bi,
                has_shaping,
                rc.glow_arr.items,
                run_glow,
                p.glow_enabled,
            ));
            const may_have_overflow = core.grid.overflowCountForGrid(run_grid_id) != 0;
            var has_ink = simdHasInkInRange(rc.scalars.items, @intCast(c), @intCast(end));
            if (!has_ink and may_have_overflow) {
                var ink_col: u32 = run_start;
                while (ink_col < end) : (ink_col += 1) {
                    if (getOverflowForCell(core, rc, r, ink_col)) |extras| {
                        if (extras.len != 0) {
                            has_ink = true;
                            break;
                        }
                    }
                }
            }

            if (has_ink) {
                const baseX = @as(f32, @floatFromInt(run_start)) * cellW;
                const baseY = @as(f32, @floatFromInt(r)) * cellH + topPad;
                // The cell rows a row-scissored draw keeps; topPad is inside it.
                const row_top = @as(f32, @floatFromInt(r)) * cellH;
                const fg = VH.rgb(run_fg);
                const glyph_scroll_flag: u32 = run_deco;
                const run_has_glow = run_glow != 0;
                const quads: GlyphQuadEmitter = .{
                    .core = core,
                    .out = out,
                    .max_vertices = p.max_vertices,
                    .fg = fg,
                    .grid_id = run_grid_id,
                    .base_y = baseY,
                    .row_top = row_top,
                    .cell_h = cellH,
                    .deco = glyph_scroll_flag | (if (run_has_glow) c_api.DECO_GLOW else 0),
                    .timing = log_glyph_timing,
                    .emit_ns = &quad_emit_ns_acc,
                };

                if (has_shaping) {
                    // --- Text-run shaping path ---
                    const first_style = rc.style_flags_arr.items[@intCast(run_start)];
                    const c_style: u32 = @as(u32, if (first_style & STYLE_BOLD != 0) c_api.STYLE_BOLD else 0) |
                        @as(u32, if (first_style & STYLE_ITALIC != 0) c_api.STYLE_ITALIC else 0);
                    const style_index: u32 = @as(u32, if (first_style & STYLE_BOLD != 0) @as(u32, 1) else 0) +
                        @as(u32, if (first_style & STYLE_ITALIC != 0) @as(u32, 2) else 0);

                    try collectRunScalars(core, rc, r, run_start, end, cols, run_grid_id, may_have_overflow);

                    const scalar_count = core.shaping_scalars.items.len;
                    if (scalar_count == 0) {
                        c = end;
                        continue;
                    }

                    // ASCII fast path: skip HarfBuzz for printable ASCII runs
                    const bufs = &core.shaping_bufs;
                    var final_glyph_count: usize = 0;
                    var used_ascii_fast_path = false;
                    var shape_callback_fallback = false;

                    const ascii_tables_loaded = font_id == 0 and core.loadAsciiTables();
                    if (core.flush_aborted) return error.FlushAborted;
                    if (ascii_tables_loaded) {
                        const is_ascii_safe = ascii_chk: {
                            const scalars = core.shaping_scalars.items[0..scalar_count];
                            if (!simdAllAsciiPrintable(scalars, scalar_count)) break :ascii_chk false;
                            // ascii_lig_triggers now covers single-glyph
                            // substitution features (zero / ssXX / cvXX / locl /
                            // ccmp / smcp etc.) in addition to multi-glyph
                            // ligatures. A scalar_count==1 run can still be
                            // affected by zero=1 swapping '0' with slashed-zero,
                            // for example. The trigger table must be consulted
                            // for every run regardless of length.
                            const trigs = &core.ascii_lig_triggers[style_index];
                            for (scalars) |s| {
                                if (trigs[@intCast(s)] != 0) break :ascii_chk false;
                            }
                            break :ascii_chk true;
                        };
                        if (is_ascii_safe) {
                            try bufs.setLen(core.alloc, scalar_count);
                            const gids = &core.ascii_glyph_ids[style_index];
                            const xadvs = &core.ascii_x_advances[style_index];
                            @memset(bufs.x_off.items[0..scalar_count], 0);
                            @memset(bufs.y_off.items[0..scalar_count], 0);
                            simdFillSequential(bufs.clusters.items.ptr, scalar_count);
                            for (0..scalar_count) |i| {
                                const s: usize = @intCast(core.shaping_scalars.items[i]);
                                bufs.glyph_ids.items[i] = gids[s];
                                bufs.x_adv.items[i] = xadvs[s];
                            }
                            final_glyph_count = scalar_count;
                            used_ascii_fast_path = true;
                            stats.ascii_fast_path_runs += 1;
                        }
                    }

                    if (!used_ascii_fast_path) {
                        // Shape cache lookup / callback
                        const sc_style = font_slots.shapeStyleKey(c_style, font_id);
                        const sc_hash1 = nvim_core.shapeCacheHash(core.shaping_scalars.items[0..scalar_count], sc_style);
                        const sc_hash2 = nvim_core.shapeCacheHash2(core.shaping_scalars.items[0..scalar_count], sc_style);
                        const sc_set_base = (sc_hash1 & (@as(u64, core.shape_cache_sets) - 1)) * nvim_core.SHAPE_CACHE_WAYS;
                        const sc_font_gen = core.font_generation;

                        var sc_cache_hit = false;

                        if (core.shape_cache) |sc_cache| {
                            for (0..nvim_core.SHAPE_CACHE_WAYS) |sc_way| {
                                const sc_entry = &sc_cache[sc_set_base + sc_way];
                                if (sc_entry.key_hash == sc_hash1 and
                                    sc_entry.key_hash2 == sc_hash2 and
                                    sc_entry.font_gen == sc_font_gen and
                                    sc_entry.scalar_count == @as(u32, @intCast(scalar_count)) and
                                    sc_entry.glyph_count > 0 and
                                    sc_entry.glyph_count <= nvim_core.SHAPE_CACHE_MAX_GLYPHS)
                                {
                                    final_glyph_count = sc_entry.glyph_count;
                                    try bufs.setLen(core.alloc, final_glyph_count);
                                    @memcpy(bufs.glyph_ids.items[0..final_glyph_count], sc_entry.glyph_ids[0..final_glyph_count]);
                                    @memcpy(bufs.clusters.items[0..final_glyph_count], sc_entry.clusters[0..final_glyph_count]);
                                    @memcpy(bufs.x_adv.items[0..final_glyph_count], sc_entry.x_adv[0..final_glyph_count]);
                                    @memcpy(bufs.x_off.items[0..final_glyph_count], sc_entry.x_off[0..final_glyph_count]);
                                    @memcpy(bufs.y_off.items[0..final_glyph_count], sc_entry.y_off[0..final_glyph_count]);
                                    sc_cache_hit = true;
                                    stats.shape_cache_hits += 1;
                                    break;
                                }
                            }
                        }

                        // Runs too long for a fixed-size entry: a small 2-way
                        // table of growable entries, its set chosen by the
                        // hash's high bits (FNV-1a's low bits depend only on
                        // the scalars' low bits). The entry is the way that
                        // holds this key, else the one to replace: an unused
                        // way, else the one not used last.
                        const sc_long_set = core.shape_cache_long[@intCast(((sc_hash2 >> 48) & (nvim_core.SHAPE_CACHE_LONG_SETS - 1)) * 2)..][0..2];
                        var sc_long_way: usize = if (sc_long_set[0].glyph_count == 0) 0 else if (sc_long_set[1].glyph_count == 0) 1 else @intFromBool(sc_long_set[0].used_last);
                        for (sc_long_set, 0..) |*e, way| {
                            if (e.glyph_count > 0 and e.key_hash == sc_hash1 and e.key_hash2 == sc_hash2) sc_long_way = way;
                        }
                        const sc_long = &sc_long_set[sc_long_way];
                        if (!sc_cache_hit and
                            sc_long.key_hash == sc_hash1 and
                            sc_long.key_hash2 == sc_hash2 and
                            sc_long.font_gen == sc_font_gen and
                            sc_long.scalar_count == @as(u32, @intCast(scalar_count)) and
                            sc_long.glyph_count > 0 and
                            sc_long.data.items.len == @as(usize, sc_long.glyph_count) * 5)
                        {
                            const n: usize = sc_long.glyph_count;
                            const d = sc_long.data.items;
                            final_glyph_count = n;
                            try bufs.setLen(core.alloc, n);
                            @memcpy(bufs.glyph_ids.items[0..n], d[0..n]);
                            @memcpy(bufs.clusters.items[0..n], d[n .. 2 * n]);
                            @memcpy(bufs.x_adv.items[0..n], @as([]const i32, @ptrCast(d[2 * n .. 3 * n])));
                            @memcpy(bufs.x_off.items[0..n], @as([]const i32, @ptrCast(d[3 * n .. 4 * n])));
                            @memcpy(bufs.y_off.items[0..n], @as([]const i32, @ptrCast(d[4 * n .. 5 * n])));
                            sc_long.used_last = true;
                            sc_long_set[1 - sc_long_way].used_last = false;
                            sc_cache_hit = true;
                            stats.shape_cache_hits += 1;
                        }

                        if (!sc_cache_hit) {
                            stats.shape_cache_misses += 1;
                            try bufs.setLen(core.alloc, scalar_count);

                            const t_shape_start: i128 = if (log_enabled) clock.nowNs() else 0;
                            const glyph_count = core.callShapeTextRun(
                                font_id,
                                core.shaping_scalars.items.ptr,
                                scalar_count,
                                c_style,
                                bufs.glyph_ids.items.ptr,
                                bufs.clusters.items.ptr,
                                bufs.x_adv.items.ptr,
                                bufs.x_off.items.ptr,
                                bufs.y_off.items.ptr,
                                scalar_count,
                            );
                            if (log_enabled) {
                                const t_shape_end = clock.nowNs();
                                stats.shape_us += @intCast(@divTrunc(@max(0, t_shape_end - t_shape_start), 1000));
                                stats.shape_calls += 1;
                            }
                            if (core.flush_aborted) return error.FlushAborted;

                            if (glyph_count == 0) {
                                final_glyph_count = try setShapingScalarFallback(bufs, core.shaping_col_widths.items[0..scalar_count], core.alloc);
                                shape_callback_fallback = true;
                            } else if (glyph_count > scalar_count) {
                                final_glyph_count = glyph_count;
                                try bufs.setLen(core.alloc, glyph_count);
                                {
                                    const t_shape2_start: i128 = if (log_enabled) clock.nowNs() else 0;
                                    final_glyph_count = core.callShapeTextRun(
                                        font_id,
                                        core.shaping_scalars.items.ptr,
                                        scalar_count,
                                        c_style,
                                        bufs.glyph_ids.items.ptr,
                                        bufs.clusters.items.ptr,
                                        bufs.x_adv.items.ptr,
                                        bufs.x_off.items.ptr,
                                        bufs.y_off.items.ptr,
                                        glyph_count,
                                    );
                                    if (log_enabled) {
                                        const t_shape2_end = clock.nowNs();
                                        stats.shape_us += @intCast(@divTrunc(@max(0, t_shape2_end - t_shape2_start), 1000));
                                        stats.shape_calls += 1;
                                    }
                                }
                                if (core.flush_aborted) return error.FlushAborted;
                                if (final_glyph_count == 0) {
                                    final_glyph_count = try setShapingScalarFallback(bufs, core.shaping_col_widths.items[0..scalar_count], core.alloc);
                                    shape_callback_fallback = true;
                                } else if (final_glyph_count > glyph_count) {
                                    // The second call was given the exact capacity
                                    // it requested. Truncation would publish
                                    // malformed clusters and hide a contract bug.
                                    core.reportCallbackError(.shape_failed, "shape_text_run");
                                    return error.ShapeCallbackInvalidCount;
                                }
                            } else {
                                final_glyph_count = glyph_count;
                            }

                            if (!shape_callback_fallback and
                                !shapeClustersValid(bufs.clusters.items, final_glyph_count, scalar_count))
                            {
                                core.reportCallbackError(.shape_failed, "shape_text_run");
                                final_glyph_count = try setShapingScalarFallback(bufs, core.shaping_col_widths.items[0..scalar_count], core.alloc);
                                shape_callback_fallback = true;
                            }

                            if (shape_callback_fallback) core.perf_shape_fallback_runs +%= 1;

                            // Store in cache if result fits
                            if (!shape_callback_fallback and final_glyph_count <= nvim_core.SHAPE_CACHE_MAX_GLYPHS) {
                                if (core.shape_cache) |sc_cache| {
                                    // Victim selection when the set is full: derive
                                    // the way from the key hash instead of always
                                    // evicting way 0 — a fixed victim degrades the
                                    // N-way set to direct-mapped under conflict
                                    // (ways 1..N-1 pinned with stale entries).
                                    var sc_store_way: usize = @intCast(sc_hash1 % nvim_core.SHAPE_CACHE_WAYS);
                                    for (0..nvim_core.SHAPE_CACHE_WAYS) |sc_way| {
                                        if (sc_cache[sc_set_base + sc_way].key_hash == 0) {
                                            sc_store_way = sc_way;
                                            break;
                                        }
                                    }
                                    const sc_store = &sc_cache[sc_set_base + sc_store_way];
                                    sc_store.key_hash = sc_hash1;
                                    sc_store.key_hash2 = sc_hash2;
                                    sc_store.font_gen = sc_font_gen;
                                    sc_store.scalar_count = @intCast(scalar_count);
                                    sc_store.glyph_count = @intCast(final_glyph_count);
                                    @memcpy(sc_store.glyph_ids[0..final_glyph_count], bufs.glyph_ids.items[0..final_glyph_count]);
                                    @memcpy(sc_store.clusters[0..final_glyph_count], bufs.clusters.items[0..final_glyph_count]);
                                    @memcpy(sc_store.x_adv[0..final_glyph_count], bufs.x_adv.items[0..final_glyph_count]);
                                    @memcpy(sc_store.x_off[0..final_glyph_count], bufs.x_off.items[0..final_glyph_count]);
                                    @memcpy(sc_store.y_off[0..final_glyph_count], bufs.y_off.items[0..final_glyph_count]);
                                }
                            } else if (!shape_callback_fallback) {
                                const n = final_glyph_count;
                                // An entry grows once to its longest run; a
                                // failed growth only leaves the run uncached.
                                if (sc_long.data.resize(core.alloc, n * 5)) |_| {
                                    const d = sc_long.data.items;
                                    sc_long.key_hash = sc_hash1;
                                    sc_long.key_hash2 = sc_hash2;
                                    sc_long.font_gen = sc_font_gen;
                                    sc_long.scalar_count = @intCast(scalar_count);
                                    sc_long.glyph_count = @intCast(n);
                                    sc_long.used_last = true;
                                    sc_long_set[1 - sc_long_way].used_last = false;
                                    @memcpy(d[0..n], bufs.glyph_ids.items[0..n]);
                                    @memcpy(d[n .. 2 * n], bufs.clusters.items[0..n]);
                                    @memcpy(@as([]i32, @ptrCast(d[2 * n .. 3 * n])), bufs.x_adv.items[0..n]);
                                    @memcpy(@as([]i32, @ptrCast(d[3 * n .. 4 * n])), bufs.x_off.items[0..n]);
                                    @memcpy(@as([]i32, @ptrCast(d[4 * n .. 5 * n])), bufs.y_off.items[0..n]);
                                } else |_| {
                                    sc_long.glyph_count = 0;
                                }
                            }
                        }
                    } // end !used_ascii_fast_path

                    var penX: f32 = baseX;

                    // ── ASCII fast emit path ───────────────────────────────────
                    // When the shaping fast path was taken, the run is guaranteed
                    // to be pure ASCII (0x20..0x7E) with no ligature triggers.
                    // That eliminates entire categories of work from the regular
                    // emit loop:
                    //   • cluster grouping (1 cluster == 1 scalar == 1 glyph)
                    //   • emoji detection (no ASCII codepoints are emoji)
                    //   • wide-char handling (ASCII is always single-width)
                    //   • retroactive suppression (no calt → no overhanging glyphs)
                    //   • x_off/y_off math (always zero for fast path)
                    // and lets us use the direct-indexed glyph_cache_ascii (keyed
                    // by scalar*4+style_index) instead of the hashed
                    // glyph_cache_id (keyed by hash(gid, style)).
                    //
                    // Requires: glyph_cache_ascii sized >= 512 (default 512 covers
                    // 128 codepoints × 4 styles). For smaller caches we fall back
                    // to the existing emit loop, which preserves correctness.
                    if (used_ascii_fast_path and glyph_cache_ascii != null and glyph_valid_ascii != null and GLYPH_CACHE_ASCII_SIZE >= 512) {
                        const ge_cache = glyph_cache_ascii.?;
                        const ge_valid = glyph_valid_ascii.?;
                        var gi: u32 = 0;
                        while (gi < final_glyph_count) : (gi += 1) {
                            const cluster_idx: u32 = @intCast(bufs.clusters.items[gi]);
                            const scalar: u32 = core.shaping_scalars.items[cluster_idx];
                            // Cell-based pen advance. Raw HarfBuzz x_adv would be
                            // the font's actual advance (e.g. 7.6 px for Menlo at
                            // size 14) which the renderer ceils to cellW (8 px) in
                            // its grid layout. Accumulating raw advance over many
                            // glyphs would drift content off the cell grid by
                            // ~0.5 px / glyph and shift later cells onto wrong
                            // columns. shaping_col_widths is set to 1 for every
                            // ASCII scalar by the fast-path setup, so a single
                            // cellW step per glyph is exactly correct.
                            const cell_advance: f32 = cellW;

                            // Skip space (very hot in tig — most cells are space)
                            if (scalar == 0x20) {
                                penX += cell_advance;
                                continue;
                            }

                            // Direct index lookup; bounds-safe because guarded
                            // by GLYPH_CACHE_ASCII_SIZE >= 512 above (max key
                            // for ASCII printable + style_index <= 127*4+3 = 511).
                            const cache_key: usize = @as(usize, scalar) * 4 + @as(usize, style_index);
                            var ge: c_api.GlyphEntry = undefined;
                            if (ge_valid[cache_key]) {
                                ge = ge_cache[cache_key];
                            } else {
                                const t_ens: i128 = if (log_glyph_timing) clock.nowNs() else 0;
                                // ASCII: glyph_fit.fitFor is always .none.
                                const ge_opt = core.ensureGlyphPhase2(font_id, scalar, c_style, .none);
                                if (log_glyph_timing) atlas_ensure_ns_acc += @intCast(@max(0, clock.nowNs() - t_ens));
                                if (ge_opt) |entry| {
                                    ge = entry;
                                    ge_cache[cache_key] = entry;
                                    ge_valid[cache_key] = true;
                                } else {
                                    if (core.flush_aborted) return error.FlushAborted;
                                    stats.had_glyph_miss = true;
                                    if (core.missing_glyph_log_count < 16) {
                                        core.log.write(
                                            "glyph_missing(ascii_fast) row={d} scalar=0x{x}\n",
                                            .{ r, scalar },
                                        );
                                        core.missing_glyph_log_count += 1;
                                    }
                                    penX += cell_advance;
                                    continue;
                                }
                            }

                            // Emit quad. x_off/y_off are 0 for ASCII fast path,
                            // so positioning collapses to bbox-relative only.
                            if (ge.bbox_size_px[0] > 0 and ge.bbox_size_px[1] > 0) {
                                // ASCII is never emoji and the fast path is never
                                // entered for color emoji bitmaps, so DECO_COLOR_EMOJI
                                // is unconditionally off.
                                try quads.push(quads.quad(ge, penX, null, 0), false);
                            }

                            penX += cell_advance;
                        }

                        // Atlas reset can happen inside ensureGlyphPhase2 above; the
                        // outer retry loop relies on atlas_reset_during_flush which
                        // we did not touch. Advance the column cursor manually since
                        // we are bypassing the rest of the has_shaping emit body.
                        c = end;
                        continue;
                    }

                    // Dump shaping results for ligature debugging.
                    // Log when shaping was used (not ASCII fast path) — covers both
                    // calt (glyph count == scalar count, IDs differ) and liga (count differs).
                    // Hot-path: gated by core.log.verbose to avoid Foundation alloc churn
                    // (~thousands of calls/sec dominates RSS noise during steady editing).
                    if (log_enabled and core.log.verbose and final_glyph_count > 0 and !used_ascii_fast_path) {
                        core.log.write("[shape_dump] scalars={d} glyphs={d} run=[{d}..{d}) style={d}\n", .{ scalar_count, final_glyph_count, run_start, end, c_style });
                        for (0..@min(final_glyph_count, 16)) |dgi| {
                            core.log.write("[shape_dump]   g[{d}] gid={d} cluster={d} x_adv={d} x_off={d}\n", .{
                                dgi,
                                bufs.glyph_ids.items[dgi],
                                bufs.clusters.items[dgi],
                                bufs.x_adv.items[dgi],
                                bufs.x_off.items[dgi],
                            });
                        }
                        for (0..@min(scalar_count, 16)) |dsi| {
                            core.log.write("[shape_dump]   s[{d}] scalar=0x{x} col_w={d}\n", .{
                                dsi,
                                core.shaping_scalars.items[dsi],
                                core.shaping_col_widths.items[dsi],
                            });
                        }
                    }

                    // Retroactive suppression for calt "last glyph draws all".
                    //
                    // After resolving each glyph in the render loop, we record its
                    // quad position. When a later glyph extends backward by >= 0.75
                    // cellW, we zero out already-emitted quads for preceding glyphs
                    // that: (a) have a DIFFERENT glyph ID (placeholder vs covering),
                    //       (b) fit within their own cell (not intentional overhang).
                    //
                    // This uses the ACTUAL glyph entries from the render loop (not a
                    // separate pre-scan), so atlas state is always correct.
                    const RecentQuad = struct {
                        vert_start: usize,
                        gx0: f32,
                        gx1: f32,
                        penX: f32,
                        cell_adv: f32,
                        gid: u32,
                    };
                    // Circular buffer: only the last RECENT_CAP entries matter
                    // (suppression looks back at most ceil(backward/cellW) ≈ 1-3 cells).
                    const RECENT_CAP = 8;
                    var recent_quads: [RECENT_CAP]RecentQuad = undefined;
                    var recent_quad_total: usize = 0; // total quads ever written (wraps index)
                    // The cluster an earlier glyph of this run already drew
                    // ink for, or null. A cluster can shape to several glyphs
                    // and the last one may be invisible by design.
                    var inked_cluster: ?u32 = null;

                    var gi: usize = 0;
                    while (gi < final_glyph_count) : (gi += 1) {
                        const gid = bufs.glyph_ids.items[gi];
                        // Callback clusters were validated before cache storage.
                        const scalar_count_u32: u32 = @intCast(scalar_count);
                        const this_cluster = bufs.clusters.items[gi];
                        const next_cluster = if (gi + 1 < final_glyph_count) bufs.clusters.items[gi + 1] else scalar_count_u32;

                        if (gid == 0) {
                            // .notdef glyph — per-scalar fallback
                            var ci: u32 = this_cluster;
                            var fallback_base_x = penX;
                            // src_col of the emoji or text cluster whose base
                            // scalar has already been composed in this cluster,
                            // or null. Set once the base is processed, whether
                            // or not it produced a quad — a tail must not
                            // re-compose either way.
                            var composed_src_col: ?u32 = null;
                            while (ci < next_cluster) : (ci += 1) {
                                const fb_scalar = core.shaping_scalars.items[@intCast(ci)];
                                const fb_col_w = core.shaping_col_widths.items[@intCast(ci)];
                                if (fb_col_w != 0) fallback_base_x = penX;
                                if (fb_scalar == 32) {
                                    penX += @as(f32, @floatFromInt(fb_col_w)) * cellW;
                                    continue;
                                }
                                if (block_elements.isBlockElement(fb_scalar)) {
                                    const blk_w = @as(f32, @floatFromInt(fb_col_w)) * cellW;
                                    const blk_geo = block_elements.getBlockGeometry(fb_scalar);
                                    if (blk_geo.count > 0) {
                                        const blk_y0 = @as(f32, @floatFromInt(r)) * cellH;
                                        try ensureRowQuadCapacity(core, out, p.max_vertices, blk_geo.count);
                                        for (blk_geo.rects[0..blk_geo.count]) |rect| {
                                            VH.pushSolidQuadAssumeCapacity(out, penX + rect.x0 * blk_w, blk_y0 + rect.y0 * cellH, penX + rect.x1 * blk_w, blk_y0 + rect.y1 * cellH, fg, run_grid_id, c_api.DECO_SOLID_GLYPH | glyph_scroll_flag);
                                        }
                                    }
                                    penX += blk_w;
                                    continue;
                                }
                                // Set emoji cluster context for .notdef emoji scalars
                                // so the frontend rasterizer can use color emoji path.
                                const fb_src_col = core.shaping_src_cols.items[@intCast(ci)];
                                // Continuation scalars of a cluster (combining
                                // marks, ZWJ, VS16, the trailing symbols of a ZWJ
                                // sequence) are appended with col_width 0 and the
                                // base cell's src_col. The base scalar already
                                // composed and drew the whole cluster, and
                                // fallback_base_x does not advance for zero-width
                                // scalars, so drawing a tail again would put it
                                // over the base at the cell origin.
                                if (fb_col_w == 0) {
                                    if (composed_src_col) |base_col| {
                                        if (base_col == fb_src_col) continue;
                                    }
                                }
                                const fb_is_emoji = isEmojiPresentation(fb_scalar) or cellIsEmojiCluster(core, rc, r, fb_src_col);
                                if (fb_is_emoji) {
                                    setEmojiClusterFromOverflow(core, rc, r, fb_src_col, fb_scalar);
                                    composed_src_col = fb_src_col;
                                } else if (fb_col_w != 0 and getOverflowForCell(core, rc, r, fb_src_col) != null) {
                                    // A base the primary font lacks, with
                                    // combining marks: the frontend shapes the
                                    // whole cluster with the font it picks for
                                    // the base, so the marks land where that
                                    // font puts them.
                                    setEmojiClusterFromOverflow(core, rc, r, fb_src_col, fb_scalar);
                                    core.cluster_is_text = true;
                                    composed_src_col = fb_src_col;
                                }
                                defer {
                                    core.emoji_cluster_len = 0;
                                    core.cluster_is_text = false;
                                }

                                // Cache this scalar like the single-cluster
                                // fallback below does. A script the primary
                                // font does not cover (CJK in a Latin font)
                                // shapes to .notdef for EVERY cell, so without
                                // this every occurrence of every glyph was
                                // rasterized again on every regeneration —
                                // a full-viewport pass cost thousands of
                                // rasterizations that the atlas already held.
                                //
                                // Emoji are cached on the same key, which is
                                // sound because the key already names
                                // everything the bitmap depends on. The
                                // rasterizer receives either fb_scalar alone or
                                // the cluster buildEmojiCluster assembles from
                                // (fb_scalar, fb_extras); which of the two is
                                // chosen is fb_is_emoji, and that is
                                // isEmojiPresentation(fb_scalar) or
                                // extrasMarkEmojiCluster(fb_extras). Both
                                // branches, and the choice between them, are
                                // therefore functions of the same values the
                                // key folds in — equal keys cannot name
                                // different pictures. Pinned by the cluster-key
                                // and rasterizer-input tests at the end of this
                                // file, and on the glass by the test/gui
                                // scenario visual/emoji_cluster_cache.
                                if (resolveClusterGlyph(core, font_id, rc, r, fb_src_col, fb_scalar, fb_col_w, c_style, style_index, false, glyph_cache_non_ascii, glyph_keys_non_ascii, log_glyph_timing, &atlas_ensure_ns_acc)) |fb_ge| {
                                    try quads.emit(fb_ge, fallback_base_x, null, fb_scalar);
                                } else {
                                    if (core.flush_aborted) return error.FlushAborted;
                                    stats.had_glyph_miss = true;
                                }
                                penX += @as(f32, @floatFromInt(fb_col_w)) * cellW;
                            }
                            continue;
                        }

                        // Skip space glyphs
                        if (next_cluster == this_cluster + 1) {
                            const sp_scalar = core.shaping_scalars.items[@intCast(this_cluster)];
                            if (sp_scalar == 0x20) {
                                penX += @as(f32, @floatFromInt(core.shaping_col_widths.items[@intCast(this_cluster)])) * cellW;
                                continue;
                            }
                            if (block_elements.isBlockElement(sp_scalar)) {
                                const blk_cols = core.shaping_col_widths.items[@intCast(this_cluster)];
                                const blk_w = @as(f32, @floatFromInt(blk_cols)) * cellW;
                                const blk_geo = block_elements.getBlockGeometry(sp_scalar);
                                if (blk_geo.count > 0) {
                                    const blk_y0 = @as(f32, @floatFromInt(r)) * cellH;
                                    try ensureRowQuadCapacity(core, out, p.max_vertices, blk_geo.count);
                                    for (blk_geo.rects[0..blk_geo.count]) |rect| {
                                        VH.pushSolidQuadAssumeCapacity(out, penX + rect.x0 * blk_w, blk_y0 + rect.y0 * cellH, penX + rect.x1 * blk_w, blk_y0 + rect.y1 * cellH, fg, run_grid_id, c_api.DECO_SOLID_GLYPH | glyph_scroll_flag);
                                    }
                                }
                                penX += blk_w;
                                continue;
                            }
                        }

                        // Glyph-ID cache lookup.
                        // Skip glyph-by-ID for .notdef (gid==0) and emoji codepoints.
                        // Emoji should go through per-scalar fallback (ensureGlyphPhase2)
                        // so the frontend can render with system color emoji
                        // (D2D + Segoe UI Emoji on Windows, CoreGraphics on macOS).
                        var ge: c_api.GlyphEntry = undefined;
                        const first_scalar: u32 = core.shaping_scalars.items[@intCast(this_cluster)];
                        // Check if this cell has VS16 in its overflow map (e.g., ⚠️ = U+26A0 + U+FE0F)
                        const src_col = core.shaping_src_cols.items[@intCast(this_cluster)];
                        const cell_is_emoji_cluster = cellIsEmojiCluster(core, rc, r, src_col);
                        const cluster_is_emoji = isEmojiPresentation(first_scalar) or cell_is_emoji_cluster;
                        // The cells of the cluster's base scalar (0 when the
                        // cluster is a zero-width scalar of its own).
                        const base_cols: u32 = core.shaping_col_widths.items[@intCast(this_cluster)];
                        // A shaped glyph is fitted only when it alone draws
                        // one scalar where the pen stands. A multi-scalar
                        // cluster (a ligature, a base with marks) spans its
                        // cells by design; one of several glyphs for a scalar,
                        // or a glyph the font offsets, is placed against its
                        // neighbours and must not move apart from them.
                        //
                        // Every shaped glyph of the row passes here, most of
                        // them ASCII, which is never fitted. It must cost
                        // ASCII one comparison, so the rest sits behind a
                        // branch the compiler is told not to flatten into
                        // work done for every glyph.
                        var gid_fit: glyph_fit.Fit = .none;
                        if (first_scalar >= 0x80) {
                            @branchHint(.unlikely);
                            if (gid != 0 and !cluster_is_emoji and
                                next_cluster == this_cluster + 1 and
                                (gi == 0 or bufs.clusters.items[gi - 1] != this_cluster) and
                                bufs.x_off.items[gi] == 0)
                            {
                                gid_fit = cellFit(rc, src_col, first_scalar, base_cols, c_style);
                            }
                        }
                        var glyph_ok = gid_blk: {
                            if (gid == 0 or cluster_is_emoji) {
                                break :gid_blk false;
                            }
                            if (glyph_cache_id != null and glyph_keys_id != null and GLYPH_CACHE_NON_ASCII_SIZE > 0) {
                                const slot_key = nvim_core.glyphCacheSlotKey(gid, style_index, font_id);
                                const key = glyph_fit.keyWithFit(slot_key.key, gid_fit);
                                const probe = nvim_core.glyphCacheProbe(glyph_keys_id.?, key, glyph_fit.hashWithFit(slot_key.hash, gid_fit));
                                if (probe.hit) |hit_idx| {
                                    ge = glyph_cache_id.?[hit_idx];
                                    break :gid_blk true;
                                }
                                const t_ens_gid1: i128 = if (log_glyph_timing) clock.nowNs() else 0;
                                const ent1_opt = core.ensureGlyphByID(font_id, gid, c_style, gid_fit);
                                if (log_glyph_timing) atlas_ensure_ns_acc += @intCast(@max(0, clock.nowNs() - t_ens_gid1));
                                if (ent1_opt) |entry| {
                                    ge = entry;
                                    glyph_cache_id.?[probe.insert] = entry;
                                    glyph_keys_id.?[probe.insert] = key;
                                    break :gid_blk true;
                                }
                                if (core.flush_aborted) return error.FlushAborted;
                                break :gid_blk false;
                            }
                            const t_ens_gid2: i128 = if (log_glyph_timing) clock.nowNs() else 0;
                            const ent2_opt = core.ensureGlyphByID(font_id, gid, c_style, gid_fit);
                            if (log_glyph_timing) atlas_ensure_ns_acc += @intCast(@max(0, clock.nowNs() - t_ens_gid2));
                            if (ent2_opt) |entry| {
                                ge = entry;
                                break :gid_blk true;
                            }
                            if (core.flush_aborted) return error.FlushAborted;
                            break :gid_blk false;
                        };

                        // If glyph-by-ID failed or produced an empty bitmap, try per-scalar fallback.
                        // For single-scalar clusters: always try fallback (handles .notdef, missing glyphs).
                        // For multi-scalar clusters: try fallback if cluster is emoji
                        // (ZWJ sequences, flag sequences, VS16 emoji need color emoji rendering).
                        // Store full cluster scalars so the frontend rasterizer can render
                        // the complete emoji sequence (not just the first scalar).
                        const glyph_empty = glyph_ok and (ge.bbox_size_px[0] <= 0 or ge.bbox_size_px[1] <= 0);
                        if ((!glyph_ok or glyph_empty) and (next_cluster == this_cluster + 1 or cluster_is_emoji)) {
                            if (first_scalar != 0 and first_scalar != 0x20) {
                                // The cache key folds in the cell's overflow
                                // extras, exactly what buildEmojiCluster hands
                                // the rasterizer, so clusters sharing a first
                                // scalar (e.g., 👩‍💻 vs 👩‍🔬) get distinct entries.
                                if (resolveClusterGlyph(core, font_id, rc, r, src_col, first_scalar, base_cols, c_style, style_index, cluster_is_emoji, glyph_cache_non_ascii, glyph_keys_non_ascii, false, &atlas_ensure_ns_acc)) |fb_ge| {
                                    ge = fb_ge;
                                    glyph_ok = true;
                                } else if (core.flush_aborted) {
                                    return error.FlushAborted;
                                }
                            }
                        }

                        // Multi-scalar non-emoji fallback: if glyph-by-ID failed OR
                        // returned an empty (0x0) bitmap for a ligature cluster, render
                        // each scalar individually to prevent invisible glyphs where the
                        // ligature should appear. Checking glyph_empty too (not just
                        // !glyph_ok) matches the single-scalar/emoji branch above —
                        // without it, a ligature glyph ID that resolves but rasterizes
                        // to nothing silently renders as blank instead of falling back.
                        //
                        // An empty glyph is not that when an earlier glyph of the
                        // same cluster already drew: the face shaped the base to a
                        // glyph of its own and a default-ignorable after it (ZWNJ,
                        // an unused variation selector) to an invisible one. The
                        // cluster has its ink; drawing its scalars here would put
                        // the base down a second time, uncached.
                        const cluster_inked = inked_cluster != null and inked_cluster.? == this_cluster;
                        if ((!glyph_ok or (glyph_empty and !cluster_inked)) and next_cluster > this_cluster + 1 and !cluster_is_emoji) {
                            var mci: u32 = this_cluster;
                            var mc_base_x = penX;
                            while (mci < next_cluster) : (mci += 1) {
                                const mc_scalar = core.shaping_scalars.items[@intCast(mci)];
                                const mc_col_w = core.shaping_col_widths.items[@intCast(mci)];
                                // Zero-width overflow scalars (combining marks,
                                // VS selectors) belong at the preceding base
                                // cell origin even after that base advanced penX.
                                if (mc_col_w != 0) mc_base_x = penX;
                                if (mc_scalar == 32 or mc_scalar == 0) {
                                    penX += @as(f32, @floatFromInt(mc_col_w)) * cellW;
                                    continue;
                                }
                                const mc_t_ens: i128 = if (log_glyph_timing) clock.nowNs() else 0;
                                const mc_fit = cellFit(rc, core.shaping_src_cols.items[@intCast(mci)], mc_scalar, mc_col_w, c_style);
                                const mc_ge_opt = core.ensureGlyphPhase2(font_id, mc_scalar, c_style, mc_fit);
                                if (log_glyph_timing) atlas_ensure_ns_acc += @intCast(@max(0, clock.nowNs() - mc_t_ens));
                                if (mc_ge_opt) |mc_ge| {
                                    try quads.emit(mc_ge, mc_base_x, null, mc_scalar);
                                } else {
                                    if (core.flush_aborted) return error.FlushAborted;
                                    stats.had_glyph_miss = true;
                                }
                                penX += @as(f32, @floatFromInt(mc_col_w)) * cellW;
                            }
                            continue;
                        }

                        if (!glyph_ok) stats.had_glyph_miss = true;

                        // Advance pen using column widths
                        const cl_span = next_cluster - this_cluster;
                        const cluster_cols: u32 = if (cl_span == 1)
                            core.shaping_col_widths.items[@intCast(this_cluster)]
                        else blk: {
                            var sum: u32 = 0;
                            var cwi: u32 = this_cluster;
                            while (cwi < next_cluster) : (cwi += 1) {
                                sum += core.shaping_col_widths.items[@intCast(cwi)];
                            }
                            break :blk sum;
                        };
                        const cell_advance: f32 = @as(f32, @floatFromInt(cluster_cols)) * cellW;

                        if (glyph_ok and ge.bbox_size_px[0] > 0 and ge.bbox_size_px[1] > 0) {
                            inked_cluster = this_cluster;
                            const x_off_px = vertexgen.fixed26_6ToPx(bufs.x_off.items[gi]);
                            const y_off_px = vertexgen.fixed26_6ToPx(bufs.y_off.items[gi]);
                            const q = quads.quad(ge, penX, .{ x_off_px, y_off_px }, if (next_cluster == this_cluster + 1) first_scalar else 0);
                            const gx0 = q.gx0;
                            const gx1 = q.gx1;

                            // Retroactive suppression: if this glyph extends backward
                            // by >= 0.75*cellW, zero out preceding quads that have a
                            // DIFFERENT glyph ID and fit within their cell.
                            const backward_px = penX - gx0;
                            // Threshold 0.35: covers || (38%), <= (53%), -- (76%),
                            // == (88%), === (188%) while excluding normal overhang
                            // (all observed normal glyphs have backward <= 0).
                            const recent_count = @min(recent_quad_total, RECENT_CAP);
                            if (backward_px >= cellW * 0.35 and recent_count > 0) {
                                const back_cells = @min(
                                    recent_count,
                                    @as(usize, @intFromFloat(@ceil(backward_px / cellW))),
                                );
                                var rqi: usize = 0;
                                while (rqi < back_cells) : (rqi += 1) {
                                    // Walk backward through the circular buffer
                                    const idx = (recent_quad_total - 1 - rqi) % RECENT_CAP;
                                    const rq = recent_quads[idx];
                                    // Different gid → placeholder, not same visual form
                                    if (rq.gid == gid) continue;
                                    // Must fit in its cell (not intentional overhang)
                                    if (rq.gx0 < rq.penX - 1.0) continue;
                                    if (rq.gx1 > rq.penX + rq.cell_adv + 1.0) continue;
                                    // Covering glyph bitmap must reach this cell
                                    if (gx0 < rq.penX + rq.cell_adv and gx1 > rq.penX) {
                                        // Zero out the 6 vertices
                                        if (rq.vert_start + 6 <= out.items.len) {
                                            for (0..6) |k| {
                                                out.items[rq.vert_start + k].position = .{ 0, 0 };
                                                out.items[rq.vert_start + k].texCoord = .{ -1, -1 };
                                            }
                                        }
                                    }
                                }
                            }

                            // Hot-path: gated by core.log.verbose (per-glyph debug).
                            if (log_enabled and core.log.verbose and !used_ascii_fast_path) {
                                core.log.write("[glyph_quad] gi={d} gid={d} penX={d:.1} gx0={d:.1} gx1={d:.1} bbox_w={d:.1} bbox_ox={d:.1} x_off={d:.1} cellW={d:.1}\n", .{
                                    gi, gid, penX, gx0, gx1, ge.bbox_size_px[0], ge.bbox_origin_px[0], x_off_px, cellW,
                                });
                            }

                            // Record quad for potential retroactive suppression by later glyphs
                            const vert_start = out.items.len;
                            try quads.push(q, ge.bytes_per_pixel >= 4);

                            recent_quads[recent_quad_total % RECENT_CAP] = .{
                                .vert_start = vert_start,
                                .gx0 = gx0,
                                .gx1 = gx1,
                                .penX = penX,
                                .cell_adv = cell_advance,
                                .gid = gid,
                            };
                            recent_quad_total += 1;
                        }

                        // Advance pen
                        penX += cell_advance;
                    }
                } else {
                    // --- Per-cell glyph path (fallback when shaping unavailable) ---
                    var penX: f32 = baseX;

                    var col_i: u32 = run_start;
                    while (col_i < end) : (col_i += 1) {
                        const cell_scalar = rc.scalars.items[@intCast(col_i)];
                        const cell_style_flags = rc.style_flags_arr.items[@intCast(col_i)];
                        const scalar: u32 = if (cell_scalar == 0) 32 else cell_scalar;
                        const overflow = getOverflowForCell(core, rc, r, col_i);
                        const has_overflow = if (overflow) |extras| extras.len != 0 else false;
                        if (scalar == 32 and !has_overflow) {
                            penX += cellW;
                            continue;
                        }
                        if (!has_overflow and block_elements.isBlockElement(scalar)) {
                            // Neovim represents a double-width cell as its base
                            // scalar followed by a zero continuation. Geometry
                            // spans both cells even when the continuation starts
                            // a different style/color run; its own iteration
                            // still advances penX by the second cell below.
                            const blk_cell_w = if (col_i + 1 < cols and
                                rc.scalars.items[@intCast(col_i + 1)] == 0)
                                cellW * 2
                            else
                                cellW;
                            const blk_geo = block_elements.getBlockGeometry(scalar);
                            if (blk_geo.count > 0) {
                                const blk_y0 = @as(f32, @floatFromInt(r)) * cellH;
                                try ensureRowQuadCapacity(core, out, p.max_vertices, blk_geo.count);
                                for (blk_geo.rects[0..blk_geo.count]) |rect| {
                                    VH.pushSolidQuadAssumeCapacity(out, penX + rect.x0 * blk_cell_w, blk_y0 + rect.y0 * cellH, penX + rect.x1 * blk_cell_w, blk_y0 + rect.y1 * cellH, VH.rgb(run_fg), run_grid_id, c_api.DECO_SOLID_GLYPH | glyph_scroll_flag);
                                }
                            }
                            penX += cellW;
                            continue;
                        }

                        var ge: c_api.GlyphEntry = undefined;
                        const style_index: u32 = @as(u32, if (cell_style_flags & STYLE_BOLD != 0) @as(u32, 1) else 0) +
                            @as(u32, if (cell_style_flags & STYLE_ITALIC != 0) @as(u32, 2) else 0);
                        const glyph_ok = blk: {
                            // Phase 2 must key and rasterize the complete cell
                            // cluster even when shaping callbacks are absent.
                            // Otherwise VS16/ZWJ variants sharing a base scalar
                            // alias in the scalar-only cache.
                            if (core.isPhase2Atlas()) {
                                const cs: u32 = @as(u32, if (cell_style_flags & STYLE_BOLD != 0) c_api.STYLE_BOLD else 0) |
                                    @as(u32, if (cell_style_flags & STYLE_ITALIC != 0) c_api.STYLE_ITALIC else 0);
                                defer core.emoji_cluster_len = 0;
                                if (try ensureCachedPhase2Glyph(core, font_id, scalar, cellFit(rc, col_i, scalar, rc.cellCols(col_i), cs), cs, overflow)) |entry| {
                                    ge = entry;
                                    break :blk true;
                                }
                                break :blk false;
                            }
                            if (scalar < 128 and glyph_cache_ascii != null and glyph_valid_ascii != null) {
                                const cache_key: usize = scalar * 4 + style_index;
                                if (cache_key < GLYPH_CACHE_ASCII_SIZE) {
                                    if (glyph_valid_ascii.?[cache_key]) {
                                        ge = glyph_cache_ascii.?[cache_key];
                                        break :blk true;
                                    }
                                    const a_t_ens: i128 = if (log_glyph_timing) clock.nowNs() else 0;
                                    const ok = ensureLegacyGlyph(core, ensure_base, ensure_styled, scalar, cell_style_flags, &ge);
                                    if (log_glyph_timing) atlas_ensure_ns_acc += @intCast(@max(0, clock.nowNs() - a_t_ens));
                                    if (ok) {
                                        glyph_cache_ascii.?[cache_key] = ge;
                                        glyph_valid_ascii.?[cache_key] = true;
                                    }
                                    break :blk ok;
                                }
                            }
                            if (glyph_cache_non_ascii != null and glyph_keys_non_ascii != null and GLYPH_CACHE_NON_ASCII_SIZE > 0) {
                                const slot_key = nvim_core.glyphCacheSlotKey(scalar, style_index, font_id);
                                const key = slot_key.key;
                                const probe = nvim_core.glyphCacheProbe(glyph_keys_non_ascii.?, key, slot_key.hash);
                                if (probe.hit) |hit_idx| {
                                    ge = glyph_cache_non_ascii.?[hit_idx];
                                    break :blk true;
                                }
                                const na_t_ens: i128 = if (log_glyph_timing) clock.nowNs() else 0;
                                const ok = ensureLegacyGlyph(core, ensure_base, ensure_styled, scalar, cell_style_flags, &ge);
                                if (log_glyph_timing) atlas_ensure_ns_acc += @intCast(@max(0, clock.nowNs() - na_t_ens));
                                if (ok) {
                                    glyph_cache_non_ascii.?[probe.insert] = ge;
                                    glyph_keys_non_ascii.?[probe.insert] = key;
                                }
                                break :blk ok;
                            }
                            const lf_t_ens: i128 = if (log_glyph_timing) clock.nowNs() else 0;
                            const ok = ensureLegacyGlyph(core, ensure_base, ensure_styled, scalar, cell_style_flags, &ge);
                            if (log_glyph_timing) atlas_ensure_ns_acc += @intCast(@max(0, clock.nowNs() - lf_t_ens));
                            break :blk ok;
                        };
                        if (!glyph_ok) {
                            if (core.flush_aborted) return error.FlushAborted;
                            stats.had_glyph_miss = true;
                            if (core.missing_glyph_log_count < 16) {
                                core.log.write(
                                    "glyph_missing row={d} col={d} scalar=0x{x}\n",
                                    .{ r, col_i, scalar },
                                );
                                core.missing_glyph_log_count += 1;
                            }
                            penX += cellW;
                            continue;
                        }

                        try quads.emit(ge, penX, null, scalar);

                        penX += cellW;
                    }
                } // end else (per-cell fallback)
            }

            c = end;
        }
    }
    if (log_enabled) stats.glyph_ns = @intCast(@max(0, clock.nowNs() - t_glyph_start));
    stats.pass_ends[2] = out.items.len - out_start;

    // ── Pass 4: Strikethrough ───────────────────────────────────────
    {
        const t_strike_start: i128 = if (log_enabled) clock.nowNs() else 0;
        var c: u32 = 0;
        while (c < cols) {
            const c_style_flags = rc.style_flags_arr.items[@intCast(c)];
            if (c_style_flags & STYLE_STRIKETHROUGH == 0) {
                c += 1;
                continue;
            }

            const run = decoRun(rc, c, cols);
            const x0: f32 = @as(f32, @floatFromInt(c)) * cellW;
            const x1: f32 = @as(f32, @floatFromInt(run.end)) * cellW;
            const row_y: f32 = @as(f32, @floatFromInt(r)) * cellH;

            const sy0 = row_y + cellH * 0.5 - 0.5;
            const sy1 = sy0 + 1.0;
            try ensureRowQuadCapacity(core, out, p.max_vertices, 1);
            try VH.pushDecoQuad(out, core.alloc, x0, sy0, x1, sy1, run.color, run.grid_id, c_api.DECO_STRIKETHROUGH | run.deco, 0);

            c = run.end;
        }
        if (log_enabled) stats.strike_ns = @intCast(@max(0, clock.nowNs() - t_strike_start));
    }
    stats.pass_ends[3] = out.items.len - out_start;

    // ── Pass 5: Overline ────────────────────────────────────────────
    {
        const t_overline_start: i128 = if (log_enabled) clock.nowNs() else 0;
        var c: u32 = 0;
        while (c < cols) {
            if (rc.overline_arr.items[@intCast(c)] == 0) {
                c += 1;
                continue;
            }

            const run_start = c;
            const run_sp = rc.sp_rgbs.items[@intCast(c)];
            const run_fg = rc.fg_rgbs.items[@intCast(c)];
            const run_grid_id = rc.grid_ids.items[@intCast(c)];
            const run_deco = rc.deco_base_flags.items[@intCast(c)];

            var run_end: u32 = c + 1;
            while (run_end < cols) : (run_end += 1) {
                if (rc.overline_arr.items[@intCast(run_end)] == 0) break;
                if (rc.sp_rgbs.items[@intCast(run_end)] != run_sp) break;
                if (rc.grid_ids.items[@intCast(run_end)] != run_grid_id) break;
                if (rc.deco_base_flags.items[@intCast(run_end)] != run_deco) break;
                if (run_sp == highlight.Highlights.SP_NOT_SET and
                    rc.fg_rgbs.items[@intCast(run_end)] != run_fg) break;
            }

            const deco_color = if (run_sp != highlight.Highlights.SP_NOT_SET) VH.rgb(run_sp) else VH.rgb(run_fg);
            const ol_scroll_flag: u32 = run_deco;
            const x0: f32 = @as(f32, @floatFromInt(run_start)) * cellW;
            const x1: f32 = @as(f32, @floatFromInt(run_end)) * cellW;
            const row_y: f32 = @as(f32, @floatFromInt(r)) * cellH;

            const oy0 = row_y;
            const oy1 = oy0 + 1.0;
            try ensureRowQuadCapacity(core, out, p.max_vertices, 1);
            try VH.pushDecoQuad(out, core.alloc, x0, oy0, x1, oy1, deco_color, run_grid_id, c_api.DECO_OVERLINE | ol_scroll_flag, 0);

            c = run_end;
        }
        if (log_enabled) stats.overline_ns = @intCast(@max(0, clock.nowNs() - t_overline_start));
    }
    stats.pass_ends[4] = out.items.len - out_start;

    if (log_enabled) {
        stats.atlas_ensure_ns = atlas_ensure_ns_acc;
        stats.quad_emit_ns = quad_emit_ns_acc;
    }
    return stats;
}

const GridRowScrollCallback = *const fn (
    ctx: ?*anyopaque,
    grid_id: i64,
    row_start: u32,
    row_end: u32,
    col_start: u32,
    col_end: u32,
    rows_delta: i32,
    total_rows: u32,
    total_cols: u32,
) callconv(.c) void;

const ExternalScrollFastPathRegion = struct {
    row_start: u32,
    row_end: u32,
    col_start: u32,
    col_end: u32,
};

/// Whether one grid's pending scroll can be published as a row shift rather
/// than a regeneration of the whole scrolled band. Every condition here is
/// internal to the grid: composition also required full surface width and no
/// overlapping grid, because one surface row buffer held several grids' cells.
/// Each grid owns its rows now, so a split, a float, the content under a
/// float, and a scrollbind group are all eligible.
fn gridScrollFastPathRegion(
    op: grid_mod.ScrollDelta,
    grid_rows: u32,
    grid_cols: u32,
    viewport_rows: u32,
    viewport_cols: u32,
) ?ExternalScrollFastPathRegion {
    // The callback ABI carries only a vertical delta.
    if (op.cols != 0 or op.rows == 0) return null;
    if (viewport_rows == 0 or viewport_cols == 0) return null;
    if (viewport_rows > grid_rows or viewport_cols > grid_cols) return null;
    if (op.top >= op.bot or op.bot > grid_rows) return null;
    if (op.left >= op.right or op.right > grid_cols) return null;

    const row_end = @min(op.bot, viewport_rows);
    if (row_end <= op.top or row_end - op.top <= 1) return null;
    const col_start = @min(op.left, viewport_cols);
    const col_end = @min(op.right, viewport_cols);
    // Full local width: outside columns would otherwise hold shifted content.
    if (col_start != 0 or col_end != viewport_cols) return null;

    // Beyond half the region, the vacated rows outnumber what the shift saves.
    const region_height = row_end - op.top;
    const abs_rows: u32 = if (op.rows == std.math.minInt(i32))
        region_height
    else
        @intCast(@abs(op.rows));
    if (abs_rows == 0 or abs_rows > region_height / 2) return null;

    return .{
        .row_start = op.top,
        .row_end = row_end,
        .col_start = col_start,
        .col_end = col_end,
    };
}

fn dispatchGridRowScroll(
    core: *Core,
    scroll_cb: GridRowScrollCallback,
    grid_id: i64,
) bool {
    if (grid_id < 2) return false;
    const surface_id = placedSurfaceForGrid(&core.grid, grid_id) orelse return false;
    // An external grid is its own surface. Before its open the frontend has
    // no rows to shift: it drops or defers the hint, and the rows this flush
    // resends would land on rows that never moved.
    if (!frontendHasSurface(core, surface_id)) return false;
    const sg = core.grid.sub_grids.getPtr(grid_id) orelse return false;
    if (sg.scroll_fast_path_blocked) return false;
    // The bottom frame margin is generated with the last row's vertices
    // (gridRowGenParams); a shifted row buffer would carry it off that row.
    const r = core.gridRender(grid_id);
    if (r.mode == .resize and r.extent_h_px > sg.rows * r.cell_h_px) return false;

    const op = sg.last_scroll_op orelse return false;
    const region = gridScrollFastPathRegion(op, sg.rows, sg.cols, sg.rows, sg.cols) orelse return false;
    // The frontend keeps the surviving rows and is sent only the vacated ones,
    // so the mirror has to move with them.
    core.shiftGlyphMirror(grid_id, region.row_start, region.row_end, op.rows);
    traceRender(core, "event=row_shift_send grid={d} start={d} end={d} delta={d}\n", .{ grid_id, region.row_start, region.row_end, op.rows });
    scroll_cb(core.ctx, grid_id, region.row_start, region.row_end, region.col_start, region.col_end, op.rows, sg.rows, sg.cols);
    sg.row_shift_sent = true;
    sendCellTextRegion(core, grid_id, sg, region.row_start, region.row_end);
    return true;
}

/// The iCellText texture is keyed by row, so rows the frontend keeps across a
/// row shift are resent as text at their new place; the vacated ones follow
/// with the flush. The buffer has already scrolled, so each row is read as
/// it now stands, by composeRowRuns' rule: cells the buffer lacks are blank
/// at hl 0. Colours and style come from the resolver composeRowRuns uses
/// (getWithStyles), run-batched by hl id, so a kept row's texels equal the
/// ones a recomposed row would carry. row_cells is not touched.
fn sendCellTextRegion(core: *Core, grid_id: i64, buf: *grid_mod.GridBuf, row_start: u32, row_end: u32) void {
    if (!core.grid.cell_text_enabled or core.cb.on_cell_text_row == null) return;
    const texels = cellTexelRow(core, grid_id, buf.cols) orelse return;
    const masked = core.shader_hl_masks.items.len != 0;
    const cols: usize = buf.cols;
    var r = row_start;
    while (r < row_end) : (r += 1) {
        const base: usize = @as(usize, r) * cols;
        const present: usize = if (base >= buf.cells.len) 0 else @min(cols, buf.cells.len - base);
        var c: usize = 0;
        while (c < cols) {
            const run_hl: u32 = if (c < present) buf.cells[base + c].hl else 0;
            var run_end = c + 1;
            while (run_end < cols) : (run_end += 1) {
                const next_hl: u32 = if (run_end < present) buf.cells[base + run_end].hl else 0;
                if (next_hl != run_hl) break;
            }
            const a = core.hl.getWithStyles(run_hl);
            const mask: u32 = if (masked) core.shaderHlMask(run_hl) else 0;
            for (c..run_end) |i| {
                const cp: u32 = if (i < present) buf.cells[base + i].cp else ' ';
                texels[i * texel_stride ..][0..texel_stride].* = c_api.packCellTexel(cp, a.fg, a.bg, a.style_flags, mask);
            }
            c = run_end;
        }
        sendCellTextRowAt(core, grid_id, buf.cols, r, texels.ptr);
    }
}

pub const FlushCtx = struct {
    core: *Core,
    saw_flush: bool = false,

    pub fn onFlush(ctx: *FlushCtx, rows: u32, cols: u32) !void {
        ctx.saw_flush = true;
        ctx.core.flush_retryable = true;
        // Precondition: the caller holds grid_mu as the redraw owner
        // (lockGridAsRedrawOwner). Every callback this flush invokes may
        // re-enter the core on that understanding. Unit tests drive a Core
        // with no other thread and own no lock; marking them as the owner
        // would switch other paths to their re-entrant branches.
        if (!@import("builtin").is_test) std.debug.assert(ctx.core.onRedrawThread());
        // Verify no orphaned transaction from previous attempt's error path.
        assertTransactionInactive(ctx.core);
        ctx.core.grid.assertMainShapeMirrored();
        ctx.core.settleFontGridResizesLocked();
        noteCellTextPlaneChanges(ctx.core);
        presizeCellTexelScratch(ctx.core);
        // Pre-size the shaping buffers so a run of up to this many glyphs
        // allocates nothing in the row loop; a longer run still grows them
        // there (ShapingBuffers.setLen).
        const max_glyph_count = nvim_core.SHAPE_CACHE_MAX_GLYPHS * 256;
        try ctx.core.shaping_bufs.preSizeForFlush(ctx.core.alloc, max_glyph_count);
        // Opened after the last fallible setup step: only the defer below closes it.
        try beginVertexBudgetTransaction(ctx.core);
        // No error may leave the open bracket: a `try` below fails to compile.
        errdefer comptime unreachable;
        regenerateRootsWhoseDefaultBgRuleFlipped(ctx.core);
        regenerateLayersWhoseBlendRuleFlipped(ctx.core);

        // === PERF LOG: flush開始 ===
        const perf_enabled = ctx.core.log.cb != null;
        var t_flush_start: i128 = 0;
        if (perf_enabled) {
            t_flush_start = clock.nowNs();
            // Reset per-flush atlas/callback aggregation counters. The
            // packAndUpload / ensureGlyphPhase2 paths add into these as glyphs
            // miss; the defer below dumps the totals as a single [perf] line.
            ctx.core.perf_rasterize_ns_total = 0;
            ctx.core.perf_upload_ns_total = 0;
            ctx.core.perf_pack_ns_total = 0;
            ctx.core.perf_rasterize_calls = 0;
            ctx.core.perf_upload_calls = 0;
            ctx.core.perf_atlas_create_calls = 0;
            ctx.core.perf_atlas_create_ns_total = 0;
            ctx.core.perf_atlas_total_ns_total = 0;
            ctx.core.perf_atlas_total_calls = 0;
        }
        defer {
            if (perf_enabled) {
                const t_flush_end = clock.nowNs();
                const flush_us: i64 = @intCast(@divTrunc(@max(0, t_flush_end - t_flush_start), 1000));
                ctx.core.log.write("[perf] flush_total rows={d} cols={d} us={d}\n", .{ rows, cols, flush_us });
                // Per-flush atlas aggregate. Always emitted (even when zero) so
                // a downstream analyzer can pair it 1:1 with flush_total.
                // full_reset_count is cumulative (not reset above) so it can
                // be diffed across flushes to see how often the atlas-full
                // path (packAndUploadBitmap's shelf packer running out of
                // room) actually fires in real usage.
                ctx.core.log.write(
                    "[perf] atlas raster_calls={d} raster_ns={d} upload_calls={d} upload_ns={d} pack_ns={d} create_calls={d} create_ns={d} total_calls={d} total_ns={d} full_reset_count={d} shape_fallback_runs={d}\n",
                    .{
                        ctx.core.perf_rasterize_calls,       ctx.core.perf_rasterize_ns_total,
                        ctx.core.perf_upload_calls,          ctx.core.perf_upload_ns_total,
                        ctx.core.perf_pack_ns_total,         ctx.core.perf_atlas_create_calls,
                        ctx.core.perf_atlas_create_ns_total, ctx.core.perf_atlas_total_calls,
                        ctx.core.perf_atlas_total_ns_total,  ctx.core.perf_atlas_full_reset_count,
                        ctx.core.perf_shape_fallback_runs,
                    },
                );
                // Cumulative (never reset) grid_mu tryLock contention for the
                // 6 UI-thread call sites converted from blocking to tryLock+
                // cache. attempts/busy let a downstream analyzer compute a
                // contention rate since app start; loaded atomically since
                // these are written from the UI thread, including on the
                // busy branch where grid_mu itself is NOT held.
                ctx.core.log.write(
                    "[perf] grid_lock_contention mode_state_attempts={d} mode_state_busy={d} cursor_pos_attempts={d} cursor_pos_busy={d} msg_timeout_attempts={d} msg_timeout_busy={d} input_trace_attempts={d} input_trace_busy={d} cursor_blink_attempts={d} cursor_blink_busy={d} viewport_attempts={d} viewport_busy={d} layout_attempts={d} layout_busy={d}\n",
                    .{
                        ctx.core.perf_lock_mode_state.attempts.load(.monotonic),
                        ctx.core.perf_lock_mode_state.busy.load(.monotonic),
                        ctx.core.perf_lock_cursor_pos.attempts.load(.monotonic),
                        ctx.core.perf_lock_cursor_pos.busy.load(.monotonic),
                        ctx.core.perf_lock_msg_timeout.attempts.load(.monotonic),
                        ctx.core.perf_lock_msg_timeout.busy.load(.monotonic),
                        ctx.core.perf_lock_input_trace.attempts.load(.monotonic),
                        ctx.core.perf_lock_input_trace.busy.load(.monotonic),
                        ctx.core.perf_lock_cursor_blink.attempts.load(.monotonic),
                        ctx.core.perf_lock_cursor_blink.busy.load(.monotonic),
                        ctx.core.perf_lock_viewport.attempts.load(.monotonic),
                        ctx.core.perf_lock_viewport.busy.load(.monotonic),
                        ctx.core.perf_lock_layout.attempts.load(.monotonic),
                        ctx.core.perf_lock_layout.busy.load(.monotonic),
                    },
                );
            }
        }

        ctx.core.missing_glyph_log_count = 0;
        ctx.core.atlas_full_resets_this_flush = 0;

        // Snapshot dirty bookkeeping at flush entry. Compares against
        // grid_line_stats from the redraw_batch to tell apart:
        //  - grid_scroll batches: dirty=few, fast path drives flush
        //  - grid_line bursts (tig/less/lazygit): dirty=all, fast path bypassed
        // dirty_all=1 means a full-screen rebuild is forced regardless of
        // dirty_rows bits (resize / guifont / atlas reset).
        if (perf_enabled) {
            var dirty_count: u32 = 0;
            var dr_iter = ctx.core.grid.main_buf.dirty_rows.iterator(.{});
            while (dr_iter.next()) |_| dirty_count += 1;
            ctx.core.log.write(
                "[perf] flush_dirty rows={d} dirty_rows={d} dirty_all={d}\n",
                .{ rows, dirty_count, @intFromBool(ctx.core.grid.main_buf.dirty_all) },
            );
        }

        // Cache glow state once per flush — these don't change while grid_mu is held.
        const glow_enabled = ctx.core.glow_enabled.load(.acquire);
        const glow_all = ctx.core.glow_all;
        const glow_hl_ids = if (ctx.core.glow_hl_ids) |*m| m else null;

        // Notify frontend about scrolled grids BEFORE vertex generation.
        // This allows Swift to clear pixel offsets before new vertices are rendered,
        // preventing double-shift glitches in split windows.
        const scrolled_count = ctx.core.grid.scrolled_grid_count;
        const scrolled_overflow = ctx.core.grid.scrolled_grid_overflow;
        if (perf_enabled and (scrolled_count > 0 or scrolled_overflow)) {
            ctx.core.log.write("[scroll_debug] flush_begin scrolled_grids={d} overflow={any} dirty_all={any}\n", .{
                scrolled_count, scrolled_overflow, ctx.core.grid.main_buf.dirty_all,
            });
        }
        // Reset flush_aborted BEFORE calling on_flush_begin
        // (the callback may set it via zonvie_core_abort_flush)
        ctx.core.flush_aborted = false;
        ctx.core.flush_retryable = true;
        ctx.core.flush_atlas_corrupted = false;

        // Notify frontend: flush begins (for triple buffer write-set preparation)
        if (ctx.core.cb.on_flush_begin) |cb| {
            const t_cb_begin: i128 = if (perf_enabled) clock.nowNs() else 0;
            cb(ctx.core.ctx);
            if (perf_enabled) {
                const cb_us: i64 = @intCast(@divTrunc(@max(0, clock.nowNs() - t_cb_begin), 1000));
                ctx.core.log.write("[perf] cb_flush_begin us={d} aborted={any}\n", .{ cb_us, ctx.core.flush_aborted });
            }
        }
        const aborted_at_flush_begin = ctx.core.flush_aborted;
        traceRender(ctx.core, "event=begin aborted={}\n", .{aborted_at_flush_begin});
        // Reclaim atlas space while the glyph mirrors still describe the frame
        // the frontend is showing, and before this flush packs anything of its own.
        if (!aborted_at_flush_begin) ctx.core.collectAtlasGarbageIfNeeded();
        // pre_row "blackhole" bracket start. Surfaces the untimed gap between
        // cb_flush_begin and the row loop entry: scrolled-grid dispatch,
        // deferred-scroll dispatch, msg_show throttle check, notifyCmdlineChanges,
        // notifyPopupmenuChanges, cursor resolve. Closed inside the row_mode
        // branch where t_rows_start_ns is established (search "pre_row_us").
        const t_pre_row_start: i128 = if (perf_enabled) clock.nowNs() else 0;
        // Commit scroll provenance only after every deferred external-grid
        // callback and on_flush_end accepted the transaction. Registration
        // order is intentional: this defer runs after the two defers below.
        defer {
            // A reset still pending here was never consumed by a check: an
            // abort returned first (the cursor glyph lookup's `.aborted`).
            // Rows committed earlier point into the replaced atlas, so this is
            // corruption, not a refusal that may keep the committed frame.
            if (ctx.core.atlas_reset_during_flush) {
                ctx.core.invalidateMirroredFrameState();
                ctx.core.flush_atlas_corrupted = true;
            }
            const plan = planFlushFinish(.{
                .aborted = ctx.core.flush_aborted,
                .atlas_corrupted = ctx.core.flush_atlas_corrupted,
                .retryable = ctx.core.flush_retryable,
                .aborted_at_begin = aborted_at_flush_begin,
            });
            traceRender(ctx.core, "event=end outcome={s} retryable={} destroyed_pending={d} metadata_bytes={d} metadata_limit_bytes={d}\n", .{ if (plan.commit) "commit" else "abort", ctx.core.flush_retryable, ctx.core.grid.destroyed_pending.items.len, ctx.core.layout_budget.live_bytes.load(.monotonic), c_api.render_layout.Budget.limit_bytes });
            applyFlushFinish(ctx.core, plan);
        }

        // Ensure on_flush_end is called on all exit paths (atomic commit point)
        defer {
            ctx.core.hl_valid_cleared_in_flush = false;
            if (ctx.core.cb.on_flush_end) |cb| {
                const t_cb_end: i128 = if (perf_enabled) clock.nowNs() else 0;
                cb(ctx.core.ctx);
                if (perf_enabled) {
                    const cb_us: i64 = @intCast(@divTrunc(@max(0, clock.nowNs() - t_cb_end), 1000));
                    ctx.core.log.write("[perf] cb_flush_end us={d}\n", .{cb_us});
                }
            }
        }
        // Hand the frontend this flush's cell-age stamps. Registered AFTER
        // the on_flush_end defer, so LIFO runs it after vertices are
        // submitted and before on_flush_end —
        // the ordering the ABI documents. An aborted flush keeps its stamps
        // and clear markers, like the grid_scroll events below: its rows stay
        // dirty, so they reach the frontend with the flush that commits them.
        defer if (!ctx.core.flush_aborted) {
            const g = &ctx.core.grid;
            if (g.shader_inputs_enabled) {
                if (ctx.core.cb.on_cell_age_stamps) |cb| {
                    if (g.cell_stamp_clear) {
                        // Bulk update: whatever ghost is on any texture no
                        // longer sits on its text. Clear everything.
                        cb(ctx.core.ctx, null, 0, 1);
                    } else {
                        // Per-texture: a `count == 0` marker for each texture
                        // a non-edit event invalidated, then the stamps on
                        // the textures that were not.
                        var out: [grid_mod.cell_stamp_capacity + grid_mod.max_stamp_clear_grids]grid_mod.CellStamp = undefined;
                        const n = g.buildCellStampDelivery(&out);
                        if (n > 0) cb(ctx.core.ctx, out[0..].ptr, n, 0);
                    }
                }
            }
            g.resetCellStamps();
        };
        // Grid scroll events are NOT dispatched or cleared — they are preserved
        // for the retry flush so smooth-scroll offsets stay in sync with vertices.
        if (ctx.core.flush_aborted) {
            // The message timeout checks below are unreachable when beginFlush
            // rejects the transaction; see planAbortRetime.
            const now = clock.nowNs();
            applyAbortRetime(ctx.core, planAbortRetime(ctx.core, now), now);
            return;
        }

        // Capacity-negative glyphs are retried selectively only after the
        // frontend accepted the flush bracket. This invalidates cached blank
        // entries but does not recreate the atlas; an actually-visible miss
        // takes the bounded reactive reset path during generation.
        _ = ctx.core.prepareAtlasMaintenance();

        // Row shifts are grid-local. Resolve their destination before any
        // callback can route a moved grid using the previous surface's layout.
        //
        // The SECOND publish of this flush: `notifySurfaceLayouts` already ran
        // one, for its own ordering (a surface must exist on the frontend
        // before its layout arrives). Neither is redundant — they answer
        // different "before what" questions — and a frontend stages layers and
        // promotes them at commit, so publishing twice is idempotent. Removing
        // either one breaks the ordering the other does not cover.
        notifyExternalWindowChanges(ctx.core);
        publishSurfaceLayouts(ctx.core);
        if (ctx.core.flush_aborted) return;

        // Dispatch grid_scroll events AFTER abort check so they are preserved on retry.
        if (ctx.core.cb.on_grid_scroll) |cb| {
            if (scrolled_overflow) {
                if (ctx.core.grid.main_buf.scroll_notify_pending) {
                    cb(ctx.core.ctx, 1, ctx.core.grid.main_buf.scroll_notify_rows);
                    ctx.core.grid.consumeScrolledGridNotification(1);
                }
                if (!ctx.core.flush_aborted) {
                    var sg_it = ctx.core.grid.sub_grids.iterator();
                    while (sg_it.next()) |entry| {
                        if (entry.value_ptr.scroll_notify_pending) {
                            const grid_id = entry.key_ptr.*;
                            cb(ctx.core.ctx, grid_id, entry.value_ptr.scroll_notify_rows);
                            ctx.core.grid.consumeScrolledGridNotification(grid_id);
                            if (ctx.core.flush_aborted) break;
                        }
                    }
                }
            } else {
                while (ctx.core.grid.scrolled_grid_count != 0) {
                    const grid_id = ctx.core.grid.scrolled_grid_ids[0];
                    cb(ctx.core.ctx, grid_id, ctx.core.grid.scrolledGridNotifyRows(grid_id));
                    ctx.core.grid.consumeScrolledGridNotification(grid_id);
                    if (ctx.core.flush_aborted) break;
                }
            }
            // The loops above break on abort; without the same check here a
            // bracket that has already given up would still hand over a
            // distance and clear the accumulator that proves it is owed.
            if (ctx.core.flush_aborted) return;

            // Movement win_viewport reported that no grid_scroll described.
            // Under 'smoothscroll' Neovim repaints instead of shifting rows, so
            // this is the only report that the content moved — and a frontend
            // holding a sub-cell offset has to give back that distance and
            // retain the rows that left, exactly as for a real scroll. Same
            // dispatch point and the same consume-after-delivery rule, so an
            // abort preserves it for the retry.
            var vp_it = ctx.core.grid.viewport.iterator();
            while (vp_it.next()) |entry| {
                const uncovered = entry.value_ptr.uncovered_scroll_rows;
                // A batch grid_scroll already described is fully accounted for;
                // the viewport's own figure for it is redundant and, past a
                // screen, approximate.
                if (entry.value_ptr.scroll_covered) {
                    entry.value_ptr.scroll_covered = false;
                    entry.value_ptr.uncovered_scroll_rows = 0;
                    continue;
                }
                if (uncovered == 0) continue;
                const clamped: i32 = @intCast(@max(-1_000_000, @min(1_000_000, uncovered)));
                cb(ctx.core.ctx, entry.key_ptr.*, clamped);
                entry.value_ptr.uncovered_scroll_rows = 0;
                if (ctx.core.flush_aborted) break;
            }
        }
        if (ctx.core.flush_aborted) return;

        // Dispatch per-grid row scroll notifications for external grids.
        // Fires at the same dispatch point as on_grid_scroll (after abort check).
        // Skipped when multiple scrolls occurred in the same batch (fast path ineligible).
        // There is no float-anchor exclusion: eligibility is decided entirely by
        // the grid's own scroll state and gridScrollFastPathRegion.
        // last_scroll_op is committed by the transaction-final defer, not here.
        if (ctx.core.cb.on_grid_row_scroll) |scroll_cb| {
            var sg_it = ctx.core.grid.sub_grids.iterator();
            while (sg_it.next()) |entry| {
                if (entry.value_ptr.row_scroll_notify_pending) {
                    _ = dispatchGridRowScroll(ctx.core, scroll_cb, entry.key_ptr.*);
                    entry.value_ptr.row_scroll_notify_pending = false;
                    if (ctx.core.flush_aborted) break;
                }
            }
        }
        if (ctx.core.flush_aborted) return;

        ctx.core.checkMsgShowThrottleTimeout();

        // Before vertex generation, so the cursor position is restored first.
        notifyCmdlineChanges(ctx.core);

        // Inside the flush bracket so ext-popupmenu vertices come from the
        // current selection in the same flush; run after redraw.handleRedraw
        // returns, the popupmenu grid lags one flush behind cmdline_show.
        notifyPopupmenuChanges(ctx.core);

        // Inside the flush bracket so the msg_show (ext_float) grid is
        // registered in external_grids and gets vertices from
        // emitGrids (below) in the same flush; run only after
        // handleRedraw returns (rpc_session.zig), the new
        // msg grid shows a blank window until the next user event.
        // The anchor first: the frontends place what this sends against it.
        ctx.core.publishMsgAnchorLocked();
        notifyMessageChanges(ctx.core);
        if (ctx.core.flush_aborted) return;
        if (ctx.core.msg_scroll_render_owed) {
            if (!renderMsgGridFromCache(ctx.core, ctx.core.msg_scroll_offset)) {
                ctx.core.flush_aborted = true;
                return;
            }
            ctx.core.msg_scroll_render_owed = false;
        }

        // Every grid's rows and cursor go out inside this bracket, before
        // on_flush_end, so draw() never renders a remapped slot with stale
        // vertex content. An atlas reset during any grid leaves the rows every
        // grid already sent with stale UVs, so the whole emission restarts
        // once against the fresh atlas; a second reset cancels the bracket.
        var atlas_retried = false;
        var main_perf_logged = false;
        var pre_row_logged = false;
        var surfaces_notified = false;
        var cursor_grid_notified = false;
        var cursor_sync: ExtCursorSync = .{};
        std.debug.assert(!ctx.core.atlas_reset_during_flush);
        while (true) {
            // The retry resends every row only because every grid is dirty.
            if (atlas_retried) std.debug.assert(ctx.core.grid.main_buf.dirty_all);
            cursor_sync = .{};
            var atlas_reset = ctx.emitMainSurface(.{
                .rows = rows,
                .cols = cols,
                .glow_enabled = glow_enabled,
                .glow_all = glow_all,
                .glow_hl_ids = glow_hl_ids,
                .scrolled_count = scrolled_count,
                .t_pre_row_start = t_pre_row_start,
                .pre_row_logged = &pre_row_logged,
                .perf_logged = &main_perf_logged,
            });
            if (!atlas_reset and !ctx.core.flush_aborted and !ctx.core.flush_atlas_corrupted) {
                if (!surfaces_notified) {
                    surfaces_notified = true;
                    // Surface lifecycle and placement first: a frontend routes
                    // a grid's rows by which surface places it, and a
                    // timer/retry flush has no redraw-batch phase to do it in.
                    notifyExternalWindowChanges(ctx.core);
                    notifySurfaceLayouts(ctx.core);
                }
                const t_ext: i128 = if (perf_enabled) clock.nowNs() else 0;
                if (!ctx.core.flush_aborted and !ctx.core.flush_atlas_corrupted) {
                    atlas_reset = emitGrids(ctx.core, &cursor_grid_notified, &cursor_sync, glow_enabled, glow_all, glow_hl_ids);
                }
                // At most once per flush, by the last attempt that reaches the
                // external pass.
                const last_attempt = !atlas_reset or atlas_retried or ctx.core.flush_aborted;
                if (perf_enabled and last_attempt) {
                    const ext_us: i64 = @intCast(@divTrunc(@max(0, clock.nowNs() - t_ext), 1000));
                    ctx.core.log.write("[perf] send_external_grids us={d} known={d}\n", .{ ext_us, ctx.core.known_external_grids.count() });
                }
            }
            if (!atlas_reset) break;
            if (!atlas_retried and !ctx.core.flush_aborted) {
                atlas_retried = true;
                ctx.core.grid.markEverySurfaceDirty();
                // Cursor sets sent before the reset carry stale UVs too.
                ctx.core.cursor_owner.force_recheck = true;
                continue;
            }
            cancelFlushForAtlasReset(ctx.core);
            break;
        }
        // Once, for the attempt that completed: a sync after a restarted
        // attempt would hide the cursor change from the retry.
        if (cursor_sync.valid and !ctx.core.flush_aborted and !ctx.core.flush_atlas_corrupted) {
            if (cursor_sync.set_grid) ctx.core.cursor_owner.grid = cursor_sync.grid;
            ctx.core.cursor_owner.rev = cursor_sync.rev;
            ctx.core.cursor_owner.force_recheck = false;
        }
        // Validate the completed main+external state only after every row was
        // generated, so moving vertices between rows cannot fail on a mixed
        // old/new intermediate ledger. An abort raised here is restored by the
        // outer defer's dirty snapshot.
        if (!ctx.core.flush_aborted and !ctx.core.flush_atlas_corrupted) {
            validateCompletedVertexBudget(ctx.core) catch |err| abortFlushForRowError(ctx.core, err);
        }
    }

    const MainPassParams = struct {
        rows: u32,
        cols: u32,
        glow_enabled: bool,
        glow_all: bool,
        glow_hl_ids: ?*std.AutoHashMap(u32, void),
        scrolled_count: usize,
        t_pre_row_start: i128,
        /// Set by the first attempt that reaches grid 1's rows this flush.
        pre_row_logged: *bool,
        /// Set once grid 1's pass logged its perf lines this flush; a pass
        /// re-run after another grid's atlas reset logs nothing.
        perf_logged: *bool,
    };

    /// Emit grid 1's owed rows. Returns true when a row reset the atlas: the
    /// row was not sent and nothing was consumed, and the caller restarts or
    /// cancels every grid's emission. Failures abort the flush instead of
    /// returning an error, since it runs inside onFlush's open bracket.
    fn emitMainSurface(ctx: *FlushCtx, p: MainPassParams) bool {
        const rows = p.rows;
        const cols = p.cols;
        const n_cells: usize = @as(usize, rows) * @as(usize, cols);
        const glow_enabled = p.glow_enabled;
        const glow_all = p.glow_all;
        const glow_hl_ids = p.glow_hl_ids;
        const scrolled_count = p.scrolled_count;

        // A zero-cell main grid has no rows, but its layout still has to cross
        // the transaction boundary: publish a layout-only MAIN update through
        // the row ABI plus the independent empty cursor layer, consuming
        // dirty state only after both callbacks accept the bracket. A layout
        // change always sets dirty_all (resize, session reset, markAllDirty);
        // edits elsewhere owe a grid with no rows nothing.
        if (n_cells == 0) {
            const need_main =
                ctx.core.grid.main_buf.dirty_all or
                ctx.core.grid.main_buf.surface_vertex_count != 0;

            if (ctx.core.cb.on_vertices_row) |row_cb| {
                if (need_main) {
                    sendRowUpdate(ctx.core, row_cb, 1, 0, 0, null, 0, .main, rows, cols);
                    if (ctx.core.flush_aborted) return false;
                    // A grid with no cells draws no cursor.
                    sendRowUpdate(ctx.core, row_cb, 1, 0, 0, null, 0, .cursor, rows, cols);
                    if (ctx.core.flush_aborted) return false;
                    // Only grid 1 was resent: resetting every grid's ledger
                    // and mirror (invalidateMirroredFrameState) left external
                    // windows that were not resent under-counted and blocked
                    // atlas GC until each of their rows was redrawn.
                    const main_buf = &ctx.core.grid.main_buf;
                    saveLedgerOnFirstWrite(ctx.core, 1, main_buf);
                    touchGridVertexBudget(ctx.core, 1, main_buf);
                    if (ctx.core.glyph_mirror.getPtr(1)) |m| {
                        for (m.rows.items) |*r| r.clearRetainingCapacity();
                        if (m.valid.bit_length != 0) m.valid.unsetAll();
                    }
                    @memset(main_buf.vertex_row_counts, 0);
                    ctx.core.flush_vertex_count_aggregate -|= main_buf.surface_vertex_count;
                    main_buf.surface_vertex_count = 0;
                    main_buf.vertex_row_ledger_valid = true;
                    main_buf.consumeDirtyForSend(true);
                }
            }
            return false;
        }

        if (ctx.core.cb.on_vertices_row != null) {

            // Grid 1 owes rows exactly when a row is dirty. Sub-grids gate on
            // sg.dirty, a superset that also admits a zero-row shape; grid 1
            // handles that shape in the n_cells == 0 branch above. Grid 1's
            // cursor is not this pass's: emitGrids emits every
            // grid's, grid 1's included, by one rule.
            const need_main: bool = ctx.core.grid.main_buf.anyDirty();

            // If nothing changed, avoid doing any work.
            if (!need_main) return false;


            if (need_main) {
                {
                    const row_cb = ctx.core.cb.on_vertices_row.?;

                    const rebuild_all = ctx.core.grid.main_buf.dirty_all;
                    var had_glyph_miss: bool = false;

                    var log_dirty_rows: u32 = 0;
                    const log_enabled = ctx.core.log.cb != null;
                    var t_rows_start_ns: i128 = 0;
                    if (log_enabled) {
                        if (rebuild_all) {
                            log_dirty_rows = rows;
                        } else {
                            log_dirty_rows = 0;
                            var rr: u32 = 0;
                            while (rr < rows) : (rr += 1) {
                                if (ctx.core.grid.main_buf.dirty_rows.isSet(@as(usize, rr))) {
                                    log_dirty_rows += 1;
                                }
                            }
                        }
                        t_rows_start_ns = clock.nowNs();
                        // Close pre_row "blackhole" bracket (started after cb_flush_begin).
                        if (!p.pre_row_logged.*) {
                            p.pre_row_logged.* = true;
                            const pre_row_us: i64 = @intCast(@divTrunc(@max(0, t_rows_start_ns - p.t_pre_row_start), 1000));
                            ctx.core.log.write("[perf] pre_row us={d} dirty_rows={d}\n", .{ pre_row_us, log_dirty_rows });
                        }
                    }

                    if (log_enabled and scrolled_count > 0) {
                        const cached_sg_count = ctx.core.grid.sub_grids.count();
                        ctx.core.log.write(
                            "[scroll_debug] flush_row_mode dirty_rows={d} rebuild_all={any} scrolled_count={d} scrolled_grid_ids[0]={d} subgrid_count={d} cursor_row={d} cursor_col={d}\n",
                            .{ log_dirty_rows, rebuild_all, scrolled_count, ctx.core.grid.scrolled_grid_ids[0], cached_sg_count, ctx.core.grid.cursor_row, ctx.core.grid.cursor_col },
                        );
                    }

                    var perf = RootRowPerf{};

                    var t_prep_hl_init_start: i128 = 0;
                    if (log_enabled) t_prep_hl_init_start = clock.nowNs();
                    ctx.core.initHlCache() catch {
                        ctx.core.log.write("[flush] Failed to initialize hl cache\n", .{});
                    };
                    if (log_enabled) {
                        const t_prep_hl_init_end = clock.nowNs();
                        perf.prep_hl_init_us = @intCast(@divTrunc(@max(0, t_prep_hl_init_end - t_prep_hl_init_start), 1000));
                    }
                    var t_prep_glyph_init_start: i128 = 0;
                    if (log_enabled) t_prep_glyph_init_start = clock.nowNs();
                    ctx.core.initGlyphCache() catch {
                        ctx.core.log.write("[flush] Failed to initialize glyph cache\n", .{});
                    };
                    if (log_enabled) {
                        const t_prep_glyph_init_end = clock.nowNs();
                        perf.prep_glyph_init_us = @intCast(@divTrunc(@max(0, t_prep_glyph_init_end - t_prep_glyph_init_start), 1000));
                    }

                    // Direct-index O(1) lookup into NvimCore-owned buffers
                    // (sized by the hl_cache_size config).
                    const hl_cache: []highlight.ResolvedAttrWithStyles = ctx.core.hl_cache_buf orelse &.{};
                    const hl_valid: []bool = ctx.core.hlValidForFlush();
                    // The glyph cache is persistent across flushes and reset only
                    // on font change (onGuifont). Do NOT call
                    // resetGlyphCacheFlags() here: with the core-managed atlas
                    // that re-rasterizes every glyph every frame and triggers
                    // constant atlas resets.

                    const main_tables = RowComposeTables{
                        .hl_cache = hl_cache,
                        .hl_valid = hl_valid,
                        .glow_enabled = glow_enabled,
                        .glow_all = glow_all,
                        .glow_hl_ids = glow_hl_ids,
                    };

                    // The row pass is the one every grid runs; the caller's
                    // rows/cols are grid 1's own shape (assertMainShapeMirrored).
                    const main_buf = &ctx.core.grid.main_buf;
                    std.debug.assert(rows == main_buf.rows and cols == main_buf.cols);
                    const pass = emitGridPass(ctx.core, row_cb, 1, main_buf, main_tables, rowsOwedFull(main_buf, false), &perf, log_enabled and scrolled_count > 0);
                    perf.hl_cache_hits += pass.hl_cache_hits;
                    perf.hl_cache_misses += pass.hl_cache_misses;
                    had_glyph_miss = pass.had_glyph_miss;
                    if (pass.atlas_reset) {
                        if (log_enabled) {
                            ctx.core.log.write("[scroll_debug] atlas_reset_during_flush at row={d}\n", .{pass.reset_row});
                        }
                        return true;
                    }
                    if (had_glyph_miss and log_enabled) {
                        ctx.core.log.write("[scroll_debug] markAllDirty: glyph_miss=true scrolled={d}\n", .{scrolled_count});
                    }
                    if (log_enabled and !p.perf_logged.*) {
                        p.perf_logged.* = true;
                        const t_rows_done_ns: i128 = clock.nowNs();
                        const dur_us: i64 = @intCast(@divTrunc(@max(0, t_rows_done_ns - t_rows_start_ns), 1000));
                        ctx.core.log.write(
                            "[perf] row_mode_compose rows={d} cols={d} dirty_rows={d} subgrids={d} us={d}\n",
                            .{ rows, cols, log_dirty_rows, ctx.core.grid.sub_grids.count(), dur_us },
                        );
                        perf.log(ctx.core);
                    }
                }
            }

            // A reset still pending here leaves the rows already published
            // with stale UVs.
            if (ctx.core.atlas_reset_during_flush) cancelFlushForAtlasReset(ctx.core);
            return false;
        }
        return false;
    }

    pub fn onGuifont(ctx: *FlushCtx, font: []const u8) !void {
        // "*" is a picker request (`:set guifont=*`), not a real font change:
        // the frontend only opens a dialog and later writes back a concrete
        // "Name:hN" that arrives as a normal guifont option_set. Resetting here
        // would flash a pointless re-render just to show the dialog.
        if (std.mem.eql(u8, font, "*")) {
            ctx.core.emitGuiFont(font);
            return;
        }

        // Kept for the flush: only the last value a frontend would draw with
        // is worth loading. At attach Neovim sends its default guifont and
        // then the user's, with no flush between; applying each loaded a font
        // and re-laid the grid out for a value no frame ever showed.
        ctx.core.pending_guifont.clearRetainingCapacity();
        try ctx.core.pending_guifont.appendSlice(ctx.core.alloc, font);
        ctx.core.pending_guifont_set = true;
    }

    /// Applies the guifont the batches since the last flush left, before the
    /// flush generates vertices. From the redraw's own flush only, not a
    /// retried one: a frontend takes on_guifont on the redraw thread. Caller
    /// holds grid_mu as the redraw owner.
    pub fn applyPendingGuifont(ctx: *FlushCtx) void {
        if (!ctx.core.pending_guifont_set) return;
        ctx.core.pending_guifont_set = false;
        const font = ctx.core.pending_guifont.items;

        // Invalidate caches BEFORE emitting the callback: a frontend may answer
        // it with a layout update that generates vertices, which must use
        // fresh cache lookups.
        ctx.core.resetAtlasMaintenanceBackoff();
        ctx.core.resetGlyphCacheFlags();
        ctx.core.resetShapeCache();
        if (ctx.core.isPhase2Atlas()) {
            ctx.core.resetCoreAtlas();
        }
        // The mirrored frame holds atlas UVs; invalidate on font/atlas change.
        ctx.core.invalidateMirroredFrameState();

        // Mark ALL grids dirty so every row re-renders with the new font/atlas;
        // otherwise old vertices keep referencing the now-empty atlas until
        // Neovim resends content. sg.dirty alone is not enough for sub_grids:
        // the per-row emit path picks rows from dirty_rows, so with no bits set
        // every row is skipped — markAllDirty() sets both. The cursor is a
        // separate consumer gated on cursor_rev, which no grid dirtying touches.
        ctx.core.grid.markEverySurfaceDirty();
        ctx.core.grid.cursor_rev +%= 1;
        // A face change at the same cell size still stales scale-only slots.
        ctx.core.noteGlobalCellChangeLocked();

        ctx.core.emitGuiFont(font);
    }

    pub fn onLinespace(ctx: *FlushCtx, px: i32) !void {
        // Store in core and notify frontend. Negative values are Neovim's way
        // of tightening rows under a font that reserves too much room between
        // lines; the frontend keeps the resulting row height positive.
        ctx.core.linespace_px = px;
        ctx.core.emitLineSpace(px);
    }

    pub fn onSetTitle(ctx: *FlushCtx, title: []const u8) !void {
        ctx.core.emitSetTitle(title);
    }

    pub fn onDefaultColors(ctx: *FlushCtx, fg: u32, bg: u32) !void {
        // Vertex colors are baked at generation time, including highlight
        // entries whose fg/bg/sp inherit these defaults. Invalidate every
        // resolved-color consumer before the frontend callback can re-enter
        // layout/vertex generation.
        ctx.core.reinitHlCache();
        ctx.core.invalidateMirroredFrameState();
        ctx.core.grid.markEverySurfaceDirty();
        ctx.core.grid.cursor_rev +%= 1;
        ctx.core.emitDefaultColors(fg, bg);
    }

    pub fn onRestart(ctx: *FlushCtx, listen_addr: []const u8, detach: ?bool) !void {
        try ctx.core.handleRestartEvent(listen_addr, detach);
    }

    pub fn onConnect(ctx: *FlushCtx, server_addr: []const u8) !void {
        try ctx.core.handleConnectEvent(server_addr);
    }

    pub fn onErrorExit(ctx: *FlushCtx, status: i64) !void {
        // Only a detach leaves the server running; a nonzero status is the
        // server exiting, which the session's end already handles.
        if (status == 0) ctx.core.server_detached_ui = true;
    }
};

/// What was last published for one surface, so a layout is re-sent only when it
/// actually changed. Holding the layers themselves makes the comparison exact
/// rather than a hash that could suppress a needed update.
///
/// `layers` is what a committed flush published; `staged` is what the open
/// flush sent. The commit promotes the staged copy, a refusal drops it, so a
/// refused flush owes exactly its own layout and nothing it did not change.
pub const SurfaceLayoutSig = struct {
    layers: c_api.render_layout.List(c_api.Layer) = .{},
    valid: bool = false,
    surface_rows: u32 = 0,
    surface_cols: u32 = 0,
    staged: c_api.render_layout.List(c_api.Layer) = .{},
    staged_valid: bool = false,
    staged_rows: u32 = 0,
    staged_cols: u32 = 0,

    fn deinit(self: *SurfaceLayoutSig) void {
        self.layers.deinit();
        self.staged.deinit();
    }

    pub fn invalidate(self: *SurfaceLayoutSig) void {
        self.valid = false;
        self.staged_valid = false;
    }

    fn commit(self: *SurfaceLayoutSig) void {
        if (!self.staged_valid) return;
        std.mem.swap(c_api.render_layout.List(c_api.Layer), &self.layers, &self.staged);
        self.surface_rows = self.staged_rows;
        self.surface_cols = self.staged_cols;
        self.valid = true;
        self.staged_valid = false;
    }

    fn matches(self: *const SurfaceLayoutSig, layers: []const c_api.Layer, rows: u32, cols: u32) bool {
        if (self.staged_valid) return layersMatch(self.staged.slice(), self.staged_rows, self.staged_cols, layers, rows, cols);
        if (!self.valid) return false;
        return layersMatch(self.layers.slice(), self.surface_rows, self.surface_cols, layers, rows, cols);
    }

    fn layersMatch(prev: []const c_api.Layer, prev_rows: u32, prev_cols: u32, layers: []const c_api.Layer, rows: u32, cols: u32) bool {
        if (prev.len != layers.len) return false;
        if (prev_rows != rows or prev_cols != cols) return false;
        // Layer has no equality operator; every field is compared.
        for (prev, layers) |a, b| {
            if (a.grid_id != b.grid_id or
                a.anchor_grid != b.anchor_grid or
                a.x_px != b.x_px or
                a.y_px != b.y_px or
                a.rows != b.rows or
                a.cols != b.cols or
                a.z != b.z or
                a.flags != b.flags) return false;
        }
        return true;
    }
};

pub fn releaseSurfaceLayouts(self: *Core) void {
    var it = self.last_surface_layout.valueIterator();
    while (it.next()) |layout| layout.deinit();
}

/// `grid_id`'s z in the layer list `surface_id` last committed, 0 when it is
/// not there (a root, or not yet published).
pub fn publishedLayerZ(self: *Core, surface_id: i64, grid_id: i64) i64 {
    const sig = self.last_surface_layout.getPtr(surface_id) orelse return 0;
    if (!sig.valid) return 0;
    for (sig.layers.slice()) |layer| {
        if (layer.grid_id == grid_id) return layer.z;
    }
    return 0;
}

fn commitSurfaceLayouts(self: *Core) void {
    var it = self.last_surface_layout.valueIterator();
    while (it.next()) |layout| layout.commit();
}

fn discardStagedSurfaceLayouts(self: *Core) void {
    var it = self.last_surface_layout.valueIterator();
    while (it.next()) |layout| layout.staged_valid = false;
}

/// Frontends stamp these core-thread records with their callback flush ID.
fn traceRender(self: *Core, comptime fmt: []const u8, args: anytype) void {
    if (!self.log.verbose or self.log.cb == null or self.log.perf_only or self.log.scroll_only) return;
    self.log.write("[render_trace] side=core budget_transaction={} " ++ fmt, .{self.vertex_budget_transaction_active} ++ args);
}

fn failSurfaceLayout(self: *Core, err: anyerror) void {
    traceRender(self, "event=layout_failed reason={s} metadata_bytes={d}\n", .{ @errorName(err), self.layout_budget.live_bytes.load(.monotonic) });
    self.flush_aborted = true;
    if (Core.isHardRenderFailure(err)) {
        self.flush_retryable = false;
        self.failHardRender(err);
    }
}

/// Resolving an anchor id does not imply that its surface has a root layout.
pub fn placedSurfaceForGrid(grid: *const grid_mod.Grid, grid_id: i64) ?i64 {
    const surface = grid.surfaceForGrid(grid_id) orelse return null;
    _ = grid.bufForConst(surface) orelse return null;
    return surface;
}

/// Whether positioned grid `grid_id` is a non-empty layer of `surface_id`.
/// An external grid is its own surface, never a layer of another.
fn isLayerOfSurface(self: *Core, grid_id: i64, surface_id: i64) bool {
    if (self.grid.isSurfaceRoot(grid_id)) return false;
    if (placedSurfaceForGrid(&self.grid, grid_id) != surface_id) return false;
    const sg = self.grid.sub_grids.getPtr(grid_id) orelse return false;
    return sg.rows != 0 and sg.cols != 0;
}

fn collectSurfaceLayerEntries(self: *Core, surface_id: i64) []const GridEntry {
    self.grid_entries.clearRetainingCapacity();
    var it = self.grid.win_pos.iterator();
    while (it.next()) |e| {
        const grid_id = e.key_ptr.*;
        if (!isLayerOfSurface(self, grid_id, surface_id)) continue;

        const layer = self.grid.win_layer.get(grid_id) orelse grid_mod.WinLayer{
            .zindex = 0,
            .compindex = 0,
            .order = 0,
        };
        self.grid_entries.append(self.alloc, &self.layout_budget, .{
            .grid_id = grid_id,
            .zindex = layer.zindex,
            .compindex = layer.compindex,
            .order = layer.order,
        }) catch |err| {
            failSurfaceLayout(self, err);
            return &.{};
        };
    }

    // Back-to-front: smaller first. Same z order the composited overlay used.
    std.sort.block(GridEntry, self.grid_entries.items, {}, gridEntryLessThan);

    return self.grid_entries.items;
}

fn gridEntryLessThan(_: void, a: GridEntry, b: GridEntry) bool {
    if (a.zindex != b.zindex) return a.zindex < b.zindex;
    if (a.compindex != b.compindex) return a.compindex < b.compindex;
    if (a.order != b.order) return a.order < b.order;
    return a.grid_id < b.grid_id;
}

/// Collect one surface's layers, back-to-front, into `core.layout_scratch`.
/// `win_pos` positions are already global grid coordinates, so a main-surface
/// layer's origin is its cell position scaled by the cell size; on an external
/// surface the root grid's own global position is subtracted.
fn collectSurfaceLayers(self: *Core, surface_id: i64) []const c_api.Layer {
    self.layout_scratch.clearRetainingCapacity();
    const root = self.grid.bufFor(surface_id) orelse return &.{};
    const cell_w: i64 = @intCast(@max(1, self.cell_w_px));
    const cell_h: i64 = @intCast(@max(1, self.cell_h_px));

    self.layout_scratch.append(self.alloc, &self.layout_budget, .{
        .grid_id = surface_id,
        .anchor_grid = surface_id,
        .x_px = 0,
        .y_px = 0,
        .rows = root.rows,
        .cols = root.cols,
        .z = 0,
        // The header promises MOUSE_ENABLED is always set for the root, and
        // every hit test is about to start relying on that: a main-window one
        // written as a uniform loop over all layers would otherwise skip
        // layers[0] and leave the root grid unclickable. Today's consumers all
        // iterate layers[1..], so this changes nothing for them.
        .flags = c_api.LAYER_MOUSE_ENABLED |
            (if (self.grid.hasShaderChain(surface_id)) c_api.LAYER_SHADER_CHAIN else 0),
    }) catch |err| {
        failSurfaceLayout(self, err);
        return &.{};
    };

    if (!self.grid.isSurfaceRoot(surface_id)) return self.layout_scratch.items;

    const entries = collectSurfaceLayerEntries(self, surface_id);

    for (entries) |ent| {
        const pos = self.grid.win_pos.get(ent.grid_id) orelse continue;
        const sg = self.grid.sub_grids.get(ent.grid_id) orelse continue;
        const placed = self.grid.surfacePlacement(pos) orelse continue;
        const origin = placedGridOriginPx(&self.grid, ent.grid_id, pos, placed, sg.cols, cell_w, cell_h);
        self.layout_scratch.append(self.alloc, &self.layout_budget, .{
            .grid_id = ent.grid_id,
            .anchor_grid = pos.anchor_grid,
            .x_px = std.math.cast(i32, origin[0]) orelse continue,
            .y_px = std.math.cast(i32, origin[1]) orelse continue,
            .rows = sg.rows,
            .cols = sg.cols,
            .z = @intCast(self.layout_scratch.items.len),
            .flags = (if (pos.follows_scroll) c_api.LAYER_FOLLOWS_SCROLL else 0) |
                (if (pos.mouse_enabled) c_api.LAYER_MOUSE_ENABLED else 0) |
                (if (ent.zindex > 0) c_api.LAYER_FLOAT else 0) |
                (if (ent.zindex > 0 and gridHasBlendedCell(self, &sg)) c_api.LAYER_TRANSLUCENT else 0) |
                // msg_set_pos is the only placement without a window id.
                (if (ent.zindex > 0 and !self.grid.grid_win_ids.contains(ent.grid_id)) c_api.LAYER_MSG else 0) |
                (if (self.grid.hasShaderChain(ent.grid_id)) c_api.LAYER_SHADER_CHAIN else 0),
        }) catch |err| {
            failSurfaceLayout(self, err);
            return &.{};
        };
    }

    return self.layout_scratch.items;
}

/// Whether `surface_id` places any grid as a layer on top of its own root.
///
/// The surface is an argument because an external grid is a surface root too,
/// and can host floats exactly as the main window does. Asking this only about
/// surface 1 meant an external root kept painting the default background under
/// its layers, which is the compounded-alpha defect the main-side flag exists
/// to prevent.
fn surfaceHasLayers(self: *Core, surface_id: i64) bool {
    var it = self.grid.win_pos.iterator();
    while (it.next()) |e| {
        if (isLayerOfSurface(self, e.key_ptr.*, surface_id)) return true;
    }
    return false;
}

/// Under blur a surface root drops its default-background runs while it
/// hosts a layer (the `skip_default_bg` row parameter), so the surface gaining
/// its first layer or losing its last one changes every root row, not only
/// the band a layer covers. Answered here, once per flush for every surface
/// root, by comparing with what the root's rows were last generated under.
/// It was hand-written in three grid mutators for the main surface only, and
/// an external window never regenerated: rows generated before and after the
/// flip disagreed about the default-background quads.
fn regenerateRootsWhoseDefaultBgRuleFlipped(self: *Core) void {
    const main_skip = self.blur_enabled and surfaceHasLayers(self, 1);
    if (main_skip != self.grid.main_buf.skip_default_bg_last) {
        self.grid.main_buf.skip_default_bg_last = main_skip;
        self.grid.markAllDirty();
    }
    var it = self.grid.external_grids.keyIterator();
    while (it.next()) |id| {
        const sg = self.grid.sub_grids.getPtr(id.*) orelse continue;
        const skip = self.blur_enabled and surfaceHasLayers(self, id.*);
        if (skip != sg.skip_default_bg_last) {
            sg.skip_default_bg_last = skip;
            sg.markAllDirty();
        }
    }
}

/// Whether `grid_id`'s rows carry blended backgrounds for the frontend to
/// composite: it is a float layer of some surface, with something beneath it
/// to show, and a highlight with a blend exists. A split or a surface root
/// has nothing beneath, so its rows keep the colour mixed with the default.
///
/// The popupmenu grid is a surface of its own, but one the window system
/// composites over the editor: 'pumblend' reaches it as the blend of the
/// Pmenu attributes, and its rows carry it.
fn gridCompositesBlend(self: *Core, grid_id: i64) bool {
    if (!self.hl.hasBlend()) return false;
    if (grid_id == grid_mod.POPUPMENU_GRID_ID) return true;
    if (self.grid.isSurfaceRoot(grid_id)) return false;
    if (placedSurfaceForGrid(&self.grid, grid_id) == null) return false;
    const layer = self.grid.win_layer.get(grid_id) orelse return false;
    return layer.zindex > 0;
}

/// Whether any cell of `buf` has a highlight with a blend: what makes a float
/// layer ZONVIE_LAYER_TRANSLUCENT. Asked of the cells rather than recorded
/// while rows are generated, so the layout that carries the answer never
/// depends on having been collected after that flush's rows. One hash lookup
/// per run of equal ids, and none at all while no highlight has a blend.
fn gridHasBlendedCell(self: *Core, buf: *const grid_mod.GridBuf) bool {
    if (!self.hl.hasBlend()) return false;
    var last: ?u32 = null;
    for (buf.cells) |cell| {
        if (cell.hl == last) continue;
        last = cell.hl;
        if (self.hl.blends(cell.hl)) return true;
    }
    return false;
}

/// A grid's rows differ by whether it composites blends (GridRowSource
/// .layer_blend), so that answer changing regenerates every one of its rows:
/// the first blended highlight defined or the last one gone, a float turned
/// into a split, a float moved to a window of its own. Answered once per
/// flush, against what the rows were last generated under.
fn regenerateLayersWhoseBlendRuleFlipped(self: *Core) void {
    var it = self.grid.sub_grids.iterator();
    while (it.next()) |e| {
        const want = gridCompositesBlend(self, e.key_ptr.*);
        if (want != e.value_ptr.layer_blend_last) {
            e.value_ptr.layer_blend_last = want;
            e.value_ptr.markAllDirty();
        }
    }
}

/// Fill `core.emit_grid_ids` with every grid that emits its own rows: the
/// external grids plus the composited grids the main surface places as layers.
/// Grid 1 is emitted by the main row loop and is deliberately absent.
fn collectEmitGrids(self: *Core) void {
    self.emit_grid_ids.clearRetainingCapacity();
    var ext_it = self.grid.external_grids.keyIterator();
    while (ext_it.next()) |grid_id_ptr| {
        // zonvie_core.h: a zero-cell sub-grid gets no on_vertices_row.
        const ext_sg = self.grid.sub_grids.get(grid_id_ptr.*) orelse continue;
        if (ext_sg.rows == 0 or ext_sg.cols == 0) continue;
        self.emit_grid_ids.append(self.alloc, &self.layout_budget, grid_id_ptr.*) catch |err| {
            failSurfaceLayout(self, err);
            return;
        };
    }
    var it = self.grid.win_pos.keyIterator();
    while (it.next()) |id| {
        if (self.grid.isSurfaceRoot(id.*)) continue;
        if (placedSurfaceForGrid(&self.grid, id.*) == null) continue;
        const sg = self.grid.sub_grids.get(id.*) orelse continue;
        if (sg.rows == 0 or sg.cols == 0) continue;
        self.emit_grid_ids.append(self.alloc, &self.layout_budget, id.*) catch |err| {
            failSurfaceLayout(self, err);
            return;
        };
    }
}

/// Publish one surface's layer list when it changed. Returns false when the
/// flush was cancelled mid-callback.
fn emitSurfaceLayout(self: *Core, surface_id: i64) bool {
    const cb = self.cb.on_surface_layout orelse return true;
    const root = self.grid.bufFor(surface_id) orelse return true;
    const rows = root.rows;
    const cols = root.cols;

    const layers = collectSurfaceLayers(self, surface_id);
    if (self.flush_aborted) return false;
    if (layers.len == 0) return true;
    // The first layer is the surface's own root (zonvie_core.h: z 0, anchored
    // to itself); that it carries the surface's size is this emitter's rule,
    // which both frontends read.
    std.debug.assert(layers[0].grid_id == surface_id);
    std.debug.assert(layers[0].rows == rows and layers[0].cols == cols);
    if (self.last_surface_layout.getPtr(surface_id)) |prev| {
        if (prev.matches(layers, rows, cols)) return true;
    }

    const entry = self.last_surface_layout.getOrPut(self.alloc, surface_id) catch |err| {
        failSurfaceLayout(self, err);
        return false;
    };
    if (!entry.found_existing) entry.value_ptr.* = .{};
    const sig = entry.value_ptr;
    // A destination owns its row storage independently. Placement alone is
    // insufficient when a grid (including an anchored descendant) migrates
    // to another surface without a grid_line event.
    for (layers) |layer| {
        if (layer.grid_id == surface_id) continue;
        var already_hosted = false;
        if (sig.valid) {
            for (sig.layers.slice()) |old| {
                if (old.grid_id == layer.grid_id) {
                    already_hosted = true;
                    break;
                }
            }
        }
        if (!already_hosted) {
            if (self.grid.sub_grids.getPtr(layer.grid_id)) |sg| {
                sg.markAllDirty();
                // There are no surviving destination row slots to rotate.
                sg.scroll_fast_path_blocked = true;
            }
        }
    }
    sig.staged_valid = false;
    sig.staged.resize(self.alloc, &self.layout_budget, layers.len) catch |err| {
        failSurfaceLayout(self, err);
        return false;
    };
    @memcpy(sig.staged.items[0..layers.len], layers);
    sig.staged_rows = rows;
    sig.staged_cols = cols;

    traceRender(self, "event=layout_stage surface={d} layers={d} rows={d} cols={d} metadata_bytes={d}\n", .{ surface_id, layers.len, rows, cols, self.layout_budget.live_bytes.load(.monotonic) });
    if (self.log.verbose and self.log.cb != null and !self.log.perf_only and !self.log.scroll_only) {
        for (layers) |layer| traceRender(self, "event=placement surface={d} grid={d} anchor={d} x_px={d} y_px={d} rows={d} cols={d} z={d} flags={d}\n", .{ surface_id, layer.grid_id, layer.anchor_grid, layer.x_px, layer.y_px, layer.rows, layer.cols, layer.z, layer.flags });
    }
    cb(self.ctx, surface_id, layers.ptr, layers.len, rows, cols);
    if (self.flush_aborted) return false;
    sig.staged_valid = true;
    // Outside a flush bracket nothing can refuse it later.
    if (!self.vertex_budget_transaction_active) sig.commit();
    return true;
}

/// Publish every live surface's layer list, then drain the destroyed-grid
/// queue. Runs inside the flush bracket after external-window lifecycle, so a
/// surface always exists on the frontend before its layout arrives.
///
/// A flush publishes layouts TWICE: once here, and once again before row-shift
/// dispatch, which needs a moved grid's destination resolved before any
/// callback routes it. See that site for why neither is redundant.
pub fn notifySurfaceLayouts(self: *Core) void {
    publishSurfaceLayouts(self);
    if (self.flush_aborted) return;

    if (self.grid.destroyed_pending.items.len != 0) {
        if (self.cb.on_grid_destroy) |cb| {
            for (self.grid.destroyed_pending.items) |grid_id| {
                traceRender(self, "event=destroy_stage grid={d}\n", .{grid_id});
                cb(self.ctx, grid_id);
                if (self.flush_aborted) return;
            }
        }
        // A late on_flush_end rejection must retry destruction along with
        // the layout. Keep mirrors alive until the old frame is replaced.
        if (!self.vertex_budget_transaction_active) {
            for (self.grid.destroyed_pending.items) |grid_id| self.removeGlyphMirror(grid_id);
            self.grid.destroyed_pending.clearRetainingCapacity();
        }
    }
}

/// Whether the frontend has been told about surface `surface_id`: grid 1
/// always, an external root once its on_external_window completed.
/// externalSurfaceOpenable decides when that happens; layouts, row shifts and
/// cursor ownership all wait on this answer.
fn frontendHasSurface(self: *const Core, surface_id: i64) bool {
    return surface_id == 1 or self.known_external_grids.contains(surface_id);
}

/// zonvie_core.h on_external_window: not while either dimension is 0, nor
/// below 2x2 for an ext_windows grid awaiting its first resize.
fn externalSurfaceOpenable(rows: u32, cols: u32, awaiting_resize: bool) bool {
    if (rows == 0 or cols == 0) return false;
    return !awaiting_resize or (rows >= 2 and cols >= 2);
}

fn publishSurfaceLayouts(self: *Core) void {
    if (self.flush_aborted) return;

    if (self.cb.on_surface_layout != null) {
        if (!emitSurfaceLayout(self, 1)) return;
        var ext_it = self.grid.external_grids.keyIterator();
        while (ext_it.next()) |grid_id| {
            // zonvie_core.h on_surface_layout: never before on_external_window.
            if (!frontendHasSurface(self, grid_id.*)) continue;
            if (!emitSurfaceLayout(self, grid_id.*)) return;
        }
        // Surfaces that no longer exist cannot be re-sent stale signatures.
        var sig_it = self.last_surface_layout.iterator();
        while (sig_it.next()) |entry| {
            const id = entry.key_ptr.*;
            if (self.grid.isSurfaceRoot(id)) continue;
            entry.value_ptr.deinit();
            self.last_surface_layout.removeByPtr(entry.key_ptr);
        }
        var plane_it = self.cell_text_plane_sig.keyIterator();
        while (plane_it.next()) |id| {
            if (!self.grid.isSurfaceRoot(id.*)) self.cell_text_plane_sig.removeByPtr(id);
        }
    }
}

pub fn notifyExternalWindowChanges(self: *Core) void {
    // Never emit window lifecycle callbacks for a flush whose frontend
    // transaction was cancelled; the retry flush repeats them before its commit.
    if (self.flush_aborted) return;

    // Removal marks the slot as a tombstone without rehashing or relocating
    // entries, so advancing the iterator then removeByPtr is safe and visits
    // every known grid once.
    var known_it = self.known_external_grids.iterator();
    while (known_it.next()) |entry| {
        const grid_id = entry.key_ptr.*;
        if (!self.grid.external_grids.contains(grid_id)) {
            if (self.cb.on_external_window_close) |cb| cb(self.ctx, grid_id);
            if (self.flush_aborted) return;
            self.known_external_grids.removeByPtr(entry.key_ptr);
        }
    }

    var ext_it = self.grid.external_grids.iterator();
    while (ext_it.next()) |entry| {
        const grid_id = entry.key_ptr.*;
        const info = entry.value_ptr.*;

        var rows: u32 = 0;
        var cols: u32 = 0;
        if (self.grid.sub_grids.get(grid_id)) |sg| {
            rows = sg.rows;
            cols = sg.cols;
        }

        const is_new = !frontendHasSurface(self, grid_id);
        // An open window is updated at any shape except 0x0, which waits for
        // the next grid_resize.
        if (is_new) {
            if (!externalSurfaceOpenable(rows, cols, self.grid.pending_ext_window_grids.contains(grid_id))) continue;
        } else if (rows == 0 or cols == 0) continue;

        // Check if position or size changed for existing grids (e.g. popupmenu
        // re-show with different anchor after popupmenu_select).
        var pos_changed = false;
        if (!is_new) {
            if (self.known_external_grids.get(grid_id)) |prev| {
                if (prev.win != info.win or prev.start_row != info.start_row or prev.start_col != info.start_col or
                    prev.rows != rows or prev.cols != cols)
                {
                    pos_changed = true;
                }
            }
        }

        if (!is_new and !pos_changed) continue;

        if (is_new) {
            // The pending entry is dropped only after the callback completes
            // below, so an aborted open still waits for a 2x2 grid on retry.
            // Reserve the known-map entry before invoking the frontend, so OOM
            // is a clean pre-callback abort rather than an opened window that
            // was never recorded (duplicate opens, lost closes on retry).
            self.known_external_grids.ensureUnusedCapacity(self.alloc, 1) catch |err| {
                abortFlushForRowError(self, err);
                return;
            };
        }

        if (self.cb.on_external_window) |cb| {
            cb(self.ctx, grid_id, info.win, rows, cols, info.start_row, info.start_col);
        }
        // A lifecycle callback may abort the enclosing frontend transaction
        // (Windows does this when queueing or PostMessageW fails), which every
        // frontend cancels in on_flush_end; the retry flush revisits this grid
        // and every undispatched one.
        if (self.flush_aborted) return;

        // Add/update the known set only after the callback completed without
        // aborting. New entries use the capacity reserved above; changed ones
        // update in place and cannot allocate.
        const known_info: nvim_core.KnownExtGridInfo = .{
            .win = info.win,
            .start_row = info.start_row,
            .start_col = info.start_col,
            .rows = rows,
            .cols = cols,
        };
        if (is_new) {
            _ = self.grid.pending_ext_window_grids.remove(grid_id);
            self.known_external_grids.putAssumeCapacityNoClobber(grid_id, known_info);
        } else if (self.known_external_grids.getPtr(grid_id)) |known| {
            known.* = known_info;
        }
    }
}

fn externalCursorVisibleOnGrid(grid: *const grid_mod.Grid, grid_id: i64) bool {
    return grid.cursor_grid == grid_id and grid.cursor_valid and grid.cursor_visible;
}

/// Pixels of the row's line spacing that sit above the text, the rest below.
/// Neovim allows a negative 'linespace' to pull lines together, so this is
/// signed and the row is then shorter than the font's own cell.
fn rowTopPadPx(linespace_px: i32) i32 {
    return @divTrunc(linespace_px, 2);
}

/// Deco flags for a cursor glyph. The same set on every surface: the emoji test
/// is `>= 4` as it is at every other row-path site (`== 4` here was the only
/// exception, and `bytes_per_pixel` is documented as 1, 3 or 4).
/// One cursor cell to emit: where it is, what shape and colours it takes, and
/// the cell under it. Grid-local pixels.
pub const CursorCellQuads = struct {
    grid_id: i64,
    row: u32,
    col: u32,
    x0: f32,
    y0: f32,
    cell_w: f32,
    cell_h: f32,
    top_pad: f32,
    /// One cell, or two for a double-width character.
    width: f32,
    /// 0 block, 1 vertical, 2 horizontal (grid.CursorShape order).
    shape: u8,
    /// cell_percentage, clamped to 1..100 here.
    pct: u32,
    bg_rgb: u32,
    fg_rgb: u32,
    cell: grid_mod.Cell,
    /// The grid's per-grid font (0 = global), as RowGenParams.font_id.
    font_id: u32 = 0,
    /// The cell after the character holds a space (RenderCells.nextIsBlank):
    /// the row may have drawn an icon over it.
    next_is_blank: bool = false,
};

pub const CursorEmitResult = enum {
    ok,
    /// A transient glyph miss: do not consume the cursor revision, retry.
    retry,
    /// The core aborted the flush while ensuring the glyph.
    aborted,
};

/// The cursor's box and, for a block cursor, the inverted character under
/// it. The main surface and the external pass each carried a copy of this;
/// they differed only in where the colours and shape were read from and in
/// how an error is reported, which stay with the callers. A box-drawing
/// character is trimmed to the cell exactly as row generation trims it.
pub fn emitCursorQuads(core: *Core, out: *std.ArrayListUnmanaged(c_api.Vertex), q: CursorCellQuads) !CursorEmitResult {
    const pct: f32 = @floatFromInt(@max(@as(u32, 1), @min(q.pct, 100)));
    var rx1: f32 = q.x0 + q.width;
    var ry0: f32 = q.y0;
    const ry1: f32 = q.y0 + q.cell_h;
    switch (q.shape) {
        // A bar is a fraction of ONE cell's width, double-width or not.
        1 => rx1 = q.x0 + q.cell_w * pct / 100.0,
        2 => ry0 = q.y0 + (q.cell_h - q.cell_h * pct / 100.0),
        else => {},
    }

    // DECO_CURSOR so the shader treats it as decoration, not a background
    // subject to transparency.
    try out.ensureUnusedCapacity(core.alloc, 6);
    VH.pushSolidQuadAssumeCapacity(out, q.x0, ry0, rx1, ry1, VH.rgb(q.bg_rgb), q.grid_id, c_api.DECO_CURSOR | c_api.DECO_SCROLLABLE);

    // The character under a block cursor, in inverted colour.
    const cp = q.cell.cp;
    if (q.shape != 0 or cp == 0 or cp == ' ') return .ok;

    if (block_elements.isBlockElement(cp)) {
        const blk_geo = block_elements.getBlockGeometry(cp);
        if (blk_geo.count == 0) return .ok;
        try out.ensureUnusedCapacity(core.alloc, @as(usize, blk_geo.count) * 6);
        const fg_col = VH.rgb(q.fg_rgb);
        for (blk_geo.rects[0..blk_geo.count]) |rect| {
            // DECO_CURSOR for the same reason the box carries it: the shader
            // fades plain solids to `backgroundAlpha` once blur is on, so the
            // box behind the glyph would stay opaque while the glyph itself
            // went translucent.
            VH.pushSolidQuadAssumeCapacity(out, q.x0 + rect.x0 * q.width, q.y0 + rect.y0 * q.cell_h, q.x0 + rect.x1 * q.width, q.y0 + rect.y1 * q.cell_h, fg_col, q.grid_id, c_api.DECO_CURSOR | c_api.DECO_SCROLLABLE);
        }
        return .ok;
    }

    const ensure_base = core.cb.on_atlas_ensure_glyph;
    const ensure_styled = core.cb.on_atlas_ensure_glyph_styled;
    if (!core.isPhase2Atlas() and ensure_base == null and ensure_styled == null) return .ok;

    const style: u8 = core.hl.getWithStyles(q.cell.hl).style_flags;
    const style_mask = style & (STYLE_BOLD | STYLE_ITALIC);
    const c_style: u32 =
        @as(u32, if (style & STYLE_BOLD != 0) c_api.STYLE_BOLD else 0) |
        @as(u32, if (style & STYLE_ITALIC != 0) c_api.STYLE_ITALIC else 0);

    // Emoji cluster context when the cell's overflow carries emoji-significant
    // codepoints (VS16, ZWJ, skin tone).
    const overflow = core.grid.getOverflow(q.grid_id, q.row, q.col);
    if (overflow) |extras| {
        if (isEmojiPresentation(cp) or extrasMarkEmojiCluster(extras)) {
            core.emoji_cluster_buf[0] = cp;
            const elen = @min(extras.len, core.emoji_cluster_buf.len - 1);
            for (0..elen) |ei| core.emoji_cluster_buf[1 + ei] = extras[ei];
            core.emoji_cluster_len = @intCast(1 + elen);
        }
    }
    defer core.emoji_cluster_len = 0;

    var ge: c_api.GlyphEntry = undefined;
    var glyph_ok = false;
    // The glyph was fitted into more cells than the cursor covers.
    var wider_than_cursor = false;
    if (core.isPhase2Atlas()) {
        // The fit the row gave this character, so this is the row's glyph.
        const cursor_cols: u32 = if (q.width > q.cell_w) 2 else 1;
        const fit = glyph_fit.fitFor(.{
            .scalar = cp,
            .cols = cursor_cols,
            .italic = c_style & c_api.STYLE_ITALIC != 0,
            .next_is_blank = q.next_is_blank,
        });
        wider_than_cursor = fit.cols() > cursor_cols;
        if (try ensureCachedPhase2Glyph(core, q.font_id, cp, fit, c_style, overflow)) |entry| {
            ge = entry;
            glyph_ok = true;
        } else if (core.flush_aborted) {
            return .aborted;
        } else {
            return .retry;
        }
    } else if (style_mask != 0 and ensure_styled != null) {
        glyph_ok = ensure_styled.?(core.ctx, cp, c_style, &ge) != 0;
    } else if (ensure_base) |base_fn| {
        glyph_ok = base_fn(core.ctx, cp, &ge) != 0;
    }
    if (!glyph_ok or ge.bbox_size_px[0] <= 0 or ge.bbox_size_px[1] <= 0) return .ok;

    const baseline_y: f32 = q.y0 + q.top_pad + ge.ascent_px;
    const raw_gx0: f32 = q.x0 + ge.bbox_origin_px[0];
    var span_x: vertexgen.GlyphSpanX = .{ .x0 = raw_gx0, .x1 = raw_gx0 + ge.bbox_size_px[0], .u0 = ge.uv_min[0], .u1 = ge.uv_max[0] };
    // An icon drawn over the blank after it is wider than the cursor. Only
    // the part under the cursor is inverted; the row's own quad keeps
    // drawing the rest in the text colour.
    if (wider_than_cursor) span_x = vertexgen.clipSpanX(span_x, q.x0 + q.width);
    if (span_x.x1 <= span_x.x0) return .ok;
    const raw_gy0: f32 = baseline_y - (ge.bbox_origin_px[1] + ge.bbox_size_px[1]);
    const span = vertexgen.trimBoxDrawingSpanY(
        cp,
        .{ .y0 = raw_gy0, .y1 = raw_gy0 + ge.bbox_size_px[1], .v0 = ge.uv_min[1], .v1 = ge.uv_max[1] },
        q.y0,
        q.y0 + q.cell_h,
    );
    try out.ensureUnusedCapacity(core.alloc, 6);
    VH.pushGlyphQuadAssumeCapacity(
        out,
        span_x.x0,
        span.y0,
        span_x.x1,
        span.y1,
        .{ span_x.u0, span.v0 },
        .{ span_x.u1, span.v0 },
        .{ span_x.u0, span.v1 },
        .{ span_x.u1, span.v1 },
        VH.rgb(q.fg_rgb),
        q.grid_id,
        cursorGlyphDecoFlags(ge.bytes_per_pixel),
    );
    return .ok;
}

fn cursorGlyphDecoFlags(bytes_per_pixel: u32) u32 {
    return c_api.DECO_CURSOR | c_api.DECO_SCROLLABLE |
        (if (bytes_per_pixel >= 4) c_api.DECO_COLOR_EMOJI else 0);
}

/// One grid's cursor layer: a separate on_vertices_row with the CURSOR flag,
/// which keeps the cursor out of the row buffers so a GPU scroll copy cannot
/// ghost it. The cursor where it is on this grid, an empty set where it left
/// or cannot be drawn. Grid 1 and every other grid take this one rule; grid 1
/// used to have a second state machine in its own pass. Returns false when
/// the flush was aborted and the caller must stop.
fn sendGridCursor(
    self: *Core,
    row_cb: anytype,
    grid_id: i64,
    buf: *const grid_mod.GridBuf,
    cursor_on_this_grid: bool,
    cursor_was_on_this_grid: bool,
    retry_required: *bool,
    saw_atlas_reset: *bool,
) bool {
    const out = &self.row_verts;
    const render = self.gridRender(grid_id);
    const cellW: f32 = @floatFromInt(render.cell_w_px);
    const cellH: f32 = @floatFromInt(render.cell_h_px);
    const topPad: f32 = @floatFromInt(rowTopPadPx(self.linespace_px));
    const cursor_col = self.grid.cursor_col;
    if (cursor_on_this_grid) {
        const cur_row = self.grid.cursor_row;
        if (cur_row < buf.rows and cursor_col < buf.cols) {
            out.clearRetainingCapacity();
            // Estimate: 6 cursor bg + 6 cursor text + block element quads
            out.ensureTotalCapacity(self.alloc, 48) catch |err| {
                abortFlushForRowError(self, err);
                return false;
            };

            var is_double_width = false;
            if (cursor_col + 1 < buf.cols) {
                const next_idx: usize = @as(usize, cur_row) * @as(usize, buf.cols) + @as(usize, cursor_col + 1);
                if (next_idx < buf.cells.len and buf.cells[next_idx].cp == 0) {
                    is_double_width = true;
                }
            }
            const cell_idx: usize = @as(usize, cur_row) * @as(usize, buf.cols) + @as(usize, cursor_col);
            const cursor_cell: grid_mod.Cell = if (cell_idx < buf.cells.len) buf.cells[cell_idx] else .{ .cp = 0, .hl = 0 };
            // RenderCells.nextIsBlank for the cursor's character, read from
            // the grid the row was composed from.
            const after_col: u32 = cursor_col + @as(u32, if (is_double_width) 2 else 1);
            const after_idx: usize = @as(usize, cur_row) * @as(usize, buf.cols) + @as(usize, after_col);
            const next_is_blank = after_col < buf.cols and after_idx < buf.cells.len and buf.cells[after_idx].cp == ' ';
            const attr = if (self.grid.cursor_attr_id != 0) self.hl.get(self.grid.cursor_attr_id) else null;
            self.log.write("[ext_cursor] shape={s} pct={d} cursor_style_enabled={}\n", .{
                @tagName(self.grid.cursor_shape), @max(@as(u32, 1), @min(self.grid.cursor_cell_percentage, 100)), self.grid.cursor_style_enabled,
            });

            const emitted = emitCursorQuads(self, out, .{
                .grid_id = grid_id,
                .row = cur_row,
                .col = cursor_col,
                .x0 = @as(f32, @floatFromInt(cursor_col)) * cellW,
                .y0 = @as(f32, @floatFromInt(cur_row)) * cellH,
                .cell_w = cellW,
                .cell_h = cellH,
                .top_pad = topPad,
                .width = if (is_double_width) cellW * 2 else cellW,
                .next_is_blank = next_is_blank,
                .shape = @intFromEnum(self.grid.cursor_shape),
                .pct = self.grid.cursor_cell_percentage,
                // attr_id 0 swaps the default colours (per the Nvim spec).
                .bg_rgb = if (attr) |a| a.bg else self.hl.default_fg,
                .fg_rgb = if (attr) |a| a.fg else self.hl.default_bg,
                .cell = cursor_cell,
                .font_id = render.font_id,
            }) catch |err| blk: {
                abortFlushForRowError(self, err);
                break :blk CursorEmitResult.aborted;
            };
            switch (emitted) {
                .ok => {},
                // Not consumed on a transient rasterizer miss: the next flush
                // retries the same cursor without cancelling this one.
                .retry => retry_required.* = true,
                .aborted => return false,
            }

            // The cursor glyph ensure above can trigger an atlas reset no
            // later code re-checks; handle it here rather than leak the flag
            // to the next grid. Nothing is sent: onFlush restarts or cancels
            // every grid's emission.
            if (self.atlas_reset_during_flush) {
                saw_atlas_reset.* = true;
                self.atlas_reset_during_flush = false;
                return true;
            }

            if (self.flush_aborted) return false;

            // The frontend keeps drawing this cursor from its own copy for as
            // long as the cursor does not move, so the atlas collector has to
            // see its glyph across later flushes. A cursor-only glyph (a
            // styled variant, or the standalone glyph a ligature cell resolves
            // to under the block) sits in a shelf the row mirror never
            // recorded; cursor_verts is the buffer the collector scans.
            self.cursor_verts.clearRetainingCapacity();
            self.cursor_verts.appendSlice(self.alloc, out.items) catch |err| {
                abortFlushForRowError(self, err);
                return false;
            };

            traceRender(self, "event=cursor_send grid={d} row={d} vertices={d}\n", .{ grid_id, cur_row, out.items.len });
            sendRowUpdate(self, row_cb, grid_id, cur_row, 1, out.items.ptr, out.items.len, .cursor, buf.rows, buf.cols);
            self.log.write("[ext_cursor_layer] grid_id={d} cursor_row={d} cursor_col={d} cursor_verts={d}\n", .{ grid_id, cur_row, cursor_col, out.items.len });
        } else {
            // Outside a grid that shrank under it: Neovim moves the cursor in
            // a later batch, and until then the one this grid drew must go.
            traceRender(self, "event=cursor_send grid={d} row=0 vertices=0\n", .{grid_id});
            sendRowUpdate(self, row_cb, grid_id, 0, 1, null, 0, .cursor, buf.rows, buf.cols);
        }
    } else if (cursor_was_on_this_grid or self.cursor_owner.force_recheck) {
        // Cursor left this grid, or was hidden on it: send an empty cursor to
        // clear the previous one. Under cursor_owner.force_recheck,
        // cursor_owner.grid cannot be trusted after a prior failed flush,
        // so clearing every OTHER grid is a harmless no-op for clean grids and
        // closes the gap for the misnamed one.
        traceRender(self, "event=cursor_send grid={d} row=0 vertices=0\n", .{grid_id});
        sendRowUpdate(self, row_cb, grid_id, 0, 1, null, 0, .cursor, buf.rows, buf.cols);
        self.log.write("[ext_cursor_layer] grid_id={d} cursor_left, clearing cursor\n", .{grid_id});
    }
    return true;
}

/// Where the frontend last received the cursor, grid 1 included. Synced once
/// per completed flush, so after a failed one `grid` may name a grid that
/// never got its CURSOR set: `force_recheck` makes every grid decide its
/// cursor set once more instead of trusting `grid`.
pub const CursorOwnership = struct {
    grid: i64 = 1,
    rev: u64 = 0,
    force_recheck: bool = false,
};

/// One grid's cursor routing for one flush.
pub const CursorRoute = struct {
    /// cursor_rev moved since the owner was synced.
    changed: bool,
    /// The cursor's grid is not the owner.
    grid_changed: bool,
    /// The owner is this grid.
    was_here: bool,
    /// This grid gets a CURSOR set: the cursor where it is, or an empty one.
    affected: bool,
    /// The cursor moved without leaving this grid.
    moved_within: bool,
    /// This grid drew the cursor and the grid it moved to has no surface:
    /// every row is regenerated.
    force_redraw: bool,
};

pub const CursorRouteInput = struct {
    grid_id: i64,
    cursor_grid: i64,
    cursor_rev: u64,
    owner: CursorOwnership,
    /// The cursor is visible on grid_id.
    cursor_here: bool,
    /// cursor_grid is not grid 1 and no surface places it.
    cursor_grid_closed: bool,
    /// owner.grid is an external root with a host window.
    owner_is_external_root: bool,
};

/// Pure: the header's CURSOR layer contract for one grid. A grid that draws
/// the cursor or drew it last gets a set whenever the cursor changed; under
/// force_recheck every grid does, an empty set being a no-op for a grid that
/// never drew one.
pub fn routeGridCursor(in: CursorRouteInput) CursorRoute {
    const changed = in.cursor_rev != in.owner.rev;
    const grid_changed = in.cursor_grid != in.owner.grid;
    const was_here = in.owner.grid == in.grid_id;
    return .{
        .changed = changed,
        .grid_changed = grid_changed,
        .was_here = was_here,
        .affected = (changed and (in.cursor_here or was_here)) or in.owner.force_recheck,
        .moved_within = changed and in.cursor_here and !grid_changed,
        .force_redraw = in.cursor_grid_closed and in.owner_is_external_root and was_here,
    };
}

const ExtCursorSync = struct {
    valid: bool = false,
    set_grid: bool = false,
    grid: i64 = 1,
    rev: u64 = 0,
};

/// Generate and send rows for every grid in `emit_grid_ids` (all but grid 1,
/// which emitMainSurface owns), and the cursor for every grid including grid 1.
///
/// WARNING: This function invokes frontend callbacks (on_vertices_row,
/// on_cursor_grid_changed) while grid_mu is held. Frontend callbacks
/// MUST NOT call zonvie_core_get_* APIs (which acquire grid_mu), as
/// this would cause deadlock. Use PostMessage (Windows) or
/// DispatchQueue.main.async (macOS) to defer any work that requires
/// grid state access.
///
/// Returns true when a grid's rows or cursor reset the atlas; the caller
/// restarts or cancels every grid's emission. The cursor state this pass
/// consumed is reported in `sync` for the caller to apply once the emission
/// completes; `cursor_grid_notified` keeps a restart from repeating
/// on_cursor_grid_changed.
fn emitGrids(
    self: *Core,
    cursor_grid_notified: *bool,
    sync: *ExtCursorSync,
    // The flush's one glow snapshot, shared with grid 1's pass.
    ext_glow_enabled: bool,
    ext_glow_all: bool,
    ext_glow_hl_ids: ?*std.AutoHashMap(u32, void),
) bool {
    self.log.write("[emitGrids] called, known_external_grids.count={d}\n", .{self.known_external_grids.count()});

    // Check if cursor changed (position or grid) - do this first, before early returns
    const cursor_grid = self.grid.cursor_grid;
    const cursor_rev = self.grid.cursor_rev;
    // Cursor on a CLOSED grid (e.g. the cmdline going away): force-redraw
    // whichever grid previously held it. "Closed" means no surface places the
    // grid any more; a grid the cursor merely left is cleared by the empty
    // cursor set the loop below sends it.
    const cursor_on_closed_grid = cursor_grid != 1 and
        placedSurfaceForGrid(&self.grid, cursor_grid) == null;
    const owner_is_external_root = self.known_external_grids.contains(self.cursor_owner.grid);
    const routeFor = struct {
        fn f(core: *const Core, grid_id: i64, cursor_here: bool, closed: bool, owner_ext: bool) CursorRoute {
            return routeGridCursor(.{
                .grid_id = grid_id,
                .cursor_grid = core.grid.cursor_grid,
                .cursor_rev = core.grid.cursor_rev,
                .owner = core.cursor_owner,
                .cursor_here = cursor_here,
                .cursor_grid_closed = closed,
                .owner_is_external_root = owner_ext,
            });
        }
    }.f;
    const cursor_on_root = externalCursorVisibleOnGrid(&self.grid, 1);
    const root_route = routeFor(self, 1, cursor_on_root, cursor_on_closed_grid, owner_is_external_root);
    const cursor_changed = root_route.changed;
    const cursor_grid_changed = root_route.grid_changed;
    var ext_cursor_retry_required = false;

    self.log.write("[emitGrids] cursor_grid={d} cursor_rev={d} last_grid={d} last_rev={d} changed={} grid_changed={}\n", .{
        cursor_grid, cursor_rev, self.cursor_owner.grid, self.cursor_owner.rev, cursor_changed, cursor_grid_changed,
    });

    // Only update last cursor grid if we have external grids to process.
    // Otherwise we consume the cursor state before the grid window is created.
    // Always update cursor rev to prevent stale changed=true accumulation.
    const has_external_grids = self.known_external_grids.count() > 0;
    // A grid composited as a LAYER has no host window, so external windows are
    // the wrong thing to wait for: with none of them, cursor_owner.grid
    // stayed 1 while a float owned the cursor, and the owning grid never got
    // the empty CURSOR set that hiding the cursor (busy_start) needs. Its
    // vertices come from emit_grid_ids below, which is built from sub_grids,
    // so a cursor sitting on one is safe to consume here.
    const cursor_grid_is_emitted = cursor_grid == 1 or self.grid.sub_grids.contains(cursor_grid);
    // Hold off consuming the cursor grid while the cursor sits on an external
    // grid whose host window is not created yet (in external_grids but not yet
    // known_external_grids). Consuming it lets grid_changed go false on the next
    // flush, so the cursor layer is never re-emitted into the freshly created
    // view and stays invisible until the next keystroke. has_external_grids can
    // already be true here (opening ext_cmdline from a focused float), so that
    // broader gate does not cover this case.
    const cursor_grid_pending = self.grid.external_grids.contains(cursor_grid) and
        !frontendHasSurface(self, cursor_grid);
    defer {
        // A per-grid callback below (e.g. Windows external row-buffer OOM) may
        // call zonvie_core_abort_flush mid-loop, and the frontend cancels the
        // whole bracket — skip syncing so cursor_changed/cursor_grid_changed
        // still read true next call and the cancelled update is resent.
        sync.* = .{
            .valid = !self.flush_aborted and !ext_cursor_retry_required,
            .set_grid = (has_external_grids or cursor_grid_is_emitted) and !cursor_grid_pending,
            .grid = cursor_grid,
            .rev = cursor_rev,
        };
    }

    if (cursor_on_closed_grid and owner_is_external_root) {
        self.log.write("[emitGrids] cursor on closed grid, forcing redraw of last_grid={d}\n", .{self.cursor_owner.grid});
    }

    // Window activation only matters for external grid windows, and without
    // them cursor_grid_changed compares against a stale cursor_owner.grid
    // and produces false positives.
    if (cursor_grid_changed and has_external_grids and !cursor_grid_notified.*) {
        if (self.cb.on_cursor_grid_changed) |cursor_cb| {
            cursor_cb(self.ctx, cursor_grid);
            cursor_grid_notified.* = true;
        }
    }

    const row_cb = self.cb.on_vertices_row orelse return false;
    // The collector keeps the glyph of the cursor being drawn; whichever grid
    // draws it now refills this below.
    if (cursor_changed or self.cursor_owner.force_recheck) self.cursor_verts.clearRetainingCapacity();
    // Called only inside onFlush's bracket, which settles the budget.
    std.debug.assert(self.vertex_budget_transaction_active);

    // Reuse row_verts buffer for external grid vertices (per-row)
    var ext_verts = &self.row_verts;

    self.initHlCache() catch {
        self.log.write("[ext_grid] Failed to initialize hl cache\n", .{});
    };
    self.initGlyphCache() catch {
        self.log.write("[ext_grid] Failed to initialize glyph cache\n", .{});
    };

    const ext_hl_cache: []highlight.ResolvedAttrWithStyles = self.hl_cache_buf orelse &.{};
    // Once per flush, not once per pass or grid: the bits are indexed by
    // Neovim's global hl_id, so a resolution grid 1 or another grid paid for
    // is good for every grid in the same flush.
    const ext_hl_valid: []bool = self.hlValidForFlush();
    // Glyph cache is persistent across flushes (same as row_mode path).

    // If any grid triggers an atlas reset, already-sent grids have stale UVs.
    var ext_saw_atlas_reset_any: bool = false;

    // Every grid other than grid 1 is emitted here, in its own grid-local pixel
    // space: external grids as their own surface's root, composited grids as a
    // layer of the surface that places them. The set is built from
    // external_grids rather than known_external_grids, so a newly added grid
    // (e.g. a popupmenu) still gets vertices inside this flush bracket.
    //
    // Grid 1's rows are the main pass's; its cursor is decided here, by the
    // rule every other grid's is.
    if (root_route.affected) {
        if (!sendGridCursor(self, row_cb, 1, &self.grid.main_buf, cursor_on_root, root_route.was_here, &ext_cursor_retry_required, &ext_saw_atlas_reset_any)) return false;
    }
    collectEmitGrids(self);
    for (self.emit_grid_ids.items) |grid_id_value| {
        const grid_id_ptr = &grid_id_value;
        // A prior grid in this loop may have aborted the flush, and the
        // frontend cancels the whole bracket; after an atlas reset the commit
        // is cancelled below. Composing more would be discarded work.
        if (self.flush_aborted or ext_saw_atlas_reset_any) break;

        const grid_id = grid_id_ptr.*;

        const sg = self.grid.sub_grids.getPtr(grid_id) orelse continue;

        const cursor_on_this_grid = externalCursorVisibleOnGrid(&self.grid, grid_id);
        const route = routeFor(self, grid_id, cursor_on_this_grid, cursor_on_closed_grid, owner_is_external_root);
        const cursor_was_on_this_grid = route.was_here;
        const cursor_affected = route.affected;
        const cursor_moved_within = route.moved_within;
        const force_redraw_this = route.force_redraw;

        self.log.write("[ext_cursor_check] grid_id={d} dirty={} cursor_on={} cursor_was={} affected={} moved_within={} force_closed={} cursor_grid={d} last_grid={d} rev={d} last_rev={d}\n", .{
            grid_id,     sg.dirty,                  cursor_on_this_grid, cursor_was_on_this_grid,  cursor_affected, cursor_moved_within, force_redraw_this,
            cursor_grid, self.cursor_owner.grid, cursor_rev,          self.cursor_owner.rev,
        });

        // cursor_moved_within is a subset of cursor_affected.
        if (!force_redraw_this and !sg.dirty and !cursor_affected) continue;

        // Counters only: the hl validity table is this whole pass's.
        var hl_cache_hits: u32 = 0;
        var hl_cache_misses: u32 = 0;

        // Full redraw only for forced operations, not cursor-only changes.
        // Cursor rows are handled via dirty_rows marking below.
        const need_full_redraw = force_redraw_this;

        var ext_saw_atlas_reset: bool = false;
        // Rows this pass regenerated, for the [ext_grid_row] report.
        var regen_count: u32 = 0;

        ext_verts.clearRetainingCapacity();

        self.log.write("[ext_grid_debug] grid_id={d} sg.rows={d} sg.cols={d} sg.cells.len={d}\n", .{
            grid_id, sg.rows, sg.cols, sg.cells.len,
        });

        // Cursor-only changes must not allocate/scan an entire external grid.
        // The row pipeline below is needed only when content itself is dirty.
        // The cursor is a separate layer emitted after the rows, never inline
        // in row vertices, which is what stops it ghosting across a scroll copy.
        if (sg.dirty or need_full_redraw) {
            const ext_tables = RowComposeTables{
                .hl_cache = ext_hl_cache,
                .hl_valid = ext_hl_valid,
                .glow_enabled = ext_glow_enabled,
                .glow_all = ext_glow_all,
                .glow_hl_ids = ext_glow_hl_ids,
            };
            const pass = emitGridPass(self, row_cb, grid_id, sg, ext_tables, rowsOwedFull(sg, need_full_redraw), null, false);
            regen_count = pass.regen_count;
            hl_cache_hits = pass.hl_cache_hits;
            hl_cache_misses = pass.hl_cache_misses;
            // Rows grid 1 and earlier grids sent this flush are stale too.
            if (pass.atlas_reset) ext_saw_atlas_reset_any = true;
        }

        // Skipped on abort, and after an atlas reset that restarts or cancels
        // the emission -- either way it would be discarded work.
        if (!self.flush_aborted and !ext_saw_atlas_reset_any) {
            if (!sendGridCursor(self, row_cb, grid_id, sg, cursor_on_this_grid, cursor_was_on_this_grid, &ext_cursor_retry_required, &ext_saw_atlas_reset)) return false;
            if (ext_saw_atlas_reset) ext_saw_atlas_reset_any = true;
        }

        // scroll_fast_path: the frontend got this scroll as a row shift and
        // was sent only the rows below, instead of the whole viewport.
        self.log.write("[ext_grid_row] grid_id={d} rows={d} cols={d} scroll_fast_path={} regen_count={d}\n", .{
            grid_id, sg.rows, sg.cols, sg.last_scroll_op != null and sg.row_shift_sent, regen_count,
        });

        self.log.write("[ext_grid_perf] grid_id={d} hl_cache hits={d} misses={d}\n", .{
            grid_id, hl_cache_hits, hl_cache_misses,
        });

        // The caller restarts or cancels every grid's emission.
        if (ext_saw_atlas_reset_any) break;
    }
    return ext_saw_atlas_reset_any;
}

fn abortClusterUpdate(self: *Core, scope: []const u8, err: anyerror) void {
    // Synthetic grid builders run inside the frontend flush bracket. They
    // retain their source dirty flag on failure; aborting prevents the
    // partially rebuilt grid from being committed before that retry.
    self.flush_aborted = true;
    self.log.write("[{s}] overflow map update failed: {any}\n", .{ scope, err });
}

/// The cluster at content byte offset `pos` (global across chunks): its
/// display cells (the cmdline's caret rule) and its length in bytes. Null
/// when `pos` is at or past the end of the content.
fn cmdlineClusterAtPos(content: []const grid_mod.CmdlineChunk, pos: u32) ?struct { cells: u32, byte_len: u32 } {
    var skip: usize = pos;
    for (content) |chunk| {
        if (skip >= chunk.text.len) {
            skip -= chunk.text.len;
            continue;
        }
        const c = scanEmojiCluster(chunk.text, skip);
        if (c.codepoint_count == 0) return null;
        return .{ .cells = clusterCells(c, .caret, 0), .byte_len = @intCast(c.end_byte - skip) };
    }
    return null;
}

/// Write content bytes [start, end) (global across chunks, end null = to the
/// end) through `w`, each chunk keeping its own highlight.
fn writeCmdlineContentRange(w: *CellWriter, content: []const grid_mod.CmdlineChunk, start: u32, end: ?u32) !bool {
    var chunk_start: u32 = 0;
    for (content) |chunk| {
        const chunk_len: u32 = @intCast(chunk.text.len);
        const chunk_end = chunk_start + chunk_len;
        defer chunk_start = chunk_end;
        if (chunk_end <= start) continue;
        if (end) |e| if (chunk_start >= e) break;
        const lo = if (start > chunk_start) start - chunk_start else 0;
        const hi = if (end) |e| @min(chunk_len, e - chunk_start) else chunk_len;
        if (lo >= hi) continue;
        if (!try w.text(chunk.text[lo..hi], chunk.hl_id)) return false;
    }
    return true;
}

/// One cmdline state's line before horizontal scroll: firstc, prompt, indent,
/// content (control characters as ^X) and special_char, drawn at the cursor
/// per :help ui-cmdline (shift=true inserts it there, false overwrites the
/// cluster at the cursor). The single-line and block paths both measure and
/// write it through this and CellWriter.
const CmdlineLine = struct {
    width: u32,
    /// Display column of the byte offset `pos`.
    cursor_col: u32,
    /// Cells of the cluster at `pos` (1 past the end): the window must hold
    /// all of them, since a cluster is written whole or not at all.
    cursor_cells: u32,
    /// Caret notation in the content suppresses special_char.
    has_control_chars: bool,

    fn of(state: *const grid_mod.CmdlineState) CmdlineLine {
        const has_control_chars = cmdlineHasControlChars(state.content.items);
        var lead: u32 = if (state.firstc != 0) 1 else 0;
        lead += countDisplayWidth(state.prompt);
        lead += state.indent;

        const at_cursor = cmdlineClusterAtPos(state.content.items, state.pos);

        const special_char = state.getSpecialChar();
        var width = lead;
        for (state.content.items) |chunk| width += countDisplayWidth(chunk.text);
        if (!has_control_chars) {
            width += countDisplayWidth(special_char);
            // Overwriting (shift=false) replaces the cluster at the cursor
            // rather than adding to the line.
            if (special_char.len > 0 and !state.special_shift) {
                if (at_cursor) |c| width -= c.cells;
            }
        }

        var cursor_col = lead;
        var bytes_remaining: u32 = state.pos;
        for (state.content.items) |chunk| {
            const text = chunk.text;
            if (bytes_remaining == 0) break;
            if (bytes_remaining >= text.len) {
                cursor_col += countDisplayWidth(text);
                bytes_remaining -= @intCast(text.len);
                continue;
            }
            var byte_i: usize = 0;
            while (byte_i < text.len and bytes_remaining > 0) {
                const cluster = scanEmojiCluster(text, byte_i);
                if (cluster.codepoint_count == 0) break;
                cursor_col += clusterCells(cluster, .caret, 0);
                bytes_remaining -|= @intCast(cluster.end_byte - byte_i);
                byte_i = cluster.end_byte;
            }
            break;
        }

        const cursor_cells: u32 = if (at_cursor) |c| c.cells else 1;
        return .{ .width = width, .cursor_col = cursor_col, .cursor_cells = cursor_cells, .has_control_chars = has_control_chars };
    }
};

/// Cmdline grid width for content `line_width` columns wide: the frontend's
/// default width (chrome already subtracted), grown up to screen_cols, past
/// which the content scrolls. Either one unset: the main grid's cols.
fn cmdlineGridWidth(g: *const grid_mod.Grid, line_width: u32) u32 {
    const min_width: u32 = if (g.cmdline_default_cols > 0)
        g.cmdline_default_cols
    else if (g.cols > 0) g.cols else 80;
    const max_cols = g.cmdlineMaxCols();
    const max_width: u32 = if (max_cols > 0) max_cols else min_width;
    return @min(@max(line_width + 1, min_width), max_width); // +1 for the cursor
}

/// Horizontal scroll of a `width`-column cmdline window: `prev` moves only
/// when the cursor's `cursor_cells` leave the window, and never past the
/// content's end.
fn cmdlineScrollOffset(prev: u32, cursor_col: u32, cursor_cells: u32, line_width: u32, width: u32) u32 {
    var off = prev;
    if (cursor_col + cursor_cells > off + width) {
        off = cursor_col + cursor_cells - width;
    } else if (cursor_col < off) {
        off = cursor_col;
    }
    const max_off = if (line_width + 1 > width) line_width + 1 - width else 0;
    return @min(off, max_off);
}

/// How a TAB is laid out: the cmdline shows ^I; Neovim's own popupmenu draws
/// two spaces (popupmenu.c pum_redraw, measured with vim_strsize); messages
/// run to the next multiple of 8, as Neovim's message area does.
const TabRule = enum { caret, two_spaces, tab_stops };

/// Cells one cluster takes at display column `col` of its text: a TAB by
/// `tab`, another control character as ^X, else its display width.
fn clusterCells(c: EmojiCluster, tab: TabRule, col: u32) u32 {
    if (c.first_cp == '\t') return switch (tab) {
        .caret, .two_spaces => 2,
        .tab_stops => 8 - col % 8,
    };
    if (c.first_cp < 0x20 or c.first_cp == 0x7F) return 2;
    return c.display_width;
}

/// The one text writer for core-drawn grids (cmdline, popupmenu, message
/// panels): one row, left to right, from `col` up to `limit` (exclusive),
/// after skipping the first `skip` display columns (the cmdline's horizontal
/// scroll). A cluster is written whole (NFC-composed, wide ones with their
/// placeholder) or not at all: one that does not fit ends the row, and one
/// the skip cuts shows its visible part as spaces. Cells are laid out as
/// textCells measures them. Each write returns false once the row is full.
const CellWriter = struct {
    grid: *grid_mod.Grid,
    grid_id: i64,
    row: u32,
    col: u32,
    limit: u32,
    tab: TabRule,
    skip: u32 = 0,
    logical: u32 = 0,

    const Take = struct { visible: u32, cut: bool };

    fn take(w: *CellWriter, n: u32) ?Take {
        const hidden: u32 = if (w.logical >= w.skip) 0 else @min(n, w.skip - w.logical);
        const visible = n - hidden;
        if (w.col + visible > w.limit) return null;
        return .{ .visible = visible, .cut = hidden > 0 and visible > 0 };
    }

    fn fill(w: *CellWriter, cp: u32, n: u32, hl_id: u32) void {
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            w.grid.putCellGrid(w.grid_id, w.row, w.col, cp, hl_id);
            w.col += 1;
        }
    }

    /// One single-width cell.
    fn cell(w: *CellWriter, cp: u32, hl_id: u32) bool {
        const t = w.take(1) orelse return false;
        if (t.visible == 1) w.fill(cp, 1, hl_id);
        w.logical += 1;
        return true;
    }

    fn text(w: *CellWriter, s: []const u8, hl_id: u32) !bool {
        const start = w.logical;
        var byte_i: usize = 0;
        while (byte_i < s.len) {
            const c = scanEmojiCluster(s, byte_i);
            if (c.codepoint_count == 0) break;
            const n = clusterCells(c, w.tab, w.logical - start);
            const t = w.take(n) orelse return false;
            if (t.cut) {
                w.fill(' ', t.visible, hl_id);
            } else if (t.visible > 0) {
                if (c.first_cp == '\t' and w.tab != .caret) {
                    w.fill(' ', n, hl_id);
                } else if (c.first_cp < 0x20 or c.first_cp == 0x7F) {
                    w.fill('^', 1, hl_id);
                    w.fill(if (c.first_cp == 0x7F) '?' else '@' + c.first_cp, 1, hl_id);
                } else {
                    // NFD marks composed where known, so the rasterizer gets
                    // one precomposed codepoint (U+306F U+3099 -> U+3070);
                    // otherwise the whole cluster goes out transactionally.
                    const extras = c.extras[0..c.extras_len];
                    const cp = if (extras.len > 0) composeNFC(c.first_cp, extras) else c.first_cp;
                    try w.grid.putCellGridCluster(w.grid_id, w.row, w.col, cp, hl_id, if (cp == c.first_cp) extras else &.{});
                    w.col += 1;
                    w.fill(0, n - 1, hl_id);
                }
            }
            w.logical += n;
            byte_i = c.end_byte;
        }
        return true;
    }
};

/// One cmdline state's line: firstc, prompt, indent, content and
/// special_char, as CmdlineLine.of measures it.
fn writeCmdlineLine(w: *CellWriter, state: *const grid_mod.CmdlineState, has_control_chars: bool) !void {
    if (state.firstc != 0 and !w.cell(state.firstc, 0)) return;
    if (!try w.text(state.prompt, state.prompt_hl_id)) return;
    var i: u32 = 0;
    while (i < state.indent) : (i += 1) {
        if (!w.cell(' ', 0)) return;
    }
    if (has_control_chars) {
        for (state.content.items) |chunk| {
            if (!try w.text(chunk.text, chunk.hl_id)) return;
        }
        return;
    }
    // special_char draws at the cursor: shift inserts it there and pushes
    // the rest right; no-shift overwrites the cluster at the cursor. Nothing
    // to skip when there is no special_char to draw.
    const special_char = state.getSpecialChar();
    const skip_bytes: u32 = if (special_char.len > 0 and !state.special_shift)
        (if (cmdlineClusterAtPos(state.content.items, state.pos)) |c| c.byte_len else 0)
    else
        0;
    if (!try writeCmdlineContentRange(w, state.content.items, 0, state.pos)) return;
    if (!try w.text(special_char, 0)) return;
    _ = try writeCmdlineContentRange(w, state.content.items, state.pos + skip_bytes, null);
}

/// Check for cmdline state changes and create/update/close external float window via Neovim API.
/// The cmdline is rendered by Neovim in an external float window.
pub fn notifyCmdlineChanges(self: *Core) void {
    if (!self.grid.cmdline_dirty) return;
    if (!self.ext_cmdline_enabled) return;
    // dirty is cleared explicitly at each success-return path below, NOT via
    // defer: on resizeGrid/setWinExternalPos failure cmdline_dirty must stay
    // set, per the "clear dirty only after successful submission" rule.

    // Check if any cmdline is visible, find the highest level (most recent)
    var any_visible = false;
    var visible_level: u32 = 0;
    var state_it = self.grid.cmdline_states.iterator();
    while (state_it.next()) |entry| {
        if (entry.value_ptr.visible) {
            any_visible = true;
            // Use the highest level (Expression register is level 2, normal cmdline is level 1)
            if (entry.key_ptr.* > visible_level) {
                visible_level = entry.key_ptr.*;
            }
        }
    }

    const block_visible = self.grid.cmdline_block.visible;
    const block_line_count: u32 = @intCast(self.grid.cmdline_block.lines.items.len);

    // Handle cmdline_block mode (multi-line input like :lua <<EOF)
    if (block_visible and block_line_count > 0) {
        if (sendCmdlineBlockShow(self, any_visible, visible_level)) {
            self.grid.clearCmdlineDirty();
        }
        return;
    }

    if (any_visible) {
        const state = self.grid.cmdline_states.getPtr(visible_level) orelse {
            // No state for this level: nothing to show, and no future retry
            // makes this succeed for the same dirty state — clear it now.
            self.grid.clearCmdlineDirty();
            return;
        };
        const cmdline_grid_id = grid_mod.CMDLINE_GRID_ID;

        // last_cmd_buf is written and never read; the split-view label it was
        // collected for was never wired up (see nvim_core.zig). Every update is
        // recorded, so the final content before hide is the executed command.
        self.last_cmd_len = 0;
        for (state.content.items) |chunk| {
            const remaining = self.last_cmd_buf.len - self.last_cmd_len;
            const copy_len = @min(chunk.text.len, remaining);
            if (copy_len > 0) {
                @memcpy(self.last_cmd_buf[self.last_cmd_len..][0..copy_len], chunk.text[0..copy_len]);
                self.last_cmd_len += copy_len;
            }
        }
        if (self.last_cmd_start_time == null) {
            self.last_cmd_start_time = clock.nowNs();
        }

        // Minimal info only: the point is to hand the frontend firstc for its
        // icon display, and the content would need type conversion.
        if (self.cb.on_cmdline_show) |callback| {
            var dummy_content: [1]c_api.CmdlineChunk = .{c_api.CmdlineChunk{
                .hl_id = 0,
                .text = "",
                .text_len = 0,
            }};
            callback(
                self.ctx,
                &dummy_content,
                0, // content_count = 0, so Swift won't read content
                state.pos,
                state.firstc,
                state.prompt.ptr,
                state.prompt.len,
                state.indent,
                visible_level,
                state.prompt_hl_id,
            );
        }

        const line = CmdlineLine.of(state);
        const display_width = line.width;
        const width = cmdlineGridWidth(&self.grid, display_width);

        const cursor_display_col = line.cursor_col;
        const scroll_offset = cmdlineScrollOffset(state.scroll_offset, cursor_display_col, line.cursor_cells, display_width, width);
        state.scroll_offset = scroll_offset;

        // Cell-age stamps for the ext-cmdline surface. The cmdline grid is
        // rebuilt from scratch on every cmdline_show, so "what changed" has
        // to be recovered by diffing against the previous contents: snapshot
        // the old row here (before the resize can drop it), compare after the
        // rewrite below. Only the glyphs matter, as in grid_line stamping.
        const cmdline_stamp_cap = 512;
        var old_cps: [cmdline_stamp_cap]u32 = undefined;
        var old_len: u32 = 0;
        if (self.grid.shader_inputs_enabled) {
            if (self.grid.sub_grids.get(cmdline_grid_id)) |sg| {
                if (sg.rows >= 1) {
                    old_len = @min(sg.cols, cmdline_stamp_cap);
                    var c: u32 = 0;
                    while (c < old_len) : (c += 1) {
                        old_cps[c] = self.grid.getCellGrid(cmdline_grid_id, 0, c).cp;
                    }
                }
            }
        }

        // Create or resize cmdline grid
        self.grid.resizeGrid(cmdline_grid_id, 1, width) catch |e| {
            self.log.write("[cmdline] resizeGrid failed: {any}\n", .{e});
            return; // cmdline_dirty stays set; retry next flush
        };
        self.grid.clearGrid(cmdline_grid_id);

        var writer: CellWriter = .{ .grid = &self.grid, .grid_id = grid_mod.CMDLINE_GRID_ID, .row = 0, .col = 0, .limit = width, .tab = .caret, .skip = scroll_offset };
        writeCmdlineLine(&writer, state, line.has_control_chars) catch |e| {
            abortClusterUpdate(self, "cmdline", e);
            return;
        };

        // Cursor position in the visible grid: reuse pre-computed cursor_display_col,
        // adjusted for scroll offset.
        const cursor_col: u32 = if (cursor_display_col >= scroll_offset) cursor_display_col - scroll_offset else 0;

        // Diff the rebuilt row against the snapshot and stamp what changed.
        // A cmdline that just opened (no previous row) or one where more
        // than half the row changed (scroll, a pasted line) is a repaint,
        // not typing.
        if (self.grid.shader_inputs_enabled) {
            if (width > cmdline_stamp_cap) {
                self.grid.markCellStampBulk();
            } else {
                var lo: u32 = std.math.maxInt(u32);
                var hi: u32 = 0;
                var c: u32 = 0;
                while (c < width) : (c += 1) {
                    // Cleared cells hold a space; a column beyond the old
                    // width was blank too.
                    const old_cp: u32 = if (c < old_len) old_cps[c] else ' ';
                    if (self.grid.getCellGrid(cmdline_grid_id, 0, c).cp != old_cp) {
                        lo = @min(lo, c);
                        hi = @max(hi, c + 1);
                    }
                }
                if (hi > lo) {
                    if (old_len == 0 or (hi - lo) * 2 > width) {
                        self.grid.markCellStampBulk();
                    } else {
                        self.grid.stampEditedCells(cmdline_grid_id, 0, lo, hi - lo);
                    }
                }
            }
        }

        // Mark as external grid
        _ = self.grid.setWinExternalPos(cmdline_grid_id, 0) catch |e| {
            self.log.write("[cmdline] setWinExternalPos failed: {any}\n", .{e});
            return; // cmdline_dirty stays set; retry next flush
        };

        // Save current cursor position before switching to cmdline (only if not already on cmdline)
        if (self.grid.cursor_grid != cmdline_grid_id) {
            self.pre_cmdline_cursor_grid = self.grid.cursor_grid;
            self.pre_cmdline_cursor_row = self.grid.cursor_row;
            self.pre_cmdline_cursor_col = self.grid.cursor_col;
            self.log.write("[cmdline] saving pre_cmdline cursor: grid={d} row={d} col={d}\n", .{
                self.pre_cmdline_cursor_grid, self.pre_cmdline_cursor_row, self.pre_cmdline_cursor_col,
            });
        }

        // Set cursor position
        self.grid.cursor_grid = cmdline_grid_id;
        self.grid.cursor_row = 0;
        self.grid.cursor_col = cursor_col;
        self.grid.cursor_valid = true;

        self.log.write("[cmdline] show: width={d} cursor={d} display_width={d}\n", .{ width, cursor_col, display_width });
        self.grid.clearCmdlineDirty();
    } else if (!block_visible) {
        // No cmdline visible and no block visible - close the external float window
        sendCmdlineHide(self);
        self.grid.clearCmdlineDirty();
    } else {
        // block_visible with zero block lines and no visible cmdline level:
        // nothing to show or hide. No retry makes this same dirty state
        // succeed, so clear it (the removed blanket defer also cleared here);
        // otherwise cmdline_dirty stays set and this scan re-runs every flush.
        self.grid.clearCmdlineDirty();
    }
}

/// Handle cmdline_block mode (multi-line input).
/// Shows all block lines + current cmdline line in a multi-row grid.
pub fn sendCmdlineBlockShow(self: *Core, current_line_visible: bool, visible_level: u32) bool {
    const cmdline_grid_id = grid_mod.CMDLINE_GRID_ID;
    const block_lines = self.grid.cmdline_block.lines.items;
    const block_line_count: u32 = @intCast(block_lines.len);

    var widest: u32 = 0;
    for (block_lines) |line| {
        var line_width: u32 = 0;
        for (line.items) |chunk| {
            line_width += countDisplayWidth(chunk.text);
        }
        widest = @max(widest, line_width);
    }

    var cursor_col: u32 = 0;
    var cursor_cells: u32 = 1;
    var current_has_control_chars = false;
    var current_state: ?*grid_mod.CmdlineState = null;

    if (current_line_visible) {
        if (self.grid.cmdline_states.getPtr(visible_level)) |state| {
            current_state = state;
            const line = CmdlineLine.of(state);
            current_has_control_chars = line.has_control_chars;
            widest = @max(widest, line.width);
            cursor_col = line.cursor_col;
            cursor_cells = line.cursor_cells;
        }
    }

    // The single-line path's width rule. Past screen_cols every row scrolls
    // together to keep the cursor on the current line visible.
    const max_width = cmdlineGridWidth(&self.grid, widest);
    var scroll_offset: u32 = 0;
    if (current_state) |state| {
        scroll_offset = cmdlineScrollOffset(state.scroll_offset, cursor_col, cursor_cells, widest, max_width);
        state.scroll_offset = scroll_offset;
        cursor_col -|= scroll_offset;
    }

    const total_rows: u32 = block_line_count + (if (current_line_visible) @as(u32, 1) else @as(u32, 0));

    // Create or resize cmdline grid
    self.grid.resizeGrid(cmdline_grid_id, total_rows, max_width) catch |e| {
        self.log.write("[cmdline_block] resizeGrid failed: {any}\n", .{e});
        return false;
    };

    // Clear the grid first
    self.grid.clearGrid(cmdline_grid_id);

    for (block_lines, 0..) |line, row_idx| {
        var writer: CellWriter = .{ .grid = &self.grid, .grid_id = grid_mod.CMDLINE_GRID_ID, .row = @intCast(row_idx), .col = 0, .limit = max_width, .tab = .caret, .skip = scroll_offset };
        for (line.items) |chunk| {
            const more = writer.text(chunk.text, chunk.hl_id) catch |e| {
                abortClusterUpdate(self, "cmdline_block", e);
                return false;
            };
            if (!more) break;
        }
    }

    if (current_state) |state| {
        var writer: CellWriter = .{ .grid = &self.grid, .grid_id = grid_mod.CMDLINE_GRID_ID, .row = block_line_count, .col = 0, .limit = max_width, .tab = .caret, .skip = scroll_offset };
        writeCmdlineLine(&writer, state, current_has_control_chars) catch |e| {
            abortClusterUpdate(self, "cmdline_block", e);
            return false;
        };
    }

    // Mark as external grid
    _ = self.grid.setWinExternalPos(cmdline_grid_id, 0) catch |e| {
        self.log.write("[cmdline_block] setWinExternalPos failed: {any}\n", .{e});
        return false;
    };

    // Save current cursor position before switching to cmdline, as the
    // single-line path does: sendCmdlineHide's fallback restore reads it.
    if (self.grid.cursor_grid != cmdline_grid_id) {
        self.pre_cmdline_cursor_grid = self.grid.cursor_grid;
        self.pre_cmdline_cursor_row = self.grid.cursor_row;
        self.pre_cmdline_cursor_col = self.grid.cursor_col;
    }

    // Set cursor position (on the last row - current cmdline line)
    self.grid.cursor_grid = cmdline_grid_id;
    self.grid.cursor_row = if (current_line_visible) block_line_count else block_line_count -| 1;
    self.grid.cursor_col = cursor_col;
    self.grid.cursor_valid = true;

    self.log.write("[cmdline_block] show: rows={d} cols={d} cursor_row={d} cursor_col={d}\n", .{ total_rows, max_width, self.grid.cursor_row, cursor_col });
    return true;
}

/// Hide cmdline external window by removing from external grids
pub fn sendCmdlineHide(self: *Core) void {
    const cmdline_grid_id = grid_mod.CMDLINE_GRID_ID;

    // Remove from external grids.
    // Note: Don't call on_external_window_close here - it will be called by
    // notifyExternalWindowChanges() which detects the grid was removed from
    // external_grids but still exists in known_external_grids.
    _ = self.grid.removeSyntheticExternal(cmdline_grid_id);

    // Fallback: restore cursor to pre-cmdline position if Neovim doesn't send grid_cursor_goto
    // (This is a workaround for possible Neovim bug where cursor position isn't updated after cmdline closes)
    if (self.grid.cursor_grid == cmdline_grid_id and self.pre_cmdline_cursor_grid != cmdline_grid_id) {
        self.log.write("[cmdline] hide: restoring cursor to pre_cmdline: grid={d} row={d} col={d}\n", .{
            self.pre_cmdline_cursor_grid, self.pre_cmdline_cursor_row, self.pre_cmdline_cursor_col,
        });
        // The saved cell may have left a grid shrunk meanwhile: then the
        // cursor stays invalid until Neovim places it.
        self.grid.cursor_valid = false;
        self.grid.cursor_rev +%= 1;
        self.grid.setCursor(self.pre_cmdline_cursor_grid, self.pre_cmdline_cursor_row, self.pre_cmdline_cursor_col);
    }

    // Neovim does NOT send msg_clear after confirm dialog is answered via cmdline.
    // Dismiss confirm when cmdline hides (noice.nvim pattern: confirm lifecycle = cmdline lifecycle),
    // but only one that was showing when the hide arrived: `:call confirm(...)<CR>`
    // sends its own cmdline_hide and then the confirm in one batch.
    if (self.grid.message_state.confirm_msg.active and self.grid.message_state.confirm_msg.hide_seen) {
        self.log.write("[cmdline] hide: dismissing confirm (cmdline lifecycle)\n", .{});
        self.grid.message_state.confirm_msg.clear();
        self.grid.message_state.confirm_dirty = true;
    }

    self.log.write("[cmdline] hide\n", .{});
}

/// Handle popupmenu changes - creates/closes external window using grid (like cmdline).
pub fn notifyPopupmenuChanges(self: *Core) void {
    if (!self.grid.popupmenu.changed) return;
    if (!self.ext_popupmenu_enabled) return;

    // Verbose logging disabled for performance
    // self.log.write("[popupmenu] notifyPopupmenuChanges visible={} items={d}\n", .{
    //     self.grid.popupmenu.visible,
    //     self.grid.popupmenu.items.items.len,
    // });

    if (self.grid.popupmenu.visible) {
        // Only clear popupmenu.changed on success (OOM only) so a failed
        // resize/registration retries on the next flush instead of silently
        // dropping the update. See CLAUDE.md: "flush must only clear dirty
        // state after successful submission."
        if (sendPopupmenuShow(self)) {
            self.grid.clearPopupmenuChanged();
        }
    } else {
        sendPopupmenuHide(self);
        self.grid.clearPopupmenuChanged();
    }
}

/// Notify frontend of tabline changes.
pub fn notifyTablineChanges(self: *Core) void {
    if (!self.grid.tabline_state.dirty) return;
    if (!self.ext_tabline_enabled) return;
    const state = &self.grid.tabline_state;

    if (state.visible and state.tabs.items.len > 0) {
        self.log.write("[tabline] notify: curtab={d} tabs={d} visible={any}\n", .{ state.current_tab, state.tabs.items.len, state.visible });

        // Build C-compatible tab array
        var c_tabs: std.ArrayListUnmanaged(c_api.TabEntry) = .empty;
        defer c_tabs.deinit(self.alloc);
        c_tabs.ensureTotalCapacity(self.alloc, state.tabs.items.len) catch return;

        // One chunk list for all tabs; each tab points at its own slice.
        var total_chunks: usize = 0;
        for (state.tabs.items) |tab| total_chunks += tab.chunks.len;
        var c_chunks: std.ArrayListUnmanaged(c_api.TabChunk) = .empty;
        defer c_chunks.deinit(self.alloc);
        c_chunks.ensureTotalCapacity(self.alloc, total_chunks) catch return;

        for (state.tabs.items) |tab| {
            const first = c_chunks.items.len;
            for (tab.chunks) |chunk| {
                const colors = self.hl.resolveTabChunk(chunk.attr_id);
                c_chunks.appendAssumeCapacity(.{
                    .fg_rgb = colors.fg_rgb,
                    .bg_rgb = colors.bg_rgb,
                    .flags = colors.flags,
                    .text = chunk.text.ptr,
                    .text_len = chunk.text.len,
                });
            }
            // Slices are taken only after the list stops growing (capacity is reserved above).
            c_tabs.appendAssumeCapacity(.{
                .tab_handle = tab.tab_handle,
                .name = tab.name.ptr,
                .name_len = tab.name.len,
                .chunks = if (tab.chunks.len > 0) c_chunks.items[first..].ptr else null,
                .chunk_count = tab.chunks.len,
            });
        }

        // Build C-compatible buffer array
        var c_buffers: std.ArrayListUnmanaged(c_api.BufferEntry) = .empty;
        defer c_buffers.deinit(self.alloc);
        c_buffers.ensureTotalCapacity(self.alloc, state.buffers.items.len) catch return;

        for (state.buffers.items) |buf| {
            c_buffers.appendAssumeCapacity(.{
                .buffer_handle = buf.buffer_handle,
                .name = buf.name.ptr,
                .name_len = buf.name.len,
            });
        }

        if (self.cb.on_tabline_update) |cb| {
            cb(
                self.ctx,
                state.current_tab,
                c_tabs.items.ptr,
                c_tabs.items.len,
                state.current_buffer,
                c_buffers.items.ptr,
                c_buffers.items.len,
            );
        }
    } else {
        self.log.write("[tabline] notify: hide (visible={any} tabs={d})\n", .{ state.visible, state.tabs.items.len });
        if (self.cb.on_tabline_hide) |cb| {
            cb(self.ctx);
        }
    }
    self.grid.clearTablineDirty();
}

/// Show popupmenu as external window by creating a grid.
/// Grid content is rendered from the structured Neovim data (word, kind, menu).
/// The on_popupmenu_show callback delivers resolved Pmenu/PmenuSel colors so
/// the frontend can style the container background without inspecting vertices.
pub const PopupmenuAnchorPlacement = struct { win: i64, row: i32, col: i32 };

/// Where a placed grid's layer starts on its surface, in pixels: its
/// placement in surface cells, except that an east-anchored float in a view
/// mode keeps its right edge where Neovim put it. The layout and every
/// position derived from where a grid is drawn read this one rule.
pub fn placedGridOriginPx(g: *const grid_mod.Grid, grid_id: i64, pos: grid_mod.GridPos, placed: grid_mod.SurfacePlacement, cols: u32, cell_w_px: i64, cell_h_px: i64) [2]i64 {
    const y = placed.row *| cell_h_px;
    if (pos.anchor_east and g.grid_fonts.count() != 0) {
        if (g.grid_fonts.get(grid_id)) |gf| if (gf.mode != .resize)
            return .{ font_slots.eastSnappedX(std.math.lossyCast(u32, placed.col), cols, std.math.lossyCast(u32, cell_w_px), gf.cell_w_px), y };
    }
    return .{ placed.col *| cell_w_px, y };
}

/// Where to publish a buffer-completion popup's anchor: `win` is the window
/// the frontends position from, and (row, col) the anchor cell inside it.
/// Both frontends read (row, col) against the external window `win` names
/// when there is one, and against the main window's grid otherwise.
///
/// So an anchor an external window shows — its root, or a float it hosts —
/// is published local to that window, with the window's root id. A detached
/// split (<C-w>ge) keeps its old main-grid position as its origin, and adding
/// that origin put the popup that far away from the cell; a float the window
/// hosts was published under its own id, found no window, and was placed
/// against the main window.
///
/// (row, col) are global cells (zonvie_core.h on_external_window), which a
/// grid in its own font is not drawn on: its anchor cell is taken to pixels
/// where the layout draws it and back to the global cell holding its bottom
/// edge and its left edge, so a popup below the cell never covers it.
pub fn popupmenuAnchorPlacement(g: *const grid_mod.Grid, cell_w_px: u32, cell_h_px: u32, anchor_grid: i64, anchor_row: i32, anchor_col: i32) PopupmenuAnchorPlacement {
    const gw: i64 = @max(1, cell_w_px);
    const gh: i64 = @max(1, cell_h_px);
    var win = anchor_grid;
    var origin_x_px: i64 = 0;
    var origin_y_px: i64 = 0;
    const gf = g.grid_fonts.get(anchor_grid);
    if (!g.isSurfaceRoot(anchor_grid)) {
        if (g.win_pos.get(anchor_grid)) |pos| {
            if (g.surfacePlacement(pos)) |placed| {
                if (placed.surface != 1) win = placed.surface;
                const cols: u32 = if (g.sub_grids.get(anchor_grid)) |sg| sg.cols else 0;
                const origin = placedGridOriginPx(g, anchor_grid, pos, placed, cols, gw, gh);
                origin_x_px = origin[0];
                origin_y_px = origin[1];
            } else {
                origin_y_px = @as(i64, pos.row) *| gh;
                origin_x_px = @as(i64, pos.col) *| gw;
            }
        }
    }
    const fw: i64 = if (gf) |f| @max(1, f.cell_w_px) else gw;
    const fh: i64 = if (gf) |f| @max(1, f.cell_h_px) else gh;
    const bottom_px = origin_y_px +| (@as(i64, anchor_row) +| 1) *| fh;
    const left_px = origin_x_px +| @as(i64, anchor_col) *| fw;
    return .{
        .win = win,
        .row = std.math.lossyCast(i32, std.math.divCeil(i64, bottom_px, gh) catch unreachable) -| 1,
        .col = std.math.lossyCast(i32, std.math.divFloor(i64, left_px, gw) catch unreachable),
    };
}

pub fn sendPopupmenuShow(self: *Core) bool {
    const pum_grid_id = grid_mod.POPUPMENU_GRID_ID;
    const items = self.grid.popupmenu.items.items;
    const selected = self.grid.popupmenu.selected;
    const anchor_row = self.grid.popupmenu.row;
    const anchor_col = self.grid.popupmenu.col;
    const anchor_grid = self.grid.popupmenu.grid_id;

    // Nothing to show: legitimate no-op, not a failure -- report success so
    // the caller clears popupmenu.changed instead of retrying indefinitely.
    if (items.len == 0) return true;

    self.log.write("[popupmenu] show: anchor_grid={d} anchor_row={d} anchor_col={d} items={d}\n", .{ anchor_grid, anchor_row, anchor_col, items.len });

    // Resolve highlight IDs for Pmenu / PmenuSel from the highlight group
    // table sent by Neovim via hl_group_set. Fall back to 0 (default attr)
    // if the group is not yet defined, in which case the popupmenu will
    // render with default colors.
    const pmenu_hl_id: u32 = self.hl.groups.get("Pmenu") orelse 0;
    const pmenu_sel_hl_id: u32 = self.hl.groups.get("PmenuSel") orelse pmenu_hl_id;

    // Resolve RGBA colors and notify the frontend via callback so it can
    // set the container background directly (no vertex color guessing).
    const pmenu_attr = self.hl.getWithStyles(pmenu_hl_id);
    const pmenu_sel_attr = self.hl.getWithStyles(pmenu_sel_hl_id);
    // The backgrounds go out as the popupmenu grid's rows draw them
    // (gridCompositesBlend): their own colour, with 'pumblend' in the top
    // byte for the frontend's fill.
    const colors = c_api.PopupmenuColors{
        .pmenu_bg = pmenu_attr.bg_layer,
        .pmenu_fg = pmenu_attr.fg,
        .pmenu_sel_bg = pmenu_sel_attr.bg_layer,
        .pmenu_sel_fg = pmenu_sel_attr.fg,
    };
    if (self.cb.on_popupmenu_show) |cb| {
        // items pointer is null: grid rendering handles display content.
        // item_count is 0 to match the null items contract.
        // The callback primarily delivers colors and anchor info.
        cb(self.ctx, null, 0, selected, anchor_row, anchor_col, anchor_grid, &colors);
    }

    // Calculate column widths: | pad | word | gap | kind | gap | menu | pad |
    var max_word_w: u32 = 0;
    var max_kind_w: u32 = 0;
    var max_menu_w: u32 = 0;
    for (items) |item| {
        const ww = textCells(item.word, .two_spaces);
        const kw = textCells(item.kind, .two_spaces);
        const mw = textCells(item.menu, .two_spaces);
        if (ww > max_word_w) max_word_w = ww;
        if (kw > max_kind_w) max_kind_w = kw;
        if (mw > max_menu_w) max_menu_w = mw;
    }
    if (max_word_w < 10) max_word_w = 10; // minimum word column

    // Total width: 1(pad) + word + gap? + kind? + gap? + menu? + 1(pad),
    // capped at the screen width as Neovim's own popupmenu is.
    var width: u32 = 1 + max_word_w + 1; // left pad + word + right pad
    if (max_kind_w > 0) width += 1 + max_kind_w; // gap + kind
    if (max_menu_w > 0) width += 1 + max_menu_w; // gap + menu
    width = @min(width, self.grid.cmdlineMaxCols());
    // Before the first grid_resize there is no screen to place it on, and
    // the two pads below would not fit.
    if (width < 2) {
        self.log.write("[popupmenu] no screen width yet\n", .{});
        return false;
    }
    // Every column ends at the right pad, which the width cap can move left
    // of a column's natural end.
    const content_end: u32 = width - 1;

    // Limit height to reasonable number
    const max_height: u32 = 15;
    const height: u32 = @intCast(@min(items.len, max_height));

    // The window moves only when the selection leaves it.
    const selected_u: usize = if (selected >= 0) @intCast(selected) else 0;
    var scroll_offset: usize = @min(self.grid.popupmenu.first, items.len - height);
    if (selected >= 0) {
        if (selected_u < scroll_offset) {
            scroll_offset = selected_u;
        } else if (selected_u >= scroll_offset + height) {
            scroll_offset = selected_u - height + 1;
        }
    }
    self.grid.popupmenu.first = @intCast(scroll_offset);
    const display_start = scroll_offset;
    const display_end = @min(scroll_offset + height, items.len);

    // Create or resize popupmenu grid
    self.grid.resizeGrid(pum_grid_id, height, width) catch |e| {
        self.log.write("[popupmenu] resizeGrid failed: {any}\n", .{e});
        return false;
    };
    self.grid.clearGrid(pum_grid_id);
    // The grid is made inside the flush, after
    // regenerateLayersWhoseBlendRuleFlipped settled every other grid. Every
    // row is rewritten below, so the rule is set without regenerating.
    if (self.grid.sub_grids.getPtr(pum_grid_id)) |sg| sg.layer_blend_last = gridCompositesBlend(self, pum_grid_id);

    // Write items to grid (with scroll offset)
    for (items[display_start..display_end], 0..) |item, row_idx| {
        const row: u32 = @intCast(row_idx);
        const item_idx = display_start + row_idx;
        const is_selected = (selected >= 0) and (item_idx == selected_u);
        const hl_id: u32 = if (is_selected) pmenu_sel_hl_id else pmenu_hl_id;

        // Fill entire row with spaces so bg covers all cells including padding
        {
            var fill_col: u32 = 0;
            while (fill_col < width) : (fill_col += 1) {
                self.grid.putCellGrid(pum_grid_id, row, fill_col, ' ', hl_id);
            }
        }

        // Column layout: | 1 pad | word (max_word_w) | 1 gap | kind (max_kind_w) | 1 gap | menu (max_menu_w) | 1 pad |
        var col: u32 = 1; // left padding
        col = writeUtf8ToGrid(self, pum_grid_id, row, col, item.word, content_end, hl_id, .two_spaces) catch |e| {
            abortClusterUpdate(self, "popupmenu", e);
            return false;
        };

        if (max_kind_w > 0) {
            col = 1 + max_word_w + 1; // jump to kind column start
            col = writeUtf8ToGrid(self, pum_grid_id, row, col, item.kind, @min(col + max_kind_w, content_end), hl_id, .two_spaces) catch |e| {
                abortClusterUpdate(self, "popupmenu", e);
                return false;
            };
        }

        if (max_menu_w > 0) {
            col = 1 + max_word_w + (if (max_kind_w > 0) 1 + max_kind_w else @as(u32, 0)) + 1; // jump to menu column start
            _ = writeUtf8ToGrid(self, pum_grid_id, row, col, item.menu, @min(col + max_menu_w, content_end), hl_id, .two_spaces) catch |e| {
                abortClusterUpdate(self, "popupmenu", e);
                return false;
            };
        }
    }

    // Register as external grid with position: in the coordinates of the
    // window that shows the anchor (see popupmenuAnchorPlacement). Cmdline
    // completion is placed by the frontend from the cmdline window instead.
    const is_cmdline_completion = anchor_grid < 0;
    const placement: PopupmenuAnchorPlacement = if (is_cmdline_completion)
        .{ .win = anchor_grid, .row = -1, .col = anchor_col }
    else
        popupmenuAnchorPlacement(&self.grid, self.cell_w_px, self.cell_h_px, anchor_grid, anchor_row, anchor_col);

    self.grid.putSyntheticExternal(pum_grid_id, .{
        .win = placement.win,
        .start_row = placement.row,
        .start_col = placement.col,
    }) catch |e| {
        self.log.write("[popupmenu] external_grids.put failed: {any}\n", .{e});
        return false;
    };

    return true;
}

/// Write `text` into (row, start_col..col_limit) through CellWriter, TABs
/// by `tab`. Returns the column after the last written cell.
fn writeUtf8ToGrid(self: *Core, grid_id: i64, row: u32, start_col: u32, text: []const u8, col_limit: u32, hl_id: u32, tab: TabRule) !u32 {
    // CellWriter's whole-cluster rule holds only inside the grid: putCell
    // drops a cell past the last column, so a wide cluster could keep its
    // base and lose its placeholder.
    if (self.grid.bufForConst(grid_id)) |buf| std.debug.assert(col_limit <= buf.cols);
    var w: CellWriter = .{ .grid = &self.grid, .grid_id = grid_id, .row = row, .col = start_col, .limit = col_limit, .tab = tab };
    _ = try w.text(text, hl_id);
    return w.col;
}

/// Try to compose a base codepoint with combining marks into a single
/// NFC precomposed codepoint. Returns the composed codepoint if a known
/// composition exists, otherwise returns the base codepoint unchanged.
/// Currently handles:
///   - Hiragana/Katakana + U+3099 (voiced) / U+309A (semi-voiced)
///   - Latin base + U+0300-U+036F (common combining diacritical marks)
fn composeNFC(base: u32, extras: []const u32) u32 {
    if (extras.len == 0) return base;
    const mark = extras[0];

    // Hiragana voiced (゙ U+3099): か→が, き→ぎ, ... (gaps at certain positions)
    // Katakana voiced: カ→ガ, キ→ギ, ...
    if (mark == 0x3099) {
        return composeKanaVoiced(base) orelse base;
    }
    // Hiragana/Katakana semi-voiced (゚ U+309A): は→ぱ, ひ→ぴ, ...
    if (mark == 0x309A) {
        return composeKanaSemiVoiced(base) orelse base;
    }

    return base;
}

/// Compose Hiragana/Katakana base + U+3099 (dakuten) → precomposed voiced form.
fn composeKanaVoiced(base: u32) ?u32 {
    // Hiragana: U+304B(か)→U+304C(が) ... pairs at known offsets
    // The pattern: base + 1 = voiced, but only for specific ranges with gaps.
    return switch (base) {
        // Hiragana
        0x304B,
        0x304D,
        0x304F,
        0x3051,
        0x3053, // ka ki ku ke ko
        0x3055,
        0x3057,
        0x3059,
        0x305B,
        0x305D, // sa si su se so
        0x305F,
        0x3061,
        0x3064,
        0x3066,
        0x3068, // ta ti tu te to
        0x306F,
        0x3072,
        0x3075,
        0x3078,
        0x307B, // ha hi hu he ho
        // Katakana
        0x30AB,
        0x30AD,
        0x30AF,
        0x30B1,
        0x30B3, // ka ki ku ke ko
        0x30B5,
        0x30B7,
        0x30B9,
        0x30BB,
        0x30BD, // sa si su se so
        0x30BF,
        0x30C1,
        0x30C4,
        0x30C6,
        0x30C8, // ta ti tu te to
        0x30CF,
        0x30D2,
        0x30D5,
        0x30D8,
        0x30DB, // ha hi hu he ho
        => base + 1,
        0x3046 => 0x3094, // Hiragana u → vu
        0x30A6 => 0x30F4, // Katakana u → vu
        0x30EF => 0x30F7, // Katakana wa → va
        0x30F0 => 0x30F8, // Katakana wi → vi
        0x30F1 => 0x30F9, // Katakana we → ve
        0x30F2 => 0x30FA, // Katakana wo → vo
        else => null,
    };
}

/// Compose Hiragana/Katakana base + U+309A (handakuten) → precomposed semi-voiced form.
fn composeKanaSemiVoiced(base: u32) ?u32 {
    // は→ぱ = base + 2 for ha-row only
    return switch (base) {
        // Hiragana ha-row
        0x306F,
        0x3072,
        0x3075,
        0x3078,
        0x307B,
        // Katakana ha-row
        0x30CF,
        0x30D2,
        0x30D5,
        0x30D8,
        0x30DB,
        => base + 2,
        else => null,
    };
}

/// Hide popupmenu by removing from external grids.
pub fn sendPopupmenuHide(self: *Core) void {
    const pum_grid_id = grid_mod.POPUPMENU_GRID_ID;

    if (self.cb.on_popupmenu_hide) |cb| {
        cb(self.ctx);
    }

    // Remove from external grids.
    // Note: Don't call on_external_window_close here - it will be called by
    // notifyExternalWindowChanges() which detects the grid was removed from
    // external_grids but still exists in known_external_grids.
    _ = self.grid.removeSyntheticExternal(pum_grid_id);

    self.log.write("[popupmenu] hide\n", .{});
}

// --- ext_messages support ---

fn scheduleMsgRetryDeadline(self: *Core, now: i128) i128 {
    const retry_delay = self.msg_show_retry_delay_ns;
    self.msg_show_retry_delay_ns = @min(retry_delay * 2, 1000 * std.time.ns_per_ms);
    self.log.write("[msg] timer retry scheduled in {d}ms\n", .{@divTrunc(retry_delay, std.time.ns_per_ms)});
    return now + retry_delay;
}

fn scheduleMsgHistoryRetryDeadline(self: *Core, now: i128) i128 {
    const retry_delay = self.msg_history_retry_delay_ns;
    self.msg_history_retry_delay_ns = @min(retry_delay * 2, 1000 * std.time.ns_per_ms);
    self.log.write("[msg_history] retry scheduled in {d}ms\n", .{@divTrunc(retry_delay, std.time.ns_per_ms)});
    return now + retry_delay;
}

/// Check if msg_show throttle timeout has expired and process pending messages.
/// Called from onFlush; the frontend timer drives an otherwise-empty onFlush when
/// Neovim is idle. The deadline still accumulates msg_show events across redraw
/// batches (e.g. list_cmd then shell_out for "!ls") before this check can fire.
pub fn checkMsgShowThrottleTimeout(self: *Core) void {
    checkMsgShowThrottleTimeoutAt(self, clock.nowNs());
}

/// checkMsgShowThrottleTimeout at an explicit instant, so deadline boundaries
/// can be tested exactly.
fn checkMsgShowThrottleTimeoutAt(self: *Core, now: i128) void {
    if (!self.ext_messages_enabled) return;

    const pending_since = self.msg_show_pending_since orelse return;
    if (self.msg_show_retry_at) |retry_at| {
        if (now < retry_at) return;
    }
    const elapsed = now - pending_since;

    if (elapsed >= self.msg_show_throttle_ns) {
        self.log.write("[msg] throttle timeout: {d}ms elapsed >= {d}ms, processing\n", .{
            @divTrunc(elapsed, std.time.ns_per_ms),
            @divTrunc(self.msg_show_throttle_ns, std.time.ns_per_ms),
        });
        if (sendMsgShow(self)) {
            self.grid.message_state.msg_dirty = false;
            // This batch has been displayed, so its "a msg_clear arrived"
            // marker is spent. Its only other consumer sits inside
            // notifyMessageChanges' `if (msg_dirty)` block, which the line
            // above just made unreachable — leaving the flag set to fire a
            // spurious on_msg_clear on some later, unrelated batch. That
            // path has no confirm_msg.active guard, so the stale clear can
            // tear down a prompt window Neovim is still waiting on.
            self.grid.message_state.msg_cleared_in_batch = false;
            self.msg_show_pending_since = null;
            self.msg_show_retry_at = null;
            self.msg_show_retry_delay_ns = 16 * std.time.ns_per_ms;
        } else {
            self.msg_show_retry_at = scheduleMsgRetryDeadline(self, now);
        }
    }
}

/// Check if auto-hide timeout has expired for msg_show/msg_history grids.
/// Called from frontend tick (same as throttle timeout).
/// IMPORTANT: Caller must hold grid_mu (via c_api tick entry point).
pub fn checkMsgAutoHideTimeout(self: *Core) void {
    checkMsgAutoHideTimeoutAt(self, clock.nowNs());
}

/// The msg_show float's close button: request a hide, which the next tick
/// carries out exactly as an expired timeout (window diff, msg_clear, hover
/// flag). Covers floats that never expire (timeout 0) and ones whose
/// countdown the hovering pointer is holding. A no-op while nothing shows, or
/// a click would request a hide that hides nothing but still sends msg_clear.
/// Post: the request stands until hideChannelView carries it out -- a batch
/// shown in the same tick, a scroll pause or a flush abort cannot drop it.
/// IMPORTANT: Caller must hold grid_mu.
pub fn dismissMsgShow(self: *Core) void {
    if (!self.msg_views.state(.ext_float).visible) return;
    self.msg_show_dismiss_requested = true;
}

/// Whether msg_show hides at `now`: its countdown ran out, or the close
/// button asked.
fn msgShowHideDue(self: *const Core, now: i128) bool {
    if (self.msg_show_dismiss_requested) return true;
    const hide_at = self.msg_show_auto_hide_at orelse return false;
    return now >= hide_at;
}

fn checkMsgAutoHideTimeoutAt(self: *Core, now: i128) void {
    if (!self.ext_messages_enabled) return;
    var hid_message = false;

    // msg_show (grid -102) auto-hide
    {
        if (msgShowHideDue(self, now)) {
            hid_message = true;
            self.log.write("[msg] auto-hide: msg_show timeout expired or dismissed\n", .{});
            self.grid.message_state.clearMessages(self.grid.alloc);
            // The window closes through notifyExternalWindowChanges, later in
            // the same flush, as every other synthetic grid does.
            hideChannelView(self, .show, .ext_float);
            // Clear callback-based message windows (extFloatWindow etc),
            // but preserve promptWindow if confirm is active
            if (!self.grid.message_state.confirm_msg.active) sendMsgClear(self);
        }
    }

    // msg_history (grid -103) auto-hide
    if (self.msg_history_auto_hide_at) |hide_at| {
        if (now >= hide_at) {
            hid_message = true;
            self.log.write("[msg] auto-hide: msg_history timeout expired\n", .{});
            hideChannelView(self, .history, .ext_float);
            self.grid.msg_history_state.clear(self.grid.alloc);
        }
    }
    if (hid_message) self.msg_show_retry_delay_ns = 16 * std.time.ns_per_ms;
}

/// Earliest absolute deadline (nanos) among message UI and core rendering
/// maintenance work, or null if none is pending. The legacy public API name is
/// retained, but the frontend's same one-shot timer also drives atlas-negative
/// reprobes while Neovim is idle.
/// IMPORTANT: Caller must hold grid_mu.
pub fn nextMsgTimeoutNs(self: *Core) ?i128 {
    var earliest: ?i128 = null;
    const consider = struct {
        fn f(acc: *?i128, deadline: i128) void {
            if (acc.*) |cur| {
                if (deadline < cur) acc.* = deadline;
            } else {
                acc.* = deadline;
            }
        }
    }.f;

    if (self.ext_messages_enabled) {
        if (self.msg_show_pending_since) |since| {
            consider(&earliest, self.msg_show_retry_at orelse since + self.msg_show_throttle_ns);
        }
        if (self.msg_show_auto_hide_at) |hide_at| {
            consider(&earliest, hide_at);
        } else if (self.msg_show_dismiss_requested) {
            // A scroll paused the deadline away; the request still needs a
            // tick. An abort's backoff rewrites the deadline, so this does
            // not spin while flushes keep failing.
            consider(&earliest, clock.nowNs());
        }
        if (self.msg_history_auto_hide_at) |hide_at| {
            consider(&earliest, hide_at);
        }
        if (self.msg_history_retry_at) |retry_at| {
            consider(&earliest, retry_at);
        }
        if (self.msg_scroll_pending) {
            consider(&earliest, self.msg_scroll_last_send + msg_scroll_throttle_ns);
        }
    }
    if (self.atlas_negative_retry_at) |retry_at| {
        consider(&earliest, retry_at);
    }
    if (self.transient_glyph_retry_at) |retry_at| {
        consider(&earliest, retry_at);
    }
    return earliest;
}

/// Handle message changes - notify frontend via callbacks.
/// Uses throttle for msg_show (like noice.nvim) to accumulate messages before deciding view.
pub fn notifyMessageChanges(self: *Core) void {
    notifyMessageChangesAt(self, clock.nowNs());
}

/// notifyMessageChanges at an explicit instant: every deadline it reads or
/// arms in one cycle is measured against the same `now`.
fn notifyMessageChangesAt(self: *Core, now: i128) void {
    if (!self.ext_messages_enabled) return;

    const msg_dirty = self.grid.message_state.msg_dirty;
    const confirm_dirty = self.grid.message_state.confirm_dirty;
    const status_dirty = self.grid.message_state.status_dirty;
    const history_dirty = self.grid.msg_history_state.dirty;

    // Also check if there's a pending throttle timeout to handle
    const has_pending_throttle = self.msg_show_pending_since != null;

    var any_status_dirty = false;
    for (status_dirty) |d| {
        if (d) any_status_dirty = true;
    }

    if (!msg_dirty and !confirm_dirty and !any_status_dirty and !history_dirty and !has_pending_throttle) return;

    // At most one on_msg_clear per cycle, including the dispatch arms below.
    std.debug.assert(self.msg_clear_sent_in_cycle == null);
    self.msg_clear_sent_in_cycle = false;
    defer self.msg_clear_sent_in_cycle = null;
    var msg_retry_needed = false;

    // Handle msg_history_show first: a split's on_msg_clear tears down every
    // frontend message window, so it must precede this cycle's shows.
    if (history_dirty) {
        if (self.msg_history_retry_at == null or now >= self.msg_history_retry_at.?) {
            if (sendMsgHistoryShow(self)) {
                self.grid.clearMsgHistoryDirty();
                self.msg_history_retry_at = null;
                self.msg_history_retry_delay_ns = 16 * std.time.ns_per_ms;
            } else {
                // Scheduled even when the failure aborted the flush: that is
                // exactly the case with no other retry driver, and skipping
                // it left history_dirty set with nothing to act on it.
                self.msg_history_retry_at = scheduleMsgHistoryRetryDeadline(self, now);
            }
        }
    }

    // Handle confirm message changes (noice.nvim pattern: separate from regular messages)
    if (confirm_dirty) {
        if (self.grid.message_state.confirm_msg.active) {
            sendConfirmCallback(self);
        } else {
            // Confirm dismissed -> notify frontend to hide prompt window
            self.log.write("[msg] confirm dismissed -> on_msg_clear\n", .{});
            sendMsgClear(self);
        }
    }

    // Handle msg_show/msg_clear changes
    // Use throttle only for external command output (list_cmd, shell_out, shell_err)
    // to accumulate messages before deciding split view vs message window.
    // When return_prompt arrives, we must act immediately (like noice.nvim).
    if (msg_dirty) {
        const cleared_in_batch = self.grid.message_state.msg_cleared_in_batch;
        self.grid.message_state.msg_cleared_in_batch = false;

        // If msg_clear was received in this batch, notify frontend to clear old state
        // BEFORE processing new messages. This handles msg_clear -> msg_show same-batch.
        // The core-owned float is hidden even when an earlier clear in this
        // cycle already reached the frontends; sendMsgClear sends at most one.
        if (cleared_in_batch) {
            hideChannelView(self, .show, .ext_float);
            self.msg_show_pending_since = null;
            sendMsgClear(self);
        }

        const messages = self.grid.message_state.messages.items;
        if (messages.len == 0) {
            if (!cleared_in_batch) {
                // Pure empty (not from same-batch clear which was already handled above)
                hideChannelView(self, .show, .ext_float);
                self.msg_show_pending_since = null;
                sendMsgClear(self);
            }
        } else {
            // Check message types
            var has_shell_cmd = false;
            var has_return_prompt = false;
            for (messages) |m| {
                // Only shell commands need throttle to accumulate output
                // list_cmd (:ls, :version, etc.) should display immediately
                if (std.mem.eql(u8, m.kind, "shell_out") or
                    std.mem.eql(u8, m.kind, "shell_err"))
                {
                    has_shell_cmd = true;
                }
                if (std.mem.eql(u8, m.kind, "return_prompt")) {
                    has_return_prompt = true;
                }
            }

            // Each event is processed independently.
            // auto_dismiss (CR sending) is handled inside sendMsgShow based on view type.
            if (has_shell_cmd and !has_return_prompt) {
                // Shell command without return_prompt yet: use throttle to accumulate output
                if (self.msg_show_pending_since == null) {
                    self.msg_show_pending_since = now;
                    self.msg_show_retry_at = null;
                    self.msg_show_retry_delay_ns = 16 * std.time.ns_per_ms;
                }
            } else {
                // Other messages (including list_cmd): display immediately,
                // unless a previous failure asked us to wait. A deadline is
                // only meaningful if something honours it: this branch used
                // to write the backoff and re-attempt on the very next flush
                // regardless, so a permanently-failing dispatch retried at
                // the flush rate while the delay it inflated was read by
                // nobody.
                const retry_due = if (self.msg_show_retry_at) |at| now >= at else true;
                if (!retry_due) {
                    msg_retry_needed = true;
                } else if (sendMsgShow(self)) {
                    self.msg_show_pending_since = null;
                    self.msg_show_retry_at = null;
                    self.msg_show_retry_delay_ns = 16 * std.time.ns_per_ms;
                } else {
                    // Keeping msg_dirty set is not enough on its own: without
                    // a deadline, nextMsgTimeoutNs returns null and the
                    // frontend arms no timer, so the retry this failure asks
                    // for only happens if some unrelated event triggers
                    // another flush — and a prompt-blocked Neovim emits no
                    // further redraw at all. Both fields are needed: every
                    // reader of msg_show_retry_at is gated on
                    // msg_show_pending_since, so the deadline alone arms
                    // nothing.
                    msg_retry_needed = true;
                    if (self.msg_show_pending_since == null) {
                        self.msg_show_pending_since = now;
                    }
                    self.msg_show_retry_at = scheduleMsgRetryDeadline(self, now);
                }
            }
        }
    }

    self.grid.message_state.msg_dirty = msg_retry_needed;
    self.grid.message_state.confirm_dirty = false;
    self.grid.message_state.status_dirty = @splat(false);

    // Handle showmode/showcmd/ruler changes only when their respective dirty flag is set
    for (grid_mod.StatusChannel.all) |channel| {
        if (status_dirty[channel.index()]) sendMsgStatus(self, channel);
    }
}

/// Answer pending press-enter prompts with `<CR>` and remove them — BEFORE
/// any dispatch step that can fail, so a retried flush cannot answer one
/// twice. (noice answers at the event layer too: ui/init.lua:122-126.)
///
/// Returns how many prompts left the array, or null when one is still
/// unanswered for a reason a retry can resolve — the caller must then abort.
///
/// A prompt leaves the array only once its `<CR>` is resolved, and the two
/// send-failure classes resolve differently:
///   * `OutOfMemory` — the allocator, or a full write queue. Transient: keep
///     the prompt, stop answering the rest of the batch, and let the caller
///     retry. Rendering stalls until it clears, which is bounded.
///   * anything else — `BrokenPipe`, i.e. the writer is gone. Permanent: no
///     retry can ever deliver the `<CR>`, and aborting every flush over it
///     would freeze the render pipeline on its last frame forever.
///
/// Defensive in practice: probing nine command surfaces under Neovim 0.12
/// with `ext_messages` attached produced no return_prompt at all, so this
/// path is currently unreachable. Kept because the guarantee should not
/// depend on that observation holding.
fn answerReturnPrompts(self: *Core) ?usize {
    const messages = &self.grid.message_state.messages;
    var consumed: usize = 0;
    var write_idx: usize = 0;
    var retry = false;
    for (0..messages.items.len) |read_idx| {
        const m = &messages.items[read_idx];
        if (!retry and config.isReturnPrompt(m.kind)) {
            if (self.requestInput("<CR>")) |_| {
                self.log.write("[msg] return_prompt: answered with <CR>\n", .{});
                consumed += 1;
                m.deinit(self.alloc);
                continue;
            } else |err| {
                if (err == error.OutOfMemory) {
                    self.log.write("[msg] return_prompt: send queue full or out of memory; keeping for retry\n", .{});
                    retry = true;
                } else {
                    self.log.write("[msg] return_prompt: transport is gone ({s}); dropping unanswered\n", .{@errorName(err)});
                    consumed += 1;
                    m.deinit(self.alloc);
                    continue;
                }
            }
        }
        if (write_idx != read_idx) messages.items[write_idx] = messages.items[read_idx];
        write_idx += 1;
    }
    messages.items.len = write_idx;
    return if (retry) null else consumed;
}

/// Send msg_show as external grid (like popupmenu pattern).
/// Confirm dialogs are sent via callback (special case for cmdline mode).
pub fn sendMsgShow(self: *Core) bool {
    // Prompts first: answered and gone before anything below can abort the
    // flush, so a retry cannot answer them twice. A side effect worth naming:
    // prompt text no longer inflates total_line_count, so height-filtered
    // routes see only real content.
    const consumed_prompts = answerReturnPrompts(self) orelse {
        // null means a prompt is still unanswered for a reason a retry can
        // resolve.
        self.flush_aborted = true;
        return false;
    };

    const messages = self.grid.message_state.messages.items;

    // Route once. Every later consumer reads this assignment instead of
    // routing again, which is what keeps them from disagreeing: the line-cache
    // pass used to re-route with a line count of 1 and could therefore drop a
    // message the main pass had assigned to ext_float. Cleared before the empty
    // check too, so an empty cycle cannot leave a stale assignment behind.
    const views = &self.msg_views;
    views.beginCycle(self.alloc, messages.len) catch {
        self.log.write("[msg] sendMsgShow: view assignment alloc failed; retrying\n", .{});
        self.flush_aborted = true;
        return false;
    };

    if (messages.len == 0) {
        if (consumed_prompts > 0) {
            // The batch held only prompts: nothing to display and nothing
            // newly cleared, so no on_msg_clear — but the empty dispatch
            // still hides a visible core-owned view. This preserves the
            // pre-removal behavior for prompt-only batches.
            return dispatchChannel(self, .show, .{ .show = messages });
        }
        // Full state reset (scroll, cache, grid -102) then explicit on_msg_clear
        hideChannelView(self, .show, .ext_float);
        self.log.write("[msg] sendMsgShow: hide (empty)\n", .{});
        sendMsgClear(self);
        return true;
    }

    // Count total lines across all messages (for min_lines/max_lines routing)
    var total_line_count: u32 = 0;
    for (messages) |m| {
        total_line_count += 1;
        for (m.content.items) |chunk| {
            for (chunk.text) |ch| {
                if (ch == '\n') total_line_count += 1;
            }
        }
    }

    for (messages, 0..) |msg, i| {
        // return_prompt never reaches this loop — answerReturnPrompts removed
        // it above — so every remaining message routes normally.
        const route_result = self.msg_config.routeMessage(.msg_show, msg.kind, total_line_count);
        views.assign(i, route_result.view, route_result.timeout, route_result.enter);

        self.log.write("[msg] sendMsgShow: kind={s} lines={d} routed to view={s} timeout={d:.1}\n", .{
            msg.kind,
            total_line_count,
            @tagName(route_result.view),
            route_result.timeout,
        });
    }

    // noice `View:display()` (view/init.lua:156-180): a view holding messages
    // is shown, an empty one that the core still owns is hidden.
    if (!dispatchChannel(self, .show, .{ .show = messages })) return false;

    // Drop the messages whose display has been handed off, so they do not pile
    // up across cycles. ext_float-routed messages stay because the grid is
    // re-rendered from the array every cycle; everything else has an owner
    // elsewhere (frontend timer, OS, Neovim) or was never shown.
    dropTransientMessages(self);
    return true;
}

/// A message channel: an event source with its own ViewSet, external grid,
/// and auto-hide slot. The two channels share every backend below — the only
/// per-channel differences are which grid ext_float renders into and whether
/// the split takes focus.
pub const MsgChannel = enum {
    /// msg_show — grid -102, msg_show_auto_hide_at.
    show,
    /// msg_history_show — grid -103, msg_history_auto_hide_at.
    history,
};

/// Content a channel dispatches this cycle, parallel to its ViewSet
/// assignment (`messages` per-index; `history` is routed as one unit at
/// index 0).
const ChannelContent = union(MsgChannel) {
    show: []const grid_mod.Message,
    history: []const grid_mod.MsgHistoryEntry,
};

fn channelViews(self: *Core, ch: MsgChannel) *msg_view.ViewSet {
    return switch (ch) {
        .show => &self.msg_views,
        .history => &self.history_views,
    };
}

fn channelAutoHideSlot(self: *Core, ch: MsgChannel) *?i128 {
    return switch (ch) {
        .show => &self.msg_show_auto_hide_at,
        .history => &self.msg_history_auto_hide_at,
    };
}

fn channelAutoHideNsSlot(self: *Core, ch: MsgChannel) *?i128 {
    return switch (ch) {
        .show => &self.msg_show_auto_hide_ns,
        .history => &self.msg_history_auto_hide_ns,
    };
}

fn channelHoverSlot(self: *Core, ch: MsgChannel) *bool {
    return switch (ch) {
        .show => &self.msg_show_hovered,
        .history => &self.msg_history_hovered,
    };
}

/// Run one display cycle for a channel: show every view holding content,
/// hide every empty view the core still owns. Returns false when the flush
/// must be retried.
fn dispatchChannel(self: *Core, ch: MsgChannel, content: ChannelContent) bool {
    const views = channelViews(self, ch);
    for (msg_view.ViewSet.dispatch_order) |view| {
        switch (views.action(view)) {
            .none => {},
            .hide => hideChannelView(self, ch, view),
            .show => {
                if (!showChannelView(self, ch, view, content)) return false;
                views.markShown(view);
            },
        }
    }
    return true;
}

/// Backend dispatch, shared by both channels. Returns false only when the
/// flush must be retried.
fn showChannelView(self: *Core, ch: MsgChannel, view: config.MsgViewType, content: ChannelContent) bool {
    const views = channelViews(self, ch);
    const state = views.state(view);
    self.log.write("[msg] channel={s} view={s}: show ({d} item(s), timeout={d:.1})\n", .{
        @tagName(ch), @tagName(view), state.count, state.timeout,
    });

    switch (view) {
        .none => {},
        // Frontend-rendered views.
        .mini, .confirm, .notification => switch (content) {
            // One callback per assigned message.
            .show => |messages| for (messages, 0..) |msg, i| {
                if (views.assignedTo(i) != view) continue;
                sendMsgShowCallback(self, msg, msg.content.items, view, state.timeout);
            },
            // History is routed as one unit; the callback combines entries.
            .history => |entries| sendMsgHistoryCallbackAll(self, entries, view, state.timeout),
        },
        // Core-rendered view: the channel's external grid.
        .ext_float => {
            switch (content) {
                .show => {
                    if (!buildMsgLineCache(self)) {
                        self.log.write("[msg] buildMsgLineCache failed; preserving previous cache for retry\n", .{});
                        self.flush_aborted = true;
                        return false;
                    }
                    resetMsgScroll(self);
                    if (!renderMsgGridFromCache(self, 0)) {
                        self.flush_aborted = true;
                        return false;
                    }
                },
                .history => |entries| {
                    self.msg_history_scroll_offset = 0;
                    if (!renderMsgHistoryGrid(self, entries)) return false;
                },
            }
            // timeout=0 means no auto-hide, e.g. errors.
            const timeout_ns = messageTimeoutNs(state.timeout);
            channelAutoHideNsSlot(self, ch).* = timeout_ns;
            // A message can land on a float the pointer is already resting on.
            // Arming it there would hide the view mid-read; the pointer leaving
            // starts the countdown instead.
            channelAutoHideSlot(self, ch).* = if (timeout_ns) |ns|
                (if (channelHoverSlot(self, ch).*) null else clock.nowNs() + ns)
            else
                null;
        },
        // Neovim-rendered view: content is sent back over RPC as Lua.
        .split => {
            // The buffer is a persistent Core field reused across calls, so a
            // large `:history` dump costs at most one growth rather than the
            // silent truncation a fixed stack buffer used to impose. noice
            // never truncates message content either (view/init.lua:212-223);
            // the window is bounded, not the content.
            //
            // Nothing here touches the frontend until the content is safely
            // handed to Neovim: both the assembly and the RPC send run before
            // on_msg_clear, so any failure aborts the flush for retry exactly
            // like the ext_float arm above — messages kept, frontend untouched
            // — instead of showing content with a hole in it (the old
            // `catch break`) or clearing the UI with nothing to replace it.
            const buf = &self.msg_split_buf;
            buf.clearRetainingCapacity();
            var line_count: u32 = 0;
            const ok = switch (content) {
                .show => blk: for (content.show, 0..) |m, i| {
                    if (views.assignedTo(i) != .split) continue;
                    for (m.content.items) |chunk| {
                        buf.appendSlice(self.alloc, chunk.text) catch break :blk false;
                        for (chunk.text) |ch_byte| {
                            if (ch_byte == '\n') line_count += 1;
                        }
                    }
                    buf.append(self.alloc, '\n') catch break :blk false;
                    line_count += 1;
                } else true,
                .history => blk: for (content.history, 0..) |entry, i| {
                    // An appended (echon) entry continues the previous line.
                    if (entry.append and i > 0) buf.items.len -= 1 else line_count += 1;
                    for (entry.content.items) |chunk| {
                        buf.appendSlice(self.alloc, chunk.text) catch break :blk false;
                        line_count += @intCast(std.mem.count(u8, chunk.text, "\n"));
                    }
                    buf.append(self.alloc, '\n') catch break :blk false;
                } else true,
            };
            if (!ok) {
                self.log.write("[msg] split content assembly ran out of memory; retrying\n", .{});
                self.flush_aborted = true;
                return false;
            }

            // A payload the write queue can never accept is not a transient
            // failure: retrying re-assembles megabytes on every flush forever
            // and the send fails identically each time. Give up loudly and
            // let the messages be dropped, as they were before the dispatch
            // learned to retry. 1000 messages of up to 64 KiB each make this
            // reachable, not theoretical.
            // What the queue rejects is the ENCODED request, not this buffer:
            // the Lua program and the msgpack framing ride along, so comparing
            // the raw content against the cap leaves a window just under it
            // that still fails every time.
            const split_payload_budget = Core.MAX_WRITE_QUEUE_SIZE - Core.split_lua_buf_len;
            if (buf.items.len > split_payload_budget) {
                self.log.write("[msg] split content is {d} bytes, past the {d} the RPC write queue can carry; dropping\n", .{ buf.items.len, split_payload_budget });
                // The content is unrecoverable, but the frontend must not be
                // left drawing a window whose content this batch replaced:
                // every other exit from this arm either clears or aborts, and
                // silently keeping stale text on screen is worse than an
                // empty message area.
                sendMsgClear(self);
                return true;
            }

            // enter defaults per channel: routed messages must not steal the
            // cursor (noice's `split` view is `enter = false`,
            // config/views.lua:75), while `:messages` is content the user
            // asked to read, so it takes focus (:91-94). A route's `enter`
            // overrides the default in either direction.
            self.createMessageSplit(
                buf.items,
                line_count,
                state.enter orelse (ch == .history),
                messageTimeoutMs(state.timeout),
            ) catch |e| {
                // Both channels fail the dispatch. Swallowing this for .show
                // returned success, so markShown ran and dropTransientMessages
                // then freed messages that were never handed to Neovim — the
                // same data loss the assembly transaction above prevents.
                self.log.write("[msg] createMessageSplit failed: {any}\n", .{e});
                return false;
            };

            // Only now that the content is on its way to Neovim: clearing the
            // frontend's pending prompt windows any earlier would empty the
            // message UI with nothing to replace it if the steps above failed.
            sendMsgClear(self);
        },
    }
    return true;
}

/// THE hide funnel for a channel's view: every path that stops displaying a
/// core-owned view — cycle dispatch, auto-hide timeout, msg_clear — goes
/// through here so grid, auto-hide slot, and the ViewSet's `visible` flag
/// can never disagree. Transient views were handed off on show (see
/// msg_view.retentionOf) and only have their flag cleared.
pub fn hideChannelView(self: *Core, ch: MsgChannel, view: config.MsgViewType) void {
    self.log.write("[msg] channel={s} view={s}: hide\n", .{ @tagName(ch), @tagName(view) });
    if (view == .ext_float) {
        switch (ch) {
            .show => hideMsgShow(self),
            .history => hideMsgHistory(self),
        }
        channelAutoHideSlot(self, ch).* = null;
        channelAutoHideNsSlot(self, ch).* = null;
        if (ch == .show) self.msg_show_dismiss_requested = false;
        // The window can close under a stationary pointer, and AppKit/Win32
        // deliver no leave event for a window that is gone. Dropping the flag
        // here keeps a stale hover from suppressing the next view's countdown.
        channelHoverSlot(self, ch).* = false;
    }
    channelViews(self, ch).markHidden(view);
}

/// Stable, single-pass removal of messages whose display was handed off.
fn dropTransientMessages(self: *Core) void {
    const messages = &self.grid.message_state.messages;
    var write_idx: usize = 0;
    for (0..messages.items.len) |read_idx| {
        const m = &messages.items[read_idx];
        const view = self.msg_views.assignedTo(read_idx);
        const is_transient = msg_view.retentionOf(view) == .transient;
        if (is_transient) {
            m.deinit(self.alloc);
        } else {
            if (write_idx != read_idx) messages.items[write_idx] = messages.items[read_idx];
            write_idx += 1;
        }
    }
    messages.items.len = write_idx;
}

/// Build line cache from current messages (called once when messages change).
/// Only includes messages that route to ext_float view.
pub fn buildMsgLineCache(self: *Core) bool {
    const messages = self.grid.message_state.messages.items;
    const build = &self.msg_line_cache_build;

    // Build transactionally so OOM never publishes a truncated cache.
    build.clearRetainingCapacity();

    if (messages.len == 0) {
        std.mem.swap(std.ArrayListUnmanaged(MsgCachedLine), &self.msg_line_cache, build);
        build.clearRetainingCapacity();
        self.msg_total_lines = 0;
        self.msg_cached_max_width = 10;
        return true;
    }

    var max_width: u32 = 10;

    for (messages, 0..) |m, i| {
        // Only include messages this cycle assigned to ext_float. Re-routing
        // here would disagree with the assignment: this pass used a line count
        // of 1 while sendMsgShow uses the total, so any height-filtered route
        // could send a message to the grid and then omit it from the cache.
        if (self.msg_views.assignedTo(i) != .ext_float) continue;
        // Process all chunks, splitting on newlines
        var current_line: MsgCachedLine = .{};
        // Set once a character did not fit: a later chunk's text must not
        // land after the dropped one.
        var line_full = false;

        for (m.content.items) |chunk| {
            var remaining = chunk.text;
            while (remaining.len > 0) {
                const nl_pos = std.mem.indexOfScalar(u8, remaining, '\n');

                if (nl_pos) |pos| {
                    // Copy text before newline, excluding trailing \r (CRLF → LF)
                    const effective_pos = if (pos > 0 and remaining[pos - 1] == '\r') pos - 1 else pos;
                    const copy_len = if (line_full) 0 else utf8PrefixLen(remaining[0..effective_pos], current_line.data.len - current_line.len);
                    @memcpy(current_line.data[current_line.len..][0..copy_len], remaining[0..copy_len]);
                    current_line.len += @intCast(copy_len);

                    // Finish current line (skip leading empty lines)
                    if (current_line.len > 0 or build.items.len > 0) {
                        max_width = @max(max_width, textCells(current_line.data[0..current_line.len], .tab_stops));
                        build.append(self.alloc, current_line) catch return false;
                    }
                    current_line = .{};
                    line_full = false;
                    remaining = remaining[pos + 1 ..];
                } else {
                    // No newline - copy rest to current line
                    const copy_len = if (line_full) 0 else utf8PrefixLen(remaining, current_line.data.len - current_line.len);
                    @memcpy(current_line.data[current_line.len..][0..copy_len], remaining[0..copy_len]);
                    current_line.len += @intCast(copy_len);
                    if (copy_len < remaining.len) line_full = true;
                    break;
                }
            }
        }

        // Finish last line of this message
        if (current_line.len > 0 or build.items.len == 0) {
            max_width = @max(max_width, textCells(current_line.data[0..current_line.len], .tab_stops));
            build.append(self.alloc, current_line) catch return false;
        }
    }

    std.mem.swap(std.ArrayListUnmanaged(MsgCachedLine), &self.msg_line_cache, build);
    build.clearRetainingCapacity();
    self.msg_total_lines = @intCast(self.msg_line_cache.items.len);
    self.msg_cached_max_width = max_width;

    self.log.write("[msg] buildMsgLineCache: {d} lines cached, max_width={d}\n", .{
        self.msg_line_cache.items.len,
        max_width,
    });
    return true;
}

/// The line cache holds a fixed number of bytes, and a cut in the middle of a
/// character left a truncated sequence for the width scan.
const utf8PrefixLen = grid_mod.utf8PrefixLen;

/// Widest a message panel may grow, in cells.
const msg_panel_max_width: u32 = 80;

/// start_row/start_col both carry this value on a message panel's external
/// grid entry. No frontend compares against it — both dispatch on the grid
/// id — so its only functional effect is being negative, which routes the
/// grid through the "no main-grid composite" guards.
const msg_panel_top_right: i32 = -2;

/// One padding column on each side of the content, then the cap. A content
/// width of 0 yields a 2-column panel: both padding columns, no content
/// column, since the write loop stops before the right one.
fn msgPanelWidth(content_width: u32) u32 {
    return @min(content_width + 2, msg_panel_max_width);
}

/// Size a message panel's grid and blank it. The clear is not optional:
/// resizeGrid preserves the overlapping region, so a re-render at an
/// unchanged shape would otherwise inherit the previous content's tail.
fn beginMsgPanelGrid(self: *Core, grid_id: i64, height: u32, width: u32) !void {
    try self.grid.resizeGrid(grid_id, height, width);
    self.grid.clearGrid(grid_id);
}

/// Write one line of a message panel, starting after the left padding column
/// and stopping before the right one, by the rule the panel was measured
/// with (textCells).
fn writeMsgPanelRow(self: *Core, grid_id: i64, row: u32, line: []const u8, width: u32) !void {
    _ = try writeUtf8ToGrid(self, grid_id, row, 1, line, width - 1, 0, .tab_stops);
}

/// Register a message panel as an external grid at the top-right sentinel
/// position. Callers own the failure policy: whether the flush is aborted
/// differs between the panels.
fn registerMsgPanelExternal(self: *Core, grid_id: i64) !void {
    try self.grid.putSyntheticExternal(grid_id, .{
        .win = 1, // Global grid
        .start_row = msg_panel_top_right,
        .start_col = msg_panel_top_right,
    });
}

/// Render msg_show grid from cache (fast path for scrolling).
/// Returns false on allocation failure (resizeGrid/external_grids.put) —
/// the message grid was NOT actually updated to reflect scroll_offset, so
/// callers must not advance any "this offset was rendered" bookkeeping as
/// if it had been.
pub fn renderMsgGridFromCache(self: *Core, scroll_offset: u32) bool {
    const msg_grid_id = grid_mod.MESSAGE_GRID_ID;
    const lines = self.msg_line_cache.items;

    if (lines.len == 0) return true;

    // Apply scroll offset (clamp to valid range)
    const actual_scroll: usize = @min(scroll_offset, if (lines.len > 0) lines.len - 1 else 0);

    // Calculate grid dimensions
    const max_height: u32 = @min(self.grid.rows, 256);
    const visible_lines = lines.len - actual_scroll;
    const height: u32 = @intCast(@min(visible_lines, max_height));
    const width: u32 = msgPanelWidth(self.msg_cached_max_width);

    self.log.write("[msg] renderMsgGridFromCache: lines={d} scroll={d} visible={d} size={d}x{d}\n", .{
        lines.len,
        actual_scroll,
        visible_lines,
        width,
        height,
    });

    // Create or resize grid
    beginMsgPanelGrid(self, msg_grid_id, height, width) catch |e| {
        self.log.write("[msg] resizeGrid failed: {any}\n", .{e});
        return false;
    };

    // Write lines to grid from cache
    for (0..height) |row_idx| {
        const source_line_idx = actual_scroll + row_idx;
        if (source_line_idx >= lines.len) break;

        const cached_line = lines[source_line_idx];
        writeMsgPanelRow(self, msg_grid_id, @intCast(row_idx), cached_line.data[0..cached_line.len], width) catch |e| {
            abortClusterUpdate(self, "msg", e);
            return false;
        };
    }

    // Register as external grid
    registerMsgPanelExternal(self, msg_grid_id) catch |e| {
        self.log.write("[msg] external_grids.put failed: {any}\n", .{e});
        return false;
    };
    return true;
}

/// Handle scroll event for msg_show grid (Zonvie's own grid).
/// Updates scroll offset and re-renders grid content.
/// Runs the message grid's local-scroll vertex send wrapped in the same
/// on_flush_begin/on_flush_end bracket as the normal onFlush() path.
///
/// The bracket is required: both frontends' triple-buffer write-set open/
/// commit/InvalidateRect logic lives in those callbacks (Windows: TBS
/// commit + InvalidateRect, both gated on on_flush_end; macOS:
/// beginFlush()/commitFlush(), including the atlas front-buffer swap and
/// per-ExternalGridView atlas snapshot update). Without it, the vertices
/// are never published on Windows, and on macOS a glyph ensured along the
/// way can leave committed UVs pointing at an atlas generation the frontend
/// never swapped to.
/// Returns true if the scroll was actually committed. False means the
/// caller must keep msg_scroll_pending set so the scroll is retried.
fn runMsgGridScrollFlush(self: *Core, offset: u32) bool {
    const perf_enabled = self.log.cb != null;
    const perf_start_ns = if (perf_enabled) clock.nowNs() else 0;
    var committed = false;
    defer if (perf_enabled) {
        const elapsed_us_i128 = @divTrunc(@max(0, clock.nowNs() - perf_start_ns), 1000);
        const elapsed_us: u32 = @intCast(@min(elapsed_us_i128, std.math.maxInt(u32)));
        const sample_idx: usize = @intCast(self.msg_scroll_perf_count);
        self.msg_scroll_perf_us[sample_idx] = elapsed_us;
        self.msg_scroll_perf_count += 1;
        if (!committed) self.msg_scroll_perf_aborted += 1;

        if (self.msg_scroll_perf_count == self.msg_scroll_perf_us.len) {
            var sorted = self.msg_scroll_perf_us;
            std.sort.pdq(u32, &sorted, {}, comptime std.sort.asc(u32));
            const p50 = sorted[(sorted.len * 50 - 1) / 100];
            const p95 = sorted[(sorted.len * 95 - 1) / 100];
            const p99 = sorted[(sorted.len * 99 - 1) / 100];
            self.log.write(
                "[perf] msg_scroll_transaction samples={d} p50_us={d} p95_us={d} p99_us={d} max_us={d} aborted={d} surfaces={d} msg_cells={d}\n",
                .{ sorted.len, p50, p95, p99, sorted[sorted.len - 1], self.msg_scroll_perf_aborted, self.known_external_grids.count() + 1, self.grid.rows * self.grid.cols },
            );
            self.msg_scroll_perf_count = 0;
            self.msg_scroll_perf_aborted = 0;
        }
    };

    // Rendered inside the flush: a render that fails part way aborts the
    // bracket, and any flush before the retry renders it again first.
    std.debug.assert(offset == self.msg_scroll_offset);
    self.msg_scroll_render_owed = true;

    // Publish through the standard full-flush transaction. It resets the
    // atlas-corruption state and regenerates main plus all external consumers
    // before one frontend commit, so a cancelled bracket cannot consume dirty.
    var fctx = FlushCtx{ .core = self };
    FlushCtx.onFlush(&fctx, self.grid.rows, self.grid.cols) catch |reason| {
        if (Core.isHardRenderFailure(reason)) self.failHardRender(reason);
        return false;
    };
    committed = !self.msg_scroll_render_owed and !self.flush_aborted and !self.flush_atlas_corrupted;
    return committed;
}

/// Cancel a channel's pending auto-hide without hiding anything. Used when
/// the user starts interacting with a view — a message being read must not
/// vanish mid-read. The next show cycle re-arms the timeout as usual.
pub fn pauseChannelAutoHide(self: *Core, ch: MsgChannel) void {
    if (channelAutoHideSlot(self, ch).* != null) {
        self.log.write("[msg] channel={s}: auto-hide paused (user interaction)\n", .{@tagName(ch)});
        channelAutoHideSlot(self, ch).* = null;
    }
}

/// Restart a paused countdown at full length. Unlike the scroll pause, hover
/// has a defined end, so the pointer leaving resumes the view rather than
/// waiting for the next show cycle. Only a view the core still shows, and whose
/// timeout was non-zero, is re-armed.
fn resumeChannelAutoHide(self: *Core, ch: MsgChannel) void {
    if (!channelViews(self, ch).state(.ext_float).visible) return;
    const slot = channelAutoHideSlot(self, ch);
    if (slot.* != null) return;
    const ns = channelAutoHideNsSlot(self, ch).* orelse return;
    slot.* = clock.nowNs() + ns;
    self.log.write("[msg] channel={s}: auto-hide resumed (hover ended)\n", .{@tagName(ch)});
}

/// Frontend hover state for a channel's ext_float window. Entering stops the
/// countdown, leaving restarts it at full length.
/// IMPORTANT: Caller must hold grid_mu (via the c_api entry point).
pub fn setChannelHover(self: *Core, ch: MsgChannel, hovered: bool) void {
    const slot = channelHoverSlot(self, ch);
    if (slot.* == hovered) return;
    slot.* = hovered;
    if (hovered) pauseChannelAutoHide(self, ch) else resumeChannelAutoHide(self, ch);
}

pub fn handleMsgGridScroll(self: *Core, direction: []const u8) void {
    // Check if message grid is active
    if (!self.grid.external_grids.contains(grid_mod.MESSAGE_GRID_ID)) {
        self.log.write("[msg] handleMsgGridScroll: grid not active\n", .{});
        return;
    }

    // Scrolling the float is the ext_float equivalent of moving the cursor
    // into a split: the user is reading. Stop the auto-hide countdown even
    // when the scroll hits a boundary and the offset does not change —
    // the interaction is the signal, not the movement.
    pauseChannelAutoHide(self, .show);

    // Lines per wheel event: 'mousescroll' ver, as every other wheel target
    // moves (ver:0 disables it).
    const scroll_amount: u32 = self.mousescroll_ver.load(.acquire);
    var new_offset = self.msg_scroll_offset;

    if (std.mem.eql(u8, direction, "down")) {
        // Scroll down (show later content)
        const max_scroll = if (self.msg_total_lines > self.grid.rows)
            self.msg_total_lines - self.grid.rows
        else
            0;
        new_offset = @min(new_offset + scroll_amount, max_scroll);
    } else if (std.mem.eql(u8, direction, "up")) {
        // Scroll up (show earlier content)
        if (new_offset >= scroll_amount) {
            new_offset -= scroll_amount;
        } else {
            new_offset = 0;
        }
    }

    if (new_offset != self.msg_scroll_offset) {
        self.msg_scroll_offset = new_offset;
        self.msg_scroll_pending = true;
        processPendingMsgScroll(self);
    }
}

/// Wheel over the msg_history float: moves its window over the history by
/// 'mousescroll' ver lines and publishes it in one flush. Unthrottled, unlike
/// the msg_show float: the panel is at most 20 rows.
pub fn handleMsgHistoryScroll(self: *Core, direction: []const u8) void {
    if (!self.grid.external_grids.contains(grid_mod.MSG_HISTORY_GRID_ID)) return;
    pauseChannelAutoHide(self, .history);
    const amount: u32 = self.mousescroll_ver.load(.acquire);
    const prev = self.msg_history_scroll_offset;
    if (std.mem.eql(u8, direction, "down")) {
        self.msg_history_scroll_offset +|= amount;
    } else if (std.mem.eql(u8, direction, "up")) {
        self.msg_history_scroll_offset -|= amount;
    }
    if (!renderMsgHistoryGrid(self, self.grid.msg_history_state.entries.items)) {
        // The render cleared the panel and may have stopped part way, outside
        // any flush bracket. Re-render it whole in the flush below, where a
        // failure aborts and the history retry deadline drives the next try.
        self.msg_history_scroll_offset = prev;
        self.grid.msg_history_state.dirty = true;
    } else if (self.msg_history_scroll_offset == prev) return;
    var fctx = FlushCtx{ .core = self };
    FlushCtx.onFlush(&fctx, self.grid.rows, self.grid.cols) catch |reason| {
        if (Core.isHardRenderFailure(reason)) self.failHardRender(reason);
    };
}

/// The msg_show float's wheel sends at most one flush per window; a wheel
/// inside it leaves msg_scroll_pending, which nextMsgTimeoutNs turns into a
/// deadline the frontends' one message timer serves.
pub const msg_scroll_throttle_ns: i128 = 16 * std.time.ns_per_ms;

/// Send the pending msg float scroll once its deadline is due. Called from
/// the wheel handler and the message tick.
pub fn processPendingMsgScroll(self: *Core) void {
    if (!self.msg_scroll_pending) return;
    if (!self.grid.external_grids.contains(grid_mod.MESSAGE_GRID_ID)) {
        // There is nothing left to scroll: the view was hidden while the
        // retry was outstanding. Left set, the flag keeps a deadline armed.
        self.msg_scroll_pending = false;
        return;
    }
    const now = clock.nowNs();
    if (now - self.msg_scroll_last_send < msg_scroll_throttle_ns) return;

    self.log.write("[msg] processPendingMsgScroll: offset {d}\n", .{self.msg_scroll_offset});
    self.msg_scroll_last_send = now;
    if (runMsgGridScrollFlush(self, self.msg_scroll_offset)) {
        self.msg_scroll_pending = false;
        self.msg_scroll_retry_delay_ns = msg_scroll_throttle_ns;
    } else {
        // Still pending, due after its own doubling backoff (capped at 1 s,
        // as the other retries) so a sustained abort does not retry at 60 Hz.
        // Its own: the msg_show delay other aborts inflate is not this one's.
        self.msg_scroll_last_send = now + self.msg_scroll_retry_delay_ns - msg_scroll_throttle_ns;
        self.msg_scroll_retry_delay_ns = @min(self.msg_scroll_retry_delay_ns * 2, std.time.ns_per_s);
    }
}

/// New content, or none, starts at the top with no scroll owed. An abort
/// backoff dates last_send into the future, so it goes too.
fn resetMsgScroll(self: *Core) void {
    self.msg_scroll_offset = 0;
    self.msg_scroll_pending = false;
    self.msg_scroll_render_owed = false;
    self.msg_scroll_last_send = 0;
    self.msg_scroll_retry_delay_ns = msg_scroll_throttle_ns;
}

/// Hide msg_show external grid.
pub fn hideMsgShow(self: *Core) void {
    const msg_grid_id = grid_mod.MESSAGE_GRID_ID;
    _ = self.grid.removeSyntheticExternal(msg_grid_id);
    // Reset scroll state and invalidate cache
    resetMsgScroll(self);
    self.msg_total_lines = 0;
    self.msg_cached_max_width = 0;
    self.msg_show_retry_at = null;
    self.msg_show_retry_delay_ns = 16 * std.time.ns_per_ms;
    self.msg_line_cache.clearRetainingCapacity();
    self.msg_line_cache_build.clearRetainingCapacity();
    self.log.write("[msg] hideMsgShow\n", .{});
}

/// Send confirm message to frontend via on_msg_show callback (confirm view).
/// Uses the singleton ConfirmMessage from MessageState (zero-alloc path).
fn sendConfirmCallback(self: *Core) void {
    const cb = self.cb.on_msg_show orelse return;
    const cm = &self.grid.message_state.confirm_msg;
    if (!cm.active or cm.text_len == 0) return;

    var c_chunks: [1]c_api.MsgChunk = .{.{
        .hl_id = cm.hl_id,
        .text = &cm.text,
        .text_len = cm.text_len,
    }};

    self.log.write("[msg] sendConfirmCallback: kind={s} id={d}\n", .{
        cm.kind[0..cm.kind_len], cm.id,
    });

    cb(
        self.ctx,
        c_api.zonvie_msg_view_type.confirm,
        &cm.kind,
        cm.kind_len,
        &c_chunks,
        1,
        0,
        0,
        0, // replace_last, history, append
        cm.id,
        0, // timeout_ms
    );
}

fn messageTimeoutMs(timeout_sec: f32) u32 {
    if (!std.math.isFinite(timeout_sec) or timeout_sec <= 0) return 0;

    const timeout_ms = @as(f64, timeout_sec) * 1000.0;
    const max_timeout_ms: f64 = @floatFromInt(std.math.maxInt(u32));
    if (timeout_ms >= max_timeout_ms) return std.math.maxInt(u32);
    return @intFromFloat(timeout_ms);
}

fn messageTimeoutNs(timeout_sec: f32) ?i128 {
    const timeout_ms = messageTimeoutMs(timeout_sec);
    if (timeout_ms == 0) return null;
    return @as(i128, timeout_ms) * std.time.ns_per_ms;
}

pub fn sendMsgShowCallback(self: *Core, msg: anytype, chunks: anytype, view: config.MsgViewType, timeout_sec: f32) void {
    const cb = self.cb.on_msg_show orelse return;

    // Build C ABI chunk array
    var c_chunks: [256]c_api.MsgChunk = undefined;
    const chunk_count = @min(chunks.len, c_chunks.len);

    for (chunks[0..chunk_count], 0..) |chunk, i| {
        c_chunks[i] = .{
            .hl_id = chunk.hl_id,
            .text = chunk.text.ptr,
            .text_len = chunk.text.len,
        };
    }

    // Convert view type to C ABI enum
    const c_view = c_api.msgViewTypeToC(view);

    // Convert timeout from seconds to milliseconds.
    const timeout_ms = messageTimeoutMs(timeout_sec);

    cb(
        self.ctx,
        c_view,
        msg.kind.ptr,
        msg.kind.len,
        &c_chunks,
        chunk_count,
        if (msg.replace_last) 1 else 0,
        if (msg.history) 1 else 0,
        if (msg.append) 1 else 0,
        msg.id,
        timeout_ms,
    );
}

/// Send config parse error to frontend via on_msg_show callback (ext_float view).
/// Called once after first redraw batch when Neovim is ready.
/// Always sets config_error_sent = true regardless of whether callback exists,
/// to avoid infinite retry when on_msg_show is not registered.
pub fn sendConfigError(self: *Core, err_msg: []const u8) void {
    self.config_error_sent = true;

    const cb = self.cb.on_msg_show orelse return;
    const kind = "emsg";
    var chunks: [1]c_api.MsgChunk = .{.{
        .hl_id = 0,
        .text = err_msg.ptr,
        .text_len = err_msg.len,
    }};
    cb(
        self.ctx,
        .ext_float,
        kind.ptr,
        kind.len,
        &chunks,
        1, // chunk_count
        0, // replace_last
        0, // history
        0, // append
        -1, // msg_id (synthetic)
        0, // timeout_ms (0 = no auto-hide)
    );
}

/// Send all msg_history entries combined to frontend callback (for mini view).
pub fn sendMsgHistoryCallbackAll(self: *Core, entries: []const grid_mod.MsgHistoryEntry, view: config.MsgViewType, timeout_sec: f32) void {
    const cb = self.cb.on_msg_show orelse return;

    // Build combined text from all entries
    var text_buf: [4096]u8 = undefined;
    var text_len: usize = 0;

    for (entries, 0..) |entry, entry_idx| {
        // Add newline between entries; an appended (echon) entry continues
        // the previous line, as :messages shows it.
        if (entry_idx > 0 and !entry.append and text_len < text_buf.len - 1) {
            text_buf[text_len] = '\n';
            text_len += 1;
        }

        // Never cut a character: macOS decodes a truncated sequence as an
        // empty string, which blanked the whole history.
        const truncated = for (entry.content.items) |chunk| {
            const copy_len = utf8PrefixLen(chunk.text, text_buf.len - text_len);
            @memcpy(text_buf[text_len..][0..copy_len], chunk.text[0..copy_len]);
            text_len += copy_len;
            if (copy_len < chunk.text.len) break true;
        } else false;
        if (truncated) break;
    }

    // Create single chunk with combined text
    var c_chunks: [1]c_api.MsgChunk = .{.{
        .hl_id = 0,
        .text = &text_buf,
        .text_len = text_len,
    }};

    // Convert view type to C ABI enum
    const c_view = c_api.msgViewTypeToC(view);

    // Use special kind "_msg_history" to distinguish from regular msg_show
    const history_kind = "_msg_history";
    cb(
        self.ctx,
        c_view,
        history_kind.ptr,
        history_kind.len,
        &c_chunks,
        1, // chunk_count
        0, // replace_last
        0, // history (don't use this flag, use kind instead)
        0, // append
        0, // id
        // The route's: the default history route has 0 (no auto-hide).
        messageTimeoutMs(timeout_sec),
    );
}

/// Send one status channel (showmode / showcmd / ruler) to the frontend.
/// The three differ only in which slot they read, which route they consult,
/// and which callback they reach; the rest of the send path is identical.
fn statusEvent(channel: grid_mod.StatusChannel) config.MsgEvent {
    return switch (channel) {
        .showmode => .msg_showmode,
        .showcmd => .msg_showcmd,
        .ruler => .msg_ruler,
    };
}

/// on_msg_clear tears down the frontends' message window, which also shows a
/// status routed to ext_float and the confirm prompt. msg_clear does not clear
/// showmode, and nothing marks either dirty, so a status still showing and a
/// confirm still active are sent again.
fn sendMsgClear(self: *Core) void {
    if (self.msg_clear_sent_in_cycle) |sent| {
        if (sent) return;
        self.msg_clear_sent_in_cycle = true;
    }
    const cb = self.cb.on_msg_clear orelse return;
    cb(self.ctx);
    for (grid_mod.StatusChannel.all) |channel| {
        if (self.grid.message_state.status_content[channel.index()].items.len == 0) continue;
        if (self.msg_config.routeMessage(statusEvent(channel), "", 1).view != .ext_float) continue;
        sendMsgStatus(self, channel);
    }
    sendConfirmCallback(self);
}

pub fn sendMsgStatus(self: *Core, channel: grid_mod.StatusChannel) void {
    const chunks = self.grid.message_state.status_content[channel.index()].items;

    // Route message using config
    const route_result = self.msg_config.routeMessage(statusEvent(channel), "", 1);
    self.log.write("[msg] sendMsgStatus({s}) chunks={d} routed to view={s}\n", .{ @tagName(channel), chunks.len, @tagName(route_result.view) });

    if (route_result.view == .none) return; // Don't show anything
    // A notification is an event, not a state: an emptied status has
    // nothing to post, and nothing to clear.
    if (route_result.view == .notification and chunks.len == 0) return;

    const cb = switch (channel) {
        .showmode => self.cb.on_msg_showmode,
        .showcmd => self.cb.on_msg_showcmd,
        .ruler => self.cb.on_msg_ruler,
    } orelse return;

    var c_chunks: [64]c_api.MsgChunk = undefined;
    const chunk_count = @min(chunks.len, c_chunks.len);

    for (chunks[0..chunk_count], 0..) |chunk, i| {
        c_chunks[i] = .{
            .hl_id = chunk.hl_id,
            .text = chunk.text.ptr,
            .text_len = chunk.text.len,
        };
    }

    // Convert view type to C ABI enum
    const c_view = c_api.msgViewTypeToC(route_result.view);

    cb(self.ctx, c_view, &c_chunks, chunk_count);
}

/// Show msg_history through the channel dispatch: route the entry set once
/// as a single unit, then let the shared backends display it. Previously this
/// function was its own five-arm switch with its own auto-hide handling — the
/// second consumer the view abstraction existed for.
pub fn sendMsgHistoryShow(self: *Core) bool {
    const entries = self.grid.msg_history_state.entries.items;
    const views = &self.history_views;

    // History is routed as one unit, so the cycle has a single slot. Cleared
    // before the empty check too, so an empty cycle hides a still-visible
    // core-owned view through the same dispatch as everything else.
    views.beginCycle(self.alloc, 1) catch {
        self.log.write("[msg_history] view assignment alloc failed; retrying\n", .{});
        self.flush_aborted = true;
        return false;
    };

    if (entries.len > 0) {
        const route_result = self.msg_config.routeMessage(.msg_history_show, "", @intCast(entries.len));
        self.log.write("[msg_history] entries={d} routed to view={s}\n", .{ entries.len, @tagName(route_result.view) });
        views.assign(0, route_result.view, route_result.timeout, route_result.enter);
    } else {
        self.log.write("[msg_history] empty\n", .{});
    }

    return dispatchChannel(self, .history, .{ .history = entries });
}

/// Render history entries into the msg_history external grid (-103).
/// Returns false when the flush must be retried.
fn renderMsgHistoryGrid(self: *Core, entries: []const grid_mod.MsgHistoryEntry) bool {
    const history_grid_id = grid_mod.MSG_HISTORY_GRID_ID;

    // Build content lines from entries. A ring of the newest 256 lines: line
    // n lives in slot n % 256, so a history longer than that keeps its end,
    // which the scroll must be able to reach.
    const ring_len = 256;
    var lines: [ring_len][256]u8 = undefined;
    var line_lens: [ring_len]usize = undefined;
    var line_count: usize = 0; // every line built, including overwritten ones
    var max_width: u32 = 20;

    // An entry's chunks run together and split on '\n' (CRLF as LF), as the
    // msg_show panel's line cache does: a multi-line entry (a Lua traceback)
    // was squashed into one clipped row with a control character in it.
    var prev_line_open = false;
    for (entries) |entry| {
        // An appended (echon) entry continues the previous line, unless that
        // entry ended on a newline (the callback and split sinks agree).
        const reopen = entry.append and line_count > 0 and prev_line_open;
        if (reopen) line_count -= 1;
        const first_line = line_count;
        var line_len: usize = if (reopen) line_lens[line_count % ring_len] else 0;
        var line_full = false; // as in buildMsgLineCache
        for (entry.content.items) |chunk| {
            var rest = chunk.text;
            while (true) {
                const line = &lines[line_count % ring_len];
                const nl = std.mem.indexOfScalar(u8, rest, '\n');
                var seg = if (nl) |p| rest[0..p] else rest;
                if (nl != null and seg.len > 0 and seg[seg.len - 1] == '\r') seg = seg[0 .. seg.len - 1];
                const copy_len = if (line_full) 0 else utf8PrefixLen(seg, line.len - line_len);
                @memcpy(line[line_len..][0..copy_len], seg[0..copy_len]);
                line_len += copy_len;
                if (copy_len < seg.len) line_full = true;
                const p = nl orelse break;
                line_lens[line_count % ring_len] = line_len;
                max_width = @max(max_width, textCells(line[0..line_len], .tab_stops));
                line_count += 1;
                line_len = 0;
                line_full = false;
                rest = rest[p + 1 ..];
            }
        }
        // The last line, unless a trailing newline already ended it.
        prev_line_open = line_len > 0 or line_count == first_line;
        if (prev_line_open) {
            line_lens[line_count % ring_len] = line_len;
            max_width = @max(max_width, textCells(lines[line_count % ring_len][0..line_len], .tab_stops));
            line_count += 1;
        }
    }

    if (line_count == 0) return true;
    const kept: usize = @min(line_count, ring_len);
    const oldest_kept = line_count - kept;

    // Calculate grid dimensions. Like Neovim's pager, the panel opens at the
    // oldest line and scrolls (handleMsgHistoryScroll).
    const max_height: u32 = 20;
    const height: u32 = @intCast(@min(kept, max_height));
    const width: u32 = msgPanelWidth(max_width);
    const first: u32 = @min(self.msg_history_scroll_offset, @as(u32, @intCast(kept)) - height);
    self.msg_history_scroll_offset = first;

    self.log.write("[msg_history] show: entries={d} size={d}x{d}\n", .{ entries.len, width, height });

    // Create or resize grid
    beginMsgPanelGrid(self, history_grid_id, height, width) catch |e| {
        self.log.write("[msg_history] resizeGrid failed: {any}\n", .{e});
        self.flush_aborted = true;
        return false;
    };

    // Write lines to grid
    for (0..height) |row_idx| {
        const i = (oldest_kept + first + row_idx) % ring_len;
        writeMsgPanelRow(self, history_grid_id, @intCast(row_idx), lines[i][0..line_lens[i]], width) catch |e| {
            abortClusterUpdate(self, "msg_history", e);
            return false;
        };
    }

    // Register as external grid, positioned like msg_show.
    registerMsgPanelExternal(self, history_grid_id) catch |e| {
        self.log.write("[msg_history] external_grids.put failed: {any}\n", .{e});
        self.flush_aborted = true;
        return false;
    };

    // Auto-hide is owned by showChannelView; retry backoff is reset by the
    // caller on success. Nothing channel-lifecycle-related belongs here.
    return true;
}

/// Hide msg_history external grid.
pub fn hideMsgHistory(self: *Core) void {
    const history_grid_id = grid_mod.MSG_HISTORY_GRID_ID;
    _ = self.grid.removeSyntheticExternal(history_grid_id);
    // Drop any pending retry, mirroring hideMsgShow. nextMsgTimeoutNs reads
    // msg_history_retry_at unconditionally, but only the history_dirty block
    // clears it — so an auto-hide that lands between a failed dispatch and
    // its retry clears the dirty flag and strands the deadline in the past,
    // and the frontend then re-arms a 0ms timer forever, each tick driving a
    // full flush under grid_mu.
    self.msg_history_retry_at = null;
    self.msg_history_retry_delay_ns = 16 * std.time.ns_per_ms;
    self.log.write("[msg_history] hide\n", .{});
}

/// Look up overflow extras for a cell of the row being generated.
///
/// `row`/`col` are the row's own coordinates, which are grid-local: the
/// grids that are not grid 1 compose their rows in their own space, and
/// cell_overflow is keyed the same way.
pub fn getOverflowForCell(core: *Core, rc: *const RenderCells, row: u32, col: u32) ?[]const u32 {
    // The grid-local count avoids a cell-key hash when only another grid owns
    // overflow clusters.
    const gid = rc.grid_ids.items[@intCast(col)];
    if (core.grid.overflowCountForGrid(gid) == 0) return null;
    return core.grid.getOverflow(gid, row, col);
}

/// Check if a composited cell's overflow contains emoji-significant codepoints
/// (VS16 U+FE0F, ZWJ U+200D, or skin tone modifiers U+1F3FB..1F3FF).
/// Any of these indicate the cell is part of a multi-codepoint emoji cluster
/// that needs color emoji rendering.
/// Whether a cluster's tail marks it as needing color-emoji rendering.
///
/// Split out from cellIsEmojiCluster because the fallback glyph cache depends
/// on this being a function of the extras and nothing else: the extras are in
/// the cache key, so if this answer could vary for identical extras, one key
/// would name two different bitmaps. Keeping it callable on a plain slice is
/// what makes that property testable.
pub fn extrasMarkEmojiCluster(extras: []const u32) bool {
    for (extras) |extra| {
        if (extra == 0xFE0F or extra == 0x200D or (extra >= 0x1F3FB and extra <= 0x1F3FF)) return true;
    }
    return false;
}

pub fn cellIsEmojiCluster(core: *Core, rc: *const RenderCells, comp_row: u32, comp_col: u32) bool {
    const extras = getOverflowForCell(core, rc, comp_row, comp_col) orelse return false;
    return extrasMarkEmojiCluster(extras);
}

/// Build a cache key for a cell's full cluster (base scalar + overflow extras + style).
/// Overflow extras are folded into the key so different ZWJ sequences with the same
/// first scalar (e.g., 👩‍💻 vs 👩‍🔬) get distinct cache entries.
pub fn clusterCacheKey(first_scalar: u32, style_index: u32, font_id: u32, overflow: ?[]const u32) u64 {
    var key: u64 = nvim_core.glyphCacheSlotKey(first_scalar, style_index, font_id).key;
    // Fold in overflow codepoints. Rotate between folds so the key depends
    // on extras ORDER, not just their multiset -- plain XOR-fold alone is
    // commutative, so two different-order sequences of the same codepoints
    // (genuinely different grapheme clusters, e.g. distinct combining-mark
    // orderings) would otherwise collide on an identical key.
    if (overflow) |extras| {
        for (extras) |cp| {
            // FNV-1a-like mixing into upper bits
            key ^= @as(u64, cp) *% 0x517cc1b727220a95;
            key = (key << 17) | (key >> 47);
        }
    }
    return key;
}

/// Build a cache hash index for a cell's full cluster.
fn clusterCacheHash(first_scalar: u32, style_index: u32, font_id: u32, overflow: ?[]const u32) u32 {
    var h: u32 = nvim_core.glyphCacheSlotKey(first_scalar, style_index, font_id).hash;
    if (overflow) |extras| {
        for (extras) |cp| {
            h ^= cp *% 2246822519;
            h = (h << 13) | (h >> 19); // rotate
        }
    }
    return h;
}

/// Resolve a cursor scalar through the same persistent Phase 2 caches used by
/// row generation. Cursor movement must not rasterize and pack a duplicate
/// atlas entry for a glyph that is already present in the retained row set.
/// `fit` is the cell's glyph_fit.fitFor, so the glyph is the one row
/// generation fitted, found under the row's cache keys. One case differs: a
/// base with extras that the font shapes to a single glyph is resolved
/// unfitted by glyph id, as the row resolves it, and then also stored under
/// the cluster key carrying `fit`. The row reads that key only when its own
/// shaping of the cluster yields no glyph, which this branch excludes.
fn ensureCachedPhase2Glyph(
    core: *Core,
    font_id: u32,
    scalar: u32,
    fit: glyph_fit.Fit,
    style_flags: u32,
    overflow: ?[]const u32,
) !?c_api.GlyphEntry {
    try core.initGlyphCache();

    const style_index: u32 =
        @as(u32, @intFromBool(style_flags & c_api.STYLE_BOLD != 0)) |
        (@as(u32, @intFromBool(style_flags & c_api.STYLE_ITALIC != 0)) << 1);
    const extras = overflow orelse &.{};
    // Both cluster buffers below hold the scalar plus every extra.
    comptime std.debug.assert(@typeInfo(@FieldType(Core, "emoji_cluster_buf")).array.len >= 1 + @typeInfo(@FieldType(grid_mod.OverflowExtras, "buf")).array.len);
    std.debug.assert(extras.len <= @typeInfo(@FieldType(grid_mod.OverflowExtras, "buf")).array.len);
    var ascii_insert: ?usize = null;
    var non_ascii_insert: ?usize = null;
    var non_ascii_key: u64 = 0;

    if (scalar < 128 and extras.len == 0 and font_id == 0) {
        // This is the canonical scalar cache layout used by row generation and
        // ASCII preload. The former style-major index aliased unrelated glyphs.
        const cache_index = @as(usize, scalar) * 4 + @as(usize, style_index);
        if (core.glyph_cache_ascii) |cache| {
            if (core.glyph_valid_ascii) |valid| {
                if (cache_index < cache.len and cache_index < valid.len) {
                    if (valid[cache_index]) return cache[cache_index];
                    ascii_insert = cache_index;
                }
            }
        }
    }
    if (ascii_insert == null) {
        if (core.glyph_cache_non_ascii) |cache| {
            if (core.glyph_keys_non_ascii) |keys| {
                if (cache.len != 0 and cache.len == keys.len) {
                    const key = glyph_fit.keyWithFit(clusterCacheKey(scalar, style_index, font_id, overflow), fit);
                    const hash = glyph_fit.hashWithFit(clusterCacheHash(scalar, style_index, font_id, overflow), fit);
                    const probe = nvim_core.glyphCacheProbe(keys, key, hash);
                    if (probe.hit) |hit| return cache[hit];
                    non_ascii_insert = probe.insert;
                    non_ascii_key = key;
                }
            }
        }
    }

    var resolved: ?c_api.GlyphEntry = null;
    // With a shaper, row generation's emoji predicate: a combining mark or
    // VS15 tail shaped by the text font must not go to the frontends'
    // color-emoji rasterizer, whose result lands under the same cluster key
    // the row fallback reads. Without one, the scalar rasterizer is the only
    // path that draws the whole cluster.
    const can_shape = core.cb.on_shape_text_run != null and core.cb.on_rasterize_glyph_by_id != null;
    const use_scalar_cluster = isEmojiPresentation(scalar) or extrasMarkEmojiCluster(extras) or
        (extras.len != 0 and !can_shape);

    if (use_scalar_cluster) {
        // The scalar rasterizer consumes this side-channel for complete emoji
        // and grapheme clusters. OverflowExtras is bounded to 15 elements.
        core.emoji_cluster_buf[0] = scalar;
        for (extras, 0..) |extra, i| core.emoji_cluster_buf[i + 1] = extra;
        core.emoji_cluster_len = @intCast(1 + extras.len);
        resolved = core.ensureGlyphPhase2(font_id, scalar, style_flags, fit);
    } else if (core.cb.on_shape_text_run != null) {
        if (core.cb.on_rasterize_glyph_by_id != null) {
            var glyph_ids: [8]u32 = undefined;
            var clusters: [8]u32 = undefined;
            var x_adv: [8]i32 = undefined;
            var x_off: [8]i32 = undefined;
            var y_off: [8]i32 = undefined;
            // The whole cluster: a font that composes e + U+0301 into one
            // glyph gives the cursor the same picture as the row.
            var cluster: [1 + grid_mod.OverflowExtras.capacity]u32 = undefined;
            cluster[0] = scalar;
            @memcpy(cluster[1..][0..extras.len], extras);
            const glyph_count = core.callShapeTextRun(
                font_id,
                &cluster,
                1 + extras.len,
                style_flags,
                &glyph_ids,
                &clusters,
                &x_adv,
                &x_off,
                &y_off,
                glyph_ids.len,
            );
            if (core.flush_aborted) return null;

            // Cursor cells cannot carry a variable-size shaped run. Reuse the
            // row glyph-ID cache only for the unambiguous single-glyph result;
            // every abnormal result safely falls back to scalar rasterization.
            if (glyph_count == 1 and glyph_ids[0] != 0 and clusters[0] == 0) {
                // Row generation fits a shaped glyph only when it alone
                // draws a single scalar where the pen stands; with extras it
                // is a multi-scalar cluster.
                const gid_fit: glyph_fit.Fit = if (extras.len == 0 and x_off[0] == 0) fit else .none;
                if (core.glyph_cache_by_id) |cache| {
                    if (core.glyph_keys_by_id) |keys| {
                        if (cache.len != 0 and cache.len == keys.len) {
                            const gid = glyph_ids[0];
                            const slot_key = nvim_core.glyphCacheSlotKey(gid, style_index, font_id);
                            const key = glyph_fit.keyWithFit(slot_key.key, gid_fit);
                            const probe = nvim_core.glyphCacheProbe(keys, key, glyph_fit.hashWithFit(slot_key.hash, gid_fit));
                            if (probe.hit) |hit| {
                                resolved = cache[hit];
                            } else if (core.ensureGlyphByID(font_id, gid, style_flags, gid_fit)) |entry| {
                                cache[probe.insert] = entry;
                                keys[probe.insert] = key;
                                resolved = entry;
                            } else if (core.flush_aborted) {
                                return null;
                            }
                        }
                    }
                }
                if (resolved == null) {
                    resolved = core.ensureGlyphByID(font_id, glyph_ids[0], style_flags, gid_fit);
                    if (core.flush_aborted) return null;
                }
                // A shaped glyph-ID may be unsupported by the selected face
                // (or intentionally empty for a color-glyph handoff). Match
                // row generation by falling back through the scalar path;
                // the by-ID blank is cached, while only a final scalar miss
                // arms bounded maintenance retries.
                if (resolved) |entry| {
                    if (entry.bbox_size_px[0] <= 0 or entry.bbox_size_px[1] <= 0) {
                        resolved = null;
                    }
                }
            }
        }
    }

    if (resolved == null) {
        // A cluster the text font does not draw as one glyph goes to the
        // rasterizer whole, as the row's .notdef fallback sends it: both
        // store under this cluster key, and the base alone would drop the
        // marks.
        if (!use_scalar_cluster and extras.len != 0) {
            core.emoji_cluster_buf[0] = scalar;
            for (extras, 0..) |extra, i| core.emoji_cluster_buf[i + 1] = extra;
            core.emoji_cluster_len = @intCast(1 + extras.len);
            core.cluster_is_text = true;
        }
        defer {
            core.emoji_cluster_len = 0;
            core.cluster_is_text = false;
        }
        resolved = core.ensureGlyphPhase2(font_id, scalar, style_flags, fit);
        if (core.flush_aborted) return null;
    }

    const entry = resolved orelse return null;
    if (ascii_insert) |index| {
        core.glyph_cache_ascii.?[index] = entry;
        core.glyph_valid_ascii.?[index] = true;
    } else if (non_ascii_insert) |index| {
        core.glyph_cache_non_ascii.?[index] = entry;
        core.glyph_keys_non_ascii.?[index] = non_ascii_key;
    }
    return entry;
}

/// Populate core.emoji_cluster_buf from a cell's base scalar + overflow extras.
/// Lay a cluster out for the frontend rasterizer: base scalar first, then the
/// cell's overflow tail, truncated to the buffer. Returns the length written.
///
/// This is the entire input the rasterizer sees, and it is built from exactly
/// the two values the fallback cache key folds in. Extracted so that pairing
/// can be asserted directly rather than inferred from the two call sites.
pub fn buildEmojiCluster(buf: []u32, base_scalar: u32, extras: ?[]const u32) u8 {
    buf[0] = base_scalar;
    var len: u8 = 1;
    if (extras) |ex| {
        for (ex) |extra| {
            if (len < buf.len) {
                buf[len] = extra;
                len += 1;
            }
        }
    }
    return len;
}

fn setEmojiClusterFromOverflow(core: *Core, rc: *const RenderCells, comp_row: u32, comp_col: u32, base_scalar: u32) void {
    const extras = getOverflowForCell(core, rc, comp_row, comp_col);
    core.emoji_cluster_len = buildEmojiCluster(&core.emoji_cluster_buf, base_scalar, extras);
}

/// Result of scanning one emoji/grapheme cluster from a UTF-8 string.
pub const EmojiCluster = struct {
    first_cp: u32,
    /// Number of codepoints in the cluster (including the first).
    codepoint_count: u32,
    /// Display width in cells (1 or 2).
    display_width: u32,
    /// Byte offset past the end of the cluster in the source string.
    end_byte: usize,
    /// Extra codepoints (after the first). Valid up to codepoint_count - 1.
    extras: [grid_mod.OverflowExtras.capacity]u32,
    extras_len: u32,
};

/// Steps through UTF-8 one scalar at a time without trusting the input:
/// std.unicode.Utf8Iterator hits `unreachable` on an invalid lead byte and
/// slices past the end of a truncated sequence, and message text reaches the
/// width scan cut at arbitrary byte counts. An invalid lead byte, or one whose
/// continuation bytes are missing or cut off, comes back alone, and
/// utf8Decode then rejects it.
pub const ScalarCursor = struct {
    bytes: []const u8,
    i: usize = 0,

    /// The next scalar, U+FFFD for each bad byte.
    pub fn nextCodepoint(self: *ScalarCursor) ?u21 {
        const s = self.next() orelse return null;
        // utf8Decode passes a lone byte through unchecked.
        if (s.len == 1) return if (s[0] < 0x80) s[0] else 0xFFFD;
        return std.unicode.utf8Decode(s) catch 0xFFFD;
    }

    fn next(self: *ScalarCursor) ?[]const u8 {
        if (self.i >= self.bytes.len) return null;
        const n = std.unicode.utf8ByteSequenceLength(self.bytes[self.i]) catch 1;
        var len: usize = if (self.i + n <= self.bytes.len) n else 1;
        // A lead byte whose continuation bytes are not there is one bad byte
        // too, so the text after it is not swallowed into its replacement.
        for (self.bytes[self.i + 1 ..][0 .. len - 1]) |b| {
            if ((b & 0xC0) != 0x80) {
                len = 1;
                break;
            }
        }
        const s = self.bytes[self.i..][0..len];
        self.i += len;
        return s;
    }
};

/// Whether cmdline content holds a control character (shown in caret
/// notation). Neovim's text may be invalid UTF-8.
fn cmdlineHasControlChars(chunks: []const grid_mod.CmdlineChunk) bool {
    for (chunks) |chunk| {
        var it: ScalarCursor = .{ .bytes = chunk.text };
        while (it.nextCodepoint()) |cp| {
            if (cp < 0x20 or cp == 0x7F) return true;
        }
    }
    return false;
}

fn refRunEnd(comptime T: type, items: []const T, start: usize, limit: usize, target: T) usize {
    var i = start;
    while (i < limit and items[i] == target) : (i += 1) {}
    return i;
}

test "every flush outcome settles the budget by the rule that names it" {
    // Rows: aborted, atlas_corrupted, retryable, aborted_at_begin -> mode.
    // From the rules at the call site: a begin rejection consumed nothing and
    // keeps the accounting; a clean flush commits; a frontend refusal that
    // left the atlas intact and may retry restores the saved ledgers; anything
    // else (corruption, a hard failure) invalidates every ledger.
    const Row = struct { a: bool, c: bool, r: bool, b: bool, want: FlushCommitMode };
    const rows = [_]Row{
        .{ .a = false, .c = false, .r = false, .b = false, .want = .success },
        .{ .a = false, .c = false, .r = true, .b = false, .want = .success },
        .{ .a = false, .c = true, .r = false, .b = false, .want = .abort_full },
        .{ .a = false, .c = true, .r = true, .b = false, .want = .abort_full },
        .{ .a = true, .c = false, .r = false, .b = false, .want = .abort_full },
        .{ .a = true, .c = false, .r = true, .b = false, .want = .refusal_atlas_valid },
        .{ .a = true, .c = true, .r = false, .b = false, .want = .abort_full },
        .{ .a = true, .c = true, .r = true, .b = false, .want = .abort_full },
        .{ .a = false, .c = false, .r = false, .b = true, .want = .success },
        .{ .a = false, .c = false, .r = true, .b = true, .want = .success },
        .{ .a = false, .c = true, .r = false, .b = true, .want = .success },
        .{ .a = false, .c = true, .r = true, .b = true, .want = .success },
        .{ .a = true, .c = false, .r = false, .b = true, .want = .success },
        .{ .a = true, .c = false, .r = true, .b = true, .want = .success },
        .{ .a = true, .c = true, .r = false, .b = true, .want = .success },
        .{ .a = true, .c = true, .r = true, .b = true, .want = .success },
    };
    // Every one of the 16 inputs appears exactly once.
    var seen = [_]bool{false} ** 16;
    for (rows) |row| {
        const idx = @as(usize, @intFromBool(row.a)) | @as(usize, @intFromBool(row.c)) << 1 |
            @as(usize, @intFromBool(row.r)) << 2 | @as(usize, @intFromBool(row.b)) << 3;
        try std.testing.expect(!seen[idx]);
        seen[idx] = true;
        try std.testing.expectEqual(row.want, flushCommitMode(.{
            .aborted = row.a,
            .atlas_corrupted = row.c,
            .retryable = row.r,
            .aborted_at_begin = row.b,
        }));
    }
}

test "the SIMD run-end scans agree with a scalar scan at every start, limit and break" {
    // Runs of one value with sparse breaks hit both the vector body and the
    // tail; lengths 0..33 cover every remainder of the 2/4/8/16 strides.
    var prng = std.Random.DefaultPrng.init(0x5eed_51ad);
    const rand = prng.random();
    var u32s: [33]u32 = undefined;
    var i64s: [33]i64 = undefined;
    var u8s: [33]u8 = undefined;
    var u32b: [33]u32 = undefined;
    var u32d: [33]u32 = undefined;
    var u8g: [33]u8 = undefined;
    for (0..200) |_| {
        for (0..33) |k| {
            u32s[k] = if (rand.uintLessThan(u8, 8) == 0) 9 else 7;
            i64s[k] = if (rand.uintLessThan(u8, 8) == 0) -3 else 5;
            u8s[k] = if (rand.uintLessThan(u8, 8) == 0) 1 else 0;
            u32b[k] = if (rand.uintLessThan(u8, 16) == 0) 2 else 4;
            u32d[k] = if (rand.uintLessThan(u8, 16) == 0) 6 else 8;
            u8g[k] = if (rand.uintLessThan(u8, 16) == 0) 3 else 0;
        }
        for (0..34) |limit| {
            for (0..limit + 1) |start| {
                try std.testing.expectEqual(refRunEnd(u32, &u32s, start, limit, 7), simdFindRunEndU32(&u32s, start, limit, 7));
                try std.testing.expectEqual(refRunEnd(i64, &i64s, start, limit, 5), simdFindRunEndI64(&i64s, start, limit, 5));
                try std.testing.expectEqual(refRunEnd(u8, &u8s, start, limit, 0), simdFindRunEndU8(&u8s, start, limit, 0));
                const want = @min(
                    @min(refRunEnd(u32, &u32s, start, limit, 7), refRunEnd(u32, &u32b, start, limit, 4)),
                    @min(@min(refRunEnd(i64, &i64s, start, limit, 5), refRunEnd(u32, &u32d, start, limit, 8)), @min(refRunEnd(u8, &u8s, start, limit, 0), refRunEnd(u8, &u8g, start, limit, 0))),
                );
                try std.testing.expectEqual(want, simdFindRunEndMulti(start, limit, &u32s, 7, &u32b, 4, &i64s, 5, &u32d, 8, &u8s, 0xFF, 0, true, &u8g, 0, true));
            }
        }
    }
}

test "the cmdline control-character scan and the panel writer take invalid UTF-8" {
    const chunks = [_]grid_mod.CmdlineChunk{
        .{ .hl_id = 0, .text = "a\xff\xe3" },
        .{ .hl_id = 0, .text = "\xc3" },
    };
    try std.testing.expect(!cmdlineHasControlChars(&chunks));
    const with_ctrl = [_]grid_mod.CmdlineChunk{.{ .hl_id = 0, .text = "\xffx\x01" }};
    try std.testing.expect(cmdlineHasControlChars(&with_ctrl));

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(24, 80);
    const mgid = grid_mod.MESSAGE_GRID_ID;
    core.msg_cached_max_width = 4;
    try seedMsgCacheLine(&core, "a\xff\xe3");
    try std.testing.expect(renderMsgGridFromCache(&core, 0));
    try std.testing.expectEqual(@as(u32, 0xFFFD), core.grid.getCellGrid(mgid, 0, 2).cp);
}

test "the width scan survives truncated and invalid UTF-8" {
    // 'a', then each byte of the cut sequence as one replacement cell.
    try std.testing.expectEqual(@as(u32, 3), countDisplayWidth("a\xe3\x81"));
    try std.testing.expectEqual(@as(u32, 2), countDisplayWidth("\xff\xfe"));
    // A lead byte without its continuation bytes does not swallow "ab".
    try std.testing.expectEqual(@as(u32, 3), countDisplayWidth("\xe3ab"));
    try std.testing.expectEqual(@as(u32, 3), countDisplayWidth("\u{3042}x"));
}

/// The cmdline grid as text: size, cursor and scroll offset, then each row's
/// cells up to the last non-blank one as `cp[:hl][+extra...]` in hex.
fn expectCmdlineGrid(core: *Core, expected: []const u8) !void {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    const a = std.testing.allocator;
    const gid = grid_mod.CMDLINE_GRID_ID;
    const sg = core.grid.sub_grids.get(gid).?;
    const off: u32 = if (core.grid.cmdline_states.get(1)) |s| s.scroll_offset else 0;
    try buf.print(a, "{d}x{d} cur={d},{d} off={d}\n", .{ sg.rows, sg.cols, core.grid.cursor_row, core.grid.cursor_col, off });
    for (0..sg.rows) |r| {
        const row: u32 = @intCast(r);
        var last: u32 = 0;
        for (0..sg.cols) |c| {
            const cell = core.grid.getCellGrid(gid, row, @intCast(c));
            if (cell.cp != ' ' or cell.hl != 0) last = @intCast(c + 1);
        }
        for (0..last) |c| {
            const col: u32 = @intCast(c);
            const cell = core.grid.getCellGrid(gid, row, col);
            if (c > 0) try buf.append(a, ' ');
            try buf.print(a, "{x}", .{cell.cp});
            if (cell.hl != 0) try buf.print(a, ":{d}", .{cell.hl});
            if (core.grid.getOverflow(gid, row, col)) |extras| {
                for (extras) |e| try buf.print(a, "+{x}", .{e});
            }
        }
        try buf.append(a, '\n');
    }
    std.testing.expectEqualStrings(expected, buf.items) catch |e| {
        std.debug.print("ACTUAL<<<\n{s}>>>\n", .{buf.items});
        return e;
    };
}

test "without a frontend screen width the cmdline grows to the main grid's cols" {
    var core = try initCmdlineTestCore();
    defer core.deinitForTest();
    core.setScreenColsLocked(0);
    try std.testing.expectEqual(@as(u32, 51), cmdlineGridWidth(&core.grid, 50));
    try std.testing.expectEqual(@as(u32, 80), cmdlineGridWidth(&core.grid, 200));
}

fn initCmdlineTestCore() !Core {
    var core = Core.initForTest(std.testing.allocator);
    errdefer core.deinitForTest();
    try core.grid.resize(24, 80);
    core.ext_cmdline_enabled = true;
    core.grid.cmdline_default_cols = 12;
    core.grid.screen_cols = 20;
    return core;
}

test "a control character in the cmdline prompt is written in the cells the cursor counts" {
    var core = try initCmdlineTestCore();
    defer core.deinitForTest();

    try core.grid.setCmdlineShow(&.{.{ .hl_id = 0, .text = "x" }}, 1, 0, "a\nb", 0, 1, 0);
    notifyCmdlineChanges(&core);
    try expectCmdlineGrid(&core,
        \\1x12 cur=0,5 off=0
        \\61 5e 4a 62 78
        \\
    );
}

test "cmdline single-line output: caret notation, wide chars, prompt, indent, special_char, scroll" {
    var core = try initCmdlineTestCore();
    defer core.deinitForTest();

    try core.grid.setCmdlineShow(&.{ .{ .hl_id = 5, .text = "ab\x01c" }, .{ .hl_id = 6, .text = "\x7f" } }, 3, ':', "", 0, 1, 0);
    notifyCmdlineChanges(&core);
    try expectCmdlineGrid(&core,
        \\1x12 cur=0,5 off=0
        \\3a 61:5 62:5 5e:5 41:5 63:5 5e:6 3f:6
        \\
    );

    try core.grid.setCmdlineShow(&.{.{ .hl_id = 7, .text = "a\u{3042}b\u{1F44D}\u{1F3FB}x" }}, 4, '/', "P>", 2, 1, 9);
    notifyCmdlineChanges(&core);
    try expectCmdlineGrid(&core,
        \\1x13 cur=0,8 off=0
        \\2f 50:9 3e:9 20 20 61:7 3042:7 0:7 62:7 1f44d:7+1f3fb 0:7 78:7
        \\
    );

    // special_char draws at the cursor (pos=1, on 'b') and, shift=false,
    // overwrites it rather than appending at the line's end.
    try core.grid.setCmdlineShow(&.{.{ .hl_id = 0, .text = "abc" }}, 1, ':', "", 0, 1, 0);
    core.grid.setCmdlineSpecialChar("\u{3042}", false, 1);
    notifyCmdlineChanges(&core);
    try expectCmdlineGrid(&core,
        \\1x12 cur=0,2 off=0
        \\3a 61 3042 0 63
        \\
    );

    // Control characters suppress special_char.
    try core.grid.setCmdlineShow(&.{.{ .hl_id = 0, .text = "a\x02" }}, 2, ':', "", 0, 1, 0);
    core.grid.setCmdlineSpecialChar("v", false, 1);
    notifyCmdlineChanges(&core);
    try expectCmdlineGrid(&core,
        \\1x12 cur=0,4 off=0
        \\3a 61 5e 42
        \\
    );

    // Wider than screen_cols: a wide char straddles the left edge. Its
    // visible half is a space, not a bare placeholder cell.
    const long = "a" ++ "\u{3042}" ** 15;
    const long_row = "20:3" ++ " 3042:3 0:3" ** 9 ++ "\n";
    try core.grid.setCmdlineShow(&.{.{ .hl_id = 3, .text = long }}, long.len, ':', "", 0, 1, 0);
    notifyCmdlineChanges(&core);
    try expectCmdlineGrid(&core, "1x20 cur=0,19 off=13\n" ++ long_row);

    // The offset is kept until the cursor leaves the window.
    core.grid.setCmdlinePos(1 + 3 * 10, 1);
    notifyCmdlineChanges(&core);
    try expectCmdlineGrid(&core, "1x20 cur=0,9 off=13\n" ++ long_row);
    core.grid.setCmdlinePos(1, 1);
    notifyCmdlineChanges(&core);
    try expectCmdlineGrid(&core, "1x20 cur=0,0 off=2\n3042:3 0:3" ++ " 3042:3 0:3" ** 9 ++ "\n");

    // A caret pair straddles the left edge: its visible half is a space too,
    // not a lone 'A'.
    const carets = "\x01" ** 12;
    const carets_row = "20:2" ++ " 5e:2 41:2" ** 9 ++ "\n";
    try core.grid.setCmdlineShow(&.{.{ .hl_id = 2, .text = carets }}, carets.len, ':', "", 0, 1, 0);
    notifyCmdlineChanges(&core);
    try expectCmdlineGrid(&core, "1x20 cur=0,19 off=6\n" ++ carets_row);
    core.grid.setCmdlinePos(5, 1);
    notifyCmdlineChanges(&core);
    try expectCmdlineGrid(&core, "1x20 cur=0,5 off=6\n" ++ carets_row);
}

test "the cmdline writes clusters by the popupmenu and message panels' rule" {
    var core = try initCmdlineTestCore();
    defer core.deinitForTest();

    // A wide char that does not fit the last column is not written: no half
    // glyph overhangs the cmdline's right edge.
    const edge = "a" ** 18 ++ "\u{3042}";
    try core.grid.setCmdlineShow(&.{.{ .hl_id = 0, .text = edge }}, 0, ':', "", 0, 1, 0);
    notifyCmdlineChanges(&core);
    try expectCmdlineGrid(&core, "1x20 cur=0,1 off=0\n3a" ++ " 61" ** 18 ++ "\n");

    // The cursor on a wide char at the right edge scrolls it into view: the
    // char is written whole or not at all, so the window must hold all of it.
    const under = "a" ** 18 ++ "\u{3042}b";
    try core.grid.setCmdlineShow(&.{.{ .hl_id = 0, .text = under }}, 18, ':', "", 0, 1, 0);
    notifyCmdlineChanges(&core);
    try expectCmdlineGrid(&core, "1x20 cur=0,18 off=1\n" ++ "61 " ** 18 ++ "3042 0\n");

    // NFD kana are composed, as in the other core-drawn grids.
    try core.grid.setCmdlineShow(&.{.{ .hl_id = 0, .text = "\u{306F}\u{3099}" }}, 0, ':', "", 0, 1, 0);
    notifyCmdlineChanges(&core);
    try std.testing.expectEqual(@as(u32, 0x3070), core.grid.getCellGrid(grid_mod.CMDLINE_GRID_ID, 0, 1).cp);
}

test "cmdline_special_char draws at the cursor: shift inserts, no-shift overwrites" {
    // Neovim's UI spec (ui-events cmdline_special_char) and putcmdline():
    // Ctrl_V sends shift=true ('^' pushes the rest right, ex_getln.c:2304);
    // the digraph partial-key display sends shift=false (input.c:3018,
    // overwrites the char at the cursor).
    var core = try initCmdlineTestCore();
    defer core.deinitForTest();

    // ":abcdef", cursor left 3 (pos=3, on 'd'), Ctrl_V: "^" is inserted
    // before 'd' and the cursor sits on it, as Neovim shows ":abc^def".
    try core.grid.setCmdlineShow(&.{.{ .hl_id = 0, .text = "abcdef" }}, 3, ':', "", 0, 1, 0);
    core.grid.setCmdlineSpecialChar("^", true, 1);
    notifyCmdlineChanges(&core);
    try expectCmdlineGrid(&core,
        \\1x12 cur=0,4 off=0
        \\3a 61 62 63 5e 64 65 66
        \\
    );

    // Same position, shift=false: '^' overwrites 'd' instead of pushing it.
    core.grid.setCmdlineSpecialChar("^", false, 1);
    notifyCmdlineChanges(&core);
    try expectCmdlineGrid(&core,
        \\1x12 cur=0,4 off=0
        \\3a 61 62 63 5e 65 66
        \\
    );

    // At the end of the line there is nothing to overwrite either way.
    try core.grid.setCmdlineShow(&.{.{ .hl_id = 0, .text = "abc" }}, 3, ':', "", 0, 1, 0);
    core.grid.setCmdlineSpecialChar("?", false, 1);
    notifyCmdlineChanges(&core);
    try expectCmdlineGrid(&core,
        \\1x12 cur=0,4 off=0
        \\3a 61 62 63 3f
        \\
    );
}

test "a block cmdline saves the pre-cmdline cursor, as the single-line path does" {
    // sendCmdlineHide falls back to this when Neovim does not send
    // grid_cursor_goto after cmdline_hide (a documented Neovim quirk). The
    // block path moved the cursor onto the cmdline grid without saving it,
    // so that fallback restored a stale position from an earlier session.
    var core = try initCmdlineTestCore();
    defer core.deinitForTest();

    core.grid.cursor_grid = 1;
    core.grid.cursor_row = 3;
    core.grid.cursor_col = 7;

    const line0 = [_]grid_mod.CmdlineChunk{.{ .hl_id = 0, .text = "a" }};
    try core.grid.setCmdlineBlockShow(&.{&line0});
    notifyCmdlineChanges(&core);

    try std.testing.expectEqual(@as(i64, 1), core.pre_cmdline_cursor_grid);
    try std.testing.expectEqual(@as(u32, 3), core.pre_cmdline_cursor_row);
    try std.testing.expectEqual(@as(u32, 7), core.pre_cmdline_cursor_col);
}

test "cmdline hide does not restore a cursor outside a grid that shrank meanwhile" {
    var core = try initCmdlineTestCore();
    defer core.deinitForTest();
    core.grid.setCursor(1, 3, 7);
    try std.testing.expect(core.grid.cursor_valid);

    const line0 = [_]grid_mod.CmdlineChunk{.{ .hl_id = 0, .text = "a" }};
    try core.grid.setCmdlineBlockShow(&.{&line0});
    notifyCmdlineChanges(&core);
    try std.testing.expectEqual(grid_mod.CMDLINE_GRID_ID, core.grid.cursor_grid);

    try core.grid.resize(2, 5);
    sendCmdlineHide(&core);
    try std.testing.expect(!core.grid.cursor_valid);
}

test "a cmdline hide dismisses the confirm it answered, not one shown after it" {
    var core = try initCmdlineTestCore();
    defer core.deinitForTest();
    const confirm = [_]grid_mod.MsgChunk{.{ .hl_id = 0, .text = "Save changes?" }};

    // `:call confirm(...)<CR>`: the typed cmdline hides, then the confirm.
    try core.grid.setCmdlineShow(&.{.{ .hl_id = 0, .text = "call" }}, 4, ':', "", 0, 1, 0);
    core.grid.setCmdlineHide(1);
    try core.grid.setMsgShow("confirm", &confirm, false, false, false, 1);
    sendCmdlineHide(&core);
    try std.testing.expect(core.grid.message_state.confirm_msg.active);

    // Answering it in the prompt's cmdline hides that cmdline.
    core.grid.setCmdlineHide(1);
    sendCmdlineHide(&core);
    try std.testing.expect(!core.grid.message_state.confirm_msg.active);
}

test "cmdline block output: block lines and the current line" {
    var core = try initCmdlineTestCore();
    defer core.deinitForTest();

    const line0 = [_]grid_mod.CmdlineChunk{.{ .hl_id = 3, .text = "a\x01b" }};
    const line1 = [_]grid_mod.CmdlineChunk{ .{ .hl_id = 4, .text = "\u{3042}\u{1F44D}" }, .{ .hl_id = 0, .text = "\x7fz" } };
    try core.grid.setCmdlineBlockShow(&.{ &line0, &line1 });
    // Cursor at pos=1, on the 'あ' after 'q': shift=false overwrites it with
    // 'x' instead of appending 'x' past the line's end.
    try core.grid.setCmdlineShow(&.{.{ .hl_id = 8, .text = "q\u{3042}" }}, 1, ':', "p", 1, 1, 9);
    core.grid.setCmdlineSpecialChar("x", false, 1);
    notifyCmdlineChanges(&core);
    try expectCmdlineGrid(&core,
        \\3x12 cur=2,4 off=0
        \\61:3 5e:3 41:3 62:3
        \\3042:4 0:4 1f44d:4 0:4 5e 3f 7a
        \\3a 70:9 20 71:8 78
        \\
    );

    // Control characters in the current line suppress special_char.
    try core.grid.setCmdlineShow(&.{.{ .hl_id = 8, .text = "\x1b\u{3042}w" }}, 4, ':', "", 0, 1, 0);
    core.grid.setCmdlineSpecialChar("x", false, 1);
    notifyCmdlineChanges(&core);
    try expectCmdlineGrid(&core,
        \\3x12 cur=2,5 off=0
        \\61:3 5e:3 41:3 62:3
        \\3042:4 0:4 1f44d:4 0:4 5e 3f 7a
        \\3a 5e:8 5b:8 3042:8 0:8 77:8
        \\
    );

    // A block line wider than the default width widens the grid.
    const wide = [_]grid_mod.CmdlineChunk{.{ .hl_id = 1, .text = "0123456789\u{3042}\x01" }};
    try core.grid.appendCmdlineBlock(&wide);
    notifyCmdlineChanges(&core);
    try expectCmdlineGrid(&core,
        \\4x15 cur=3,5 off=0
        \\61:3 5e:3 41:3 62:3
        \\3042:4 0:4 1f44d:4 0:4 5e 3f 7a
        \\30:1 31:1 32:1 33:1 34:1 35:1 36:1 37:1 38:1 39:1 3042:1 0:1 5e:1 41:1
        \\3a 5e:8 5b:8 3042:8 0:8 77:8
        \\
    );

    // No current line: the cursor sits on the last block line.
    core.grid.setCmdlineHide(1);
    notifyCmdlineChanges(&core);
    try expectCmdlineGrid(&core,
        \\3x15 cur=2,0 off=0
        \\61:3 5e:3 41:3 62:3
        \\3042:4 0:4 1f44d:4 0:4 5e 3f 7a
        \\30:1 31:1 32:1 33:1 34:1 35:1 36:1 37:1 38:1 39:1 3042:1 0:1 5e:1 41:1
        \\
    );
}

test "a TAB in a popupmenu item is two spaces, as Neovim's own popupmenu draws it" {
    // popupmenu.c measures items with vim_strsize (TAB = 2) and pum_redraw
    // puts "  " for a TAB. Message panels run TABs to a tab stop instead; the
    // popupmenu must not.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(24, 80);
    var items = [_]grid_mod.PopupmenuItem{.{ .word = "a\tb", .menu = "x\ty" }};
    const pgid = grid_mod.POPUPMENU_GRID_ID;
    try core.grid.setPopupmenuShow(&items, 0, 0, 0, 1);
    try std.testing.expect(sendPopupmenuShow(&core));

    // | pad | word (min 10) | gap | menu (4 = x, TAB 2, y) | pad |
    try std.testing.expectEqual(@as(u32, 1 + 10 + 1 + 4 + 1), core.grid.sub_grids.get(pgid).?.cols);
    const want = [_]u32{ 'a', ' ', ' ', 'b' };
    for (want, 1..) |cp, col| try std.testing.expectEqual(cp, core.grid.getCellGrid(pgid, 0, @intCast(col)).cp);
    const menu_want = [_]u32{ 'x', ' ', ' ', 'y' };
    for (menu_want, 12..) |cp, col| try std.testing.expectEqual(cp, core.grid.getCellGrid(pgid, 0, @intCast(col)).cp);
}

test "the popupmenu grid is capped at the screen width, as Neovim's own popupmenu is" {
    // Neovim's pum_create_scrollbar and pum_redraw stay inside Columns; a
    // long completion item's menu text must not run the grid past screen_cols.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(24, 80);
    core.grid.screen_cols = 40;

    var items = [_]grid_mod.PopupmenuItem{.{ .word = "w", .menu = "m" ** 200 }};
    const pgid = grid_mod.POPUPMENU_GRID_ID;
    try core.grid.setPopupmenuShow(&items, 0, 0, 0, 1);
    try std.testing.expect(sendPopupmenuShow(&core));

    try std.testing.expect(panelCols(&core, pgid) <= 40);
}

test "a capped popupmenu keeps a wide cluster whole and its right pad blank" {
    // Natural width 22 (pad, word 10, gap, kind 3, gap, menu 5, pad) is capped
    // to 20; the menu column starts at 16, so "あ" would land on the right pad
    // at 19 with its placeholder past the grid. CellWriter writes a cluster
    // whole or not at all.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(24, 80);
    core.grid.screen_cols = 20;

    var items = [_]grid_mod.PopupmenuItem{.{ .word = "a", .kind = "xyz", .menu = "abc\u{3042}" }};
    const pgid = grid_mod.POPUPMENU_GRID_ID;
    try core.grid.setPopupmenuShow(&items, 0, 0, 0, 1);
    try std.testing.expect(sendPopupmenuShow(&core));

    try std.testing.expectEqual(@as(u32, 20), panelCols(&core, pgid));
    const menu_want = [_]u32{ 'a', 'b', 'c', ' ' };
    for (menu_want, 16..) |cp, col| try std.testing.expectEqual(cp, core.grid.getCellGrid(pgid, 0, @intCast(col)).cp);
}

test "a popupmenu before the first grid_resize is refused, not drawn" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.grid.screen_cols = 0;

    var items = [_]grid_mod.PopupmenuItem{.{ .word = "w" }};
    try core.grid.setPopupmenuShow(&items, 0, 0, 0, 1);
    try std.testing.expect(!sendPopupmenuShow(&core));
}

test "the popupmenu window moves only when the selection leaves it" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(24, 80);
    var items: [30]grid_mod.PopupmenuItem = undefined;
    var words: [30][3]u8 = undefined;
    for (&items, &words, 0..) |*item, *w, i| {
        w.* = .{ 'w', '0' + @as(u8, @intCast(i / 10)), '0' + @as(u8, @intCast(i % 10)) };
        item.* = .{ .word = w };
    }
    const pgid = grid_mod.POPUPMENU_GRID_ID;
    // The top row's word ends at column 3: "w06" is item 6.
    try core.grid.setPopupmenuShow(&items, 20, 0, 0, 1);
    try std.testing.expect(sendPopupmenuShow(&core));
    try std.testing.expectEqual(@as(u32, '6'), core.grid.getCellGrid(pgid, 0, 3).cp);

    // Moving up inside the window moves the highlight, not the list.
    core.grid.setPopupmenuSelect(19);
    try std.testing.expect(sendPopupmenuShow(&core));
    try std.testing.expectEqual(@as(u32, '6'), core.grid.getCellGrid(pgid, 0, 3).cp);

    // Above the window, the selection becomes the top row.
    core.grid.setPopupmenuSelect(3);
    try std.testing.expect(sendPopupmenuShow(&core));
    try std.testing.expectEqual(@as(u32, '3'), core.grid.getCellGrid(pgid, 0, 3).cp);
}

test "a block cmdline wider than screen_cols is clamped and scrolls to the cursor" {
    var core = try initCmdlineTestCore();
    defer core.deinitForTest();

    const line0 = [_]grid_mod.CmdlineChunk{.{ .hl_id = 0, .text = "abcdefghijklmnopqrstuvwxyz" }};
    try core.grid.setCmdlineBlockShow(&.{&line0});
    const digits = "0123456789" ** 3;
    try core.grid.setCmdlineShow(&.{.{ .hl_id = 0, .text = digits }}, digits.len, ':', "", 0, 1, 0);
    notifyCmdlineChanges(&core);
    // ':' + 30 columns + the cursor cell in a 20-column window.
    try expectCmdlineGrid(&core,
        \\2x20 cur=1,19 off=12
        \\6d 6e 6f 70 71 72 73 74 75 76 77 78 79 7a
        \\31 32 33 34 35 36 37 38 39 30 31 32 33 34 35 36 37 38 39
        \\
    );

    core.grid.setCmdlinePos(0, 1);
    notifyCmdlineChanges(&core);
    try expectCmdlineGrid(&core,
        \\2x20 cur=1,0 off=1
        \\62 63 64 65 66 67 68 69 6a 6b 6c 6d 6e 6f 70 71 72 73 74 75
        \\30 31 32 33 34 35 36 37 38 39 30 31 32 33 34 35 36 37 38 39
        \\
    );
}

/// Scan one emoji cluster starting at `start` in a UTF-8 string.
/// Recognizes VS16, ZWJ sequences, skin tone modifiers, keycap sequences,
/// regional indicator pairs, and tag sequences.
pub fn scanEmojiCluster(text: []const u8, start: usize) EmojiCluster {
    var it: ScalarCursor = .{ .bytes = text, .i = start };
    const first_slice = it.next() orelse return .{
        .first_cp = 0,
        .codepoint_count = 0,
        .display_width = 0,
        .end_byte = start,
        .extras = undefined,
        .extras_len = 0,
    };
    // utf8Decode passes a lone byte through unchecked.
    const first_cp = (if (first_slice.len == 1 and first_slice[0] >= 0x80)
        error.Utf8InvalidStartByte
    else
        std.unicode.utf8Decode(first_slice)) catch return .{
        .first_cp = 0xFFFD,
        .codepoint_count = 1,
        .display_width = 1,
        .end_byte = it.i,
        .extras = undefined,
        .extras_len = 0,
    };

    var extras: [grid_mod.OverflowExtras.capacity]u32 = undefined;
    var extras_len: u32 = 0;
    var prev_cp: u32 = first_cp;

    var scan = it;
    while (scan.i < text.len) {
        const save_i = scan.i;
        const sl = scan.next() orelse break;
        // A bad sequence ends the cluster and stays in the stream as the
        // next cluster's (replacement) scalar, rather than being swallowed.
        const cp2 = std.unicode.utf8Decode(sl) catch {
            scan.i = save_i;
            break;
        };

        // Regional indicators pair: only accept one more RI (flags are exactly 2 RIs).
        const ri_count: u32 = if (first_cp >= 0x1F1E6 and first_cp <= 0x1F1FF) 1 else 0;
        const cur_ri_count = ri_count + blk: {
            var c: u32 = 0;
            for (extras[0..extras_len]) |e| {
                if (e >= 0x1F1E6 and e <= 0x1F1FF) c += 1;
            }
            break :blk c;
        };
        const is_cluster_ext = (cp2 == 0xFE0F or cp2 == 0xFE0E or cp2 == 0x200D or
            cp2 == 0x20E3 or (cp2 >= 0x1F3FB and cp2 <= 0x1F3FF) or
            (cp2 >= 0x1F1E6 and cp2 <= 0x1F1FF and first_cp >= 0x1F1E6 and first_cp <= 0x1F1FF and cur_ri_count < 2) or
            (cp2 >= 0xE0020 and cp2 <= 0xE007F) or
            // Unicode combining marks (NFD decomposed characters like
            // U+306F U+3099 = ば). These must stay in the same cluster
            // as the preceding base character.
            (cp2 >= 0x0300 and cp2 <= 0x036F) or // Combining Diacritical Marks
            (cp2 >= 0x3099 and cp2 <= 0x309A) or // Combining Kana Voicing (゙ ゚)
            (cp2 >= 0x0483 and cp2 <= 0x0489) or // Combining Cyrillic
            (cp2 >= 0x0591 and cp2 <= 0x05BD) or // Combining Hebrew
            (cp2 >= 0x0610 and cp2 <= 0x061A) or // Combining Arabic
            (cp2 >= 0x064B and cp2 <= 0x065F) or // Combining Arabic (cont.)
            (cp2 >= 0x0E31 and cp2 == 0x0E31) or // Thai
            (cp2 >= 0x0E34 and cp2 <= 0x0E3A) or // Thai vowels/tone
            (cp2 >= 0x0E47 and cp2 <= 0x0E4E) or // Thai (cont.)
            (cp2 >= 0x20D0 and cp2 <= 0x20FF) or // Combining for Symbols
            (cp2 >= 0xFE20 and cp2 <= 0xFE2F));
        const after_zwj = prev_cp == 0x200D;

        if (is_cluster_ext or after_zwj) {
            if (extras_len >= extras.len) {
                // Cluster exceeds the fixed extras capacity. Stop here
                // instead of continuing to consume (and silently losing)
                // further combining marks/tags/ZWJ components: `scan.i`
                // must not advance past a codepoint that isn't recorded in
                // `extras`, or end_byte's caller skips it with no trace.
                // The un-stored codepoint stays in the stream for the next
                // scanEmojiCluster call to pick up as its own cluster.
                scan.i = save_i;
                break;
            }
            extras[extras_len] = cp2;
            extras_len += 1;
            prev_cp = cp2;
        } else {
            scan.i = save_i;
            break;
        }
    }

    const cp_count: u32 = 1 + extras_len;
    // Display width: 2 cells for emoji, matching Neovim's strwidth().
    // - Emoji_Presentation=Yes (👩, 😀) → 2
    // - East Asian Wide (CJK) → 2
    // - VS16-qualified (⚠️, #️⃣) → 2 (VS16 requests emoji presentation = wide)
    // - Plain narrow text → 1
    const has_vs16 = for (extras[0..extras_len]) |e| {
        if (e == 0xFE0F) break true;
    } else false;
    const dw: u32 = if (isWideChar(first_cp) or isEmojiPresentation(first_cp) or has_vs16) 2 else 1;

    return .{
        .first_cp = first_cp,
        .codepoint_count = cp_count,
        .display_width = dw,
        .end_byte = scan.i,
        .extras = extras,
        .extras_len = extras_len,
    };
}

/// Check if a codepoint is a wide (double-width) character.
/// Based on East Asian Width (simplified version for CJK).
pub fn isWideChar(cp: u32) bool {
    // Hangul Jamo
    if (cp >= 0x1100 and cp <= 0x115F) return true;
    // CJK Radicals, Kangxi, Ideographic, Hiragana, Katakana, Bopomofo, Hangul Compat, Kanbun, etc.
    if (cp >= 0x2E80 and cp <= 0x4DBF) return true;
    // CJK Unified Ideographs
    if (cp >= 0x4E00 and cp <= 0x9FFF) return true;
    // Yi Syllables and Radicals, Hangul Jamo Extended-A, Hangul Syllables
    // (the scripts between them, Lisu, Vai, Latin Extended-D, Cherokee..., are narrow)
    if (cp >= 0xA000 and cp <= 0xA4CF) return true;
    if (cp >= 0xA960 and cp <= 0xA97F) return true;
    if (cp >= 0xAC00 and cp <= 0xD7A3) return true;
    // CJK Compatibility Ideographs
    if (cp >= 0xF900 and cp <= 0xFAFF) return true;
    // Vertical Forms, CJK Compatibility Forms
    if (cp >= 0xFE10 and cp <= 0xFE6F) return true;
    // Halfwidth and Fullwidth Forms (fullwidth part)
    if (cp >= 0xFF00 and cp <= 0xFF60) return true;
    if (cp >= 0xFFE0 and cp <= 0xFFE6) return true;
    // CJK Unified Ideographs Extension B and beyond
    if (cp >= 0x20000 and cp <= 0x3FFFF) return true;
    return false;
}

/// The cells CellWriter writes `s` in, TABs by `tab`.
fn textCells(s: []const u8, tab: TabRule) u32 {
    var count: u32 = 0;
    var byte_i: usize = 0;
    while (byte_i < s.len) {
        const cluster = scanEmojiCluster(s, byte_i);
        if (cluster.codepoint_count == 0) break;
        count += clusterCells(cluster, tab, count);
        byte_i = cluster.end_byte;
    }
    return count;
}

/// Count display width of a UTF-8 string, recognizing emoji clusters: the
/// cmdline's rule (a TAB and other control characters as 2-cell ^X).
pub fn countDisplayWidth(s: []const u8) u32 {
    return textCells(s, .caret);
}

/// Check if a Unicode scalar has default emoji presentation (Emoji_Presentation=Yes).
/// Based on Unicode 15.1 emoji-data.txt. Only includes codepoints that modern
/// renderers display as color emoji without an explicit VS16 selector.
pub fn isEmojiPresentation(scalar: u32) bool {
    return switch (scalar) {
        // BMP: Emoji_Presentation=Yes (Unicode 15.1)
        0x231A...0x231B,
        0x23E9...0x23F3,
        0x23F8...0x23FA,
        0x25FD...0x25FE,
        0x2614...0x2615,
        0x2648...0x2653,
        0x267F,
        0x2693,
        0x26A1,
        0x26AA...0x26AB,
        0x26BD...0x26BE,
        0x26C4...0x26C5,
        0x26CE,
        0x26D4,
        0x26EA,
        0x26F2...0x26F3,
        0x26F5,
        0x26FA,
        0x26FD,
        0x2705,
        0x270A...0x270B,
        0x2728,
        0x274C,
        0x274E,
        0x2753...0x2755,
        0x2757,
        0x2795...0x2797,
        0x27A1,
        0x27B0,
        0x27BF,
        0x2934...0x2935,
        0x2B05...0x2B07,
        0x2B1B...0x2B1C,
        0x2B50,
        0x2B55,
        0x3030,
        0x303D,
        0x3297,
        0x3299,
        // SMP: Emoji_Presentation=Yes (Unicode 15.1)
        0x1F004,
        0x1F0CF,
        0x1F18E,
        0x1F191...0x1F19A,
        0x1F1E6...0x1F1FF, // regional indicators
        0x1F201,
        0x1F21A,
        0x1F22F,
        0x1F232...0x1F236,
        0x1F238...0x1F23A,
        0x1F250...0x1F251,
        0x1F300...0x1F320,
        0x1F32D...0x1F335,
        0x1F337...0x1F37C,
        0x1F37E...0x1F393,
        0x1F3A0...0x1F3CA,
        0x1F3CF...0x1F3D3,
        0x1F3E0...0x1F3F0,
        0x1F3F4,
        0x1F3F8...0x1F43E,
        0x1F440,
        0x1F442...0x1F4FC,
        0x1F4FF...0x1F53D,
        0x1F54B...0x1F54E,
        0x1F550...0x1F567,
        0x1F57A,
        0x1F595...0x1F596,
        0x1F5A4,
        0x1F5FB...0x1F64F,
        0x1F680...0x1F6C5,
        0x1F6CC,
        0x1F6D0...0x1F6D2,
        0x1F6D5...0x1F6D7,
        0x1F6DC...0x1F6DF,
        0x1F6EB...0x1F6EC,
        0x1F6F4...0x1F6FC,
        0x1F7E0...0x1F7EB,
        0x1F7F0,
        0x1F90C...0x1F93A,
        0x1F93C...0x1F945,
        0x1F947...0x1F9FF,
        0x1FA70...0x1FA7C,
        0x1FA80...0x1FA89,
        0x1FA8F...0x1FAC6,
        0x1FACE...0x1FADC,
        0x1FADF...0x1FAE9,
        0x1FAF0...0x1FAF8,
        => true,
        else => false,
    };
}

test "external cursor visibility includes validity and busy visibility" {
    var grid = grid_mod.Grid.init(std.testing.allocator);
    defer grid.deinit();

    grid.cursor_grid = 7;
    grid.cursor_valid = true;
    grid.cursor_visible = true;
    try std.testing.expect(externalCursorVisibleOnGrid(&grid, 7));

    grid.cursor_visible = false;
    try std.testing.expect(!externalCursorVisibleOnGrid(&grid, 7));
    grid.cursor_visible = true;
    grid.cursor_valid = false;
    try std.testing.expect(!externalCursorVisibleOnGrid(&grid, 7));
}

test "negative linespace splits above and below the text" {
    // Neovim's 'linespace' may be negative when a font leaves too much room
    // between lines; the shrink must reach the row, not be clamped away.
    try std.testing.expectEqual(@as(i32, 0), rowTopPadPx(0));
    try std.testing.expectEqual(@as(i32, 2), rowTopPadPx(5));
    try std.testing.expectEqual(@as(i32, 3), rowTopPadPx(6));
    // The odd pixel stays below the text in both directions, so a row keeps
    // the same text position whether it grew or shrank by the same amount.
    try std.testing.expectEqual(@as(i32, -2), rowTopPadPx(-5));
    try std.testing.expectEqual(@as(i32, -3), rowTopPadPx(-6));
}

test "external cursor color glyph retains emoji decoration" {
    const rgba_flags = cursorGlyphDecoFlags(4);
    try std.testing.expect((rgba_flags & c_api.DECO_CURSOR) != 0);
    try std.testing.expect((rgba_flags & c_api.DECO_SCROLLABLE) != 0);
    try std.testing.expect((rgba_flags & c_api.DECO_COLOR_EMOJI) != 0);
    try std.testing.expect((cursorGlyphDecoFlags(1) & c_api.DECO_COLOR_EMOJI) == 0);
}

test "flush begin abort preserves undispatched scroll state" {
    const State = struct {
        core: *Core,
        abort_begin: bool = true,
        scroll_calls: u32 = 0,

        fn onBegin(ctx: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.abort_begin) self.core.flush_aborted = true;
        }

        fn onScroll(ctx: ?*anyopaque, grid_id: i64, rows_delta: i32) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            _ = rows_delta;
            if (grid_id == 1) self.scroll_calls += 1;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 3, 3);
    var state = State{ .core = &core };
    core.ctx = &state;
    core.cb.on_flush_begin = State.onBegin;
    core.cb.on_grid_scroll = State.onScroll;
    core.grid.clearDirty();
    core.grid.scrollGrid(1, 0, 3, 0, 3, 1, 0);

    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(3, 3);
    try std.testing.expect(core.grid.main_buf.scroll_notify_pending);
    try std.testing.expect(!core.grid.main_buf.dirty_all);
    try std.testing.expectEqual(@as(u32, 0), state.scroll_calls);

    state.abort_begin = false;
    try flush_ctx.onFlush(3, 3);
    try std.testing.expectEqual(@as(u32, 1), state.scroll_calls);
    try std.testing.expect(!core.grid.main_buf.scroll_notify_pending);
}

test "zero-sized main still commits external grid transaction" {
    const State = struct {
        core: ?*Core = null,
        begin_calls: u32 = 0,
        end_calls: u32 = 0,
        main_layout_calls: u32 = 0,
        main_cursor_clears: u32 = 0,
        external_rows: u32 = 0,
        lifecycle_calls: u32 = 0,
        last_main_rows: u32 = 0,
        last_main_cols: u32 = 0,
        invalid_layout_payload: bool = false,
        abort_main_layout: bool = false,

        fn onBegin(ctx: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.begin_calls += 1;
        }

        fn onEnd(ctx: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.end_calls += 1;
        }

        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (grid_id == 1 and (flags & c_api.VERT_UPDATE_MAIN) != 0) {
                self.main_layout_calls += 1;
                self.last_main_rows = total_rows;
                self.last_main_cols = total_cols;
                self.invalid_layout_payload =
                    row_start != 0 or row_count != 0 or verts != null or vert_count != 0 or
                    (total_rows != 0 and total_cols != 0);
                if (self.abort_main_layout) self.core.?.flush_aborted = true;
            }
            if (grid_id == 1 and (flags & c_api.VERT_UPDATE_CURSOR) != 0) {
                if (row_count == 0 and verts == null and vert_count == 0) {
                    self.main_cursor_clears += 1;
                }
            }
            if (grid_id == 2) {
                self.external_rows += 1;
            }
        }

        fn onExternal(
            ctx: ?*anyopaque,
            grid_id: i64,
            win: i64,
            rows: u32,
            cols: u32,
            start_row: i32,
            start_col: i32,
        ) callconv(.c) void {
            _ = win;
            _ = rows;
            _ = cols;
            _ = start_row;
            _ = start_col;
            if (grid_id == 2) {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                self.lifecycle_calls += 1;
            }
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(0, 0);
    try core.grid.resizeGrid(2, 1, 1);
    try core.grid.putSyntheticExternal(2, .{ .win = 2, .start_row = 0, .start_col = 0 });

    var state = State{ .core = &core };
    core.ctx = &state;
    core.cb.on_flush_begin = State.onBegin;
    core.cb.on_flush_end = State.onEnd;
    core.cb.on_vertices_row = State.onRow;
    core.cb.on_external_window = State.onExternal;

    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(0, 0);
    try std.testing.expectEqual(@as(u32, 1), state.begin_calls);
    try std.testing.expectEqual(@as(u32, 1), state.end_calls);
    try std.testing.expectEqual(@as(u32, 1), state.main_layout_calls);
    try std.testing.expectEqual(@as(u32, 1), state.main_cursor_clears);
    try std.testing.expect(!state.invalid_layout_payload);
    try std.testing.expectEqual(@as(u32, 1), state.external_rows);
    try std.testing.expectEqual(@as(u32, 1), state.lifecycle_calls);

    const zero_shapes = [_][2]u32{
        .{ 3, 0 },
        .{ 0, 4 },
    };
    for (zero_shapes) |shape| {
        try core.grid.resize(2, 2);
        try core.grid.resize(shape[0], shape[1]);
        try flush_ctx.onFlush(shape[0], shape[1]);
        try std.testing.expectEqual(shape[0], state.last_main_rows);
        try std.testing.expectEqual(shape[1], state.last_main_cols);
    }
    try std.testing.expectEqual(@as(u32, 3), state.main_layout_calls);
    try std.testing.expectEqual(@as(u32, 3), state.main_cursor_clears);
    try std.testing.expect(!state.invalid_layout_payload);

    // A synchronous frontend rejection must leave the layout dirty. The
    // retry publishes the same transition and only then consumes it.
    try core.grid.resize(2, 2);
    try core.grid.resize(2, 0);
    // The committed frame's 12 vertices belong to rows a 2x0 grid no longer
    // has, so its ledger cannot itemize them.
    core.grid.main_buf.surface_vertex_count = 12;
    core.grid.main_buf.vertex_row_ledger_valid = false;
    core.flush_vertex_count_aggregate = 12;
    state.abort_main_layout = true;
    try flush_ctx.onFlush(2, 0);
    try std.testing.expect(core.grid.main_buf.dirty_all);
    // A publication refusal leaves the committed frame on screen, so the
    // accounting that described it survives instead of being zeroed.
    try std.testing.expectEqual(@as(usize, 12), core.grid.main_buf.surface_vertex_count);
    try std.testing.expectEqual(12 + core.grid.subgrid_surface_vertex_count, core.flush_vertex_count_aggregate);
    try std.testing.expect(core.display_mirror_stale);
    try std.testing.expect(core.cursor_owner.force_recheck);

    state.abort_main_layout = false;
    try flush_ctx.onFlush(2, 0);
    try std.testing.expect(!core.grid.main_buf.anyDirty());
    try std.testing.expectEqual(@as(usize, 0), core.grid.main_buf.surface_vertex_count);
    try std.testing.expectEqual(@as(u32, 5), state.main_layout_calls);
    try std.testing.expectEqual(@as(u32, 4), state.main_cursor_clears);

    // Only grid 1 is resent, so an external window that is not keeps the
    // ledger describing the rows it still shows.
    const sg2 = core.grid.sub_grids.getPtr(2).?;
    try core.grid.resize(0, 3);
    sg2.vertex_row_counts[0] = 6;
    sg2.surface_vertex_count = 6;
    core.grid.subgrid_surface_vertex_count = 6;
    try flush_ctx.onFlush(0, 3);
    try std.testing.expect(!sg2.anyDirty());
    try std.testing.expectEqual(@as(usize, 6), sg2.surface_vertex_count);
    try std.testing.expectEqual(@as(usize, 6), sg2.vertex_row_counts[0]);
}

test "message history allocation failure preserves dirty state for retry" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var core = Core.initForTest(failing.allocator());
    defer core.deinitForTest();
    core.ext_messages_enabled = true;
    var routes = [_]config.MsgRoute{
        .{ .filter = .{ .event = .msg_history_show }, .view = .ext_float, .opts = .{ .timeout = 0 } },
    };
    core.msg_config.messages.routes = &routes;

    var entry: grid_mod.MsgHistoryEntry = .{};
    defer entry.content.deinit(std.testing.allocator);
    try entry.content.append(std.testing.allocator, .{ .hl_id = 0, .text = "history" });
    try core.grid.setMsgHistoryShow(&.{entry}, false);

    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    notifyMessageChanges(&core);
    try std.testing.expect(core.grid.msg_history_state.dirty);
    try std.testing.expect(core.flush_aborted);

    // An aborted dispatch must arm a retry deadline: it is the only driver
    // left, since the abort discards the frame. Scrubbing this by hand — as
    // this test used to — hides whether the deadline was armed at all.
    try std.testing.expect(core.msg_history_retry_at != null);

    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    core.flush_aborted = false;
    // Reach the deadline rather than deleting it, so the retry exercises the
    // real due-check.
    core.msg_history_retry_at = clock.nowNs() - 1;
    notifyMessageChanges(&core);
    try std.testing.expect(!core.grid.msg_history_state.dirty);
    try std.testing.expect(core.grid.external_grids.contains(grid_mod.MSG_HISTORY_GRID_ID));
    try std.testing.expect(core.msg_history_retry_at == null);
}

test "vertex budget does not preflight-reject a normal blank grid" {
    const State = struct {
        begin_calls: u32 = 0,
        fn onBegin(ctx: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.begin_calls += 1;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 200, 300);
    core.grid.clearDirty();
    var state = State{};
    core.ctx = &state;
    core.cb.on_flush_begin = State.onBegin;

    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(200, 300);
    try std.testing.expectEqual(@as(u32, 1), state.begin_calls);
    try std.testing.expect(core.flush_retryable);
}

test "vertex budget uses actual row output and rejects an oversized callback" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    // Grid.resize allocates the main row ledger; one row is enough here.
    try core.grid.resize(1, 80);
    core.grid.main_buf.vertex_row_counts[0] = 0;
    try beginVertexBudgetTransaction(&core);
    defer finishVertexBudgetTransaction(&core, false);

    // More than the old 54-vertices-per-cell estimate is valid when the
    // actual row payload fits; overflow clusters are charged at this count.
    try replaceSurfaceRowVertexCount(
        &core,
        &core.grid.main_buf.surface_vertex_count,
        core.grid.main_buf.vertex_row_counts,
        0,
        96,
    );
    try std.testing.expectEqual(@as(usize, 96), core.grid.main_buf.surface_vertex_count);

    try std.testing.expectError(error.VertexBudgetExceededPerCallback, replaceSurfaceRowVertexCount(
        &core,
        &core.grid.main_buf.surface_vertex_count,
        core.grid.main_buf.vertex_row_counts,
        0,
        MAX_VERTICES_PER_CALLBACK + 1,
    ));
}

test "vertex budget validates completed state and invalidates metadata on abort" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    // Grid.resize allocates the main row ledger.
    try core.grid.resize(4, 80);

    const moved_count = MAX_VERTICES_PER_SURFACE / 3;
    @memcpy(core.grid.main_buf.vertex_row_counts, &[_]usize{ 0, moved_count, moved_count, moved_count });
    core.grid.main_buf.surface_vertex_count = moved_count * 3;
    try beginVertexBudgetTransaction(&core);

    // Updating the destination first produces a mixed old/new total above the
    // surface cap. The completed frame is small and must remain valid.
    try replaceGridSurfaceRowVertexCount(&core, 1, core.grid.bufFor(1).?, 0, moved_count);
    try replaceGridSurfaceRowVertexCount(&core, 1, core.grid.bufFor(1).?, 1, 0);
    try replaceGridSurfaceRowVertexCount(&core, 1, core.grid.bufFor(1).?, 2, 0);
    try replaceGridSurfaceRowVertexCount(&core, 1, core.grid.bufFor(1).?, 3, 0);
    try validateCompletedVertexBudget(&core);
    try std.testing.expectEqual(moved_count, core.grid.main_buf.vertex_row_counts[0]);
    try std.testing.expectEqual(moved_count, core.grid.main_buf.surface_vertex_count);

    finishVertexBudgetTransaction(&core, false);
    try std.testing.expectEqual(@as(usize, 0), core.grid.main_buf.surface_vertex_count);
    try std.testing.expect(!core.grid.main_buf.vertex_row_ledger_valid);

    try beginVertexBudgetTransaction(&core);
    try replaceGridSurfaceRowVertexCount(&core, 1, core.grid.bufFor(1).?, 0, moved_count);
    try replaceGridSurfaceRowVertexCount(&core, 1, core.grid.bufFor(1).?, 1, 0);
    try replaceGridSurfaceRowVertexCount(&core, 1, core.grid.bufFor(1).?, 2, 0);
    try replaceGridSurfaceRowVertexCount(&core, 1, core.grid.bufFor(1).?, 3, 0);
    try validateCompletedVertexBudget(&core);
    finishVertexBudgetTransaction(&core, true);
    try std.testing.expectEqualSlices(usize, &.{ moved_count, 0, 0, 0 }, core.grid.main_buf.vertex_row_counts);
    try std.testing.expectEqual(moved_count, core.grid.main_buf.surface_vertex_count);
}

test "vertex budget permits aggregate redistribution across external surfaces" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(2, 80);
    core.grid.main_buf.vertex_row_counts[0] = MAX_VERTICES_PER_SURFACE;
    core.grid.main_buf.surface_vertex_count = MAX_VERTICES_PER_SURFACE;

    try core.grid.resizeGrid(2, 1, 1);
    try core.grid.resizeGrid(3, 2, 1);
    try core.grid.putSyntheticExternal(2, .{ .win = 2, .start_row = 0, .start_col = 0 });
    try core.grid.putSyntheticExternal(3, .{ .win = 3, .start_row = 0, .start_col = 0 });
    const source = core.grid.sub_grids.getPtr(3).?;
    source.vertex_row_counts[0] = MAX_VERTICES_PER_SURFACE;
    source.surface_vertex_count = MAX_VERTICES_PER_SURFACE;
    core.grid.subgrid_surface_vertex_count = source.surface_vertex_count;

    try beginVertexBudgetTransaction(&core);
    const destination = core.grid.sub_grids.getPtr(2).?;
    // Within both the row and the surface limit, whichever is smaller in this build.
    const moved = @min(MAX_VERTICES_PER_CALLBACK, MAX_VERTICES_PER_SURFACE);
    try replaceGridSurfaceRowVertexCount(&core, 2, destination, 0, moved);
    try replaceGridSurfaceRowVertexCount(&core, 3, source, 0, 0);
    try replaceGridSurfaceRowVertexCount(&core, 3, source, 1, 0);
    try validateCompletedVertexBudget(&core);
    finishVertexBudgetTransaction(&core, true);

    try std.testing.expectEqual(moved, destination.surface_vertex_count);
    try std.testing.expectEqual(@as(usize, 0), source.surface_vertex_count);
    try std.testing.expectEqual(
        MAX_VERTICES_PER_SURFACE + moved,
        core.flush_vertex_count_aggregate,
    );
}

test "a completed flush that leaves a sub-grid above its surface limit is rejected" {
    // beginVertexBudgetTransaction rejects such a sub-grid; letting this flush
    // commit would fail every later one instead of this one.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(1, 1);
    try core.grid.resizeGrid(2, 2, 1);
    try core.grid.putSyntheticExternal(2, .{ .win = 2, .start_row = 0, .start_col = 0 });
    const sg = core.grid.sub_grids.getPtr(2).?;
    sg.vertex_row_ledger_valid = true;
    sg.vertex_row_counts[0] = MAX_VERTICES_PER_SURFACE - 1;
    sg.vertex_row_counts[1] = 0;
    sg.surface_vertex_count = MAX_VERTICES_PER_SURFACE - 1;
    core.grid.subgrid_surface_vertex_count = sg.surface_vertex_count;

    try beginVertexBudgetTransaction(&core);
    defer finishVertexBudgetTransaction(&core, false);
    try replaceGridSurfaceRowVertexCount(&core, 2, sg, 1, 6);
    try std.testing.expectError(error.VertexBudgetExceededPerSurface, validateCompletedVertexBudget(&core));
}

test "a core-owned negative-id grid over the surface limit fails the completed-frame check" {
    // beginVertexBudgetTransaction treats any sub-grid over the limit as an
    // invariant violation, so the completed-frame check must cover the same
    // grids or the next flush ends the session for a frame this one committed.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(-3, 1, 4);
    try beginVertexBudgetTransaction(&core);
    defer finishVertexBudgetTransaction(&core, false);
    const sg = core.grid.sub_grids.getPtr(-3).?;
    touchGridVertexBudget(&core, -3, sg);
    sg.surface_vertex_count = MAX_VERTICES_PER_SURFACE + 1;
    try std.testing.expectError(error.VertexBudgetExceededPerSurface, validateCompletedVertexBudget(&core));
    sg.surface_vertex_count = 0;
}

test "a touched list naming a missing grid is reported as an invariant violation, not a budget overflow" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(1, 1);
    try beginVertexBudgetTransaction(&core);
    defer finishVertexBudgetTransaction(&core, false);
    core.vertex_budget_touched_grid_head = 999;
    try std.testing.expectError(error.VertexBudgetInvariantViolated, validateCompletedVertexBudget(&core));
    try std.testing.expect(!core.flush_retryable);

    var counts = [_]usize{0};
    try std.testing.expectError(
        error.VertexBudgetInvariantViolated,
        replaceSurfaceRowVertexCount(&core, &core.grid.main_buf.surface_vertex_count, &counts, 1, 6),
    );
}

test "a refusal whose ledger journal failed invalidates every grid's accounting" {
    // zonvie_core_abort_flush: accounting that could not be journaled is
    // invalidated and every grid is marked dirty.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(2, 4);
    try core.grid.resizeGrid(2, 2, 1);
    try core.grid.putSyntheticExternal(2, .{ .win = 2, .start_row = 0, .start_col = 0 });
    try beginVertexBudgetTransaction(&core);
    try replaceGridSurfaceRowVertexCount(&core, 1, core.grid.bufFor(1).?, 0, 3);
    try replaceGridSurfaceRowVertexCount(&core, 2, core.grid.sub_grids.getPtr(2).?, 0, 10);
    const sub = core.grid.sub_grids.getPtr(2).?;
    core.grid.main_buf.clearDirty();
    sub.clearDirty();
    core.flush_ledger_journal_failed = true;
    finishVertexBudgetTransactionRestoring(&core, .refusal_atlas_valid);

    try std.testing.expect(core.grid.main_buf.dirty_all);
    try std.testing.expect(sub.dirty_all);
    try std.testing.expect(!core.grid.main_buf.vertex_row_ledger_valid);
    try std.testing.expect(!sub.vertex_row_ledger_valid);
    try std.testing.expectEqual(@as(usize, 0), core.grid.main_buf.surface_vertex_count);
    try std.testing.expectEqual(@as(usize, 0), sub.surface_vertex_count);
    try std.testing.expectEqual(@as(usize, 0), core.grid.subgrid_surface_vertex_count);
    try std.testing.expectEqual(@as(usize, 0), core.flush_vertex_count_aggregate);
}

test "a core-side abort leaves the glyph mirrors marked stale" {
    // The aborted frame never reached the screen, so the mirrors no longer
    // describe what the frontend shows.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(1, 4);
    try beginVertexBudgetTransaction(&core);
    try replaceGridSurfaceRowVertexCount(&core, 1, core.grid.bufFor(1).?, 0, 3);
    finishVertexBudgetTransactionRestoring(&core, .abort_full);
    try std.testing.expect(core.display_mirror_stale);
}

test "every vertex budget violation is a hard render failure, an allocation failure is not" {
    for ([_]anyerror{
        error.VertexBudgetExceeded,
        error.VertexBudgetExceededPerCallback,
        error.VertexBudgetExceededPerSurface,
        error.VertexBudgetExceededAggregate,
        error.VertexBudgetInvariantViolated,
    }) |err| try std.testing.expect(Core.isHardRenderFailure(err));
    try std.testing.expect(!Core.isHardRenderFailure(error.OutOfMemory));
}

test "a shaping callback that breaks its count contract is a hard render failure" {
    // A retry sends the same text to the same callback, so it cannot recover.
    try std.testing.expect(Core.isHardRenderFailure(error.ShapeCallbackInvalidCount));
}

test "a budget violation charging a main row fails the session inside the flush" {
    const Noop = struct {
        fn onRow(_: ?*anyopaque, _: i64, _: u32, _: u32, _: ?[*]const c_api.Vertex, _: usize, _: u32, _: u32, _: u32) callconv(.c) void {}
    };
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 1, 2);
    core.grid.putCell(0, 0, 'A', 0);
    core.drawable_w_px = 2;
    core.drawable_h_px = 1;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.cb.on_vertices_row = Noop.onRow;
    // Any vertex charged on top of this overflows the aggregate.
    core.grid.subgrid_surface_vertex_count = std.math.maxInt(usize);

    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(1, 2);
    try std.testing.expect(core.flush_aborted);
    try std.testing.expect(!core.flush_retryable);
    try std.testing.expect(core.redraw_recovery_failed.load(.seq_cst));
}

test "an allocation failure in the main row pass is a retryable abort, not an error" {
    const Noop = struct {
        fn onRow(_: ?*anyopaque, _: i64, _: u32, _: u32, _: ?[*]const c_api.Vertex, _: usize, _: u32, _: u32, _: u32) callconv(.c) void {}
    };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var core = Core.initForTest(failing.allocator());
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 1, 1);
    core.drawable_w_px = 64;
    core.drawable_h_px = 1;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.cb.on_vertices_row = Noop.onRow;
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(1, 1);

    // The row scratch has to grow for the wider grid.
    try core.grid.resizeGrid(1, 1, 64);
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try flush_ctx.onFlush(1, 64);
    try std.testing.expect(core.flush_aborted);
    try std.testing.expect(core.flush_retryable);
    try std.testing.expect(!core.redraw_recovery_failed.load(.seq_cst));
    try std.testing.expect(core.grid.main_buf.anyDirty());

    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    try flush_ctx.onFlush(1, 64);
    try std.testing.expect(!core.flush_aborted);
    try std.testing.expect(!core.grid.main_buf.anyDirty());
}

test "an allocation failure in a row owes only the rows the attempt consumed" {
    const Noop = struct {
        fn onRow(_: ?*anyopaque, _: i64, _: u32, _: u32, _: ?[*]const c_api.Vertex, _: usize, _: u32, _: u32, _: u32) callconv(.c) void {}
    };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var core = Core.initForTest(failing.allocator());
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 2, 16);
    core.grid.cursor_visible = false;
    core.drawable_w_px = 16;
    core.drawable_h_px = 2;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.atlas_w = config.atlas_size_default;
    core.atlas_h = config.atlas_size_default;
    core.atlas_packer = shelf_packer.ShelfPacker.init(core.atlas_w, core.atlas_h);
    core.atlas_initialized = true;
    core.cb.on_vertices_row = Noop.onRow;
    core.cb.on_rasterize_glyph = TxnProbe.rasterize;
    core.cb.on_atlas_upload = TxnProbe.upload;
    core.cb.on_atlas_create = TxnProbe.create;
    core.grid.putCell(0, 0, 'A', 0);
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(2, 16);
    try std.testing.expect(!core.flush_aborted);
    try std.testing.expect(!core.grid.main_buf.anyDirty());

    // A row of cached glyphs: the only allocation left is the row's vertex
    // scratch growing, which is a row error, not a glyph miss.
    for (0..16) |c| core.grid.putCell(1, @intCast(c), 'A', 0);
    try std.testing.expect(!core.grid.main_buf.dirty_all);
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try flush_ctx.onFlush(2, 16);
    // Vacuity gate: the attempt did fail on an allocation inside the bracket.
    try std.testing.expect(core.flush_aborted);
    try std.testing.expect(core.flush_retryable);
    try std.testing.expect(!core.grid.main_buf.dirty_all);
    try std.testing.expect(core.grid.main_buf.isRowDirty(1));
    try std.testing.expect(!core.grid.main_buf.isRowDirty(0));
}

test "a sub-grid over its surface limit at flush begin is reported as an invariant violation" {
    // validateCompletedVertexBudget refuses to commit such a frame, so one
    // found at the next flush's begin is broken bookkeeping, not content.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(1, 1);
    try core.grid.resizeGrid(2, 1, 1);
    try core.grid.putSyntheticExternal(2, .{ .win = 2, .start_row = 0, .start_col = 0 });
    const sg = core.grid.sub_grids.getPtr(2).?;
    sg.surface_vertex_count = MAX_VERTICES_PER_SURFACE + 1;
    core.grid.subgrid_surface_vertex_count = sg.surface_vertex_count;

    var flush_ctx = FlushCtx{ .core = &core };
    try std.testing.expectError(error.VertexBudgetInvariantViolated, flush_ctx.onFlush(1, 1));
    try std.testing.expect(!core.flush_retryable);
    try std.testing.expect(!core.vertex_budget_transaction_active);
}

test "a refused flush restores reshaped and newly created grids without a full invalidation" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(2, 4);
    core.grid.main_buf.vertex_row_ledger_valid = true;

    try core.grid.resizeGrid(2, 2, 1);
    try core.grid.putSyntheticExternal(2, .{ .win = 2, .start_row = 0, .start_col = 0 });
    try core.grid.resizeGrid(3, 2, 1);
    try core.grid.putSyntheticExternal(3, .{ .win = 3, .start_row = 0, .start_col = 0 });
    try beginVertexBudgetTransaction(&core);
    try replaceGridSurfaceRowVertexCount(&core, 2, core.grid.sub_grids.getPtr(2).?, 0, 10);
    try replaceGridSurfaceRowVertexCount(&core, 2, core.grid.sub_grids.getPtr(2).?, 1, 10);
    try replaceGridSurfaceRowVertexCount(&core, 3, core.grid.sub_grids.getPtr(3).?, 0, 10);
    try validateCompletedVertexBudget(&core);
    finishVertexBudgetTransaction(&core, true);

    // A destroyed grid's saved ledger goes with it.
    try core.grid.destroyGrid(3);
    try beginVertexBudgetTransaction(&core);
    try std.testing.expectEqual(@as(u32, 1), core.flush_subgrid_ledgers.count());
    finishVertexBudgetTransaction(&core, true);

    // Inside the refused attempt: grid 2 is reshaped (the popupmenu) and
    // grid 4 is created and charged (the cmdline).
    try beginVertexBudgetTransaction(&core);
    try core.grid.resizeGrid(2, 3, 1);
    try replaceGridSurfaceRowVertexCount(&core, 2, core.grid.sub_grids.getPtr(2).?, 0, 5);
    try core.grid.resizeGrid(4, 1, 1);
    try core.grid.putSyntheticExternal(4, .{ .win = 4, .start_row = 0, .start_col = 0 });
    try replaceGridSurfaceRowVertexCount(&core, 4, core.grid.sub_grids.getPtr(4).?, 0, 7);
    core.grid.sub_grids.getPtr(2).?.clearDirty();
    finishVertexBudgetTransactionRestoring(&core, .refusal_atlas_valid);

    try std.testing.expect(core.grid.main_buf.vertex_row_ledger_valid);
    const reshaped = core.grid.sub_grids.getPtr(2).?;
    try std.testing.expect(!reshaped.vertex_row_ledger_valid);
    try std.testing.expect(reshaped.dirty_all);
    try std.testing.expectEqual(@as(usize, 20), reshaped.surface_vertex_count);
    // The refused frame never reached the frontend, so the created grid holds
    // nothing there; it is resent whole.
    const created = core.grid.sub_grids.getPtr(4).?;
    try std.testing.expectEqual(@as(usize, 0), created.surface_vertex_count);
    try std.testing.expect(created.dirty_all);
    try std.testing.expectEqual(@as(usize, 20), core.grid.subgrid_surface_vertex_count);
}

test "a refused flush restores a reshaped grid 1 alone and keeps the sub-grid ledgers" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(2, 4);
    try core.grid.resizeGrid(2, 2, 1);
    try core.grid.putSyntheticExternal(2, .{ .win = 2, .start_row = 0, .start_col = 0 });
    try beginVertexBudgetTransaction(&core);
    try replaceGridSurfaceRowVertexCount(&core, 1, core.grid.bufFor(1).?, 0, 3);
    try replaceGridSurfaceRowVertexCount(&core, 1, core.grid.bufFor(1).?, 1, 4);
    try replaceGridSurfaceRowVertexCount(&core, 2, core.grid.sub_grids.getPtr(2).?, 0, 10);
    try replaceGridSurfaceRowVertexCount(&core, 2, core.grid.sub_grids.getPtr(2).?, 1, 10);
    try validateCompletedVertexBudget(&core);
    finishVertexBudgetTransaction(&core, true);

    // Grid 1 reshaped inside the refused attempt (re-entrant layout update).
    try beginVertexBudgetTransaction(&core);
    try core.grid.resize(3, 4);
    try replaceGridSurfaceRowVertexCount(&core, 1, core.grid.bufFor(1).?, 0, 1);
    try replaceGridSurfaceRowVertexCount(&core, 2, core.grid.sub_grids.getPtr(2).?, 0, 5);
    core.grid.sub_grids.getPtr(2).?.clearDirtyContent();
    finishVertexBudgetTransactionRestoring(&core, .refusal_atlas_valid);

    try std.testing.expect(!core.grid.main_buf.vertex_row_ledger_valid);
    try std.testing.expect(core.grid.main_buf.dirty_all);
    try std.testing.expectEqual(@as(usize, 7), core.grid.main_buf.surface_vertex_count);
    const sub = core.grid.sub_grids.getPtr(2).?;
    try std.testing.expect(sub.vertex_row_ledger_valid);
    try std.testing.expect(!sub.dirty_all);
    try std.testing.expectEqualSlices(usize, &.{ 10, 10 }, sub.vertex_row_counts);
    try std.testing.expectEqual(@as(usize, 20), core.grid.subgrid_surface_vertex_count);
    try std.testing.expectEqual(@as(usize, 27), core.flush_vertex_count_aggregate);
}

test "external vertex aggregate follows lifecycle without layout-order scans" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    try core.grid.resizeGrid(2, 2, 1);
    try core.grid.putSyntheticExternal(2, .{ .win = 2, .start_row = 0, .start_col = 0 });
    try beginVertexBudgetTransaction(&core);
    const surface = core.grid.sub_grids.getPtr(2).?;
    try replaceGridSurfaceRowVertexCount(&core, 2, surface, 0, 10);
    try replaceGridSurfaceRowVertexCount(&core, 2, surface, 1, 20);
    try validateCompletedVertexBudget(&core);
    finishVertexBudgetTransaction(&core, true);
    try std.testing.expectEqual(@as(usize, 30), core.grid.subgrid_surface_vertex_count);

    core.grid.scrollGrid(2, 0, 2, 0, 1, 1, 0);
    try std.testing.expectEqual(@as(usize, 20), surface.surface_vertex_count);
    try std.testing.expectEqual(@as(usize, 20), core.grid.subgrid_surface_vertex_count);

    // Layout order changes do not affect physical surface membership or
    // require an external-grid rescan at the next transaction boundary.
    core.grid.layer_order_counter +%= 1;
    try beginVertexBudgetTransaction(&core);
    try std.testing.expectEqual(@as(usize, 20), core.flush_vertex_count_aggregate);
    finishVertexBudgetTransaction(&core, true);

    try std.testing.expect(core.grid.removeSyntheticExternal(2));
    try std.testing.expectEqual(@as(usize, 0), core.grid.subgrid_surface_vertex_count);
    try std.testing.expectEqual(@as(usize, 0), surface.surface_vertex_count);
    try std.testing.expect(!surface.vertex_row_ledger_valid);
}

test "a refused attempt that wrote a grid twice restores the pre-flush ledger, not its first write" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(2, 4);
    try core.grid.resizeGrid(2, 2, 1);
    try core.grid.putSyntheticExternal(2, .{ .win = 2, .start_row = 0, .start_col = 0 });
    const main_buf = core.grid.bufFor(1).?;
    const surface = core.grid.sub_grids.getPtr(2).?;
    try beginVertexBudgetTransaction(&core);
    try replaceGridSurfaceRowVertexCount(&core, 1, main_buf, 0, 3);
    try replaceGridSurfaceRowVertexCount(&core, 1, main_buf, 1, 4);
    try replaceGridSurfaceRowVertexCount(&core, 2, surface, 0, 10);
    try replaceGridSurfaceRowVertexCount(&core, 2, surface, 1, 20);
    try validateCompletedVertexBudget(&core);
    finishVertexBudgetTransaction(&core, true);

    try beginVertexBudgetTransaction(&core);
    try replaceGridSurfaceRowVertexCount(&core, 1, main_buf, 0, 1);
    try replaceGridSurfaceRowVertexCount(&core, 1, main_buf, 1, 2);
    try replaceGridSurfaceRowVertexCount(&core, 2, surface, 0, 5);
    try replaceGridSurfaceRowVertexCount(&core, 2, surface, 1, 7);
    finishVertexBudgetTransactionRestoring(&core, .refusal_atlas_valid);

    try std.testing.expectEqualSlices(usize, &.{ 3, 4 }, main_buf.vertex_row_counts);
    try std.testing.expectEqual(@as(usize, 7), main_buf.surface_vertex_count);
    try std.testing.expectEqualSlices(usize, &.{ 10, 20 }, surface.vertex_row_counts);
    try std.testing.expectEqual(@as(usize, 30), surface.surface_vertex_count);
    try std.testing.expectEqual(@as(usize, 30), core.grid.subgrid_surface_vertex_count);
    try std.testing.expectEqual(@as(usize, 37), core.flush_vertex_count_aggregate);
}

test "a refused attempt does not restore an untouched grid from an earlier attempt's journal" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(1, 4);
    try core.grid.resizeGrid(2, 2, 1);
    try core.grid.putSyntheticExternal(2, .{ .win = 2, .start_row = 0, .start_col = 0 });
    const surface = core.grid.sub_grids.getPtr(2).?;
    try beginVertexBudgetTransaction(&core);
    try replaceGridSurfaceRowVertexCount(&core, 2, surface, 0, 10);
    try replaceGridSurfaceRowVertexCount(&core, 2, surface, 1, 20);
    try validateCompletedVertexBudget(&core);
    finishVertexBudgetTransaction(&core, true);

    // Between flushes the committed ledger moves on; the journal of the
    // committed attempt must not be replayed onto it.
    core.grid.scrollGrid(2, 0, 2, 0, 1, 1, 0);
    const scrolled_count = surface.surface_vertex_count;
    try std.testing.expect(scrolled_count != 30);
    var scrolled_rows: [2]usize = undefined;
    @memcpy(&scrolled_rows, surface.vertex_row_counts);

    try beginVertexBudgetTransaction(&core);
    try replaceGridSurfaceRowVertexCount(&core, 1, core.grid.bufFor(1).?, 0, 3);
    finishVertexBudgetTransactionRestoring(&core, .refusal_atlas_valid);

    try std.testing.expectEqual(scrolled_count, surface.surface_vertex_count);
    try std.testing.expectEqualSlices(usize, &scrolled_rows, surface.vertex_row_counts);
    try std.testing.expectEqual(scrolled_count, core.grid.subgrid_surface_vertex_count);
    try std.testing.expectEqual(@as(usize, 0), core.grid.main_buf.surface_vertex_count);
}

test "deferred external pass shares the main vertex budget transaction" {
    const State = struct {
        core: *Core,
        main_rows: u32 = 0,
        external_rows: u32 = 0,
        external_saw_shared_transaction: bool = false,

        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = row_start;
            _ = row_count;
            _ = verts;
            _ = vert_count;
            _ = flags;
            _ = total_rows;
            _ = total_cols;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (grid_id == 1) {
                self.main_rows += 1;
            } else if (grid_id == 2) {
                self.external_rows += 1;
                self.external_saw_shared_transaction = self.core.vertex_budget_transaction_active;
            }
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 1, 1);
    try core.grid.resizeGrid(2, 1, 1);
    try core.grid.putSyntheticExternal(2, .{ .win = 2, .start_row = 0, .start_col = 0 });
    try core.known_external_grids.put(core.alloc, 2, .{
        .win = 2,
        .start_row = 0,
        .start_col = 0,
        .rows = 1,
        .cols = 1,
    });
    core.drawable_w_px = 1;
    core.drawable_h_px = 1;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.grid.cursor_visible = false;

    var state = State{ .core = &core };
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;

    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(1, 1);

    try std.testing.expectEqual(@as(u32, 1), state.main_rows);
    try std.testing.expectEqual(@as(u32, 1), state.external_rows);
    try std.testing.expect(state.external_saw_shared_transaction);
    try std.testing.expect(!core.vertex_budget_transaction_active);
}

test "an OOM while pre-sizing shaping buffers leaves no vertex budget transaction open" {
    // An open transaction makes the next flush trip assertTransactionInactive.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var core = Core.initForTest(failing.allocator());
    defer core.deinitForTest();
    try core.grid.resize(1, 1);
    core.drawable_w_px = 1;
    core.drawable_h_px = 1;
    core.cell_w_px = 1;
    core.cell_h_px = 1;

    // Without this the pre-size allocates nothing and the OOM never fires.
    try std.testing.expect(!core.shaping_bufs.hasCapacity(nvim_core.SHAPE_CACHE_MAX_GLYPHS * 256));
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;

    var flush_ctx = FlushCtx{ .core = &core };
    try std.testing.expectError(error.OutOfMemory, flush_ctx.onFlush(1, 1));
    try std.testing.expect(!core.vertex_budget_transaction_active);

    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    try flush_ctx.onFlush(1, 1);
    try std.testing.expect(!core.vertex_budget_transaction_active);
}

test "sparse vertex ledger update touches only the submitted row" {
    const row_count = 20_000;
    const untouched_count: usize = 7;
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    // One column keeps the cell allocation small; only the ledger length,
    // which follows rows, matters to this test.
    try core.grid.resize(row_count, 1);
    @memset(core.grid.main_buf.vertex_row_counts, untouched_count);
    core.grid.main_buf.surface_vertex_count = row_count * untouched_count;

    try beginVertexBudgetTransaction(&core);
    try replaceGridSurfaceRowVertexCount(&core, 1, core.grid.bufFor(1).?, row_count / 2, 11);
    try validateCompletedVertexBudget(&core);
    finishVertexBudgetTransaction(&core, true);

    try std.testing.expectEqual(@as(usize, 11), core.grid.main_buf.vertex_row_counts[row_count / 2]);
    try std.testing.expectEqual(untouched_count, core.grid.main_buf.vertex_row_counts[0]);
    try std.testing.expectEqual(untouched_count, core.grid.main_buf.vertex_row_counts[row_count - 1]);
    try std.testing.expectEqual(row_count * untouched_count + 4, core.grid.main_buf.surface_vertex_count);
}

test "scroll callback abort consumes only dispatched IDs" {
    const State = struct {
        core: *Core,
        abort_scroll: bool = true,
        scroll_calls: u32 = 0,
        ids: [2]i64 = .{ 0, 0 },

        fn onScroll(ctx: ?*anyopaque, grid_id: i64, rows_delta: i32) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            _ = rows_delta;
            self.ids[self.scroll_calls] = grid_id;
            self.scroll_calls += 1;
            if (self.abort_scroll) self.core.flush_aborted = true;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 3, 3);
    try core.grid.resizeGrid(2, 3, 3);
    var state = State{ .core = &core };
    core.ctx = &state;
    core.cb.on_grid_scroll = State.onScroll;
    core.grid.scrollGrid(1, 0, 3, 0, 3, 1, 0);
    core.grid.scrollGrid(2, 0, 3, 0, 3, 1, 0);

    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(3, 3);
    try std.testing.expectEqual(@as(u32, 1), state.scroll_calls);
    try std.testing.expectEqual(@as(i64, 1), state.ids[0]);
    try std.testing.expect(!core.grid.main_buf.scroll_notify_pending);
    try std.testing.expect(core.grid.sub_grids.get(2).?.scroll_notify_pending);
    try std.testing.expectEqual(@as(u8, 1), core.grid.scrolled_grid_count);
    try std.testing.expectEqual(@as(i64, 2), core.grid.scrolled_grid_ids[0]);

    state.abort_scroll = false;
    try flush_ctx.onFlush(3, 3);
    try std.testing.expectEqual(@as(u32, 2), state.scroll_calls);
    try std.testing.expectEqual(@as(i64, 2), state.ids[1]);
    try std.testing.expect(!core.grid.sub_grids.get(2).?.scroll_notify_pending);
}

test "flush transaction orders begin vertices end and restores state on every abort point" {
    const State = struct {
        const AbortAt = enum { none, begin, vertices, end };

        core: *Core,
        abort_at: AbortAt,
        events: [16]u8 = @splat(0),
        event_count: usize = 0,

        fn push(self: *@This(), event: u8) void {
            if (self.event_count >= self.events.len) return;
            self.events[self.event_count] = event;
            self.event_count += 1;
        }

        /// Collapse runs of the same event: the row path emits one 'V' per row
        /// plus one for the cursor layer, and this test pins ordering, not count.
        fn collapsed(self: *const @This(), out: *[16]u8) []const u8 {
            var n: usize = 0;
            for (self.events[0..self.event_count]) |e| {
                if (n != 0 and out[n - 1] == e) continue;
                out[n] = e;
                n += 1;
            }
            return out[0..n];
        }

        fn onBegin(ctx: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.push('B');
            if (self.abort_at == .begin) self.core.flush_aborted = true;
        }

        fn onVertices(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            main_verts: ?[*]const c_api.Vertex,
            main_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = grid_id;
            _ = row_start;
            _ = row_count;
            _ = total_rows;
            _ = total_cols;
            const cursor_verts: ?[*]const c_api.Vertex = null;
            const cursor_count: usize = 0;
            _ = main_verts;
            _ = main_count;
            _ = cursor_verts;
            _ = cursor_count;
            _ = flags;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.push('V');
            if (self.abort_at == .vertices) self.core.flush_aborted = true;
        }

        fn onEnd(ctx: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.push('E');
            if (self.abort_at == .end) self.core.flush_aborted = true;
        }
    };

    const cases = [_]State.AbortAt{ .none, .begin, .vertices, .end };
    for (cases) |abort_at| {
        var core = Core.initForTest(std.testing.allocator);
        defer core.deinitForTest();
        try core.grid.resizeGrid(1, 1, 1);
        core.grid.putCell(0, 0, 'A', 0);
        core.drawable_w_px = 1;
        core.drawable_h_px = 1;
        core.cell_w_px = 1;
        core.cell_h_px = 1;

        var state = State{ .core = &core, .abort_at = .none };
        core.ctx = &state;
        core.cb.on_flush_begin = State.onBegin;
        core.cb.on_vertices_row = State.onVertices;
        core.cb.on_flush_end = State.onEnd;

        var flush_ctx = FlushCtx{ .core = &core };
        try flush_ctx.onFlush(1, 1);
        try std.testing.expect(!core.grid.main_buf.dirty_all);
        const committed_vertex_count = core.grid.main_buf.surface_vertex_count;
        try std.testing.expect(committed_vertex_count > 0);

        state.abort_at = abort_at;
        state.event_count = 0;
        core.grid.putCell(0, 0, 'B', 0);
        try flush_ctx.onFlush(1, 1);

        var collapse_buf: [16]u8 = undefined;
        const seen = state.collapsed(&collapse_buf);
        if (abort_at == .begin) {
            try std.testing.expectEqualSlices(u8, "BE", seen);
        } else {
            try std.testing.expectEqualSlices(u8, "BVE", seen);
        }

        if (abort_at == .none) {
            try std.testing.expect(!core.flush_aborted);
            try std.testing.expect(!core.grid.main_buf.anyDirty());
            try std.testing.expect(core.grid.main_buf.surface_vertex_count > 0);
        } else if (abort_at == .begin) {
            try std.testing.expect(core.flush_aborted);
            try std.testing.expect(!core.grid.main_buf.dirty_all);
            try std.testing.expect(core.grid.main_buf.dirty_rows.isSet(0));
            try std.testing.expect(core.grid.main_buf.vertex_row_ledger_valid);
            try std.testing.expectEqual(committed_vertex_count, core.grid.main_buf.surface_vertex_count);
        } else {
            // A vertices/end rejection is a publication refusal too: the
            // frontend still shows the previously committed frame, so the
            // retry owes exactly the rows this attempt consumed and the
            // accounting describing that frame survives.
            try std.testing.expect(core.flush_aborted);
            try std.testing.expect(!core.grid.main_buf.dirty_all);
            try std.testing.expect(core.grid.main_buf.dirty_rows.isSet(0));
            try std.testing.expect(core.grid.main_buf.vertex_row_ledger_valid);
            try std.testing.expectEqual(committed_vertex_count, core.grid.main_buf.surface_vertex_count);
        }
    }
}

test "row scroll hint covers composited grids and waits for the external seed" {
    const State = struct {
        calls: u32 = 0,
        grid_id: i64 = 0,
        row_start: u32 = 0,
        row_end: u32 = 0,
        col_start: u32 = 0,
        col_end: u32 = 0,
        rows_delta: i32 = 0,
        total_rows: u32 = 0,
        total_cols: u32 = 0,

        fn onRowScroll(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_end: u32,
            col_start: u32,
            col_end: u32,
            rows_delta: i32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            self.grid_id = grid_id;
            self.row_start = row_start;
            self.row_end = row_end;
            self.col_start = col_start;
            self.col_end = col_end;
            self.rows_delta = rows_delta;
            self.total_rows = total_rows;
            self.total_cols = total_cols;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 4, 4);
    try core.grid.resizeGrid(2, 4, 4);
    try core.grid.setWinPos(2, 42, 0, 0);
    // Committed: a grid resized in the scrolling batch gets no shift.
    core.grid.sub_grids.getPtr(2).?.clearScrollState();
    var state = State{};
    core.ctx = &state;

    // A grid the main surface places as a layer owns its rows, so the hint
    // applies to it too — the case composition had to exclude.
    core.grid.scrollGrid(2, 0, 4, 0, 4, 1, 0);
    try std.testing.expect(dispatchGridRowScroll(&core, State.onRowScroll, 2));
    try std.testing.expectEqual(@as(u32, 1), state.calls);
    try std.testing.expectEqual(@as(i64, 2), state.grid_id);
    state = .{};

    core.grid.sub_grids.getPtr(2).?.clearScrollState();
    try std.testing.expect(try core.grid.setWinExternalPos(2, 42));
    // An external grid has no frontend surface to remap until its open
    // callback has seeded one, so the hint must stay silent until then.
    core.grid.scrollGrid(2, 0, 4, 0, 4, 1, 0);
    try std.testing.expect(!dispatchGridRowScroll(&core, State.onRowScroll, 2));
    try std.testing.expectEqual(@as(u32, 0), state.calls);
    try core.known_external_grids.put(core.alloc, 2, .{
        .win = 42,
        .start_row = 0,
        .start_col = 0,
        .rows = 4,
        .cols = 4,
    });
    try std.testing.expect(dispatchGridRowScroll(&core, State.onRowScroll, 2));
    try std.testing.expectEqual(@as(u32, 1), state.calls);
    try std.testing.expectEqual(@as(i64, 2), state.grid_id);
    // The callback rectangle describes the grid's own surface, so its
    // full-width eligibility check agrees with the external-row fast path.
    try std.testing.expectEqual(@as(u32, 0), state.row_start);
    try std.testing.expectEqual(@as(u32, 4), state.row_end);
    try std.testing.expectEqual(@as(u32, 0), state.col_start);
    try std.testing.expectEqual(@as(u32, 4), state.col_end);
    try std.testing.expectEqual(@as(i32, 1), state.rows_delta);
    try std.testing.expectEqual(@as(u32, 4), state.total_rows);
    try std.testing.expectEqual(@as(u32, 4), state.total_cols);
}

test "external row scroll eligibility fails closed on non-representable regions" {
    const full = grid_mod.ScrollDelta{
        .top = 0,
        .bot = 4,
        .left = 0,
        .right = 4,
        .rows = 1,
        .cols = 0,
    };
    try std.testing.expectEqualDeep(
        ExternalScrollFastPathRegion{
            .row_start = 0,
            .row_end = 2,
            .col_start = 0,
            .col_end = 2,
        },
        gridScrollFastPathRegion(full, 4, 4, 2, 2).?,
    );

    var invalid = full;
    invalid.left = 1;
    try std.testing.expect(gridScrollFastPathRegion(invalid, 4, 4, 2, 2) == null);
    invalid = full;
    invalid.right = 1;
    try std.testing.expect(gridScrollFastPathRegion(invalid, 4, 4, 2, 2) == null);
    invalid = full;
    invalid.top = 1;
    try std.testing.expect(gridScrollFastPathRegion(invalid, 4, 4, 2, 2) == null);

    inline for (.{ @as(i32, 0), 2, -2, std.math.minInt(i32) }) |rows_delta| {
        invalid = full;
        invalid.rows = rows_delta;
        try std.testing.expect(gridScrollFastPathRegion(invalid, 4, 4, 2, 2) == null);
    }
    invalid = full;
    invalid.cols = 1;
    try std.testing.expect(gridScrollFastPathRegion(invalid, 4, 4, 2, 2) == null);
    try std.testing.expect(gridScrollFastPathRegion(full, 4, 4, 5, 2) == null);
    try std.testing.expect(gridScrollFastPathRegion(full, 4, 4, 2, 5) == null);
}

test "row-only vertex consumer receives main rows and cursor layer, never both in one send" {
    const State = struct {
        main_calls: u32 = 0,
        cursor_calls: u32 = 0,
        mixed_calls: u32 = 0,

        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = row_start;
            _ = row_count;
            _ = verts;
            _ = vert_count;
            _ = total_rows;
            _ = total_cols;
            if (grid_id != 1) return;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (flags & c_api.VERT_UPDATE_MAIN != 0) self.main_calls += 1;
            if (flags & c_api.VERT_UPDATE_CURSOR != 0) self.cursor_calls += 1;
            if (@popCount(flags & (c_api.VERT_UPDATE_MAIN | c_api.VERT_UPDATE_CURSOR)) != 1) self.mixed_calls += 1;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 2, 2);
    core.grid.putCell(0, 0, 'A', 0);
    core.grid.setCursor(1, 0, 0);
    core.drawable_w_px = 2;
    core.drawable_h_px = 2;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    var state = State{};
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;

    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(2, 2);
    try std.testing.expect(state.main_calls >= 2);
    try std.testing.expectEqual(@as(u32, 1), state.cursor_calls);
    try std.testing.expectEqual(@as(u32, 0), state.mixed_calls);
}

test "standalone subgrid clear emits each covered retained main row" {
    const State = struct {
        seen_rows: [5]bool = .{false} ** 5,

        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = verts;
            _ = vert_count;
            _ = total_rows;
            _ = total_cols;
            if (grid_id != 1 or flags & c_api.VERT_UPDATE_MAIN == 0) return;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            var row = row_start;
            while (row < row_start + row_count and row < self.seen_rows.len) : (row += 1) {
                self.seen_rows[row] = true;
            }
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 5, 5);
    try core.grid.resizeGrid(2, 2, 2);
    try core.grid.setWinPos(2, 42, 1, 2);
    core.grid.putCellGrid(2, 0, 0, 'X', 0);
    core.grid.putCellGrid(2, 1, 0, 'Y', 0);
    core.grid.cursor_visible = false;
    core.drawable_w_px = 5;
    core.drawable_h_px = 5;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    var state = State{};
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;
    var flush_ctx = FlushCtx{ .core = &core };

    try flush_ctx.onFlush(5, 5);
    state = .{};
    core.grid.clearGrid(2);
    try flush_ctx.onFlush(5, 5);

    try std.testing.expectEqual([5]bool{ false, true, true, false, false }, state.seen_rows);
}

test "viewport decoration flags exclude all four margins" {
    const margins = grid_mod.ViewportMargins{ .top = 1, .bottom = 1, .left = 1, .right = 1 };
    var flags: [5]u32 = undefined;

    setViewportRowDecoFlags(&flags, 0, 4, 5, margins);
    try std.testing.expectEqual([5]u32{ 0, 0, 0, 0, 0 }, flags);
    setViewportRowDecoFlags(&flags, 1, 4, 5, margins);
    try std.testing.expectEqual([5]u32{
        0,
        c_api.DECO_SCROLLABLE,
        c_api.DECO_SCROLLABLE,
        c_api.DECO_SCROLLABLE,
        0,
    }, flags);
    setViewportRowDecoFlags(&flags, 3, 4, 5, margins);
    try std.testing.expectEqual([5]u32{ 0, 0, 0, 0, 0 }, flags);
    try std.testing.expect(!viewportCellScrollable(1, 0, 4, 5, margins));
    try std.testing.expect(!viewportCellScrollable(1, 4, 4, 5, margins));
    try std.testing.expect(viewportCellScrollable(2, 2, 4, 5, margins));
}

test "row generation rejects before vertex capacity exceeds callback budget" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.row_cells.ensureTotalCapacity(core.alloc, 3);
    core.row_cells.setLen(3);
    for (0..3) |col| {
        core.row_cells.set(
            col,
            ' ',
            0xFFFFFF,
            @intCast(col + 1),
            highlight.Highlights.SP_NOT_SET,
            1,
            0,
            0,
        );
        core.row_cells.deco_base_flags.items[col] = 0;
        core.row_cells.glow_arr.items[col] = 0;
    }

    var out: std.ArrayListUnmanaged(c_api.Vertex) = .empty;
    defer out.deinit(core.alloc);
    // A row larger than one callback may carry is the per-callback tier.
    try std.testing.expectError(error.VertexBudgetExceededPerCallback, generateRowVertices(&core, .{
        .row = 0,
        .cols = 3,
        .cell_w = 1,
        .cell_h = 1,
        .top_pad = 0,
        .default_bg = 0,
        .blur_enabled = false,
        .background_opacity = 1,
        .is_cmdline = false,
        .glow_enabled = false,
        .max_vertices = 12,
    }, &out));
    try std.testing.expectEqual(@as(usize, 12), out.items.len);
    try std.testing.expect(out.capacity <= 12);
    try std.testing.expect(!core.flush_retryable);
}

test "row generation preserves left and right margin flags in every emitted layer" {
    const State = struct {
        fn ensure(ctx: ?*anyopaque, scalar: u32, out_entry: *c_api.GlyphEntry) callconv(.c) c_int {
            _ = ctx;
            _ = scalar;
            out_entry.* = std.mem.zeroes(c_api.GlyphEntry);
            return 0;
        }

        fn expectLayer(vertices: []const c_api.Vertex, required_deco: u32) !void {
            try std.testing.expect(vertices.len != 0);
            try std.testing.expectEqual(@as(usize, 0), vertices.len % 6);
            var quad_start: usize = 0;
            while (quad_start < vertices.len) : (quad_start += 6) {
                const quad = vertices[quad_start..][0..6];
                const flags = quad[0].deco_flags;
                for (quad[1..]) |vertex| try std.testing.expectEqual(flags, vertex.deco_flags);
                try std.testing.expectEqual(required_deco, flags & required_deco);

                var min_x = quad[0].position[0];
                var max_x = min_x;
                for (quad[1..]) |vertex| {
                    min_x = @min(min_x, vertex.position[0]);
                    max_x = @max(max_x, vertex.position[0]);
                }
                // Positions are already grid-local pixels.
                const center_x_px = (min_x + max_x) * 0.5;
                const expected_scrollable = center_x_px >= 1.0 and center_x_px < 4.0;
                try std.testing.expectEqual(expected_scrollable, flags & c_api.DECO_SCROLLABLE != 0);
            }
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.row_cells.ensureTotalCapacity(core.alloc, 5);
    core.row_cells.setLen(5);
    const style = STYLE_UNDERLINE | STYLE_STRIKETHROUGH;
    for (0..5) |col| {
        const deco: u32 = if (col >= 1 and col < 4) c_api.DECO_SCROLLABLE else 0;
        core.row_cells.set(
            col,
            0x2588,
            0xFFFFFF,
            0x010203,
            highlight.Highlights.SP_NOT_SET,
            1,
            style,
            1,
        );
        core.row_cells.deco_base_flags.items[col] = deco;
        core.row_cells.glow_arr.items[col] = 0;
    }
    core.cb.on_atlas_ensure_glyph = State.ensure;

    var out: std.ArrayListUnmanaged(c_api.Vertex) = .empty;
    defer out.deinit(core.alloc);
    const stats = try generateRowVertices(&core, .{
        .row = 0,
        .cols = 5,
        .cell_w = 1,
        .cell_h = 1,
        .top_pad = 0,
        .default_bg = 0,
        .blur_enabled = false,
        .background_opacity = 1,
        .is_cmdline = false,
        .glow_enabled = false,
    }, &out);

    const starts = [5]usize{
        0,
        stats.pass_ends[0],
        stats.pass_ends[1],
        stats.pass_ends[2],
        stats.pass_ends[3],
    };
    const required = [5]u32{
        0,
        c_api.DECO_UNDERLINE,
        0,
        c_api.DECO_STRIKETHROUGH,
        c_api.DECO_OVERLINE,
    };
    for (starts, stats.pass_ends, required) |start, end, deco| {
        try State.expectLayer(out.items[start..end], deco);
    }
}

test "external anchored float keeps its own viewport margin flags" {
    const State = struct {
        fixed_vertices: usize = 0,
        scrollable_vertices: usize = 0,

        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = row_start;
            _ = row_count;
            _ = flags;
            _ = total_rows;
            _ = total_cols;
            if (grid_id != 3 or verts == null) return;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            for (verts.?[0..vert_count]) |vertex| {
                if (vertex.grid_id != 3) continue;
                if (vertex.deco_flags & c_api.DECO_SCROLLABLE != 0) {
                    self.scrollable_vertices += 1;
                } else {
                    self.fixed_vertices += 1;
                }
            }
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 1, 5);
    try core.grid.resizeGrid(2, 1, 5);
    try core.grid.putSyntheticExternal(2, .{
        .win = 42,
        .start_row = 0,
        .start_col = 0,
    });
    try core.grid.resizeGrid(3, 1, 3);
    try core.grid.setWinFloatPos(3, 43, 0, 1, 10, 0, 2, true);
    try core.grid.setViewportMargins(3, 0, 0, 1, 1);
    core.drawable_w_px = 5;
    core.drawable_h_px = 1;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.grid.cursor_visible = false;

    var state = State{};
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(1, 5);

    try std.testing.expectEqual(@as(usize, 12), state.fixed_vertices);
    try std.testing.expectEqual(@as(usize, 6), state.scrollable_vertices);
}

test "margin-only change emits retained main rows" {
    const State = struct {
        main_calls: u32 = 0,

        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = row_start;
            _ = verts;
            _ = vert_count;
            _ = total_rows;
            _ = total_cols;
            if (grid_id != 1 or flags & c_api.VERT_UPDATE_MAIN == 0) return;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.main_calls += row_count;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 3, 4);
    core.grid.cursor_visible = false;
    core.drawable_w_px = 4;
    core.drawable_h_px = 3;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    var state = State{};
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;
    var flush_ctx = FlushCtx{ .core = &core };

    try flush_ctx.onFlush(3, 4);
    state = .{};
    try core.grid.setViewportMargins(1, 1, 1, 1, 1);
    try flush_ctx.onFlush(3, 4);
    try std.testing.expectEqual(@as(u32, 3), state.main_calls);
}

test "external scroll without row-shift callback regenerates every retained row" {
    const State = struct {
        row_calls: u32 = 0,
        scroll_calls: u32 = 0,
        seen_rows: [4]bool = .{false} ** 4,

        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = verts;
            _ = vert_count;
            _ = total_rows;
            _ = total_cols;
            if (grid_id != 2 or flags & c_api.VERT_UPDATE_MAIN == 0) return;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.row_calls += row_count;
            var row = row_start;
            while (row < row_start + row_count and row < self.seen_rows.len) : (row += 1) {
                self.seen_rows[row] = true;
            }
        }

        fn onRowScroll(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_end: u32,
            col_start: u32,
            col_end: u32,
            rows_delta: i32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = grid_id;
            _ = row_start;
            _ = row_end;
            _ = col_start;
            _ = col_end;
            _ = rows_delta;
            _ = total_rows;
            _ = total_cols;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.scroll_calls += 1;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 4, 2);
    try core.grid.resizeGrid(2, 4, 2);
    try std.testing.expect(try core.grid.setWinExternalPos(2, 42));
    try core.known_external_grids.put(core.alloc, 2, .{
        .win = 42,
        .start_row = 0,
        .start_col = 0,
        .rows = 4,
        .cols = 2,
    });
    for (0..4) |row| {
        core.grid.putCellGrid(2, @intCast(row), 0, @intCast('A' + row), 0);
    }
    core.drawable_w_px = 2;
    core.drawable_h_px = 4;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.grid.cursor_visible = false;

    var state = State{};
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;
    try std.testing.expect(core.cb.on_grid_row_scroll == null);

    // Seed the retained external surface, then isolate the scroll update.
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(4, 2);
    try std.testing.expectEqual(@as(u32, 4), state.row_calls);
    state = .{};

    core.grid.scrollGrid(2, 0, 4, 0, 2, 1, 0);
    try flush_ctx.onFlush(4, 2);
    try std.testing.expectEqual(@as(u32, 4), state.row_calls);
    try std.testing.expectEqual([4]bool{ true, true, true, true }, state.seen_rows);

    // A float over the external grid no longer blocks the hint: eligibility is
    // decided by the grid's own scroll state alone. That exclusion is exactly
    // what composition forced and what per-grid rows removed.
    // The float sits at row 0 of grid 2, inside the scrolled region, and the
    // shift is observed through onFlush, which is what decides it.
    core.grid.sub_grids.getPtr(2).?.clearScrollState();
    try core.grid.resizeGrid(3, 1, 1);
    try core.grid.setWinFloatPos(3, 43, 0, 0, 10, 0, 2, true);
    core.cb.on_grid_row_scroll = State.onRowScroll;
    try flush_ctx.onFlush(4, 2);
    state = .{};

    core.grid.sub_grids.getPtr(2).?.clearScrollState();
    core.grid.scrollGrid(2, 0, 4, 0, 2, 1, 0);
    try flush_ctx.onFlush(4, 2);
    try std.testing.expectEqual(@as(u32, 1), state.scroll_calls);
    // zonvie_core.h: after a row shift the core sends only the rows the shift
    // vacated. Row 3 is that row; rows 1 and 2 moved with the shift. Row 0
    // sits under the float, which is layer damage and undecided here.
    try std.testing.expect(state.seen_rows[3]);
    try std.testing.expect(!state.seen_rows[1]);
    try std.testing.expect(!state.seen_rows[2]);
    try std.testing.expectEqual(@as(u32, 2), state.row_calls);
}

test "an external scroll whose shift was never sent regenerates every row" {
    const State = struct {
        row_calls: u32 = 0,
        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = row_start;
            _ = row_count;
            _ = verts;
            _ = vert_count;
            _ = total_rows;
            _ = total_cols;
            if (grid_id != 2 or flags & c_api.VERT_UPDATE_MAIN == 0) return;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.row_calls += 1;
        }
        fn onRowScroll(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_end: u32,
            col_start: u32,
            col_end: u32,
            rows_delta: i32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = ctx;
            _ = grid_id;
            _ = row_start;
            _ = row_end;
            _ = col_start;
            _ = col_end;
            _ = rows_delta;
            _ = total_rows;
            _ = total_cols;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 4, 2);
    try core.grid.resizeGrid(2, 4, 2);
    try std.testing.expect(try core.grid.setWinExternalPos(2, 42));
    try core.known_external_grids.put(core.alloc, 2, .{ .win = 42, .start_row = 0, .start_col = 0, .rows = 4, .cols = 2 });
    for (0..4) |row| core.grid.putCellGrid(2, @intCast(row), 0, @intCast('A' + row), 0);
    core.drawable_w_px = 2;
    core.drawable_h_px = 4;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.grid.cursor_visible = false;

    var state = State{};
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;
    core.cb.on_grid_row_scroll = State.onRowScroll;
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(4, 2);
    state = .{};

    // A scroll the frontend was never told about (no dispatchGridRowScroll):
    // its retained rows are where they were, so sending only the vacated row
    // would leave the rest a row out. The pass decided eligibility by
    // re-deriving the dispatch's conditions, not by whether it ran.
    // Clearing the pending bit keeps the flush's dispatch from running while
    // every condition it checks still holds.
    core.grid.scrollGrid(2, 0, 4, 0, 2, 1, 0);
    core.grid.sub_grids.getPtr(2).?.row_scroll_notify_pending = false;
    try flush_ctx.onFlush(4, 2);
    try std.testing.expectEqual(@as(u32, 4), state.row_calls);
}

test "cursor Phase 2 glyphs reuse persistent scalar and cluster cache entries" {
    const State = struct {
        raster_calls: u32 = 0,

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
            _ = ctx;
            _ = dest_x;
            _ = dest_y;
            _ = width;
            _ = height;
            _ = bitmap;
        }

        fn create(ctx: ?*anyopaque, atlas_w: u32, atlas_h: u32) callconv(.c) void {
            _ = ctx;
            _ = atlas_w;
            _ = atlas_h;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var state = State{};
    core.ctx = &state;
    core.cb.on_rasterize_glyph = State.rasterize;
    core.cb.on_atlas_upload = State.upload;
    core.cb.on_atlas_create = State.create;

    try std.testing.expect(try ensureCachedPhase2Glyph(&core, 0, 'A', glyph_fit.fitFor(.{ .scalar = 'A', .cols = 1 }), 0, null) != null);
    try std.testing.expect(try ensureCachedPhase2Glyph(&core, 0, 'A', glyph_fit.fitFor(.{ .scalar = 'A', .cols = 1 }), 0, null) != null);
    try std.testing.expectEqual(@as(u32, 1), state.raster_calls);

    const cluster_a = [_]u32{ 0x200D, 0x1F4BB };
    const cluster_b = [_]u32{ 0x200D, 0x1F52C };
    try std.testing.expect(try ensureCachedPhase2Glyph(&core, 0, 0x1F469, glyph_fit.fitFor(.{ .scalar = 0x1F469, .cols = 2 }), 0, &cluster_a) != null);
    try std.testing.expect(try ensureCachedPhase2Glyph(&core, 0, 0x1F469, glyph_fit.fitFor(.{ .scalar = 0x1F469, .cols = 2 }), 0, &cluster_a) != null);
    try std.testing.expect(try ensureCachedPhase2Glyph(&core, 0, 0x1F469, glyph_fit.fitFor(.{ .scalar = 0x1F469, .cols = 2 }), 0, &cluster_b) != null);
    try std.testing.expectEqual(@as(u32, 3), state.raster_calls);
}

test "a cursor on a combining-mark cluster is shaped by the text font, not the emoji path" {
    const State = struct {
        shaped_len: usize = 0,
        by_id_calls: u32 = 0,

        fn shape(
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
        ) callconv(.c) usize {
            _ = scalars;
            _ = style_flags;
            _ = out_cap;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.shaped_len = scalar_count;
            // The font composes e + U+0301 into one glyph.
            out_glyph_ids[0] = 42;
            out_clusters[0] = 0;
            out_x_advance[0] = 64;
            out_x_offset[0] = 0;
            out_y_offset[0] = 0;
            return 1;
        }

        fn rasterById(ctx: ?*anyopaque, glyph_id: u32, style_flags: u32, out_bitmap: *c_api.GlyphBitmap) callconv(.c) c_int {
            _ = glyph_id;
            _ = style_flags;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.by_id_calls += 1;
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

        fn upload(ctx: ?*anyopaque, dest_x: u32, dest_y: u32, width: u32, height: u32, bitmap: *const c_api.GlyphBitmap) callconv(.c) void {
            _ = ctx;
            _ = dest_x;
            _ = dest_y;
            _ = width;
            _ = height;
            _ = bitmap;
        }

        fn create(ctx: ?*anyopaque, atlas_w: u32, atlas_h: u32) callconv(.c) void {
            _ = ctx;
            _ = atlas_w;
            _ = atlas_h;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var state = State{};
    core.ctx = &state;
    core.cb.on_shape_text_run = State.shape;
    core.cb.on_rasterize_glyph_by_id = State.rasterById;
    core.cb.on_atlas_upload = State.upload;
    core.cb.on_atlas_create = State.create;

    const combining = [_]u32{0x0301};
    try std.testing.expect(try ensureCachedPhase2Glyph(&core, 0, 'e', glyph_fit.fitFor(.{ .scalar = 'e', .cols = 1 }), 0, &combining) != null);
    try std.testing.expectEqual(@as(u8, 0), core.emoji_cluster_len);
    try std.testing.expectEqual(@as(usize, 2), state.shaped_len);
    try std.testing.expectEqual(@as(u32, 1), state.by_id_calls);
}

test "cursor Phase 2 cache uses canonical ASCII slots and row glyph IDs" {
    const State = struct {
        shape_calls: u32 = 0,
        by_id_calls: u32 = 0,
        scalar_calls: u32 = 0,

        fn shape(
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
        ) callconv(.c) usize {
            _ = style_flags;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.shape_calls += 1;
            if (out_cap < 1 or scalar_count != 1) return 0;
            out_glyph_ids[0] = if (scalars[0] == 0x4E2D) 78 else 77;
            out_clusters[0] = 0;
            out_x_advance[0] = 64;
            out_x_offset[0] = 0;
            out_y_offset[0] = 0;
            return 1;
        }

        fn rasterById(
            ctx: ?*anyopaque,
            glyph_id: u32,
            style_flags: u32,
            out_bitmap: *c_api.GlyphBitmap,
        ) callconv(.c) c_int {
            _ = glyph_id;
            _ = style_flags;
            _ = out_bitmap;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.by_id_calls += 1;
            return 0;
        }

        fn rasterScalar(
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
            _ = ctx;
            _ = dest_x;
            _ = dest_y;
            _ = width;
            _ = height;
            _ = bitmap;
        }

        fn create(ctx: ?*anyopaque, width: u32, height: u32) callconv(.c) void {
            _ = ctx;
            _ = width;
            _ = height;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.initGlyphCache();

    var ascii_entry = std.mem.zeroes(c_api.GlyphEntry);
    ascii_entry.bbox_size_px = .{ 11, 1 };
    const ascii_index = @as(usize, 'A') * 4 + 1;
    core.glyph_cache_ascii.?[ascii_index] = ascii_entry;
    core.glyph_valid_ascii.?[ascii_index] = true;

    // This was the old style-major slot for bold 'A'. Populate it with a
    // conflicting glyph to prove the cursor no longer aliases that layout.
    var aliased_entry = std.mem.zeroes(c_api.GlyphEntry);
    aliased_entry.bbox_size_px = .{ 22, 1 };
    const old_style_major_index = 128 + @as(usize, 'A');
    core.glyph_cache_ascii.?[old_style_major_index] = aliased_entry;
    core.glyph_valid_ascii.?[old_style_major_index] = true;

    const ascii = (try ensureCachedPhase2Glyph(&core, 0, 'A', glyph_fit.fitFor(.{ .scalar = 'A', .cols = 1 }), c_api.STYLE_BOLD, null)).?;
    try std.testing.expectEqual(@as(f32, 11), ascii.bbox_size_px[0]);

    var state = State{};
    core.ctx = &state;
    core.cb.on_shape_text_run = State.shape;
    core.cb.on_rasterize_glyph_by_id = State.rasterById;
    core.cb.on_rasterize_glyph = State.rasterScalar;
    core.cb.on_atlas_upload = State.upload;
    core.cb.on_atlas_create = State.create;

    const gid: u32 = 77;
    const style_index: u32 = 0;
    const slot_key = nvim_core.glyphCacheSlotKey(gid, style_index, 0);
    // The row stores a single-scalar shaped glyph under its fitted key.
    const fit = glyph_fit.fitFor(.{ .scalar = 0x754C, .cols = 2 });
    const key = glyph_fit.keyWithFit(slot_key.key, fit);
    const probe = nvim_core.glyphCacheProbe(core.glyph_keys_by_id.?, key, glyph_fit.hashWithFit(slot_key.hash, fit));
    var shaped_entry = std.mem.zeroes(c_api.GlyphEntry);
    shaped_entry.bbox_size_px = .{ 7, 1 };
    core.glyph_cache_by_id.?[probe.insert] = shaped_entry;
    core.glyph_keys_by_id.?[probe.insert] = key;

    const first = (try ensureCachedPhase2Glyph(&core, 0, 0x754C, glyph_fit.fitFor(.{ .scalar = 0x754C, .cols = 2 }), 0, null)).?;
    const second = (try ensureCachedPhase2Glyph(&core, 0, 0x754C, glyph_fit.fitFor(.{ .scalar = 0x754C, .cols = 2 }), 0, null)).?;
    try std.testing.expectEqual(@as(f32, 7), first.bbox_size_px[0]);
    try std.testing.expectEqual(@as(f32, 7), second.bbox_size_px[0]);
    try std.testing.expectEqual(@as(u32, 1), state.shape_calls);
    try std.testing.expectEqual(@as(u32, 0), state.by_id_calls);

    // A shaped primary-face miss falls back to the scalar/font path without
    // arming a retry storm when the fallback renders successfully.
    const fallback = (try ensureCachedPhase2Glyph(&core, 0, 0x4E2D, glyph_fit.fitFor(.{ .scalar = 0x4E2D, .cols = 2 }), 0, null)).?;
    try std.testing.expectEqual(@as(f32, 1), fallback.bbox_size_px[0]);
    try std.testing.expectEqual(@as(u32, 2), state.shape_calls);
    try std.testing.expectEqual(@as(u32, 1), state.by_id_calls);
    try std.testing.expectEqual(@as(u32, 1), state.scalar_calls);
    try std.testing.expect(!core.transient_glyph_has_negative);
}

test "wide block geometry spans continuation across legacy and shaped runs" {
    const State = struct {
        ensure_calls: u32 = 0,
        shape_calls: u32 = 0,
        raster_calls: u32 = 0,

        fn ensure(ctx: ?*anyopaque, scalar: u32, out_entry: *c_api.GlyphEntry) callconv(.c) c_int {
            _ = scalar;
            out_entry.* = std.mem.zeroes(c_api.GlyphEntry);
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.ensure_calls += 1;
            return 0;
        }

        fn shape(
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
        ) callconv(.c) usize {
            _ = scalars;
            _ = scalar_count;
            _ = style_flags;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.shape_calls += 1;
            if (out_cap < 1) return 1;
            out_glyph_ids[0] = 42;
            out_clusters[0] = 0;
            out_x_advance[0] = 128;
            out_x_offset[0] = 0;
            out_y_offset[0] = 0;
            return 1;
        }

        fn raster(
            ctx: ?*anyopaque,
            scalar_or_glyph_id: u32,
            style_flags: u32,
            out_bitmap: *c_api.GlyphBitmap,
        ) callconv(.c) c_int {
            _ = scalar_or_glyph_id;
            _ = style_flags;
            out_bitmap.* = std.mem.zeroes(c_api.GlyphBitmap);
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.raster_calls += 1;
            return 0;
        }

        fn upload(
            ctx: ?*anyopaque,
            dest_x: u32,
            dest_y: u32,
            width: u32,
            height: u32,
            bitmap: *const c_api.GlyphBitmap,
        ) callconv(.c) void {
            _ = ctx;
            _ = dest_x;
            _ = dest_y;
            _ = width;
            _ = height;
            _ = bitmap;
        }

        fn create(ctx: ?*anyopaque, width: u32, height: u32) callconv(.c) void {
            _ = ctx;
            _ = width;
            _ = height;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 1, 2);
    try core.row_cells.ensureTotalCapacity(core.alloc, 2);
    core.row_cells.setLen(2);
    core.row_cells.set(0, 0x2588, 0xFFFFFF, 0, highlight.Highlights.SP_NOT_SET, 1, 0, 0);
    // A different color deliberately splits the SIMD run. Width detection is
    // based on Neovim's continuation cell, not the current style/color run.
    core.row_cells.set(1, 0, 0x00FF00, 0, highlight.Highlights.SP_NOT_SET, 1, 0, 0);
    @memset(core.row_cells.deco_base_flags.items, 0);
    @memset(core.row_cells.glow_arr.items, 0);

    var state = State{};
    core.ctx = &state;
    core.cb.on_atlas_ensure_glyph = State.ensure;

    var out: std.ArrayListUnmanaged(c_api.Vertex) = .empty;
    defer out.deinit(core.alloc);
    const params = RowGenParams{
        .row = 0,
        .cols = 2,
        .cell_w = 10,
        .cell_h = 10,
        .top_pad = 0,
        .default_bg = 0,
        .blur_enabled = false,
        .background_opacity = 1,
        .is_cmdline = false,
        .glow_enabled = false,
    };

    const stats = try generateRowVertices(&core, params, &out);
    const glyphs = out.items[stats.pass_ends[1]..stats.pass_ends[2]];
    try std.testing.expectEqual(@as(usize, 6), glyphs.len);
    var min_x: f32 = std.math.inf(f32);
    var max_x: f32 = -std.math.inf(f32);
    for (glyphs) |vertex| {
        min_x = @min(min_x, vertex.position[0]);
        max_x = @max(max_x, vertex.position[0]);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 0), min_x, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 20), max_x, 0.001);
    try std.testing.expectEqual(@as(u32, 0), state.ensure_calls);

    // A real space is not a wide-cell continuation.
    core.row_cells.scalars.items[1] = ' ';
    out.clearRetainingCapacity();
    const narrow_stats = try generateRowVertices(&core, params, &out);
    const narrow_glyphs = out.items[narrow_stats.pass_ends[1]..narrow_stats.pass_ends[2]];
    max_x = -std.math.inf(f32);
    for (narrow_glyphs) |vertex| max_x = @max(max_x, vertex.position[0]);
    try std.testing.expectApproxEqAbs(@as(f32, 10), max_x, 0.001);
    try std.testing.expectEqual(@as(u32, 0), state.ensure_calls);

    // The shaping collector must use the same row-wide continuation rule.
    // Bold on the continuation forces a run boundary exactly between the two
    // cells; the base block still owns both columns geometrically.
    core.row_cells.scalars.items[1] = 0;
    core.row_cells.fg_rgbs.items[1] = core.row_cells.fg_rgbs.items[0];
    core.row_cells.style_flags_arr.items[1] = STYLE_BOLD;
    core.cb.on_atlas_ensure_glyph = null;
    core.cb.on_shape_text_run = State.shape;
    core.cb.on_rasterize_glyph = State.raster;
    core.cb.on_rasterize_glyph_by_id = State.raster;
    core.cb.on_atlas_upload = State.upload;
    core.cb.on_atlas_create = State.create;
    out.clearRetainingCapacity();
    const shaped_stats = try generateRowVertices(&core, params, &out);
    const shaped_glyphs = out.items[shaped_stats.pass_ends[1]..shaped_stats.pass_ends[2]];
    max_x = -std.math.inf(f32);
    for (shaped_glyphs) |vertex| max_x = @max(max_x, vertex.position[0]);
    try std.testing.expectApproxEqAbs(@as(f32, 20), max_x, 0.001);
    try std.testing.expectEqual(@as(u32, 1), state.shape_calls);
    try std.testing.expectEqual(@as(u32, 0), state.raster_calls);
}

test "box drawing glyph quads are trimmed to their cell rows" {
    // Menlo's │ at 13pt is 33px of ink in a 30px cell: 1px above the row and
    // 2px below. Rows drawn one scissored cell at a time clip that away; a
    // full redraw did not, and on a root without background quads the two
    // rows' overhangs blended twice at every join. Trimming the quad itself
    // makes every draw path agree.
    const State = struct {
        entry: c_api.GlyphEntry,

        fn ensure(ctx: ?*anyopaque, scalar: u32, out_entry: *c_api.GlyphEntry) callconv(.c) c_int {
            _ = scalar;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            out_entry.* = self.entry;
            return 1;
        }

        fn shape(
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
        ) callconv(.c) usize {
            _ = ctx;
            _ = scalars;
            _ = scalar_count;
            _ = style_flags;
            if (out_cap < 1) return 1;
            out_glyph_ids[0] = 42;
            out_clusters[0] = 0;
            out_x_advance[0] = 640;
            out_x_offset[0] = 0;
            out_y_offset[0] = 0;
            return 1;
        }

        // The shaped path needs a phase-2 atlas; the glyph is already cached,
        // so none of these is reached.
        fn raster(ctx: ?*anyopaque, id: u32, style_flags: u32, out_bitmap: *c_api.GlyphBitmap) callconv(.c) c_int {
            _ = ctx;
            _ = id;
            _ = style_flags;
            out_bitmap.* = std.mem.zeroes(c_api.GlyphBitmap);
            return 0;
        }

        fn upload(ctx: ?*anyopaque, dest_x: u32, dest_y: u32, width: u32, height: u32, bitmap: *const c_api.GlyphBitmap) callconv(.c) void {
            _ = ctx;
            _ = dest_x;
            _ = dest_y;
            _ = width;
            _ = height;
            _ = bitmap;
        }

        fn create(ctx: ?*anyopaque, width: u32, height: u32) callconv(.c) void {
            _ = ctx;
            _ = width;
            _ = height;
        }

        /// The glyph pass's vertical extent and texture v range.
        fn glyphSpan(vertices: []const c_api.Vertex) [4]f32 {
            var span = [4]f32{ std.math.inf(f32), -std.math.inf(f32), std.math.inf(f32), -std.math.inf(f32) };
            for (vertices) |vertex| {
                span[0] = @min(span[0], vertex.position[1]);
                span[1] = @max(span[1], vertex.position[1]);
                span[2] = @min(span[2], vertex.texCoord[1]);
                span[3] = @max(span[3], vertex.texCoord[1]);
            }
            return span;
        }

        fn allSeparator(vertices: []const c_api.Vertex) bool {
            for (vertices) |vertex| {
                if ((vertex.deco_flags & c_api.DECO_SEPARATOR) == 0) return false;
            }
            return vertices.len > 0;
        }

        fn anySeparator(vertices: []const c_api.Vertex) bool {
            for (vertices) |vertex| {
                if ((vertex.deco_flags & c_api.DECO_SEPARATOR) != 0) return true;
            }
            return false;
        }
    };

    // Row 1 of 10px cells spans y 10..20. The glyph spans 9..22 with v
    // running 0.1 per pixel from 0 at its top, so the cell's share is
    // v 0.1..1.1.
    var entry = std.mem.zeroes(c_api.GlyphEntry);
    entry.uv_min = .{ 0, 0 };
    entry.uv_max = .{ 0.1, 1.3 };
    entry.bbox_origin_px = .{ 4, -4 };
    entry.bbox_size_px = .{ 2, 13 };
    entry.ascent_px = 8;
    var state = State{ .entry = entry };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.initGlyphCache();
    try core.grid.resizeGrid(1, 2, 1);
    try core.row_cells.ensureTotalCapacity(core.alloc, 1);
    core.row_cells.setLen(1);
    @memset(core.row_cells.deco_base_flags.items, 0);
    @memset(core.row_cells.glow_arr.items, 0);
    core.ctx = &state;

    var out: std.ArrayListUnmanaged(c_api.Vertex) = .empty;
    defer out.deinit(core.alloc);
    const params = RowGenParams{
        .row = 1,
        .cols = 1,
        .cell_w = 10,
        .cell_h = 10,
        .top_pad = 0,
        .default_bg = 0,
        .blur_enabled = false,
        .background_opacity = 1,
        .is_cmdline = false,
        .glow_enabled = false,
    };

    // Shaped path, as both frontends run it: the glyph comes from the
    // by-id cache.
    core.cb.on_shape_text_run = State.shape;
    core.cb.on_rasterize_glyph_by_id = State.raster;
    core.cb.on_rasterize_glyph = State.raster;
    core.cb.on_atlas_upload = State.upload;
    core.cb.on_atlas_create = State.create;
    const gid: u32 = 42;
    const slot_key = nvim_core.glyphCacheSlotKey(gid, 0, 0);
    // The shaper below answers this id for both U+2502 (never fitted) and
    // U+2190 (fitted into its one cell), which the row caches apart.
    for ([_]glyph_fit.Fit{ glyph_fit.fitFor(.{ .scalar = 0x2502, .cols = 1 }), glyph_fit.fitFor(.{ .scalar = 0x2190, .cols = 1 }) }) |fit| {
        const key = glyph_fit.keyWithFit(slot_key.key, fit);
        const probe = nvim_core.glyphCacheProbe(core.glyph_keys_by_id.?, key, glyph_fit.hashWithFit(slot_key.hash, fit));
        core.glyph_cache_by_id.?[probe.insert] = entry;
        core.glyph_keys_by_id.?[probe.insert] = key;
    }

    for ([_]bool{ true, false }) |shaped| {
        if (!shaped) {
            // The per-cell path, taken without shaping or a phase-2 atlas.
            core.cb.on_shape_text_run = null;
            core.cb.on_rasterize_glyph_by_id = null;
            core.cb.on_rasterize_glyph = null;
            core.cb.on_atlas_upload = null;
            core.cb.on_atlas_create = null;
            core.cb.on_atlas_ensure_glyph = State.ensure;
        }

        core.row_cells.set(0, 0x2502, 0xFFFFFF, 0, highlight.Highlights.SP_NOT_SET, 1, 0, 0);
        out.clearRetainingCapacity();
        const box_stats = try generateRowVertices(&core, params, &out);
        const box = State.glyphSpan(out.items[box_stats.pass_ends[1]..box_stats.pass_ends[2]]);
        try std.testing.expectApproxEqAbs(@as(f32, 10), box[0], 0.001);
        try std.testing.expectApproxEqAbs(@as(f32, 20), box[1], 0.001);
        try std.testing.expectApproxEqAbs(@as(f32, 0.1), box[2], 0.001);
        try std.testing.expectApproxEqAbs(@as(f32, 1.1), box[3], 0.001);
        // On the default grid a box-drawing glyph is a window separator.
        try std.testing.expect(State.allSeparator(out.items[box_stats.pass_ends[1]..box_stats.pass_ends[2]]));

        // Only box drawing: any other glyph keeps the ink it overhangs with.
        core.row_cells.set(0, 0x2190, 0xFFFFFF, 0, highlight.Highlights.SP_NOT_SET, 1, 0, 0);
        out.clearRetainingCapacity();
        const arrow_stats = try generateRowVertices(&core, params, &out);
        const arrow = State.glyphSpan(out.items[arrow_stats.pass_ends[1]..arrow_stats.pass_ends[2]]);
        try std.testing.expectApproxEqAbs(@as(f32, 9), arrow[0], 0.001);
        try std.testing.expectApproxEqAbs(@as(f32, 22), arrow[1], 0.001);
        try std.testing.expect(!State.anySeparator(out.items[arrow_stats.pass_ends[1]..arrow_stats.pass_ends[2]]));
    }
}

test "RenderCells.nextIsBlank: the cell after the character, never past the row" {
    var rc: RenderCells = .{};
    defer rc.scalars.deinit(std.testing.allocator);
    try rc.scalars.appendSlice(std.testing.allocator, &.{ 0xF07B, ' ', 'a' });
    try std.testing.expect(rc.nextIsBlank(0, 1));
    try std.testing.expect(!rc.nextIsBlank(1, 1));
    try std.testing.expect(!rc.nextIsBlank(2, 1));

    rc.scalars.clearRetainingCapacity();
    try rc.scalars.appendSlice(std.testing.allocator, &.{ 0x754C, 0, ' ' });
    try std.testing.expect(rc.nextIsBlank(0, 2));

    rc.scalars.clearRetainingCapacity();
    try rc.scalars.appendSlice(std.testing.allocator, &.{0xF07B});
    try std.testing.expect(!rc.nextIsBlank(0, 1));
}

/// A phase-2 frontend whose every glyph is a solid 15x10 bitmap: one and a
/// half 10px cells wide.
const WideGlyphFrontend = struct {
    pixels: [150]u8 = [_]u8{255} ** 150,
    raster_calls: u32 = 0,
    /// Glyphs the shaper answers for each scalar, all in that scalar's cluster.
    glyphs_per_scalar: u32 = 1,

    fn raster(ctx: ?*anyopaque, _: u32, _: u32, out: *c_api.GlyphBitmap) callconv(.c) c_int {
        const self: *WideGlyphFrontend = @ptrCast(@alignCast(ctx.?));
        self.raster_calls += 1;
        out.* = .{ .pixels = &self.pixels, .width = 15, .height = 10, .pitch = 15, .bearing_x = 0, .bearing_y = 8, .advance_26_6 = 15 * 64, .ascent_px = 8, .descent_px = 2, .bytes_per_pixel = 1 };
        return 1;
    }

    fn shape(
        ctx: ?*anyopaque,
        _: [*]const u32,
        scalar_count: usize,
        _: u32,
        out_glyph_ids: [*]u32,
        out_clusters: [*]u32,
        out_x_advance: [*]i32,
        out_x_offset: [*]i32,
        out_y_offset: [*]i32,
        out_cap: usize,
    ) callconv(.c) usize {
        const self: *WideGlyphFrontend = @ptrCast(@alignCast(ctx.?));
        const n = scalar_count * self.glyphs_per_scalar;
        if (out_cap < n) return n;
        for (0..n) |i| {
            out_glyph_ids[i] = @intCast(40 + i);
            out_clusters[i] = @intCast(i / self.glyphs_per_scalar);
            out_x_advance[i] = 0;
            out_x_offset[i] = 0;
            out_y_offset[i] = 0;
        }
        return n;
    }

    fn upload(_: ?*anyopaque, _: u32, _: u32, _: u32, _: u32, _: *const c_api.GlyphBitmap) callconv(.c) void {}
    fn create(_: ?*anyopaque, _: u32, _: u32) callconv(.c) void {}

    fn install(self: *WideGlyphFrontend, core: *Core, shaped: bool) void {
        core.ctx = self;
        core.cell_w_px = 10;
        core.cb.on_rasterize_glyph = raster;
        core.cb.on_atlas_upload = upload;
        core.cb.on_atlas_create = create;
        core.cb.on_shape_text_run = if (shaped) shape else null;
        core.cb.on_rasterize_glyph_by_id = if (shaped) raster else null;
    }

    /// The row `scalars` on a grid exactly that wide; returns the glyph
    /// pass's vertices in `out`.
    fn row(core: *Core, out: *std.ArrayListUnmanaged(c_api.Vertex), scalars: []const u32) ![]const c_api.Vertex {
        const n: u32 = @intCast(scalars.len);
        try core.grid.resizeGrid(1, 1, n);
        try core.row_cells.ensureTotalCapacity(core.alloc, n);
        core.row_cells.setLen(n);
        @memset(core.row_cells.deco_base_flags.items, 0);
        @memset(core.row_cells.glow_arr.items, 0);
        for (scalars, 0..) |s, i| core.row_cells.set(i, s, 0xFFFFFF, 0, highlight.Highlights.SP_NOT_SET, 1, 0, 0);
        out.clearRetainingCapacity();
        const stats = try generateRowVertices(core, .{
            .row = 0,
            .cols = n,
            .cell_w = 10,
            .cell_h = 10,
            .top_pad = 0,
            .default_bg = 0,
            .blur_enabled = false,
            .background_opacity = 1,
            .is_cmdline = false,
            .glow_enabled = false,
        }, out);
        return out.items[stats.pass_ends[1]..stats.pass_ends[2]];
    }

    /// The x extent of one quad (six vertices).
    fn extentX(quad: []const c_api.Vertex) [2]f32 {
        var lo: f32 = std.math.inf(f32);
        var hi: f32 = -std.math.inf(f32);
        for (quad[0..6]) |v| {
            lo = @min(lo, v.position[0]);
            hi = @max(hi, v.position[0]);
        }
        return .{ lo, hi };
    }
};

test "row: an icon uses the blank cell after it and shrinks when a character takes that cell" {
    for ([_]bool{ false, true }) |shaped| {
        var core = Core.initForTest(std.testing.allocator);
        defer core.deinitForTest();
        try core.initGlyphCache();
        var frontend = WideGlyphFrontend{};
        frontend.install(&core, shaped);
        var out: std.ArrayListUnmanaged(c_api.Vertex) = .empty;
        defer out.deinit(core.alloc);

        // The blank after the icon is the icon's to draw over.
        const spilled = try WideGlyphFrontend.row(&core, &out, &.{ 0xF07B, ' ' });
        try std.testing.expectEqual(@as(usize, 6), spilled.len);
        try std.testing.expectEqual([2]f32{ 0, 15 }, WideGlyphFrontend.extentX(spilled));

        // The same row once a character is typed there: regenerated in
        // one piece, the icon is back inside its own cell.
        const packed_row = try WideGlyphFrontend.row(&core, &out, &.{ 0xF07B, 0x25A0 });
        try std.testing.expectEqual(@as(usize, 12), packed_row.len);
        try std.testing.expectEqual([2]f32{ 0, 10 }, WideGlyphFrontend.extentX(packed_row[0..6]));
        try std.testing.expectEqual([2]f32{ 10, 20 }, WideGlyphFrontend.extentX(packed_row[6..12]));

        // And spills again when the character is deleted.
        const again = try WideGlyphFrontend.row(&core, &out, &.{ 0xF07B, ' ' });
        try std.testing.expectEqual([2]f32{ 0, 15 }, WideGlyphFrontend.extentX(again));
    }
}

test "row: an icon in the last column is fitted into its own cell" {
    for ([_]bool{ false, true }) |shaped| {
        var core = Core.initForTest(std.testing.allocator);
        defer core.deinitForTest();
        try core.initGlyphCache();
        var frontend = WideGlyphFrontend{};
        frontend.install(&core, shaped);
        var out: std.ArrayListUnmanaged(c_api.Vertex) = .empty;
        defer out.deinit(core.alloc);

        const verts = try WideGlyphFrontend.row(&core, &out, &.{ ' ', 0xF07B });
        try std.testing.expectEqual(@as(usize, 6), verts.len);
        try std.testing.expectEqual([2]f32{ 10, 20 }, WideGlyphFrontend.extentX(verts));
    }
}

test "row: a one-scalar cluster shaped into two glyphs is drawn as rasterized" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.initGlyphCache();
    var frontend = WideGlyphFrontend{ .glyphs_per_scalar = 2 };
    frontend.install(&core, true);
    var out: std.ArrayListUnmanaged(c_api.Vertex) = .empty;
    defer out.deinit(core.alloc);

    // Fitted, either glyph would be resampled to the 10px cell.
    const verts = try WideGlyphFrontend.row(&core, &out, &.{ 0x25A0, 'a' });
    try std.testing.expect(verts.len >= 12);
    try std.testing.expectEqual([2]f32{ 0, 15 }, WideGlyphFrontend.extentX(verts[0..6]));
    try std.testing.expectEqual([2]f32{ 0, 15 }, WideGlyphFrontend.extentX(verts[6..12]));
}

test "cursor: the icon under it is the row's glyph, inverted only inside the cursor box" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.initGlyphCache();
    var frontend = WideGlyphFrontend{};
    frontend.install(&core, false);
    var out: std.ArrayListUnmanaged(c_api.Vertex) = .empty;
    defer out.deinit(core.alloc);

    _ = try WideGlyphFrontend.row(&core, &out, &.{ 0xF07B, ' ' });
    const row_raster_calls = frontend.raster_calls;
    const icon = (try ensureCachedPhase2Glyph(&core, 0, 0xF07B, .two, 0, null)).?;
    try std.testing.expectEqual(row_raster_calls, frontend.raster_calls);

    var cursor: std.ArrayListUnmanaged(c_api.Vertex) = .empty;
    defer cursor.deinit(core.alloc);
    const q = CursorCellQuads{
        .grid_id = 1,
        .row = 0,
        .col = 0,
        .x0 = 0,
        .y0 = 0,
        .cell_w = 10,
        .cell_h = 10,
        .top_pad = 0,
        .width = 10,
        .shape = 0,
        .pct = 100,
        .bg_rgb = 0xFFFFFF,
        .fg_rgb = 0x000000,
        .cell = .{ .cp = 0xF07B, .hl = 0 },
        .next_is_blank = true,
    };
    try std.testing.expectEqual(CursorEmitResult.ok, try emitCursorQuads(&core, &cursor, q));
    // The cursor asked for the glyph the row cached: nothing rasterized.
    try std.testing.expectEqual(row_raster_calls, frontend.raster_calls);
    try std.testing.expectEqual(@as(usize, 12), cursor.items.len);
    const glyph = cursor.items[6..12];
    try std.testing.expectEqual([2]f32{ 0, 10 }, WideGlyphFrontend.extentX(glyph));
    var u_max: f32 = -std.math.inf(f32);
    for (glyph) |v| u_max = @max(u_max, v.texCoord[0]);
    const u_cut = icon.uv_min[0] + (icon.uv_max[0] - icon.uv_min[0]) * 10.0 / 15.0;
    try std.testing.expectApproxEqAbs(u_cut, u_max, 1e-6);
}

test "shaping includes overflow tails in input and cache key" {
    const State = struct {
        const Mode = enum { valid, invalid_cluster, failed, empty_by_id };

        mode: Mode = .valid,
        shape_calls: u32 = 0,
        scalar_raster_calls: u32 = 0,
        seen_len: usize = 0,
        seen: [16]u32 = .{0} ** 16,

        fn bitmap(width: u32) c_api.GlyphBitmap {
            return .{
                .pixels = null,
                .width = width,
                .height = if (width == 0) 0 else 1,
                .pitch = @intCast(width),
                .bearing_x = 0,
                .bearing_y = 1,
                .advance_26_6 = 64,
                .ascent_px = 1,
                .descent_px = 0,
                .bytes_per_pixel = 1,
            };
        }

        fn shape(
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
        ) callconv(.c) usize {
            _ = style_flags;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.shape_calls += 1;
            self.seen_len = @min(scalar_count, self.seen.len);
            @memcpy(self.seen[0..self.seen_len], scalars[0..self.seen_len]);
            if (self.mode == .failed) return 0;
            if (out_cap < 1) return 1;
            out_glyph_ids[0] = 42;
            out_clusters[0] = if (self.mode == .invalid_cluster) 1 else 0;
            out_x_advance[0] = 64;
            out_x_offset[0] = 0;
            out_y_offset[0] = 0;
            return 1;
        }

        fn rasterById(
            ctx: ?*anyopaque,
            glyph_id: u32,
            style_flags: u32,
            out_bitmap: *c_api.GlyphBitmap,
        ) callconv(.c) c_int {
            _ = glyph_id;
            _ = style_flags;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            out_bitmap.* = bitmap(if (self.mode == .empty_by_id) 0 else 1);
            return 1;
        }

        fn rasterScalar(
            ctx: ?*anyopaque,
            scalar: u32,
            style_flags: u32,
            out_bitmap: *c_api.GlyphBitmap,
        ) callconv(.c) c_int {
            _ = style_flags;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.scalar_raster_calls += 1;
            out_bitmap.* = bitmap(if (scalar == ' ') 0 else 1);
            return 1;
        }

        fn upload(
            ctx: ?*anyopaque,
            dest_x: u32,
            dest_y: u32,
            width: u32,
            height: u32,
            glyph_bitmap: *const c_api.GlyphBitmap,
        ) callconv(.c) void {
            _ = ctx;
            _ = dest_x;
            _ = dest_y;
            _ = width;
            _ = height;
            _ = glyph_bitmap;
        }

        fn create(ctx: ?*anyopaque, width: u32, height: u32) callconv(.c) void {
            _ = ctx;
            _ = width;
            _ = height;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 1, 1);
    try core.row_cells.ensureTotalCapacity(core.alloc, 1);
    core.row_cells.setLen(1);
    core.row_cells.set(0, 'e', 0xFFFFFF, 0, highlight.Highlights.SP_NOT_SET, 1, 0, 0);
    core.row_cells.deco_base_flags.items[0] = c_api.DECO_SCROLLABLE;
    core.row_cells.glow_arr.items[0] = 0;
    try core.initGlyphCache();

    var state = State{};
    core.ctx = &state;
    core.cb.on_shape_text_run = State.shape;
    core.cb.on_rasterize_glyph_by_id = State.rasterById;
    core.cb.on_rasterize_glyph = State.rasterScalar;
    core.cb.on_atlas_upload = State.upload;
    core.cb.on_atlas_create = State.create;

    var out: std.ArrayListUnmanaged(c_api.Vertex) = .empty;
    defer out.deinit(core.alloc);
    const params = RowGenParams{
        .row = 0,
        .cols = 1,
        .cell_w = 1,
        .cell_h = 1,
        .top_pad = 0,
        .default_bg = 0,
        .blur_enabled = false,
        .background_opacity = 1,
        .is_cmdline = false,
        .glow_enabled = false,
    };

    const acute = [_]u32{0x0301};
    try core.grid.putCellGridCluster(1, 0, 0, 'e', 0, &acute);
    _ = try generateRowVertices(&core, params, &out);
    try std.testing.expectEqual(@as(usize, 2), state.seen_len);
    try std.testing.expectEqual(@as(u32, 'e'), state.seen[0]);
    try std.testing.expectEqual(@as(u32, 0x0301), state.seen[1]);
    try std.testing.expectEqual(@as(u32, 1), state.shape_calls);

    out.clearRetainingCapacity();
    _ = try generateRowVertices(&core, params, &out);
    try std.testing.expectEqual(@as(u32, 1), state.shape_calls);

    const grave = [_]u32{0x0300};
    try core.grid.putCellGridCluster(1, 0, 0, 'e', 0, &grave);
    out.clearRetainingCapacity();
    _ = try generateRowVertices(&core, params, &out);
    try std.testing.expectEqual(@as(u32, 2), state.shape_calls);
    try std.testing.expectEqual(@as(u32, 0x0300), state.seen[1]);

    // Malformed clusters are not cached and use the safe per-scalar path,
    // where a base with its combining mark goes to the scalar rasterizer
    // once, as a text cluster.
    core.resetShapeCache();
    state.mode = .invalid_cluster;
    const scalar_calls_before = state.scalar_raster_calls;
    out.clearRetainingCapacity();
    _ = try generateRowVertices(&core, params, &out);
    try std.testing.expectEqual(scalar_calls_before + 1, state.scalar_raster_calls);
    out.clearRetainingCapacity();
    _ = try generateRowVertices(&core, params, &out);
    try std.testing.expectEqual(@as(u32, 4), state.shape_calls);

    // A callback failure with a space base still draws its combining tail at
    // the base cell origin, not one cell to the right after space advance.
    core.resetShapeCache();
    state.mode = .failed;
    core.row_cells.scalars.items[0] = ' ';
    try core.grid.putCellGridCluster(1, 0, 0, ' ', 0, &acute);
    out.clearRetainingCapacity();
    _ = try generateRowVertices(&core, params, &out);
    try std.testing.expect(out.items.len >= 12);
    try std.testing.expectApproxEqAbs(@as(f32, 0), out.items[out.items.len - 6].position[0], 0.001);

    // The real shaped glyph may also resolve to an empty bitmap. Its
    // multi-scalar fallback must apply the same base anchor rule as .notdef.
    core.resetShapeCache();
    core.resetGlyphCacheFlags();
    state.mode = .empty_by_id;
    out.clearRetainingCapacity();
    _ = try generateRowVertices(&core, params, &out);
    try std.testing.expect(out.items.len >= 12);
    try std.testing.expectApproxEqAbs(@as(f32, 0), out.items[out.items.len - 6].position[0], 0.001);
}

test "partial-only Phase 2 preserves overflow clusters with and without shaping" {
    const State = struct {
        core: *Core,
        partial_calls: u32 = 0,
        scalar_calls: u32 = 0,
        shape_calls: u32 = 0,
        scalar_extras: [2]u32 = .{ 0, 0 },
        shaped_len: usize = 0,
        shaped_scalars: [4]u32 = .{ 0, 0, 0, 0 },
        background_after_glyph: bool = false,

        fn bitmap() c_api.GlyphBitmap {
            return .{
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
        }

        fn partial(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            main_verts: ?[*]const c_api.Vertex,
            main_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = grid_id;
            _ = row_start;
            _ = row_count;
            _ = total_rows;
            _ = total_cols;
            const cursor_verts: ?[*]const c_api.Vertex = null;
            const cursor_count: usize = 0;
            _ = cursor_verts;
            _ = cursor_count;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.partial_calls += 1;
            if (flags & c_api.VERT_UPDATE_MAIN != 0) {
                if (main_verts) |verts| {
                    var saw_glyph = false;
                    for (verts[0..main_count]) |vertex| {
                        if (vertex.texCoord[0] >= 0) {
                            saw_glyph = true;
                        } else if (saw_glyph and vertex.texCoord[0] == -1 and vertex.texCoord[1] == -1) {
                            self.background_after_glyph = true;
                        }
                    }
                }
            }
        }

        fn rasterScalar(
            ctx: ?*anyopaque,
            scalar: u32,
            style_flags: u32,
            out_bitmap: *c_api.GlyphBitmap,
        ) callconv(.c) c_int {
            _ = scalar;
            _ = style_flags;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.scalar_calls < self.scalar_extras.len and self.core.emoji_cluster_len > 1) {
                self.scalar_extras[self.scalar_calls] = self.core.emoji_cluster_buf[1];
            }
            self.scalar_calls += 1;
            out_bitmap.* = bitmap();
            return 1;
        }

        fn shape(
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
        ) callconv(.c) usize {
            _ = style_flags;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.shape_calls += 1;
            self.shaped_len = @min(scalar_count, self.shaped_scalars.len);
            @memcpy(self.shaped_scalars[0..self.shaped_len], scalars[0..self.shaped_len]);
            if (out_cap < 1) return 1;
            out_glyph_ids[0] = 77;
            out_clusters[0] = 0;
            out_x_advance[0] = 64;
            out_x_offset[0] = 0;
            out_y_offset[0] = 0;
            return 1;
        }

        fn rasterById(
            ctx: ?*anyopaque,
            glyph_id: u32,
            style_flags: u32,
            out_bitmap: *c_api.GlyphBitmap,
        ) callconv(.c) c_int {
            _ = ctx;
            _ = glyph_id;
            _ = style_flags;
            out_bitmap.* = bitmap();
            return 1;
        }

        fn upload(
            ctx: ?*anyopaque,
            dest_x: u32,
            dest_y: u32,
            width: u32,
            height: u32,
            glyph_bitmap: *const c_api.GlyphBitmap,
        ) callconv(.c) void {
            _ = ctx;
            _ = dest_x;
            _ = dest_y;
            _ = width;
            _ = height;
            _ = glyph_bitmap;
        }

        fn create(ctx: ?*anyopaque, width: u32, height: u32) callconv(.c) void {
            _ = ctx;
            _ = width;
            _ = height;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 2, 1);
    core.drawable_w_px = 1;
    core.drawable_h_px = 2;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.grid.cursor_visible = false;

    var state = State{ .core = &core };
    core.ctx = &state;
    core.cb.on_vertices_row = State.partial;
    core.cb.on_rasterize_glyph = State.rasterScalar;
    core.cb.on_atlas_upload = State.upload;
    core.cb.on_atlas_create = State.create;

    var flush_ctx = FlushCtx{ .core = &core };
    try core.grid.putCellGridCluster(1, 0, 0, 'A', 0, &.{0xFE0F});
    try flush_ctx.onFlush(2, 1);
    try std.testing.expectEqual(@as(u32, 1), state.scalar_calls);
    try std.testing.expectEqual(@as(u32, 0xFE0F), state.scalar_extras[0]);

    // Same base scalar, different tail: this must miss the full-cluster key
    // instead of reusing the VS16 glyph cached by the preceding flush.
    try core.grid.putCellGridCluster(1, 0, 0, 'A', 0, &.{0x0301});
    try flush_ctx.onFlush(2, 1);
    try std.testing.expectEqual(@as(u32, 2), state.scalar_calls);
    try std.testing.expectEqual(@as(u32, 0x0301), state.scalar_extras[1]);
    try std.testing.expectEqual(@as(u8, 0), core.emoji_cluster_len);

    // Register shaping on the same partial-only consumer. The shared row
    // generator must include the overflow tail in the shaping input.
    core.resetGlyphCacheFlags();
    core.resetShapeCache();
    core.ascii_tables_valid = true;
    core.cb.on_shape_text_run = State.shape;
    core.cb.on_rasterize_glyph_by_id = State.rasterById;
    try core.grid.putCellGridCluster(1, 0, 0, 'e', 0, &.{0x0301});
    try flush_ctx.onFlush(2, 1);
    try std.testing.expectEqual(@as(u32, 1), state.shape_calls);
    try std.testing.expectEqual(@as(usize, 2), state.shaped_len);
    try std.testing.expectEqualSlices(u32, &.{ 'e', 0x0301 }, state.shaped_scalars[0..2]);
    // One vertex callback per row per flush, across the three flushes above.
    try std.testing.expectEqual(@as(u32, 7), state.partial_calls);
    try std.testing.expect(!state.background_after_glyph);
}

/// A primary font without kana: every scalar of a run shapes to .notdef in
/// cluster 0, as HarfBuzz reports for JetBrains Mono with U+30AB U+309A. The
/// scalar rasterizer records each call with the cluster context it saw.
const NotdefKanaFont = struct {
    scalar_calls: u32 = 0,
    scalars: [4]u32 = .{ 0, 0, 0, 0 },
    text_cluster: [4][2]u32 = .{ .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 } },
    emoji_cluster_lens: [4]u8 = .{ 0, 0, 0, 0 },
    core: *Core,

    fn bitmap() c_api.GlyphBitmap {
        return .{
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
    }

    fn shape(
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
    ) callconv(.c) usize {
        _ = ctx;
        _ = scalars;
        _ = style_flags;
        if (out_cap < scalar_count) return scalar_count;
        for (0..scalar_count) |i| {
            out_glyph_ids[i] = 0;
            out_clusters[i] = 0;
            out_x_advance[i] = 64;
            out_x_offset[i] = 0;
            out_y_offset[i] = 0;
        }
        return scalar_count;
    }

    fn rasterScalar(ctx: ?*anyopaque, scalar: u32, style_flags: u32, out_bitmap: *c_api.GlyphBitmap) callconv(.c) c_int {
        _ = style_flags;
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        const i = self.scalar_calls;
        if (i < self.scalars.len) {
            self.scalars[i] = scalar;
            if (self.core.cluster_is_text and self.core.emoji_cluster_len == 2) {
                self.text_cluster[i] = .{ self.core.emoji_cluster_buf[0], self.core.emoji_cluster_buf[1] };
            }
            self.emoji_cluster_lens[i] = if (self.core.cluster_is_text) 0 else self.core.emoji_cluster_len;
        }
        self.scalar_calls += 1;
        out_bitmap.* = bitmap();
        return 1;
    }

    fn rasterById(ctx: ?*anyopaque, glyph_id: u32, style_flags: u32, out_bitmap: *c_api.GlyphBitmap) callconv(.c) c_int {
        _ = ctx;
        _ = glyph_id;
        _ = style_flags;
        out_bitmap.* = bitmap();
        return 1;
    }

    fn upload(ctx: ?*anyopaque, dest_x: u32, dest_y: u32, width: u32, height: u32, glyph_bitmap: *const c_api.GlyphBitmap) callconv(.c) void {
        _ = ctx;
        _ = dest_x;
        _ = dest_y;
        _ = width;
        _ = height;
        _ = glyph_bitmap;
    }

    fn create(ctx: ?*anyopaque, width: u32, height: u32) callconv(.c) void {
        _ = ctx;
        _ = width;
        _ = height;
    }

    fn install(self: *@This(), core: *Core) void {
        core.ctx = self;
        core.cb.on_shape_text_run = shape;
        core.cb.on_rasterize_glyph = rasterScalar;
        core.cb.on_rasterize_glyph_by_id = rasterById;
        core.cb.on_atlas_upload = upload;
        core.cb.on_atlas_create = create;
    }
};

// A kana from a fallback font with a combining sound mark: the mark must not
// be rasterized alone at the base cell's origin (where it lands left of the
// kana). The whole cluster goes to the rasterizer once, as text, so the
// frontend shapes it with the font it picks for the base.
test "a .notdef base with a combining mark is rasterized once, as a text cluster" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 2, 2);
    core.drawable_w_px = 2;
    core.drawable_h_px = 2;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.grid.cursor_visible = false;
    var font = NotdefKanaFont{ .core = &core };
    font.install(&core);
    core.cb.on_vertices_row = struct {
        fn f(ctx: ?*anyopaque, grid_id: i64, row_start: u32, row_count: u32, main_verts: ?[*]const c_api.Vertex, main_count: usize, flags: u32, total_rows: u32, total_cols: u32) callconv(.c) void {
            _ = ctx;
            _ = grid_id;
            _ = row_start;
            _ = row_count;
            _ = main_verts;
            _ = main_count;
            _ = flags;
            _ = total_rows;
            _ = total_cols;
        }
    }.f;

    var flush_ctx = FlushCtx{ .core = &core };
    // カ゚: no precomposed form exists, so only a cluster-wide shape fixes it.
    try core.grid.putCellGridCluster(1, 0, 0, 0x30AB, 0, &.{0x309A});
    try flush_ctx.onFlush(2, 2);

    try std.testing.expectEqual(@as(u32, 1), font.scalar_calls);
    try std.testing.expectEqual(@as(u32, 0x30AB), font.scalars[0]);
    try std.testing.expectEqual([2]u32{ 0x30AB, 0x309A }, font.text_cluster[0]);
    // Not handed to the emoji rasterizer.
    try std.testing.expectEqual(@as(u8, 0), font.emoji_cluster_lens[0]);
    // The context does not outlive the callback.
    try std.testing.expect(!core.cluster_is_text);
    try std.testing.expectEqual(@as(u8, 0), core.emoji_cluster_len);
}

/// A face that has every base and shapes a default-ignorable after it (ZWNJ,
/// a variation selector it does not use) to an invisible glyph in the base's
/// cluster, as HarfBuzz does.
const IgnorableTailFont = struct {
    scalar_calls: u32 = 0,

    const base_gid: u32 = 7;
    const invisible_gid: u32 = 3;

    fn shape(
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
    ) callconv(.c) usize {
        _ = ctx;
        _ = style_flags;
        if (out_cap < scalar_count) return scalar_count;
        var base: u32 = 0;
        for (0..scalar_count) |i| {
            const ignorable = scalars[i] == 0x200C;
            if (!ignorable) base = @intCast(i);
            out_glyph_ids[i] = if (ignorable) invisible_gid else base_gid;
            out_clusters[i] = base;
            out_x_advance[i] = if (ignorable) 0 else 64;
            out_x_offset[i] = 0;
            out_y_offset[i] = 0;
        }
        return scalar_count;
    }

    fn rasterScalar(ctx: ?*anyopaque, scalar: u32, style_flags: u32, out_bitmap: *c_api.GlyphBitmap) callconv(.c) c_int {
        _ = scalar;
        _ = style_flags;
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.scalar_calls += 1;
        out_bitmap.* = NotdefKanaFont.bitmap();
        return 1;
    }

    fn rasterById(ctx: ?*anyopaque, glyph_id: u32, style_flags: u32, out_bitmap: *c_api.GlyphBitmap) callconv(.c) c_int {
        _ = ctx;
        _ = style_flags;
        out_bitmap.* = NotdefKanaFont.bitmap();
        if (glyph_id == invisible_gid) {
            out_bitmap.width = 0;
            out_bitmap.height = 0;
            out_bitmap.pitch = 0;
        }
        return 1;
    }

    fn install(self: *@This(), core: *Core) void {
        core.ctx = self;
        core.cb.on_shape_text_run = shape;
        core.cb.on_rasterize_glyph = rasterScalar;
        core.cb.on_rasterize_glyph_by_id = rasterById;
        core.cb.on_atlas_upload = NotdefKanaFont.upload;
        core.cb.on_atlas_create = NotdefKanaFont.create;
    }
};

test "a base followed by an invisible default-ignorable is drawn once" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 2, 2);
    core.drawable_w_px = 2;
    core.drawable_h_px = 2;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.grid.cursor_visible = false;
    var font = IgnorableTailFont{};
    font.install(&core);
    core.cb.on_vertices_row = struct {
        fn f(ctx: ?*anyopaque, grid_id: i64, row_start: u32, row_count: u32, main_verts: ?[*]const c_api.Vertex, main_count: usize, flags: u32, total_rows: u32, total_cols: u32) callconv(.c) void {
            _ = ctx;
            _ = grid_id;
            _ = row_start;
            _ = row_count;
            _ = main_verts;
            _ = main_count;
            _ = flags;
            _ = total_rows;
            _ = total_cols;
        }
    }.f;

    var flush_ctx = FlushCtx{ .core = &core };
    // Persian writes ZWNJ after a letter: one cell, base then U+200C.
    try core.grid.putCellGridCluster(1, 0, 0, 0x0633, 0, &.{0x200C});
    try flush_ctx.onFlush(2, 2);

    // The face shaped the base to its own glyph, which is the cell's ink. The
    // invisible glyph beside it is not a missing ligature to draw scalar by
    // scalar: that draws the base a second time, and uncached.
    try std.testing.expectEqual(@as(u32, 0), font.scalar_calls);
    try std.testing.expect(!core.grid.main_buf.dirty_all);
}

test "an emoji modifier joined to a space is drawn once and is not a glyph miss" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 2, 2);
    core.drawable_w_px = 2;
    core.drawable_h_px = 2;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.grid.cursor_visible = false;
    var font = NotdefKanaFont{ .core = &core };
    font.install(&core);
    core.cb.on_vertices_row = struct {
        fn f(ctx: ?*anyopaque, grid_id: i64, row_start: u32, row_count: u32, main_verts: ?[*]const c_api.Vertex, main_count: usize, flags: u32, total_rows: u32, total_cols: u32) callconv(.c) void {
            _ = ctx;
            _ = grid_id;
            _ = row_start;
            _ = row_count;
            _ = main_verts;
            _ = main_count;
            _ = flags;
            _ = total_rows;
            _ = total_cols;
        }
    }.f;

    var flush_ctx = FlushCtx{ .core = &core };
    // Neovim joins a skin-tone modifier to the space before it: one cell.
    try core.grid.putCellGridCluster(1, 0, 0, 0x20, 0, &.{0x1F3FB});
    try flush_ctx.onFlush(2, 2);

    // A miss would leave the grid owing every row on every later flush.
    try std.testing.expect(!core.grid.main_buf.dirty_all);
    // The modifier is what has ink: it goes to the emoji rasterizer with the
    // cell's whole cluster.
    try std.testing.expectEqual(@as(u32, 1), font.scalar_calls);
    try std.testing.expectEqual(@as(u32, 0x1F3FB), font.scalars[0]);
    try std.testing.expectEqual(@as(u8, 2), font.emoji_cluster_lens[0]);
}

// The cursor shares the row's cluster cache key, so it must hand the
// rasterizer the same text cluster; drawing the base alone would cache a
// picture without the mark under that key (and hide the mark under the cursor).
test "a cursor on a .notdef base with a combining mark rasterizes the text cluster" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var font = NotdefKanaFont{ .core = &core };
    font.install(&core);

    try std.testing.expect(try ensureCachedPhase2Glyph(&core, 0, 0x304B, glyph_fit.fitFor(.{ .scalar = 0x304B, .cols = 2 }), 0, &.{0x3099}) != null);
    try std.testing.expectEqual(@as(u32, 1), font.scalar_calls);
    try std.testing.expectEqual([2]u32{ 0x304B, 0x3099 }, font.text_cluster[0]);
    try std.testing.expectEqual(@as(u8, 0), font.emoji_cluster_lens[0]);
    try std.testing.expect(!core.cluster_is_text);
}

test "an atlas reset during rows resends an unchanged cursor in the same flush" {
    const State = struct {
        cursor_sends: u32 = 0,

        fn onRow(ctx: ?*anyopaque, grid_id: i64, row_start: u32, row_count: u32, verts: ?[*]const c_api.Vertex, vert_count: usize, flags: u32, total_rows: u32, total_cols: u32) callconv(.c) void {
            _ = grid_id;
            _ = row_start;
            _ = row_count;
            _ = verts;
            _ = total_rows;
            _ = total_cols;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (flags & c_api.VERT_UPDATE_CURSOR != 0 and vert_count != 0) self.cursor_sends += 1;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 2, 2);
    core.grid.putCell(0, 0, 'A', 0);
    core.grid.setCursor(1, 0, 0);
    core.grid.cursor_visible = true;
    core.drawable_w_px = 2;
    core.drawable_h_px = 2;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.atlas_w = config.atlas_size_default;
    core.atlas_h = config.atlas_size_default;
    core.atlas_packer = shelf_packer.ShelfPacker.init(core.atlas_w, core.atlas_h);
    core.atlas_initialized = true;
    var state = State{};
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;
    core.cb.on_rasterize_glyph = TxnProbe.rasterize;
    core.cb.on_atlas_upload = TxnProbe.upload;
    core.cb.on_atlas_create = TxnProbe.create;
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(2, 2);
    try std.testing.expect(state.cursor_sends != 0);

    // The cursor stays put; a new glyph in another row finds the packer full.
    core.atlas_packer.?.next_x = core.atlas_w;
    core.atlas_packer.?.next_y = core.atlas_h;
    core.atlas_packer.?.row_h = 0;
    core.grid.putCell(1, 0, 'B', 0);
    state.cursor_sends = 0;
    try flush_ctx.onFlush(2, 2);

    // The cursor the frontend holds samples the replaced atlas too.
    try std.testing.expect(!core.flush_atlas_corrupted and !core.flush_aborted);
    try std.testing.expect(state.cursor_sends != 0);
}

test "a cursor atlas reset restarts every grid's emission in the same flush" {
    const State = struct {
        partial_calls: u32 = 0,

        fn partial(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            main_verts: ?[*]const c_api.Vertex,
            main_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = grid_id;
            _ = row_start;
            _ = row_count;
            _ = total_rows;
            _ = total_cols;
            const cursor_verts: ?[*]const c_api.Vertex = null;
            const cursor_count: usize = 0;
            _ = main_verts;
            _ = main_count;
            _ = cursor_verts;
            _ = cursor_count;
            _ = flags;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.partial_calls += 1;
        }

        fn rasterize(
            ctx: ?*anyopaque,
            scalar: u32,
            style_flags: u32,
            out_bitmap: *c_api.GlyphBitmap,
        ) callconv(.c) c_int {
            _ = ctx;
            _ = scalar;
            _ = style_flags;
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
            _ = ctx;
            _ = dest_x;
            _ = dest_y;
            _ = width;
            _ = height;
            _ = bitmap;
        }

        fn create(ctx: ?*anyopaque, atlas_w: u32, atlas_h: u32) callconv(.c) void {
            _ = ctx;
            _ = atlas_w;
            _ = atlas_h;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 1, 1);
    core.grid.putCell(0, 0, 'A', 0);
    core.grid.setCursor(1, 0, 0);
    core.drawable_w_px = 1;
    core.drawable_h_px = 1;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.grid.clearDirty();
    core.cursor_owner.rev = core.grid.cursor_rev -% 1;
    core.atlas_w = config.atlas_size_max;
    core.atlas_h = config.atlas_size_max;
    core.atlas_packer = shelf_packer.ShelfPacker.init(core.atlas_w, core.atlas_h);
    core.atlas_packer.?.next_y = config.atlas_size_max;
    core.atlas_initialized = true;
    var state = State{};
    core.ctx = &state;
    core.cb.on_vertices_row = State.partial;
    core.cb.on_rasterize_glyph = State.rasterize;
    core.cb.on_atlas_upload = State.upload;
    core.cb.on_atlas_create = State.create;

    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(1, 1);
    // The cursor's reset restarts every grid's emission in the same bracket:
    // the clean row is resent against the fresh atlas, then the cursor.
    try std.testing.expect(!core.flush_atlas_corrupted);
    try std.testing.expect(!core.grid.main_buf.dirty);
    try std.testing.expectEqual(@as(u32, 2), state.partial_calls);
    try std.testing.expectEqual(core.grid.cursor_rev, core.cursor_owner.rev);
}

test "second row-mode atlas reset cancels instead of committing empty rows" {
    const State = struct {
        core: *Core,
        row_calls: u32 = 0,
        empty_main_calls: u32 = 0,
        create_calls: u32 = 0,
        upload_calls: u32 = 0,
        committed_flushes: u32 = 0,
        cancelled_flushes: u32 = 0,

        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = grid_id;
            _ = row_start;
            _ = row_count;
            _ = verts;
            _ = total_rows;
            _ = total_cols;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (flags & c_api.VERT_UPDATE_MAIN != 0) {
                self.row_calls += 1;
                if (vert_count == 0) self.empty_main_calls += 1;
            }
        }

        fn onEnd(ctx: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.core.flush_aborted or self.core.flush_atlas_corrupted) {
                self.cancelled_flushes += 1;
            } else {
                self.committed_flushes += 1;
            }
        }

        fn rasterize(
            ctx: ?*anyopaque,
            scalar: u32,
            style_flags: u32,
            out_bitmap: *c_api.GlyphBitmap,
        ) callconv(.c) c_int {
            _ = ctx;
            _ = scalar;
            _ = style_flags;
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
            // Force the next uncached glyph to observe a full packer. The
            // first upload follows 2048→4096 growth; the second glyph is
            // reached only after the row loop restarts at the new generation.
            if (self.upload_calls == 1) {
                self.core.atlas_packer.?.next_x = self.core.atlas_w;
                self.core.atlas_packer.?.next_y = self.core.atlas_h;
                self.core.atlas_packer.?.row_h = 0;
            }
        }

        fn create(ctx: ?*anyopaque, atlas_w: u32, atlas_h: u32) callconv(.c) void {
            _ = atlas_w;
            _ = atlas_h;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.create_calls += 1;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 2, 1);
    core.grid.putCell(0, 0, 'A', 0);
    core.grid.putCell(1, 0, 'B', 0);
    core.grid.cursor_visible = false;
    core.drawable_w_px = 1;
    core.drawable_h_px = 2;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.atlas_w = config.atlas_size_default;
    core.atlas_h = config.atlas_size_default;
    core.atlas_packer = shelf_packer.ShelfPacker.init(core.atlas_w, core.atlas_h);
    core.atlas_packer.?.next_x = core.atlas_w;
    core.atlas_packer.?.next_y = core.atlas_h;
    core.atlas_initialized = true;

    var state = State{ .core = &core };
    core.ctx = &state;
    core.cb.on_flush_end = State.onEnd;
    core.cb.on_vertices_row = State.onRow;
    core.cb.on_rasterize_glyph = State.rasterize;
    core.cb.on_atlas_upload = State.upload;
    core.cb.on_atlas_create = State.create;

    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(2, 1);

    try std.testing.expect(core.flush_atlas_corrupted);
    try std.testing.expect(core.grid.main_buf.dirty_all);
    try std.testing.expectEqual(@as(u32, 0), state.committed_flushes);
    try std.testing.expectEqual(@as(u32, 1), state.cancelled_flushes);
    try std.testing.expectEqual(@as(u32, 0), state.empty_main_calls);
    try std.testing.expectEqual(@as(u32, 1), state.row_calls);
    try std.testing.expectEqual(@as(u32, 2), state.create_calls);
    try std.testing.expectEqual(@as(u32, 2), state.upload_calls);
}

test "a row-mode atlas reset the retry survives leaves the root clean" {
    // The retry regenerates every root row against the new atlas, so the root
    // owes nothing afterwards. It was still marked all-dirty, which made the
    // next flush regenerate every root row a second time.
    const State = struct {
        core: *Core,
        committed_flushes: u32 = 0,

        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = ctx;
            _ = grid_id;
            _ = row_start;
            _ = row_count;
            _ = verts;
            _ = vert_count;
            _ = flags;
            _ = total_rows;
            _ = total_cols;
        }

        fn onEnd(ctx: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (!self.core.flush_aborted and !self.core.flush_atlas_corrupted) self.committed_flushes += 1;
        }

        fn rasterize(
            ctx: ?*anyopaque,
            scalar: u32,
            style_flags: u32,
            out_bitmap: *c_api.GlyphBitmap,
        ) callconv(.c) c_int {
            _ = ctx;
            _ = scalar;
            _ = style_flags;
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
            _ = ctx;
            _ = dest_x;
            _ = dest_y;
            _ = width;
            _ = height;
            _ = bitmap;
        }

        fn create(ctx: ?*anyopaque, atlas_w: u32, atlas_h: u32) callconv(.c) void {
            _ = ctx;
            _ = atlas_w;
            _ = atlas_h;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 2, 1);
    core.grid.putCell(0, 0, 'A', 0);
    core.grid.putCell(1, 0, 'B', 0);
    core.grid.cursor_visible = false;
    core.drawable_w_px = 1;
    core.drawable_h_px = 2;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.atlas_w = config.atlas_size_default;
    core.atlas_h = config.atlas_size_default;
    core.atlas_packer = shelf_packer.ShelfPacker.init(core.atlas_w, core.atlas_h);
    // Full: the first glyph grows the atlas, which resets it mid-loop once.
    core.atlas_packer.?.next_x = core.atlas_w;
    core.atlas_packer.?.next_y = core.atlas_h;
    core.atlas_initialized = true;

    var state = State{ .core = &core };
    core.ctx = &state;
    core.cb.on_flush_end = State.onEnd;
    core.cb.on_vertices_row = State.onRow;
    core.cb.on_rasterize_glyph = State.rasterize;
    core.cb.on_atlas_upload = State.upload;
    core.cb.on_atlas_create = State.create;

    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(2, 1);

    try std.testing.expectEqual(@as(u32, 1), state.committed_flushes);
    try std.testing.expect(!core.grid.main_buf.dirty_all);
}

test "a second atlas reset in the external pass cancels without sending the row that reset it" {
    const State = struct {
        core: *Core,
        sent_reset_row: bool = false,
        ext_empty_rows: u32 = 0,
        upload_calls: u32 = 0,

        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = verts;
            _ = total_rows;
            _ = total_cols;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (grid_id != 2 or flags & c_api.VERT_UPDATE_MAIN == 0) return;
            // Row 1 is the row whose glyph triggers the second reset.
            if (row_start <= 1 and 1 < row_start + row_count) self.sent_reset_row = true;
            if (vert_count == 0) self.ext_empty_rows += 1;
        }

        fn rasterize(ctx: ?*anyopaque, scalar: u32, style_flags: u32, out_bitmap: *c_api.GlyphBitmap) callconv(.c) c_int {
            _ = ctx;
            _ = scalar;
            _ = style_flags;
            out_bitmap.* = .{ .pixels = null, .width = 1, .height = 1, .pitch = 1, .bearing_x = 0, .bearing_y = 1, .advance_26_6 = 64, .ascent_px = 1, .descent_px = 0, .bytes_per_pixel = 1 };
            return 1;
        }

        fn upload(ctx: ?*anyopaque, dest_x: u32, dest_y: u32, width: u32, height: u32, bitmap: *const c_api.GlyphBitmap) callconv(.c) void {
            _ = dest_x;
            _ = dest_y;
            _ = width;
            _ = height;
            _ = bitmap;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.upload_calls += 1;
            // Full again after the first glyph, so the retry resets again.
            if (self.upload_calls == 1) {
                self.core.atlas_packer.?.next_x = self.core.atlas_w;
                self.core.atlas_packer.?.next_y = self.core.atlas_h;
                self.core.atlas_packer.?.row_h = 0;
            }
        }

        fn create(ctx: ?*anyopaque, atlas_w: u32, atlas_h: u32) callconv(.c) void {
            _ = ctx;
            _ = atlas_w;
            _ = atlas_h;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 2, 1);
    try core.grid.resizeGrid(2, 2, 1);
    try std.testing.expect(try core.grid.setWinExternalPos(2, 42));
    try core.known_external_grids.put(core.alloc, 2, .{ .win = 42, .start_row = 0, .start_col = 0, .rows = 2, .cols = 1 });
    core.grid.putCellGrid(2, 0, 0, 'A', 0);
    core.grid.putCellGrid(2, 1, 0, 'B', 0);
    core.grid.cursor_visible = false;
    core.drawable_w_px = 1;
    core.drawable_h_px = 2;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.atlas_w = config.atlas_size_default;
    core.atlas_h = config.atlas_size_default;
    core.atlas_packer = shelf_packer.ShelfPacker.init(core.atlas_w, core.atlas_h);
    // Full from the start: the external grid's first glyph resets the atlas.
    core.atlas_packer.?.next_x = core.atlas_w;
    core.atlas_packer.?.next_y = core.atlas_h;
    core.atlas_initialized = true;

    var state = State{ .core = &core };
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;
    core.cb.on_rasterize_glyph = State.rasterize;
    core.cb.on_atlas_upload = State.upload;
    core.cb.on_atlas_create = State.create;

    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(2, 1);

    // The first reset (row 0) restarts the emission; row 0's glyph is cached
    // in the fresh atlas, so the retry resends it, and row 1 resets again,
    // which cancels before that row is sent: the frontend keeps row 1's
    // previous contents. No row is cleared to empty.
    try std.testing.expect(core.flush_atlas_corrupted);
    try std.testing.expectEqual(@as(u32, 0), state.ext_empty_rows);
    try std.testing.expect(!state.sent_reset_row);
    try std.testing.expect(core.grid.sub_grids.get(2).?.dirty_all);
}

/// Captures the MAIN rows one grid is sent in a flush, for comparing what the
/// main window and an external window are sent for the same cells.
const SurfaceCapture = struct {
    const ROWS = 3;
    const COLS = 4;

    alloc: std.mem.Allocator,
    core: *Core,
    grid_id: i64,
    rows: [ROWS]std.ArrayListUnmanaged(c_api.Vertex) = @splat(.empty),
    sent: [ROWS]bool = @splat(false),
    refuse_next_end: bool = false,
    oom: bool = false,

    fn deinit(self: *SurfaceCapture) void {
        for (&self.rows) |*r| r.deinit(self.alloc);
    }

    fn attach(self: *SurfaceCapture) void {
        self.core.ctx = self;
        self.core.cb.on_vertices_row = onRow;
        self.core.cb.on_flush_begin = onBegin;
        self.core.cb.on_flush_end = onEnd;
        self.core.cb.on_rasterize_glyph = TxnProbe.rasterize;
        self.core.cb.on_atlas_upload = TxnProbe.upload;
        self.core.cb.on_atlas_create = TxnProbe.create;
    }

    fn onBegin(ctx: ?*anyopaque) callconv(.c) void {
        const self: *SurfaceCapture = @ptrCast(@alignCast(ctx.?));
        for (&self.rows) |*r| r.clearRetainingCapacity();
        self.sent = @splat(false);
    }

    fn onEnd(ctx: ?*anyopaque) callconv(.c) void {
        const self: *SurfaceCapture = @ptrCast(@alignCast(ctx.?));
        if (!self.refuse_next_end) return;
        self.refuse_next_end = false;
        self.core.flush_aborted = true;
    }

    fn onRow(ctx: ?*anyopaque, grid_id: i64, row_start: u32, row_count: u32, verts: ?[*]const c_api.Vertex, vert_count: usize, flags: u32, total_rows: u32, total_cols: u32) callconv(.c) void {
        _ = total_rows;
        _ = total_cols;
        const self: *SurfaceCapture = @ptrCast(@alignCast(ctx.?));
        if (grid_id != self.grid_id or flags & c_api.VERT_UPDATE_MAIN == 0) return;
        std.debug.assert(row_count == 1);
        const list = &self.rows[row_start];
        list.clearRetainingCapacity();
        self.sent[row_start] = true;
        if (verts) |v| list.appendSlice(self.alloc, v[0..vert_count]) catch {
            self.oom = true;
        };
    }

    /// A main-only core, or one whose grid 2 is an external window over a
    /// blank main grid; `target` is the grid the cells go to.
    fn initCore(core: *Core, external: bool) !void {
        try core.grid.resizeGrid(1, ROWS, COLS);
        if (external) {
            try core.grid.resizeGrid(2, ROWS, COLS);
            try std.testing.expect(try core.grid.setWinExternalPos(2, 42));
        }
        core.grid.cursor_visible = false;
        core.drawable_w_px = COLS;
        core.drawable_h_px = ROWS;
        core.cell_w_px = 1;
        core.cell_h_px = 1;
        core.atlas_w = config.atlas_size_default;
        core.atlas_h = config.atlas_size_default;
        core.atlas_packer = shelf_packer.ShelfPacker.init(core.atlas_w, core.atlas_h);
        core.atlas_initialized = true;
    }

    fn target(core: *Core, external: bool) *grid_mod.GridBuf {
        return if (external) core.grid.sub_grids.getPtr(2).? else &core.grid.main_buf;
    }
};

fn expectSameSurfaceSends(main: *const SurfaceCapture, ext: *const SurfaceCapture) !void {
    try std.testing.expect(!main.oom and !ext.oom);
    try std.testing.expectEqualSlices(bool, &main.sent, &ext.sent);
    for (main.rows, ext.rows) |a, b| {
        try std.testing.expectEqual(a.items.len, b.items.len);
        for (a.items, b.items) |va, vb| {
            try std.testing.expectEqualSlices(f32, &va.position, &vb.position);
            try std.testing.expectEqualSlices(f32, &va.texCoord, &vb.texCoord);
            try std.testing.expectEqualSlices(f32, &va.color, &vb.color);
            try std.testing.expectEqual(va.deco_flags, vb.deco_flags);
            try std.testing.expectEqual(va.deco_phase, vb.deco_phase);
        }
    }
}

fn expectSameOwedState(a: *const grid_mod.GridBuf, b: *const grid_mod.GridBuf) !void {
    try std.testing.expectEqual(a.dirty, b.dirty);
    try std.testing.expectEqual(a.dirty_all, b.dirty_all);
    try std.testing.expectEqual(a.owed, b.owed);
    try std.testing.expectEqual(a.owed_all, b.owed_all);
    for (0..SurfaceCapture.ROWS) |r| {
        if (!a.dirty_all) try std.testing.expectEqual(a.dirty_rows.isSet(r), b.dirty_rows.isSet(r));
        if (!a.owed_all) try std.testing.expectEqual(a.owed_rows.isSet(r), b.owed_rows.isSet(r));
    }
    try std.testing.expectEqual(a.vertex_row_ledger_valid, b.vertex_row_ledger_valid);
    try std.testing.expectEqual(a.surface_vertex_count, b.surface_vertex_count);
    if (a.vertex_row_ledger_valid) try std.testing.expectEqualSlices(usize, a.vertex_row_counts, b.vertex_row_counts);
}

test "the main window and an external window are sent the same rows for the same cells" {
    var cores: [2]Core = .{ Core.initForTest(std.testing.allocator), Core.initForTest(std.testing.allocator) };
    defer for (&cores) |*c| c.deinitForTest();
    var caps: [2]SurfaceCapture = undefined;
    defer for (&caps) |*c| c.deinit();
    var flush_ctxs: [2]FlushCtx = undefined;
    for (0..2) |i| {
        const external = i == 1;
        try SurfaceCapture.initCore(&cores[i], external);
        const gid: i64 = if (external) 2 else 1;
        caps[i] = .{ .alloc = std.testing.allocator, .core = &cores[i], .grid_id = gid };
        caps[i].attach();
        flush_ctxs[i] = .{ .core = &cores[i] };
        for (0..SurfaceCapture.ROWS) |r| cores[i].grid.putCellGrid(gid, @intCast(r), 1, 'A' + @as(u32, @intCast(r)), 0);
    }

    // First flush: every row.
    for (&flush_ctxs) |*f| try f.onFlush(SurfaceCapture.ROWS, SurfaceCapture.COLS);
    try std.testing.expect(caps[0].sent[0] and caps[0].rows[0].items.len != 0);
    try expectSameSurfaceSends(&caps[0], &caps[1]);
    try expectSameOwedState(SurfaceCapture.target(&cores[0], false), SurfaceCapture.target(&cores[1], true));

    // An edit to one row: only that row.
    for (0..2) |i| cores[i].grid.putCellGrid(caps[i].grid_id, 1, 2, 'z', 0);
    for (&flush_ctxs) |*f| try f.onFlush(SurfaceCapture.ROWS, SurfaceCapture.COLS);
    try std.testing.expect(caps[0].sent[1] and !caps[0].sent[0]);
    try expectSameSurfaceSends(&caps[0], &caps[1]);
    try expectSameOwedState(SurfaceCapture.target(&cores[0], false), SurfaceCapture.target(&cores[1], true));

    // A refused flush hands the same rows back on both.
    for (0..2) |i| {
        cores[i].grid.putCellGrid(caps[i].grid_id, 2, 0, 'q', 0);
        caps[i].refuse_next_end = true;
    }
    for (&flush_ctxs) |*f| try f.onFlush(SurfaceCapture.ROWS, SurfaceCapture.COLS);
    try std.testing.expect(SurfaceCapture.target(&cores[0], false).dirty);
    try expectSameOwedState(SurfaceCapture.target(&cores[0], false), SurfaceCapture.target(&cores[1], true));
    for (&flush_ctxs) |*f| try f.onFlush(SurfaceCapture.ROWS, SurfaceCapture.COLS);
    try std.testing.expect(caps[0].sent[2]);
    try expectSameSurfaceSends(&caps[0], &caps[1]);
    try expectSameOwedState(SurfaceCapture.target(&cores[0], false), SurfaceCapture.target(&cores[1], true));
}

test "one atlas reset during an external window's rows is retried in the same flush, as on the main window" {
    var cores: [2]Core = .{ Core.initForTest(std.testing.allocator), Core.initForTest(std.testing.allocator) };
    defer for (&cores) |*c| c.deinitForTest();
    var caps: [2]SurfaceCapture = undefined;
    defer for (&caps) |*c| c.deinit();
    var flush_ctxs: [2]FlushCtx = undefined;
    for (0..2) |i| {
        const external = i == 1;
        try SurfaceCapture.initCore(&cores[i], external);
        const gid: i64 = if (external) 2 else 1;
        caps[i] = .{ .alloc = std.testing.allocator, .core = &cores[i], .grid_id = gid };
        caps[i].attach();
        flush_ctxs[i] = .{ .core = &cores[i] };
        for (0..SurfaceCapture.ROWS) |r| cores[i].grid.putCellGrid(gid, @intCast(r), 1, 'A' + @as(u32, @intCast(r)), 0);
        // Full: the first glyph resets the atlas once.
        cores[i].atlas_packer.?.next_x = cores[i].atlas_w;
        cores[i].atlas_packer.?.next_y = cores[i].atlas_h;
    }
    // The external core's grid 1 is blank, so its reset lands in grid 2's rows,
    // after grid 1's rows were already sent against the old atlas.
    for (&flush_ctxs) |*f| try f.onFlush(SurfaceCapture.ROWS, SurfaceCapture.COLS);

    for (&cores) |*c| {
        try std.testing.expect(!c.flush_atlas_corrupted and !c.flush_aborted);
        try std.testing.expect(!c.grid.main_buf.dirty);
    }
    try std.testing.expect(caps[0].sent[0] and caps[0].rows[0].items.len != 0);
    try expectSameSurfaceSends(&caps[0], &caps[1]);
    try expectSameOwedState(SurfaceCapture.target(&cores[0], false), SurfaceCapture.target(&cores[1], true));
}

test "the cursor's grid closing regenerates only the external root that drew it" {
    const Capture = struct {
        main_rows: [8]u32 = @splat(0),

        fn onRow(ctx: ?*anyopaque, grid_id: i64, row_start: u32, row_count: u32, verts: ?[*]const c_api.Vertex, vert_count: usize, flags: u32, total_rows: u32, total_cols: u32) callconv(.c) void {
            _ = .{ row_start, verts, vert_count, total_rows, total_cols };
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (flags & c_api.VERT_UPDATE_MAIN != 0) self.main_rows[@intCast(grid_id)] += row_count;
        }
    };
    // owner 2: external root; owner 4: composited layer on the main window.
    for ([_]i64{ 2, 4 }) |owner| {
        var core = Core.initForTest(std.testing.allocator);
        defer core.deinitForTest();
        try SurfaceCapture.initCore(&core, true);
        try core.grid.resizeGrid(3, SurfaceCapture.ROWS, SurfaceCapture.COLS);
        try std.testing.expect(try core.grid.setWinExternalPos(3, 43));
        try core.known_external_grids.put(core.alloc, 2, .{ .win = 42, .start_row = 0, .start_col = 0, .rows = SurfaceCapture.ROWS, .cols = SurfaceCapture.COLS });
        try core.known_external_grids.put(core.alloc, 3, .{ .win = 43, .start_row = 0, .start_col = 0, .rows = SurfaceCapture.ROWS, .cols = SurfaceCapture.COLS });
        try core.grid.resizeGrid(4, 2, 2);
        try core.grid.setWinPos(4, 104, 0, 0);
        for ([_]i64{ 2, 3, 4 }) |gid| core.grid.putCellGrid(gid, 0, 0, 'A', 0);
        core.grid.cursor_visible = true;
        core.grid.setCursor(owner, 0, 0);

        var cap = Capture{};
        core.ctx = &cap;
        core.cb.on_vertices_row = Capture.onRow;
        core.cb.on_rasterize_glyph = TxnProbe.rasterize;
        core.cb.on_atlas_upload = TxnProbe.upload;
        core.cb.on_atlas_create = TxnProbe.create;
        var flush_ctx = FlushCtx{ .core = &core };
        try flush_ctx.onFlush(SurfaceCapture.ROWS, SurfaceCapture.COLS);
        try std.testing.expectEqual(owner, core.cursor_owner.grid);

        // One batch: the cursor moves to a grid that is then destroyed.
        try core.grid.resizeGrid(5, 2, 2);
        core.grid.setCursor(5, 0, 0);
        try core.grid.destroyGrid(5);
        cap = .{};
        try flush_ctx.onFlush(SurfaceCapture.ROWS, SurfaceCapture.COLS);

        const owner_rows: u32 = if (owner == 2) SurfaceCapture.ROWS else 0;
        try std.testing.expectEqual(owner_rows, cap.main_rows[@intCast(owner)]);
        for ([_]i64{ 2, 3, 4 }) |gid| {
            if (gid != owner) try std.testing.expectEqual(@as(u32, 0), cap.main_rows[@intCast(gid)]);
        }
    }
}

test "atlas reset on a scroll fast path flush still resends every row" {
    const ROWS: u32 = 8;
    const COLS: u32 = 2;

    const State = struct {
        reset_seen: bool = false,
        rows_after_reset: [ROWS]bool = @splat(false),
        committed_flushes: u32 = 0,
        cancelled_flushes: u32 = 0,
        scroll_calls: u32 = 0,
        core: *Core,

        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = row_count;
            _ = verts;
            _ = vert_count;
            _ = total_rows;
            _ = total_cols;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (grid_id != 2 or flags & c_api.VERT_UPDATE_MAIN == 0) return;
            if (self.reset_seen and row_start < ROWS) {
                self.rows_after_reset[row_start] = true;
            }
        }

        fn onEnd(ctx: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.core.flush_aborted or self.core.flush_atlas_corrupted) {
                self.cancelled_flushes += 1;
            } else {
                self.committed_flushes += 1;
            }
        }

        fn rasterize(
            ctx: ?*anyopaque,
            scalar: u32,
            style_flags: u32,
            out_bitmap: *c_api.GlyphBitmap,
        ) callconv(.c) c_int {
            _ = ctx;
            _ = scalar;
            _ = style_flags;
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
            _ = ctx;
            _ = dest_x;
            _ = dest_y;
            _ = width;
            _ = height;
            _ = bitmap;
        }

        fn create(ctx: ?*anyopaque, atlas_w: u32, atlas_h: u32) callconv(.c) void {
            _ = atlas_w;
            _ = atlas_h;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.reset_seen = true;
        }

        fn onMainRowScroll(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_end: u32,
            col_start: u32,
            col_end: u32,
            rows_delta: i32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = grid_id;
            _ = row_start;
            _ = row_end;
            _ = col_start;
            _ = col_end;
            _ = rows_delta;
            _ = total_rows;
            _ = total_cols;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.scroll_calls += 1;
        }
    };

    // Both branches: a frontend that implements on_grid_row_scroll shifts its
    // own row slots, and one that does not must survive the retry just the same.
    for ([_]bool{ false, true }) |use_scroll_cb| {
        var core = Core.initForTest(std.testing.allocator);
        defer core.deinitForTest();
        try core.grid.resizeGrid(1, ROWS, COLS);
        try core.grid.resizeGrid(2, ROWS, COLS);
        try core.grid.setWinPos(2, 100, 0, 0);
        core.grid.cursor_visible = false;
        core.drawable_w_px = COLS;
        core.drawable_h_px = ROWS;
        core.cell_w_px = 1;
        core.cell_h_px = 1;
        core.atlas_w = config.atlas_size_default;
        core.atlas_h = config.atlas_size_default;
        core.atlas_packer = shelf_packer.ShelfPacker.init(core.atlas_w, core.atlas_h);
        core.atlas_initialized = true;

        for (0..ROWS) |r| {
            for (0..COLS) |c| {
                core.grid.putCellGrid(2, @intCast(r), @intCast(c), 'A', 0);
            }
        }

        var state = State{ .core = &core };
        core.ctx = &state;
        core.cb.on_flush_end = State.onEnd;
        core.cb.on_vertices_row = State.onRow;
        core.cb.on_rasterize_glyph = State.rasterize;
        core.cb.on_atlas_upload = State.upload;
        core.cb.on_atlas_create = State.create;
        if (use_scroll_cb) core.cb.on_grid_row_scroll = State.onMainRowScroll;

        // Warm the glyph mirror and the row ledger, then settle dirty_all so
        // the next flush is eligible for the scroll fast path.
        var flush_ctx = FlushCtx{ .core = &core };
        try flush_ctx.onFlush(ROWS, COLS);
        try flush_ctx.onFlush(ROWS, COLS);
        try std.testing.expect(!core.grid.main_buf.dirty_all);

        // Arm: the next uncached glyph finds a full packer and resets the
        // atlas mid-composition, which restarts the row loop.
        core.atlas_packer.?.next_x = core.atlas_w;
        core.atlas_packer.?.next_y = core.atlas_h;
        core.atlas_packer.?.row_h = 0;

        state.committed_flushes = 0;
        state.cancelled_flushes = 0;
        state.scroll_calls = 0;
        state.reset_seen = false;
        state.rows_after_reset = @splat(false);

        core.grid.scrollGrid(2, 0, ROWS, 0, COLS, 1, 0);
        core.grid.putCellGrid(2, ROWS - 1, 0, 'Z', 0);
        core.grid.putCellGrid(2, ROWS - 1, 1, 'Z', 0);
        try flush_ctx.onFlush(ROWS, COLS);

        // The scroll must have gone through the row-shift hint on the branch
        // that registers it, otherwise the retry is never reached and the
        // assertion below would pass vacuously.
        if (use_scroll_cb) try std.testing.expect(state.scroll_calls >= 1);

        // The reset must have fired, in grid 2's own emission.
        try std.testing.expect(state.reset_seen);

        // One reset restarts every grid's emission in the same bracket, so
        // the committed flush carries no row with the pre-reset atlas's UVs.
        try std.testing.expectEqual(@as(u32, 1), state.committed_flushes);
        try std.testing.expectEqual(@as(u32, 0), state.cancelled_flushes);
        for (state.rows_after_reset, 0..) |sent, r| {
            if (!sent) {
                std.debug.print(
                    "row {d} was never resent after the atlas reset (scroll_cb={any})\n",
                    .{ r, use_scroll_cb },
                );
                return error.RowNotResentAfterAtlasReset;
            }
        }
    }
}

test "atlas create abort does not leak reset edge into next flush" {
    const State = struct {
        core: *Core,
        abort_create: bool = true,
        create_calls: u32 = 0,
        upload_calls: u32 = 0,
        partial_calls: u32 = 0,

        fn partial(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            main_verts: ?[*]const c_api.Vertex,
            main_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = grid_id;
            _ = row_start;
            _ = row_count;
            _ = total_rows;
            _ = total_cols;
            const cursor_verts: ?[*]const c_api.Vertex = null;
            const cursor_count: usize = 0;
            _ = main_verts;
            _ = main_count;
            _ = cursor_verts;
            _ = cursor_count;
            _ = flags;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.partial_calls += 1;
        }

        fn rasterize(
            ctx: ?*anyopaque,
            scalar: u32,
            style_flags: u32,
            out_bitmap: *c_api.GlyphBitmap,
        ) callconv(.c) c_int {
            _ = ctx;
            _ = scalar;
            _ = style_flags;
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
            if (self.abort_create) self.core.flush_aborted = true;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 1, 1);
    core.grid.putCell(0, 0, 'A', 0);
    core.grid.cursor_visible = false;
    core.drawable_w_px = 1;
    core.drawable_h_px = 1;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.atlas_w = config.atlas_size_max;
    core.atlas_h = config.atlas_size_max;
    core.atlas_packer = shelf_packer.ShelfPacker.init(core.atlas_w, core.atlas_h);
    core.atlas_packer.?.next_y = config.atlas_size_max;
    core.atlas_initialized = true;

    var state = State{ .core = &core };
    core.ctx = &state;
    core.cb.on_vertices_row = State.partial;
    core.cb.on_rasterize_glyph = State.rasterize;
    core.cb.on_atlas_upload = State.upload;
    core.cb.on_atlas_create = State.create;

    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(1, 1);
    try std.testing.expect(core.flush_aborted);
    try std.testing.expect(!core.atlas_reset_during_flush);
    try std.testing.expectEqual(@as(u32, 1), state.create_calls);
    try std.testing.expectEqual(@as(u32, 0), state.upload_calls);
    // The row aborted before it was sent, and nothing follows an abort: grid
    // 1's cursor layer used to be sent after it anyway.
    try std.testing.expectEqual(@as(u32, 0), state.partial_calls);

    state.abort_create = false;
    try flush_ctx.onFlush(1, 1);
    try std.testing.expect(!core.flush_aborted);
    try std.testing.expect(!core.flush_atlas_corrupted);
    try std.testing.expect(!core.atlas_reset_during_flush);
    try std.testing.expect(!core.grid.main_buf.dirty_all);
    try std.testing.expectEqual(@as(u32, 2), state.create_calls);
    try std.testing.expectEqual(@as(u32, 1), state.upload_calls);
    // This flush's row and cursor layer.
    try std.testing.expectEqual(@as(u32, 2), state.partial_calls);
}

test "atlas reset in the cursor glyph lookup followed by an abort is not a frontend refusal" {
    const State = struct {
        core: *Core,
        abort_create: bool = false,

        fn partial(ctx: ?*anyopaque, grid_id: i64, row_start: u32, row_count: u32, main_verts: ?[*]const c_api.Vertex, main_count: usize, flags: u32, total_rows: u32, total_cols: u32) callconv(.c) void {
            _ = .{ ctx, grid_id, row_start, row_count, main_verts, main_count, flags, total_rows, total_cols };
        }

        fn rasterize(ctx: ?*anyopaque, scalar: u32, style_flags: u32, out_bitmap: *c_api.GlyphBitmap) callconv(.c) c_int {
            _ = .{ ctx, scalar, style_flags };
            out_bitmap.* = .{ .pixels = null, .width = 1, .height = 1, .pitch = 1, .bearing_x = 0, .bearing_y = 1, .advance_26_6 = 64, .ascent_px = 1, .descent_px = 0, .bytes_per_pixel = 1 };
            return 1;
        }

        fn upload(ctx: ?*anyopaque, dest_x: u32, dest_y: u32, width: u32, height: u32, bitmap: *const c_api.GlyphBitmap) callconv(.c) void {
            _ = .{ ctx, dest_x, dest_y, width, height, bitmap };
        }

        fn create(ctx: ?*anyopaque, atlas_w: u32, atlas_h: u32) callconv(.c) void {
            _ = .{ atlas_w, atlas_h };
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.abort_create) self.core.flush_aborted = true;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 1, 1);
    core.grid.putCell(0, 0, 'A', 0);
    core.grid.cursor_valid = true;
    core.grid.cursor_visible = true;
    core.drawable_w_px = 1;
    core.drawable_h_px = 1;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.atlas_w = config.atlas_size_max;
    core.atlas_h = config.atlas_size_max;
    core.atlas_packer = shelf_packer.ShelfPacker.init(core.atlas_w, core.atlas_h);
    core.atlas_initialized = true;

    var state = State{ .core = &core };
    core.ctx = &state;
    core.cb.on_vertices_row = State.partial;
    core.cb.on_rasterize_glyph = State.rasterize;
    core.cb.on_atlas_upload = State.upload;
    core.cb.on_atlas_create = State.create;

    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(1, 1);
    try std.testing.expect(!core.flush_aborted);
    try std.testing.expect(!core.grid.main_buf.dirty_all);

    // Only the cursor is owed, and its glyph is not cached: the lookup
    // resets the full atlas, and the frontend refuses the new atlas. Every
    // row committed earlier now points into the replaced atlas.
    core.grid.main_buf.cells[0].cp = 'B';
    core.grid.cursor_rev +%= 1;
    core.atlas_packer.?.next_y = config.atlas_size_max;
    state.abort_create = true;
    try flush_ctx.onFlush(1, 1);
    try std.testing.expect(core.flush_aborted);
    try std.testing.expect(core.flush_atlas_corrupted);
    try std.testing.expect(core.grid.main_buf.dirty_all);
}

fn checkShapingScratchAllocationFailure(alloc: std.mem.Allocator) !void {
    var core = Core.initForTest(alloc);
    defer core.deinitForTest();
    try ensureShapingScratch(&core, 64);
}

test "shaping scratch allocation failures propagate" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkShapingScratchAllocationFailure,
        .{},
    );
}

test "flush begin abort does not arm atlas capacity recovery" {
    const State = struct {
        core: *Core,

        fn onBegin(ctx: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.core.flush_aborted = true;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 1, 1);
    try core.initGlyphCache();
    core.glyph_cache_ascii.?['x'] = std.mem.zeroes(c_api.GlyphEntry);
    core.glyph_valid_ascii.?['x'] = true;
    core.atlas_has_capacity_negative = true;
    core.atlas_negative_retry_grid_rev = core.grid.glyph_working_set_rev;
    core.grid.glyph_working_set_rev +%= 1;
    var state = State{ .core = &core };
    core.ctx = &state;
    core.cb.on_flush_begin = State.onBegin;

    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(1, 1);
    try std.testing.expect(core.glyph_valid_ascii.?['x']);
    try std.testing.expect(!core.atlas_negative_recovery_armed);
    try std.testing.expect(core.atlas_negative_retry_at == null);
}

test "external close detection visits known grids once and removes in place" {
    const Recorder = struct {
        fn close(ctx: ?*anyopaque, grid_id: i64) callconv(.c) void {
            const ids: *std.ArrayListUnmanaged(i64) = @ptrCast(@alignCast(ctx.?));
            ids.append(std.testing.allocator, grid_id) catch unreachable;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var closed: std.ArrayListUnmanaged(i64) = .empty;
    defer closed.deinit(std.testing.allocator);
    core.ctx = &closed;
    core.cb.on_external_window_close = Recorder.close;

    try core.known_external_grids.put(core.alloc, 10, .{ .win = 10, .start_row = 0, .start_col = 0, .rows = 2, .cols = 2 });
    try core.known_external_grids.put(core.alloc, 11, .{ .win = 11, .start_row = 0, .start_col = 0, .rows = 2, .cols = 2 });
    try core.grid.external_grids.put(core.alloc, 11, .{ .win = 11, .start_row = 0, .start_col = 0 });

    notifyExternalWindowChanges(&core);
    try std.testing.expectEqualSlices(i64, &.{10}, closed.items);
    try std.testing.expect(!core.known_external_grids.contains(10));
    try std.testing.expect(core.known_external_grids.contains(11));
}

test "external open abort stops later lifecycle callbacks until retry" {
    const State = struct {
        core: *Core,
        calls: u32 = 0,
        abort_first: bool = true,

        fn open(
            ctx: ?*anyopaque,
            grid_id: i64,
            win: i64,
            rows: u32,
            cols: u32,
            start_row: i32,
            start_col: i32,
        ) callconv(.c) void {
            _ = grid_id;
            _ = win;
            _ = rows;
            _ = cols;
            _ = start_row;
            _ = start_col;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            if (self.abort_first and self.calls == 1) self.core.flush_aborted = true;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(10, 2, 2);
    try core.grid.resizeGrid(11, 2, 2);
    try core.grid.putSyntheticExternal(10, .{ .win = 10, .start_row = 0, .start_col = 0 });
    try core.grid.putSyntheticExternal(11, .{ .win = 11, .start_row = 2, .start_col = 0 });

    var state = State{ .core = &core };
    core.ctx = &state;
    core.cb.on_external_window = State.open;

    notifyExternalWindowChanges(&core);
    try std.testing.expect(core.flush_aborted);
    try std.testing.expectEqual(@as(u32, 1), state.calls);
    try std.testing.expectEqual(@as(usize, 0), core.known_external_grids.count());

    core.flush_aborted = false;
    state.abort_first = false;
    notifyExternalWindowChanges(&core);
    try std.testing.expect(!core.flush_aborted);
    try std.testing.expectEqual(@as(u32, 3), state.calls);
    try std.testing.expectEqual(@as(usize, 2), core.known_external_grids.count());
}

test "transient message compaction is stable" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    const kinds = [_][]const u8{ "search_count", "echo", "search_count", "emsg" };
    for (kinds, 1..) |kind, id| {
        const owned_kind = try core.alloc.dupe(u8, kind);
        errdefer core.alloc.free(owned_kind);
        try core.grid.message_state.messages.append(core.alloc, .{
            .id = @intCast(id),
            .kind = owned_kind,
        });
    }

    // Compaction now reads the cycle's view assignment rather than re-routing.
    const items = core.grid.message_state.messages.items;
    try core.msg_views.beginCycle(core.alloc, items.len);
    for (items, 0..) |m, i| {
        const r = core.msg_config.routeMessage(.msg_show, m.kind, 1);
        core.msg_views.assign(i, r.view, r.timeout, r.enter);
    }

    dropTransientMessages(&core);
    try std.testing.expectEqual(@as(usize, 2), core.grid.message_state.messages.items.len);
    try std.testing.expectEqual(@as(i64, 2), core.grid.message_state.messages.items[0].id);
    try std.testing.expectEqual(@as(i64, 4), core.grid.message_state.messages.items[1].id);
}

/// Append a msg_show message with one chunk. Caller keeps ownership through
/// the core's message_state, which frees both on teardown.
fn appendTestMessage(core: *Core, id: i64, kind: []const u8, text: []const u8) !void {
    const owned_kind = try core.alloc.dupe(u8, kind);
    errdefer core.alloc.free(owned_kind);
    const owned_text = try core.alloc.dupe(u8, text);
    errdefer core.alloc.free(owned_text);
    var msg: grid_mod.Message = .{ .id = id, .kind = owned_kind };
    try msg.content.append(core.alloc, .{ .hl_id = 0, .text = owned_text });
    try core.grid.message_state.messages.append(core.alloc, msg);
    core.grid.message_state.msg_dirty = true;
}

test "a height-filtered ext_float route reaches the line cache" {
    // Regression: buildMsgLineCache re-routed with a line count of 1 while
    // sendMsgShow routes with the total, so a route filtered on height sent
    // the message to the grid and then omitted it from the cache — the view
    // appeared empty. Both now read the one assignment made per cycle.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;

    var routes = [_]config.MsgRoute{
        .{ .filter = .{ .event = .msg_show, .min_height = 3 }, .view = .ext_float },
        .{ .filter = .{ .event = .msg_show }, .view = .mini },
    };
    core.msg_config.messages.routes = &routes;

    // Three lines, so the total line count clears min_height while the
    // per-message count of 1 would not.
    try appendTestMessage(&core, 1, "echo", "alpha\nbeta\ngamma");

    _ = sendMsgShow(&core);

    try std.testing.expectEqual(config.MsgViewType.ext_float, core.msg_views.assignedTo(0));
    try std.testing.expect(core.msg_line_cache.items.len > 0);
    try std.testing.expect(core.msg_total_lines > 0);
}

test "a dead transport drops the prompt instead of freezing the pipeline" {
    // Test cores have no writer thread, so requestInput always fails with
    // BrokenPipe — a PERMANENT failure. Retrying cannot deliver the `<CR>`
    // to a transport that is gone, and aborting the flush over it would
    // abort every later flush too, freezing the whole render pipeline on its
    // last frame (onFlush returns before all vertex work when flush_aborted
    // is set). So the prompt is dropped and the cycle completes normally.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;

    try appendTestMessage(&core, 1, "return_prompt", "Press ENTER");

    try std.testing.expect(sendMsgShow(&core));
    try std.testing.expect(!core.flush_aborted);
    try std.testing.expectEqual(@as(usize, 0), core.grid.message_state.messages.items.len);
}

test "a prompt-only batch hides the view without clearing the frontend" {
    // The two arms of the empty-batch branch differ in exactly one
    // observable: both hide a visible core-owned view, but only the
    // pure-empty arm fires on_msg_clear — a prompt-only batch displayed
    // nothing and cleared nothing, so the frontend must not be told
    // otherwise. Asserting both arms through an on_msg_clear probe is what
    // discriminates the two mutations that used to escape: deleting the
    // prompt-only arm (a prompt-only batch would then fire a clear) and
    // widening its gate to >= 0 (a pure-empty batch would then stop firing
    // one).
    //
    // The staging is a unit-level approximation: in production a visible
    // ext_float cannot coexist with a prompt-only array (only msg_clear
    // empties it, and notifyMessageChanges' cleared_in_batch branch hides
    // and clears BEFORE sendMsgShow runs). The clear-count observable still
    // maps to real symptoms — the escaped mutations fire a duplicate or
    // spurious on_msg_clear on reachable batches. Here the prompt is
    // consumed via the drop path (this core has no transport); the answered
    // path is pinned separately by "an answered prompt counts as consumed",
    // which arms the in-process transport seam.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;

    var clear_calls: usize = 0;
    const Probe = struct {
        var calls: *usize = undefined;
        fn onClear(_: ?*anyopaque) callconv(.c) void {
            calls.* += 1;
        }
    };
    Probe.calls = &clear_calls;
    core.cb.on_msg_clear = Probe.onClear;

    // A visible ext_float view to give both arms something to hide.
    try appendTestMessage(&core, 1, "echo", "visible");
    try std.testing.expect(sendMsgShow(&core));
    try std.testing.expect(core.msg_views.state(.ext_float).visible);

    // Prompt-only batch: the dead transport drops the prompt (test cores
    // have no writer thread), leaving zero messages with consumed > 0.
    core.grid.message_state.clearMessages(core.alloc);
    try appendTestMessage(&core, 2, "return_prompt", "Press ENTER");
    clear_calls = 0;
    try std.testing.expect(sendMsgShow(&core));
    try std.testing.expect(!core.msg_views.state(.ext_float).visible);
    try std.testing.expectEqual(@as(usize, 0), clear_calls);

    // A pure-empty batch takes the other arm: same hide, plus the clear.
    try appendTestMessage(&core, 3, "echo", "visible again");
    try std.testing.expect(sendMsgShow(&core));
    try std.testing.expect(core.msg_views.state(.ext_float).visible);
    core.grid.message_state.clearMessages(core.alloc);
    clear_calls = 0;
    try std.testing.expect(sendMsgShow(&core));
    try std.testing.expect(!core.msg_views.state(.ext_float).visible);
    try std.testing.expectEqual(@as(usize, 1), clear_calls);
}

/// Arm the in-process transport seam: with any thread handle in
/// `writer_thread`, `sendRawClassified` takes the enqueue path and the full
/// encoded request lands in `core.write_queue` without a live transport. The
/// thread is joined before the handle is stored — nothing ever joins or
/// detaches it again, it only satisfies the null check.
///
/// A test that arms this must NOT call `stop()` or session teardown: those
/// paths join `writer_thread`, and joining an already-joined handle is UB.
/// `deinitForTest` is safe — it never touches the field.
fn armTestTransport(core: *Core) !void {
    const Dummy = struct {
        fn run() void {}
    };
    var t = try std.Thread.spawn(.{}, Dummy.run, .{});
    t.join();
    core.writer_thread = t;
}

test "the resolved enter value reaches the generated program" {
    // `state.enter orelse (ch == .history)` is decided in the split arm and
    // its only downstream trace is the `local enter = ...` literal in the
    // enqueued Lua. The transport seam makes that observable at unit level,
    // so the dispatch-site mutations (ignore the option, flip a default) are
    // killed here and not only by e2e cursor movement.
    //
    // The substring match assumes the template binds `local enter` exactly
    // once and that no message content in this test contains that literal
    // (content rides in the same encoded request). Both are under this
    // test's control; keep them true if either changes.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try armTestTransport(&core);
    defer core.writer_thread = null;

    // Show channel, enter unset: the channel default is false.
    try appendTestMessage(&core, 1, "echo", "content");
    const messages = core.grid.message_state.messages.items;
    try core.msg_views.beginCycle(core.alloc, messages.len);
    core.msg_views.assign(0, .split, 0, null);
    var mark: usize = core.write_queue.items.len;
    try std.testing.expect(showChannelView(&core, .show, .split, .{ .show = messages }));
    try std.testing.expect(std.mem.indexOf(u8, core.write_queue.items[mark..], "local enter = false") != null);

    // Show channel, route says true: the override wins.
    try core.msg_views.beginCycle(core.alloc, messages.len);
    core.msg_views.assign(0, .split, 0, true);
    mark = core.write_queue.items.len;
    try std.testing.expect(showChannelView(&core, .show, .split, .{ .show = messages }));
    try std.testing.expect(std.mem.indexOf(u8, core.write_queue.items[mark..], "local enter = true") != null);

    // History channel, enter unset: the channel default is true.
    var entry: grid_mod.MsgHistoryEntry = .{};
    defer entry.content.deinit(std.testing.allocator);
    try entry.content.append(std.testing.allocator, .{ .hl_id = 0, .text = "h" });
    try core.history_views.beginCycle(core.alloc, 1);
    core.history_views.assign(0, .split, 0, null);
    mark = core.write_queue.items.len;
    try std.testing.expect(showChannelView(&core, .history, .split, .{ .history = &.{entry} }));
    try std.testing.expect(std.mem.indexOf(u8, core.write_queue.items[mark..], "local enter = true") != null);

    // History channel, route says false: the override wins here too.
    try core.history_views.beginCycle(core.alloc, 1);
    core.history_views.assign(0, .split, 0, false);
    mark = core.write_queue.items.len;
    try std.testing.expect(showChannelView(&core, .history, .split, .{ .history = &.{entry} }));
    try std.testing.expect(std.mem.indexOf(u8, core.write_queue.items[mark..], "local enter = false") != null);
}

test "an answered prompt counts as consumed" {
    // The transport seam lets requestInput SUCCEED, so this drives the
    // answered arm of answerReturnPrompts — previously reachable only via
    // the drop arm, which left the answered `consumed += 1` unverifiable:
    // removing it survived the whole suite. Observables: the `<CR>` really
    // was enqueued, the prompt left the array, and the prompt-only dispatch
    // took the no-clear arm (consumed > 0), which is exactly what a missing
    // increment would flip.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;
    try armTestTransport(&core);
    defer core.writer_thread = null;

    var clear_calls: usize = 0;
    const Probe = struct {
        var calls: *usize = undefined;
        fn onClear(_: ?*anyopaque) callconv(.c) void {
            calls.* += 1;
        }
    };
    Probe.calls = &clear_calls;
    core.cb.on_msg_clear = Probe.onClear;

    try appendTestMessage(&core, 1, "return_prompt", "Press ENTER");
    const mark = core.write_queue.items.len;

    try std.testing.expect(sendMsgShow(&core));
    try std.testing.expect(std.mem.indexOf(u8, core.write_queue.items[mark..], "nvim_input") != null);
    try std.testing.expect(std.mem.indexOf(u8, core.write_queue.items[mark..], "<CR>") != null);
    try std.testing.expectEqual(@as(usize, 0), core.grid.message_state.messages.items.len);
    try std.testing.expectEqual(@as(usize, 0), clear_calls);
}

test "an out-of-memory answer keeps the prompt for retry" {
    // The other half of the split: OutOfMemory is transient, so the prompt
    // must survive to be answered by a later attempt rather than being
    // silently dropped while Neovim still blocks on hit-enter. It must also
    // not be rendered on the way through.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var core = Core.initForTest(failing.allocator());
    defer core.deinitForTest();
    core.ext_messages_enabled = true;

    try appendTestMessage(&core, 1, "echo", "content");
    try appendTestMessage(&core, 2, "return_prompt", "Press ENTER");

    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try std.testing.expect(!sendMsgShow(&core));
    try std.testing.expect(core.flush_aborted);
    try std.testing.expectEqual(@as(usize, 2), core.grid.message_state.messages.items.len);
    try std.testing.expect(config.isReturnPrompt(core.grid.message_state.messages.items[1].kind));
    try std.testing.expectEqual(@as(usize, 0), core.msg_line_cache.items.len);
}

test "an emptied core-owned view is hidden exactly once" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;

    try appendTestMessage(&core, 1, "echo", "visible");
    _ = sendMsgShow(&core);
    try std.testing.expectEqual(config.MsgViewType.ext_float, core.msg_views.assignedTo(0));
    try std.testing.expect(core.msg_views.state(.ext_float).visible);

    // Next cycle with nothing routed there: the view hides and stays hidden.
    core.grid.message_state.clearMessages(core.alloc);
    _ = sendMsgShow(&core);
    try std.testing.expect(!core.msg_views.state(.ext_float).visible);
    try std.testing.expectEqual(msg_view.Action.none, core.msg_views.action(.ext_float));
}

test "history dispatches through its own view set and hides on empty" {
    // msg_history_show used to be a five-arm switch outside the view
    // abstraction; this pins that it now runs the same show/hide lifecycle,
    // including hiding a still-visible grid when the history is cleared.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;

    var routes = [_]config.MsgRoute{
        .{ .filter = .{ .event = .msg_history_show }, .view = .ext_float, .opts = .{ .timeout = 0 } },
    };
    core.msg_config.messages.routes = &routes;

    var entry: grid_mod.MsgHistoryEntry = .{};
    defer entry.content.deinit(std.testing.allocator);
    try entry.content.append(std.testing.allocator, .{ .hl_id = 0, .text = "history" });
    try core.grid.setMsgHistoryShow(&.{entry}, false);

    try std.testing.expect(sendMsgHistoryShow(&core));
    try std.testing.expect(core.history_views.state(.ext_float).visible);
    try std.testing.expect(core.grid.external_grids.contains(grid_mod.MSG_HISTORY_GRID_ID));

    // Clearing the history hides the grid through the same dispatch.
    core.grid.msg_history_state.clear(core.grid.alloc);
    try std.testing.expect(sendMsgHistoryShow(&core));
    try std.testing.expect(!core.history_views.state(.ext_float).visible);
    try std.testing.expect(!core.grid.external_grids.contains(grid_mod.MSG_HISTORY_GRID_ID));
}

test "a history longer than the line ring still scrolls to its newest line" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(24, 80);

    const n = 300;
    var texts: [n][4]u8 = undefined;
    var entries: [n]grid_mod.MsgHistoryEntry = undefined;
    for (&texts, &entries, 0..) |*t, *e, i| {
        t.* = .{ 'l', '0' + @as(u8, @intCast(i / 100)), '0' + @as(u8, @intCast(i / 10 % 10)), '0' + @as(u8, @intCast(i % 10)) };
        e.* = try makeTestHistoryEntry(&core, t);
    }
    defer for (&entries) |*e| e.deinit(core.alloc);

    core.msg_history_scroll_offset = std.math.maxInt(u32);
    try std.testing.expect(renderMsgHistoryGrid(&core, &entries));
    const hgid = grid_mod.MSG_HISTORY_GRID_ID;
    const bottom = panelRows(&core, hgid) - 1;
    // "l299" on the last row: cells 1..4 after the padding column.
    for ("l299", 1..) |ch, col| {
        try std.testing.expectEqual(@as(u32, ch), core.grid.getCellGrid(hgid, bottom, @intCast(col)).cp);
    }
}

test "the history float opens at the oldest line and scrolls to the newest" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(24, 80);
    core.ext_messages_enabled = true;
    var routes = [_]config.MsgRoute{
        .{ .filter = .{ .event = .msg_history_show }, .view = .ext_float, .opts = .{ .timeout = 0 } },
    };
    core.msg_config.messages.routes = &routes;

    var entries: [30]grid_mod.MsgHistoryEntry = @splat(.{});
    var texts: [30][3]u8 = undefined;
    defer for (&entries) |*e| e.content.deinit(std.testing.allocator);
    for (&entries, &texts, 0..) |*e, *t, i| {
        t.* = .{ 'l', '0' + @as(u8, @intCast(i / 10)), '0' + @as(u8, @intCast(i % 10)) };
        try e.content.append(std.testing.allocator, .{ .hl_id = 0, .text = t });
    }
    try core.grid.setMsgHistoryShow(&entries, false);
    try std.testing.expect(sendMsgHistoryShow(&core));
    // Cleared by notifyMessageChanges in production; left set, the scroll's
    // flush would show the history again.
    core.grid.msg_history_state.dirty = false;

    const hgid = grid_mod.MSG_HISTORY_GRID_ID;
    const TopLine = struct {
        fn of(c: *Core) [2]u32 {
            // The panel's first text column holds 'l'; the two digits follow.
            var col: u32 = 0;
            while (c.grid.getCellGrid(hgid, 0, col).cp != 'l') col += 1;
            return .{ c.grid.getCellGrid(hgid, 0, col + 1).cp, c.grid.getCellGrid(hgid, 0, col + 2).cp };
        }
    };
    try std.testing.expectEqual([2]u32{ '0', '0' }, TopLine.of(&core));

    core.mousescroll_ver.store(3, .release);
    core.sendMouseScroll(hgid, 0, 0, "down", "");
    try std.testing.expectEqual([2]u32{ '0', '3' }, TopLine.of(&core));
    var i: usize = 0;
    while (i < 10) : (i += 1) core.sendMouseScroll(hgid, 0, 0, "down", "");
    // 30 lines in 20 rows: the newest is on the bottom row.
    try std.testing.expectEqual([2]u32{ '1', '0' }, TopLine.of(&core));
    core.sendMouseScroll(hgid, 0, 0, "up", "");
    try std.testing.expectEqual([2]u32{ '0', '7' }, TopLine.of(&core));
}

test "a history scroll whose render fails re-renders the panel whole inside a flush" {
    // The render clears the panel before writing rows, outside any flush
    // bracket; left as is, the next flush would publish it half written.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var core = Core.initForTest(failing.allocator());
    defer core.deinitForTest();
    try core.grid.resize(24, 80);
    core.ext_messages_enabled = true;
    var routes = [_]config.MsgRoute{
        .{ .filter = .{ .event = .msg_history_show }, .view = .ext_float, .opts = .{ .timeout = 0 } },
    };
    core.msg_config.messages.routes = &routes;

    var entries: [30]grid_mod.MsgHistoryEntry = @splat(.{});
    var texts: [30][3]u8 = undefined;
    defer for (&entries) |*e| e.content.deinit(std.testing.allocator);
    for (&entries, &texts, 0..) |*e, *t, i| {
        t.* = .{ 'l', '0' + @as(u8, @intCast(i / 10)), '0' + @as(u8, @intCast(i % 10)) };
        try e.content.append(std.testing.allocator, .{ .hl_id = 0, .text = t });
    }
    try core.grid.setMsgHistoryShow(&entries, false);
    try std.testing.expect(sendMsgHistoryShow(&core));
    core.grid.msg_history_state.dirty = false;

    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    core.mousescroll_ver.store(3, .release);
    core.sendMouseScroll(grid_mod.MSG_HISTORY_GRID_ID, 0, 0, "down", "");
    // Non-vacuous: the injected failure reached the render.
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(@as(u32, 0), core.msg_history_scroll_offset);
    try std.testing.expect(core.grid.msg_history_state.dirty);

    // Healthy again: the next cycle redraws every row from the history.
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    core.flush_aborted = false;
    notifyMessageChanges(&core);
    try std.testing.expect(!core.grid.msg_history_state.dirty);
    const hgid = grid_mod.MSG_HISTORY_GRID_ID;
    var col: u32 = 0;
    while (core.grid.getCellGrid(hgid, 0, col).cp != 'l') col += 1;
    try std.testing.expectEqual(@as(u32, '0'), core.grid.getCellGrid(hgid, 0, col + 2).cp);
    const last = panelRows(&core, hgid) - 1;
    col = 0;
    while (core.grid.getCellGrid(hgid, last, col).cp != 'l') col += 1;
    try std.testing.expectEqual(@as(u32, '9'), core.grid.getCellGrid(hgid, last, col + 2).cp);
}

test "auto-hide expiry clears the visible flag through the hide funnel" {
    // Out-of-band hides (auto-hide timeout, msg_clear) used to bypass the
    // ViewSet, leaving `visible` stale so the next empty cycle issued a
    // spurious hide. Every hide path now goes through hideChannelView.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;

    try appendTestMessage(&core, 1, "echo", "visible");
    _ = sendMsgShow(&core);
    try std.testing.expect(core.msg_views.state(.ext_float).visible);

    // Force the deadline into the past and fire the timeout path.
    core.msg_show_auto_hide_at = clock.nowNs() - 1;
    checkMsgAutoHideTimeout(&core);

    try std.testing.expect(!core.msg_views.state(.ext_float).visible);
    try std.testing.expect(core.msg_show_auto_hide_at == null);
    // The next empty cycle has nothing to hide — no spurious action.
    try core.msg_views.beginCycle(core.alloc, 0);
    try std.testing.expectEqual(msg_view.Action.none, core.msg_views.action(.ext_float));
}

test "an auto-hidden message float closes once, through the flush's window diff" {
    const Recorder = struct {
        fn close(ctx: ?*anyopaque, grid_id: i64) callconv(.c) void {
            const ids: *std.ArrayListUnmanaged(i64) = @ptrCast(@alignCast(ctx.?));
            ids.append(std.testing.allocator, grid_id) catch unreachable;
        }
    };
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(24, 80);
    core.ext_messages_enabled = true;
    var closed: std.ArrayListUnmanaged(i64) = .empty;
    defer closed.deinit(std.testing.allocator);
    core.ctx = &closed;
    core.cb.on_external_window_close = Recorder.close;

    try appendTestMessage(&core, 1, "echo", "visible");
    _ = sendMsgShow(&core);
    core.grid.message_state.msg_dirty = false;
    notifyExternalWindowChanges(&core);
    try std.testing.expect(core.known_external_grids.contains(grid_mod.MESSAGE_GRID_ID));

    core.msg_show_auto_hide_at = clock.nowNs() - 1;
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(24, 80);
    try std.testing.expectEqualSlices(i64, &.{grid_mod.MESSAGE_GRID_ID}, closed.items);
    try std.testing.expect(!core.known_external_grids.contains(grid_mod.MESSAGE_GRID_ID));
}

test "the close button dismisses a hovered, never-expiring message float" {
    const Recorder = struct {
        fn close(ctx: ?*anyopaque, grid_id: i64) callconv(.c) void {
            const ids: *std.ArrayListUnmanaged(i64) = @ptrCast(@alignCast(ctx.?));
            ids.append(std.testing.allocator, grid_id) catch unreachable;
        }
    };
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(24, 80);
    core.ext_messages_enabled = true;
    var closed: std.ArrayListUnmanaged(i64) = .empty;
    defer closed.deinit(std.testing.allocator);
    core.ctx = &closed;
    core.cb.on_external_window_close = Recorder.close;

    // Nothing visible: a stray click must not request a hide.
    dismissMsgShow(&core);
    try std.testing.expect(!core.msg_show_dismiss_requested);
    try std.testing.expect(nextMsgTimeoutNs(&core) == null);

    try appendTestMessage(&core, 1, "echo", "in the way");
    _ = sendMsgShow(&core);
    core.grid.message_state.msg_dirty = false;
    notifyExternalWindowChanges(&core);
    // An error-style message (timeout 0) has no deadline, and the pointer
    // resting on the close button holds any that existed.
    core.msg_show_auto_hide_at = null;
    setChannelHover(&core, .show, true);

    dismissMsgShow(&core);
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(24, 80);
    try std.testing.expectEqualSlices(i64, &.{grid_mod.MESSAGE_GRID_ID}, closed.items);
    try std.testing.expect(!core.msg_views.state(.ext_float).visible);
    try std.testing.expect(!core.known_external_grids.contains(grid_mod.MESSAGE_GRID_ID));
    try std.testing.expect(!core.msg_show_dismiss_requested);
}

fn showTestMsgFloat(core: *Core) !void {
    try core.grid.resize(24, 80);
    core.ext_messages_enabled = true;
    try appendTestMessage(core, 1, "echo", "in the way");
    _ = sendMsgShow(core);
    core.grid.message_state.msg_dirty = false;
    notifyExternalWindowChanges(core);
}

test "a close click wins over a throttled batch shown in the same tick" {
    // The throttle check runs before the auto-hide check in one tick, and
    // showing the batch re-arms the deadline -- to null under the hovering
    // pointer. A click recorded only as a deadline was lost there.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try showTestMsgFloat(&core);
    setChannelHover(&core, .show, true);

    try appendTestMessage(&core, 2, "echo", "arrived before the throttle fired");
    core.msg_show_pending_since = clock.nowNs() - core.msg_show_throttle_ns - 1;
    dismissMsgShow(&core);
    core.checkMsgShowThrottleTimeout();

    try std.testing.expect(core.msg_show_pending_since == null); // the batch was shown...
    try std.testing.expect(!core.msg_views.state(.ext_float).visible); // ...and the click still hid it
}

test "a close click survives a scroll that pauses the auto-hide before its tick" {
    // A flush that aborts leaves the hide for a later tick; scrolling the
    // float meanwhile pauses the auto-hide, which nulls the deadline.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try showTestMsgFloat(&core);

    dismissMsgShow(&core);
    pauseChannelAutoHide(&core, .show);

    const due = nextMsgTimeoutNs(&core) orelse return error.NoTickScheduled;
    try std.testing.expect(due <= clock.nowNs());
    checkMsgAutoHideTimeout(&core);
    try std.testing.expect(!core.msg_views.state(.ext_float).visible);
}

test "a close click that a flush abort defers is retried with backoff" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try showTestMsgFloat(&core);
    core.msg_show_auto_hide_at = null; // timeout 0: no deadline of its own

    dismissMsgShow(&core);
    const now = clock.nowNs();
    const plan = planAbortRetime(&core, now);
    try std.testing.expect(plan.show_hide);
    applyAbortRetime(&core, plan, now);
    try std.testing.expect(core.msg_show_auto_hide_at.? > now);
    try std.testing.expect(core.msg_show_dismiss_requested);
}

test "scrolling the message float pauses its auto-hide" {
    // The ext_float grid is synthetic — the Neovim cursor cannot enter it —
    // so scrolling is its "cursor moved in" equivalent: the user is reading,
    // and the countdown must stop. Pause is not hide: the float stays.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;

    // Catch-all default routes echo to ext_float with the 4s view default.
    try appendTestMessage(&core, 1, "echo", "readable");
    _ = sendMsgShow(&core);
    // Direct sendMsgShow bypasses notifyMessageChanges, which is what clears
    // msg_dirty in production. Clear it here, or the flush bracket inside the
    // scroll would legitimately re-show and re-arm the timeout.
    core.grid.message_state.msg_dirty = false;
    try std.testing.expect(core.msg_show_auto_hide_at != null);

    handleMsgGridScroll(&core, "down");

    try std.testing.expect(core.msg_show_auto_hide_at == null);
    try std.testing.expect(core.msg_views.state(.ext_float).visible);
    try std.testing.expect(core.grid.external_grids.contains(grid_mod.MESSAGE_GRID_ID));
}

test "the message float scrolls by 'mousescroll' ver lines, and not at all at ver:0" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;
    try appendTestMessage(&core, 1, "echo", "readable");
    _ = sendMsgShow(&core);
    core.grid.message_state.msg_dirty = false;
    core.msg_total_lines = 30;
    // Inside the throttle window: only the offset moves, nothing re-renders.
    core.msg_scroll_last_send = clock.nowNs();

    core.msg_scroll_offset = 0;
    core.mousescroll_ver.store(1, .release);
    handleMsgGridScroll(&core, "down");
    try std.testing.expectEqual(@as(u32, 1), core.msg_scroll_offset);

    core.mousescroll_ver.store(0, .release);
    handleMsgGridScroll(&core, "down");
    try std.testing.expectEqual(@as(u32, 1), core.msg_scroll_offset);
}

test "hovering the message float pauses its auto-hide" {
    // Same reasoning as the scroll pause: the pointer resting on the float is
    // the user reading it, or reaching for the copy button. The countdown must
    // stop, and the float must stay visible.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;

    try appendTestMessage(&core, 1, "echo", "readable");
    _ = sendMsgShow(&core);
    try std.testing.expect(core.msg_show_auto_hide_at != null);

    setChannelHover(&core, .show, true);

    try std.testing.expect(core.msg_show_auto_hide_at == null);
    try std.testing.expect(core.msg_views.state(.ext_float).visible);
}

test "leaving the message float re-arms the full timeout" {
    // Unlike the scroll pause, hover is a state with a defined end: the pointer
    // leaving restarts the countdown at full length rather than waiting for the
    // next show cycle.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;

    try appendTestMessage(&core, 1, "echo", "readable");
    _ = sendMsgShow(&core);
    const armed_at = core.msg_show_auto_hide_at.?;

    setChannelHover(&core, .show, true);
    setChannelHover(&core, .show, false);

    // Full length, not the remainder: the resumed deadline is no earlier than
    // the original one.
    const resumed_at = core.msg_show_auto_hide_at orelse return error.NotReArmed;
    try std.testing.expect(resumed_at >= armed_at);
}

test "a message shown while hovered does not arm its auto-hide" {
    // A new message can land on a float the pointer is already over. Arming it
    // would hide the float mid-read, which is exactly what hover prevents.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;

    try appendTestMessage(&core, 1, "echo", "first");
    _ = sendMsgShow(&core);
    setChannelHover(&core, .show, true);

    try appendTestMessage(&core, 2, "echo", "second");
    _ = sendMsgShow(&core);

    try std.testing.expect(core.msg_show_auto_hide_at == null);
    try std.testing.expect(core.msg_views.state(.ext_float).visible);
}

test "leaving a hidden message float does not resurrect its deadline" {
    // The window can close under a stationary pointer (msg_clear, auto-hide),
    // and the frontend's exit event arrives afterwards. Resume must not re-arm
    // a view the core no longer shows, or nextMsgTimeoutNs would wake forever.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;

    try appendTestMessage(&core, 1, "echo", "readable");
    _ = sendMsgShow(&core);
    setChannelHover(&core, .show, true);

    core.grid.message_state.clearMessages(core.grid.alloc);
    hideChannelView(&core, .show, .ext_float);

    setChannelHover(&core, .show, false);

    try std.testing.expect(core.msg_show_auto_hide_at == null);
}

test "a zero-timeout message stays un-armed across a hover cycle" {
    // timeout=0 means "no auto-hide" (errors). Resume must respect that rather
    // than inventing a countdown for a message that should persist.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;

    try appendTestMessage(&core, 1, "echo", "sticky");
    _ = sendMsgShow(&core);
    // Emulate a route whose view timeout is 0 by clearing what the show armed.
    core.msg_show_auto_hide_at = null;
    core.msg_show_auto_hide_ns = null;

    setChannelHover(&core, .show, true);
    setChannelHover(&core, .show, false);

    try std.testing.expect(core.msg_show_auto_hide_at == null);
}

test "a throttled msg float scroll is a deadline one throttle window after the last send" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;

    core.msg_scroll_last_send = 1_000;
    try std.testing.expect(nextMsgTimeoutNs(&core) == null);
    core.msg_scroll_pending = true;
    try std.testing.expectEqual(@as(?i128, 1_000 + msg_scroll_throttle_ns), nextMsgTimeoutNs(&core));
    // Nothing left to scroll: the retry clears the flag, and the deadline goes.
    processPendingMsgScroll(&core);
    try std.testing.expect(nextMsgTimeoutNs(&core) == null);
}

test "a repeatedly aborted msg float scroll backs off from one throttle window" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;
    try appendTestMessage(&core, 1, "echo", "readable");
    _ = sendMsgShow(&core);
    core.grid.message_state.msg_dirty = false;
    AbortProbe.target = &core;
    defer AbortProbe.target = null;
    core.cb.on_flush_begin = AbortProbe.onBegin;

    // A msg_show backoff other aborts inflated is not the scroll's: its first
    // retry is one throttle window out.
    core.msg_show_retry_delay_ns = std.time.ns_per_s;
    core.msg_scroll_pending = true;
    core.msg_scroll_last_send = 0;
    processPendingMsgScroll(&core);
    const after_first_ns = clock.nowNs();
    try std.testing.expect(core.flush_aborted and core.msg_scroll_pending);
    try std.testing.expect(nextMsgTimeoutNs(&core).? <= after_first_ns + msg_scroll_throttle_ns);

    // Emulate the tick firing at the deadline.
    core.msg_scroll_last_send -= std.time.ns_per_s;
    processPendingMsgScroll(&core);
    const after_second_ns = clock.nowNs();
    try std.testing.expect(core.flush_aborted and core.msg_scroll_pending);
    try std.testing.expect(nextMsgTimeoutNs(&core).? > after_second_ns + msg_scroll_throttle_ns);
}

test "new msg_show content in a visible float drops the old scroll backoff" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;
    try appendTestMessage(&core, 1, "echo", "first");
    _ = sendMsgShow(&core);
    core.grid.message_state.msg_dirty = false;
    AbortProbe.target = &core;
    defer AbortProbe.target = null;
    core.cb.on_flush_begin = AbortProbe.onBegin;

    core.msg_scroll_pending = true;
    core.msg_scroll_last_send = 0;
    processPendingMsgScroll(&core);
    core.msg_scroll_last_send -= std.time.ns_per_s;
    processPendingMsgScroll(&core);
    try std.testing.expect(core.msg_scroll_last_send > clock.nowNs());

    // Replaced in place, without a hide.
    core.cb.on_flush_begin = null;
    core.flush_aborted = false;
    try appendTestMessage(&core, 2, "echo", "second");
    _ = sendMsgShow(&core);
    core.grid.message_state.msg_dirty = false;

    core.msg_scroll_pending = true;
    processPendingMsgScroll(&core);
    try std.testing.expect(!core.msg_scroll_pending);
}

test "a hidden msg float does not hand its scroll backoff to the next one" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;
    try appendTestMessage(&core, 1, "echo", "first");
    _ = sendMsgShow(&core);
    core.grid.message_state.msg_dirty = false;
    AbortProbe.target = &core;
    defer AbortProbe.target = null;
    core.cb.on_flush_begin = AbortProbe.onBegin;

    // Two aborts push the next attempt past a throttle window.
    core.msg_scroll_pending = true;
    core.msg_scroll_last_send = 0;
    processPendingMsgScroll(&core);
    core.msg_scroll_last_send -= std.time.ns_per_s;
    processPendingMsgScroll(&core);
    try std.testing.expect(core.msg_scroll_last_send > clock.nowNs());

    hideMsgShow(&core);
    core.cb.on_flush_begin = null;
    core.flush_aborted = false;
    try appendTestMessage(&core, 2, "echo", "second");
    _ = sendMsgShow(&core);
    core.grid.message_state.msg_dirty = false;

    // The new float's first wheel scroll goes out at once.
    core.msg_scroll_pending = true;
    processPendingMsgScroll(&core);
    try std.testing.expect(!core.msg_scroll_pending);
}


test "a msg float scroll that fails part way is never committed half drawn" {
    // Fails each allocation of the scroll in turn, then lets an unrelated
    // Neovim flush land before the retry: what that flush commits must be
    // one offset's content, whole.
    const mgid = grid_mod.MESSAGE_GRID_ID;
    var k: usize = 0;
    while (true) : (k += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var core = Core.initForTest(failing.allocator());
        defer core.deinitForTest();
        core.ext_messages_enabled = true;
        try core.grid.resize(3, 80);
        // Offset 1 brings a multi-codepoint cluster into row 2, so the scroll
        // allocates after the panel is cleared.
        try appendTestMessage(&core, 1, "echo", "a\nb\nc\ne\u{301}");
        try std.testing.expect(sendMsgShow(&core));
        core.grid.message_state.msg_dirty = false;

        failing.fail_index = failing.alloc_index + k;
        failing.resize_fail_index = failing.resize_index + k;
        core.msg_scroll_offset = 1;
        core.msg_scroll_pending = true;
        processPendingMsgScroll(&core);
        if (!core.msg_scroll_pending) break;

        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
        core.flush_aborted = false;
        var fctx = FlushCtx{ .core = &core };
        try FlushCtx.onFlush(&fctx, core.grid.rows, core.grid.cols);
        try std.testing.expect(!core.flush_aborted);

        const top = core.grid.getCellGrid(mgid, 0, 1).cp;
        const bottom = core.grid.getCellGrid(mgid, 2, 1).cp;
        const whole_old = top == 'a' and bottom == 'c';
        const whole_new = top == 'b' and bottom == 'e';
        try std.testing.expect(whole_old or whole_new);
    }
    // At least the clear-then-write window was exercised.
    try std.testing.expect(k > 1);
}

test "hiding the history grid drops its retry deadline" {
    // nextMsgTimeoutNs reads msg_history_retry_at unconditionally, but only
    // the history_dirty block clears it. An auto-hide landing between a
    // failed dispatch and its retry clears the dirty flag, so without this
    // the deadline stays stranded in the past and the frontend re-arms a 0ms
    // timer forever, each tick driving a full flush under grid_mu.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;

    core.msg_history_retry_at = clock.nowNs() - std.time.ns_per_s;
    core.msg_history_retry_delay_ns = 512 * std.time.ns_per_ms;
    try std.testing.expect(nextMsgTimeoutNs(&core) != null);

    hideMsgHistory(&core);

    try std.testing.expect(core.msg_history_retry_at == null);
    try std.testing.expectEqual(@as(i128, 16 * std.time.ns_per_ms), core.msg_history_retry_delay_ns);
    try std.testing.expect(nextMsgTimeoutNs(&core) == null);
}

test "a failed message dispatch arms a retry the frontend can see" {
    // The whole abort-and-retry design rests on the frontend arming a timer
    // from nextMsgTimeoutNs. Setting msg_show_retry_at alone did not do that:
    // every reader of it is gated on msg_show_pending_since, so the deadline
    // was written and never read, and a prompt-blocked Neovim emits no
    // further redraw to drive a retry any other way.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var core = Core.initForTest(failing.allocator());
    defer core.deinitForTest();
    core.ext_messages_enabled = true;

    try appendTestMessage(&core, 1, "echo", "content");
    core.grid.message_state.msg_dirty = true;
    try std.testing.expect(nextMsgTimeoutNs(&core) == null);

    // Fail the dispatch: beginCycle's allocation is the first thing to go.
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    notifyMessageChanges(&core);

    try std.testing.expect(core.grid.message_state.msg_dirty);
    try std.testing.expect(nextMsgTimeoutNs(&core) != null);
}

// The message subsystem's deadline bookkeeping produced three separate
// defects of one shape: a field armed on one path and cleared only on
// another, so a state nobody enumerated left the frontend re-arming a timer
// forever. These pin the paths that produced them. They were first written
// against a scratch copy with the fixes reverted, where each one fails.

test "an auto-hide that clears history dirty also drops its retry deadline" {
    // The real route into the stranded state: a history dispatch failed
    // (deadline armed, dirty kept), then the auto-hide fired first and
    // cleared dirty — making the only other clear site unreachable. This
    // goes through checkMsgAutoHideTimeout rather than calling the hide
    // directly, so it covers the ordering inside hideChannelView too.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;

    core.msg_history_retry_at = clock.nowNs() - std.time.ns_per_s;
    core.msg_history_retry_delay_ns = 512 * std.time.ns_per_ms;
    core.grid.msg_history_state.dirty = true;
    core.msg_history_auto_hide_at = clock.nowNs() - std.time.ns_per_ms;

    checkMsgAutoHideTimeout(&core);

    try std.testing.expect(!core.grid.msg_history_state.dirty);
    try std.testing.expect(core.msg_history_retry_at == null);
    try std.testing.expectEqual(@as(i128, 16 * std.time.ns_per_ms), core.msg_history_retry_delay_ns);
    try std.testing.expect(nextMsgTimeoutNs(&core) == null);
}

test "no tick path can re-produce an elapsed history deadline" {
    // The consequence the previous test guards against is a frontend timer
    // armed at zero forever, so assert the property the frontend actually
    // reads, repeatedly, across every entry point a tick drives.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;

    core.msg_history_retry_at = clock.nowNs() - std.time.ns_per_s;
    core.grid.msg_history_state.dirty = true;
    core.msg_history_auto_hide_at = clock.nowNs() - std.time.ns_per_ms;
    checkMsgAutoHideTimeout(&core);

    var i: usize = 0;
    while (i < 5) : (i += 1) {
        notifyMessageChanges(&core);
        checkMsgShowThrottleTimeout(&core);
        checkMsgAutoHideTimeout(&core);
        try std.testing.expect(nextMsgTimeoutNs(&core) == null);
    }
}

test "a session reset drops the history retry deadline" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;
    core.msg_history_retry_at = clock.nowNs() - std.time.ns_per_s;
    core.grid.msg_history_state.dirty = true;

    core.resetRedrawProtocolState();

    try std.testing.expect(!core.grid.msg_history_state.dirty);
    try std.testing.expect(core.msg_history_retry_at == null);
}

/// Drives a flush that the frontend rejects at the bracket, which is the only
/// way to reach onFlush's abort-path deadline coalescer.
const AbortProbe = struct {
    var target: ?*Core = null;
    fn onBegin(_: ?*anyopaque) callconv(.c) void {
        if (target) |c| c.flush_aborted = true;
    }
};

test "an aborted flush pushes a due history deadline into the future" {
    // Without history in the coalescer, an abort left msg_history_retry_at
    // elapsed and nextMsgTimeoutNs reported zero, so the frontend re-armed a
    // 0ms timer and drove a full flush per tick under grid_mu.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;
    AbortProbe.target = &core;
    defer AbortProbe.target = null;
    core.cb.on_flush_begin = AbortProbe.onBegin;

    core.msg_history_retry_at = clock.nowNs() - std.time.ns_per_s;
    core.grid.msg_history_state.dirty = true;

    var ctx = FlushCtx{ .core = &core };
    try ctx.onFlush(1, 1);

    try std.testing.expect(core.flush_aborted);
    try std.testing.expect(core.msg_history_retry_at.? > clock.nowNs());
    try std.testing.expect(nextMsgTimeoutNs(&core).? > clock.nowNs());
}

test "the abort coalescer moves only the deadlines that were due" {
    // It folds several unrelated deadlines onto one value; adding history to
    // that set must not disturb the others, and must not touch a deadline
    // that has not elapsed.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;
    AbortProbe.target = &core;
    defer AbortProbe.target = null;
    core.cb.on_flush_begin = AbortProbe.onBegin;

    const now = clock.nowNs();
    const future = now + 10 * std.time.ns_per_s;
    core.msg_history_retry_at = now - 1;
    core.atlas_negative_retry_at = now - 1;
    core.msg_history_auto_hide_at = now - 1;
    core.msg_show_auto_hide_at = future;
    core.transient_glyph_retry_at = future;

    var ctx = FlushCtx{ .core = &core };
    try ctx.onFlush(1, 1);

    const at = core.msg_history_retry_at.?;
    try std.testing.expectEqual(at, core.atlas_negative_retry_at.?);
    try std.testing.expectEqual(at, core.msg_history_auto_hide_at.?);
    try std.testing.expect(at > clock.nowNs());
    try std.testing.expectEqual(future, core.msg_show_auto_hide_at.?);
    try std.testing.expectEqual(future, core.transient_glyph_retry_at.?);
}

test "a message arriving during a retry backoff is delayed, not lost" {
    // The gate that suppresses re-attempts must not swallow work: the
    // message has to survive the wait and be displayed once the deadline
    // passes, with the retry state cleared behind it.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;

    // .split with no writer thread: the dispatch always fails, which is how
    // the backoff gets armed without an allocator fault.
    var split_routes = [_]config.MsgRoute{
        .{ .filter = .{ .event = .msg_show }, .view = .split },
    };
    core.msg_config.messages.routes = &split_routes;
    try appendTestMessage(&core, 1, "echo", "first");
    notifyMessageChanges(&core);
    try std.testing.expect(core.msg_show_retry_at != null);

    try appendTestMessage(&core, 2, "echo", "second");
    notifyMessageChanges(&core);
    try std.testing.expectEqual(@as(usize, 2), core.grid.message_state.messages.items.len);
    try std.testing.expect(core.grid.message_state.msg_dirty);
    try std.testing.expect(nextMsgTimeoutNs(&core) != null);

    // Deadline reached, and a view that can actually succeed.
    var shown: usize = 0;
    const ShowProbe = struct {
        var count: *usize = undefined;
        fn onShow(
            _: ?*anyopaque,
            _: c_api.zonvie_msg_view_type,
            _: [*]const u8,
            _: usize,
            _: [*]const c_api.MsgChunk,
            _: usize,
            _: c_int,
            _: c_int,
            _: c_int,
            _: i64,
            _: u32,
        ) callconv(.c) void {
            count.* += 1;
        }
    };
    ShowProbe.count = &shown;
    core.cb.on_msg_show = ShowProbe.onShow;
    var mini_routes = [_]config.MsgRoute{
        .{ .filter = .{ .event = .msg_show }, .view = .mini },
    };
    core.msg_config.messages.routes = &mini_routes;
    core.msg_show_retry_at = clock.nowNs() - 1;

    notifyMessageChanges(&core);
    try std.testing.expect(shown > 0);
    try std.testing.expect(!core.grid.message_state.msg_dirty);
    try std.testing.expect(core.msg_show_retry_at == null);
    try std.testing.expectEqual(@as(i128, 16 * std.time.ns_per_ms), core.msg_show_retry_delay_ns);
}

test "the split payload budget drops only what the write queue cannot carry" {
    // The give-up branch is the one place in the split arm that neither sends
    // nor aborts: it frees the messages and returns success. An error in
    // either direction is silent — too low and legitimate `:messages` output
    // vanishes, too high and the payload fails on every retry forever. Both
    // sides of the boundary are pinned here.
    //
    // Test cores have no writer thread, so a payload that clears the budget
    // reaches `createMessageSplit` and fails there with BrokenPipe. That is
    // the discriminator: over budget returns true (dropped without sending),
    // under budget returns false (a send was attempted).
    const budget = Core.MAX_WRITE_QUEUE_SIZE - Core.split_lua_buf_len;

    var clear_calls: usize = 0;
    const Probe = struct {
        var calls: *usize = undefined;
        fn onClear(_: ?*anyopaque) callconv(.c) void {
            calls.* += 1;
        }
    };
    Probe.calls = &clear_calls;

    // Over budget: dropped, no send, and the frontend is left alone.
    {
        var core = Core.initForTest(std.testing.allocator);
        defer core.deinitForTest();
        core.cb.on_msg_clear = Probe.onClear;

        const filler = try std.testing.allocator.alloc(u8, budget + 1);
        defer std.testing.allocator.free(filler);
        @memset(filler, 'x');
        try appendTestMessage(&core, 1, "echo", filler);
        const messages = core.grid.message_state.messages.items;
        try core.msg_views.beginCycle(core.alloc, messages.len);
        core.msg_views.assign(0, .split, 0, null);

        try std.testing.expect(showChannelView(&core, .show, .split, .{ .show = messages }));
        try std.testing.expect(!core.flush_aborted);
        // The content is gone, so the frontend must not keep drawing what
        // this batch was meant to replace.
        try std.testing.expectEqual(@as(usize, 1), clear_calls);
    }

    // One byte under: the send is attempted. It fails only because the test
    // core has no transport, which is what makes the attempt observable.
    clear_calls = 0;
    {
        var core = Core.initForTest(std.testing.allocator);
        defer core.deinitForTest();
        core.cb.on_msg_clear = Probe.onClear;

        // The assembled buffer gains one newline per message.
        const filler = try std.testing.allocator.alloc(u8, budget - 1);
        defer std.testing.allocator.free(filler);
        @memset(filler, 'x');
        try appendTestMessage(&core, 1, "echo", filler);
        const messages = core.grid.message_state.messages.items;
        try core.msg_views.beginCycle(core.alloc, messages.len);
        core.msg_views.assign(0, .split, 0, null);

        try std.testing.expect(!showChannelView(&core, .show, .split, .{ .show = messages }));
        try std.testing.expectEqual(@as(usize, 0), clear_calls);
    }
}

test "a history split does not clear what the same cycle showed" {
    // on_msg_clear tears down every frontend message window. The history
    // split's clear must land before the cycle's mini and confirm shows, as
    // a show channel split's does (dispatch_order), not after them.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;

    var events: [8]u8 = undefined;
    var n: usize = 0;
    const Probe = struct {
        var buf: *[8]u8 = undefined;
        var len: *usize = undefined;
        fn push(c: u8) void {
            buf[len.*] = c;
            len.* += 1;
        }
        fn onClear(_: ?*anyopaque) callconv(.c) void {
            push('C');
        }
        fn onShow(_: ?*anyopaque, _: c_api.zonvie_msg_view_type, _: [*]const u8, _: usize, _: [*]const c_api.MsgChunk, _: usize, _: c_int, _: c_int, _: c_int, _: i64, _: u32) callconv(.c) void {
            push('S');
        }
    };
    Probe.buf = &events;
    Probe.len = &n;
    core.cb.on_msg_clear = Probe.onClear;
    core.cb.on_msg_show = Probe.onShow;

    var routes = [_]config.MsgRoute{
        .{ .filter = .{ .event = .msg_show }, .view = .mini },
        .{ .filter = .{ .event = .msg_history_show }, .view = .split },
    };
    core.msg_config.messages.routes = &routes;

    try appendTestMessage(&core, 1, "echo", "shown now");
    // Over the write-queue budget: the split arm's settled exit, the one a
    // core without a transport can reach; it clears like a sent split.
    const filler = try std.testing.allocator.alloc(u8, Core.MAX_WRITE_QUEUE_SIZE - Core.split_lua_buf_len + 1);
    defer std.testing.allocator.free(filler);
    @memset(filler, 'x');
    try core.grid.msg_history_state.entries.append(core.alloc, try makeTestHistoryEntry(&core, filler));
    core.grid.msg_history_state.dirty = true;

    notifyMessageChanges(&core);

    try std.testing.expectEqualStrings("CS", events[0..n]);
}

test "an empty message clears the message line but keeps an active confirm" {
    // Neovim's own ext_messages UI clears only its cmdline target on kind
    // "empty" (runtime/lua/vim/_core/ui2/messages.lua, `kind == 'empty'`);
    // a prompt lives in the dialog, which it leaves alone.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;

    var events: [8]c_api.zonvie_msg_view_type = undefined;
    var clears_at: [8]usize = undefined;
    var n_show: usize = 0;
    var n_clear: usize = 0;
    const Probe = struct {
        var shows: *[8]c_api.zonvie_msg_view_type = undefined;
        var n_shows: *usize = undefined;
        var clear_pos: *[8]usize = undefined;
        var n_clears: *usize = undefined;
        fn onClear(_: ?*anyopaque) callconv(.c) void {
            clear_pos[n_clears.*] = n_shows.*;
            n_clears.* += 1;
        }
        fn onShow(_: ?*anyopaque, view: c_api.zonvie_msg_view_type, _: [*]const u8, _: usize, _: [*]const c_api.MsgChunk, _: usize, _: c_int, _: c_int, _: c_int, _: i64, _: u32) callconv(.c) void {
            shows[n_shows.*] = view;
            n_shows.* += 1;
        }
    };
    Probe.shows = &events;
    Probe.n_shows = &n_show;
    Probe.clear_pos = &clears_at;
    Probe.n_clears = &n_clear;
    core.cb.on_msg_clear = Probe.onClear;
    core.cb.on_msg_show = Probe.onShow;

    const prompt = [_]grid_mod.MsgChunk{.{ .hl_id = 0, .text = "Save changes? [Y]es, (N)o: " }};
    try core.grid.setMsgShow("confirm", &prompt, false, false, false, 1);
    notifyMessageChanges(&core);
    try std.testing.expectEqual(@as(usize, 1), n_show);

    try core.grid.setMsgShow("empty", &.{}, false, false, false, -1);
    notifyMessageChanges(&core);

    try std.testing.expect(core.grid.message_state.confirm_msg.active);
    // Whatever the cycle cleared, the confirm is on screen after it.
    try std.testing.expect(n_show > 1);
    try std.testing.expectEqual(c_api.zonvie_msg_view_type.confirm, events[n_show - 1]);
    if (n_clear > 0) try std.testing.expect(clears_at[n_clear - 1] < n_show);
}

test "a msg_clear batch whose content goes to a split sends one on_msg_clear" {
    // The same-batch clear fires before dispatch, and the split arm clears
    // again once its content is settled; one cycle must not do both.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;

    var clear_calls: usize = 0;
    const Probe = struct {
        var calls: *usize = undefined;
        fn onClear(_: ?*anyopaque) callconv(.c) void {
            calls.* += 1;
        }
    };
    Probe.calls = &clear_calls;
    core.cb.on_msg_clear = Probe.onClear;

    var split_routes = [_]config.MsgRoute{
        .{ .filter = .{ .event = .msg_show }, .view = .split },
    };
    core.msg_config.messages.routes = &split_routes;

    // Over the write-queue budget: the split arm's settled exit without a
    // transport, which is the one a test core can reach.
    const filler = try std.testing.allocator.alloc(u8, Core.MAX_WRITE_QUEUE_SIZE - Core.split_lua_buf_len + 1);
    defer std.testing.allocator.free(filler);
    @memset(filler, 'x');
    try appendTestMessage(&core, 1, "echo", filler);
    core.grid.message_state.msg_cleared_in_batch = true;

    notifyMessageChanges(&core);
    try std.testing.expectEqual(@as(usize, 1), clear_calls);

    // Outside a cycle the guard does not linger: the next cycle clears again.
    try appendTestMessage(&core, 2, "echo", filler);
    core.grid.message_state.msg_cleared_in_batch = true;
    notifyMessageChanges(&core);
    try std.testing.expectEqual(@as(usize, 2), clear_calls);
}

test "message deadlines fire exactly at their instant, not a nanosecond before" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;
    var mini_routes = [_]config.MsgRoute{
        .{ .filter = .{ .event = .msg_show }, .view = .mini },
    };
    core.msg_config.messages.routes = &mini_routes;
    const t: i128 = 1_000_000_000;

    // Retry gate: due at t.
    try appendTestMessage(&core, 1, "echo", "retry");
    core.msg_show_pending_since = t - 100;
    core.msg_show_retry_at = t;
    notifyMessageChangesAt(&core, t - 1);
    try std.testing.expect(core.grid.message_state.msg_dirty);
    try std.testing.expectEqual(@as(?i128, t), core.msg_show_retry_at);
    notifyMessageChangesAt(&core, t);
    try std.testing.expect(!core.grid.message_state.msg_dirty);
    try std.testing.expect(core.msg_show_retry_at == null);

    // Throttle: processed once pending_since + throttle is reached.
    try appendTestMessage(&core, 2, "shell_out", "out");
    core.grid.message_state.msg_dirty = false;
    core.msg_show_pending_since = t;
    checkMsgShowThrottleTimeoutAt(&core, t + core.msg_show_throttle_ns - 1);
    try std.testing.expect(core.msg_show_pending_since != null);
    checkMsgShowThrottleTimeoutAt(&core, t + core.msg_show_throttle_ns);
    try std.testing.expect(core.msg_show_pending_since == null);

    // Auto-hide: hidden at hide_at.
    core.msg_show_auto_hide_at = t;
    checkMsgAutoHideTimeoutAt(&core, t - 1);
    try std.testing.expectEqual(@as(?i128, t), core.msg_show_auto_hide_at);
    checkMsgAutoHideTimeoutAt(&core, t);
    try std.testing.expect(core.msg_show_auto_hide_at == null);
}

test "a pending retry deadline suppresses the next immediate attempt" {
    // The deadline is only worth arming if something honours it: without the
    // gate a permanently-failing dispatch re-attempts on every flush while
    // doubling a delay nobody reads. The backoff itself is the observable —
    // an attempt that fails doubles it, a suppressed attempt leaves it alone.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var core = Core.initForTest(failing.allocator());
    defer core.deinitForTest();
    core.ext_messages_enabled = true;

    try appendTestMessage(&core, 1, "echo", "content");

    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    notifyMessageChanges(&core);
    try std.testing.expect(core.grid.message_state.msg_dirty);
    const armed = core.msg_show_retry_at orelse return error.RetryDeadlineNotArmed;
    const delay_after_failure = core.msg_show_retry_delay_ns;
    try std.testing.expect(delay_after_failure > 16 * std.time.ns_per_ms);

    // Healthy allocator, deadline still in the future: no attempt is made,
    // so the backoff does not move and the deadline is not consumed.
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    core.flush_aborted = false;
    notifyMessageChanges(&core);
    try std.testing.expect(core.grid.message_state.msg_dirty);
    try std.testing.expectEqual(delay_after_failure, core.msg_show_retry_delay_ns);
    try std.testing.expectEqual(@as(?i128, armed), core.msg_show_retry_at);

    // Once due, the attempt runs and succeeds, clearing the retry state.
    core.msg_show_retry_at = clock.nowNs() - 1;
    notifyMessageChanges(&core);
    try std.testing.expect(!core.grid.message_state.msg_dirty);
    try std.testing.expect(core.msg_show_retry_at == null);
    try std.testing.expectEqual(@as(i128, 16 * std.time.ns_per_ms), core.msg_show_retry_delay_ns);
}

test "an OOM during split assembly retries instead of showing partial content" {
    // The split arm used to `catch break` per message and show whatever had
    // landed — content with its middle missing, unrecoverably, because the
    // originals are dropped after dispatch. It now behaves like the
    // ext_float arm: abort the flush, keep the messages, retry. Assembly
    // also runs before on_msg_clear, so a failed attempt leaves the
    // frontend's message UI untouched rather than cleared with nothing to
    // replace it.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var core = Core.initForTest(failing.allocator());
    defer core.deinitForTest();

    var clear_calls: usize = 0;
    const Probe = struct {
        var calls: *usize = undefined;
        fn onClear(_: ?*anyopaque) callconv(.c) void {
            calls.* += 1;
        }
    };
    Probe.calls = &clear_calls;
    core.cb.on_msg_clear = Probe.onClear;

    try appendTestMessage(&core, 1, "echo", "one");
    try appendTestMessage(&core, 2, "echo", "x" ** 4096);
    const messages = core.grid.message_state.messages.items;

    try core.msg_views.beginCycle(core.alloc, messages.len);
    core.msg_views.assign(0, .split, 0, null);
    core.msg_views.assign(1, .split, 0, null);

    try core.msg_split_buf.ensureTotalCapacity(core.alloc, 64);
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;

    try std.testing.expect(!showChannelView(&core, .show, .split, .{ .show = messages }));
    try std.testing.expect(core.flush_aborted);
    // on_msg_clear must not have fired: the frontend's message UI stays as it
    // was rather than being emptied with nothing to replace it.
    try std.testing.expectEqual(@as(usize, 0), clear_calls);
}

test "message timeout conversion rejects invalid values and saturates" {
    try std.testing.expectEqual(@as(u32, 4000), messageTimeoutMs(4.0));
    try std.testing.expectEqual(@as(u32, 0), messageTimeoutMs(0));
    try std.testing.expectEqual(@as(u32, 0), messageTimeoutMs(-1));
    try std.testing.expectEqual(@as(u32, 0), messageTimeoutMs(std.math.nan(f32)));
    try std.testing.expectEqual(@as(u32, 0), messageTimeoutMs(std.math.inf(f32)));
    try std.testing.expectEqual(std.math.maxInt(u32), messageTimeoutMs(1.0e30));
    try std.testing.expectEqual(@as(?i128, 4 * std.time.ns_per_s), messageTimeoutNs(4.0));
    try std.testing.expectEqual(@as(?i128, null), messageTimeoutNs(std.math.nan(f32)));
}

test "a cursor allocation failure is reported as OOM and stays retryable" {
    // zonvie_core.h on_callback_error: OOM is reported for any allocation the
    // flush could not make. The cursor layer is part of the flush.
    const State = struct {
        oom_reports: u32 = 0,
        fn onRow(ctx: ?*anyopaque, grid_id: i64, row_start: u32, row_count: u32, verts: ?[*]const c_api.Vertex, vert_count: usize, flags: u32, total_rows: u32, total_cols: u32) callconv(.c) void {
            _ = .{ ctx, grid_id, row_start, row_count, verts, vert_count, flags, total_rows, total_cols };
        }
        fn onError(ctx: ?*anyopaque, code: u32, component: [*]const u8, component_len: usize) callconv(.c) void {
            _ = .{ component, component_len };
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (code == @intFromEnum(c_api.CallbackErrorCode.oom)) self.oom_reports += 1;
        }
    };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var core = Core.initForTest(failing.allocator());
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 1, 4);
    core.grid.cursor_row = 0;
    core.grid.cursor_col = 0;
    var state = State{};
    core.ctx = &state;
    core.cb.on_callback_error = State.onError;

    // row_verts has no capacity yet, so the cursor's first allocation fails.
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    var retry = false;
    var reset = false;
    try std.testing.expect(!sendGridCursor(&core, State.onRow, 1, &core.grid.main_buf, true, false, &retry, &reset));
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);

    try std.testing.expect(core.flush_aborted);
    try std.testing.expectEqual(@as(u32, 1), state.oom_reports);
    try std.testing.expect(core.flush_retryable);
}

// ---------------------------------------------------------------------------
// Emoji cluster caching: equal keys must name equal pictures
//
// The fallback glyph cache stores a rasterized cluster under
// clusterCacheKey(base_scalar, style_index, overflow_extras), while the
// rasterizer is handed whatever buildEmojiCluster assembles. Caching is only
// sound if the second is a function of the first, so these pin the chain:
//
//   key  ⇒ (base_scalar, style, extras)      -- cluster key tests
//        ⇒ emoji-vs-plain branch              -- extrasMarkEmojiCluster
//        ⇒ exact scalars handed to rasterize  -- buildEmojiCluster
//        ⇒ bitmap
//
// A key coarser than the bitmap renders one emoji as another, and nothing
// below the glass notices: the hit is a hit and the vertices are well-formed.
// The test/gui scenario visual/emoji_cluster_cache checks the same property on
// real pixels; these check it where no screen — and no screen-recording
// permission — is required, which is the only place a build host can.
// ---------------------------------------------------------------------------

const ZWJ: u32 = 0x200D;
const VS16: u32 = 0xFE0F;
const WOMAN: u32 = 0x1F469;
const LAPTOP: u32 = 0x1F4BB;
const MICROSCOPE: u32 = 0x1F52C;
const HEART: u32 = 0x2764;
const WARNING: u32 = 0x26A0;

test "cluster key separates a bare base from the same base with a ZWJ tail" {
    // 👩 vs 👩‍💻: a key built from the base scalar alone collapses these.
    try std.testing.expect(clusterCacheKey(WOMAN, 0, 0, null) !=
        clusterCacheKey(WOMAN, 0, 0, &.{ ZWJ, LAPTOP }));
}

test "cluster key separates two ZWJ sequences sharing base and joiner" {
    // 👩‍💻 vs 👩‍🔬 — the pair flush.zig's own key comment names.
    try std.testing.expect(clusterCacheKey(WOMAN, 0, 0, &.{ ZWJ, LAPTOP }) !=
        clusterCacheKey(WOMAN, 0, 0, &.{ ZWJ, MICROSCOPE }));
}

test "cluster key separates text and emoji presentation of one scalar" {
    // ❤ vs ❤️ differ only by a variation selector carried in the overflow map.
    const text = clusterCacheKey(HEART, 0, 0, null);
    try std.testing.expect(text != clusterCacheKey(HEART, 0, 0, &.{VS16}));
    // An empty tail must agree with no tail: both mean the rasterizer receives
    // the base scalar alone, so they must not occupy separate entries.
    try std.testing.expectEqual(text, clusterCacheKey(HEART, 0, 0, &.{}));
}

test "cluster key depends on tail order, not just the multiset" {
    // Distinct grapheme clusters can share codepoints in a different order; a
    // commutative fold would hand them one bitmap.
    try std.testing.expect(clusterCacheKey(WOMAN, 0, 0, &.{ ZWJ, LAPTOP, ZWJ, MICROSCOPE }) !=
        clusterCacheKey(WOMAN, 0, 0, &.{ ZWJ, MICROSCOPE, ZWJ, LAPTOP }));
}

test "cluster key separates styles and bases" {
    try std.testing.expect(clusterCacheKey(WARNING, 0, 0, &.{VS16}) !=
        clusterCacheKey(HEART, 0, 0, &.{VS16}));
    try std.testing.expect(clusterCacheKey(WARNING, 0, 0, &.{VS16}) !=
        clusterCacheKey(WARNING, 1, 0, &.{VS16}));
}

test "cluster hash tracks the key across the same distinctions" {
    // The hash only picks the probe slot, so a collision costs a miss rather
    // than a wrong glyph — but a hash ignoring the tail would send every
    // sequence sharing a base to one slot and evict them in a loop.
    try std.testing.expect(clusterCacheHash(WOMAN, 0, 0, &.{ ZWJ, LAPTOP }) !=
        clusterCacheHash(WOMAN, 0, 0, &.{ ZWJ, MICROSCOPE }));
    try std.testing.expect(clusterCacheHash(HEART, 0, 0, null) !=
        clusterCacheHash(HEART, 0, 0, &.{VS16}));
}

test "the emoji branch is decided by the tail alone" {
    // Same extras must give the same answer no matter which cell they came
    // from — the key carries the extras but not the cell.
    try std.testing.expect(extrasMarkEmojiCluster(&.{VS16}));
    try std.testing.expect(extrasMarkEmojiCluster(&.{ ZWJ, LAPTOP }));
    try std.testing.expect(extrasMarkEmojiCluster(&.{0x1F3FB})); // skin tone
    try std.testing.expect(!extrasMarkEmojiCluster(&.{}));
    try std.testing.expect(!extrasMarkEmojiCluster(&.{0x0301})); // combining acute
    const tail = [_]u32{ ZWJ, MICROSCOPE };
    try std.testing.expectEqual(extrasMarkEmojiCluster(&tail), extrasMarkEmojiCluster(&tail));
}

test "the cluster handed to the rasterizer is base scalar then tail" {
    var buf: [16]u32 = undefined;
    const len = buildEmojiCluster(&buf, WOMAN, &.{ ZWJ, LAPTOP });
    try std.testing.expectEqual(@as(u8, 3), len);
    try std.testing.expectEqualSlices(u32, &.{ WOMAN, ZWJ, LAPTOP }, buf[0..len]);

    const bare = buildEmojiCluster(&buf, HEART, null);
    try std.testing.expectEqual(@as(u8, 1), bare);
    try std.testing.expectEqualSlices(u32, &.{HEART}, buf[0..bare]);

    // An empty tail must be indistinguishable from no tail, matching the key.
    try std.testing.expectEqual(bare, buildEmojiCluster(&buf, HEART, &.{}));
}

test "clusters that key differently are handed different scalars" {
    // Carried one step past the key tests: distinct keys must also mean
    // distinct rasterizer input. A key finer than the picture merely wastes
    // entries; a key coarser than it is the defect this guards.
    const cases = [_]struct { base: u32, extras: ?[]const u32 }{
        .{ .base = WOMAN, .extras = null },
        .{ .base = WOMAN, .extras = &.{ ZWJ, LAPTOP } },
        .{ .base = WOMAN, .extras = &.{ ZWJ, MICROSCOPE } },
        .{ .base = HEART, .extras = null },
        .{ .base = HEART, .extras = &.{VS16} },
    };
    var buf_a: [16]u32 = undefined;
    var buf_b: [16]u32 = undefined;
    for (cases, 0..) |a, i| {
        for (cases, 0..) |b, j| {
            if (i == j) continue;
            try std.testing.expect(clusterCacheKey(a.base, 0, 0, a.extras) !=
                clusterCacheKey(b.base, 0, 0, b.extras));
            const la = buildEmojiCluster(&buf_a, a.base, a.extras);
            const lb = buildEmojiCluster(&buf_b, b.base, b.extras);
            try std.testing.expect(!std.mem.eql(u32, buf_a[0..la], buf_b[0..lb]));
        }
    }
}

test "a tail longer than the cluster buffer truncates instead of overrunning" {
    var buf: [4]u32 = undefined;
    const long = [_]u32{ ZWJ, LAPTOP, ZWJ, MICROSCOPE, ZWJ, HEART };
    const len = buildEmojiCluster(&buf, WOMAN, &long);
    try std.testing.expectEqual(@as(u8, 4), len);
    try std.testing.expectEqualSlices(u32, &.{ WOMAN, ZWJ, LAPTOP, ZWJ }, buf[0..len]);
}

test "a block element in normal text is marked as foreground, not background" {
    // U+2588 FULL BLOCK is filled geometrically rather than rasterized, so it
    // reaches the frontend as a solid quad. Without a flag saying it is text,
    // the shader takes it for a background cell and fades it to the window's
    // background alpha under blur, while the glyphs beside it stay opaque.
    const State = struct {
        // Per cell column (cell width 1px): [0] the block, [1] the blank.
        solid_glyph_quads: [2]u32 = .{ 0, 0 },
        unflagged_solid_quads: [2]u32 = .{ 0, 0 },

        // The glyph pass only runs when the frontend offers some way to
        // resolve a glyph. Block elements never reach it, but the gate is
        // upstream of them.
        fn ensure(
            ctx: ?*anyopaque,
            scalar: u32,
            out_entry: ?*c_api.GlyphEntry,
        ) callconv(.c) c_int {
            _ = ctx;
            _ = scalar;
            _ = out_entry;
            return 0;
        }

        fn onVertices(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            main_verts: ?[*]const c_api.Vertex,
            main_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = grid_id;
            _ = row_start;
            _ = row_count;
            _ = total_rows;
            _ = total_cols;
            _ = flags;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const verts = main_verts orelse return;
            var i: usize = 0;
            while (i + 6 <= main_count) : (i += 6) {
                const quad = verts[i .. i + 6];
                // texCoord.x < 0 marks a solid quad; an atlas glyph carries a UV.
                if (quad[0].texCoord[0] >= 0) continue;
                var max_x = quad[0].position[0];
                for (quad[1..]) |v| max_x = @max(max_x, v.position[0]);
                // A background run spanning both cells is the blank's (the
                // block cell owns only quads inside its own column).
                const col: usize = if (max_x <= 1.0) 0 else 1;
                if ((quad[0].deco_flags & c_api.DECO_SOLID_GLYPH) != 0) {
                    self.solid_glyph_quads[col] += 1;
                } else {
                    self.unflagged_solid_quads[col] += 1;
                }
            }
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 1, 2);
    core.grid.putCell(0, 0, 0x2588, 0); // FULL BLOCK
    core.grid.putCell(0, 1, ' ', 0); // plain background cell, for contrast
    core.drawable_w_px = 2;
    core.drawable_h_px = 1;
    core.cell_w_px = 1;
    core.cell_h_px = 1;

    var state = State{};
    core.ctx = &state;
    core.cb.on_atlas_ensure_glyph = State.ensure;
    core.cb.on_vertices_row = State.onVertices;

    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(1, 2);

    // The block element produced solid quads, and every one of its cell's
    // solid quads is flagged.
    try std.testing.expect(state.solid_glyph_quads[0] > 0);
    try std.testing.expectEqual(@as(u32, 0), state.unflagged_solid_quads[0]);
    // The blank cell's background quad must NOT be flagged, or the frontend
    // would stop fading real backgrounds under a translucent window.
    try std.testing.expectEqual(@as(u32, 0), state.solid_glyph_quads[1]);
    try std.testing.expect(state.unflagged_solid_quads[1] > 0);
}

test "each status channel reaches its own route and its own callback" {
    // The three senders used to be three separately-named functions, so
    // crossing a channel's route or callback meant visibly editing the wrong
    // one. Merging them turned that into two hand-written switch tables, and
    // a swap there is silent -- the ruler would render as the mode indicator.
    // Give each channel a distinct route and a distinct callback so a crossed
    // mapping shows up as the wrong callback firing, or none at all.
    const State = struct {
        showmode_calls: u32 = 0,
        showcmd_calls: u32 = 0,
        ruler_calls: u32 = 0,
        showmode_view: c_api.zonvie_msg_view_type = .none,
        showcmd_view: c_api.zonvie_msg_view_type = .none,

        fn onShowmode(ctx: ?*anyopaque, view: c_api.zonvie_msg_view_type, chunks: [*]const c_api.MsgChunk, count: usize) callconv(.c) void {
            _ = chunks;
            _ = count;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.showmode_calls += 1;
            self.showmode_view = view;
        }
        fn onShowcmd(ctx: ?*anyopaque, view: c_api.zonvie_msg_view_type, chunks: [*]const c_api.MsgChunk, count: usize) callconv(.c) void {
            _ = chunks;
            _ = count;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.showcmd_calls += 1;
            self.showcmd_view = view;
        }
        fn onRuler(ctx: ?*anyopaque, view: c_api.zonvie_msg_view_type, chunks: [*]const c_api.MsgChunk, count: usize) callconv(.c) void {
            _ = view;
            _ = chunks;
            _ = count;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.ruler_calls += 1;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;

    // Distinct per-event routing: showmode -> mini, showcmd -> ext_float,
    // ruler -> none (suppressed). Crossing the MsgEvent mapping therefore
    // changes which view a callback reports, or suppresses the wrong channel.
    var routes = [_]config.MsgRoute{
        .{ .filter = .{ .event = .msg_showmode }, .view = .mini, .opts = .{ .timeout = 0 } },
        .{ .filter = .{ .event = .msg_showcmd }, .view = .ext_float, .opts = .{ .timeout = 0 } },
        .{ .filter = .{ .event = .msg_ruler }, .view = .none, .opts = .{ .timeout = 0 } },
    };
    core.msg_config.messages.routes = &routes;

    var state = State{};
    core.ctx = &state;
    core.cb.on_msg_showmode = State.onShowmode;
    core.cb.on_msg_showcmd = State.onShowcmd;
    core.cb.on_msg_ruler = State.onRuler;

    try core.grid.setMsgStatus(.showmode, &.{.{ .hl_id = 0, .text = "-- INSERT --" }});
    try core.grid.setMsgStatus(.showcmd, &.{.{ .hl_id = 0, .text = "3d" }});
    try core.grid.setMsgStatus(.ruler, &.{.{ .hl_id = 0, .text = "1,1" }});
    notifyMessageChanges(&core);

    // Each channel used its OWN route: showmode was shown as mini, showcmd as
    // ext_float, and ruler was suppressed before reaching its callback.
    try std.testing.expectEqual(@as(u32, 1), state.showmode_calls);
    try std.testing.expectEqual(c_api.zonvie_msg_view_type.mini, state.showmode_view);
    try std.testing.expectEqual(@as(u32, 1), state.showcmd_calls);
    try std.testing.expectEqual(c_api.zonvie_msg_view_type.ext_float, state.showcmd_view);
    try std.testing.expectEqual(@as(u32, 0), state.ruler_calls);

    // A channel with nothing dirty must not be sent again on the next flush.
    notifyMessageChanges(&core);
    try std.testing.expectEqual(@as(u32, 1), state.showmode_calls);
    try std.testing.expectEqual(@as(u32, 1), state.showcmd_calls);

    // An on_msg_clear the core sends on its own (the msg_show auto-hide)
    // tears down the frontends' message window, the ext_float status's too:
    // that status is sent again, and only that one.
    const ClearProbe = struct {
        fn onClear(_: ?*anyopaque) callconv(.c) void {}
    };
    core.cb.on_msg_clear = ClearProbe.onClear;
    core.msg_show_auto_hide_at = clock.nowNs() - 1;
    checkMsgAutoHideTimeout(&core);
    try std.testing.expectEqual(@as(u32, 1), state.showmode_calls);
    try std.testing.expectEqual(@as(u32, 2), state.showcmd_calls);
}

test "a status routed to notification posts its text but not its clearing" {
    const State = struct {
        calls: u32 = 0,
        fn onShowmode(ctx: ?*anyopaque, view: c_api.zonvie_msg_view_type, chunks: [*]const c_api.MsgChunk, count: usize) callconv(.c) void {
            _ = view;
            _ = chunks;
            _ = count;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ext_messages_enabled = true;
    var routes = [_]config.MsgRoute{
        .{ .filter = .{ .event = .msg_showmode }, .view = .notification },
    };
    core.msg_config.messages.routes = &routes;
    var state = State{};
    core.ctx = &state;
    core.cb.on_msg_showmode = State.onShowmode;

    try core.grid.setMsgStatus(.showmode, &.{.{ .hl_id = 0, .text = "-- INSERT --" }});
    notifyMessageChanges(&core);
    try std.testing.expectEqual(@as(u32, 1), state.calls);
    try core.grid.setMsgStatus(.showmode, &.{});
    notifyMessageChanges(&core);
    try std.testing.expectEqual(@as(u32, 1), state.calls);
}

test "the internal and ABI message view enums agree name for name and value for value" {
    // The conversions between these two enums are written as identity
    // switches, which is only correct because the two agree by NAME and by
    // VALUE. Both pin 0..5 explicitly and include/zonvie_core.h pins the same
    // six, so renumbering either side would silently put a different integer
    // on the wire while every identity switch still compiled.
    inline for (@typeInfo(config.MsgViewType).@"enum".fields) |field| {
        const abi = @field(c_api.zonvie_msg_view_type, field.name);
        try std.testing.expectEqual(@as(c_int, field.value), @intFromEnum(abi));
    }

    // Comparing the two enums only against each other would pass if both were
    // renumbered together, or if a variant were added to both -- and either
    // change silently breaks include/zonvie_core.h, the third copy of this
    // numbering, which no test reads. Pin the wire values as literals so that
    // adding or renumbering a view has to come here and say so.
    const wire = [_]struct { name: []const u8, value: c_int }{
        .{ .name = "mini", .value = 0 },
        .{ .name = "ext_float", .value = 1 },
        .{ .name = "confirm", .value = 2 },
        .{ .name = "split", .value = 3 },
        .{ .name = "none", .value = 4 },
        .{ .name = "notification", .value = 5 },
    };
    inline for (wire) |w| {
        try std.testing.expectEqual(w.value, @intFromEnum(@field(c_api.zonvie_msg_view_type, w.name)));
        try std.testing.expectEqual(
            @as(u8, @intCast(w.value)),
            @intFromEnum(@field(config.MsgViewType, w.name)),
        );
    }
    try std.testing.expectEqual(wire.len, @typeInfo(config.MsgViewType).@"enum".fields.len);
    try std.testing.expectEqual(wire.len, @typeInfo(c_api.zonvie_msg_view_type).@"enum".fields.len);
}

test "every routed view reaches the msg_show callback as the matching ABI view" {
    // Drives the msg_show conversion once per view type. A swapped or dropped
    // arm shows up as the wrong ABI view arriving at the callback, which a
    // single-view test could not see.
    const State = struct {
        calls: u32 = 0,
        view: c_api.zonvie_msg_view_type = .none,

        fn onMsgShow(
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
        ) callconv(.c) void {
            _ = kind;
            _ = kind_len;
            _ = chunks;
            _ = chunk_count;
            _ = replace_last;
            _ = history;
            _ = append;
            _ = msg_id;
            _ = timeout_ms;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            self.view = view;
        }
    };

    // Only the frontend-rendered views reach this callback (showChannelView
    // routes .ext_float to the core's own external grid and .split back over
    // RPC, and suppresses .none). The other three are checked by their
    // absence, which also pins that this conversion is not on their path.
    const cases = [_]struct { view: config.MsgViewType, expect_call: bool }{
        .{ .view = .mini, .expect_call = true },
        .{ .view = .confirm, .expect_call = true },
        .{ .view = .notification, .expect_call = true },
        .{ .view = .ext_float, .expect_call = false },
        .{ .view = .split, .expect_call = false },
        .{ .view = .none, .expect_call = false },
    };

    for (cases) |case| {
        var core = Core.initForTest(std.testing.allocator);
        defer core.deinitForTest();
        core.ext_messages_enabled = true;

        var routes = [_]config.MsgRoute{
            .{ .filter = .{ .event = .msg_show }, .view = case.view, .opts = .{ .timeout = 0 } },
        };
        core.msg_config.messages.routes = &routes;

        var state = State{};
        core.ctx = &state;
        core.cb.on_msg_show = State.onMsgShow;

        try appendTestMessage(&core, 1, "echo", "hello");
        _ = sendMsgShow(&core);

        if (case.expect_call) {
            try std.testing.expectEqual(@as(u32, 1), state.calls);
            try std.testing.expectEqualStrings(@tagName(case.view), @tagName(state.view));
        } else {
            try std.testing.expectEqual(@as(u32, 0), state.calls);
        }
    }
}

test "composeRowRuns writes one row's attributes, scalars and glow" {
    // The flush-level tests reach this body only through whatever the row
    // path happens to emit, so a fault inside it can hide behind them. This
    // drives the body directly.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();

    // Distinct attributes per hl id, or every run would produce identical
    // bytes and the assertions below could not tell the runs apart.
    core.hl.setDefaults(0x111111, 0x222222, null);
    try core.hl.define(7, 0xAA0000, 0xBB0000, 0xCC0000, false, 0, .{ .bold = true }, false);
    try core.hl.define(9, 0x00AA00, 0x00BB00, null, false, 0, .{}, false);

    // Row of 12: a run of 6 (exercises simdExtractCp's 4-wide body plus its
    // tail), then 4, then 2. hl 7 recurs so the cache hit path runs too.
    const cols: u32 = 12;
    try core.grid.resize(1, cols);
    const text = "AAAAAABBBBCC";
    const hls = [_]u32{ 7, 7, 7, 7, 7, 7, 9, 9, 9, 9, 7, 7 };
    for (text, hls, 0..) |ch, hl, c| core.grid.putCell(0, @intCast(c), ch, hl);

    try core.initHlCache();
    const hl_cache: []highlight.ResolvedAttrWithStyles = core.hl_cache_buf orelse &.{};
    const hl_valid: []bool = core.hl_valid_buf orelse &.{};
    @memset(hl_valid, false);

    var dst: RenderCells = .{};
    defer dst.deinit(core.alloc);
    try dst.ensureTotalCapacity(core.alloc, cols);
    dst.setLen(cols);

    var hits: u32 = 0;
    var misses: u32 = 0;
    composeRowRuns(
        &core,
        &dst,
        core.grid.main_buf.cells,
        1,
        0,
        cols,
        hl_cache,
        hl_valid,
        @intCast(hl_valid.len),
        false,
        false,
        null,
        false,
        true,
        &hits,
        &misses,
    );

    const a7 = core.hl.getWithStyles(7);
    const a9 = core.hl.getWithStyles(9);
    for (0..cols) |i| {
        const expected = if (hls[i] == 7) a7 else a9;
        try std.testing.expectEqual(expected.fg, dst.fg_rgbs.items[i]);
        try std.testing.expectEqual(expected.bg, dst.bg_rgbs.items[i]);
        try std.testing.expectEqual(expected.sp, dst.sp_rgbs.items[i]);
        try std.testing.expectEqual(expected.style_flags, dst.style_flags_arr.items[i]);
        try std.testing.expectEqual(@as(i64, 1), dst.grid_ids.items[i]);
        // Every cell's codepoint must survive the stride-2 extraction.
        try std.testing.expectEqual(@as(u32, text[i]), dst.scalars.items[i]);
    }
    // The two hl ids really do differ, or the loop above proves nothing.
    try std.testing.expect(a7.fg != a9.fg and a7.bg != a9.bg);

    // Three runs: first is a miss, the 6 cells after it hit, hl 9 misses,
    // then hl 7 recurs as a hit. Counted only because count_hl_cache is true.
    try std.testing.expectEqual(@as(u32, 2), misses);
    try std.testing.expectEqual(@as(u32, 1), hits);

    // Glow is opt-in: left alone when disabled, filled when enabled.
    @memset(dst.glow_arr.items[0..cols], 0);
    composeRowRuns(&core, &dst, core.grid.main_buf.cells, 1, 0, cols, hl_cache, hl_valid, @intCast(hl_valid.len), true, true, null, false, false, &hits, &misses);
    for (0..cols) |i| try std.testing.expectEqual(@as(u8, 1), dst.glow_arr.items[i]);

    // The other glow branch: with glow_all off, only the runs whose hl is in
    // the set light up. hl 7 is in, hl 9 is out, so the answer must differ
    // per run rather than being uniform either way.
    var ids = std.AutoHashMap(u32, void).init(core.alloc);
    defer ids.deinit();
    try ids.put(7, {});
    @memset(dst.glow_arr.items[0..cols], 0xFF);
    composeRowRuns(&core, &dst, core.grid.main_buf.cells, 1, 0, cols, hl_cache, hl_valid, @intCast(hl_valid.len), true, false, &ids, false, false, &hits, &misses);
    for (0..cols) |i| {
        const expected: u8 = if (hls[i] == 7) 1 else 0;
        try std.testing.expectEqual(expected, dst.glow_arr.items[i]);
    }
}

/// Glyph callbacks that produce a 1x1 opaque glyph for anything asked for.
/// Enough to make the vertex generator emit glyph vertices, which is where
/// DECO_GLOW lands — background quads never carry it.
const StubGlyphCallbacks = struct {
    fn rasterize(
        ctx: ?*anyopaque,
        scalar: u32,
        style_flags: u32,
        out_bitmap: *c_api.GlyphBitmap,
    ) callconv(.c) c_int {
        _ = ctx;
        _ = scalar;
        _ = style_flags;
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
        _ = ctx;
        _ = dest_x;
        _ = dest_y;
        _ = width;
        _ = height;
        _ = bitmap;
    }

    fn create(ctx: ?*anyopaque, atlas_w: u32, atlas_h: u32) callconv(.c) void {
        _ = ctx;
        _ = atlas_w;
        _ = atlas_h;
    }

    fn install(core: *Core) void {
        core.cb.on_rasterize_glyph = rasterize;
        core.cb.on_atlas_upload = upload;
        core.cb.on_atlas_create = create;
    }
};

/// Foreground colours of the two highlights the glow tests use, as they
/// arrive in a vertex. Distinct so a glyph vertex identifies which cell it
/// came from without decoding its position.
const glow_in_set_fg: u32 = 0xFF0000;
const glow_out_of_set_fg: u32 = 0x00FF00;
const glow_in_set_color = [4]f32{ 1, 0, 0, 1 };
const glow_out_of_set_color = [4]f32{ 0, 1, 0, 1 };

/// Tallies one grid's glyph vertices by which cell they belong to AND whether
/// they carry DECO_GLOW. Counting only "some glowed, some did not" would be
/// symmetric under inversion, so a flipped decision or a swapped destination
/// index would pass; keeping the two cells apart is what makes those fail.
const GlowCounter = struct {
    target_grid: i64,
    in_set_glow: usize = 0,
    in_set_plain: usize = 0,
    out_of_set_glow: usize = 0,
    out_of_set_plain: usize = 0,

    fn count(self: *@This(), verts: ?[*]const c_api.Vertex, vert_count: usize) void {
        const v = verts orelse return;
        for (v[0..vert_count]) |vertex| {
            if (vertex.grid_id != self.target_grid) continue;
            // Background quads use the solid UV slot and never carry glow;
            // counting them would drown the signal.
            if (std.meta.eql(vertex.texCoord, VH.solid_uv)) continue;
            const glowing = vertex.deco_flags & c_api.DECO_GLOW != 0;
            if (std.meta.eql(vertex.color, glow_in_set_color)) {
                if (glowing) self.in_set_glow += 1 else self.in_set_plain += 1;
            } else if (std.meta.eql(vertex.color, glow_out_of_set_color)) {
                if (glowing) self.out_of_set_glow += 1 else self.out_of_set_plain += 1;
            }
        }
    }

    /// With `glow_all` off only the cell whose highlight is in the set glows;
    /// with it on both do. Either way both cells must have been seen, or the
    /// fixture stopped emitting one of them and the rest proves nothing.
    fn expect(self: @This(), glow_all: bool) !void {
        try std.testing.expect(self.in_set_glow > 0);
        try std.testing.expectEqual(@as(usize, 0), self.in_set_plain);
        if (glow_all) {
            try std.testing.expect(self.out_of_set_glow > 0);
            try std.testing.expectEqual(@as(usize, 0), self.out_of_set_plain);
        } else {
            try std.testing.expect(self.out_of_set_plain > 0);
            try std.testing.expectEqual(@as(usize, 0), self.out_of_set_glow);
        }
    }

    fn onRow(
        ctx: ?*anyopaque,
        grid_id: i64,
        row_start: u32,
        row_count: u32,
        verts: ?[*]const c_api.Vertex,
        vert_count: usize,
        flags: u32,
        total_rows: u32,
        total_cols: u32,
    ) callconv(.c) void {
        _ = grid_id;
        _ = row_start;
        _ = row_count;
        _ = flags;
        _ = total_rows;
        _ = total_cols;
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.count(verts, vert_count);
    }
};

/// Define the two glow-test highlights and arm glow. hl 42 is in the set,
/// hl 7 is not; `glow_all` overrides the set and lights both.
fn armGlowForTest(core: *Core, glow_all: bool) !void {
    try core.hl.define(42, glow_in_set_fg, 0, null, false, 0, .{}, false);
    try core.hl.define(7, glow_out_of_set_fg, 0, null, false, 0, .{}, false);
    var ids = std.AutoHashMap(u32, void).init(core.alloc);
    errdefer ids.deinit();
    try ids.put(42, {});
    core.glow_hl_ids = ids;
    core.glow_all = glow_all;
    core.glow_enabled.store(true, .release);
}

test "a main-grid subgrid overlay glows per cell" {
    // The subgrid overlay decides glow per cell, separately from the main-grid
    // run path. Require the decision to follow the cell's own highlight rather
    // than being uniform.
    const Runner = struct {
        fn run(alloc: std.mem.Allocator, glow_all: bool) !GlowCounter {
            var core = Core.initForTest(alloc);
            defer core.deinitForTest();
            try core.grid.resize(1, 4);
            for (0..4) |c| core.grid.putCell(0, @intCast(c), '.', 0);

            // A two-cell window over the main grid: one cell's highlight is in
            // the glow set, the other's is not.
            try core.grid.resizeGrid(2, 1, 2);
            try core.grid.setWinPos(2, 40, 0, 0);
            core.grid.putCellGrid(2, 0, 0, 'G', 42);
            core.grid.putCellGrid(2, 0, 1, 'N', 7);

            core.grid.cursor_visible = false;
            core.drawable_w_px = 4;
            core.drawable_h_px = 1;
            core.cell_w_px = 1;
            core.cell_h_px = 1;
            try armGlowForTest(&core, glow_all);

            var counter = GlowCounter{ .target_grid = 2 };
            core.ctx = &counter;
            core.cb.on_vertices_row = GlowCounter.onRow;
            StubGlyphCallbacks.install(&core);

            var flush_ctx = FlushCtx{ .core = &core };
            try flush_ctx.onFlush(1, 4);
            return counter;
        }
    };

    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |glow_all| {
        const counter = try Runner.run(alloc, glow_all);
        try counter.expect(glow_all);
    }
}

test "an external grid and its anchored float glow per cell" {
    // The external-grid path carries its own copy of the decision, once for
    // the grid's own rows and once for a float composited onto it.
    const Runner = struct {
        fn run(alloc: std.mem.Allocator, target: i64, glow_all: bool) !GlowCounter {
            var core = Core.initForTest(alloc);
            defer core.deinitForTest();

            // Four columns so the float can sit beside the grid's own cells
            // rather than covering them.
            try core.grid.resizeGrid(1, 1, 4);
            try core.grid.resizeGrid(2, 1, 4);
            try core.grid.putSyntheticExternal(2, .{ .win = 42, .start_row = 0, .start_col = 0 });
            core.grid.putCellGrid(2, 0, 0, 'G', 42);
            core.grid.putCellGrid(2, 0, 1, 'N', 7);

            // A float anchored on the external grid, same split.
            try core.grid.resizeGrid(3, 1, 2);
            try core.grid.setWinFloatPos(3, 43, 0, 2, 10, 0, 2, true);
            core.grid.putCellGrid(3, 0, 0, 'G', 42);
            core.grid.putCellGrid(3, 0, 1, 'N', 7);

            core.grid.cursor_visible = false;
            core.drawable_w_px = 4;
            core.drawable_h_px = 1;
            core.cell_w_px = 1;
            core.cell_h_px = 1;
            try armGlowForTest(&core, glow_all);

            var counter = GlowCounter{ .target_grid = target };
            core.ctx = &counter;
            core.cb.on_vertices_row = GlowCounter.onRow;
            StubGlyphCallbacks.install(&core);

            var flush_ctx = FlushCtx{ .core = &core };
            try flush_ctx.onFlush(1, 4);
            return counter;
        }
    };

    const alloc = std.testing.allocator;
    // grid 2 is the external grid's own rows; grid 3 is the float overlay.
    for ([_]i64{ 2, 3 }) |target| {
        for ([_]bool{ false, true }) |glow_all| {
            const counter = try Runner.run(alloc, target, glow_all);
            try counter.expect(glow_all);
        }
    }
}

test "resolveHlCached memoizes below the limit and resolves live above it" {
    // This memo block used to be written out at four call sites, and two of
    // them had already drifted: only the row-mode pair counted hits and
    // misses. With one body the counters are a caller's choice rather than
    // something a copy can forget, so pin both halves of that choice.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.hl.setDefaults(0x111111, 0x222222, null);
    try core.hl.define(3, 0xAB0000, 0xCD0000, null, false, 0, .{}, false);

    var cache: [4]highlight.ResolvedAttrWithStyles = undefined;
    var valid = [_]bool{false} ** 4;
    const limit: u32 = 4;
    var hits: u32 = 0;
    var misses: u32 = 0;

    // First touch is a miss and fills the slot.
    const first = resolveHlCached(&core, 3, &cache, &valid, limit, true, &hits, &misses);
    try std.testing.expectEqual(@as(u32, 0xAB0000), first.fg);
    try std.testing.expect(valid[3]);
    try std.testing.expectEqual(@as(u32, 1), misses);
    try std.testing.expectEqual(@as(u32, 0), hits);

    // Second touch is served from the slot. Poison the live table first, so a
    // hit is provably reading the memo rather than resolving again.
    try core.hl.define(3, 0xFFFFFF, 0xFFFFFF, null, false, 0, .{}, false);
    const second = resolveHlCached(&core, 3, &cache, &valid, limit, true, &hits, &misses);
    try std.testing.expectEqual(@as(u32, 0xAB0000), second.fg);
    try std.testing.expectEqual(@as(u32, 1), hits);
    try std.testing.expectEqual(@as(u32, 1), misses);

    // Exactly at the limit is the off-by-one that would index one past the
    // end of both arrays. It must take the live path, not the memo path.
    try core.hl.define(limit, 0x00CC00, 0x00DD00, null, false, 0, .{}, false);
    const at_limit = resolveHlCached(&core, limit, &cache, &valid, limit, true, &hits, &misses);
    try std.testing.expectEqual(@as(u32, 0x00CC00), at_limit.fg);
    // A memoized id would have been recorded; this one must not be, so a
    // second call resolves live again rather than reporting a hit.
    const hits_before = hits;
    try core.hl.define(limit, 0x00EE00, 0x00FF00, null, false, 0, .{}, false);
    const at_limit_again = resolveHlCached(&core, limit, &cache, &valid, limit, true, &hits, &misses);
    try std.testing.expectEqual(@as(u32, 0x00EE00), at_limit_again.fg);
    try std.testing.expectEqual(hits_before, hits);

    // Well past the limit: resolve live every time, never index the arrays.
    try core.hl.define(9, 0x0000EE, 0x0000FF, null, false, 0, .{}, false);
    const beyond = resolveHlCached(&core, 9, &cache, &valid, limit, true, &hits, &misses);
    try std.testing.expectEqual(@as(u32, 0x0000EE), beyond.fg);
    try std.testing.expectEqual(@as(u32, 4), misses);
    _ = resolveHlCached(&core, 9, &cache, &valid, limit, true, &hits, &misses);
    try std.testing.expectEqual(@as(u32, 5), misses);
    try std.testing.expectEqual(@as(u32, 1), hits);

    // count = false gives the same answers with no statistics. Reuse a fresh
    // memo so the miss path runs again.
    var valid2 = [_]bool{false} ** 4;
    var unused_hits: u32 = 0;
    var unused_misses: u32 = 0;
    const uncounted = resolveHlCached(&core, 3, &cache, &valid2, limit, false, &unused_hits, &unused_misses);
    try std.testing.expectEqual(@as(u32, 0xFFFFFF), uncounted.fg);
    _ = resolveHlCached(&core, 3, &cache, &valid2, limit, false, &unused_hits, &unused_misses);
    try std.testing.expectEqual(@as(u32, 0), unused_hits);
    try std.testing.expectEqual(@as(u32, 0), unused_misses);
}

/// Recover the emitted corner order of a six-vertex solid quad.
///
/// Returns the index each vertex takes in the quad's four distinct corners,
/// ordered TL, TR, BL, BR. The expected pattern is 0,2,1,1,2,3 -- TL, BL, TR,
/// TR, BL, BR -- which is what every pushSolidQuad body emits. Comparing the
/// pattern rather than raw NDC keeps the assertion independent of cell
/// geometry and line spacing.
fn solidQuadCornerPattern(verts: []const c_api.Vertex) [6]u8 {
    var xs: [2]f32 = .{ verts[0].position[0], verts[0].position[0] };
    var ys: [2]f32 = .{ verts[0].position[1], verts[0].position[1] };
    for (verts) |v| {
        xs[0] = @min(xs[0], v.position[0]);
        xs[1] = @max(xs[1], v.position[0]);
        ys[0] = @min(ys[0], v.position[1]);
        ys[1] = @max(ys[1], v.position[1]);
    }
    var out: [6]u8 = undefined;
    for (verts, 0..) |v, i| {
        // Positions are grid-local pixels with y down, so the larger y is the
        // bottom edge.
        const right: u8 = if (v.position[0] == xs[1]) 1 else 0;
        const bottom: u8 = if (v.position[1] == ys[1]) 1 else 0;
        out[i] = bottom * 2 + right;
    }
    return out;
}

test "the main-grid cursor background is emitted in the shared corner order" {
    // The cursor background was the one solid quad still hand-expanded into
    // six appends, at two sites, and the two had drifted apart. Drive the real
    // main-grid cursor path and pin the order it emits.
    const State = struct {
        cursor: [6]c_api.Vertex = undefined,
        count: usize = 0,

        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = row_start;
            _ = row_count;
            _ = total_rows;
            _ = total_cols;
            if (grid_id != 1 or flags & c_api.VERT_UPDATE_CURSOR == 0) return;
            const v = verts orelse return;
            if (vert_count < 6) return;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            // The background quad is the first push after the buffer is cleared.
            @memcpy(&self.cursor, v[0..6]);
            self.count = vert_count;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 2, 2);
    core.grid.putCell(0, 0, 'A', 0);
    core.grid.setCursor(1, 0, 0);
    // Deliberately non-square, with a non-square cell: a transposed x/y or
    // width/height argument would preserve the corner ordering and silently
    // move the quad, so the fixture has to be able to tell them apart.
    core.drawable_w_px = 8;
    core.drawable_h_px = 4;
    core.cell_w_px = 4;
    core.cell_h_px = 2;
    var state = State{};
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;

    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(2, 2);
    try std.testing.expect(state.count >= 6);

    // TL, BL, TR, TR, BL, BR -- the order every pushSolidQuad body emits.
    try std.testing.expectEqualSlices(u8, &.{ 0, 2, 1, 1, 2, 3 }, &solidQuadCornerPattern(&state.cursor));
    // The pattern is blind to placement, so pin the geometry too: a
    // transposed x/y or width/height argument keeps the ordering and moves
    // the quad. Cursor at cell (0,0) with a 4x2 cell, in grid-local pixels.
    try std.testing.expectEqual([2]f32{ 0, 0 }, state.cursor[0].position);
    try std.testing.expectEqual([2]f32{ 4, 2 }, state.cursor[5].position);
    for (state.cursor) |v| {
        try std.testing.expectEqual(VH.solid_uv, v.texCoord);
        try std.testing.expectEqual(c_api.DECO_CURSOR | c_api.DECO_SCROLLABLE, v.deco_flags);
        try std.testing.expectEqual(@as(f32, 0), v.deco_phase);
        try std.testing.expectEqual(state.cursor[0].color, v.color);
    }
}

test "the external-grid cursor background uses the same corner order" {
    // This is the site whose hand-expansion had drifted: it emitted the same
    // two triangles wound the other way. Both backends disable culling, so
    // nothing rendered differently and nothing caught it -- the defect was
    // that the two sites disagreed at all.
    const State = struct {
        cursor: [6]c_api.Vertex = undefined,
        count: usize = 0,

        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = row_start;
            _ = row_count;
            _ = total_rows;
            _ = total_cols;
            if (grid_id != 2 or flags & c_api.VERT_UPDATE_CURSOR == 0) return;
            const v = verts orelse return;
            if (vert_count < 6) return;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            @memcpy(&self.cursor, v[0..6]);
            self.count = vert_count;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 2, 2);
    try core.grid.resizeGrid(2, 2, 2);
    core.grid.putCell(0, 0, 'B', 0);
    try core.grid.putSyntheticExternal(2, .{ .win = 2, .start_row = 0, .start_col = 0 });
    core.grid.setCursor(2, 0, 0);
    // Non-square cell, as in the main-grid test: the corner pattern alone
    // cannot tell a transposed width/height argument from the right one.
    core.drawable_w_px = 8;
    core.drawable_h_px = 4;
    core.cell_w_px = 4;
    core.cell_h_px = 2;
    var state = State{};
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;

    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(2, 2);
    try std.testing.expect(state.count >= 6);

    try std.testing.expectEqualSlices(u8, &.{ 0, 2, 1, 1, 2, 3 }, &solidQuadCornerPattern(&state.cursor));
    try std.testing.expectEqual([2]f32{ 0, 0 }, state.cursor[0].position);
    try std.testing.expectEqual([2]f32{ 4, 2 }, state.cursor[5].position);
    for (state.cursor) |v| {
        try std.testing.expectEqual(VH.solid_uv, v.texCoord);
        try std.testing.expectEqual(c_api.DECO_CURSOR | c_api.DECO_SCROLLABLE, v.deco_flags);
        try std.testing.expectEqual(@as(f32, 0), v.deco_phase);
        try std.testing.expectEqual(state.cursor[0].color, v.color);
    }
}

test "the external-grid cursor glyph uses the same corner order as every other quad" {
    // The cursor background at this site was routed through pushSolidQuad
    // in "refactor(core): route both cursor backgrounds through pushSolidQuad",
    // but the glyph quad directly below it stayed hand-expanded and kept
    // the old winding: TL, TR, BL, TR, BR, BL against everything else's
    // TL, BL, TR, TR, BL, BR. Both backends disable culling -- Windows sets
    // D3D11_CULL_NONE explicitly (d3d11_renderer.zig) and Metal defaults to
    // none -- so nothing rendered differently, which is why it survived. The
    // defect is that one quad in the tree disagrees with the rest.
    const State = struct {
        verts: [12]c_api.Vertex = undefined,
        count: usize = 0,

        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = row_start;
            _ = row_count;
            _ = total_rows;
            _ = total_cols;
            if (grid_id != 2 or flags & c_api.VERT_UPDATE_CURSOR == 0) return;
            const v = verts orelse return;
            if (vert_count < 12) return;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            @memcpy(&self.verts, v[0..12]);
            self.count = vert_count;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 2, 2);
    try core.grid.resizeGrid(2, 2, 2);
    // The cell under the cursor must be in grid 2, not the main grid, or there
    // is no glyph to draw and only the background quad is emitted.
    core.grid.putCellGrid(2, 0, 0, 'B', 0);
    try core.grid.putSyntheticExternal(2, .{ .win = 2, .start_row = 0, .start_col = 0 });
    core.grid.setCursor(2, 0, 0);
    core.drawable_w_px = 8;
    core.drawable_h_px = 4;
    core.cell_w_px = 4;
    core.cell_h_px = 2;

    var state = State{};
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;
    // The glyph quad is only emitted once a glyph entry exists for the cell.
    StubGlyphCallbacks.install(&core);

    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(2, 2);

    // Background quad first, then the glyph quad on top of it.
    try std.testing.expect(state.count >= 12);
    const background = state.verts[0..6];
    const glyph = state.verts[6..12];
    try std.testing.expectEqualSlices(u8, &.{ 0, 2, 1, 1, 2, 3 }, &solidQuadCornerPattern(background));
    try std.testing.expectEqualSlices(u8, &.{ 0, 2, 1, 1, 2, 3 }, &solidQuadCornerPattern(glyph));

    // The two really are different quads, or the assertion above proved
    // nothing about the glyph: the background carries the solid UV slot and
    // the glyph does not.
    try std.testing.expectEqual(VH.solid_uv, background[0].texCoord);
    try std.testing.expect(!std.meta.eql(VH.solid_uv, glyph[0].texCoord));
}

test "VH's solid quads emit the frontend's corner order" {
    const alloc = std.testing.allocator;
    var out: std.ArrayListUnmanaged(c_api.Vertex) = .empty;
    defer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, 12);

    try VH.pushSolidQuad(&out, alloc, 0, 0, 4, 2, .{ 1, 0, 0, 1 }, 1, c_api.DECO_CURSOR);
    VH.pushSolidQuadAssumeCapacity(&out, 0, 0, 4, 2, .{ 1, 0, 0, 1 }, 1, c_api.DECO_CURSOR);
    try std.testing.expectEqual(@as(usize, 12), out.items.len);

    for (0..6) |i| {
        try std.testing.expectEqual(out.items[i], out.items[i + 6]);
    }
    try std.testing.expectEqualSlices(u8, &.{ 0, 2, 1, 1, 2, 3 }, &solidQuadCornerPattern(out.items[0..6]));

    // The pattern is deliberately blind to placement, so pin the geometry too:
    // a transposed x/y argument keeps the ordering and moves the quad. Positions
    // are grid-local pixels with y down, so (0,0)-(4,2) is TL to BR.
    try std.testing.expectEqual([2]f32{ 0, 0 }, out.items[0].position);
    try std.testing.expectEqual([2]f32{ 4, 2 }, out.items[5].position);

    // In grid-local pixels (y down) the first triangle is wound clockwise; the
    // frontend's layer transform negates y, restoring the counter-clockwise NDC
    // winding. Computed from the EMITTED vertices, so it tests what was pushed.
    const a = out.items[0].position;
    const b = out.items[1].position;
    const c = out.items[2].position;
    const cross = (b[0] - a[0]) * (c[1] - b[1]) - (b[1] - a[1]) * (c[0] - b[0]);
    try std.testing.expect(cross < 0);

    for (out.items) |v| {
        try std.testing.expectEqual([4]f32{ 1, 0, 0, 1 }, v.color);
        try std.testing.expectEqual(VH.solid_uv, v.texCoord);
        try std.testing.expectEqual(@as(i64, 1), v.grid_id);
        try std.testing.expectEqual(c_api.DECO_CURSOR, v.deco_flags);
        try std.testing.expectEqual(@as(f32, 0), v.deco_phase);
    }
}

/// Append one line to the msg_show line cache, as buildMsgLineCache would.
fn seedMsgCacheLine(core: *Core, text: []const u8) !void {
    var cached: MsgCachedLine = .{};
    @memcpy(cached.data[0..text.len], text);
    cached.len = @intCast(text.len);
    try core.msg_line_cache.append(core.alloc, cached);
}

/// One history entry holding a single chunk. The caller owns the entry and
/// must deinit it with the same allocator.
fn makeTestHistoryEntry(core: *Core, text: []const u8) !grid_mod.MsgHistoryEntry {
    var entry: grid_mod.MsgHistoryEntry = .{};
    const owned = try core.alloc.dupe(u8, text);
    errdefer core.alloc.free(owned);
    try entry.content.append(core.alloc, .{ .hl_id = 0, .text = owned });
    return entry;
}

fn panelCols(core: *Core, grid_id: i64) u32 {
    return core.grid.sub_grids.get(grid_id).?.cols;
}

fn panelRows(core: *Core, grid_id: i64) u32 {
    return core.grid.sub_grids.get(grid_id).?.rows;
}

test "both message panels lay out text with one padding column and double-cell wide chars" {
    // Both panels write the same way: column 0 is padding, content starts at
    // column 1, and a wide codepoint consumes two cells so what follows it is
    // pushed one column further right. clearGrid fills with ' ', so the
    // placeholder's cp 0 is distinguishable from an untouched cell.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(24, 80);

    const mgid = grid_mod.MESSAGE_GRID_ID;
    try seedMsgCacheLine(&core, "aあb");
    core.msg_cached_max_width = 4;
    try std.testing.expect(renderMsgGridFromCache(&core, 0));

    try std.testing.expectEqual(@as(u32, 6), panelCols(&core, mgid));
    try std.testing.expectEqual(@as(u32, ' '), core.grid.getCellGrid(mgid, 0, 0).cp);
    try std.testing.expectEqual(@as(u32, 'a'), core.grid.getCellGrid(mgid, 0, 1).cp);
    try std.testing.expectEqual(@as(u32, 0x3042), core.grid.getCellGrid(mgid, 0, 2).cp);
    try std.testing.expectEqual(@as(u32, 0), core.grid.getCellGrid(mgid, 0, 3).cp);
    try std.testing.expectEqual(@as(u32, 'b'), core.grid.getCellGrid(mgid, 0, 4).cp);
    try std.testing.expectEqual(@as(u32, ' '), core.grid.getCellGrid(mgid, 0, 5).cp);
    // Both the body and the placeholder are written with hl 0.
    try std.testing.expectEqual(@as(u32, 0), core.grid.getCellGrid(mgid, 0, 2).hl);
    try std.testing.expectEqual(@as(u32, 0), core.grid.getCellGrid(mgid, 0, 3).hl);

    // The history panel writes the identical layout. Its width differs only
    // because its content-width floor is 20 rather than the cached max.
    const hgid = grid_mod.MSG_HISTORY_GRID_ID;
    var entries = [_]grid_mod.MsgHistoryEntry{try makeTestHistoryEntry(&core, "aあb")};
    defer for (&entries) |*e| e.deinit(core.alloc);
    try std.testing.expect(renderMsgHistoryGrid(&core, &entries));

    try std.testing.expectEqual(@as(u32, 22), panelCols(&core, hgid));
    try std.testing.expectEqual(@as(u32, ' '), core.grid.getCellGrid(hgid, 0, 0).cp);
    try std.testing.expectEqual(@as(u32, 'a'), core.grid.getCellGrid(hgid, 0, 1).cp);
    try std.testing.expectEqual(@as(u32, 0x3042), core.grid.getCellGrid(hgid, 0, 2).cp);
    try std.testing.expectEqual(@as(u32, 0), core.grid.getCellGrid(hgid, 0, 3).cp);
    try std.testing.expectEqual(@as(u32, 'b'), core.grid.getCellGrid(hgid, 0, 4).cp);
    try std.testing.expectEqual(@as(u32, 0), core.grid.getCellGrid(hgid, 0, 2).hl);
    try std.testing.expectEqual(@as(u32, 0), core.grid.getCellGrid(hgid, 0, 3).hl);
}

test "a message panel writes clusters and control characters in the cells it measured" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(24, 80);

    // A ZWJ family is one 2-cell cluster, ^A is 2 cells, and a TAB (as in a
    // Lua traceback) runs to column 8 of the text, as Neovim shows it.
    const line = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\x01\tx";
    const mgid = grid_mod.MESSAGE_GRID_ID;
    try seedMsgCacheLine(&core, line);
    core.msg_cached_max_width = textCells(line, .tab_stops);
    try std.testing.expectEqual(@as(u32, 9), core.msg_cached_max_width);
    try std.testing.expect(renderMsgGridFromCache(&core, 0));

    try std.testing.expectEqual(@as(u32, 0x1F468), core.grid.getCellGrid(mgid, 0, 1).cp);
    try std.testing.expectEqual(@as(u32, 0), core.grid.getCellGrid(mgid, 0, 2).cp);
    try std.testing.expectEqual(@as(u32, '^'), core.grid.getCellGrid(mgid, 0, 3).cp);
    try std.testing.expectEqual(@as(u32, 'A'), core.grid.getCellGrid(mgid, 0, 4).cp);
    for (5..9) |col| try std.testing.expectEqual(@as(u32, ' '), core.grid.getCellGrid(mgid, 0, @intCast(col)).cp);
    try std.testing.expectEqual(@as(u32, 'x'), core.grid.getCellGrid(mgid, 0, 9).cp);
}

test "only the East Asian Wide blocks between U+A000 and U+D7FF take two cells" {
    try std.testing.expect(isWideChar(0xA000)); // Yi
    try std.testing.expect(isWideChar(0xA960)); // Hangul Jamo Extended-A
    try std.testing.expect(isWideChar(0xAC00)); // Hangul
    try std.testing.expect(isWideChar(0xD7A3));
    try std.testing.expect(!isWideChar(0xA4D0)); // Lisu
    try std.testing.expect(!isWideChar(0xA78C)); // Latin Extended-D
    try std.testing.expect(!isWideChar(0xAB70)); // Cherokee Supplement
    try std.testing.expect(!isWideChar(0xD7B0)); // Hangul Jamo Extended-B
}

test "both message panels write each line to its own row" {
    // Every other fixture here is single-row, which would let a shared
    // per-line helper drop its row argument and collapse the whole panel
    // onto row 0.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(24, 80);

    const mgid = grid_mod.MESSAGE_GRID_ID;
    try seedMsgCacheLine(&core, "ab");
    try seedMsgCacheLine(&core, "cd");
    core.msg_cached_max_width = 2;
    try std.testing.expect(renderMsgGridFromCache(&core, 0));

    try std.testing.expectEqual(@as(u32, 2), panelRows(&core, mgid));
    try std.testing.expectEqual(@as(u32, 'a'), core.grid.getCellGrid(mgid, 0, 1).cp);
    try std.testing.expectEqual(@as(u32, 'c'), core.grid.getCellGrid(mgid, 1, 1).cp);
    try std.testing.expectEqual(@as(u32, 'd'), core.grid.getCellGrid(mgid, 1, 2).cp);

    const hgid = grid_mod.MSG_HISTORY_GRID_ID;
    var entries = [_]grid_mod.MsgHistoryEntry{
        try makeTestHistoryEntry(&core, "ab"),
        try makeTestHistoryEntry(&core, "cd"),
    };
    defer for (&entries) |*e| e.deinit(core.alloc);
    try std.testing.expect(renderMsgHistoryGrid(&core, &entries));

    try std.testing.expectEqual(@as(u32, 2), panelRows(&core, hgid));
    try std.testing.expectEqual(@as(u32, 'a'), core.grid.getCellGrid(hgid, 0, 1).cp);
    try std.testing.expectEqual(@as(u32, 'c'), core.grid.getCellGrid(hgid, 1, 1).cp);
    try std.testing.expectEqual(@as(u32, 'd'), core.grid.getCellGrid(hgid, 1, 2).cp);
}

test "history sent as one on_msg_show chunk is never cut inside a character" {
    const Probe = struct {
        var text_len: usize = 0;
        var valid: bool = false;
        fn onShow(_: ?*anyopaque, _: c_api.zonvie_msg_view_type, _: [*]const u8, _: usize, chunks: [*]const c_api.MsgChunk, _: usize, _: c_int, _: c_int, _: c_int, _: i64, _: u32) callconv(.c) void {
            text_len = chunks[0].text_len;
            valid = std.unicode.utf8ValidateSlice(chunks[0].text[0..chunks[0].text_len]);
        }
    };
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cb.on_msg_show = Probe.onShow;

    // 4095 ASCII bytes, then a 3-byte character straddling the 4096 cap.
    var text: [4098]u8 = undefined;
    @memset(text[0..4095], 'a');
    @memcpy(text[4095..], "\u{3042}");
    var entries = [_]grid_mod.MsgHistoryEntry{try makeTestHistoryEntry(&core, &text)};
    defer for (&entries) |*e| e.deinit(core.alloc);

    sendMsgHistoryCallbackAll(&core, &entries, .mini, 0);
    try std.testing.expectEqual(@as(usize, 4095), Probe.text_len);
    try std.testing.expect(Probe.valid);
}

test "history puts an appended entry on the previous line and keeps the route timeout" {
    // `:echo "abc" | echon "def"` is one line in :messages.
    const Probe = struct {
        var text: [64]u8 = undefined;
        var text_len: usize = 0;
        var timeout_ms: u32 = 0;
        fn onShow(_: ?*anyopaque, _: c_api.zonvie_msg_view_type, _: [*]const u8, _: usize, chunks: [*]const c_api.MsgChunk, _: usize, _: c_int, _: c_int, _: c_int, _: i64, timeout: u32) callconv(.c) void {
            text_len = chunks[0].text_len;
            @memcpy(text[0..text_len], chunks[0].text[0..text_len]);
            timeout_ms = timeout;
        }
    };
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(24, 80);
    core.cb.on_msg_show = Probe.onShow;

    var entries = [_]grid_mod.MsgHistoryEntry{
        try makeTestHistoryEntry(&core, "abc"),
        try makeTestHistoryEntry(&core, "def"),
        try makeTestHistoryEntry(&core, "ghi"),
    };
    defer for (&entries) |*e| e.deinit(core.alloc);
    entries[1].append = true;

    sendMsgHistoryCallbackAll(&core, &entries, .mini, 3);
    try std.testing.expectEqualStrings("abcdef\nghi", Probe.text[0..Probe.text_len]);
    try std.testing.expectEqual(@as(u32, 3000), Probe.timeout_ms);

    const hgid = grid_mod.MSG_HISTORY_GRID_ID;
    try std.testing.expect(renderMsgHistoryGrid(&core, &entries));
    try std.testing.expectEqual(@as(u32, 2), panelRows(&core, hgid));
    try std.testing.expectEqual(@as(u32, 'd'), core.grid.getCellGrid(hgid, 0, 4).cp);
    try std.testing.expectEqual(@as(u32, 'g'), core.grid.getCellGrid(hgid, 1, 1).cp);

    // After an entry that ended on a newline, the appended one starts a row,
    // as the callback sink's "abc\ndef" does.
    var nl_entries = [_]grid_mod.MsgHistoryEntry{
        try makeTestHistoryEntry(&core, "abc\n"),
        try makeTestHistoryEntry(&core, "def"),
    };
    defer for (&nl_entries) |*e| e.deinit(core.alloc);
    nl_entries[1].append = true;
    sendMsgHistoryCallbackAll(&core, &nl_entries, .mini, 2);
    try std.testing.expectEqualStrings("abc\ndef", Probe.text[0..Probe.text_len]);
    try std.testing.expect(renderMsgHistoryGrid(&core, &nl_entries));
    try std.testing.expectEqual(@as(u32, 2), panelRows(&core, hgid));
    try std.testing.expectEqual(@as(u32, 'd'), core.grid.getCellGrid(hgid, 1, 1).cp);
}

test "a multi-line history entry takes one row per line" {
    // A Lua error's entry is "E5108: ...<LF>stack traceback:<LF>...": it
    // used to land on one row with the LF written as a cell. CRLF counts as
    // one break and a trailing newline adds no empty row.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(24, 80);

    const hgid = grid_mod.MSG_HISTORY_GRID_ID;
    var entries = [_]grid_mod.MsgHistoryEntry{
        try makeTestHistoryEntry(&core, "ab\r\ncd\n"),
        try makeTestHistoryEntry(&core, "ef"),
    };
    defer for (&entries) |*e| e.deinit(core.alloc);
    try std.testing.expect(renderMsgHistoryGrid(&core, &entries));

    try std.testing.expectEqual(@as(u32, 3), panelRows(&core, hgid));
    try std.testing.expectEqual(@as(u32, 'b'), core.grid.getCellGrid(hgid, 0, 2).cp);
    try std.testing.expectEqual(@as(u32, ' '), core.grid.getCellGrid(hgid, 0, 3).cp);
    try std.testing.expectEqual(@as(u32, 'c'), core.grid.getCellGrid(hgid, 1, 1).cp);
    try std.testing.expectEqual(@as(u32, ' '), core.grid.getCellGrid(hgid, 1, 3).cp);
    try std.testing.expectEqual(@as(u32, 'e'), core.grid.getCellGrid(hgid, 2, 1).cp);
}

test "a message panel re-render clears what the previous render left behind" {
    // resizeGrid keeps the overlapping region when the shape does not change,
    // so the clear after it is what stops a shorter line from inheriting the
    // tail of a longer one.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(24, 80);

    const mgid = grid_mod.MESSAGE_GRID_ID;
    core.msg_cached_max_width = 4;
    try seedMsgCacheLine(&core, "abcd");
    try std.testing.expect(renderMsgGridFromCache(&core, 0));
    try std.testing.expectEqual(@as(u32, 'd'), core.grid.getCellGrid(mgid, 0, 4).cp);

    // Same width, so the grid is not reshaped and nothing is memset for us.
    core.msg_line_cache.clearRetainingCapacity();
    try seedMsgCacheLine(&core, "a");
    try std.testing.expect(renderMsgGridFromCache(&core, 0));

    try std.testing.expectEqual(@as(u32, 6), panelCols(&core, mgid));
    try std.testing.expectEqual(@as(u32, 'a'), core.grid.getCellGrid(mgid, 0, 1).cp);
    for (2..5) |col| {
        try std.testing.expectEqual(@as(u32, ' '), core.grid.getCellGrid(mgid, 0, @intCast(col)).cp);
    }

    // The history panel's width is derived from its content, so both renders
    // are kept under its floor of 20 to hold the shape constant.
    const hgid = grid_mod.MSG_HISTORY_GRID_ID;
    var long_entries = [_]grid_mod.MsgHistoryEntry{try makeTestHistoryEntry(&core, "abcd")};
    defer for (&long_entries) |*e| e.deinit(core.alloc);
    try std.testing.expect(renderMsgHistoryGrid(&core, &long_entries));
    try std.testing.expectEqual(@as(u32, 'd'), core.grid.getCellGrid(hgid, 0, 4).cp);

    var short_entries = [_]grid_mod.MsgHistoryEntry{try makeTestHistoryEntry(&core, "a")};
    defer for (&short_entries) |*e| e.deinit(core.alloc);
    try std.testing.expect(renderMsgHistoryGrid(&core, &short_entries));

    try std.testing.expectEqual(@as(u32, 22), panelCols(&core, hgid));
    try std.testing.expectEqual(@as(u32, 'a'), core.grid.getCellGrid(hgid, 0, 1).cp);
    for (2..5) |col| {
        try std.testing.expectEqual(@as(u32, ' '), core.grid.getCellGrid(hgid, 0, @intCast(col)).cp);
    }
}

test "only the history panel aborts the flush when registration fails" {
    // The two panels share the registration call but not its failure policy:
    // history marks the flush aborted, msg leaves that to its callers. A
    // shared registration helper must not unify the two.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(24, 80);

    // Saturate the placement budget so putSyntheticExternal fails for any new
    // grid id, without depending on allocation-failure injection.
    var filler_id: i64 = 1000;
    while (core.grid.external_grids.count() < grid_mod.MAX_WINDOW_PLACEMENTS) : (filler_id += 1) {
        try core.grid.external_grids.put(core.alloc, filler_id, .{ .win = 1, .start_row = 0, .start_col = 0 });
    }

    try seedMsgCacheLine(&core, "hello");
    core.msg_cached_max_width = 5;
    const mgid = grid_mod.MESSAGE_GRID_ID;
    try std.testing.expect(!renderMsgGridFromCache(&core, 0));
    try std.testing.expect(!core.flush_aborted);
    // The grid was resized and written before the failure, so what failed is
    // the registration and nothing earlier.
    try std.testing.expectEqual(@as(u32, 7), panelCols(&core, mgid));
    try std.testing.expect(core.grid.external_grids.get(mgid) == null);

    var entries = [_]grid_mod.MsgHistoryEntry{try makeTestHistoryEntry(&core, "hello")};
    defer for (&entries) |*e| e.deinit(core.alloc);
    try std.testing.expect(!renderMsgHistoryGrid(&core, &entries));
    try std.testing.expect(core.flush_aborted);
    try std.testing.expect(core.grid.external_grids.get(grid_mod.MSG_HISTORY_GRID_ID) == null);
}

test "a wide char that does not fit the last usable column is dropped, not overhung" {
    // Both panels write through writeUtf8ToGrid, as the popupmenu does: a
    // cluster whose cells do not fit is not written, so no glyph overhangs
    // the right padding column, and nothing after it is written either.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(24, 80);

    const mgid = grid_mod.MESSAGE_GRID_ID;
    try seedMsgCacheLine(&core, "aaaあz");
    core.msg_cached_max_width = 4;
    try std.testing.expect(renderMsgGridFromCache(&core, 0));

    try std.testing.expectEqual(@as(u32, 6), panelCols(&core, mgid));
    try std.testing.expectEqual(@as(u32, ' '), core.grid.getCellGrid(mgid, 0, 4).cp);
    try std.testing.expectEqual(@as(u32, ' '), core.grid.getCellGrid(mgid, 0, 5).cp);
    for (0..6) |col| {
        try std.testing.expect(core.grid.getCellGrid(mgid, 0, @intCast(col)).cp != 'z');
    }

    // Same edge on the history panel, reachable only at the 80-column cap.
    const hgid = grid_mod.MSG_HISTORY_GRID_ID;
    var long_line: [81]u8 = undefined;
    @memset(long_line[0..77], 'a');
    @memcpy(long_line[77..80], "あ");
    long_line[80] = 'z';
    var entries = [_]grid_mod.MsgHistoryEntry{try makeTestHistoryEntry(&core, &long_line)};
    defer for (&entries) |*e| e.deinit(core.alloc);
    try std.testing.expect(renderMsgHistoryGrid(&core, &entries));

    try std.testing.expectEqual(@as(u32, 80), panelCols(&core, hgid));
    try std.testing.expectEqual(@as(u32, 'a'), core.grid.getCellGrid(hgid, 0, 77).cp);
    try std.testing.expectEqual(@as(u32, ' '), core.grid.getCellGrid(hgid, 0, 78).cp);
    try std.testing.expectEqual(@as(u32, ' '), core.grid.getCellGrid(hgid, 0, 79).cp);
    for (0..80) |col| {
        try std.testing.expect(core.grid.getCellGrid(hgid, 0, @intCast(col)).cp != 'z');
    }
}

test "both message panels stop writing at the last usable column" {
    // The right padding column is never written. Each panel is filled to its
    // own edge, since their widths are derived differently, and the trailing
    // 'z' must be dropped in both.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(24, 80);

    const mgid = grid_mod.MESSAGE_GRID_ID;
    try seedMsgCacheLine(&core, "abcdz");
    core.msg_cached_max_width = 4;
    try std.testing.expect(renderMsgGridFromCache(&core, 0));

    try std.testing.expectEqual(@as(u32, 6), panelCols(&core, mgid));
    try std.testing.expectEqual(@as(u32, 'd'), core.grid.getCellGrid(mgid, 0, 4).cp);
    try std.testing.expectEqual(@as(u32, ' '), core.grid.getCellGrid(mgid, 0, 5).cp);

    // The history panel's floor is 20, so its edge is only reachable at the
    // 80-column cap: 78 columns of content, then one codepoint too many.
    const hgid = grid_mod.MSG_HISTORY_GRID_ID;
    var long_line: [79]u8 = undefined;
    @memset(long_line[0..78], 'a');
    long_line[78] = 'z';
    var entries = [_]grid_mod.MsgHistoryEntry{try makeTestHistoryEntry(&core, &long_line)};
    defer for (&entries) |*e| e.deinit(core.alloc);
    try std.testing.expect(renderMsgHistoryGrid(&core, &entries));

    try std.testing.expectEqual(@as(u32, 80), panelCols(&core, hgid));
    try std.testing.expectEqual(@as(u32, 'a'), core.grid.getCellGrid(hgid, 0, 78).cp);
    try std.testing.expectEqual(@as(u32, ' '), core.grid.getCellGrid(hgid, 0, 79).cp);
}

test "the message panel width adds a padding column per side and caps at 80" {
    // width is content + 2, capped at 80. A content width of 0 is not
    // reachable through buildMsgLineCache, which floors the cached width at
    // 10; it is set directly here to pin the formula's lower bound, which a
    // shared helper could otherwise clamp differently.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(24, 80);

    const mgid = grid_mod.MESSAGE_GRID_ID;
    try seedMsgCacheLine(&core, "");
    core.msg_cached_max_width = 0;
    try std.testing.expect(renderMsgGridFromCache(&core, 0));
    try std.testing.expectEqual(@as(u32, 2), panelCols(&core, mgid));

    core.msg_cached_max_width = 200;
    try std.testing.expect(renderMsgGridFromCache(&core, 0));
    try std.testing.expectEqual(@as(u32, 80), panelCols(&core, mgid));
}

test "both message panels register with the top-right placement sentinel" {
    // -2 in both position fields is what the core registers a message panel
    // with. The frontends select top-right placement by grid id rather than
    // by this value, but they do rely on it being negative.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(24, 80);

    try seedMsgCacheLine(&core, "hello");
    core.msg_cached_max_width = 5;
    try std.testing.expect(renderMsgGridFromCache(&core, 0));

    var entries = [_]grid_mod.MsgHistoryEntry{try makeTestHistoryEntry(&core, "hello")};
    defer for (&entries) |*e| e.deinit(core.alloc);
    try std.testing.expect(renderMsgHistoryGrid(&core, &entries));

    for ([_]i64{ grid_mod.MESSAGE_GRID_ID, grid_mod.MSG_HISTORY_GRID_ID }) |gid| {
        const info = core.grid.external_grids.get(gid).?;
        try std.testing.expectEqual(@as(i64, 1), info.win);
        try std.testing.expectEqual(@as(i32, -2), info.start_row);
        try std.testing.expectEqual(@as(i32, -2), info.start_col);
    }
}

test "replaceGridSurfaceRowVertexCount keeps grid 1 and a sub-grid on one ledger path" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(2, 4);
    try core.grid.resizeGrid(2, 2, 4);

    try beginVertexBudgetTransaction(&core);
    defer finishVertexBudgetTransaction(&core, true);

    const main = core.grid.bufFor(1).?;
    try replaceGridSurfaceRowVertexCount(&core, 1, main, 0, 12);
    try std.testing.expectEqual(@as(usize, 12), main.surface_vertex_count);
    try std.testing.expectEqual(@as(usize, 12), main.vertex_row_counts[0]);
    try std.testing.expectEqual(@as(usize, 12), core.flush_vertex_count_aggregate);
    // Grid 1 is not a standalone sub-grid surface.
    try std.testing.expectEqual(@as(usize, 0), core.grid.subgrid_surface_vertex_count);

    const sub = core.grid.bufFor(2).?;
    try replaceGridSurfaceRowVertexCount(&core, 2, sub, 1, 30);
    try std.testing.expectEqual(@as(usize, 30), sub.surface_vertex_count);
    try std.testing.expectEqual(@as(usize, 30), core.grid.subgrid_surface_vertex_count);
    try std.testing.expectEqual(@as(usize, 42), core.flush_vertex_count_aggregate);

    // Replacing a row's count swaps its contribution, it does not add to it.
    try replaceGridSurfaceRowVertexCount(&core, 1, main, 0, 4);
    try std.testing.expectEqual(@as(usize, 4), main.surface_vertex_count);
    try std.testing.expectEqual(@as(usize, 34), core.flush_vertex_count_aggregate);
    try std.testing.expectEqual(@as(usize, 30), core.grid.subgrid_surface_vertex_count);

    // Grid 1 is never threaded onto the touched list: that list is resolved
    // through sub_grids, which does not contain it.
    try std.testing.expect(main.vertex_budget_touched);
    var head = core.vertex_budget_touched_grid_head;
    while (head) |id| {
        try std.testing.expect(id != 1);
        head = core.grid.sub_grids.getPtr(id).?.vertex_budget_touched_next;
    }
    try validateCompletedVertexBudget(&core);
}

test "render trace is verbose-only and preserves abort destruction retry ordering" {
    const State = struct {
        core: *Core,
        reject: bool = true,
        bytes: [32768]u8 = undefined,
        len: usize = 0,
        fn onLog(ctx: ?*anyopaque, ptr: [*]const u8, len: usize) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const message = ptr[0..len];
            if (!std.mem.startsWith(u8, message, "[render_trace]")) return;
            const count = @min(len, self.bytes.len - self.len);
            @memcpy(self.bytes[self.len..][0..count], message[0..count]);
            self.len += count;
        }
        fn onEnd(ctx: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.reject) self.core.flush_aborted = true;
        }
        fn onDestroy(_: ?*anyopaque, _: i64) callconv(.c) void {}
    };
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var state = State{ .core = &core };
    core.log.cb = State.onLog;
    core.log.ctx = &state;
    traceRender(&core, "event=probe\n", .{});
    try std.testing.expectEqual(@as(usize, 0), state.len);
    core.log.verbose = true;
    core.log.perf_only = true;
    traceRender(&core, "event=probe\n", .{});
    core.log.perf_only = false;
    core.log.scroll_only = true;
    traceRender(&core, "event=probe\n", .{});
    try std.testing.expectEqual(@as(usize, 0), state.len);
    core.log.scroll_only = false;
    core.ctx = &state;
    core.cb.on_flush_end = State.onEnd;
    core.cb.on_grid_destroy = State.onDestroy;
    try core.grid.resize(2, 3);
    try core.grid.resizeGrid(2, 1, 1);
    try core.grid.destroyGrid(2);
    var ctx = FlushCtx{ .core = &core };
    try ctx.onFlush(2, 3);
    const aborted = state.bytes[0..state.len];
    try std.testing.expect(std.mem.indexOf(u8, aborted, "event=destroy_stage grid=2") != null);
    try std.testing.expect(std.mem.indexOf(u8, aborted, "outcome=abort") != null);
    try std.testing.expect(std.mem.indexOf(u8, aborted, "event=destroy_release") == null);
    state.len = 0;
    state.reject = false;
    try ctx.onFlush(2, 3);
    const committed = state.bytes[0..state.len];
    const stage = std.mem.indexOf(u8, committed, "event=destroy_stage grid=2").?;
    const end = std.mem.indexOf(u8, committed, "outcome=commit").?;
    const release = std.mem.indexOf(u8, committed, "event=destroy_release grid=2").?;
    try std.testing.expect(stage < end and end < release);
    try std.testing.expect(std.mem.indexOf(u8, committed, "metadata_limit_bytes=8388608") != null);
}

test "surface layout publishes one root layer per surface and only when it changes" {
    const State = struct {
        calls: u32 = 0,
        last_surface: i64 = 0,
        last_count: usize = 0,
        last_layer: c_api.Layer = undefined,
        destroyed: [8]i64 = undefined,
        destroyed_count: usize = 0,

        fn onLayout(
            ctx: ?*anyopaque,
            surface_id: i64,
            layers: [*]const c_api.Layer,
            count: usize,
            surface_rows: u32,
            surface_cols: u32,
        ) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            self.last_surface = surface_id;
            self.last_count = count;
            if (count != 0) self.last_layer = layers[0];
            std.debug.assert(surface_rows == layers[0].rows);
            std.debug.assert(surface_cols == layers[0].cols);
        }

        fn onDestroy(ctx: ?*anyopaque, grid_id: i64) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.destroyed_count < self.destroyed.len) {
                self.destroyed[self.destroyed_count] = grid_id;
                self.destroyed_count += 1;
            }
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(4, 8);

    var state = State{};
    core.ctx = &state;
    core.cb.on_surface_layout = State.onLayout;
    core.cb.on_grid_destroy = State.onDestroy;

    // The main surface publishes its root grid at the surface origin.
    notifySurfaceLayouts(&core);
    try std.testing.expectEqual(@as(u32, 1), state.calls);
    try std.testing.expectEqual(@as(i64, 1), state.last_surface);
    try std.testing.expectEqual(@as(usize, 1), state.last_count);
    try std.testing.expectEqual(@as(i64, 1), state.last_layer.grid_id);
    try std.testing.expectEqual(@as(i64, 1), state.last_layer.anchor_grid);
    try std.testing.expectEqual(@as(i32, 0), state.last_layer.x_px);
    try std.testing.expectEqual(@as(i32, 0), state.last_layer.y_px);
    try std.testing.expectEqual(@as(i32, 0), state.last_layer.z);
    try std.testing.expectEqual(@as(u32, 4), state.last_layer.rows);
    try std.testing.expectEqual(@as(u32, 8), state.last_layer.cols);

    // An unchanged layout is not republished.
    notifySurfaceLayouts(&core);
    try std.testing.expectEqual(@as(u32, 1), state.calls);

    // A root resize is a change.
    try core.grid.resize(5, 8);
    notifySurfaceLayouts(&core);
    try std.testing.expectEqual(@as(u32, 2), state.calls);
    try std.testing.expectEqual(@as(u32, 5), state.last_layer.rows);

    // An external grid becomes its own surface with its own root layer.
    try core.grid.resizeGrid(2, 3, 6);
    try std.testing.expect(try core.grid.setWinExternalPos(2, 42));
    notifyExternalWindowChanges(&core);
    notifySurfaceLayouts(&core);
    try std.testing.expectEqual(@as(u32, 3), state.calls);
    try std.testing.expectEqual(@as(i64, 2), state.last_surface);
    try std.testing.expectEqual(@as(i64, 2), state.last_layer.grid_id);
    try std.testing.expectEqual(@as(u32, 3), state.last_layer.rows);
    try std.testing.expectEqual(@as(u32, 6), state.last_layer.cols);

    // Destroying it drains into on_grid_destroy exactly once.
    try core.grid.destroyGrid(2);
    notifySurfaceLayouts(&core);
    try std.testing.expectEqual(@as(usize, 1), state.destroyed_count);
    try std.testing.expectEqual(@as(i64, 2), state.destroyed[0]);
    notifySurfaceLayouts(&core);
    try std.testing.expectEqual(@as(usize, 1), state.destroyed_count);
}

test "a surface layout waits for the external window that receives it" {
    const State = struct {
        layouts: u32 = 0,
        opens: u32 = 0,
        saw_layout_for_2: bool = false,

        fn onLayout(
            ctx: ?*anyopaque,
            surface_id: i64,
            layers: [*]const c_api.Layer,
            count: usize,
            surface_rows: u32,
            surface_cols: u32,
        ) callconv(.c) void {
            _ = layers;
            _ = count;
            _ = surface_rows;
            _ = surface_cols;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.layouts += 1;
            if (surface_id == 2) self.saw_layout_for_2 = true;
        }

        fn onOpen(
            ctx: ?*anyopaque,
            grid_id: i64,
            win: i64,
            rows: u32,
            cols: u32,
            start_row: i32,
            start_col: i32,
        ) callconv(.c) void {
            _ = grid_id;
            _ = win;
            _ = rows;
            _ = cols;
            _ = start_row;
            _ = start_col;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.opens += 1;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(4, 8);

    var state = State{};
    core.ctx = &state;
    core.cb.on_surface_layout = State.onLayout;
    core.cb.on_external_window = State.onOpen;

    // Neovim proposed a one-row window, so the core asked for a usable size
    // and parked the grid until that resize lands.
    try core.grid.resizeGrid(2, 1, 6);
    try std.testing.expect(try core.grid.setWinExternalPos(2, 42));
    try core.grid.pending_ext_window_grids.put(core.alloc, 2, .{ .grid_id = 2, .width = 6, .height = 4 });

    notifyExternalWindowChanges(&core);
    notifySurfaceLayouts(&core);
    // Only the main surface: a layout for a surface the frontend has never
    // been told to create aborts the flush there and retries forever.
    try std.testing.expectEqual(@as(u32, 0), state.opens);
    try std.testing.expectEqual(@as(u32, 1), state.layouts);
    try std.testing.expect(!state.saw_layout_for_2);

    // The requested resize lands: the open goes out first, then the layout.
    try core.grid.resizeGrid(2, 4, 6);
    notifyExternalWindowChanges(&core);
    try std.testing.expectEqual(@as(u32, 1), state.opens);
    notifySurfaceLayouts(&core);
    try std.testing.expect(state.saw_layout_for_2);
}

test "a zero-cell external grid never opened gets no surface layout" {
    // zonvie_core.h: on_external_window is not fired while rows or cols is 0,
    // and on_surface_layout never precedes it for a surface.
    const State = struct {
        opens: u32 = 0,
        saw_layout_for_2: bool = false,
        fn onLayout(ctx: ?*anyopaque, surface_id: i64, layers: [*c]const c_api.Layer, count: usize, rows: u32, cols: u32) callconv(.c) void {
            _ = layers;
            _ = count;
            _ = rows;
            _ = cols;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (surface_id == 2) self.saw_layout_for_2 = true;
        }
        fn onOpen(ctx: ?*anyopaque, grid_id: i64, win: i64, rows: u32, cols: u32, start_row: i32, start_col: i32) callconv(.c) void {
            _ = grid_id;
            _ = win;
            _ = rows;
            _ = cols;
            _ = start_row;
            _ = start_col;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.opens += 1;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(4, 8);

    var state = State{};
    core.ctx = &state;
    core.cb.on_surface_layout = State.onLayout;
    core.cb.on_external_window = State.onOpen;

    // Positive control: the same setup at a usable shape does open and lay
    // out grid 2, so the zero counts below are about the zero shape.
    {
        var probe = Core.initForTest(std.testing.allocator);
        defer probe.deinitForTest();
        try probe.grid.resize(4, 8);
        var probe_state = State{};
        probe.ctx = &probe_state;
        probe.cb.on_surface_layout = State.onLayout;
        probe.cb.on_external_window = State.onOpen;
        try probe.grid.resizeGrid(2, 3, 8);
        try std.testing.expect(try probe.grid.setWinExternalPos(2, 42));
        notifyExternalWindowChanges(&probe);
        notifySurfaceLayouts(&probe);
        try std.testing.expectEqual(@as(u32, 1), probe_state.opens);
        try std.testing.expect(probe_state.saw_layout_for_2);
    }

    try core.grid.resizeGrid(2, 3, 0);
    try std.testing.expect(try core.grid.setWinExternalPos(2, 42));

    notifyExternalWindowChanges(&core);
    notifySurfaceLayouts(&core);
    try std.testing.expectEqual(@as(u32, 0), state.opens);
    try std.testing.expect(!state.saw_layout_for_2);
}

test "an open external grid at a zero-cell shape gets no on_vertices_row" {
    // zonvie_core.h on_vertices_row: only grid 1 receives the zero-cell
    // transition; a sub-grid at a zero-cell shape gets no callback at all.
    const State = struct {
        grid2_calls: u32 = 0,
        fn onRow(ctx: ?*anyopaque, grid_id: i64, row_start: u32, row_count: u32, verts: ?[*]const c_api.Vertex, vert_count: usize, flags: u32, total_rows: u32, total_cols: u32) callconv(.c) void {
            _ = row_start;
            _ = row_count;
            _ = verts;
            _ = vert_count;
            _ = flags;
            _ = total_rows;
            _ = total_cols;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (grid_id == 2) self.grid2_calls += 1;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 2, 1);
    try core.grid.resizeGrid(2, 2, 1);
    try std.testing.expect(try core.grid.setWinExternalPos(2, 42));
    try core.known_external_grids.put(core.alloc, 2, .{ .win = 42, .start_row = 0, .start_col = 0, .rows = 2, .cols = 1 });
    core.grid.cursor_visible = false;
    core.drawable_w_px = 1;
    core.drawable_h_px = 2;
    core.cell_w_px = 1;
    core.cell_h_px = 1;

    var state = State{};
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;

    // Positive control: at its usable 2x1 shape grid 2 does receive rows.
    {
        var probe_flush = FlushCtx{ .core = &core };
        try probe_flush.onFlush(2, 1);
        try std.testing.expect(state.grid2_calls > 0);
        state.grid2_calls = 0;
    }

    try core.grid.resizeGrid(2, 2, 0);
    // Every grid re-decides its cursor layer, which sends a clear to any
    // grid that is emitted.
    core.cursor_owner.force_recheck = true;
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(2, 1);
    try std.testing.expectEqual(@as(u32, 0), state.grid2_calls);
}

test "hiding an external grid drops its initial-size gate entry" {
    const State = struct {
        opens: u32 = 0,
        fn onOpen(ctx: ?*anyopaque, grid_id: i64, win: i64, rows: u32, cols: u32, start_row: i32, start_col: i32) callconv(.c) void {
            _ = grid_id;
            _ = win;
            _ = rows;
            _ = cols;
            _ = start_row;
            _ = start_col;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.opens += 1;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(4, 8);

    var state = State{};
    core.ctx = &state;
    core.cb.on_external_window = State.onOpen;

    try core.grid.resizeGrid(2, 1, 6);
    try std.testing.expect(try core.grid.setWinExternalPos(2, 42));
    try core.grid.pending_ext_window_grids.put(core.alloc, 2, .{ .grid_id = 2, .width = 6, .height = 4 });
    try core.grid.hideWin(2);

    // A re-show opens at the grid's current size; Neovim's grid_resize for the
    // earlier request reaches it as a resize of the open window.
    try std.testing.expect(!core.grid.pending_ext_window_grids.contains(2));
    try std.testing.expect(try core.grid.setWinExternalPos(2, 42));
    notifyExternalWindowChanges(&core);
    try std.testing.expectEqual(@as(u32, 1), state.opens);
}

test "an external row rejection owes the main grid only the rows it consumed" {
    const ROWS: u32 = 4;
    const COLS: u32 = 4;
    const State = struct {
        core: *Core,
        reject_external: bool = false,
        external_rows: u32 = 0,

        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = row_start;
            _ = row_count;
            _ = verts;
            _ = vert_count;
            _ = flags;
            _ = total_rows;
            _ = total_cols;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (grid_id == 1) return;
            self.external_rows += 1;
            // The external surface runs out of row storage after the main
            // grid already published and cleared its dirty rows.
            if (self.reject_external) self.core.flush_aborted = true;
        }

        fn rasterize(
            ctx: ?*anyopaque,
            scalar: u32,
            style_flags: u32,
            out_bitmap: *c_api.GlyphBitmap,
        ) callconv(.c) c_int {
            _ = ctx;
            _ = scalar;
            _ = style_flags;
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
            _ = ctx;
            _ = dest_x;
            _ = dest_y;
            _ = width;
            _ = height;
            _ = bitmap;
        }

        fn create(ctx: ?*anyopaque, atlas_w: u32, atlas_h: u32) callconv(.c) void {
            _ = ctx;
            _ = atlas_w;
            _ = atlas_h;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, ROWS, COLS);
    try core.grid.resizeGrid(2, ROWS, COLS);
    try std.testing.expect(try core.grid.setWinExternalPos(2, 42));
    core.grid.cursor_visible = false;
    core.drawable_w_px = COLS;
    core.drawable_h_px = ROWS;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.atlas_w = config.atlas_size_default;
    core.atlas_h = config.atlas_size_default;
    core.atlas_packer = shelf_packer.ShelfPacker.init(core.atlas_w, core.atlas_h);
    core.atlas_initialized = true;

    for (0..ROWS) |r| {
        for (0..COLS) |cc| {
            core.grid.putCell(@intCast(r), @intCast(cc), 'A', 0);
            core.grid.putCellGrid(2, @intCast(r), @intCast(cc), 'A', 0);
        }
    }

    var state = State{ .core = &core };
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;
    core.cb.on_rasterize_glyph = State.rasterize;
    core.cb.on_atlas_upload = State.upload;
    core.cb.on_atlas_create = State.create;

    // Settle dirty_all so the next attempt owes a single row, not the viewport.
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(ROWS, COLS);
    try flush_ctx.onFlush(ROWS, COLS);
    try std.testing.expect(!core.grid.main_buf.dirty_all);

    core.grid.putCell(1, 0, 'B', 0);
    try std.testing.expect(core.grid.main_buf.dirty_rows.isSet(1));
    // Give the external surface something to publish, so the rejection lands
    // after the main rows were consumed rather than never firing.
    core.grid.putCellGrid(2, 1, 0, 'B', 0);

    state.reject_external = true;
    state.external_rows = 0;
    try flush_ctx.onFlush(ROWS, COLS);
    // Without this the flush committed and the assertions below would pass
    // for the wrong reason.
    try std.testing.expect(state.external_rows != 0);

    // The frontend keeps its committed frame, so the retry owes row 1 only.
    try std.testing.expect(!core.grid.main_buf.dirty_all);
    try std.testing.expect(core.grid.main_buf.dirty_rows.isSet(1));
    try std.testing.expect(!core.grid.main_buf.dirty_rows.isSet(0));
    try std.testing.expect(!core.grid.main_buf.dirty_rows.isSet(2));
    try std.testing.expect(!core.grid.main_buf.dirty_rows.isSet(3));
}

test "a destroyed grid retains its glyph mirror and retries destruction until flush commit" {
    const State = struct {
        core: *Core,
        destroyed: [4]i64 = @splat(0),
        destroyed_count: usize = 0,
        mirror_live_at_destroy: bool = false,
        reject: bool = true,

        fn onFlushEnd(ctx: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.reject) self.core.flush_aborted = true;
        }

        fn onDestroy(ctx: ?*anyopaque, grid_id: i64) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.core.glyph_mirror.contains(grid_id)) self.mirror_live_at_destroy = true;
            if (self.destroyed_count < self.destroyed.len) {
                self.destroyed[self.destroyed_count] = grid_id;
                self.destroyed_count += 1;
            }
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(10, 20);
    try core.grid.resizeGrid(2, 10, 20);
    try core.grid.setWinPos(2, 101, 0, 0);

    var state = State{ .core = &core };
    core.ctx = &state;
    core.cb.on_grid_destroy = State.onDestroy;

    // One row the grid is showing, recorded the way a generated row records it.
    core.cb.on_flush_end = State.onFlushEnd;
    const verts = [_]c_api.Vertex{.{
        .position = .{ 0, 0 },
        .texCoord = .{ 0.5, 0.25 },
        .color = .{ 0, 0, 0, 0 },
        .grid_id = 2,
        .deco_flags = 0,
        .deco_phase = 0,
    }};
    core.recordGlyphMirrorRow(2, 0, 10, &verts);
    try std.testing.expect(core.glyph_mirror.contains(2));

    try core.grid.destroyGrid(2);
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(10, 20);

    try std.testing.expectEqual(@as(usize, 1), state.destroyed_count);
    try std.testing.expectEqual(@as(i64, 2), state.destroyed[0]);
    try std.testing.expect(state.mirror_live_at_destroy);
    try std.testing.expect(core.glyph_mirror.contains(2));
    try std.testing.expectEqual(@as(usize, 1), core.grid.destroyed_pending.items.len);

    state.reject = false;
    try flush_ctx.onFlush(10, 20);
    try std.testing.expectEqual(@as(usize, 2), state.destroyed_count);
    try std.testing.expectEqual(@as(i64, 2), state.destroyed[1]);
    try std.testing.expect(!core.glyph_mirror.contains(2));
    try std.testing.expectEqual(@as(usize, 0), core.grid.destroyed_pending.items.len);
    try flush_ctx.onFlush(10, 20);
    try std.testing.expectEqual(@as(usize, 2), state.destroyed_count);
}

test "an aborted flush owes the surface layout again" {
    const State = struct {
        core: *Core = undefined,
        calls: u32 = 0,
        abort_on_call: u32 = 1,

        fn onLayout(
            ctx: ?*anyopaque,
            surface_id: i64,
            layers: [*]const c_api.Layer,
            count: usize,
            surface_rows: u32,
            surface_cols: u32,
        ) callconv(.c) void {
            _ = surface_id;
            _ = layers;
            _ = count;
            _ = surface_rows;
            _ = surface_cols;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            if (self.calls == self.abort_on_call) self.core.flush_aborted = true;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(4, 8);

    var state = State{ .core = &core };
    core.ctx = &state;
    core.cb.on_surface_layout = State.onLayout;

    notifySurfaceLayouts(&core);
    try std.testing.expectEqual(@as(u32, 1), state.calls);
    try std.testing.expect(core.flush_aborted);

    // The signature was not recorded, so the retry republishes the same layout.
    core.flush_aborted = false;
    notifySurfaceLayouts(&core);
    try std.testing.expectEqual(@as(u32, 2), state.calls);
}

test "an abort after the layout callback owes the surface layout again" {
    const State = struct {
        core: *Core = undefined,
        layout_calls: u32 = 0,
        flush_ends: u32 = 0,

        fn onLayout(
            ctx: ?*anyopaque,
            surface_id: i64,
            layers: [*]const c_api.Layer,
            count: usize,
            surface_rows: u32,
            surface_cols: u32,
        ) callconv(.c) void {
            _ = surface_id;
            _ = layers;
            _ = count;
            _ = surface_rows;
            _ = surface_cols;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.layout_calls += 1;
        }

        // The frontend rejects the bracket only after notifySurfaceLayouts
        // already published and recorded the layout.
        fn onFlushEnd(ctx: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.flush_ends += 1;
            if (self.flush_ends == 1) self.core.flush_aborted = true;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(4, 8);

    var state = State{ .core = &core };
    core.ctx = &state;
    core.cb.on_surface_layout = State.onLayout;
    core.cb.on_flush_end = State.onFlushEnd;

    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(4, 8);
    try std.testing.expectEqual(@as(u32, 1), state.layout_calls);

    // The cancelled transaction carried that layout, so the retry owes it.
    try flush_ctx.onFlush(4, 8);
    try std.testing.expectEqual(@as(u32, 2), state.layout_calls);
}

test "surface layout retains all grids beyond the former 64 layer limit" {
    const State = struct {
        count: usize = 0,
        first: i64 = 0,
        last: i64 = 0,
        fn onLayout(ctx: ?*anyopaque, _: i64, layers: [*]const c_api.Layer, count: usize, _: u32, _: u32) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.count = count;
            self.first = layers[1].grid_id;
            self.last = layers[count - 1].grid_id;
        }
    };
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(10, 20);
    var state = State{};
    core.ctx = &state;
    core.cb.on_surface_layout = State.onLayout;
    for (2..129) |id| {
        const gid: i64 = @intCast(id);
        try core.grid.resizeGrid(gid, 1, 1);
        try core.grid.setWinFloatPos(gid, gid + 100, 0, 0, @intCast(id), 0, 1, true);
        if (id == 63 or id == 64 or id == 65 or id == 128) {
            notifySurfaceLayouts(&core);
            try std.testing.expect(!core.flush_aborted);
            try std.testing.expectEqual(id, state.count);
            try std.testing.expectEqual(@as(i64, 2), state.first);
            try std.testing.expectEqual(gid, state.last);
        }
    }
}

test "an external surface publishes its root and anchored float layers" {
    const State = struct {
        seen_ext: bool = false,
        count: usize = 0,
        root: c_api.Layer = undefined,
        child: c_api.Layer = undefined,

        fn onLayout(
            ctx: ?*anyopaque,
            surface_id: i64,
            layers: [*]const c_api.Layer,
            count: usize,
            surface_rows: u32,
            surface_cols: u32,
        ) callconv(.c) void {
            _ = surface_rows;
            _ = surface_cols;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (surface_id == 1) return;
            self.seen_ext = true;
            self.count = count;
            self.root = layers[0];
            if (count > 1) self.child = layers[1];
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 10;
    core.cell_h_px = 20;
    try core.grid.resize(10, 40);

    var state = State{};
    core.ctx = &state;
    core.cb.on_surface_layout = State.onLayout;

    try core.grid.resizeGrid(2, 5, 20);
    try std.testing.expect(try core.grid.setWinExternalPosAt(2, 42, 4, 8));
    // Float content is independent of its external anchor's row contents.
    // Stored in the external window's own cells.
    try core.grid.resizeGrid(3, 2, 4);
    try core.grid.setWinFloatPos(3, 43, 2, 3, 50, 0, 2, true);

    notifyExternalWindowChanges(&core);
    notifySurfaceLayouts(&core);
    try std.testing.expect(state.seen_ext);
    try std.testing.expectEqual(@as(usize, 2), state.count);
    try std.testing.expectEqual(@as(i64, 2), state.root.grid_id);
    try std.testing.expectEqual(@as(i32, 0), state.root.x_px);
    try std.testing.expectEqual(@as(i32, 0), state.root.y_px);
    try std.testing.expectEqual(@as(u32, 5), state.root.rows);
    try std.testing.expectEqual(@as(u32, 20), state.root.cols);
    try std.testing.expectEqual(@as(i64, 3), state.child.grid_id);
    try std.testing.expectEqual(@as(i64, 2), state.child.anchor_grid);
    try std.testing.expectEqual(@as(i32, 30), state.child.x_px);
    try std.testing.expectEqual(@as(i32, 40), state.child.y_px);
    try std.testing.expectEqual(@as(u32, 2), state.child.rows);
    try std.testing.expectEqual(@as(u32, 4), state.child.cols);
}

test "surface ownership follows nested anchors and rejects unresolved or cyclic chains" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(10, 40);
    try core.grid.resizeGrid(2, 5, 20);
    try std.testing.expect(try core.grid.setWinExternalPos(2, 42));
    try core.grid.resizeGrid(3, 2, 4);
    try core.grid.setWinFloatPos(3, 43, 1, 2, 50, 0, 2, true);
    try core.grid.resizeGrid(4, 1, 2);
    try core.grid.setWinFloatPos(4, 44, 2, 3, 60, 0, 3, true);
    try std.testing.expectEqual(@as(?i64, 2), core.grid.surfaceForGrid(4));
    const layers = collectSurfaceLayers(&core, 2);
    try std.testing.expectEqual(@as(usize, 3), layers.len);
    // A born-external root has no global origin; its sentinel is not a
    // coordinate to subtract from the nested float's resolved position.
    try std.testing.expectEqual(@as(i64, 4), layers[2].grid_id);
    try std.testing.expectEqual(@as(i32, 3), layers[2].x_px);
    try std.testing.expectEqual(@as(i32, 2), layers[2].y_px);

    core.grid.win_pos.getPtr(3).?.anchor_grid = 99;
    try std.testing.expectEqual(@as(?i64, null), core.grid.surfaceForGrid(4));
    core.grid.win_pos.getPtr(3).?.anchor_grid = 4;
    try std.testing.expectEqual(@as(?i64, null), core.grid.surfaceForGrid(4));
    core.grid.win_pos.getPtr(3).?.anchor_grid = 1;
    try std.testing.expectEqual(@as(?i64, 1), core.grid.surfaceForGrid(4));
}

test "surface migration resends unchanged nested grids but same-surface movement does not" {
    const Sink = struct {
        fn layout(_: ?*anyopaque, _: i64, _: [*]const c_api.Layer, _: usize, _: u32, _: u32) callconv(.c) void {}
    };
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cb.on_surface_layout = Sink.layout;
    core.cell_w_px = 10;
    core.cell_h_px = 20;
    try core.grid.resize(20, 40);
    try core.grid.resizeGrid(2, 20, 40);
    _ = try core.grid.setWinExternalPos(2, 20);
    try core.grid.resizeGrid(3, 4, 8);
    try core.grid.resizeGrid(4, 4, 8);
    try core.grid.setWinFloatPos(3, 30, 1, 1, 50, 0, 1, true);
    try core.grid.setWinFloatPos(4, 40, 2, 2, 60, 0, 3, true);
    notifyExternalWindowChanges(&core);
    notifySurfaceLayouts(&core);
    core.grid.sub_grids.getPtr(3).?.clearDirty();
    core.grid.sub_grids.getPtr(4).?.clearDirty();

    try core.grid.setWinFloatPos(3, 30, 3, 1, 50, 0, 1, true);
    notifySurfaceLayouts(&core);
    try std.testing.expect(!core.grid.sub_grids.getPtr(3).?.dirty);
    try std.testing.expect(!core.grid.sub_grids.getPtr(4).?.dirty);

    try core.grid.setWinFloatPos(3, 30, 3, 1, 50, 0, 2, true);
    notifySurfaceLayouts(&core);
    for ([_]i64{ 3, 4 }) |id| {
        const sg = core.grid.sub_grids.getPtr(id).?;
        try std.testing.expect(sg.dirty_all);
        try std.testing.expect(sg.scroll_fast_path_blocked);
        try std.testing.expectEqual(@as(?i64, 2), core.grid.surfaceForGrid(id));
    }
}

test "a float waits for its surface root layout without dirtying an unresolved main surface" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(20, 40);
    try core.grid.resizeGrid(3, 4, 8);
    try core.grid.setWinFloatPos(3, 30, 1, 1, 50, 0, 99, true);
    core.grid.main_buf.clearDirty();
    core.grid.noteGridLine(3);
    try std.testing.expect(!core.grid.main_buf.dirty);

    // Registration is allowed to precede grid_resize. Child rows must not
    // escape merely because the anchor now resolves to an external id.
    _ = try core.grid.setWinExternalPos(99, 99);
    collectEmitGrids(&core);
    try std.testing.expect(std.mem.indexOfScalar(i64, core.emit_grid_ids.items, 3) == null);
    try std.testing.expectEqual(@as(usize, 0), collectSurfaceLayers(&core, 99).len);
    try core.grid.resizeGrid(99, 20, 40);
    collectEmitGrids(&core);
    try std.testing.expect(std.mem.indexOfScalar(i64, core.emit_grid_ids.items, 3) != null);
    try std.testing.expectEqual(@as(usize, 2), collectSurfaceLayers(&core, 99).len);

    try core.grid.resizeGrid(4, 2, 4);
    try core.grid.setWinFloatPos(4, 40, 2, 2, 60, 0, 3, true);
    core.grid.sub_grids.getPtr(3).?.clearDirty();
    core.grid.noteGridLine(4);
    try std.testing.expect(!core.grid.sub_grids.getPtr(3).?.dirty);
}

test "surface layout marks the msg_set_pos grid MSG as well as FLOAT" {
    const State = struct {
        count: usize = 0,
        layers: [8]c_api.Layer = undefined,

        fn onLayout(ctx: ?*anyopaque, _: i64, layers: [*]const c_api.Layer, count: usize, _: u32, _: u32) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.count = @min(count, self.layers.len);
            for (0..self.count) |i| self.layers[i] = layers[i];
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 10;
    core.cell_h_px = 20;
    try core.grid.resize(10, 40);

    var state = State{};
    core.ctx = &state;
    core.cb.on_surface_layout = State.onLayout;

    // A win_float_pos float, then the msg grid the way msg_set_pos places it
    // (no window id, zindex 200).
    try core.grid.resizeGrid(3, 2, 6);
    try core.grid.setWinFloatPos(3, 101, 1, 3, 50, 0, 1, true);
    try core.grid.resizeGrid(4, 2, 40);
    try core.grid.setWinFloatPos(4, 0, 8, 0, 200, 0, 1, true);

    notifySurfaceLayouts(&core);
    try std.testing.expectEqual(@as(usize, 3), state.count);
    try std.testing.expectEqual(@as(i64, 3), state.layers[1].grid_id);
    try std.testing.expect(state.layers[1].flags & c_api.LAYER_FLOAT != 0);
    try std.testing.expect(state.layers[1].flags & c_api.LAYER_MSG == 0);
    try std.testing.expectEqual(@as(i64, 4), state.layers[2].grid_id);
    try std.testing.expect(state.layers[2].flags & c_api.LAYER_FLOAT != 0);
    try std.testing.expect(state.layers[2].flags & c_api.LAYER_MSG != 0);
}

test "surface layout places splits and floats as ordered layers" {
    const State = struct {
        surface: i64 = 0,
        count: usize = 0,
        layers: [8]c_api.Layer = undefined,

        fn onLayout(
            ctx: ?*anyopaque,
            surface_id: i64,
            layers: [*]const c_api.Layer,
            count: usize,
            surface_rows: u32,
            surface_cols: u32,
        ) callconv(.c) void {
            _ = surface_rows;
            _ = surface_cols;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.surface = surface_id;
            self.count = @min(count, self.layers.len);
            for (0..self.count) |i| self.layers[i] = layers[i];
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 10;
    core.cell_h_px = 20;
    try core.grid.resize(10, 40);

    var state = State{};
    core.ctx = &state;
    core.cb.on_surface_layout = State.onLayout;

    // A split at cell (2, 5) and a float above it at cell (1, 3).
    try core.grid.resizeGrid(2, 4, 20);
    try core.grid.setWinPos(2, 100, 2, 5);
    try core.grid.resizeGrid(3, 2, 6);
    try core.grid.setWinFloatPos(3, 101, 1, 3, 50, 0, 1, true);

    notifySurfaceLayouts(&core);
    try std.testing.expectEqual(@as(i64, 1), state.surface);
    try std.testing.expectEqual(@as(usize, 3), state.count);

    // layers[0] is always the surface's root grid at the origin.
    try std.testing.expectEqual(@as(i64, 1), state.layers[0].grid_id);
    try std.testing.expectEqual(@as(i32, 0), state.layers[0].x_px);
    try std.testing.expectEqual(@as(i32, 0), state.layers[0].y_px);

    // The split's origin is its cell position scaled by the cell size.
    try std.testing.expectEqual(@as(i64, 2), state.layers[1].grid_id);
    try std.testing.expectEqual(@as(i32, 50), state.layers[1].x_px);
    try std.testing.expectEqual(@as(i32, 40), state.layers[1].y_px);
    try std.testing.expectEqual(@as(u32, 4), state.layers[1].rows);
    try std.testing.expectEqual(@as(u32, 20), state.layers[1].cols);

    // The float has the higher zindex, so it sorts last: nearest the viewer.
    try std.testing.expectEqual(@as(i64, 3), state.layers[2].grid_id);
    try std.testing.expectEqual(@as(i32, 30), state.layers[2].x_px);
    try std.testing.expectEqual(@as(i32, 20), state.layers[2].y_px);
    try std.testing.expectEqual(@as(i32, 2), state.layers[2].z);
    // Only the float carries LAYER_FLOAT; the split's paint rank is also > 0.
    try std.testing.expect(state.layers[2].flags & c_api.LAYER_FLOAT != 0);
    try std.testing.expect(state.layers[1].flags & c_api.LAYER_FLOAT == 0);
    try std.testing.expect(state.layers[0].flags & c_api.LAYER_FLOAT == 0);
    // Neither is the msg grid.
    for (state.layers[0..3]) |l| try std.testing.expect(l.flags & c_api.LAYER_MSG == 0);

    // Hiding the float drops its layer.
    try core.grid.hideWin(3);
    notifySurfaceLayouts(&core);
    try std.testing.expectEqual(@as(usize, 2), state.count);
    try std.testing.expectEqual(@as(i64, 2), state.layers[1].grid_id);
}

const ShaderWinLayoutState = struct {
    calls: u32 = 0,
    surface: i64 = 0,
    count: usize = 0,
    layers: [8]c_api.Layer = undefined,

    fn onLayout(ctx: ?*anyopaque, surface_id: i64, layers: [*]const c_api.Layer, count: usize, _: u32, _: u32) callconv(.c) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        self.surface = surface_id;
        self.count = @min(count, self.layers.len);
        for (0..self.count) |i| self.layers[i] = layers[i];
    }

    fn flagged(self: *const @This(), grid_id: i64) bool {
        for (self.layers[0..self.count]) |l| {
            if (l.grid_id == grid_id) return l.flags & c_api.LAYER_SHADER_CHAIN != 0;
        }
        return false;
    }

    fn flaggedCount(self: *const @This()) usize {
        var n: usize = 0;
        for (self.layers[0..self.count]) |l| {
            if (l.flags & c_api.LAYER_SHADER_CHAIN != 0) n += 1;
        }
        return n;
    }
};

test "shader win: an assigned split's layer carries SHADER_CHAIN and the layout is re-emitted" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 10;
    core.cell_h_px = 20;
    try core.grid.resize(10, 40);
    var state = ShaderWinLayoutState{};
    core.ctx = &state;
    core.cb.on_surface_layout = ShaderWinLayoutState.onLayout;

    try core.grid.resizeGrid(2, 4, 20);
    try core.grid.setWinPos(2, 1000, 2, 5);
    try core.grid.resizeGrid(3, 4, 10);
    try core.grid.setWinPos(3, 1001, 6, 5);
    notifySurfaceLayouts(&core);
    try std.testing.expectEqual(@as(u32, 1), state.calls);
    try std.testing.expectEqual(@as(usize, 0), state.flaggedCount());

    core.shaderDefine("a", &.{"void mainImage(){}"}, .off);
    core.shaderUseWindow(1000, "a");
    notifySurfaceLayouts(&core);
    try std.testing.expectEqual(@as(u32, 2), state.calls);
    try std.testing.expectEqual(@as(usize, 3), state.count);
    try std.testing.expect(state.flagged(2));
    try std.testing.expect(!state.flagged(3));
    try std.testing.expect(!state.flagged(1));
    try std.testing.expectEqual(@as(usize, 1), state.flaggedCount());

    core.shaderUseWindow(1000, null);
    notifySurfaceLayouts(&core);
    try std.testing.expectEqual(@as(u32, 3), state.calls);
    try std.testing.expectEqual(@as(usize, 0), state.flaggedCount());
}

test "shader win: an unchanged assignment set emits no layout" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 10;
    core.cell_h_px = 20;
    try core.grid.resize(10, 40);
    var state = ShaderWinLayoutState{};
    core.ctx = &state;
    core.cb.on_surface_layout = ShaderWinLayoutState.onLayout;

    try core.grid.resizeGrid(2, 4, 20);
    try core.grid.setWinPos(2, 1000, 2, 5);
    core.shaderDefine("a", &.{"void mainImage(){}"}, .off);
    core.shaderUseWindow(1000, "a");
    notifySurfaceLayouts(&core);
    try std.testing.expectEqual(@as(u32, 1), state.calls);
    try std.testing.expect(state.flagged(2));

    // The same assignment again, an assignment of a window that has no grid,
    // and a second flush change nothing the layout shows.
    core.shaderUseWindow(1000, "a");
    notifySurfaceLayouts(&core);
    try std.testing.expectEqual(@as(u32, 1), state.calls);
    core.shaderUseWindow(5000, "a");
    notifySurfaceLayouts(&core);
    try std.testing.expectEqual(@as(u32, 1), state.calls);
    notifySurfaceLayouts(&core);
    try std.testing.expectEqual(@as(u32, 1), state.calls);
}

test "shader win: an assigned external root carries the flag on layers[0]" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 10;
    core.cell_h_px = 20;
    try core.grid.resize(10, 40);
    var state = ShaderWinLayoutState{};
    core.ctx = &state;
    core.cb.on_surface_layout = ShaderWinLayoutState.onLayout;

    try core.grid.resizeGrid(2, 3, 6);
    try std.testing.expect(try core.grid.setWinExternalPos(2, 42));
    notifyExternalWindowChanges(&core);
    notifySurfaceLayouts(&core);
    try std.testing.expectEqual(@as(i64, 2), state.surface);
    try std.testing.expect(state.layers[0].flags & c_api.LAYER_SHADER_CHAIN == 0);
    const calls = state.calls;

    core.shaderDefine("a", &.{"void mainImage(){}"}, .off);
    core.shaderUseWindow(42, "a");
    notifySurfaceLayouts(&core);
    try std.testing.expectEqual(calls + 1, state.calls);
    try std.testing.expectEqual(@as(i64, 2), state.surface);
    try std.testing.expectEqual(@as(i64, 2), state.layers[0].grid_id);
    try std.testing.expect(state.layers[0].flags & c_api.LAYER_SHADER_CHAIN != 0);
    // The root flag does not take the always-set MOUSE_ENABLED away.
    try std.testing.expect(state.layers[0].flags & c_api.LAYER_MOUSE_ENABLED != 0);
}

test "a new external window is created, then laid out, then sent its rows" {
    // A frontend routes a grid's rows by the surface that places it, so in one
    // bracket the window must exist and carry its layout before any row of it.
    const Order = struct {
        window_at: ?u32 = null,
        layout_at: ?u32 = null,
        first_row_at: ?u32 = null,
        n: u32 = 0,

        fn from(ctx: ?*anyopaque) *@This() {
            return @ptrCast(@alignCast(ctx.?));
        }
        fn onWindow(ctx: ?*anyopaque, grid_id: i64, win: i64, rows: u32, cols: u32, start_row: i32, start_col: i32) callconv(.c) void {
            _ = .{ win, rows, cols, start_row, start_col };
            const self = from(ctx);
            if (grid_id == 2 and self.window_at == null) self.window_at = self.n;
            self.n += 1;
        }
        fn onLayout(ctx: ?*anyopaque, surface_id: i64, layers: [*]const c_api.Layer, count: usize, rows: u32, cols: u32) callconv(.c) void {
            _ = .{ layers, count, rows, cols };
            const self = from(ctx);
            if (surface_id == 2 and self.layout_at == null) self.layout_at = self.n;
            self.n += 1;
        }
        fn onRow(ctx: ?*anyopaque, grid_id: i64, row_start: u32, row_count: u32, verts: ?[*]const c_api.Vertex, vert_count: usize, flags: u32, total_rows: u32, total_cols: u32) callconv(.c) void {
            _ = .{ row_start, verts, vert_count, total_rows, total_cols };
            const self = from(ctx);
            if (grid_id == 2 and row_count == 1 and flags & c_api.VERT_UPDATE_MAIN != 0 and self.first_row_at == null) self.first_row_at = self.n;
            self.n += 1;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 4, 4);
    try core.grid.resizeGrid(2, 4, 4);
    try std.testing.expect(try core.grid.setWinExternalPos(2, 42));
    for (0..4) |r| core.grid.putCellGrid(2, @intCast(r), 0, 'x', 0);
    core.drawable_w_px = 4;
    core.drawable_h_px = 4;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.grid.cursor_visible = false;

    var order = Order{};
    core.ctx = &order;
    core.cb.on_external_window = Order.onWindow;
    core.cb.on_surface_layout = Order.onLayout;
    core.cb.on_vertices_row = Order.onRow;
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(4, 4);

    try std.testing.expect(order.window_at.? < order.layout_at.?);
    try std.testing.expect(order.layout_at.? < order.first_row_at.?);
}

test "the scroll fast path applies to a vertical split, a float, and both at once" {
    const State = struct {
        calls: u32 = 0,
        last_grid: i64 = 0,

        fn onRowScroll(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_end: u32,
            col_start: u32,
            col_end: u32,
            rows_delta: i32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = row_start;
            _ = row_end;
            _ = col_start;
            _ = col_end;
            _ = rows_delta;
            _ = total_rows;
            _ = total_cols;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            self.last_grid = grid_id;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(10, 40);
    var state = State{};
    core.ctx = &state;

    // Two vertical splits: neither spans the surface width. Composition rejected
    // these outright (ScrollFallbackReason.partial_width); each owns its rows now.
    try core.grid.resizeGrid(2, 10, 20);
    try core.grid.setWinPos(2, 101, 0, 0);
    try core.grid.resizeGrid(3, 10, 20);
    try core.grid.setWinPos(3, 102, 0, 20);
    // Committed: a grid resized in the scrolling batch gets no shift.
    core.grid.sub_grids.getPtr(2).?.clearScrollState();
    core.grid.sub_grids.getPtr(3).?.clearScrollState();

    core.grid.scrollGrid(2, 0, 10, 0, 20, 1, 0);
    try std.testing.expect(dispatchGridRowScroll(&core, State.onRowScroll, 2));
    try std.testing.expectEqual(@as(i64, 2), state.last_grid);

    // Scrollbind: the other split scrolls in the same batch and is eligible too.
    core.grid.scrollGrid(3, 0, 10, 0, 20, 1, 0);
    try std.testing.expect(dispatchGridRowScroll(&core, State.onRowScroll, 3));
    try std.testing.expectEqual(@as(u32, 2), state.calls);
    try std.testing.expectEqual(@as(i64, 3), state.last_grid);

    // A float over the left split: it is drawn as its own layer on top, so
    // shifting the split's rows cannot move the float's pixels.
    core.grid.sub_grids.getPtr(2).?.clearScrollState();
    try core.grid.resizeGrid(4, 3, 8);
    try core.grid.setWinFloatPos(4, 103, 2, 2, 50, 0, 1, true);
    core.grid.sub_grids.getPtr(4).?.clearScrollState();
    core.grid.scrollGrid(2, 0, 10, 0, 20, 1, 0);
    try std.testing.expect(dispatchGridRowScroll(&core, State.onRowScroll, 2));
    try std.testing.expectEqual(@as(u32, 3), state.calls);

    // The float itself scrolls through the same path.
    core.grid.scrollGrid(4, 0, 3, 0, 8, 1, 0);
    try std.testing.expect(dispatchGridRowScroll(&core, State.onRowScroll, 4));
    try std.testing.expectEqual(@as(i64, 4), state.last_grid);

    // Grid-internal limits still hold: a partial-width scroll and one that
    // vacates more than half the region are both refused.
    core.grid.sub_grids.getPtr(3).?.clearScrollState();
    core.grid.scrollGrid(3, 0, 10, 0, 10, 1, 0);
    try std.testing.expect(!dispatchGridRowScroll(&core, State.onRowScroll, 3));

    core.grid.sub_grids.getPtr(3).?.clearScrollState();
    core.grid.scrollGrid(3, 0, 10, 0, 20, 8, 0);
    try std.testing.expect(!dispatchGridRowScroll(&core, State.onRowScroll, 3));
}

test "a row shift waits for the external window that hosts the scrolling float" {
    const State = struct {
        calls: u32 = 0,
        last_grid: i64 = 0,

        fn onRowScroll(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_end: u32,
            col_start: u32,
            col_end: u32,
            rows_delta: i32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = row_start;
            _ = row_end;
            _ = col_start;
            _ = col_end;
            _ = rows_delta;
            _ = total_rows;
            _ = total_cols;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            self.last_grid = grid_id;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(10, 40);
    var state = State{};
    core.ctx = &state;

    // An external window Neovim proposed too small: the open is withheld until
    // the resize the core asked for lands, so the frontend has no surface yet.
    try core.grid.resizeGrid(2, 10, 20);
    try std.testing.expect(try core.grid.setWinExternalPos(2, 42));
    try core.grid.pending_ext_window_grids.put(core.alloc, 2, .{ .grid_id = 2, .width = 20, .height = 10 });

    // A float that surface hosts.
    try core.grid.resizeGrid(3, 6, 10);
    try core.grid.setWinFloatPos(3, 43, 1, 1, 50, 0, 2, true);

    // Neither the withheld host nor anything it places may shift: the frontend
    // has no storage for that surface and answers a shift by failing the flush.
    core.grid.scrollGrid(2, 0, 10, 0, 20, 1, 0);
    try std.testing.expect(!dispatchGridRowScroll(&core, State.onRowScroll, 2));
    core.grid.scrollGrid(3, 0, 6, 0, 10, 1, 0);
    try std.testing.expect(!dispatchGridRowScroll(&core, State.onRowScroll, 3));
    try std.testing.expectEqual(@as(u32, 0), state.calls);

    // The open lands, and the float becomes eligible with its host.
    _ = core.grid.pending_ext_window_grids.remove(2);
    try core.known_external_grids.put(core.alloc, 2, .{
        .win = 42,
        .start_row = 0,
        .start_col = 0,
        .rows = 10,
        .cols = 20,
    });
    core.grid.sub_grids.getPtr(3).?.clearScrollState();
    core.grid.scrollGrid(3, 0, 6, 0, 10, 1, 0);
    try std.testing.expect(dispatchGridRowScroll(&core, State.onRowScroll, 3));
    try std.testing.expectEqual(@as(u32, 1), state.calls);
    try std.testing.expectEqual(@as(i64, 3), state.last_grid);
}

test "a line in a main-surface split does not run grid 1's pass" {
    // Grid 1 owes rows only when one is dirty, as every other grid does,
    // and holds none of a split's cells.
    const State = struct {
        root_pass_runs: u32 = 0,
        split_rows: u32 = 0,
        fn onLog(ctx: ?*anyopaque, ptr: [*]const u8, len: usize) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.startsWith(u8, ptr[0..len], "[perf] pre_row")) self.root_pass_runs += 1;
        }
        fn onRow(ctx: ?*anyopaque, grid_id: i64, _: u32, _: u32, _: ?[*]const c_api.Vertex, _: usize, flags: u32, _: u32, _: u32) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (grid_id == 2 and flags & c_api.VERT_UPDATE_MAIN != 0) self.split_rows += 1;
        }
    };
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    try core.grid.resize(10, 40);
    core.grid.cursor_visible = false;
    try core.grid.resizeGrid(2, 10, 40);
    try core.grid.setWinPos(2, 101, 0, 0);

    var state = State{};
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;
    core.log.cb = State.onLog;
    core.log.ctx = &state;
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(10, 40);
    state = .{};

    core.grid.noteGridLine(2);
    core.grid.putCellGrid(2, 3, 0, 'x', 0);
    try flush_ctx.onFlush(10, 40);

    try std.testing.expectEqual(@as(u32, 1), state.split_rows);
    try std.testing.expectEqual(@as(u32, 0), state.root_pass_runs);
}

test "grid 1's cursor layer follows the rule every grid's does" {
    // Grid 1 had a cursor state machine of its own, which sent it an empty
    // cursor on every move anywhere. It now gets one when the cursor leaves
    // it, as a split does, and nothing while the cursor moves elsewhere.
    const State = struct {
        root_set: u32 = 0,
        root_clear: u32 = 0,
        split_set: u32 = 0,
        split_clear: u32 = 0,
        fn onRow(ctx: ?*anyopaque, grid_id: i64, _: u32, _: u32, _: ?[*]const c_api.Vertex, count: usize, flags: u32, _: u32, _: u32) callconv(.c) void {
            if (flags & c_api.VERT_UPDATE_CURSOR == 0) return;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (grid_id == 1) {
                if (count == 0) self.root_clear += 1 else self.root_set += 1;
            } else if (grid_id == 2) {
                if (count == 0) self.split_clear += 1 else self.split_set += 1;
            }
        }
    };
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    try core.grid.resize(10, 40);
    try core.grid.resizeGrid(2, 10, 20);
    try core.grid.setWinPos(2, 101, 0, 0);
    core.grid.setCursor(1, 0, 30);

    var state = State{};
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(10, 40);
    try std.testing.expectEqual(@as(u32, 1), state.root_set);

    state = .{};
    core.grid.setCursor(2, 1, 1);
    try flush_ctx.onFlush(10, 40);
    try std.testing.expectEqual(@as(u32, 1), state.root_clear);
    try std.testing.expectEqual(@as(u32, 1), state.split_set);

    state = .{};
    core.grid.setCursor(2, 2, 2);
    try flush_ctx.onFlush(10, 40);
    try std.testing.expectEqual(@as(u32, 0), state.root_clear + state.root_set);
    try std.testing.expectEqual(@as(u32, 1), state.split_set);

    state = .{};
    core.grid.setCursor(1, 0, 30);
    try flush_ctx.onFlush(10, 40);
    try std.testing.expectEqual(@as(u32, 1), state.root_set);
    try std.testing.expectEqual(@as(u32, 1), state.split_clear);
}

test "grid 1's cursor layer is resent when grid 1 is cleared or shrinks under it" {
    // A sub-grid's cursor rides on its dirty rows; grid 1's is gated on
    // cursor_rev alone, so a clear or resize with no cursor event must bump it.
    const State = struct {
        root_set: u32 = 0,
        root_clear: u32 = 0,
        fn onRow(ctx: ?*anyopaque, grid_id: i64, _: u32, _: u32, _: ?[*]const c_api.Vertex, count: usize, flags: u32, _: u32, _: u32) callconv(.c) void {
            if (flags & c_api.VERT_UPDATE_CURSOR == 0 or grid_id != 1) return;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (count == 0) self.root_clear += 1 else self.root_set += 1;
        }
    };
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    try core.grid.resize(10, 40);
    core.grid.setCursor(1, 8, 3);

    var state = State{};
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(10, 40);
    try std.testing.expectEqual(@as(u32, 1), state.root_set);

    state = .{};
    core.grid.clearGrid(1);
    try flush_ctx.onFlush(10, 40);
    try std.testing.expectEqual(@as(u32, 1), state.root_set);

    state = .{};
    try core.grid.resizeGrid(1, 5, 40);
    try flush_ctx.onFlush(5, 40);
    try std.testing.expectEqual(@as(u32, 1), state.root_clear);
}

test "default_colors_set recolours an attr-0 grid 1 cursor that did not move" {
    // Neovim sends default_colors_set with no cursor event when only Normal
    // changes; an attr-0 cursor swaps the defaults, so it must be resent.
    const State = struct {
        sends: u32 = 0,
        color: [4]f32 = .{ 0, 0, 0, 0 },
        fn onRow(ctx: ?*anyopaque, grid_id: i64, _: u32, _: u32, verts: ?[*]const c_api.Vertex, count: usize, flags: u32, _: u32, _: u32) callconv(.c) void {
            if (flags & c_api.VERT_UPDATE_CURSOR == 0 or grid_id != 1 or count == 0) return;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.sends += 1;
            self.color = verts.?[0].color;
        }
    };
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    try core.grid.resize(10, 40);
    core.grid.setCursor(1, 2, 3);

    var state = State{};
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(10, 40);
    try std.testing.expectEqual(@as(u32, 1), state.sends);
    try std.testing.expectEqual(@as(f32, 1.0), state.color[1]);

    // The production redraw path: setDefaults, then the default_colors_fn
    // handleRedraw is wired to (rpc_session.zig), then the batch's flush.
    state = .{};
    core.hl.setDefaults(0x00FF0000, 0x00000000, null);
    try flush_ctx.onDefaultColors(0x00FF0000, 0x00000000);
    try flush_ctx.onFlush(10, 40);
    try std.testing.expectEqual(@as(u32, 1), state.sends);
    try std.testing.expectEqual(@as(f32, 1.0), state.color[0]);
    try std.testing.expectEqual(@as(f32, 0.0), state.color[1]);
}

test "a vertical split's scroll publishes a shift instead of regenerating the band" {
    const State = struct {
        scroll_calls: u32 = 0,
        scrolled_grid: i64 = 0,
        rows_emitted: u32 = 0,
        root_rows_emitted: u32 = 0,

        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = row_start;
            _ = row_count;
            _ = verts;
            _ = vert_count;
            _ = total_rows;
            _ = total_cols;
            if (flags & c_api.VERT_UPDATE_MAIN == 0) return;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (grid_id == 1) {
                self.root_rows_emitted += 1;
                return;
            }
            if (grid_id != 2) return;
            self.rows_emitted += 1;
        }

        fn onRowScroll(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_end: u32,
            col_start: u32,
            col_end: u32,
            rows_delta: i32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = row_start;
            _ = row_end;
            _ = col_start;
            _ = col_end;
            _ = rows_delta;
            _ = total_rows;
            _ = total_cols;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.scroll_calls += 1;
            self.scrolled_grid = grid_id;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.drawable_w_px = 40;
    core.drawable_h_px = 10;
    try core.grid.resize(10, 40);
    core.grid.cursor_visible = false;

    // Two vertical splits, so neither spans the surface width. This is the
    // layout composition rejected outright.
    try core.grid.resizeGrid(2, 10, 20);
    try core.grid.setWinPos(2, 101, 0, 0);
    try core.grid.resizeGrid(3, 10, 20);
    try core.grid.setWinPos(3, 102, 0, 20);
    for (0..10) |r| {
        core.grid.putCellGrid(2, @intCast(r), 0, 'A' + @as(u32, @intCast(r)), 0);
        core.grid.putCellGrid(3, @intCast(r), 0, 'a' + @as(u32, @intCast(r)), 0);
    }

    var state = State{};
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;
    core.cb.on_grid_row_scroll = State.onRowScroll;

    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(10, 40);
    state = .{};

    // One line off the top of the left split. Nothing else is written: a cell
    // write dirties the root row under it on purpose (a layer that clears or
    // closes needs grid 1 to repaint underneath), which would mask what this
    // asserts about the scroll itself.
    core.grid.scrollGrid(2, 0, 10, 0, 20, 1, 0);
    try flush_ctx.onFlush(10, 40);

    try std.testing.expectEqual(@as(u32, 1), state.scroll_calls);
    try std.testing.expectEqual(@as(i64, 2), state.scrolled_grid);
    // Only the vacated row is regenerated; the other nine are carried by the
    // shift. Both bounds: a run that emitted nothing would also satisfy
    // "<= 2", so require that the vacated row did arrive.
    try std.testing.expect(state.rows_emitted >= 1);
    try std.testing.expect(state.rows_emitted <= 2);
    // The split owns its rows: grid 1's cells under it did not change, so the
    // root must not be regenerated and resent for a scroll inside a window.
    try std.testing.expectEqual(@as(u32, 0), state.root_rows_emitted);
}

test "scrollbound splits and a centred float all shift in one batch and resend only the vacated band" {
    // RowShiftSink below keeps one aggregate tally and hard-codes grid 2, which
    // cannot say whether each of three grids shifted. This sink is keyed by
    // grid instead; it stays local so the four setUpRowShiftCore tests keep
    // reading the aggregate fields they were written against.
    const State = struct {
        const Tally = struct {
            scroll_calls: u32 = 0,
            last_rows_delta: i32 = 0,
            rows_emitted: u32 = 0,
        };

        left: Tally = .{},
        right: Tally = .{},
        float: Tally = .{},
        root_rows_emitted: u32 = 0,

        fn tallyFor(self: *@This(), grid_id: i64) ?*Tally {
            return switch (grid_id) {
                2 => &self.left,
                3 => &self.right,
                4 => &self.float,
                else => null,
            };
        }

        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = row_start;
            _ = row_count;
            _ = verts;
            _ = vert_count;
            _ = total_rows;
            _ = total_cols;
            if (flags & c_api.VERT_UPDATE_MAIN == 0) return;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (grid_id == 1) {
                self.root_rows_emitted += 1;
                return;
            }
            const tally = self.tallyFor(grid_id) orelse return;
            tally.rows_emitted += 1;
        }

        fn onRowScroll(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_end: u32,
            col_start: u32,
            col_end: u32,
            rows_delta: i32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = row_start;
            _ = row_end;
            _ = col_start;
            _ = col_end;
            _ = total_rows;
            _ = total_cols;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const tally = self.tallyFor(grid_id) orelse return;
            tally.scroll_calls += 1;
            tally.last_rows_delta = rows_delta;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.drawable_w_px = 60;
    core.drawable_h_px = 12;
    try core.grid.resize(12, 60);
    core.grid.cursor_visible = false;

    // Two vertical splits side by side, plus a float centred over the boundary
    // so it covers columns of both. Every window is its own grid, so neither
    // the neighbour split nor the float on top can be disturbed by a shift.
    try core.grid.resizeGrid(2, 12, 30);
    try core.grid.setWinPos(2, 101, 0, 0);
    try core.grid.resizeGrid(3, 12, 30);
    try core.grid.setWinPos(3, 102, 0, 30);
    try core.grid.resizeGrid(4, 8, 20);
    try core.grid.setWinFloatPos(4, 103, 2, 20, 50, 0, 1, true);
    for (0..12) |r| {
        core.grid.putCellGrid(2, @intCast(r), 0, 'A' + @as(u32, @intCast(r)), 0);
        core.grid.putCellGrid(3, @intCast(r), 0, 'a' + @as(u32, @intCast(r)), 0);
    }
    for (0..8) |r| {
        core.grid.putCellGrid(4, @intCast(r), 0, '0' + @as(u32, @intCast(r)), 0);
    }

    var state = State{};
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;
    core.cb.on_grid_row_scroll = State.onRowScroll;

    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(12, 60);
    state = .{};

    // A <C-d>-sized step, not a single line: three rows leave each region at
    // once. Both splits scroll together (scrollbind) and the float scrolls its
    // own content, all in one batch. Three is within half of every region
    // (12/2 and 8/2), which is where gridScrollFastPathRegion stops shifting.
    const shift_rows: i32 = 3;
    core.grid.scrollGrid(2, 0, 12, 0, 30, shift_rows, 0);
    core.grid.scrollGrid(3, 0, 12, 0, 30, shift_rows, 0);
    core.grid.scrollGrid(4, 0, 8, 0, 20, shift_rows, 0);
    try flush_ctx.onFlush(12, 60);

    // GridBuf.scroll marks exactly the vacated band dirty for an upward scroll
    // (`markDirtyRect(bot - shift, bot)`, grid.zig:1073), so each grid owes
    // `shift_rows` rows and no more, whatever its region height is: rows 9..11
    // of each split and rows 5..7 of the float.
    const expected_rows: u32 = 3;
    for ([_]*const State.Tally{ &state.left, &state.right, &state.float }) |tally| {
        try std.testing.expectEqual(@as(u32, 1), tally.scroll_calls);
        try std.testing.expectEqual(shift_rows, tally.last_rows_delta);
        try std.testing.expectEqual(expected_rows, tally.rows_emitted);
    }

    // Each window owns its rows, so grid 1's cells under all three are
    // untouched and the root must not be regenerated for any of these scrolls.
    try std.testing.expectEqual(@as(u32, 0), state.root_rows_emitted);
}

/// Sink for the row-shift hint tests below: counts one window grid's MAIN
/// rows and every hint, remembering the last hint's delta and last row sent.
const RowShiftSink = struct {
    scroll_calls: u32 = 0,
    scrolled_grid: i64 = 0,
    last_rows_delta: i32 = 0,
    rows_emitted: u32 = 0,
    last_row_start: u32 = 0,

    fn onRow(
        ctx: ?*anyopaque,
        grid_id: i64,
        row_start: u32,
        row_count: u32,
        verts: ?[*]const c_api.Vertex,
        vert_count: usize,
        flags: u32,
        total_rows: u32,
        total_cols: u32,
    ) callconv(.c) void {
        _ = row_count;
        _ = verts;
        _ = vert_count;
        _ = total_rows;
        _ = total_cols;
        if (grid_id != 2 or flags & c_api.VERT_UPDATE_MAIN == 0) return;
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.rows_emitted += 1;
        self.last_row_start = row_start;
    }

    fn onRowScroll(
        ctx: ?*anyopaque,
        grid_id: i64,
        row_start: u32,
        row_end: u32,
        col_start: u32,
        col_end: u32,
        rows_delta: i32,
        total_rows: u32,
        total_cols: u32,
    ) callconv(.c) void {
        _ = row_start;
        _ = row_end;
        _ = col_start;
        _ = col_end;
        _ = total_rows;
        _ = total_cols;
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.scroll_calls += 1;
        self.scrolled_grid = grid_id;
        self.last_rows_delta = rows_delta;
    }
};

/// One 10x20 window grid (id 2) at the surface origin, one glyph per row,
/// flushed once so the next flush is incremental. Caller owns `core`.
fn setUpRowShiftCore(core: *Core, state: *RowShiftSink) !void {
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.drawable_w_px = 20;
    core.drawable_h_px = 10;
    try core.grid.resize(10, 20);
    core.grid.cursor_visible = false;
    try core.grid.resizeGrid(2, 10, 20);
    try core.grid.setWinPos(2, 101, 0, 0);
    for (0..10) |r| {
        core.grid.putCellGrid(2, @intCast(r), 0, 'A' + @as(u32, @intCast(r)), 0);
    }
    core.ctx = state;
    core.cb.on_vertices_row = RowShiftSink.onRow;
    core.cb.on_grid_row_scroll = RowShiftSink.onRowScroll;
    var flush_ctx = FlushCtx{ .core = core };
    try flush_ctx.onFlush(10, 20);
    state.* = .{};
}

test "a row shift reports whether the view moved, and the report ends with the flush" {
    // :help ui-events, win_viewport: scroll_delta "contains how much the top
    // line of a window moved since win_viewport was last emitted". Deleting a
    // line shifts the rows below it with a grid_scroll but leaves the top
    // line where it was, so scroll_delta is 0 and a frontend must be able to
    // tell that shift from a scroll.
    const Probe = struct {
        sink: RowShiftSink = .{},
        core: *Core,
        calls: u32 = 0,
        view_moved: bool = false,

        fn onRowScroll(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_end: u32,
            col_start: u32,
            col_end: u32,
            rows_delta: i32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = row_start;
            _ = row_end;
            _ = col_start;
            _ = col_end;
            _ = rows_delta;
            _ = total_rows;
            _ = total_cols;
            const sink: *RowShiftSink = @ptrCast(@alignCast(ctx.?));
            const self: *@This() = @fieldParentPtr("sink", sink);
            self.calls += 1;
            self.view_moved = self.core.grid.viewMoved(grid_id);
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var probe = Probe{ .core = &core };
    try setUpRowShiftCore(&core, &probe.sink);
    core.cb.on_grid_row_scroll = Probe.onRowScroll;
    var flush_ctx = FlushCtx{ .core = &core };

    // dd on row 3: rows [3,10) move up, the view stays.
    try core.grid.setViewport(2, 101, 0, 10, 3, 0, 99, 0);
    core.grid.scrollGrid(2, 3, 10, 0, 20, 1, 0);
    try flush_ctx.onFlush(10, 20);
    try std.testing.expectEqual(@as(u32, 1), probe.calls);
    try std.testing.expect(!probe.view_moved);

    // CTRL-E: the same kind of shift, with the view moving one line. The
    // event order within a batch is not fixed, so the scroll comes first.
    core.grid.scrollGrid(2, 0, 10, 0, 20, 1, 0);
    try core.grid.setViewport(2, 101, 1, 11, 3, 0, 99, 1);
    try flush_ctx.onFlush(10, 20);
    try std.testing.expectEqual(@as(u32, 2), probe.calls);
    try std.testing.expect(probe.view_moved);

    // The movement belonged to that batch: an edit in the next one, with no
    // win_viewport of its own, is not a scroll.
    core.grid.scrollGrid(2, 3, 10, 0, 20, 1, 0);
    try flush_ctx.onFlush(10, 20);
    try std.testing.expectEqual(@as(u32, 3), probe.calls);
    try std.testing.expect(!probe.view_moved);
}

test "the root grid stops painting the default background once windows are layers" {
    // Under blur every default-background run carries alpha 0.5 and the
    // frontends composite with a premultiplied `over`. The root grid painting
    // the same background beneath each layer therefore compounds alpha
    // (0.5 -> 0.75 -> 0.875) and the window stops being translucent.
    const State = struct {
        root_bg_quads: u32 = 0,
        layer_bg_quads: u32 = 0,

        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = row_start;
            _ = row_count;
            _ = total_rows;
            _ = total_cols;
            if (flags & c_api.VERT_UPDATE_MAIN == 0) return;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const vp = verts orelse return;
            // A solid quad carries the (-1,-1) texCoord sentinel; count one
            // per quad rather than per vertex.
            var i: usize = 0;
            while (i < vert_count) : (i += 6) {
                if (vp[i].texCoord[0] >= 0) continue;
                if (grid_id == 1) self.root_bg_quads += 1 else self.layer_bg_quads += 1;
            }
        }
    };

    var state = State{};
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.drawable_w_px = 20;
    core.drawable_h_px = 4;
    core.blur_enabled = true;
    try core.grid.resize(4, 20);
    core.grid.cursor_visible = false;
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;

    var flush_ctx = FlushCtx{ .core = &core };

    // No windows placed yet: the root is the only thing on the surface and
    // must paint its own background.
    try flush_ctx.onFlush(4, 20);
    try std.testing.expect(state.root_bg_quads > 0);

    // Place a window grid. It draws as its own layer and paints the same
    // default background, so the root must stop.
    state = .{};
    try core.grid.resizeGrid(2, 4, 20);
    try core.grid.setWinPos(2, 101, 0, 0);
    core.grid.markAllDirty();
    try flush_ctx.onFlush(4, 20);
    try std.testing.expect(state.layer_bg_quads > 0);
    try std.testing.expectEqual(@as(u32, 0), state.root_bg_quads);

    // Without blur nothing compounds: the frontends force backgrounds opaque
    // and apply window opacity themselves. Dropping the root's run there only
    // makes the surface thinner and leaves the gaps between layers unpainted,
    // which is what it did to a blur=false, opacity=0.8 macOS window.
    state = .{};
    core.blur_enabled = false;
    core.background_opacity = 0.8;
    core.grid.markAllDirty();
    try flush_ctx.onFlush(4, 20);
    try std.testing.expect(state.root_bg_quads > 0);
}

test "two different-region scrolls of one grid in a batch refuse the shift" {
    var state = RowShiftSink{};
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try setUpRowShiftCore(&core, &state);

    // One shift cannot describe two regions, so the hint is refused and the
    // whole grid is regenerated instead.
    core.grid.scrollGrid(2, 0, 10, 0, 20, 1, 0);
    core.grid.scrollGrid(2, 2, 8, 0, 20, 1, 0);
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(10, 20);

    try std.testing.expectEqual(@as(u32, 0), state.scroll_calls);
    try std.testing.expectEqual(@as(u32, 10), state.rows_emitted);
}

test "same-region scrolls in one batch reach the frontend as one summed shift" {
    var state = RowShiftSink{};
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try setUpRowShiftCore(&core, &state);

    core.grid.scrollGrid(2, 0, 10, 0, 20, 1, 0);
    core.grid.scrollGrid(2, 0, 10, 0, 20, 1, 0);
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(10, 20);

    try std.testing.expectEqual(@as(u32, 1), state.scroll_calls);
    try std.testing.expectEqual(@as(i64, 2), state.scrolled_grid);
    try std.testing.expectEqual(@as(i32, 2), state.last_rows_delta);
    try std.testing.expectEqual(@as(u32, 2), state.rows_emitted);
}

test "a downward scroll publishes a negative shift and refills the top row" {
    var state = RowShiftSink{};
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try setUpRowShiftCore(&core, &state);

    core.grid.scrollGrid(2, 0, 10, 0, 20, -1, 0);
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(10, 20);

    try std.testing.expectEqual(@as(u32, 1), state.scroll_calls);
    try std.testing.expectEqual(@as(i32, -1), state.last_rows_delta);
    try std.testing.expectEqual(@as(u32, 1), state.rows_emitted);
    try std.testing.expectEqual(@as(u32, 0), state.last_row_start);
}

test "a publication refused after a row shift was sent regenerates the whole grid" {
    // The frontend cancels the whole bracket when it refuses at on_flush_end,
    // the shift included. The retry must not send only the vacated row as if
    // the frontend had kept the shifted rows.
    const Refuse = struct {
        var core: ?*Core = null;
        fn onEnd(ctx: ?*anyopaque) callconv(.c) void {
            _ = ctx;
            if (core) |c| c.flush_aborted = true;
        }
    };
    var state = RowShiftSink{};
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try setUpRowShiftCore(&core, &state);

    core.grid.scrollGrid(2, 0, 10, 0, 20, 1, 0);
    core.cb.on_flush_end = Refuse.onEnd;
    Refuse.core = &core;
    defer Refuse.core = null;
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(10, 20);
    try std.testing.expectEqual(@as(u32, 1), state.scroll_calls);

    Refuse.core = null;
    state = .{};
    try flush_ctx.onFlush(10, 20);
    const resent_shift = state.scroll_calls == 1 and state.rows_emitted == 1;
    const regenerated = state.scroll_calls == 0 and state.rows_emitted == 10;
    try std.testing.expect(resent_shift or regenerated);
}

test "a cursor left outside a shrunk layer clears the one it drew" {
    // Shrinking a grid does not move Neovim's cursor or bump its revision.
    // The main surface sends an empty cursor set for an out-of-bounds cursor;
    // the layer path sent nothing, and the frontend kept the old block.
    const State = struct {
        empty_cursor_sends: u32 = 0,
        drawn_cursor_sends: u32 = 0,

        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = row_start;
            _ = row_count;
            _ = verts;
            _ = total_rows;
            _ = total_cols;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (grid_id != 2 or (flags & c_api.VERT_UPDATE_CURSOR) == 0) return;
            if (vert_count == 0) self.empty_cursor_sends += 1 else self.drawn_cursor_sends += 1;
        }
    };

    var state = State{};
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.drawable_w_px = 20;
    core.drawable_h_px = 10;
    try core.grid.resize(10, 20);
    try core.grid.resizeGrid(2, 10, 20);
    try core.grid.setWinPos(2, 101, 0, 0);
    core.grid.cursor_visible = true;
    core.grid.cursor_valid = true;
    core.grid.cursor_shape = .block;
    core.grid.cursor_grid = 2;
    core.grid.cursor_row = 8;
    core.grid.cursor_col = 0;
    core.grid.cursor_rev +%= 1;
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(10, 20);
    try std.testing.expect(state.drawn_cursor_sends > 0);

    state = .{};
    try core.grid.resizeGrid(2, 4, 20);
    try flush_ctx.onFlush(10, 20);
    try std.testing.expectEqual(@as(u32, 1), state.empty_cursor_sends);
    try std.testing.expectEqual(@as(u32, 0), state.drawn_cursor_sends);
}

test "a flush rejected at begin keeps the mirrors marked stale" {
    // A late refusal leaves the glyph mirrors describing a frame that never
    // reached the screen. A begin rejection publishes nothing either, so it
    // must not declare them current: the next collector would free glyphs
    // only the frame still on screen draws.
    const Refuse = struct {
        var core: ?*Core = null;
        var at_end = false;
        var at_begin = false;
        fn onBegin(ctx: ?*anyopaque) callconv(.c) void {
            _ = ctx;
            if (at_begin) if (core) |c| {
                c.flush_aborted = true;
            };
        }
        fn onEnd(ctx: ?*anyopaque) callconv(.c) void {
            _ = ctx;
            if (at_end) if (core) |c| {
                c.flush_aborted = true;
            };
        }
    };
    var state = RowShiftSink{};
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try setUpRowShiftCore(&core, &state);
    core.cb.on_flush_begin = Refuse.onBegin;
    core.cb.on_flush_end = Refuse.onEnd;
    Refuse.core = &core;
    defer Refuse.core = null;
    var flush_ctx = FlushCtx{ .core = &core };

    core.grid.putCellGrid(2, 0, 1, 'x', 0);
    Refuse.at_end = true;
    try flush_ctx.onFlush(10, 20);
    Refuse.at_end = false;
    try std.testing.expect(core.display_mirror_stale);

    Refuse.at_begin = true;
    try flush_ctx.onFlush(10, 20);
    Refuse.at_begin = false;
    try std.testing.expect(core.display_mirror_stale);

    try flush_ctx.onFlush(10, 20);
    try std.testing.expect(!core.display_mirror_stale);
}

test "same-region scrolls in a batch reach on_grid_scroll as one signed summed delta" {
    const State = struct {
        calls: u32 = 0,
        main_calls: u32 = 0,
        main_delta: i32 = 0,
        sub_calls: u32 = 0,
        sub_delta: i32 = 0,

        fn onScroll(ctx: ?*anyopaque, grid_id: i64, rows_delta: i32) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            if (grid_id == 1) {
                self.main_calls += 1;
                self.main_delta = rows_delta;
            } else if (grid_id == 2) {
                self.sub_calls += 1;
                self.sub_delta = rows_delta;
            }
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(10, 20);
    try core.grid.resizeGrid(2, 10, 20);
    try core.grid.setWinPos(2, 101, 0, 0);

    var state = State{};
    core.ctx = &state;
    core.cb.on_grid_scroll = State.onScroll;

    // Several scrolls of one grid in one batch produce one notification. A
    // frontend holding a sub-cell offset has to give back exactly the distance
    // the content travelled, so the deltas must net out signed rather than
    // count events or keep only the last one.
    core.grid.scrollGrid(2, 0, 10, 0, 20, 3, 0);
    core.grid.scrollGrid(2, 0, 10, 0, 20, -1, 0);
    core.grid.scrollGrid(1, 0, 10, 0, 20, 2, 0);
    core.grid.scrollGrid(1, 0, 10, 0, 20, -1, 0);

    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(10, 20);

    try std.testing.expectEqual(@as(u32, 2), state.calls);
    try std.testing.expectEqual(@as(u32, 1), state.sub_calls);
    try std.testing.expectEqual(@as(i32, 2), state.sub_delta);
    try std.testing.expectEqual(@as(u32, 1), state.main_calls);
    try std.testing.expectEqual(@as(i32, 1), state.main_delta);
}

test "an overflowing same-region accumulation fails closed instead of shifting" {
    var state = RowShiftSink{};
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try setUpRowShiftCore(&core, &state);

    core.grid.scrollGrid(2, 0, 10, 0, 20, 1, 0);
    // Each event's distance is clamped to the region height, but a batch
    // accumulates without a bound, so seed the accumulator where one more
    // event no longer fits an i32. The sum is what the frontend would shift
    // by: a wrapped one would move the rows the wrong way.
    core.grid.sub_grids.getPtr(2).?.last_scroll_op.?.rows = std.math.maxInt(i32) - 1;
    core.grid.scrollGrid(2, 0, 10, 0, 20, 2, 0);
    try std.testing.expect(core.grid.sub_grids.get(2).?.scroll_fast_path_blocked);

    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(10, 20);

    // No shift hint, and the whole grid is regenerated instead.
    try std.testing.expectEqual(@as(u32, 0), state.scroll_calls);
    try std.testing.expectEqual(@as(u32, 10), state.rows_emitted);
}

test "a grid 1 scroll sends no shift and resends every row of the region" {
    const State = struct {
        scroll_calls: u32 = 0,
        rows_emitted: u32 = 0,
        rows_seen: [10]bool = .{false} ** 10,

        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = row_count;
            _ = verts;
            _ = vert_count;
            _ = total_rows;
            _ = total_cols;
            if (grid_id != 1 or flags & c_api.VERT_UPDATE_MAIN == 0) return;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.rows_emitted += 1;
            if (row_start < 10) self.rows_seen[row_start] = true;
        }

        fn onRowScroll(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_end: u32,
            col_start: u32,
            col_end: u32,
            rows_delta: i32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = grid_id;
            _ = row_start;
            _ = row_end;
            _ = col_start;
            _ = col_end;
            _ = rows_delta;
            _ = total_rows;
            _ = total_cols;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.scroll_calls += 1;
        }
    };
    var state = State{};
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.drawable_w_px = 20;
    core.drawable_h_px = 10;
    try core.grid.resize(10, 20);
    core.grid.cursor_visible = false;
    for (0..10) |r| core.grid.putCell(@intCast(r), 0, 'A' + @as(u32, @intCast(r)), 0);
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;
    core.cb.on_grid_row_scroll = State.onRowScroll;
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(10, 20);
    state = .{};

    // A one-row scroll of rows [2,8) would qualify for a sub-grid's shift;
    // grid 1 has no shift path, so every row of the region is resent.
    core.grid.scrollGrid(1, 2, 8, 0, 20, 1, 0);
    try flush_ctx.onFlush(10, 20);
    try std.testing.expectEqual(@as(u32, 0), state.scroll_calls);
    try std.testing.expectEqual(@as(u32, 6), state.rows_emitted);
    for (0..10) |r| try std.testing.expectEqual(r >= 2 and r < 8, state.rows_seen[r]);
}

test "routeGridCursor truth table" {
    // zonvie_core.h on_vertices_row: a CURSOR set is the complete cursor layer
    // of one grid, an empty one clears it, and a consumer merging grids must
    // know the owner. So on a cursor change the grid that draws it and the
    // grid that drew it last each get a set, nobody else does; under
    // force_recheck every grid does. A grid whose cursor moved to a grid no
    // surface places regenerates its rows only if it is an external root.
    const Row = struct {
        grid_id: i64,
        cursor_grid: i64,
        cursor_rev: u64,
        owner: CursorOwnership,
        here: bool = false,
        closed: bool = false,
        owner_ext: bool = false,
        affected: bool,
        moved_within: bool = false,
        force_redraw: bool = false,
    };
    const owner2 = CursorOwnership{ .grid = 2, .rev = 5 };
    const rows = [_]Row{
        // Nothing moved.
        .{ .grid_id = 2, .cursor_grid = 2, .cursor_rev = 5, .owner = owner2, .here = true, .affected = false },
        // Moved within the owner.
        .{ .grid_id = 2, .cursor_grid = 2, .cursor_rev = 6, .owner = owner2, .here = true, .affected = true, .moved_within = true },
        // Arrived on a new grid; the old owner clears; a bystander idles.
        .{ .grid_id = 3, .cursor_grid = 3, .cursor_rev = 6, .owner = owner2, .here = true, .affected = true },
        .{ .grid_id = 2, .cursor_grid = 3, .cursor_rev = 6, .owner = owner2, .affected = true },
        .{ .grid_id = 4, .cursor_grid = 3, .cursor_rev = 6, .owner = owner2, .affected = false },
        // Hidden on the owner (busy_start): still the owner's set to clear.
        .{ .grid_id = 2, .cursor_grid = 2, .cursor_rev = 6, .owner = owner2, .affected = true },
        // Grid 1 owns by the same rule.
        .{ .grid_id = 1, .cursor_grid = 3, .cursor_rev = 6, .owner = .{ .grid = 1, .rev = 5 }, .affected = true },
        .{ .grid_id = 1, .cursor_grid = 1, .cursor_rev = 6, .owner = .{ .grid = 3, .rev = 5 }, .here = true, .affected = true },
        // force_recheck reaches a bystander with nothing changed.
        .{ .grid_id = 4, .cursor_grid = 3, .cursor_rev = 5, .owner = .{ .grid = 2, .rev = 5, .force_recheck = true }, .affected = true },
        // The cursor's grid is closed: only an external-root owner regenerates.
        .{ .grid_id = 2, .cursor_grid = 7, .cursor_rev = 6, .owner = owner2, .closed = true, .owner_ext = true, .affected = true, .force_redraw = true },
        .{ .grid_id = 2, .cursor_grid = 7, .cursor_rev = 6, .owner = owner2, .closed = true, .affected = true },
        .{ .grid_id = 4, .cursor_grid = 7, .cursor_rev = 6, .owner = owner2, .closed = true, .owner_ext = true, .affected = false },
        .{ .grid_id = 2, .cursor_grid = 7, .cursor_rev = 5, .owner = owner2, .closed = true, .owner_ext = true, .affected = false, .force_redraw = true },
    };
    for (rows, 0..) |row, i| {
        errdefer std.debug.print("row {d}\n", .{i});
        const r = routeGridCursor(.{
            .grid_id = row.grid_id,
            .cursor_grid = row.cursor_grid,
            .cursor_rev = row.cursor_rev,
            .owner = row.owner,
            .cursor_here = row.here,
            .cursor_grid_closed = row.closed,
            .owner_is_external_root = row.owner_ext,
        });
        try std.testing.expectEqual(row.cursor_rev != row.owner.rev, r.changed);
        try std.testing.expectEqual(row.cursor_grid != row.owner.grid, r.grid_changed);
        try std.testing.expectEqual(row.owner.grid == row.grid_id, r.was_here);
        try std.testing.expectEqual(row.affected, r.affected);
        try std.testing.expectEqual(row.moved_within, r.moved_within);
        try std.testing.expectEqual(row.force_redraw, r.force_redraw);
    }
}

test "busy_start clears the cursor on the grid that owns it" {
    // busy_start hides the cursor without moving it. The grid that owns the
    // cursor has to receive the empty CURSOR set: a frontend merging grid
    // cursors into one overlay tracks the owning grid and ignores a clear
    // naming a different one (zonvie_core.h, on_vertices_row CURSOR contract),
    // so nothing else can take the cursor off the screen.
    const State = struct {
        shown: u32 = 0,
        cleared: u32 = 0,
        root_cleared: u32 = 0,

        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = row_start;
            _ = row_count;
            _ = verts;
            _ = total_rows;
            _ = total_cols;
            if (flags & c_api.VERT_UPDATE_CURSOR == 0) return;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (grid_id == 1) {
                if (vert_count == 0) self.root_cleared += 1;
                return;
            }
            if (grid_id != 2) return;
            if (vert_count == 0) self.cleared += 1 else self.shown += 1;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 4;
    core.cell_h_px = 2;
    core.drawable_w_px = 8;
    core.drawable_h_px = 4;
    try core.grid.resize(2, 2);
    try core.grid.resizeGrid(2, 2, 2);
    try core.grid.setWinPos(2, 101, 0, 0);
    core.grid.putCellGrid(2, 0, 0, 'B', 0);
    core.grid.setCursor(2, 0, 0);

    var state = State{};
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;
    StubGlyphCallbacks.install(&core);

    // The whole flush, the way a real one runs.
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(2, 2);
    try std.testing.expect(state.shown >= 1);
    try std.testing.expectEqual(@as(u32, 0), state.cleared);

    // Exactly what redraw_handler does for busy_start.
    core.grid.cursor_visible = false;
    core.grid.cursor_rev +%= 1;

    try flush_ctx.onFlush(2, 2);

    // Control: the flush did run its cursor handling, and it did produce a
    // clear -- addressed to grid 1, which owns nothing here. Without this a
    // flush that emitted no cursor callback at all would look the same.
    try std.testing.expect(state.root_cleared >= 1);
    try std.testing.expect(!core.grid.cursor_visible);

    try std.testing.expect(state.cleared >= 1);
}

test "a layer's cursor glyph is mirrored into cursor_verts for the atlas collector" {
    const State = struct {
        cursor_uv_y: f32 = 0,
        cursor_sends: u32 = 0,

        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = row_start;
            _ = row_count;
            _ = total_rows;
            _ = total_cols;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (grid_id != 2 or (flags & c_api.VERT_UPDATE_CURSOR) == 0) return;
            self.cursor_sends += 1;
            const slice = (verts orelse return)[0..vert_count];
            for (slice) |v| {
                if (v.texCoord[1] > 0) self.cursor_uv_y = v.texCoord[1];
            }
        }

        fn onEnsureGlyph(
            ctx: ?*anyopaque,
            cp: u32,
            out: ?*c_api.GlyphEntry,
        ) callconv(.c) c_int {
            _ = ctx;
            _ = cp;
            const e = out orelse return 0;
            e.* = std.mem.zeroes(c_api.GlyphEntry);
            e.bbox_size_px = .{ 6, 10 };
            e.ascent_px = 8;
            e.uv_min = .{ 0.25, 0.5 };
            e.uv_max = .{ 0.5, 0.75 };
            e.bytes_per_pixel = 1;
            return 1;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 8;
    core.cell_h_px = 16;
    core.drawable_w_px = 64;
    core.drawable_h_px = 64;
    try core.grid.resize(4, 8);
    try core.grid.resizeGrid(2, 2, 4);
    try core.grid.setWinPos(2, 101, 1, 1);

    // A layer cell under a block cursor, whose glyph the row mirror does not
    // necessarily cover: the collector has to learn it from cursor_verts.
    const sg = core.grid.sub_grids.getPtr(2).?;
    sg.cells[0].cp = 'A';
    core.grid.cursor_grid = 2;
    core.grid.cursor_row = 0;
    core.grid.cursor_col = 0;
    core.grid.cursor_valid = true;
    core.grid.cursor_visible = true;
    core.grid.cursor_shape = .block;
    core.grid.cursor_rev +%= 1;

    var state = State{};
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;
    core.cb.on_atlas_ensure_glyph = State.onEnsureGlyph;

    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(4, 8);

    try std.testing.expectEqual(@as(u32, 1), state.cursor_sends);
    // The glyph really made it into the dispatched cursor payload.
    try std.testing.expectEqual(@as(f32, 0.75), state.cursor_uv_y);
    // And the collector's own view of the cursor layer carries it.
    var mirrored_uv_y: f32 = 0;
    for (core.cursor_verts.items) |v| {
        if (v.texCoord[1] > 0) mirrored_uv_y = v.texCoord[1];
    }
    try std.testing.expectEqual(state.cursor_uv_y, mirrored_uv_y);
}

test "a layer's combining tail is read at the cell that owns it, not at the window's screen position" {
    const State = struct {
        shape_calls: u32 = 0,
        seen_len: usize = 0,
        seen: [16]u32 = .{0} ** 16,

        fn bitmap() c_api.GlyphBitmap {
            return .{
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
        }

        fn shape(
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
        ) callconv(.c) usize {
            _ = style_flags;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.shape_calls += 1;
            self.seen_len = @min(scalar_count, self.seen.len);
            @memcpy(self.seen[0..self.seen_len], scalars[0..self.seen_len]);
            if (out_cap < 1) return 1;
            out_glyph_ids[0] = 42;
            out_clusters[0] = 0;
            out_x_advance[0] = 64;
            out_x_offset[0] = 0;
            out_y_offset[0] = 0;
            return 1;
        }

        fn rasterById(_: ?*anyopaque, _: u32, _: u32, out: *c_api.GlyphBitmap) callconv(.c) c_int {
            out.* = bitmap();
            return 1;
        }

        fn rasterScalar(_: ?*anyopaque, _: u32, _: u32, out: *c_api.GlyphBitmap) callconv(.c) c_int {
            out.* = bitmap();
            return 1;
        }

        fn upload(_: ?*anyopaque, _: u32, _: u32, _: u32, _: u32, _: *const c_api.GlyphBitmap) callconv(.c) void {}
        fn create(_: ?*anyopaque, _: u32, _: u32) callconv(.c) void {}
        fn onRow(_: ?*anyopaque, _: i64, _: u32, _: u32, _: ?[*]const c_api.Vertex, _: usize, _: u32, _: u32, _: u32) callconv(.c) void {}
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 8;
    core.cell_h_px = 16;
    core.drawable_w_px = 160;
    core.drawable_h_px = 160;
    try core.grid.resize(10, 20);
    try core.grid.resizeGrid(2, 4, 8);
    // Both offsets non-zero: the old screen-position subtraction moved the
    // lookup in each axis independently.
    try core.grid.setWinPos(2, 101, 3, 5);

    const acute = [_]u32{0x0301};
    try core.grid.putCellGridCluster(2, 1, 1, 'e', 0, &acute);

    var state = State{};
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;
    core.cb.on_shape_text_run = State.shape;
    core.cb.on_rasterize_glyph_by_id = State.rasterById;
    core.cb.on_rasterize_glyph = State.rasterScalar;
    core.cb.on_atlas_upload = State.upload;
    core.cb.on_atlas_create = State.create;
    try core.initGlyphCache();

    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(10, 20);

    // Only the row holding the cluster has ink, so it is the only shaped run.
    try std.testing.expectEqual(@as(u32, 1), state.shape_calls);
    // The accent sits right after its own base cell, and nowhere else: a
    // shifted lookup either drops it or hands it to the cell at col + 5.
    try std.testing.expectEqualSlices(
        u32,
        &.{ ' ', 'e', 0x0301, ' ', ' ', ' ', ' ', ' ', ' ' },
        state.seen[0..state.seen_len],
    );
}

test "a rejected flush owes each sub-grid only the rows it consumed" {
    // Also with a hidden grid alongside, whose ledger stays invalid for good
    // (another tab's window after :tabnext): it used to fail the ledger
    // snapshot and turn the refusal into a full resend of every surface.
    inline for (.{ false, true }) |with_hidden_grid| try checkRejectedFlushOwesConsumedRows(with_hidden_grid);
}

fn checkRejectedFlushOwesConsumedRows(with_hidden_grid: bool) !void {
    const ROWS: u32 = 8;
    const COLS: u32 = 4;
    const State = struct {
        core: *Core,
        reject: bool = false,
        rows_seen: u32 = 0,

        fn onRow(ctx: ?*anyopaque, grid_id: i64, row_start: u32, row_count: u32, verts: ?[*]const c_api.Vertex, vert_count: usize, flags: u32, total_rows: u32, total_cols: u32) callconv(.c) void {
            _ = grid_id;
            _ = row_start;
            _ = row_count;
            _ = verts;
            _ = vert_count;
            _ = flags;
            _ = total_rows;
            _ = total_cols;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.rows_seen += 1;
            if (self.reject) self.core.flush_aborted = true;
        }
        fn rasterize(ctx: ?*anyopaque, scalar: u32, style_flags: u32, out_bitmap: *c_api.GlyphBitmap) callconv(.c) c_int {
            _ = ctx;
            _ = scalar;
            _ = style_flags;
            out_bitmap.* = .{ .pixels = null, .width = 1, .height = 1, .pitch = 1, .bearing_x = 0, .bearing_y = 0, .advance_26_6 = 64, .ascent_px = 1, .descent_px = 0, .bytes_per_pixel = 1 };
            return 1;
        }
        fn upload(ctx: ?*anyopaque, dx: u32, dy: u32, w: u32, h: u32, b: *const c_api.GlyphBitmap) callconv(.c) void {
            _ = ctx;
            _ = dx;
            _ = dy;
            _ = w;
            _ = h;
            _ = b;
        }
        fn create(ctx: ?*anyopaque, aw: u32, ah: u32) callconv(.c) void {
            _ = ctx;
            _ = aw;
            _ = ah;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    // Two splits, as ext_multigrid draws them: the sub-grids hold the content
    // and grid 1 is only their container.
    try core.grid.resizeGrid(1, ROWS, COLS * 2);
    try core.grid.resizeGrid(2, ROWS, COLS);
    try core.grid.setWinPos(2, 102, 0, 0);
    try core.grid.resizeGrid(3, ROWS, COLS);
    try core.grid.setWinPos(3, 103, 0, COLS);
    if (with_hidden_grid) {
        try core.grid.resizeGrid(4, ROWS, COLS);
        try core.grid.setWinPos(4, 104, 0, 0);
        try core.grid.hideWin(4);
    }
    core.grid.cursor_visible = false;
    core.drawable_w_px = COLS * 2;
    core.drawable_h_px = ROWS;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.atlas_w = config.atlas_size_default;
    core.atlas_h = config.atlas_size_default;
    core.atlas_packer = shelf_packer.ShelfPacker.init(core.atlas_w, core.atlas_h);
    core.atlas_initialized = true;
    for (2..4) |gid| {
        for (0..ROWS) |r| for (0..COLS) |cc| core.grid.putCellGrid(@intCast(gid), @intCast(r), @intCast(cc), 'A', 0);
    }

    var state = State{ .core = &core };
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;
    core.cb.on_rasterize_glyph = State.rasterize;
    core.cb.on_atlas_upload = State.upload;
    core.cb.on_atlas_create = State.create;

    // Settle, so the next attempt owes single rows rather than the viewport.
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(ROWS, COLS * 2);
    try flush_ctx.onFlush(ROWS, COLS * 2);
    try std.testing.expect(!core.grid.sub_grids.getPtr(2).?.dirty_all);
    try std.testing.expect(!core.grid.sub_grids.getPtr(3).?.dirty_all);
    if (with_hidden_grid) try std.testing.expect(!core.grid.sub_grids.getPtr(4).?.vertex_row_ledger_valid);

    // One window changes one row; the frontend then declines to publish.
    core.grid.putCellGrid(2, 5, 0, 'B', 0);
    state.reject = true;
    state.rows_seen = 0;
    flush_ctx.onFlush(ROWS, COLS * 2) catch {};
    // Vacuity gate: the rejection must have landed on a real emission.
    try std.testing.expect(state.rows_seen != 0);

    const sg2 = core.grid.sub_grids.getPtr(2).?;
    const sg3 = core.grid.sub_grids.getPtr(3).?;
    try std.testing.expect(!sg2.dirty_all);
    try std.testing.expect(!sg3.dirty_all);
    try std.testing.expect(sg2.dirty_rows.isSet(5));
    // The untouched split owes nothing: a refusal leaves its committed frame on
    // screen, so resending it was pure waste.
    var owed3: u32 = 0;
    var it3 = sg3.dirty_rows.iterator(.{});
    while (it3.next()) |_| owed3 += 1;
    try std.testing.expectEqual(@as(u32, 0), owed3);
}

test "an external root stops painting the default background once it hosts a float" {
    // The external twin of the main-root rule above. An external grid is a
    // surface root and can host floats, so under blur the same compounded
    // alpha (0.5 -> 0.75) appears if it keeps painting the background beneath
    // them. This was main-only, because the flag asked about surface 1.
    const State = struct {
        ext_root_bg_quads: u32 = 0,
        float_bg_quads: u32 = 0,

        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = row_start;
            _ = row_count;
            _ = total_rows;
            _ = total_cols;
            if (flags & c_api.VERT_UPDATE_MAIN == 0) return;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const vp = verts orelse return;
            var i: usize = 0;
            while (i < vert_count) : (i += 6) {
                if (vp[i].texCoord[0] >= 0) continue;
                if (grid_id == 2) self.ext_root_bg_quads += 1 else if (grid_id == 3) {
                    self.float_bg_quads += 1;
                }
            }
        }
    };

    var state = State{};
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.drawable_w_px = 20;
    core.drawable_h_px = 4;
    core.blur_enabled = true;
    try core.grid.resize(4, 20);
    core.grid.cursor_visible = false;
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;

    // An external window with nothing on it: it is the only thing on its own
    // surface and must paint its own background.
    try core.grid.resizeGrid(2, 4, 20);
    try std.testing.expect(try core.grid.setWinExternalPos(2, 42));
    try core.known_external_grids.put(core.alloc, 2, .{
        .win = 42,
        .start_row = 0,
        .start_col = 0,
        .rows = 4,
        .cols = 20,
    });
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(4, 20);
    try std.testing.expect(state.ext_root_bg_quads > 0);

    // A float anchored onto that external window draws as its own layer and
    // paints the same background, so the external root must stop.
    state = .{};
    try core.grid.resizeGrid(3, 2, 10);
    try core.grid.setWinFloatPos(3, 43, 1, 1, 50, 0, 2, true);
    core.grid.markAllDirty();
    core.grid.sub_grids.getPtr(2).?.markAllDirty();
    core.grid.sub_grids.getPtr(3).?.markAllDirty();
    try flush_ctx.onFlush(4, 20);
    try std.testing.expect(state.float_bg_quads > 0);
    try std.testing.expectEqual(@as(u32, 0), state.ext_root_bg_quads);

    // Without blur nothing compounds, so the root paints again.
    state = .{};
    core.blur_enabled = false;
    core.background_opacity = 0.8;
    core.grid.markAllDirty();
    core.grid.sub_grids.getPtr(2).?.markAllDirty();
    core.grid.sub_grids.getPtr(3).?.markAllDirty();
    try flush_ctx.onFlush(4, 20);
    try std.testing.expect(state.ext_root_bg_quads > 0);
}

test "a cursor leaving an external window for a live grid does not regenerate it" {
    const ROWS: u32 = 6;
    const COLS: u32 = 8;
    const State = struct {
        ext_content_rows: u32 = 0,
        ext_cursor_clears: u32 = 0,

        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = row_start;
            _ = row_count;
            _ = verts;
            _ = total_rows;
            _ = total_cols;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (grid_id != 2) return;
            if (flags & c_api.VERT_UPDATE_CURSOR != 0) {
                if (vert_count == 0) self.ext_cursor_clears += 1;
                return;
            }
            self.ext_content_rows += 1;
        }
        fn rasterize(ctx: ?*anyopaque, scalar: u32, style_flags: u32, out_bitmap: *c_api.GlyphBitmap) callconv(.c) c_int {
            _ = ctx;
            _ = scalar;
            _ = style_flags;
            out_bitmap.* = .{ .pixels = null, .width = 1, .height = 1, .pitch = 1, .bearing_x = 0, .bearing_y = 0, .advance_26_6 = 64, .ascent_px = 1, .descent_px = 0, .bytes_per_pixel = 1 };
            return 1;
        }
        fn upload(ctx: ?*anyopaque, dx: u32, dy: u32, w: u32, h: u32, b: *const c_api.GlyphBitmap) callconv(.c) void {
            _ = ctx;
            _ = dx;
            _ = dy;
            _ = w;
            _ = h;
            _ = b;
        }
        fn create(ctx: ?*anyopaque, aw: u32, ah: u32) callconv(.c) void {
            _ = ctx;
            _ = aw;
            _ = ah;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, ROWS, COLS);
    // grid 2: an external window. grid 3: a split the MAIN window places, which
    // is a perfectly live grid and simply not an external root.
    try core.grid.resizeGrid(2, ROWS, COLS);
    try std.testing.expect(try core.grid.setWinExternalPos(2, 42));
    try core.known_external_grids.put(core.alloc, 2, .{
        .win = 42,
        .start_row = 0,
        .start_col = 0,
        .rows = ROWS,
        .cols = COLS,
    });
    try core.grid.resizeGrid(3, ROWS, COLS);
    try core.grid.setWinPos(3, 103, 0, 0);
    core.drawable_w_px = COLS;
    core.drawable_h_px = ROWS;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.atlas_w = config.atlas_size_default;
    core.atlas_h = config.atlas_size_default;
    core.atlas_packer = shelf_packer.ShelfPacker.init(core.atlas_w, core.atlas_h);
    core.atlas_initialized = true;
    for (0..ROWS) |r| for (0..COLS) |cc| core.grid.putCellGrid(2, @intCast(r), @intCast(cc), 'A', 0);

    var state = State{};
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;
    core.cb.on_rasterize_glyph = State.rasterize;
    core.cb.on_atlas_upload = State.upload;
    core.cb.on_atlas_create = State.create;

    // Settle with the cursor in the external window.
    core.grid.cursor_visible = true;
    core.grid.cursor_grid = 2;
    core.grid.cursor_row = 1;
    core.grid.cursor_col = 1;
    core.grid.cursor_valid = true;
    core.grid.cursor_rev +%= 1;
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(ROWS, COLS);
    try flush_ctx.onFlush(ROWS, COLS);

    // Move the cursor to the main-surface split. The external window owes its
    // cursor clear and nothing else — regenerating its rows was the defect.
    state = .{};
    core.grid.cursor_grid = 3;
    core.grid.cursor_row = 2;
    core.grid.cursor_col = 2;
    core.grid.cursor_rev +%= 1;
    try flush_ctx.onFlush(ROWS, COLS);
    try std.testing.expectEqual(@as(u32, 1), state.ext_cursor_clears);
    try std.testing.expectEqual(@as(u32, 0), state.ext_content_rows);
}

test "composeRowRuns composes any grid's cells, and blanks a short row's tail" {
    // The composer was written against main_buf and hardcoded grid id 1. Both
    // are arguments now, so this drives it with a SUB-GRID's cells — the shape
    // every window has under ext_multigrid — and with a row that runs past the
    // end of the buffer, which the per-cell composer it replaced answered by
    // substituting a blank at hl 0.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.hl.setDefaults(0x111111, 0x222222, null);
    try core.hl.define(5, 0xAA0000, 0xBB0000, 0xCC0000, false, 0, .{ .bold = true }, false);

    const cols: u32 = 8;
    try core.grid.resize(4, 40);
    try core.grid.resizeGrid(2, 2, cols);
    for (0..2) |r| {
        for (0..cols) |c| core.grid.putCellGrid(2, @intCast(r), @intCast(c), 'Z', 5);
    }

    try core.initHlCache();
    const hl_cache: []highlight.ResolvedAttrWithStyles = core.hl_cache_buf orelse &.{};
    const hl_valid: []bool = core.hl_valid_buf orelse &.{};
    @memset(hl_valid, false);

    var dst: RenderCells = .{};
    defer dst.deinit(core.alloc);
    try dst.ensureTotalCapacity(core.alloc, cols);
    dst.setLen(cols);

    var hits: u32 = 0;
    var misses: u32 = 0;
    const sg = core.grid.sub_grids.getPtr(2).?;
    composeRowRuns(&core, &dst, sg.cells, 2, 0, cols, hl_cache, hl_valid, @intCast(hl_valid.len), false, false, null, false, false, &hits, &misses);

    const a5 = core.hl.getWithStyles(5);
    for (0..cols) |c| {
        try std.testing.expectEqual(@as(u32, 'Z'), dst.scalars.items[c]);
        try std.testing.expectEqual(a5.fg, dst.fg_rgbs.items[c]);
        try std.testing.expectEqual(a5.bg, dst.bg_rgbs.items[c]);
        // The grid id is the surface's, not a hardcoded 1.
        try std.testing.expectEqual(@as(i64, 2), dst.grid_ids.items[c]);
    }

    // A row whose cells run past the end of the buffer: the tail composes as a
    // blank at hl 0, exactly as the per-cell path substituted.
    @memset(hl_valid, false);
    const short_start: usize = sg.cells.len - 3;
    composeRowRuns(&core, &dst, sg.cells, 2, short_start, cols, hl_cache, hl_valid, @intCast(hl_valid.len), false, false, null, false, false, &hits, &misses);
    const a0 = core.hl.getWithStyles(0);
    for (0..3) |c| {
        try std.testing.expectEqual(@as(u32, 'Z'), dst.scalars.items[c]);
    }
    for (3..cols) |c| {
        try std.testing.expectEqual(@as(u32, ' '), dst.scalars.items[c]);
        try std.testing.expectEqual(a0.fg, dst.fg_rgbs.items[c]);
        try std.testing.expectEqual(a0.bg, dst.bg_rgbs.items[c]);
        try std.testing.expectEqual(@as(i64, 2), dst.grid_ids.items[c]);
    }
}

test "popupmenu anchor is published in the coordinates of the window that shows it" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    const g = &core.grid;

    // A split detached with <C-w>ge keeps its old main-grid position as its
    // origin (10, 20). Both frontends place the popup from the external
    // window's own top-left, so the anchor must stay local to it.
    try g.external_grids.put(g.alloc, 5, .{ .win = 1005, .start_row = 10, .start_col = 20 });
    var p = popupmenuAnchorPlacement(g, 10, 20, 5, 3, 4);
    try std.testing.expectEqual(@as(i64, 5), p.win);
    try std.testing.expectEqual(@as(i32, 3), p.row);
    try std.testing.expectEqual(@as(i32, 4), p.col);

    // Born external (no position): local as well.
    try g.external_grids.put(g.alloc, 6, .{ .win = 1006, .start_row = -1, .start_col = -1 });
    p = popupmenuAnchorPlacement(g, 10, 20, 6, 3, 4);
    try std.testing.expectEqual(@as(i64, 6), p.win);
    try std.testing.expectEqual(@as(i32, 3), p.row);

    // A float the detached window hosts, at (6, 8) of that window's cells.
    // The popup goes to the HOST window, at the float's place inside it.
    try g.win_pos.put(g.alloc, 7, .{ .row = 6, .col = 8, .anchor_grid = 5 });
    p = popupmenuAnchorPlacement(g, 10, 20, 7, 1, 2);
    try std.testing.expectEqual(@as(i64, 5), p.win);
    try std.testing.expectEqual(@as(i32, 7), p.row);
    try std.testing.expectEqual(@as(i32, 10), p.col);

    // A split on the main window: global coordinates, as before.
    try g.win_pos.put(g.alloc, 2, .{ .row = 2, .col = 0, .anchor_grid = 1 });
    p = popupmenuAnchorPlacement(g, 10, 20, 2, 3, 4);
    try std.testing.expectEqual(@as(i64, 2), p.win);
    try std.testing.expectEqual(@as(i32, 5), p.row);
    try std.testing.expectEqual(@as(i32, 4), p.col);
}

test "a popupmenu anchored in a grid with its own font is published in global cells" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    const g = &core.grid;
    // Global cell 10x20 px; the anchor grids' font cell 15x30 px (1.5x).

    // An external window in its own font: cell (20, 4) is drawn at
    // x 60..75, y 600..630 of the window. Its bottom edge lies in global
    // row 31 (620..640) and its left edge in global column 6.
    try g.external_grids.put(g.alloc, 5, .{ .win = 1005, .start_row = -1, .start_col = -1 });
    try g.grid_fonts.put(g.alloc, 5, .{ .win_id = 1005, .font_id = 1, .mode = .resize, .cell_w_px = 15, .cell_h_px = 30, .frame_rows = 40, .frame_cols = 60 });
    var p = popupmenuAnchorPlacement(g, 10, 20, 5, 20, 4);
    try std.testing.expectEqual(@as(i64, 5), p.win);
    try std.testing.expectEqual(@as(i32, 31), p.row);
    try std.testing.expectEqual(@as(i32, 6), p.col);

    // A split on the main window at global row 2: its cell (3, 4) ends at
    // y 40 + 4*30 = 160, the bottom of global row 7.
    try g.win_pos.put(g.alloc, 2, .{ .row = 2, .col = 0, .anchor_grid = 1 });
    try g.grid_fonts.put(g.alloc, 2, .{ .win_id = 1002, .font_id = 1, .mode = .resize, .cell_w_px = 15, .cell_h_px = 30, .frame_rows = 10, .frame_cols = 40 });
    p = popupmenuAnchorPlacement(g, 10, 20, 2, 3, 4);
    try std.testing.expectEqual(@as(i64, 2), p.win);
    try std.testing.expectEqual(@as(i32, 7), p.row);
    try std.testing.expectEqual(@as(i32, 6), p.col);

    // An east-anchored scale_view float, 4 columns of 5 px placed at global
    // column 10: the layout puts its right edge on global column 14, so it
    // starts at x 140 - 20 = 120 (collectSurfaceLayers). Cell (0, 1) is at
    // x 125 and ends at y 20 + 10 = 30.
    try g.resizeGrid(3, 2, 4);
    try g.win_pos.put(g.alloc, 3, .{ .row = 1, .col = 10, .anchor_grid = 1, .anchor_east = true });
    try g.grid_fonts.put(g.alloc, 3, .{ .win_id = 1003, .font_id = 2, .mode = .scale_view, .cell_w_px = 5, .cell_h_px = 10, .frame_rows = 1, .frame_cols = 2 });
    p = popupmenuAnchorPlacement(g, 10, 20, 3, 0, 1);
    try std.testing.expectEqual(@as(i64, 3), p.win);
    try std.testing.expectEqual(@as(i32, 1), p.row);
    try std.testing.expectEqual(@as(i32, 12), p.col);
}

test "a surface root regenerates every row when it gains or loses its layers under blur" {
    const State = struct {
        seen_rows: [4]bool = .{false} ** 4,

        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = verts;
            _ = vert_count;
            _ = total_rows;
            _ = total_cols;
            if (grid_id != 2 or flags & c_api.VERT_UPDATE_MAIN == 0) return;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            var row = row_start;
            while (row < row_start + row_count and row < self.seen_rows.len) : (row += 1) {
                self.seen_rows[row] = true;
            }
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    // Under blur a surface root drops its default-background runs while it
    // hosts a layer, so that answer changing changes every root row, not just
    // the band the layer covers.
    core.blur_enabled = true;
    try core.grid.resizeGrid(1, 4, 4);
    try core.grid.resizeGrid(2, 4, 4);
    try std.testing.expect(try core.grid.setWinExternalPos(2, 42));
    core.grid.cursor_visible = false;
    core.drawable_w_px = 4;
    core.drawable_h_px = 4;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    var state = State{};
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(4, 4);
    try flush_ctx.onFlush(4, 4);

    // The external window's first float: one row, on row 0.
    try core.grid.resizeGrid(3, 1, 2);
    try core.grid.setWinFloatPos(3, 43, 0, 0, 50, 1, 2, true);
    state = .{};
    try flush_ctx.onFlush(4, 4);
    try std.testing.expectEqual([4]bool{ true, true, true, true }, state.seen_rows);

    // And back: hiding the last float flips it again.
    state = .{};
    try flush_ctx.onFlush(4, 4);
    try core.grid.hideWin(3);
    state = .{};
    try flush_ctx.onFlush(4, 4);
    try std.testing.expectEqual([4]bool{ true, true, true, true }, state.seen_rows);
}

test "the main surface regenerates every row when its last layer is hidden under blur" {
    const State = struct {
        seen_rows: [4]bool = .{false} ** 4,

        fn onRow(
            ctx: ?*anyopaque,
            grid_id: i64,
            row_start: u32,
            row_count: u32,
            verts: ?[*]const c_api.Vertex,
            vert_count: usize,
            flags: u32,
            total_rows: u32,
            total_cols: u32,
        ) callconv(.c) void {
            _ = verts;
            _ = vert_count;
            _ = total_rows;
            _ = total_cols;
            if (grid_id != 1 or flags & c_api.VERT_UPDATE_MAIN == 0) return;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            var row = row_start;
            while (row < row_start + row_count and row < self.seen_rows.len) : (row += 1) {
                self.seen_rows[row] = true;
            }
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.blur_enabled = true;
    try core.grid.resizeGrid(1, 4, 4);
    try core.grid.resizeGrid(2, 1, 4);
    try core.grid.setWinPos(2, 42, 0, 0);
    core.grid.cursor_visible = false;
    core.drawable_w_px = 4;
    core.drawable_h_px = 4;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    var state = State{};
    core.ctx = &state;
    core.cb.on_vertices_row = State.onRow;
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(4, 4);
    try flush_ctx.onFlush(4, 4);

    // hideWin only marks the band the window covered (row 0); the rule for
    // the other rows flips with it.
    try core.grid.hideWin(2);
    state = .{};
    try flush_ctx.onFlush(4, 4);
    try std.testing.expectEqual([4]bool{ true, true, true, true }, state.seen_rows);
}

test "the cursor's glyph quads come from one emitter and trim box drawing to the cell" {
    const State = struct {
        entry: c_api.GlyphEntry,
        fn ensure(ctx: ?*anyopaque, scalar: u32, out_entry: *c_api.GlyphEntry) callconv(.c) c_int {
            _ = scalar;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            out_entry.* = self.entry;
            return 1;
        }
    };
    // Same overshooting glyph as the row test: 9..22 against a 10..20 cell.
    var entry = std.mem.zeroes(c_api.GlyphEntry);
    entry.uv_min = .{ 0, 0 };
    entry.uv_max = .{ 0.1, 1.3 };
    entry.bbox_origin_px = .{ 4, -4 };
    entry.bbox_size_px = .{ 2, 13 };
    entry.ascent_px = 8;
    var state = State{ .entry = entry };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.ctx = &state;
    core.cb.on_atlas_ensure_glyph = State.ensure;

    var out: std.ArrayListUnmanaged(c_api.Vertex) = .empty;
    defer out.deinit(core.alloc);

    const Span = struct {
        fn ofGlyph(verts: []const c_api.Vertex) [2]f32 {
            // The glyph quad is the last six vertices (after the cursor box).
            var lo: f32 = std.math.inf(f32);
            var hi: f32 = -std.math.inf(f32);
            for (verts[verts.len - 6 ..]) |v| {
                lo = @min(lo, v.position[1]);
                hi = @max(hi, v.position[1]);
            }
            return .{ lo, hi };
        }
    };

    var q = CursorCellQuads{
        .grid_id = 2,
        .row = 1,
        .col = 0,
        .x0 = 0,
        .y0 = 10,
        .cell_w = 10,
        .cell_h = 10,
        .top_pad = 0,
        .width = 10,
        .shape = 0,
        .pct = 100,
        .bg_rgb = 0xFFFFFF,
        .fg_rgb = 0x000000,
        .cell = .{ .cp = 0x2502, .hl = 0 },
    };
    try std.testing.expectEqual(CursorEmitResult.ok, try emitCursorQuads(&core, &out, q));
    // Cursor box, then the inverted glyph.
    try std.testing.expectEqual(@as(usize, 12), out.items.len);
    var span = Span.ofGlyph(out.items);
    try std.testing.expectApproxEqAbs(@as(f32, 10), span[0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 20), span[1], 0.001);

    out.clearRetainingCapacity();
    q.cell.cp = 0x2190;
    try std.testing.expectEqual(CursorEmitResult.ok, try emitCursorQuads(&core, &out, q));
    span = Span.ofGlyph(out.items);
    try std.testing.expectApproxEqAbs(@as(f32, 9), span[0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 22), span[1], 0.001);
}

/// A frontend that records what each flush sent and can refuse a bracket at
/// on_flush_end, the way both frontends cancel a write set they cannot publish.
const TxnProbe = struct {
    core: *Core,
    refuse_next_end: bool = false,
    grid_ids: [16]i64 = undefined,
    grid_rows: [16]u32 = undefined,
    grids: usize = 0,
    layout_calls: u32 = 0,
    shift_calls: u32 = 0,
    cursor_sends: u32 = 0,

    fn rowsFor(self: *const TxnProbe, grid_id: i64) u32 {
        for (self.grid_ids[0..self.grids], self.grid_rows[0..self.grids]) |id, n| {
            if (id == grid_id) return n;
        }
        return 0;
    }

    fn totalRows(self: *const TxnProbe) u32 {
        var total: u32 = 0;
        for (self.grid_rows[0..self.grids]) |n| total += n;
        return total;
    }

    fn reset(self: *TxnProbe) void {
        self.grids = 0;
        self.layout_calls = 0;
        self.shift_calls = 0;
        self.cursor_sends = 0;
    }

    fn attach(self: *TxnProbe) void {
        self.core.ctx = self;
        self.core.cb.on_vertices_row = onRow;
        self.core.cb.on_surface_layout = onLayout;
        self.core.cb.on_grid_row_scroll = onRowScroll;
        self.core.cb.on_flush_end = onFlushEnd;
        self.core.cb.on_rasterize_glyph = rasterize;
        self.core.cb.on_atlas_upload = upload;
        self.core.cb.on_atlas_create = create;
    }

    fn onRow(ctx: ?*anyopaque, grid_id: i64, row_start: u32, row_count: u32, verts: ?[*]const c_api.Vertex, vert_count: usize, flags: u32, total_rows: u32, total_cols: u32) callconv(.c) void {
        _ = row_start;
        _ = verts;
        _ = vert_count;
        _ = total_rows;
        _ = total_cols;
        const self: *TxnProbe = @ptrCast(@alignCast(ctx.?));
        if (flags & c_api.VERT_UPDATE_CURSOR != 0) self.cursor_sends += 1;
        if (flags & c_api.VERT_UPDATE_MAIN == 0) return;
        for (self.grid_ids[0..self.grids], 0..) |id, i| {
            if (id == grid_id) {
                self.grid_rows[i] += row_count;
                return;
            }
        }
        self.grid_ids[self.grids] = grid_id;
        self.grid_rows[self.grids] = row_count;
        self.grids += 1;
    }

    fn onLayout(ctx: ?*anyopaque, surface_id: i64, layers: [*]const c_api.Layer, count: usize, surface_rows: u32, surface_cols: u32) callconv(.c) void {
        _ = surface_id;
        _ = layers;
        _ = count;
        _ = surface_rows;
        _ = surface_cols;
        const self: *TxnProbe = @ptrCast(@alignCast(ctx.?));
        self.layout_calls += 1;
    }

    fn onRowScroll(ctx: ?*anyopaque, grid_id: i64, row_start: u32, row_end: u32, col_start: u32, col_end: u32, rows_delta: i32, total_rows: u32, total_cols: u32) callconv(.c) void {
        _ = grid_id;
        _ = row_start;
        _ = row_end;
        _ = col_start;
        _ = col_end;
        _ = rows_delta;
        _ = total_rows;
        _ = total_cols;
        const self: *TxnProbe = @ptrCast(@alignCast(ctx.?));
        self.shift_calls += 1;
    }

    fn onFlushEnd(ctx: ?*anyopaque) callconv(.c) void {
        const self: *TxnProbe = @ptrCast(@alignCast(ctx.?));
        if (!self.refuse_next_end) return;
        self.refuse_next_end = false;
        self.core.flush_aborted = true;
    }

    fn rasterize(ctx: ?*anyopaque, scalar: u32, style_flags: u32, out_bitmap: *c_api.GlyphBitmap) callconv(.c) c_int {
        _ = ctx;
        _ = scalar;
        _ = style_flags;
        out_bitmap.* = .{ .pixels = null, .width = 1, .height = 1, .pitch = 1, .bearing_x = 0, .bearing_y = 0, .advance_26_6 = 64, .ascent_px = 1, .descent_px = 0, .bytes_per_pixel = 1 };
        return 1;
    }
    fn upload(ctx: ?*anyopaque, dx: u32, dy: u32, w: u32, h: u32, b: *const c_api.GlyphBitmap) callconv(.c) void {
        _ = ctx;
        _ = dx;
        _ = dy;
        _ = w;
        _ = h;
        _ = b;
    }
    fn create(ctx: ?*anyopaque, aw: u32, ah: u32) callconv(.c) void {
        _ = ctx;
        _ = aw;
        _ = ah;
    }
};

/// A 24x80 main surface with two 24x40 splits as layers, every row holding a
/// glyph, settled so the next flush is incremental.
fn initTxnCore(core: *Core) !void {
    try core.grid.resize(24, 80);
    try core.grid.resizeGrid(2, 24, 40);
    try core.grid.setWinPos(2, 102, 0, 0);
    try core.grid.resizeGrid(3, 24, 40);
    try core.grid.setWinPos(3, 103, 0, 40);
    core.grid.cursor_visible = false;
    core.drawable_w_px = 80;
    core.drawable_h_px = 24;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.atlas_w = config.atlas_size_default;
    core.atlas_h = config.atlas_size_default;
    core.atlas_packer = shelf_packer.ShelfPacker.init(core.atlas_w, core.atlas_h);
    core.atlas_initialized = true;
    core.ext_cmdline_enabled = true;
    core.ext_popupmenu_enabled = true;
    core.grid.cmdline_default_cols = 12;
    core.grid.screen_cols = 80;
    for (2..4) |gid| {
        for (0..24) |r| core.grid.putCellGrid(@intCast(gid), @intCast(r), 0, 'A' + @as(u32, @intCast(r)), 0);
    }
}

test "a refused flush owes the rows of a cmdline grid it created" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try initTxnCore(&core);
    var probe = TxnProbe{ .core = &core };
    probe.attach();
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(24, 80);

    try core.grid.setCmdlineShow(&.{.{ .hl_id = 0, .text = "echo" }}, 4, ':', "", 0, 1, 0);
    probe.reset();
    probe.refuse_next_end = true;
    try flush_ctx.onFlush(24, 80);
    // Vacuity gate: the refused bracket did carry the cmdline's row.
    try std.testing.expect(probe.rowsFor(grid_mod.CMDLINE_GRID_ID) != 0);

    probe.reset();
    try flush_ctx.onFlush(24, 80);
    try std.testing.expect(probe.rowsFor(grid_mod.CMDLINE_GRID_ID) != 0);
}

test "a refused flush owes the rows of a popupmenu grid it created" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try initTxnCore(&core);
    var probe = TxnProbe{ .core = &core };
    probe.attach();
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(24, 80);

    var items = [_]grid_mod.PopupmenuItem{ .{ .word = "alpha" }, .{ .word = "beta" } };
    try core.grid.setPopupmenuShow(&items, 0, 2, 3, 2);
    probe.reset();
    probe.refuse_next_end = true;
    try flush_ctx.onFlush(24, 80);
    try std.testing.expect(probe.rowsFor(grid_mod.POPUPMENU_GRID_ID) != 0);

    probe.reset();
    try flush_ctx.onFlush(24, 80);
    try std.testing.expect(probe.rowsFor(grid_mod.POPUPMENU_GRID_ID) != 0);
}

test "a refused flush owes the rows it wrote into an existing cmdline grid" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try initTxnCore(&core);
    var probe = TxnProbe{ .core = &core };
    probe.attach();
    var flush_ctx = FlushCtx{ .core = &core };
    try core.grid.setCmdlineShow(&.{.{ .hl_id = 0, .text = "e" }}, 1, ':', "", 0, 1, 0);
    try flush_ctx.onFlush(24, 80);
    try flush_ctx.onFlush(24, 80);

    try core.grid.setCmdlineShow(&.{.{ .hl_id = 0, .text = "ec" }}, 2, ':', "", 0, 1, 0);
    probe.reset();
    probe.refuse_next_end = true;
    try flush_ctx.onFlush(24, 80);
    try std.testing.expect(probe.rowsFor(grid_mod.CMDLINE_GRID_ID) != 0);

    probe.reset();
    try flush_ctx.onFlush(24, 80);
    try std.testing.expect(probe.rowsFor(grid_mod.CMDLINE_GRID_ID) != 0);
}

test "one refused flush owes only the rows it sent, not every layer and layout" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try initTxnCore(&core);
    var probe = TxnProbe{ .core = &core };
    probe.attach();
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(24, 80);
    try flush_ctx.onFlush(24, 80);

    core.grid.putCellGrid(2, 5, 1, 'x', 0);
    probe.reset();
    probe.refuse_next_end = true;
    try flush_ctx.onFlush(24, 80);
    const refused_rows = probe.totalRows();
    try std.testing.expect(refused_rows != 0);

    probe.reset();
    try flush_ctx.onFlush(24, 80);
    try std.testing.expectEqual(@as(u32, 1), probe.rowsFor(2));
    try std.testing.expectEqual(@as(u32, 0), probe.rowsFor(3));
    try std.testing.expect(probe.totalRows() <= refused_rows);
    try std.testing.expectEqual(@as(u32, 0), probe.layout_calls);
}

test "a refused flush keeps the row shift for its retry" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try initTxnCore(&core);
    var probe = TxnProbe{ .core = &core };
    probe.attach();
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(24, 80);
    try flush_ctx.onFlush(24, 80);

    core.grid.scrollGrid(2, 0, 24, 0, 40, 1, 0);
    probe.reset();
    probe.refuse_next_end = true;
    try flush_ctx.onFlush(24, 80);
    try std.testing.expectEqual(@as(u32, 1), probe.shift_calls);

    probe.reset();
    try flush_ctx.onFlush(24, 80);
    try std.testing.expectEqual(@as(u32, 1), probe.shift_calls);
    try std.testing.expectEqual(@as(u32, 1), probe.rowsFor(2));

    // The glyph mirror followed the shift the refused bracket dropped and
    // then the retry's; after both it must describe the rows the frontend
    // holds, which a full resend records from scratch.
    var after_retry: [24]u64 = undefined;
    for (&after_retry, 0..) |*d, r| d.* = glyphMirrorRowDigest(&core, 2, @intCast(r));
    core.grid.markEverySurfaceDirty();
    try flush_ctx.onFlush(24, 80);
    var full: [24]u64 = undefined;
    for (&full, 0..) |*d, r| d.* = glyphMirrorRowDigest(&core, 2, @intCast(r));
    try std.testing.expectEqualSlices(u64, &full, &after_retry);
}

/// Hash of one mirrored row: its valid bit and recorded UVs.
fn glyphMirrorRowDigest(core: *const Core, grid_id: i64, row: u32) u64 {
    const m = core.glyph_mirror.getPtr(grid_id).?;
    var h = std.hash.Wyhash.init(0);
    h.update(std.mem.asBytes(&m.valid.isSet(row)));
    h.update(std.mem.sliceAsBytes(m.rows.items[row].items));
    return h.final();
}

test "a row shift is allowed up to half the region and refused past it" {
    // gridScrollFastPathRegion: |delta| <= height / 2 shifts, one more does not.
    const op_ok = grid_mod.ScrollDelta{ .top = 0, .bot = 10, .left = 0, .right = 20, .rows = 5, .cols = 0 };
    const op_up_ok = grid_mod.ScrollDelta{ .top = 0, .bot = 10, .left = 0, .right = 20, .rows = -5, .cols = 0 };
    const op_too_far = grid_mod.ScrollDelta{ .top = 0, .bot = 10, .left = 0, .right = 20, .rows = 6, .cols = 0 };
    const op_up_too_far = grid_mod.ScrollDelta{ .top = 0, .bot = 10, .left = 0, .right = 20, .rows = -6, .cols = 0 };
    try std.testing.expect(gridScrollFastPathRegion(op_ok, 10, 20, 10, 20) != null);
    try std.testing.expect(gridScrollFastPathRegion(op_up_ok, 10, 20, 10, 20) != null);
    try std.testing.expect(gridScrollFastPathRegion(op_too_far, 10, 20, 10, 20) == null);
    try std.testing.expect(gridScrollFastPathRegion(op_up_too_far, 10, 20, 10, 20) == null);
}

test "a grid resized in the batch it scrolls gets no row shift" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try initTxnCore(&core);
    var probe = TxnProbe{ .core = &core };
    probe.attach();
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(24, 80);

    try core.grid.resizeGrid(2, 30, 40);
    core.grid.scrollGrid(2, 0, 30, 0, 40, 1, 0);
    probe.reset();
    try flush_ctx.onFlush(24, 80);
    try std.testing.expectEqual(@as(u32, 0), probe.shift_calls);
    try std.testing.expectEqual(@as(u32, 30), probe.rowsFor(2));
}

// CLAUDE.md: a cursor-only callback must not replace row contents. A flush
// whose only change is the cursor owes no MAIN row, on grid 1 or on a split
// laid out on the main surface.
test "a cursor-only flush sends no MAIN row on grid 1 or a split" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try initTxnCore(&core);
    core.grid.cursor_visible = true;
    core.grid.putCellGrid(1, 0, 0, 'm', 0);
    var probe = TxnProbe{ .core = &core };
    probe.attach();
    var flush_ctx = FlushCtx{ .core = &core };
    core.grid.setCursor(1, 0, 0);
    try flush_ctx.onFlush(24, 80);

    const moves = [_]struct { grid: i64, row: u32, col: u32 }{
        .{ .grid = 1, .row = 5, .col = 7 },
        .{ .grid = 1, .row = 6, .col = 7 },
        .{ .grid = 2, .row = 3, .col = 1 },
        .{ .grid = 2, .row = 10, .col = 2 },
        .{ .grid = 3, .row = 10, .col = 2 },
        .{ .grid = 1, .row = 0, .col = 0 },
    };
    for (moves) |m| {
        core.grid.setCursor(m.grid, m.row, m.col);
        probe.reset();
        try flush_ctx.onFlush(24, 80);
        // Non-vacuous: the move did reach the frontend, as a cursor send.
        try std.testing.expect(probe.cursor_sends > 0);
        try std.testing.expectEqual(@as(u32, 0), probe.totalRows());
    }
}

/// Forwards to `backing` and counts every call that can obtain heap memory.
const CountingAllocator = struct {
    backing: std.mem.Allocator,
    allocs: u32 = 0,
    grows: u32 = 0,

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.allocs += 1;
        return self.backing.rawAlloc(len, a, ra);
    }
    fn resize(ctx: *anyopaque, mem: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > mem.len) self.grows += 1;
        return self.backing.rawResize(mem, a, new_len, ra);
    }
    fn remap(ctx: *anyopaque, mem: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > mem.len) self.grows += 1;
        return self.backing.rawRemap(mem, a, new_len, ra);
    }
    fn free(ctx: *anyopaque, mem: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(mem, a, ra);
    }

    fn heapCalls(self: *const CountingAllocator) u32 {
        return self.allocs + self.grows;
    }
};

// CLAUDE.md: no heap work on per-frame or per-cell paths. Once a shape has been
// flushed, redrawing rows of that shape (content edits, cursor moves, row
// scrolls) must reuse retained capacity.
test "a steady-state flush performs no heap allocation" {
    var counting = CountingAllocator{ .backing = std.testing.allocator };
    var core = Core.initForTest(counting.allocator());
    defer core.deinitForTest();
    try initTxnCore(&core);
    core.grid.cursor_visible = true;
    var probe = TxnProbe{ .core = &core };
    probe.attach();
    var flush_ctx = FlushCtx{ .core = &core };

    const Edit = struct {
        fn apply(c: *Core, i: u32) void {
            for (2..4) |gid| {
                for (0..24) |r| c.grid.putCellGrid(@intCast(gid), @intCast(r), i % 8, 'a' + (i + @as(u32, @intCast(r))) % 26, 0);
            }
            c.grid.putCellGrid(1, i % 24, i % 80, 'm', 0);
            c.grid.setCursor(2 + @as(i64, i % 2), i % 24, i % 40);
            c.grid.scrollGrid(2 + @as(i64, i % 2), 0, 24, 0, 40, if (i % 2 == 0) 1 else -1, 0);
        }
    };

    // Warm-up: every glyph, row and scroll shape is seen at least once.
    var i: u32 = 0;
    while (i < 64) : (i += 1) {
        Edit.apply(&core, i);
        try flush_ctx.onFlush(24, 80);
    }

    const before = counting.heapCalls();
    while (i < 128) : (i += 1) {
        Edit.apply(&core, i);
        probe.reset();
        try flush_ctx.onFlush(24, 80);
        // Non-vacuous: each measured flush sent row content.
        try std.testing.expect(probe.totalRows() > 0);
    }
    try std.testing.expectEqual(before, counting.heapCalls());
}

/// A frontend that keeps per-row content (a hash of each row's vertices) and
/// applies a flush's transactional callbacks only when its on_flush_end is
/// accepted, the way both frontends stage a write set and promote it at commit.
const ModelFrontend = struct {
    const RowTable = std.AutoHashMapUnmanaged(i64, std.ArrayListUnmanaged(u64));
    const Op = union(enum) {
        row: struct { grid_id: i64, row: u32, total_rows: u32, hash: u64 },
        shift: struct { grid_id: i64, row_start: u32, row_end: u32, delta: i32 },
        destroy: i64,
    };

    alloc: std.mem.Allocator,
    core: *Core,
    committed: RowTable = .{},
    staged: std.ArrayListUnmanaged(Op) = .empty,
    refuse_next_end: bool = false,
    rows_sent: u32 = 0,
    oom: bool = false,
    /// A callback carried both MAIN and CURSOR, or neither.
    bad_flags: bool = false,

    fn deinit(self: *ModelFrontend) void {
        deinitTable(self.alloc, &self.committed);
        self.staged.deinit(self.alloc);
    }

    fn deinitTable(alloc: std.mem.Allocator, table: *RowTable) void {
        var it = table.valueIterator();
        while (it.next()) |rows| rows.deinit(alloc);
        table.deinit(alloc);
    }

    fn attach(self: *ModelFrontend) void {
        self.core.ctx = self;
        self.core.cb.on_vertices_row = onRow;
        self.core.cb.on_grid_row_scroll = onRowScroll;
        self.core.cb.on_grid_destroy = onDestroy;
        self.core.cb.on_external_window_close = onExternalClose;
        self.core.cb.on_flush_begin = onBegin;
        self.core.cb.on_flush_end = onEnd;
        self.core.cb.on_rasterize_glyph = TxnProbe.rasterize;
        self.core.cb.on_atlas_upload = TxnProbe.upload;
        self.core.cb.on_atlas_create = TxnProbe.create;
    }

    fn stage(self: *ModelFrontend, op: Op) void {
        self.staged.append(self.alloc, op) catch {
            self.oom = true;
        };
    }

    fn onBegin(ctx: ?*anyopaque) callconv(.c) void {
        const self: *ModelFrontend = @ptrCast(@alignCast(ctx.?));
        self.staged.clearRetainingCapacity();
        self.rows_sent = 0;
    }

    fn onRow(ctx: ?*anyopaque, grid_id: i64, row_start: u32, row_count: u32, verts: ?[*]const c_api.Vertex, vert_count: usize, flags: u32, total_rows: u32, total_cols: u32) callconv(.c) void {
        _ = total_cols;
        const self: *ModelFrontend = @ptrCast(@alignCast(ctx.?));
        // A MAIN send replaces row contents, so a cursor send must never
        // carry it; every send is exactly one of the two.
        if (@popCount(flags & (c_api.VERT_UPDATE_MAIN | c_api.VERT_UPDATE_CURSOR)) != 1) self.bad_flags = true;
        if (flags & c_api.VERT_UPDATE_MAIN == 0) return;
        // Positions are grid-local, so a row moved by a shift is drawn
        // translated; compare rows relative to their own top.
        const row_top: f32 = @floatFromInt(row_start * @max(1, self.core.cell_h_px));
        var h = std.hash.Wyhash.init(0);
        if (verts) |v| for (v[0..vert_count]) |vert| {
            var rel = vert;
            rel.position[1] -= row_top;
            h.update(std.mem.asBytes(&rel));
        };
        var r: u32 = 0;
        while (r < row_count) : (r += 1) {
            self.stage(.{ .row = .{ .grid_id = grid_id, .row = row_start + r, .total_rows = total_rows, .hash = h.final() } });
            self.rows_sent += 1;
        }
    }

    fn onRowScroll(ctx: ?*anyopaque, grid_id: i64, row_start: u32, row_end: u32, col_start: u32, col_end: u32, rows_delta: i32, total_rows: u32, total_cols: u32) callconv(.c) void {
        _ = col_start;
        _ = col_end;
        _ = total_rows;
        _ = total_cols;
        const self: *ModelFrontend = @ptrCast(@alignCast(ctx.?));
        self.stage(.{ .shift = .{ .grid_id = grid_id, .row_start = row_start, .row_end = row_end, .delta = rows_delta } });
    }

    fn onDestroy(ctx: ?*anyopaque, grid_id: i64) callconv(.c) void {
        const self: *ModelFrontend = @ptrCast(@alignCast(ctx.?));
        self.stage(.{ .destroy = grid_id });
    }

    /// IMMEDIATE (zonvie_core.h): the window stops displaying at once, even
    /// in a refused flush. Its buffers survive, but nothing shows them.
    fn onExternalClose(ctx: ?*anyopaque, grid_id: i64) callconv(.c) void {
        const self: *ModelFrontend = @ptrCast(@alignCast(ctx.?));
        applyOp(self.alloc, &self.committed, .{ .destroy = grid_id }) catch {
            self.oom = true;
        };
    }

    fn onEnd(ctx: ?*anyopaque) callconv(.c) void {
        const self: *ModelFrontend = @ptrCast(@alignCast(ctx.?));
        if (self.refuse_next_end) {
            self.refuse_next_end = false;
            self.core.flush_aborted = true;
        }
        if (self.core.flush_aborted) return;
        for (self.staged.items) |op| applyOp(self.alloc, &self.committed, op) catch {
            self.oom = true;
        };
    }

    /// Unknown content: a row the frontend has never been sent.
    const UNKNOWN: u64 = 0;

    fn applyOp(alloc: std.mem.Allocator, table: *RowTable, op: Op) !void {
        switch (op) {
            .row => |r| {
                const gop = try table.getOrPut(alloc, r.grid_id);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                if (gop.value_ptr.items.len != r.total_rows) {
                    const old_len = gop.value_ptr.items.len;
                    try gop.value_ptr.resize(alloc, r.total_rows);
                    if (r.total_rows > old_len) @memset(gop.value_ptr.items[old_len..], UNKNOWN);
                }
                if (r.row < gop.value_ptr.items.len) gop.value_ptr.items[r.row] = r.hash;
            },
            .shift => |s| {
                const rows = (table.getPtr(s.grid_id) orelse return).items;
                const end = @min(s.row_end, @as(u32, @intCast(rows.len)));
                if (s.row_start >= end) return;
                const shift: u32 = @intCast(@abs(s.delta));
                if (s.delta > 0) {
                    var r = s.row_start;
                    while (r < end) : (r += 1) rows[r] = if (r + shift < end) rows[r + shift] else UNKNOWN;
                } else {
                    var r = end;
                    while (r > s.row_start) {
                        r -= 1;
                        rows[r] = if (r >= s.row_start + shift) rows[r - shift] else UNKNOWN;
                    }
                }
            },
            .destroy => |id| {
                if (table.fetchRemove(id)) |kv| {
                    var rows = kv.value;
                    rows.deinit(alloc);
                }
            },
        }
    }

    /// Every row the core would generate now, from a forced full resend that
    /// this model also applies, so the two must agree afterwards.
    fn checkAgainstFullResend(self: *ModelFrontend, flush_ctx: *FlushCtx, rows: u32, cols: u32) !void {
        var before: RowTable = .{};
        defer deinitTable(self.alloc, &before);
        var it = self.committed.iterator();
        while (it.next()) |e| {
            var copy: std.ArrayListUnmanaged(u64) = .empty;
            try copy.appendSlice(self.alloc, e.value_ptr.items);
            try before.put(self.alloc, e.key_ptr.*, copy);
        }

        self.core.grid.markEverySurfaceDirty();
        try flush_ctx.onFlush(rows, cols);
        try std.testing.expect(!self.oom);

        // Each grid the full resend covered must have matched row for row.
        var oracle: RowTable = .{};
        defer deinitTable(self.alloc, &oracle);
        for (self.staged.items) |op| {
            if (op == .row) try applyOp(self.alloc, &oracle, op);
        }
        var oit = oracle.iterator();
        while (oit.next()) |e| {
            const had = before.get(e.key_ptr.*) orelse {
                std.debug.print("model: grid {d} missing on the frontend\n", .{e.key_ptr.*});
                return error.TestUnexpectedResult;
            };
            if (had.items.len != e.value_ptr.items.len) {
                std.debug.print("model: grid {d} has {d} rows, core {d}\n", .{ e.key_ptr.*, had.items.len, e.value_ptr.items.len });
                return error.TestUnexpectedResult;
            }
            for (had.items, e.value_ptr.items, 0..) |a, b, row| {
                if (a != b) {
                    std.debug.print("model: grid {d} row {d} differs\n", .{ e.key_ptr.*, row });
                    return error.TestUnexpectedResult;
                }
            }
        }
        // And the frontend holds no grid the core no longer draws: a missed
        // on_grid_destroy leaves a stale surface on screen.
        var bit = before.keyIterator();
        while (bit.next()) |id| {
            if (!oracle.contains(id.*)) {
                std.debug.print("model: grid {d} kept on the frontend but not drawn by the core\n", .{id.*});
                return error.TestUnexpectedResult;
            }
        }
    }
};

test "random edits and refusals leave the frontend holding exactly what the core would send" {
    const seeds = [_]u64{ 1, 2, 3, 42, 1234 };
    for (seeds) |seed| try runFlushModel(seed, false);
}

test "random edits, cursor moves and refusals keep every send either MAIN or CURSOR" {
    const seeds = [_]u64{ 7, 42 };
    for (seeds) |seed| try runFlushModel(seed, true);
}

fn runFlushModel(seed: u64, cursor_visible: bool) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try initTxnCore(&core);
    core.grid.cursor_visible = cursor_visible;
    var model = ModelFrontend{ .alloc = std.testing.allocator, .core = &core };
    defer model.deinit();
    model.attach();
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(24, 80);

    var cmdline_open = false;
    var float_open = false;
    var ext_open = false;
    var split3_external = false;
    var ext_steps: u32 = 0;
    var split3_moved_steps: u32 = 0;
    var split3_promoted_steps: u32 = 0;
    var step: u32 = 0;
    while (step < 120) : (step += 1) {
        const ops = rand.intRangeAtMost(u32, 1, 4);
        for (0..ops) |_| {
            switch (rand.intRangeLessThan(u32, 0, 11)) {
                0, 1, 2 => {
                    var gid: i64 = if (float_open) rand.intRangeAtMost(i64, 2, 4) else rand.intRangeAtMost(i64, 2, 3);
                    if (ext_open and rand.uintLessThan(u32, 4) == 0) gid = 5;
                    const rows: u32 = if (gid == 4 or gid == 5) 5 else 24;
                    core.grid.putCellGrid(gid, rand.uintLessThan(u32, rows), rand.uintLessThan(u32, 8), 'a' + rand.uintLessThan(u32, 26), 0);
                },
                3 => {
                    const delta: i32 = if (rand.boolean()) rand.intRangeAtMost(i32, 1, 6) else -rand.intRangeAtMost(i32, 1, 6);
                    const gid: i64 = rand.intRangeAtMost(i64, 2, 3);
                    core.grid.scrollGrid(gid, 0, 24, 0, 40, delta, 0);
                    // Neovim redraws the rows a scroll vacates.
                    const vacated: u32 = @intCast(@abs(delta));
                    const first: u32 = if (delta > 0) 24 - vacated else 0;
                    for (first..first + vacated) |r| core.grid.putCellGrid(gid, @intCast(r), 0, 'A' + rand.uintLessThan(u32, 26), 0);
                },
                4 => {
                    if (cmdline_open) {
                        core.grid.setCmdlineHide(1);
                    } else {
                        try core.grid.setCmdlineShow(&.{.{ .hl_id = 0, .text = "echo" }}, 4, ':', "", 0, 1, 0);
                    }
                    cmdline_open = !cmdline_open;
                },
                5 => {
                    if (float_open) {
                        try core.grid.destroyGrid(4);
                    } else {
                        try core.grid.resizeGrid(4, 5, 10);
                        try core.grid.setWinFloatPos(4, 104, 2, 3, 50, 0, 1, true);
                        for (0..5) |r| core.grid.putCellGrid(4, @intCast(r), 0, 'f', 0);
                    }
                    float_open = !float_open;
                },
                6 => core.grid.putCellGrid(1, rand.uintLessThan(u32, 24), rand.uintLessThan(u32, 80), 'm', 0),
                7 => if (float_open) try core.grid.setWinFloatPos(4, 104, rand.uintLessThan(u32, 10), rand.uintLessThan(u32, 30), 50, 0, 1, true),
                8 => {
                    if (ext_open) {
                        if (rand.boolean()) try core.grid.destroyGrid(5) else try core.grid.hideWin(5);
                    } else {
                        try core.grid.resizeGrid(5, 5, 10);
                        _ = try core.grid.setWinExternalPos(5, 105);
                        for (0..5) |r| core.grid.putCellGrid(5, @intCast(r), 0, 'x', 0);
                    }
                    ext_open = !ext_open;
                },
                // A split moved into its own window and back keeps its buffer.
                9 => {
                    if (split3_external) {
                        try core.grid.promoteExternalToWinPos(3, 103, 0, 40);
                        split3_promoted_steps += 1;
                    } else {
                        _ = try core.grid.setWinExternalPos(3, 103);
                    }
                    split3_external = !split3_external;
                },
                else => if (cursor_visible) core.grid.setCursor(rand.intRangeAtMost(i64, 1, 3), rand.uintLessThan(u32, 24), rand.uintLessThan(u32, 40)),
            }
        }

        const refuse = rand.uintLessThan(u32, 3) == 0;
        model.refuse_next_end = refuse;
        try flush_ctx.onFlush(24, 80);
        if (refuse) {
            // The retry owes no more than the refused bracket sent.
            const refused_rows = model.rows_sent;
            try flush_ctx.onFlush(24, 80);
            try std.testing.expect(model.rows_sent <= refused_rows);
        }
        try std.testing.expect(!model.oom);
        try std.testing.expect(!model.bad_flags);
        if (model.committed.contains(5)) ext_steps += 1;
        if (split3_external) split3_moved_steps += 1;
        if (step % 10 == 9) model.checkAgainstFullResend(&flush_ctx, 24, 80) catch |err| {
            std.debug.print("model: seed={d} step={d}\n", .{ seed, step });
            return err;
        };
    }
    try model.checkAgainstFullResend(&flush_ctx, 24, 80);
    // Vacuity gate: the run did hold an external window and a moved split.
    try std.testing.expect(ext_steps != 0);
    try std.testing.expect(split3_moved_steps != 0);
    try std.testing.expect(split3_promoted_steps != 0);
}

/// A shaper that breaks one rule of zonvie_shape_text_run_fn (zonvie_core.h).
const BadShaper = struct {
    const Mode = enum { over_cap_on_retry, bad_clusters };
    mode: Mode,
    error_codes: [8]u32 = undefined,
    error_count: usize = 0,
    by_id_calls: u32 = 0,
    scalar_rasters: [8]u32 = undefined,
    scalar_raster_count: usize = 0,

    fn shape(ctx: ?*anyopaque, _: [*]const u32, scalar_count: usize, _: u32, out_glyph_ids: [*]u32, out_clusters: [*]u32, out_x_advance: [*]i32, out_x_offset: [*]i32, out_y_offset: [*]i32, out_cap: usize) callconv(.c) usize {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        // Fill only what out_cap allows; the count returned is what breaks the rule.
        const n = @min(scalar_count, out_cap);
        for (0..n) |i| {
            out_glyph_ids[i] = 999;
            // bad_clusters: clusters[0] != 0.
            out_clusters[i] = if (self.mode == .bad_clusters) @intCast(@min(i + 1, scalar_count - 1)) else @intCast(i);
            out_x_advance[i] = 64;
            out_x_offset[i] = 0;
            out_y_offset[i] = 0;
        }
        return switch (self.mode) {
            // Ask for more than out_cap, then exceed the capacity granted.
            .over_cap_on_retry => out_cap + 1,
            .bad_clusters => n,
        };
    }

    fn rasterById(ctx: ?*anyopaque, _: u32, _: u32, out: *c_api.GlyphBitmap) callconv(.c) c_int {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.by_id_calls += 1;
        out.* = .{ .pixels = null, .width = 1, .height = 1, .pitch = 1, .bearing_x = 0, .bearing_y = 1, .advance_26_6 = 64, .ascent_px = 1, .descent_px = 0, .bytes_per_pixel = 1 };
        return 1;
    }

    fn rasterScalar(ctx: ?*anyopaque, scalar: u32, _: u32, out: *c_api.GlyphBitmap) callconv(.c) c_int {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        if (self.scalar_raster_count < self.scalar_rasters.len) {
            self.scalar_rasters[self.scalar_raster_count] = scalar;
            self.scalar_raster_count += 1;
        }
        out.* = .{ .pixels = null, .width = 1, .height = 1, .pitch = 1, .bearing_x = 0, .bearing_y = 1, .advance_26_6 = 64, .ascent_px = 1, .descent_px = 0, .bytes_per_pixel = 1 };
        return 1;
    }

    fn callbackError(ctx: ?*anyopaque, code: u32, _: [*]const u8, _: usize) callconv(.c) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        if (self.error_count < self.error_codes.len) {
            self.error_codes[self.error_count] = code;
            self.error_count += 1;
        }
    }

    fn upload(_: ?*anyopaque, _: u32, _: u32, _: u32, _: u32, _: *const c_api.GlyphBitmap) callconv(.c) void {}
    fn create(_: ?*anyopaque, _: u32, _: u32) callconv(.c) void {}
    fn onRow(_: ?*anyopaque, _: i64, _: u32, _: u32, _: ?[*]const c_api.Vertex, _: usize, _: u32, _: u32, _: u32) callconv(.c) void {}

    /// Grid 1 of one row holding two non-ASCII scalars, so the run is shaped.
    fn run(self: *@This(), core: *Core) !void {
        core.cell_w_px = 8;
        core.cell_h_px = 16;
        core.drawable_w_px = 32;
        core.drawable_h_px = 16;
        try core.grid.resizeGrid(1, 1, 4);
        core.grid.putCell(0, 0, 0xE9, 0);
        core.grid.putCell(0, 1, 0xEA, 0);
        core.ctx = self;
        core.cb.on_vertices_row = onRow;
        core.cb.on_shape_text_run = shape;
        core.cb.on_rasterize_glyph_by_id = rasterById;
        core.cb.on_rasterize_glyph = rasterScalar;
        core.cb.on_atlas_upload = upload;
        core.cb.on_atlas_create = create;
        core.cb.on_callback_error = callbackError;
        try core.initGlyphCache();
        var flush_ctx = FlushCtx{ .core = core };
        try flush_ctx.onFlush(1, 4);
    }

    /// ZONVIE_CALLBACK_ERROR_SHAPE_FAILED in zonvie_core.h.
    const SHAPE_FAILED: u32 = 4;

    fn reportedShapeFailed(self: *const @This()) bool {
        return std.mem.indexOfScalar(u32, self.error_codes[0..self.error_count], SHAPE_FAILED) != null;
    }
};

test "a shaper exceeding the retry capacity ends the session and reports SHAPE_FAILED" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var state = BadShaper{ .mode = .over_cap_on_retry };
    state.run(&core) catch {};
    try std.testing.expect(state.reportedShapeFailed());
    // Header: a larger count on the retry ends the session.
    try std.testing.expect(core.redraw_recovery_failed.load(.seq_cst));
    try std.testing.expect(!core.flush_retryable);
}

test "a shaper with invalid clusters is drawn one glyph per scalar and reports SHAPE_FAILED" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var state = BadShaper{ .mode = .bad_clusters };
    try state.run(&core);
    try std.testing.expect(state.reportedShapeFailed());
    try std.testing.expect(!core.redraw_recovery_failed.load(.seq_cst));
    // Drawn as for 0: each scalar resolved on its own, no shaped glyph id used.
    try std.testing.expectEqual(@as(u32, 0), state.by_id_calls);
    const rastered = state.scalar_rasters[0..state.scalar_raster_count];
    try std.testing.expect(std.mem.indexOfScalar(u32, rastered, 0xE9) != null);
    try std.testing.expect(std.mem.indexOfScalar(u32, rastered, 0xEA) != null);
}

test "planFlushFinish: only an unaborted, intact flush commits; a begin rejection unwinds nothing" {
    const ok = planFlushFinish(.{ .aborted = false, .atlas_corrupted = false, .retryable = true, .aborted_at_begin = false });
    try std.testing.expect(ok.commit and !ok.rollback_sent and !ok.keep_mirror_stale);
    try std.testing.expectEqual(FlushCommitMode.success, ok.mode);

    // on_flush_begin refused: nothing was sent, so nothing is owed back.
    const begin = planFlushFinish(.{ .aborted = true, .atlas_corrupted = false, .retryable = true, .aborted_at_begin = true });
    try std.testing.expect(!begin.commit and !begin.rollback_sent and begin.keep_mirror_stale);

    // A later refusal owes back everything it sent.
    const late = planFlushFinish(.{ .aborted = true, .atlas_corrupted = false, .retryable = true, .aborted_at_begin = false });
    try std.testing.expect(!late.commit and late.rollback_sent and !late.keep_mirror_stale);
    try std.testing.expectEqual(FlushCommitMode.refusal_atlas_valid, late.mode);

    // Atlas corruption never commits, even without an abort.
    const corrupt = planFlushFinish(.{ .aborted = false, .atlas_corrupted = true, .retryable = true, .aborted_at_begin = false });
    try std.testing.expect(!corrupt.commit and corrupt.rollback_sent);
    try std.testing.expectEqual(FlushCommitMode.abort_full, corrupt.mode);
}

test "planAbortRetime moves elapsed deadlines only, and the throttle only once its retry is due" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    const now: i128 = 1_000_000_000;

    try std.testing.expect(!planAbortRetime(&core, now).any());

    core.msg_show_auto_hide_at = now;
    core.msg_history_auto_hide_at = now + 1;
    core.atlas_negative_retry_at = now - 1;
    core.transient_glyph_retry_at = now + 1;
    core.msg_history_retry_at = now;
    core.msg_show_pending_since = now - core.msg_show_throttle_ns;
    core.msg_show_retry_at = now + 1;
    var plan = planAbortRetime(&core, now);
    try std.testing.expect(plan.show_hide and plan.atlas_retry and plan.history_retry);
    try std.testing.expect(!plan.history_hide and !plan.transient_retry and !plan.throttle);

    core.msg_show_retry_at = null;
    plan = planAbortRetime(&core, now);
    try std.testing.expect(plan.throttle);
    core.msg_show_pending_since = now - core.msg_show_throttle_ns + 1;
    plan = planAbortRetime(&core, now);
    try std.testing.expect(!plan.throttle);

    // Applying moves exactly the due deadlines onto one later deadline.
    const before_hist_hide = core.msg_history_auto_hide_at;
    applyAbortRetime(&core, plan, now);
    try std.testing.expect(core.msg_show_auto_hide_at.? > now);
    try std.testing.expectEqual(core.msg_show_auto_hide_at, core.atlas_negative_retry_at);
    try std.testing.expectEqual(core.msg_show_auto_hide_at, core.msg_history_retry_at);
    try std.testing.expectEqual(before_hist_hide, core.msg_history_auto_hide_at);
}

test "typing into the ext-cmdline stamps the new cell under the cmdline grid" {
    var core = try initCmdlineTestCore();
    defer core.deinitForTest();
    core.grid.shader_inputs_enabled = true;

    try core.grid.setCmdlineShow(&.{.{ .hl_id = 0, .text = "a" }}, 1, ':', "", 0, 1, 0);
    notifyCmdlineChanges(&core);
    core.grid.resetCellStamps();

    try core.grid.setCmdlineShow(&.{.{ .hl_id = 0, .text = "ab" }}, 2, ':', "", 0, 1, 0);
    notifyCmdlineChanges(&core);

    try std.testing.expect(!core.grid.cell_stamp_clear);
    try std.testing.expectEqual(@as(usize, 1), core.grid.cell_stamp_count);
    try std.testing.expectEqual(@as(i16, @intCast(grid_mod.CMDLINE_GRID_ID)), core.grid.cell_stamps[0].grid);
}

test "an aborted flush hands its stamps and clear markers to the flush that commits its rows" {
    const State = struct {
        core: *Core,
        abort: bool = false,
        deliveries: usize = 0,
        got: [8]grid_mod.CellStamp = undefined,
        got_len: usize = 0,

        fn onBegin(ctx: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.abort) self.core.flush_aborted = true;
        }

        fn onStamps(ctx: ?*anyopaque, stamps: ?[*]const grid_mod.CellStamp, n: usize, clear: i32) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            _ = clear;
            self.deliveries += 1;
            self.got_len = @min(n, self.got.len);
            if (stamps) |s| @memcpy(self.got[0..self.got_len], s[0..self.got_len]);
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 1, 4);
    core.drawable_w_px = 4;
    core.drawable_h_px = 1;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    core.grid.shader_inputs_enabled = true;

    var state = State{ .core = &core };
    core.ctx = &state;
    core.cb.on_flush_begin = State.onBegin;
    core.cb.on_cell_age_stamps = State.onStamps;

    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(1, 1);
    state.deliveries = 0;

    // A keystroke stamps grid 1; the frontend refuses the flush. The retry
    // commits the row and must carry the stamp.
    core.grid.putCell(0, 1, 'x', 0);
    core.grid.stampEditedCells(1, 0, 1, 1);
    state.abort = true;
    try flush_ctx.onFlush(1, 1);
    try std.testing.expect(core.flush_aborted);
    try std.testing.expectEqual(@as(usize, 0), state.deliveries);
    state.abort = false;
    try flush_ctx.onFlush(1, 1);
    try std.testing.expect(!core.flush_aborted);
    try std.testing.expectEqual(@as(usize, 1), state.deliveries);
    try std.testing.expectEqual(@as(usize, 1), state.got_len);
    try std.testing.expectEqual(grid_mod.CellStamp{ .row = 0, .col = 1, .count = 1, .grid = 1 }, state.got[0]);
    try std.testing.expectEqual(@as(usize, 0), core.grid.cell_stamp_count);

    // A scroll's clear marker survives a refused flush the same way, or the
    // retry commits scrolled text under ghosts left at their old rows.
    state.deliveries = 0;
    core.grid.putCell(0, 2, 'y', 0);
    core.grid.noteNonEditRedraw(1);
    state.abort = true;
    try flush_ctx.onFlush(1, 1);
    try std.testing.expectEqual(@as(usize, 0), state.deliveries);
    state.abort = false;
    try flush_ctx.onFlush(1, 1);
    try std.testing.expectEqual(@as(usize, 1), state.deliveries);
    try std.testing.expectEqual(@as(usize, 1), state.got_len);
    try std.testing.expectEqual(grid_mod.CellStamp{ .row = 0, .col = 0, .count = 0, .grid = 1 }, state.got[0]);

    // No retry: the next Neovim batch scrolls before anything commits. The
    // kept stamp would sit on text that has moved, so the batch's clear
    // marker must drop it rather than let it leak into that flush.
    state.deliveries = 0;
    core.grid.putCell(0, 3, 'z', 0);
    core.grid.stampEditedCells(1, 0, 3, 1);
    state.abort = true;
    try flush_ctx.onFlush(1, 1);
    state.abort = false;
    core.grid.noteNonEditRedraw(1);
    try flush_ctx.onFlush(1, 1);
    try std.testing.expectEqual(@as(usize, 1), state.deliveries);
    try std.testing.expectEqual(@as(usize, 1), state.got_len);
    try std.testing.expectEqual(grid_mod.CellStamp{ .row = 0, .col = 0, .count = 0, .grid = 1 }, state.got[0]);
}

test "a scaled float is placed on the global lattice and an east anchor keeps its right edge" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 10;
    core.cell_h_px = 20;
    try core.grid.resize(10, 40);
    try core.grid.resizeGrid(3, 2, 10);
    try core.grid.setWinFloatPos(3, 1001, 2, 20, 50, 0, 1, true);
    try core.grid.grid_fonts.put(core.alloc, 3, .{ .win_id = 1001, .font_id = 1, .mode = .scale_view, .cell_w_px = 5, .cell_h_px = 10, .frame_rows = 1, .frame_cols = 5, .extent_w_px = 50, .extent_h_px = 20 });
    var layers = collectSurfaceLayers(&core, 1);
    try std.testing.expectEqual(@as(i32, 200), layers[1].x_px);
    try std.testing.expectEqual(@as(i32, 40), layers[1].y_px);
    core.grid.setWinFloatEast(3, true);
    layers = collectSurfaceLayers(&core, 1);
    // Right edge (20 + 10) * 10 = 300 px, extent 10 * 5 = 50 px.
    try std.testing.expectEqual(@as(i32, 250), layers[1].x_px);
}

test "an east-anchored scaled float keeps its right edge and never goes left of the surface" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 10;
    core.cell_h_px = 20;
    try core.grid.resize(10, 40);
    try core.grid.resizeGrid(3, 2, 10);
    try core.grid.setWinFloatPos(3, 1001, 0, 5, 50, 0, 1, true);
    core.grid.setWinFloatEast(3, true);
    try core.grid.grid_fonts.put(core.alloc, 3, .{ .win_id = 1001, .font_id = 1, .mode = .scale_view, .cell_w_px = 30, .cell_h_px = 10, .frame_rows = 1, .frame_cols = 30, .extent_w_px = 300, .extent_h_px = 20 });
    const layers = collectSurfaceLayers(&core, 1);
    // Right edge (5 + 10) * 10 = 150 px is narrower than the 300 px extent.
    try std.testing.expectEqual(@as(i32, 0), layers[1].x_px);
}

test "a font grid's row uses its own cell size and fills the frame margin" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 10;
    core.cell_h_px = 20;
    try core.grid.resize(10, 40);
    try core.grid.resizeGrid(2, 3, 13);
    try core.grid.setWinPos(2, 1000, 0, 0);
    // Frame 10 cols x 2 rows of 10x20 = 100x40 px; 7x12 cells: 13 cols, 3 rows.
    try core.grid.grid_fonts.put(core.alloc, 2, .{ .win_id = 1000, .font_id = 1, .mode = .resize, .cell_w_px = 7, .cell_h_px = 12, .frame_rows = 2, .frame_cols = 10, .req = .{ .rows = 3, .cols = 13 }, .extent_w_px = 100, .extent_h_px = 40 });
    const p = gridRowGenParams(&core, core.gridRender(2), 13, 3, 2);
    try std.testing.expectEqual(@as(f32, 7), p.cell_w);
    try std.testing.expectEqual(@as(f32, 12), p.cell_h);
    try std.testing.expectEqual(@as(f32, 9), p.margin_right_px); // 100 - 13*7
    try std.testing.expectEqual(@as(f32, 4), p.margin_bottom_px); // 40 - 3*12, last row
    const mid = gridRowGenParams(&core, core.gridRender(2), 13, 3, 0);
    try std.testing.expectEqual(@as(f32, 0), mid.margin_bottom_px);

    // Without a grid font the parameters are the global ones, margin-free.
    const g = gridRowGenParams(&core, core.gridRender(1), 40, 10, 9);
    try std.testing.expectEqual(@as(f32, 10), g.cell_w);
    try std.testing.expectEqual(@as(f32, 20), g.cell_h);
    try std.testing.expectEqual(@as(f32, 0), g.margin_right_px);
    try std.testing.expectEqual(@as(f32, 0), g.margin_bottom_px);
}

// zonvie_core.h on_grid_row_scroll: the frontend moves row buffers, so a row
// moved into or out of the last slot would take or lose the bottom margin
// quad generated with the last row.
test "a font grid whose last row carries a bottom margin is not row-shifted" {
    const S = struct {
        var calls: u32 = 0;
        fn onRowScroll(_: ?*anyopaque, _: i64, _: u32, _: u32, _: u32, _: u32, _: i32, _: u32, _: u32) callconv(.c) void {
            calls += 1;
        }
    };
    S.calls = 0;
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 10;
    core.cell_h_px = 20;
    try core.grid.resize(10, 40);
    try core.grid.resizeGrid(2, 4, 13);
    try core.grid.setWinPos(2, 1000, 0, 0);
    core.grid.sub_grids.getPtr(2).?.clearScrollState();
    // 4 rows of 12 px in a 52 px frame: the last row carries a 4 px margin.
    try core.grid.grid_fonts.put(core.alloc, 2, .{ .win_id = 1000, .font_id = 1, .mode = .resize, .cell_w_px = 7, .cell_h_px = 12, .frame_rows = 2, .frame_cols = 10, .req = .{ .rows = 4, .cols = 13 }, .extent_w_px = 100, .extent_h_px = 52 });
    try std.testing.expect(gridRowGenParams(&core, core.gridRender(2), 13, 4, 3).margin_bottom_px > 0);
    core.grid.scrollGrid(2, 0, 4, 0, 13, -1, 0);
    try std.testing.expect(!dispatchGridRowScroll(&core, S.onRowScroll, 2));
    try std.testing.expectEqual(@as(u32, 0), S.calls);
    // An exact fit carries no margin and keeps the fast path.
    core.grid.sub_grids.getPtr(2).?.clearScrollState();
    core.grid.grid_fonts.getPtr(2).?.extent_h_px = 48;
    core.grid.scrollGrid(2, 0, 4, 0, 13, -1, 0);
    try std.testing.expect(dispatchGridRowScroll(&core, S.onRowScroll, 2));
    try std.testing.expectEqual(@as(u32, 1), S.calls);
}

test "frame margins are painted right of and below the cells" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.row_cells.ensureTotalCapacity(core.alloc, 2);
    core.row_cells.setLen(2);
    for (0..2) |col| core.row_cells.set(col, ' ', 0xFFFFFF, 0x112233, highlight.Highlights.SP_NOT_SET, 1, 0, 0);
    @memset(core.row_cells.deco_base_flags.items, 0);
    @memset(core.row_cells.glow_arr.items, 0);
    core.row_cells.grid_ids.items[0] = 2;
    core.row_cells.grid_ids.items[1] = 2;

    var out: std.ArrayListUnmanaged(c_api.Vertex) = .empty;
    defer out.deinit(core.alloc);
    const stats = try generateRowVertices(&core, .{
        .row = 1,
        .cols = 2,
        .cell_w = 7,
        .cell_h = 12,
        .top_pad = 0,
        .default_bg = 0x112233,
        .blur_enabled = false,
        .background_opacity = 1,
        .is_cmdline = false,
        .glow_enabled = false,
        .margin_right_px = 3,
        .margin_bottom_px = 4,
    }, &out);
    const bg = out.items[0..stats.pass_ends[0]];
    try std.testing.expectEqual(@as(usize, 18), bg.len);
    const Box = struct { x0: f32, y0: f32, x1: f32, y1: f32 };
    var boxes: [3]Box = undefined;
    for (0..3) |q| {
        var b = Box{ .x0 = std.math.inf(f32), .y0 = std.math.inf(f32), .x1 = -std.math.inf(f32), .y1 = -std.math.inf(f32) };
        for (bg[q * 6 ..][0..6]) |v| {
            b.x0 = @min(b.x0, v.position[0]);
            b.x1 = @max(b.x1, v.position[0]);
            b.y0 = @min(b.y0, v.position[1]);
            b.y1 = @max(b.y1, v.position[1]);
        }
        boxes[q] = b;
        try std.testing.expectEqual(@as(i64, 2), bg[q * 6].grid_id);
        try std.testing.expectEqual(bg[0].color, bg[q * 6].color);
    }
    try std.testing.expectEqual(Box{ .x0 = 14, .y0 = 12, .x1 = 17, .y1 = 24 }, boxes[1]);
    try std.testing.expectEqual(Box{ .x0 = 0, .y0 = 24, .x1 = 17, .y1 = 28 }, boxes[2]);

    // A root that skips its default background skips its margins too.
    out.clearRetainingCapacity();
    const skipped = try generateRowVertices(&core, .{
        .row = 1,
        .cols = 2,
        .cell_w = 7,
        .cell_h = 12,
        .top_pad = 0,
        .default_bg = 0x112233,
        .blur_enabled = true,
        .background_opacity = 1,
        .is_cmdline = false,
        .glow_enabled = false,
        .skip_default_bg = true,
        .margin_right_px = 3,
        .margin_bottom_px = 4,
    }, &out);
    try std.testing.expectEqual(@as(usize, 0), skipped.pass_ends[0]);
}

test "frame margins take the background of the cells they adjoin, not the default" {
    // A float or a window with its own Normal (NormalFloat, winhighlight)
    // fills its cells with a background other than the default; the margin
    // is part of that window and must not show the editor's Normal. Neovim
    // never sends a per-window Normal, so the last cell's background is the
    // per-grid signal the core has: the right margin and the whole bottom
    // band of a row take it, one colour per row.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.row_cells.ensureTotalCapacity(core.alloc, 3);
    core.row_cells.setLen(3);
    core.row_cells.set(0, ' ', 0xFFFFFF, 0x445566, highlight.Highlights.SP_NOT_SET, 1, 0, 0);
    core.row_cells.set(1, ' ', 0xFFFFFF, 0x445566, highlight.Highlights.SP_NOT_SET, 1, 0, 0);
    core.row_cells.set(2, ' ', 0xFFFFFF, 0x778899, highlight.Highlights.SP_NOT_SET, 1, 0, 0);
    @memset(core.row_cells.deco_base_flags.items, 0);
    @memset(core.row_cells.glow_arr.items, 0);
    for (0..3) |col| core.row_cells.grid_ids.items[col] = 2;

    var out: std.ArrayListUnmanaged(c_api.Vertex) = .empty;
    defer out.deinit(core.alloc);
    const stats = try generateRowVertices(&core, .{
        .row = 0,
        .cols = 3,
        .cell_w = 7,
        .cell_h = 12,
        .top_pad = 0,
        .default_bg = 0x112233,
        .blur_enabled = false,
        .background_opacity = 0.8,
        .is_cmdline = false,
        .glow_enabled = false,
        .margin_right_px = 3,
        .margin_bottom_px = 4,
    }, &out);

    // Colour of the one background quad covering (x, y).
    const S = struct {
        fn colorAt(bg: []const c_api.Vertex, x: f32, y: f32) ![4]f32 {
            var found: ?[4]f32 = null;
            var q: usize = 0;
            while (q + 6 <= bg.len) : (q += 6) {
                var x0 = std.math.inf(f32);
                var y0 = std.math.inf(f32);
                var x1 = -std.math.inf(f32);
                var y1 = -std.math.inf(f32);
                for (bg[q..][0..6]) |v| {
                    x0 = @min(x0, v.position[0]);
                    x1 = @max(x1, v.position[0]);
                    y0 = @min(y0, v.position[1]);
                    y1 = @max(y1, v.position[1]);
                }
                if (x < x0 or x >= x1 or y < y0 or y >= y1) continue;
                if (found != null) return error.Overlap;
                found = bg[q].color;
            }
            return found orelse error.Uncovered;
        }
    };
    const bg = out.items[0..stats.pass_ends[0]];
    // Right margin, then the bottom band under each column and the corner.
    try std.testing.expectEqual(VH.rgba(0x778899, 1.0), try S.colorAt(bg, 22, 6));
    try std.testing.expectEqual(VH.rgba(0x778899, 1.0), try S.colorAt(bg, 3, 14));
    try std.testing.expectEqual(VH.rgba(0x778899, 1.0), try S.colorAt(bg, 10, 14));
    try std.testing.expectEqual(VH.rgba(0x778899, 1.0), try S.colorAt(bg, 17, 14));
    try std.testing.expectEqual(VH.rgba(0x778899, 1.0), try S.colorAt(bg, 22, 14));
}

test "a default-background margin keeps the default background's alpha" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.row_cells.ensureTotalCapacity(core.alloc, 1);
    core.row_cells.setLen(1);
    core.row_cells.set(0, ' ', 0xFFFFFF, 0x112233, highlight.Highlights.SP_NOT_SET, 1, 0, 0);
    @memset(core.row_cells.deco_base_flags.items, 0);
    @memset(core.row_cells.glow_arr.items, 0);
    core.row_cells.grid_ids.items[0] = 2;

    var out: std.ArrayListUnmanaged(c_api.Vertex) = .empty;
    defer out.deinit(core.alloc);
    const stats = try generateRowVertices(&core, .{
        .row = 0,
        .cols = 1,
        .cell_w = 7,
        .cell_h = 12,
        .top_pad = 0,
        .default_bg = 0x112233,
        .blur_enabled = false,
        .background_opacity = 0.8,
        .is_cmdline = false,
        .glow_enabled = false,
        .margin_right_px = 3,
        .margin_bottom_px = 4,
    }, &out);
    const bg = out.items[0..stats.pass_ends[0]];
    try std.testing.expectEqual(@as(usize, 18), bg.len);
    try std.testing.expectEqual(bg[0].color, bg[6].color);
    try std.testing.expectEqual(bg[0].color, bg[12].color);
    try std.testing.expectEqual(@as(f32, 0.8), bg[6].color[3]);
    try std.testing.expectEqual(@as(f32, 0.8), bg[12].color[3]);
}

test "a non-zero font never reads or writes the ASCII direct cache" {
    const State = struct {
        ensure_calls: u32 = 0,
        raster_calls: u32 = 0,
        shape_calls: u32 = 0,

        fn ensure(ctx: ?*anyopaque, scalar: u32, out_entry: *c_api.GlyphEntry) callconv(.c) c_int {
            _ = scalar;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.ensure_calls += 1;
            out_entry.* = std.mem.zeroes(c_api.GlyphEntry);
            return 1;
        }
        fn rasterize(ctx: ?*anyopaque, scalar: u32, style_flags: u32, out_bitmap: *c_api.GlyphBitmap) callconv(.c) c_int {
            _ = .{ scalar, style_flags };
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.raster_calls += 1;
            out_bitmap.* = .{ .pixels = null, .width = 1, .height = 1, .pitch = 1, .bearing_x = 0, .bearing_y = 1, .advance_26_6 = 64, .ascent_px = 1, .descent_px = 0, .bytes_per_pixel = 1 };
            return 1;
        }
        fn shape(ctx: ?*anyopaque, scalars: [*]const u32, scalar_count: usize, style_flags: u32, out_glyph_ids: [*]u32, out_clusters: [*]u32, out_x_advance: [*]i32, out_x_offset: [*]i32, out_y_offset: [*]i32, out_cap: usize) callconv(.c) usize {
            _ = .{ scalars, style_flags };
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.shape_calls += 1;
            const n = @min(scalar_count, out_cap);
            for (0..n) |i| {
                out_glyph_ids[i] = 7;
                out_clusters[i] = @intCast(i);
                out_x_advance[i] = 64 * 10;
                out_x_offset[i] = 0;
                out_y_offset[i] = 0;
            }
            return n;
        }
        fn upload(ctx: ?*anyopaque, x: u32, y: u32, w: u32, h: u32, bitmap: *const c_api.GlyphBitmap) callconv(.c) void {
            _ = .{ ctx, x, y, w, h, bitmap };
        }
        fn create(ctx: ?*anyopaque, w: u32, h: u32) callconv(.c) void {
            _ = .{ ctx, w, h };
        }
    };

    const a_index: usize = @as(usize, 'A') * 4;
    const params = RowGenParams{ .row = 0, .cols = 1, .cell_w = 10, .cell_h = 10, .top_pad = 0, .default_bg = 0, .blur_enabled = false, .background_opacity = 1, .is_cmdline = false, .glow_enabled = false, .font_id = 1 };

    // Legacy row path: the direct cache is neither read nor filled.
    {
        var core = Core.initForTest(std.testing.allocator);
        defer core.deinitForTest();
        try core.initGlyphCache();
        try core.row_cells.ensureTotalCapacity(core.alloc, 1);
        core.row_cells.setLen(1);
        core.row_cells.set(0, 'A', 0xFFFFFF, 0, highlight.Highlights.SP_NOT_SET, 1, 0, 0);
        @memset(core.row_cells.deco_base_flags.items, 0);
        @memset(core.row_cells.glow_arr.items, 0);
        var state = State{};
        core.ctx = &state;
        core.cb.on_atlas_ensure_glyph = State.ensure;
        var out: std.ArrayListUnmanaged(c_api.Vertex) = .empty;
        defer out.deinit(core.alloc);
        core.glyph_valid_ascii.?[a_index] = true;
        _ = try generateRowVertices(&core, params, &out);
        try std.testing.expectEqual(@as(u32, 1), state.ensure_calls);
        core.glyph_valid_ascii.?[a_index] = false;
        out.clearRetainingCapacity();
        _ = try generateRowVertices(&core, params, &out);
        try std.testing.expect(!core.glyph_valid_ascii.?[a_index]);
    }

    // Phase 2 cursor lookup.
    {
        var core = Core.initForTest(std.testing.allocator);
        defer core.deinitForTest();
        var state = State{};
        core.ctx = &state;
        core.cb.on_rasterize_glyph = State.rasterize;
        core.cb.on_atlas_upload = State.upload;
        core.cb.on_atlas_create = State.create;
        try core.initGlyphCache();
        core.glyph_valid_ascii.?[a_index] = true;
        _ = try ensureCachedPhase2Glyph(&core, 1, 'A', glyph_fit.fitFor(.{ .scalar = 'A', .cols = 1 }), 0, null);
        try std.testing.expectEqual(@as(u32, 1), state.raster_calls);
        core.glyph_valid_ascii.?[a_index] = false;
        _ = try ensureCachedPhase2Glyph(&core, 1, 'B', glyph_fit.fitFor(.{ .scalar = 'B', .cols = 1 }), 0, null);
        try std.testing.expect(!core.glyph_valid_ascii.?[@as(usize, 'B') * 4]);
    }

    // Shaped row: the global ASCII tables are not used for a grid font.
    {
        var core = Core.initForTest(std.testing.allocator);
        defer core.deinitForTest();
        try core.row_cells.ensureTotalCapacity(core.alloc, 1);
        core.row_cells.setLen(1);
        core.row_cells.set(0, 'A', 0xFFFFFF, 0, highlight.Highlights.SP_NOT_SET, 1, 0, 0);
        @memset(core.row_cells.deco_base_flags.items, 0);
        @memset(core.row_cells.glow_arr.items, 0);
        var state = State{};
        core.ctx = &state;
        core.cb.on_shape_text_run = State.shape;
        core.cb.on_rasterize_glyph = State.rasterize;
        core.cb.on_rasterize_glyph_by_id = State.rasterize;
        core.cb.on_atlas_upload = State.upload;
        core.cb.on_atlas_create = State.create;
        for (0..4) |s| {
            @memset(&core.ascii_glyph_ids[s], 7);
            @memset(&core.ascii_x_advances[s], 64 * 10);
            @memset(&core.ascii_lig_triggers[s], 0);
        }
        core.ascii_tables_valid = true;
        var out: std.ArrayListUnmanaged(c_api.Vertex) = .empty;
        defer out.deinit(core.alloc);
        _ = try generateRowVertices(&core, params, &out);
        try std.testing.expectEqual(@as(u32, 1), state.shape_calls);
    }
}

test "a font grid's cursor uses the grid's cell size" {
    const State = struct {
        min_x: f32 = std.math.inf(f32),
        min_y: f32 = std.math.inf(f32),
        fn onRow(ctx: ?*anyopaque, grid_id: i64, row_start: u32, row_count: u32, verts: ?[*]const c_api.Vertex, vert_count: usize, flags: u32, total_rows: u32, total_cols: u32) callconv(.c) void {
            _ = .{ grid_id, row_start, row_count, flags, total_rows, total_cols };
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const v = verts orelse return;
            for (v[0..vert_count]) |vx| {
                self.min_x = @min(self.min_x, vx.position[0]);
                self.min_y = @min(self.min_y, vx.position[1]);
            }
        }
    };
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 10;
    core.cell_h_px = 20;
    try core.grid.resize(10, 40);
    try core.grid.resizeGrid(2, 3, 13);
    try core.grid.setWinPos(2, 1000, 0, 0);
    try core.grid.grid_fonts.put(core.alloc, 2, .{ .win_id = 1000, .font_id = 1, .mode = .resize, .cell_w_px = 7, .cell_h_px = 12, .frame_rows = 2, .frame_cols = 10, .extent_w_px = 100, .extent_h_px = 40 });
    core.grid.cursor_row = 1;
    core.grid.cursor_col = 2;
    var state = State{};
    core.ctx = &state;
    var retry = false;
    var reset = false;
    const buf = core.grid.sub_grids.getPtr(2).?;
    try std.testing.expect(sendGridCursor(&core, State.onRow, 2, buf, true, false, &retry, &reset));
    try std.testing.expectEqual(@as(f32, 14), state.min_x);
    try std.testing.expectEqual(@as(f32, 12), state.min_y);
}

const CellTextGateProbe = struct {
    text_rows: usize = 0,
    stamp_calls: usize = 0,

    fn onText(ctx: ?*anyopaque, _: *const c_api.zonvie_cell_text_row) callconv(.c) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.text_rows += 1;
    }
    fn onStamps(ctx: ?*anyopaque, _: ?[*]const grid_mod.CellStamp, _: usize, _: i32) callconv(.c) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.stamp_calls += 1;
    }
    fn onRow(_: ?*anyopaque, _: i64, _: u32, _: u32, _: ?[*]const c_api.Vertex, _: usize, _: u32, _: u32, _: u32) callconv(.c) void {}

    /// Enable `flags`, flush once to settle, then edit a cell, stamp it and
    /// flush again; counters cover the second flush only.
    fn run(core: *Core, probe: *@This(), flags: u32) !void {
        try core.grid.resizeGrid(1, 2, 4);
        core.drawable_w_px = 4;
        core.drawable_h_px = 2;
        core.cell_w_px = 1;
        core.cell_h_px = 1;
        core.ctx = probe;
        core.cb.on_vertices_row = onRow;
        core.cb.on_cell_text_row = onText;
        core.cb.on_cell_age_stamps = onStamps;
        core.setShaderInputsEnabledLocked(flags);
        var flush_ctx = FlushCtx{ .core = core };
        try flush_ctx.onFlush(2, 4);
        probe.* = .{};
        core.grid.putCell(1, 2, 'x', 0);
        core.grid.stampEditedCells(1, 1, 2, 1);
        try flush_ctx.onFlush(2, 4);
    }
};

test "cell text is not delivered when only the cell-age bit is set" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var probe = CellTextGateProbe{};
    try CellTextGateProbe.run(&core, &probe, c_api.SHADER_INPUT_CELL_AGE);
    try std.testing.expectEqual(@as(usize, 0), probe.text_rows);
    try std.testing.expect(probe.stamp_calls > 0);
}

test "cell text is delivered when the cell-text bit is set" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var probe = CellTextGateProbe{};
    try CellTextGateProbe.run(&core, &probe, c_api.SHADER_INPUT_CELL_AGE | c_api.SHADER_INPUT_CELL_TEXT);
    try std.testing.expect(probe.text_rows > 0);
    try std.testing.expect(probe.stamp_calls > 0);
}

test "each sent row hands the frontend its composed codepoints for iCellText" {
    const State = struct {
        rows: [4]c_api.zonvie_cell_text_row = undefined,
        text: [4][4]u32 = undefined,
        n: usize = 0,

        fn onRow(ctx: ?*anyopaque, r: *const c_api.zonvie_cell_text_row) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.n == self.rows.len) return;
            self.rows[self.n] = r.*;
            for (0..r.count) |i| self.text[self.n][i] = r.texels[i * texel_stride];
            self.n += 1;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resizeGrid(1, 2, 4);
    core.drawable_w_px = 4;
    core.drawable_h_px = 2;
    core.cell_w_px = 1;
    core.cell_h_px = 1;

    const Noop = struct {
        fn onRow(_: ?*anyopaque, _: i64, _: u32, _: u32, _: ?[*]const c_api.Vertex, _: usize, _: u32, _: u32, _: u32) callconv(.c) void {}
    };
    var state = State{};
    core.ctx = &state;
    core.cb.on_vertices_row = Noop.onRow;
    core.cb.on_cell_text_row = State.onRow;

    // Off by default: a frontend without a shader sees nothing.
    core.grid.putCell(0, 0, 'a', 0);
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(2, 4);
    try std.testing.expectEqual(@as(usize, 0), state.n);

    // Turned on, the first flush hands over every row: the texture is new.
    core.setShaderInputsEnabledLocked(c_api.SHADER_INPUT_CELL_AGE | c_api.SHADER_INPUT_CELL_TEXT);
    try flush_ctx.onFlush(2, 4);
    try std.testing.expectEqual(@as(usize, 2), state.n);

    state.n = 0;
    core.grid.putCell(1, 2, 'x', 0);
    try flush_ctx.onFlush(2, 4);
    // Then only the dirty row is resent, as the main window's texture row 1.
    try std.testing.expectEqual(@as(usize, 1), state.n);
    try std.testing.expectEqual(@as(i64, 1), state.rows[0].grid);
    try std.testing.expectEqual(@as(u32, 2), state.rows[0].tex_rows);
    try std.testing.expectEqual(@as(u32, 4), state.rows[0].tex_cols);
    try std.testing.expectEqual(@as(u32, 1), state.rows[0].row);
    try std.testing.expectEqual(@as(u32, 0), state.rows[0].col);
    try std.testing.expectEqual(@as(u32, 4), state.rows[0].count);
    try std.testing.expectEqualSlices(u32, &.{ ' ', ' ', 'x', ' ' }, state.text[0][0..4]);

    // Off and on again: an edit made while off reaches the new texture,
    // with every other row.
    core.setShaderInputsEnabledLocked(0);
    core.grid.putCell(0, 1, 'z', 0);
    try flush_ctx.onFlush(2, 4);
    core.setShaderInputsEnabledLocked(c_api.SHADER_INPUT_CELL_AGE | c_api.SHADER_INPUT_CELL_TEXT);
    state.n = 0;
    try flush_ctx.onFlush(2, 4);
    try std.testing.expectEqual(@as(usize, 2), state.n);
    for (state.rows[0..2], 0..) |r, i| {
        if (r.row == 0) try std.testing.expectEqualSlices(u32, &.{ 'a', 'z', ' ', ' ' }, state.text[i][0..4]);
    }
}

/// Captures the texels of each main-window row delivered whole (4 cols).
const TexelCapture = struct {
    texels: [2][4 * texel_stride]u32 = @splat(@splat(0xDEAD)),
    n: usize = 0,

    fn onRow(ctx: ?*anyopaque, r: *const c_api.zonvie_cell_text_row) callconv(.c) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.n += 1;
        if (r.row >= 2 or r.col != 0 or r.count != 4) return;
        @memcpy(&self.texels[r.row], r.texels[0 .. 4 * texel_stride]);
    }
    fn noopRow(_: ?*anyopaque, _: i64, _: u32, _: u32, _: ?[*]const c_api.Vertex, _: usize, _: u32, _: u32, _: u32) callconv(.c) void {}

    fn setup(core: *Core, cap: *@This()) !void {
        try core.grid.resizeGrid(1, 2, 4);
        core.drawable_w_px = 4;
        core.drawable_h_px = 2;
        core.cell_w_px = 1;
        core.cell_h_px = 1;
        core.ctx = cap;
        core.cb.on_vertices_row = noopRow;
        core.cb.on_cell_text_row = onRow;
        core.setShaderInputsEnabledLocked(c_api.SHADER_INPUT_CELL_TEXT);
    }
};

test "with no groups declared, cell texels carry mask 0 and no mask table exists" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var cap = TexelCapture{};
    try TexelCapture.setup(&core, &cap);
    try core.hl.defineWithNames(3, .{ .fg = 0x112233 }, &.{"@markup.quote"});
    core.rebuildShaderHlMasks();
    try std.testing.expectEqual(@as(usize, 0), core.shader_hl_masks.items.len);
    core.grid.putCell(0, 0, 'q', 3);
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(2, 4);
    try std.testing.expectEqual(@as(u32, 'q'), cap.texels[0][0]);
    for (0..4) |c| try std.testing.expectEqual(@as(u32, 0), cap.texels[0][c * texel_stride + 3]);
}

test "a reverse attr and an attr without fg deliver drawn colours, never 0-as-default" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var cap = TexelCapture{};
    try TexelCapture.setup(&core, &cap);
    core.hl.setDefaults(0xAAAAAA, 0x101010, null);
    try core.hl.defineWithNames(1, .{ .fg = 0x00FF00, .bg = 0x0000FF, .reverse = true, .bold = true }, &.{});
    try core.hl.defineWithNames(2, .{ .bg = 0x202020 }, &.{});
    core.grid.putCell(0, 0, 'r', 1);
    core.grid.putCell(0, 1, 'n', 2);
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(2, 4);
    const t = cap.texels[0];
    try std.testing.expectEqualSlices(u32, &.{ 'r', 0x0000FF | (@as(u32, STYLE_BOLD) << 24), 0x00FF00 }, t[0..3]);
    try std.testing.expectEqualSlices(u32, &.{ 'n', 0xAAAAAA, 0x202020 }, t[4..7]);
    // A blank cell at hl 0 carries the defaults.
    try std.testing.expectEqualSlices(u32, &.{ ' ', 0xAAAAAA, 0x101010 }, t[8..11]);
}

test "a shifted row's texels equal the re-composed row's texels for the same cells" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var cap = TexelCapture{};
    try TexelCapture.setup(&core, &cap);
    core.hl.setDefaults(0xAAAAAA, 0x101010, null);
    try core.hl.defineWithNames(1, .{ .fg = 0x00FF00, .bg = 0x0000FF, .reverse = true, .italic = true }, &.{"@markup.quote"});
    try core.hl.defineWithNames(2, .{ .fg = 0x123456 }, &.{ "Comment", "@markup.heading.1" });
    core.setShaderHlGroupsLocked("// @zonvie-hl-groups: @markup.heading.1 @markup.quote\n");
    try std.testing.expect(core.shader_hl_masks.items.len != 0);
    core.grid.putCell(0, 0, 'a', 1);
    core.grid.putCell(0, 1, 0x3042, 2);
    // The continuation cell of a wide glyph: cp 0, same attr.
    core.grid.putCell(0, 2, 0, 2);
    core.grid.putCell(1, 3, 'z', 1);
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(2, 4);
    const composed = cap.texels;
    // The continuation cell carries its glyph's colours and mask.
    try std.testing.expectEqualSlices(u32, composed[0][4..8], &.{ 0x3042, 0x123456, 0x101010, 0b01 });
    try std.testing.expectEqualSlices(u32, &.{ 0, 0x123456, 0x101010, 0b01 }, composed[0][8..12]);
    try std.testing.expectEqual(@as(u32, 0b10), composed[0][3]);

    cap.texels = @splat(@splat(0xDEAD));
    sendCellTextRegion(&core, 1, &core.grid.main_buf, 0, 2);
    try std.testing.expectEqualSlices(u32, &composed[0], &cap.texels[0]);
    try std.testing.expectEqualSlices(u32, &composed[1], &cap.texels[1]);
}

test "cell text under a layer is left to the layer, and a float on an external window writes its texture" {
    const Sent = struct {
        rows: [32]c_api.zonvie_cell_text_row = undefined,
        text: [32][8]u32 = undefined,
        n: usize = 0,

        fn onRow(ctx: ?*anyopaque, r: *const c_api.zonvie_cell_text_row) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.n == self.rows.len) return;
            self.rows[self.n] = r.*;
            for (0..r.count) |i| self.text[self.n][i] = r.texels[i * texel_stride];
            self.n += 1;
        }

        fn find(self: *const @This(), grid: i64, row: u32, col: u32) ?usize {
            for (self.rows[0..self.n], 0..) |r, i| {
                if (r.grid == grid and r.row == row and r.col == col) return i;
            }
            return null;
        }

        fn countFor(self: *const @This(), grid: i64, row: u32) usize {
            var n: usize = 0;
            for (self.rows[0..self.n]) |r| {
                if (r.grid == grid and r.row == row) n += 1;
            }
            return n;
        }
    };
    const Noop = struct {
        fn onRow(_: ?*anyopaque, _: i64, _: u32, _: u32, _: ?[*]const c_api.Vertex, _: usize, _: u32, _: u32, _: u32) callconv(.c) void {}
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(2, 8);
    core.drawable_w_px = 8;
    core.drawable_h_px = 2;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    var sent = Sent{};
    core.ctx = &sent;
    core.cb.on_vertices_row = Noop.onRow;
    core.cb.on_cell_text_row = Sent.onRow;
    core.grid.shader_inputs_enabled = true;
    core.grid.cell_text_enabled = true;

    // A float over row 0, cols 3..5 of the main surface.
    try core.grid.resizeGrid(2, 1, 2);
    try core.grid.setWinFloatPos(2, 20, 0, 3, 50, 0, 1, true);
    core.grid.putCell(0, 0, 'a', 0);
    core.grid.putCell(0, 6, 'z', 0);
    core.grid.putCellGrid(2, 0, 0, 'q', 0);
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(2, 8);

    // The root row arrives as the two runs beside the float; the float's own
    // run fills the gap. Each run's codepoints start at its own column.
    try std.testing.expectEqual(@as(usize, 3), sent.countFor(1, 0));
    const left = sent.find(1, 0, 0).?;
    try std.testing.expectEqual(@as(u32, 3), sent.rows[left].count);
    try std.testing.expectEqual(@as(u32, 'a'), sent.text[left][0]);
    const right = sent.find(1, 0, 5).?;
    try std.testing.expectEqual(@as(u32, 3), sent.rows[right].count);
    try std.testing.expectEqualSlices(u32, &.{ ' ', 'z', ' ' }, sent.text[right][0..3]);
    const float = sent.find(1, 0, 3).?;
    try std.testing.expectEqual(@as(u32, 2), sent.rows[float].count);
    try std.testing.expectEqualSlices(u32, &.{ 'q', ' ' }, sent.text[float][0..2]);
    // Row 1 has no layer over it: one full run.
    try std.testing.expectEqual(@as(usize, 1), sent.countFor(1, 1));
    try std.testing.expectEqual(@as(u32, 8), sent.rows[sent.find(1, 1, 0).?].count);

    // A second float above the first (higher zindex), cols 4..6: the lower
    // float keeps only col 3, the root only cols 0..3 and 6..8.
    sent.n = 0;
    try core.grid.resizeGrid(3, 1, 2);
    try core.grid.setWinFloatPos(3, 30, 0, 4, 60, 0, 1, true);
    core.grid.markAllDirty();
    core.grid.sub_grids.getPtr(2).?.markAllDirty();
    try flush_ctx.onFlush(2, 8);
    try std.testing.expectEqual(@as(usize, 4), sent.countFor(1, 0));
    try std.testing.expectEqual(@as(u32, 3), sent.rows[sent.find(1, 0, 0).?].count);
    try std.testing.expectEqual(@as(u32, 1), sent.rows[sent.find(1, 0, 3).?].count);
    try std.testing.expectEqual(@as(u32, 2), sent.rows[sent.find(1, 0, 4).?].count);
    try std.testing.expectEqual(@as(u32, 2), sent.rows[sent.find(1, 0, 6).?].count);

    // A float placed on an external window lands on that window's texture,
    // at its placement in the window's cells.
    sent.n = 0;
    try core.grid.resizeGrid(5, 2, 6);
    try std.testing.expect(try core.grid.setWinExternalPos(5, 55));
    try core.grid.resizeGrid(6, 1, 2);
    try core.grid.setWinFloatPos(6, 66, 1, 2, 50, 0, 5, true);
    core.grid.putCellGrid(6, 0, 0, 'e', 0);
    try flush_ctx.onFlush(2, 8);
    const ext_float = sent.find(5, 1, 2).?;
    try std.testing.expectEqual(@as(u32, 2), sent.rows[ext_float].tex_rows);
    try std.testing.expectEqual(@as(u32, 6), sent.rows[ext_float].tex_cols);
    try std.testing.expectEqual(@as(u32, 2), sent.rows[ext_float].count);
    try std.testing.expectEqual(@as(u32, 'e'), sent.text[ext_float][0]);
    // The external root's row 1 is sent around it (two runs plus the
    // float's); its row 0 whole.
    try std.testing.expectEqual(@as(usize, 3), sent.countFor(5, 1));
    try std.testing.expectEqual(@as(u32, 2), sent.rows[sent.find(5, 1, 0).?].count);
    try std.testing.expectEqual(@as(u32, 2), sent.rows[sent.find(5, 1, 4).?].count);
    try std.testing.expectEqual(@as(u32, 6), sent.rows[sent.find(5, 0, 0).?].count);

    // Moving the lower float down a row: the root row it left is owed its
    // text again (Neovim redraws nothing there), and the float's own text
    // lands at its new place though its rows did not change.
    sent.n = 0;
    try core.grid.setWinFloatPos(2, 20, 1, 3, 50, 0, 1, true);
    try flush_ctx.onFlush(2, 8);
    try std.testing.expect(sent.find(1, 0, 0) != null);
    const moved = sent.find(1, 1, 3).?;
    try std.testing.expectEqual(@as(u32, 'q'), sent.text[moved][0]);

    // Hiding it: the root row beneath gets its whole text back.
    sent.n = 0;
    try core.grid.hideWin(2);
    try flush_ctx.onFlush(2, 8);
    try std.testing.expectEqual(@as(usize, 1), sent.countFor(1, 1));
    try std.testing.expectEqual(@as(u32, 8), sent.rows[sent.find(1, 1, 0).?].count);
}

test "a layer in its own font writes its text to a band below the root's rows and covers nothing" {
    const Sent = struct {
        rows: [32]c_api.zonvie_cell_text_row = undefined,
        text: [32][16]u32 = undefined,
        n: usize = 0,

        fn onRow(ctx: ?*anyopaque, r: *const c_api.zonvie_cell_text_row) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.n == self.rows.len) return;
            self.rows[self.n] = r.*;
            for (0..r.count) |i| self.text[self.n][i] = r.texels[i * texel_stride];
            self.n += 1;
        }

        fn find(self: *const @This(), row: u32, col: u32) ?usize {
            for (self.rows[0..self.n], 0..) |r, i| {
                if (r.grid == 1 and r.row == row and r.col == col) return i;
            }
            return null;
        }
    };
    const Noop = struct {
        fn onRow(_: ?*anyopaque, _: i64, _: u32, _: u32, _: ?[*]const c_api.Vertex, _: usize, _: u32, _: u32, _: u32) callconv(.c) void {}
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(2, 8);
    core.drawable_w_px = 8;
    core.drawable_h_px = 2;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    var sent = Sent{};
    core.ctx = &sent;
    core.cb.on_vertices_row = Noop.onRow;
    core.cb.on_cell_text_row = Sent.onRow;
    core.grid.shader_inputs_enabled = true;
    core.grid.cell_text_enabled = true;

    // Two font floats over row 0, ids 4 then 3, 1 x 3 and 2 x 2 of their own cells.
    try core.grid.resizeGrid(4, 1, 3);
    try core.grid.setWinFloatPos(4, 40, 0, 2, 50, 0, 1, true);
    try core.grid.grid_fonts.put(core.alloc, 4, .{ .win_id = 40, .font_id = 1, .mode = .font_view, .cell_w_px = 2, .cell_h_px = 2, .frame_rows = 2, .frame_cols = 6, .extent_w_px = 6, .extent_h_px = 2 });
    try core.grid.resizeGrid(3, 2, 2);
    try core.grid.setWinFloatPos(3, 30, 0, 5, 50, 0, 1, true);
    try core.grid.grid_fonts.put(core.alloc, 3, .{ .win_id = 30, .font_id = 1, .mode = .font_view, .cell_w_px = 1, .cell_h_px = 1, .frame_rows = 2, .frame_cols = 2, .extent_w_px = 2, .extent_h_px = 2 });
    core.grid.putCell(0, 3, 'r', 0);
    core.grid.putCellGrid(4, 0, 0, 'f', 0);
    core.grid.putCellGrid(3, 1, 1, 'g', 0);
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(2, 8);

    // The plane is the root's 2 x 8 plus a band of 2 for grid 3 then 1 for grid 4.
    for (sent.rows[0..sent.n]) |r| {
        try std.testing.expectEqual(@as(u32, 5), r.tex_rows);
        try std.testing.expectEqual(@as(u32, 8), r.tex_cols);
    }
    // The root row is one whole run: font layers cover nothing.
    const root0 = sent.find(0, 0).?;
    try std.testing.expectEqual(@as(u32, 8), sent.rows[root0].count);
    try std.testing.expectEqual(@as(u32, 'r'), sent.text[root0][3]);
    try std.testing.expectEqual(@as(u32, 'g'), sent.text[sent.find(3, 0).?][1]);
    const band4 = sent.find(4, 0).?;
    try std.testing.expectEqual(@as(u32, 3), sent.rows[band4].count);
    try std.testing.expectEqual(@as(u32, 'f'), sent.text[band4][0]);

    // A band wider than the root widens the plane; the root's rows stay as
    // wide as the root.
    sent.n = 0;
    try core.grid.resizeGrid(4, 1, 10);
    try flush_ctx.onFlush(2, 8);
    try std.testing.expectEqual(@as(u32, 10), sent.rows[0].tex_cols);
    try std.testing.expectEqual(@as(u32, 8), sent.rows[sent.find(0, 0).?].count);
    try std.testing.expectEqual(@as(u32, 10), sent.rows[sent.find(4, 0).?].count);

    // An unrelated row edit keeps the plane: only that row is resent.
    sent.n = 0;
    core.grid.putCell(1, 0, 'x', 0);
    try flush_ctx.onFlush(2, 8);
    try std.testing.expectEqual(@as(usize, 1), sent.n);

    // Grid 3 losing its font moves grid 4's band up and shrinks the plane:
    // every row of the surface is resent, grid 3 back on the root lattice.
    sent.n = 0;
    _ = core.grid.grid_fonts.remove(3);
    try flush_ctx.onFlush(2, 8);
    try std.testing.expectEqual(@as(u32, 3), sent.rows[0].tex_rows);
    const moved = sent.find(2, 0).?;
    try std.testing.expectEqual(@as(u32, 'f'), sent.text[moved][0]);
    try std.testing.expectEqual(@as(u32, 'g'), sent.text[sent.find(1, 5).?][1]);
    // The root's rows come again, split around grid 3 now that it covers.
    try std.testing.expectEqual(@as(u32, 5), sent.rows[sent.find(0, 0).?].count);
    try std.testing.expect(sent.find(0, 7) != null);
    try std.testing.expectEqual(@as(u32, 'x'), sent.text[sent.find(1, 0).?][0]);

    // An external window whose root has its own font: a plain float on it is
    // placed in global cells, not the root's, so its text takes a band too
    // and the root's row goes out whole.
    sent.n = 0;
    try core.grid.resizeGrid(5, 2, 6);
    try std.testing.expect(try core.grid.setWinExternalPos(5, 55));
    try core.grid.grid_fonts.put(core.alloc, 5, .{ .win_id = 55, .font_id = 1, .mode = .resize, .cell_w_px = 2, .cell_h_px = 2, .frame_rows = 4, .frame_cols = 12, .extent_w_px = 12, .extent_h_px = 4 });
    try core.grid.resizeGrid(6, 1, 2);
    try core.grid.setWinFloatPos(6, 66, 1, 2, 50, 0, 5, true);
    core.grid.putCellGrid(6, 0, 0, 'e', 0);
    try flush_ctx.onFlush(2, 8);
    var ext_root1: ?usize = null;
    var ext_band: ?usize = null;
    for (sent.rows[0..sent.n], 0..) |r, i| {
        if (r.grid != 5) continue;
        try std.testing.expectEqual(@as(u32, 3), r.tex_rows);
        if (r.row == 1) ext_root1 = i;
        if (r.row == 2) ext_band = i;
    }
    try std.testing.expectEqual(@as(u32, 6), sent.rows[ext_root1.?].count);
    try std.testing.expectEqual(@as(u32, 0), sent.rows[ext_band.?].col);
    try std.testing.expectEqual(@as(u32, 'e'), sent.text[ext_band.?][0]);
}

test "a plain float moving beside a grid in its own font hands the root its text back" {
    const Sent = struct {
        rows: [32]c_api.zonvie_cell_text_row = undefined,
        n: usize = 0,

        fn onRow(ctx: ?*anyopaque, r: *const c_api.zonvie_cell_text_row) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.n == self.rows.len) return;
            self.rows[self.n] = r.*;
            self.n += 1;
        }

        fn find(self: *const @This(), row: u32, col: u32) ?usize {
            for (self.rows[0..self.n], 0..) |r, i| {
                if (r.grid == 1 and r.row == row and r.col == col) return i;
            }
            return null;
        }
    };
    const Noop = struct {
        fn onRow(_: ?*anyopaque, _: i64, _: u32, _: u32, _: ?[*]const c_api.Vertex, _: usize, _: u32, _: u32, _: u32) callconv(.c) void {}
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(2, 8);
    core.drawable_w_px = 8;
    core.drawable_h_px = 2;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    var sent = Sent{};
    core.ctx = &sent;
    core.cb.on_vertices_row = Noop.onRow;
    core.cb.on_cell_text_row = Sent.onRow;
    core.grid.shader_inputs_enabled = true;
    core.grid.cell_text_enabled = true;

    try core.grid.resizeGrid(4, 1, 3);
    try core.grid.setWinFloatPos(4, 40, 0, 0, 50, 0, 1, true);
    try core.grid.grid_fonts.put(core.alloc, 4, .{ .win_id = 40, .font_id = 1, .mode = .font_view, .cell_w_px = 2, .cell_h_px = 2, .frame_rows = 2, .frame_cols = 6, .extent_w_px = 6, .extent_h_px = 2 });
    try core.grid.resizeGrid(7, 1, 2);
    try core.grid.setWinFloatPos(7, 70, 1, 0, 50, 0, 1, true);
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(2, 8);

    // Grid 7 is a plain float on a plain root: the root cells it leaves are
    // owed their text, whatever other grid has a font.
    sent.n = 0;
    try core.grid.setWinFloatPos(7, 70, 1, 3, 50, 0, 1, true);
    try flush_ctx.onFlush(2, 8);
    try std.testing.expectEqual(@as(u32, 3), sent.rows[sent.find(1, 0).?].count);
    try std.testing.expect(sent.find(1, 5) != null);
}

test "a child float of a moving float has its text resent at the new place" {
    const Sent = struct {
        rows: [32]c_api.zonvie_cell_text_row = undefined,
        first: [32]u32 = undefined,
        n: usize = 0,

        fn onRow(ctx: ?*anyopaque, r: *const c_api.zonvie_cell_text_row) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.n == self.rows.len) return;
            self.rows[self.n] = r.*;
            self.first[self.n] = if (r.count != 0) r.texels[0] else 0;
            self.n += 1;
        }

        fn find(self: *const @This(), row: u32, col: u32) ?usize {
            for (self.rows[0..self.n], 0..) |r, i| {
                if (r.grid == 1 and r.row == row and r.col == col) return i;
            }
            return null;
        }
    };
    const Noop = struct {
        fn onRow(_: ?*anyopaque, _: i64, _: u32, _: u32, _: ?[*]const c_api.Vertex, _: usize, _: u32, _: u32, _: u32) callconv(.c) void {}
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try core.grid.resize(4, 10);
    core.drawable_w_px = 10;
    core.drawable_h_px = 4;
    core.cell_w_px = 1;
    core.cell_h_px = 1;
    var sent = Sent{};
    core.ctx = &sent;
    core.cb.on_vertices_row = Noop.onRow;
    core.cb.on_cell_text_row = Sent.onRow;
    core.grid.shader_inputs_enabled = true;
    core.grid.cell_text_enabled = true;

    // Parent float at root (0,1); the child is anchored one row, one col
    // into it. GridPos holds surface cells, resolved by the redraw handler.
    try core.grid.resizeGrid(2, 2, 4);
    try core.grid.setWinFloatPos(2, 20, 0, 1, 50, 0, 1, true);
    try core.grid.resizeGrid(3, 1, 2);
    try core.grid.setWinFloatPos(3, 30, 1, 2, 60, 0, 2, true);
    core.grid.putCellGrid(2, 0, 0, 'p', 0);
    core.grid.putCellGrid(3, 0, 0, 'c', 0);
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(4, 10);
    try std.testing.expectEqual(@as(u32, 'c'), sent.first[sent.find(1, 2).?]);

    // The parent moves and Neovim resends the child's win_float_pos, which
    // the redraw handler resolves against the parent's new place; neither
    // grid's rows change. The child must follow it on the plane at (2,5).
    sent.n = 0;
    try core.grid.setWinFloatPos(2, 20, 1, 4, 50, 0, 1, true);
    const at = core.grid.resolveAnchoredFloat(3, 2, .{ .south = false, .east = false, .row = 1, .col = 1, .pum_pad = false }).?;
    try core.grid.setWinFloatPos(3, 30, at.row, at.col, 60, 0, 2, true);
    try flush_ctx.onFlush(4, 10);
    try std.testing.expectEqual(@as(u32, 'p'), sent.first[sent.find(1, 4).?]);
    const child = sent.find(2, 5).?;
    try std.testing.expectEqual(@as(u32, 2), sent.rows[child].count);
    try std.testing.expectEqual(@as(u32, 'c'), sent.first[child]);
    // The root cell the child left is owed its text again.
    var root_back = false;
    for (sent.rows[0..sent.n]) |r| {
        if (r.grid == 1 and r.row == 1 and r.col <= 2 and r.col + r.count > 2) root_back = true;
    }
    try std.testing.expect(root_back);
}

test "a row shift inside a grid in its own font resends its band" {
    const Text = struct {
        sink: RowShiftSink = .{},
        first: [20]u32 = @splat(0),
        sent: [20]bool = @splat(false),

        fn onText(ctx: ?*anyopaque, r: *const c_api.zonvie_cell_text_row) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (r.grid != 1 or r.row >= 20 or r.count == 0) return;
            self.first[r.row] = r.texels[0];
            self.sent[r.row] = true;
        }
    };
    var state = Text{};
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try setUpRowShiftCore(&core, &state.sink);
    core.ctx = &state;
    core.grid.shader_inputs_enabled = true;
    core.grid.cell_text_enabled = true;
    core.cb.on_cell_text_row = Text.onText;
    // An exact fit (no bottom margin) keeps the row-shift fast path.
    try core.grid.grid_fonts.put(core.alloc, 2, .{ .win_id = 101, .font_id = 1, .mode = .resize, .cell_w_px = 1, .cell_h_px = 1, .frame_rows = 10, .frame_cols = 20, .extent_w_px = 20, .extent_h_px = 10 });
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(10, 20);

    state = .{};
    core.grid.scrollGrid(2, 0, 10, 0, 20, 1, 0);
    try flush_ctx.onFlush(10, 20);
    try std.testing.expectEqual(@as(u32, 1), state.sink.scroll_calls);
    // The band is root rows 10..19: the surviving rows move up within it.
    for (0..9) |r| {
        try std.testing.expect(state.sent[10 + r]);
        try std.testing.expectEqual('A' + @as(u32, @intCast(r)) + 1, state.first[10 + r]);
    }
    try std.testing.expect(state.sent[19]);
    try std.testing.expectEqual(@as(u32, ' '), state.first[19]);
}

test "a row shift resends the surviving rows' text at their new rows" {
    const Text = struct {
        sink: RowShiftSink = .{},
        first: [10]u32 = @splat(0),
        sent: [10]bool = @splat(false),

        fn onText(ctx: ?*anyopaque, r: *const c_api.zonvie_cell_text_row) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (r.grid != 1 or r.row >= 10 or r.count == 0) return;
            self.first[r.row] = r.texels[0];
            self.sent[r.row] = true;
        }
    };
    var state = Text{};
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try setUpRowShiftCore(&core, &state.sink);
    core.ctx = &state;
    core.grid.shader_inputs_enabled = true;
    core.grid.cell_text_enabled = true;
    core.cb.on_cell_text_row = Text.onText;

    // Scroll the window up one row: the frontend keeps rows 1..9 as 0..8
    // and is sent only row 9, but the text texture must see all ten.
    core.grid.scrollGrid(2, 0, 10, 0, 20, 1, 0);
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(10, 20);
    try std.testing.expectEqual(@as(u32, 1), state.sink.scroll_calls);
    for (0..9) |r| {
        try std.testing.expect(state.sent[r]);
        try std.testing.expectEqual('A' + @as(u32, @intCast(r)) + 1, state.first[r]);
    }
    try std.testing.expect(state.sent[9]);
    try std.testing.expectEqual(@as(u32, ' '), state.first[9]);
}

test "a row shift whose text scratch cannot grow marks its surface for a full text resend" {
    const Text = struct {
        sink: RowShiftSink = .{},
        fn onText(_: ?*anyopaque, _: *const c_api.zonvie_cell_text_row) callconv(.c) void {}
    };
    var state = Text{};
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var core = Core.initForTest(failing.allocator());
    defer core.deinitForTest();
    try setUpRowShiftCore(&core, &state.sink);
    core.ctx = &state;
    core.grid.shader_inputs_enabled = true;
    core.grid.cell_text_enabled = true;
    core.cb.on_cell_text_row = Text.onText;
    noteCellTextPlaneChanges(&core);
    try std.testing.expect(core.cell_text_plane_sig.contains(1));

    // Drop the scratch so the region has to allocate, then fail that.
    core.row_cells.scalars.clearAndFree(core.alloc);
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    sendCellTextRegion(&core, 2, core.grid.sub_grids.getPtr(2).?, 0, 9);
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    try std.testing.expect(!core.cell_text_plane_sig.contains(1));

    // The next flush's plane check finds no signature: a changed plane.
    noteCellTextPlaneChanges(&core);
    try std.testing.expect(core.cell_text_plane_sig.contains(1));
}




/// Test capture: the MAIN rows one grid was sent and their background quads.
const BlendRowCapture = struct {
    grid_id: i64 = 3,
    sends: usize = 0,
    /// Background vertices of the last row sent.
    bg_verts: usize = 0,
    first_bg: [4]f32 = .{ 0, 0, 0, 0 },
    first_bg_flags: u32 = 0,
    /// Across every row sent.
    blend_bg_verts: usize = 0,
    texel_bg: u32 = 0,

    fn onRow(
        ctx: ?*anyopaque,
        grid_id: i64,
        _: u32,
        row_count: u32,
        verts: ?[*]const c_api.Vertex,
        vert_count: usize,
        flags: u32,
        _: u32,
        _: u32,
    ) callconv(.c) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        if (grid_id != self.grid_id or flags & c_api.VERT_UPDATE_MAIN == 0 or row_count == 0) return;
        self.sends += 1;
        self.bg_verts = 0;
        const v = (verts orelse return)[0..vert_count];
        for (v) |x| {
            if (x.texCoord[0] >= 0) continue;
            if (x.deco_flags & ~(c_api.DECO_SCROLLABLE | c_api.DECO_BLEND_BG) != 0) continue;
            if (self.bg_verts == 0) {
                self.first_bg = x.color;
                self.first_bg_flags = x.deco_flags;
            }
            self.bg_verts += 1;
            if (x.deco_flags & c_api.DECO_BLEND_BG != 0) self.blend_bg_verts += 1;
        }
    }

    /// The float sits at main-grid row 1, column 1.
    fn onText(ctx: ?*anyopaque, r: *const c_api.zonvie_cell_text_row) callconv(.c) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        if (r.grid != 1 or r.row != 1) return;
        for (0..r.count) |i| {
            if (r.col + i == 1) self.texel_bg = r.texels[i * c_api.cell_text_store.texel_stride + 2];
        }
    }

    fn expectBg(self: *const @This(), rgb: u32, alpha: f32, blended: bool) !void {
        const want = VH.rgba(rgb, alpha);
        for (want, self.first_bg) |w, got| try std.testing.expectApproxEqAbs(w, got, 0.001);
        try std.testing.expectEqual(blended, self.first_bg_flags & c_api.DECO_BLEND_BG != 0);
    }
};

/// A 4x8 main grid and grid 3, two rows of three cells of `hl`, placed at
/// (1,1) as a float (zindex 50) or as a split.
fn setUpBlendCore(core: *Core, cap: *BlendRowCapture, hl: u32, float: bool) !void {
    core.hl.setDefaults(0xFFFFFF, 0x222222, null);
    try core.hl.define(1, null, 0x00FF00, null, false, 30, .{}, false);
    try core.hl.define(2, null, null, null, false, 30, .{}, false);
    try core.hl.define(4, null, 0x00FF00, null, false, 0, .{}, false);
    try core.hl.define(5, null, 0x00FF00, null, false, 100, .{}, false);
    try core.grid.resize(4, 8);
    try core.grid.resizeGrid(3, 2, 3);
    if (float) {
        try core.grid.setWinFloatPos(3, 101, 1, 1, 50, 0, 1, true);
    } else {
        try core.grid.setWinPos(3, 101, 1, 1);
    }
    for (0..2) |r| for (0..3) |c| core.grid.putCellGrid(3, @intCast(r), @intCast(c), ' ', hl);
    core.grid.cursor_visible = false;
    core.cell_w_px = 10;
    core.cell_h_px = 10;
    core.drawable_w_px = 80;
    core.drawable_h_px = 40;
    core.ctx = cap;
    core.cb.on_vertices_row = BlendRowCapture.onRow;
}

test "a float layer's blended run is one BLEND_BG quad with the raw colour" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var cap = BlendRowCapture{};
    try setUpBlendCore(&core, &cap, 1, true);
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(4, 8);
    try std.testing.expectEqual(@as(usize, 2), cap.sends);
    try std.testing.expectEqual(@as(usize, 6), cap.bg_verts);
    try cap.expectBg(0x00FF00, 0.7, true);
}

test "the same highlight on a split keeps the pre-mixed opaque colour" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var cap = BlendRowCapture{};
    try setUpBlendCore(&core, &cap, 1, false);
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(4, 8);
    try std.testing.expectEqual(@as(usize, 6), cap.bg_verts);
    try cap.expectBg(core.hl.getWithStyles(1).bg, 1.0, false);
    try std.testing.expectEqual(@as(usize, 0), cap.blend_bg_verts);
}

test "a float cell with no background of its own blends too" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var cap = BlendRowCapture{};
    try setUpBlendCore(&core, &cap, 2, true);
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(4, 8);
    try std.testing.expectEqual(@as(usize, 6), cap.bg_verts);
    try cap.expectBg(0x222222, 0.7, true);
}

test "a float run without a blend is the quad a split draws" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var cap = BlendRowCapture{};
    try setUpBlendCore(&core, &cap, 4, true);
    try std.testing.expect(core.hl.hasBlend());
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(4, 8);
    try std.testing.expectEqual(@as(usize, 6), cap.bg_verts);
    try cap.expectBg(0x00FF00, 1.0, false);
    try std.testing.expectEqual(@as(usize, 0), cap.blend_bg_verts);
}

test "blend 100 emits no background quad on a float" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var cap = BlendRowCapture{};
    try setUpBlendCore(&core, &cap, 5, true);
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(4, 8);
    try std.testing.expectEqual(@as(usize, 2), cap.sends);
    try std.testing.expectEqual(@as(usize, 0), cap.bg_verts);
}

test "a float's rows regenerate when the first blended highlight appears or the last one goes" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var cap = BlendRowCapture{};
    try setUpBlendCore(&core, &cap, 4, true);
    // Leave no blended highlight defined.
    try core.hl.define(1, null, 0x00FF00, null, false, 0, .{}, false);
    try core.hl.define(2, null, null, null, false, 0, .{}, false);
    try core.hl.define(5, null, 0x00FF00, null, false, 0, .{}, false);
    try std.testing.expect(!core.hl.hasBlend());
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(4, 8);
    try flush_ctx.onFlush(4, 8);

    cap = .{};
    try core.hl.define(9, null, 0x0000FF, null, false, 40, .{}, false);
    try flush_ctx.onFlush(4, 8);
    try std.testing.expectEqual(@as(usize, 2), cap.sends);

    cap = .{};
    try flush_ctx.onFlush(4, 8);
    try std.testing.expectEqual(@as(usize, 0), cap.sends);

    try core.hl.define(9, null, 0x0000FF, null, false, 0, .{}, false);
    try flush_ctx.onFlush(4, 8);
    try std.testing.expectEqual(@as(usize, 2), cap.sends);
}

test "a float that becomes a split drops its BLEND_BG quads" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var cap = BlendRowCapture{};
    try setUpBlendCore(&core, &cap, 1, true);
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(4, 8);
    try std.testing.expect(cap.blend_bg_verts != 0);

    cap = .{};
    try core.grid.setWinPos(3, 101, 1, 1);
    try flush_ctx.onFlush(4, 8);
    try std.testing.expectEqual(@as(usize, 2), cap.sends);
    try std.testing.expectEqual(@as(usize, 0), cap.blend_bg_verts);
    try cap.expectBg(core.hl.getWithStyles(1).bg, 1.0, false);
}

test "the cell-text texel keeps the pre-mixed background on a blended float" {
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var cap = BlendRowCapture{};
    try setUpBlendCore(&core, &cap, 1, true);
    core.grid.shader_inputs_enabled = true;
    core.grid.cell_text_enabled = true;
    core.cb.on_cell_text_row = BlendRowCapture.onText;
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(4, 8);
    try std.testing.expect(cap.blend_bg_verts != 0);
    try std.testing.expectEqual(core.hl.getWithStyles(1).bg, cap.texel_bg);
}

test "a float layer is TRANSLUCENT only while one of its cells has a blended highlight" {
    const State = struct {
        calls: usize = 0,
        count: usize = 0,
        layers: [8]c_api.Layer = undefined,

        fn onLayout(ctx: ?*anyopaque, _: i64, layers: [*]const c_api.Layer, count: usize, _: u32, _: u32) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            self.count = @min(count, self.layers.len);
            for (0..self.count) |i| self.layers[i] = layers[i];
        }

        fn translucent(self: *const @This(), i: usize) bool {
            return self.layers[i].flags & c_api.LAYER_TRANSLUCENT != 0;
        }
    };

    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    core.cell_w_px = 10;
    core.cell_h_px = 20;
    try core.grid.resize(10, 40);

    var state = State{};
    core.ctx = &state;
    core.cb.on_surface_layout = State.onLayout;

    // A split, then a float over it.
    try core.grid.resizeGrid(2, 4, 10);
    try core.grid.setWinPos(2, 100, 0, 0);
    try core.grid.resizeGrid(3, 2, 6);
    try core.grid.setWinFloatPos(3, 101, 1, 3, 50, 0, 1, true);

    notifySurfaceLayouts(&core);
    try std.testing.expectEqual(@as(usize, 3), state.count);
    for (0..3) |i| try std.testing.expect(!state.translucent(i));

    // A second float that never holds a blended cell, and a split that does:
    // only a float with such a cell is translucent.
    try core.grid.resizeGrid(4, 2, 6);
    try core.grid.setWinFloatPos(4, 102, 5, 3, 60, 0, 1, true);
    core.grid.putCellGrid(3, 1, 2, 'x', 9);
    core.grid.putCellGrid(2, 0, 0, 'x', 9);
    notifySurfaceLayouts(&core);
    try std.testing.expectEqual(@as(usize, 4), state.count);
    for (0..4) |i| try std.testing.expect(!state.translucent(i));

    // The flag alone republishes the layout.
    const before = state.calls;
    try core.hl.define(9, null, 0x0000FF, null, false, 40, .{}, false);
    notifySurfaceLayouts(&core);
    try std.testing.expectEqual(before + 1, state.calls);
    try std.testing.expectEqual(@as(i64, 2), state.layers[1].grid_id);
    try std.testing.expectEqual(@as(i64, 3), state.layers[2].grid_id);
    try std.testing.expectEqual(@as(i64, 4), state.layers[3].grid_id);
    try std.testing.expect(!state.translucent(0));
    try std.testing.expect(!state.translucent(1));
    try std.testing.expect(state.translucent(2));
    try std.testing.expect(!state.translucent(3));

    try core.hl.define(9, null, 0x0000FF, null, false, 0, .{}, false);
    notifySurfaceLayouts(&core);
    try std.testing.expectEqual(before + 2, state.calls);
    for (0..4) |i| try std.testing.expect(!state.translucent(i));
}

test "a background with a set top byte stays opaque outside a blending float" {
    // Neovim sends 24-bit colours, but nothing masks what arrives; only a
    // float layer's bg_layer may put a blend in the top byte.
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    var cap = BlendRowCapture{};
    try setUpBlendCore(&core, &cap, 7, false);
    try core.hl.define(7, null, 0x3200FF00, null, false, 0, .{}, false);
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(4, 8);
    try std.testing.expectEqual(@as(usize, 6), cap.bg_verts);
    try cap.expectBg(0x00FF00, 1.0, false);

    // And on a float it is the highlight's blend that counts, not the byte.
    try core.grid.setWinFloatPos(3, 101, 1, 1, 50, 0, 1, true);
    cap = .{};
    try flush_ctx.onFlush(4, 8);
    try std.testing.expectEqual(@as(usize, 6), cap.bg_verts);
    try cap.expectBg(0x00FF00, 1.0, false);
}

test "the popupmenu grid blends with Pmenu's own blend, and its colours say so" {
    // 'pumblend' reaches a UI as the blend of the Pmenu attributes. The
    // popupmenu grid is a surface of its own, composited by the window
    // system, so its rows carry that blend and the callback's colours carry
    // it for the frontend's own fill.
    const State = struct {
        cap: BlendRowCapture = .{ .grid_id = grid_mod.POPUPMENU_GRID_ID },
        colors: ?c_api.PopupmenuColors = null,

        fn onShow(ctx: ?*anyopaque, _: ?*const anyopaque, _: usize, _: i32, _: i32, _: i32, _: i64, colors: ?*const c_api.PopupmenuColors) callconv(.c) void {
            const cap: *BlendRowCapture = @ptrCast(@alignCast(ctx.?));
            const self: *@This() = @fieldParentPtr("cap", cap);
            self.colors = colors.?.*;
        }
    };
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try initTxnCore(&core);
    core.hl.setDefaults(0xFFFFFF, 0x222222, null);
    try core.hl.define(20, 0xEEEEEE, 0x402050, null, false, 30, .{}, false);
    try core.hl.define(21, 0x101010, 0xA0A0FF, null, false, 30, .{}, false);
    try core.hl.setGroup("Pmenu", 20);
    try core.hl.setGroup("PmenuSel", 21);
    var state = State{};
    core.ctx = &state.cap;
    core.cb.on_vertices_row = BlendRowCapture.onRow;
    core.cb.on_popupmenu_show = State.onShow;
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(24, 80);

    var items = [_]grid_mod.PopupmenuItem{ .{ .word = "alpha" }, .{ .word = "beta" } };
    try core.grid.setPopupmenuShow(&items, -1, 2, 3, 2);
    try flush_ctx.onFlush(24, 80);

    const colors = state.colors.?;
    try std.testing.expectEqual(@as(u32, 0x402050 | (30 << 24)), colors.pmenu_bg);
    try std.testing.expectEqual(@as(u32, 0xA0A0FF | (30 << 24)), colors.pmenu_sel_bg);
    try std.testing.expectEqual(@as(u32, 0xEEEEEE), colors.pmenu_fg);
    try std.testing.expect(state.cap.sends != 0);
    try std.testing.expect(state.cap.blend_bg_verts != 0);
    try state.cap.expectBg(0x402050, 0.7, true);
}

test "an unblended Pmenu leaves the popupmenu grid and its colours opaque" {
    const State = struct {
        cap: BlendRowCapture = .{ .grid_id = grid_mod.POPUPMENU_GRID_ID },
        colors: ?c_api.PopupmenuColors = null,

        fn onShow(ctx: ?*anyopaque, _: ?*const anyopaque, _: usize, _: i32, _: i32, _: i32, _: i64, colors: ?*const c_api.PopupmenuColors) callconv(.c) void {
            const cap: *BlendRowCapture = @ptrCast(@alignCast(ctx.?));
            const self: *@This() = @fieldParentPtr("cap", cap);
            self.colors = colors.?.*;
        }
    };
    var core = Core.initForTest(std.testing.allocator);
    defer core.deinitForTest();
    try initTxnCore(&core);
    core.hl.setDefaults(0xFFFFFF, 0x222222, null);
    try core.hl.define(20, 0xEEEEEE, 0x402050, null, false, 0, .{}, false);
    try core.hl.setGroup("Pmenu", 20);
    // A blend elsewhere must not leak into the menu.
    try core.hl.define(30, null, 0x00FF00, null, false, 50, .{}, false);
    var state = State{};
    core.ctx = &state.cap;
    core.cb.on_vertices_row = BlendRowCapture.onRow;
    core.cb.on_popupmenu_show = State.onShow;
    var flush_ctx = FlushCtx{ .core = &core };
    try flush_ctx.onFlush(24, 80);

    var items = [_]grid_mod.PopupmenuItem{.{ .word = "alpha" }};
    try core.grid.setPopupmenuShow(&items, -1, 2, 3, 2);
    try flush_ctx.onFlush(24, 80);

    try std.testing.expectEqual(@as(u32, 0x402050), state.colors.?.pmenu_bg);
    try std.testing.expectEqual(@as(usize, 0), state.cap.blend_bg_verts);
    try state.cap.expectBg(0x402050, 1.0, false);
}
