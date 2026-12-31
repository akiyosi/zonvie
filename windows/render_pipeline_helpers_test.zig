const std = @import("std");
const core = @import("zonvie_core");
const helpers = @import("render_pipeline_helpers.zig");

test "retry delay doubles and saturates" {
    try std.testing.expectEqual(@as(u32, 32), helpers.nextBackoffDelayMs(16, 2000));
    try std.testing.expectEqual(@as(u32, 2000), helpers.nextBackoffDelayMs(1024, 2000));
    try std.testing.expectEqual(@as(u32, 2000), helpers.nextBackoffDelayMs(2000, 2000));
    try std.testing.expectEqual(@as(u32, 2000), helpers.nextBackoffDelayMs(std.math.maxInt(u32), 2000));
}

test "device-loss recovery retries indefinitely with bounded backoff" {
    const expected = [_]u32{ 1000, 1000, 2000, 4000, 8000, 16_000, 30_000, 30_000 };
    for (expected, 0..) |delay_ms, failed_attempts| {
        try std.testing.expectEqual(
            delay_ms,
            helpers.deviceLostRetryDelayMs(@intCast(failed_attempts)),
        );
    }
    try std.testing.expectEqual(
        helpers.device_lost_retry_max_ms,
        helpers.deviceLostRetryDelayMs(std.math.maxInt(u32)),
    );
}

test "device-loss recovery warning is one-shot and does not stop retries" {
    try std.testing.expect(!helpers.shouldWarnDeviceLostRecovery(3, false));
    try std.testing.expect(helpers.shouldWarnDeviceLostRecovery(4, false));
    try std.testing.expect(!helpers.shouldWarnDeviceLostRecovery(5, true));
}

// Drives one copy click: reads until the lock is free at read `free_at`
// (0 = never), returning the number of reads made and whether one copied.
fn simulateCopyClick(free_at: u32) struct { reads: u32, copied: bool } {
    var attempts_left = helpers.copy_text_max_attempts;
    var reads: u32 = 0;
    while (true) {
        reads += 1;
        if (reads == free_at) return .{ .reads = reads, .copied = true };
        if (!helpers.copyTextRetryAfterBusy(&attempts_left)) return .{ .reads = reads, .copied = false };
    }
}

// Expected values are macOS copyDecoratedGridContent's: attemptsLeft: 5,
// `guard attemptsLeft > 1` before re-arming, asyncAfter(.now() + 0.02).
test "copy button retries a busy grid lock like macOS: 5 reads, 20 ms apart" {
    try std.testing.expectEqual(@as(u32, 20), helpers.copy_text_retry_interval_ms);

    const first = simulateCopyClick(1);
    try std.testing.expect(first.copied);
    try std.testing.expectEqual(@as(u32, 1), first.reads);

    // The lock frees on the second read: macOS copies, so must Windows.
    const second = simulateCopyClick(2);
    try std.testing.expect(second.copied);
    try std.testing.expectEqual(@as(u32, 2), second.reads);

    const last = simulateCopyClick(5);
    try std.testing.expect(last.copied);
    try std.testing.expectEqual(@as(u32, 5), last.reads);

    // A lock that frees only on a sixth read is past macOS's budget.
    const late = simulateCopyClick(6);
    try std.testing.expect(!late.copied);
    try std.testing.expectEqual(@as(u32, 5), late.reads);

    const never = simulateCopyClick(0);
    try std.testing.expect(!never.copied);
    try std.testing.expectEqual(@as(u32, 5), never.reads);
}

// Chrome delta (outer minus content) is 20x40 throughout: window_rc is 20 px
// wider and 40 px taller than the content area.
test "main window snap grows back to the desired size after a font shrink then regrow" {
    const outer_w: i32 = 1020;
    const outer_h: i32 = 1040;

    // Font shrinks from cell 9 to cell 11: content 1000 -> remainder trimmed
    // to 990 (1000/11=90*11=990). desired stays at the original 1000 (unset
    // -> bootstrap from live content on the first call).
    const shrink = helpers.snapMainWindowOuterSize(outer_w, outer_h, 1000, 1000, 0, 0, 11, 11).?;
    try std.testing.expectEqual(@as(u32, 990), shrink.snapped_content_w);
    try std.testing.expectEqual(@as(u32, 990), shrink.snapped_content_h);
    try std.testing.expectEqual(@as(i32, 1010), shrink.outer_w);
    try std.testing.expectEqual(@as(i32, 1030), shrink.outer_h);

    // Font returns to cell 9. If the desired size were the just-snapped 990
    // (the live-content bug), it would stay at 990 (990 % 9 == 0). Snapping
    // the ORIGINAL desired 1000 returns to 999, not 990.
    const regrow = helpers.snapMainWindowOuterSize(1010, 1030, 990, 990, 1000, 1000, 9, 9).?;
    try std.testing.expectEqual(@as(u32, 999), regrow.snapped_content_w);
    try std.testing.expectEqual(@as(u32, 999), regrow.snapped_content_h);
}

test "main window snap is a no-op once the window already holds the snapped size" {
    // content already a multiple of the cell on both axes.
    try std.testing.expect(helpers.snapMainWindowOuterSize(1000, 1000, 990, 990, 990, 990, 11, 11) == null);
}

test "main window snap bails out on a degenerate cell size or sub-cell content" {
    try std.testing.expect(helpers.snapMainWindowOuterSize(1000, 1000, 500, 500, 0, 0, 0, 11) == null);
    try std.testing.expect(helpers.snapMainWindowOuterSize(1000, 1000, 500, 500, 0, 0, 11, 0) == null);
    try std.testing.expect(helpers.snapMainWindowOuterSize(1000, 1000, 5, 500, 0, 0, 11, 11) == null);
}

// The row scissor must end where d3d11_renderer.drawEx's viewport ends:
// viewport_x = content_x_offset, viewport_w = base - x_offset - sidebar_right,
// base = content_width orelse the renderer (client) width.
test "main paint row scissor right edge is the drawEx viewport's right edge" {
    const Case = struct { cw: ?u32, client_w: u32, x_off: u32, side_r: u32, right: i32 };
    const cases = [_]Case{
        .{ .cw = null, .client_w = 1000, .x_off = 0, .side_r = 0, .right = 1000 },
        // "always" scrollbar (12 px strip) only.
        .{ .cw = 988, .client_w = 1000, .x_off = 0, .side_r = 0, .right = 988 },
        // Left sidebar + "always" scrollbar: the sidebar is not counted twice.
        .{ .cw = 988, .client_w = 1000, .x_off = 200, .side_r = 0, .right = 988 },
        // Right sidebar without a scrollbar ends the viewport at its left edge.
        .{ .cw = null, .client_w = 1000, .x_off = 0, .side_r = 150, .right = 850 },
        .{ .cw = 988, .client_w = 1000, .x_off = 0, .side_r = 150, .right = 838 },
    };
    for (cases) |k| {
        try std.testing.expectEqual(k.right, helpers.mainContentRightPx(k.cw, k.client_w, k.x_off, k.side_r));
        try std.testing.expectEqual(
            k.right,
            @as(i32, @intCast(k.x_off + helpers.contentViewportWidthPx(k.cw orelse k.client_w, k.x_off, k.side_r))),
        );
    }
}

test "GPU buffer growth is geometric and bounded" {
    const max_bytes: usize = 64 * 1024 * 1024;
    try std.testing.expectEqual(@as(usize, 4096), helpers.geometricBufferCapacity(0, 1, max_bytes).?);
    try std.testing.expectEqual(@as(usize, 4096), helpers.geometricBufferCapacity(4096, 4096, max_bytes).?);
    try std.testing.expectEqual(@as(usize, 8192), helpers.geometricBufferCapacity(4096, 4097, max_bytes).?);
    try std.testing.expectEqual(max_bytes, helpers.geometricBufferCapacity(max_bytes / 2, max_bytes, max_bytes).?);
    try std.testing.expect(helpers.geometricBufferCapacity(max_bytes, max_bytes + 1, max_bytes) == null);

    var capacity: usize = 0;
    var growth_count: usize = 0;
    for (1..100_001) |need_bytes| {
        const next = helpers.geometricBufferCapacity(capacity, need_bytes, max_bytes).?;
        if (next != capacity) growth_count += 1;
        capacity = next;
    }
    try std.testing.expect(growth_count <= 6);
}

test "RowVB physical budget charges replacement peak across surfaces" {
    const mib: usize = 1024 * 1024;
    try std.testing.expect(helpers.rowVBPhysicalGrowthFits(
        400 * mib,
        0,
        120 * mib,
        64 * mib,
        helpers.row_vb_surface_budget_bytes,
        helpers.row_vb_process_budget_bytes,
    ));
    try std.testing.expect(!helpers.rowVBPhysicalGrowthFits(
        480 * mib,
        0,
        120 * mib,
        64 * mib,
        helpers.row_vb_surface_budget_bytes,
        helpers.row_vb_process_budget_bytes,
    ));
    try std.testing.expect(!helpers.rowVBPhysicalGrowthFits(
        200 * mib,
        0,
        224 * mib,
        64 * mib,
        helpers.row_vb_surface_budget_bytes,
        helpers.row_vb_process_budget_bytes,
    ));
    try std.testing.expect(!helpers.rowVBPhysicalGrowthFits(
        400 * mib,
        64 * mib,
        120 * mib,
        64 * mib,
        helpers.row_vb_surface_budget_bytes,
        helpers.row_vb_process_budget_bytes,
    ));
}

test "RowVB physical budget reservation commits rolls back and releases" {
    const mib: usize = 1024 * 1024;
    var budget = helpers.RowVBPhysicalBudget{};
    var main_surface_bytes: usize = 0;
    var external_surface_bytes: usize = 0;
    const third_surface_bytes: usize = 0;

    var initial = try budget.reserveGrowth(main_surface_bytes, 0, 128 * mib);
    try std.testing.expectEqual(@as(usize, 128 * mib), budget.reserved_bytes);
    budget.commit(&main_surface_bytes, &initial);
    try std.testing.expectEqual(@as(usize, 128 * mib), budget.retained_bytes);
    try std.testing.expectEqual(@as(usize, 128 * mib), main_surface_bytes);

    var external = try budget.reserveGrowth(external_surface_bytes, 0, 256 * mib);
    budget.commit(&external_surface_bytes, &external);
    try std.testing.expectEqual(@as(usize, 384 * mib), budget.retained_bytes);

    try std.testing.expectError(
        error.RowVBPhysicalBudgetExceeded,
        budget.reserveGrowth(third_surface_bytes, 0, 129 * mib),
    );
    try std.testing.expectEqual(@as(usize, 0), budget.reserved_bytes);

    var replacement = try budget.reserveGrowth(main_surface_bytes, 64 * mib, 128 * mib);
    budget.cancel(&replacement);
    try std.testing.expectEqual(@as(usize, 384 * mib), budget.retained_bytes);
    try std.testing.expectEqual(@as(usize, 0), budget.reserved_bytes);

    replacement = try budget.reserveGrowth(main_surface_bytes, 64 * mib, 128 * mib);
    budget.commit(&main_surface_bytes, &replacement);
    try std.testing.expectEqual(@as(usize, 448 * mib), budget.retained_bytes);
    try std.testing.expectEqual(@as(usize, 192 * mib), main_surface_bytes);

    budget.release(&main_surface_bytes, 192 * mib);
    budget.release(&external_surface_bytes, 256 * mib);
    try std.testing.expectEqual(@as(usize, 0), budget.retained_bytes);
    try std.testing.expectEqual(@as(usize, 0), main_surface_bytes);
}

test "scrollbar underlay failure clears validity and retries the same geometry" {
    var state = helpers.ScrollbarUnderlayState{};
    try std.testing.expect(state.geometryChanged(12, 480));

    state.captured(12, 480);
    try std.testing.expect(state.valid);
    try std.testing.expect(!state.geometryChanged(12, 480));

    state.resourceFailed();
    try std.testing.expect(!state.valid);
    try std.testing.expect(state.geometryChanged(12, 480));

    state.captured(12, 480);
    state.restored();
    try std.testing.expect(!state.valid);
    try std.testing.expect(!state.geometryChanged(12, 480));
}

test "resize and deferred retry service pin App lifetime" {
    try std.testing.expect(!(helpers.ActiveOperationFlags{}).any());
    try std.testing.expect((helpers.ActiveOperationFlags{ .main_resize = true }).any());
    try std.testing.expect((helpers.ActiveOperationFlags{ .main_dpi_change = true }).any());
    try std.testing.expect((helpers.ActiveOperationFlags{ .deferred_service = true }).any());
    try std.testing.expect((helpers.ActiveOperationFlags{ .paint = true }).any());
}

test "flush retry epochs preserve a failure after success" {
    try std.testing.expect(helpers.retryEpochPending(1, 0));
    try std.testing.expect(helpers.retryEpochWasCovered(1, 1));
    try std.testing.expect(!helpers.retryEpochPending(1, 1));
    // A later failure is not erased by the preceding success and must receive
    // a newly-based deadline.
    try std.testing.expect(helpers.retryEpochPending(2, 1));
    try std.testing.expect(!helpers.retryEpochWasCovered(2, 1));
    try std.testing.expect(helpers.retryEpochNeedsArm(2, 1, 1));
    try std.testing.expect(!helpers.retryEpochNeedsArm(1, 0, 1));

    // Model the old lost-wake interleaving: the UI observed epoch 1, then a
    // producer published epoch 2 before the UI completed its old-success
    // path. Pending state comes only from epochs, so no UI-side flag clear can
    // erase epoch 2.
    var failure_epoch = std.atomic.Value(u64).init(1);
    const stale_ui_snapshot = failure_epoch.load(.acquire);
    try std.testing.expectEqual(@as(u64, 1), stale_ui_snapshot);
    _ = failure_epoch.fetchAdd(1, .acq_rel);
    try std.testing.expect(helpers.retryEpochNeedsArm(failure_epoch.load(.acquire), 1, 1));
}

test "paint retry exponentially backs off and suppresses duplicate generations" {
    var retry = helpers.PaintRetryState{};
    const first = retry.fail().?;
    try std.testing.expectEqual(@as(u32, 16), first.delay_ms);
    try std.testing.expect(retry.fail() == null);
    try std.testing.expect(retry.timerFired(first.generation));
    const second = retry.fail().?;
    try std.testing.expectEqual(@as(u32, 32), second.delay_ms);
    try std.testing.expect(retry.timerFired(second.generation));

    var delay: u32 = 0;
    for (0..16) |_| {
        const ticket = retry.fail().?;
        delay = ticket.delay_ms;
        try std.testing.expect(retry.timerFired(ticket.generation));
    }
    try std.testing.expectEqual(helpers.PaintRetryState.max_delay_ms, delay);
    try std.testing.expect(!retry.succeeded());
    try std.testing.expectEqual(@as(u32, 16), retry.fail().?.delay_ms);
}

test "paint retry remains bounded when every timer mechanism fails" {
    var retry = helpers.PaintRetryState{};
    _ = retry.fail();
    try std.testing.expect(!retry.shouldInvalidateAfterRelease(true));
    // The scheduling site owns exactly one fallback invalidation. The paint
    // release path must not duplicate it.
    try std.testing.expect(retry.timerArmFailed(retry.generation));
    try std.testing.expect(!retry.shouldInvalidateAfterRelease(true));
    const second = retry.fail().?;
    try std.testing.expectEqual(@as(u32, 32), second.delay_ms);
    // Total delayed-timer failure does not turn the one-shot fallback into an
    // immediate WM_PAINT loop. Pending paint remains for a natural wake.
    try std.testing.expect(!retry.timerArmFailed(second.generation));
    try std.testing.expect(!retry.shouldInvalidateAfterRelease(true));
}

test "armed paint retry is not bypassed by paint release" {
    var retry = helpers.PaintRetryState{};
    _ = retry.fail();
    try std.testing.expect(!retry.shouldInvalidateAfterRelease(true));
    try std.testing.expect(retry.timerFired(retry.generation));
    try std.testing.expect(retry.shouldInvalidateAfterRelease(true));
    try std.testing.expect(!retry.shouldInvalidateAfterRelease(false));
}

test "stale paint retry callback cannot consume a newer generation" {
    var retry = helpers.PaintRetryState{};
    const old = retry.fail().?;
    try std.testing.expect(retry.succeeded());

    const current = retry.fail().?;
    try std.testing.expect(old.generation != current.generation);
    try std.testing.expect(!retry.timerFired(old.generation));
    try std.testing.expect(retry.timer_armed);
    try std.testing.expect(retry.timerFired(current.generation));
}

test "natural paint releases an armed retry after message delivery failure" {
    var retry = helpers.PaintRetryState{};
    const failed_delivery = retry.fail().?;
    retry.paintStarted();
    try std.testing.expect(!retry.timer_armed);

    const current = retry.fail().?;
    try std.testing.expect(!retry.timerFired(failed_delivery.generation));
    try std.testing.expect(retry.timer_armed);
    try std.testing.expect(retry.timerFired(current.generation));
}

test "atlas upload policy collapses to a full upload by dirty area" {
    const AtlasRect = struct { left: u32, top: u32, right: u32, bottom: u32 };
    const small = [_]AtlasRect{
        .{ .left = 0, .top = 0, .right = 8, .bottom = 8 },
        .{ .left = 16, .top = 16, .right = 24, .bottom = 24 },
    };
    try std.testing.expect(!helpers.shouldUseFullAtlasUpload(&small, 64, 64));

    const large = [_]AtlasRect{.{ .left = 0, .top = 0, .right = 32, .bottom = 32 }};
    try std.testing.expect(helpers.shouldUseFullAtlasUpload(&large, 64, 64));
}

test "atlas upload bands merge one shelf and keep distant shelves apart" {
    const AtlasRect = struct { left: u32, top: u32, right: u32, bottom: u32 };
    var out: [helpers.atlas_upload_band_capacity]AtlasRect = undefined;

    // Glyphs side by side in one shelf, one taller, and one far below.
    const rects = [_]AtlasRect{
        .{ .left = 0, .top = 100, .right = 30, .bottom = 120 },
        .{ .left = 31, .top = 100, .right = 61, .bottom = 134 },
        .{ .left = 500, .top = 3800, .right = 530, .bottom = 3834 },
        .{ .left = 9, .top = 9, .right = 9, .bottom = 20 }, // empty, dropped
    };
    const bands = helpers.coalesceAtlasUploadBands(AtlasRect, &rects, &out);
    try std.testing.expectEqual(@as(usize, 2), bands.len);
    try std.testing.expectEqual(AtlasRect{ .left = 0, .top = 100, .right = 61, .bottom = 134 }, bands[0]);
    try std.testing.expectEqual(AtlasRect{ .left = 500, .top = 3800, .right = 530, .bottom = 3834 }, bands[1]);
    // Distant shelves cost their own rows, not the rows between them.
    try std.testing.expect(!helpers.shouldUseFullAtlasUpload(bands, 4096, 4096));

    // Adjacent shelves share no row and stay two bands.
    const touching = [_]AtlasRect{
        .{ .left = 0, .top = 0, .right = 10, .bottom = 10 },
        .{ .left = 0, .top = 10, .right = 10, .bottom = 20 },
    };
    try std.testing.expectEqual(@as(usize, 2), helpers.coalesceAtlasUploadBands(AtlasRect, &touching, &out).len);
}

test "atlas upload bands past capacity merge into the nearest band" {
    const AtlasRect = struct { left: u32, top: u32, right: u32, bottom: u32 };
    var rects: [helpers.atlas_upload_band_capacity + 1]AtlasRect = undefined;
    for (rects[0..helpers.atlas_upload_band_capacity], 0..) |*r, i| {
        const y: u32 = @intCast(i * 100);
        r.* = .{ .left = 0, .top = y, .right = 10, .bottom = y + 10 };
    }
    rects[helpers.atlas_upload_band_capacity] = .{ .left = 50, .top = 3015, .right = 60, .bottom = 3025 };

    var out: [helpers.atlas_upload_band_capacity]AtlasRect = undefined;
    const bands = helpers.coalesceAtlasUploadBands(AtlasRect, &rects, &out);
    try std.testing.expectEqual(helpers.atlas_upload_band_capacity, bands.len);
    try std.testing.expectEqual(AtlasRect{ .left = 0, .top = 3000, .right = 60, .bottom = 3025 }, bands[30]);
}

test "consumed atlas upload rects are released without moving the head sequence" {
    // The queue only shrank on an atlas reset, which shelf reclamation keeps
    // from happening, so it grew by one rect per glyph for the whole session.
    var list: std.ArrayListUnmanaged(u32) = .empty;
    defer list.deinit(std.testing.allocator);
    try list.appendSlice(std.testing.allocator, &.{ 10, 11, 12, 13 });
    var base: u64 = 100;

    helpers.releaseConsumedAtlasUploads(u32, &list, &base, 102);
    try std.testing.expectEqual(@as(u64, 102), base);
    try std.testing.expectEqualSlices(u32, &.{ 12, 13 }, list.items);

    // A cursor at or behind the base releases nothing.
    helpers.releaseConsumedAtlasUploads(u32, &list, &base, 101);
    try std.testing.expectEqual(@as(u64, 102), base);
    try std.testing.expectEqualSlices(u32, &.{ 12, 13 }, list.items);

    const capacity = list.capacity;
    helpers.releaseConsumedAtlasUploads(u32, &list, &base, 104);
    try std.testing.expectEqual(@as(u64, 104), base);
    try std.testing.expectEqual(@as(usize, 0), list.items.len);
    try std.testing.expectEqual(capacity, list.capacity);
    // base + len, the head a consumer resumes from, never moves backwards.
    try std.testing.expectEqual(@as(u64, 104), base + list.items.len);
}

const Rect = struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
};

fn checkSparseRowSyncStorageAllocationFailure(alloc: std.mem.Allocator) !void {
    var storage: helpers.SparseRowSyncStorage = .{};
    defer storage.deinit(alloc);

    storage.prepare(alloc, 65) catch |err| {
        try std.testing.expect(!storage.isReady(65));
        return err;
    };
    try std.testing.expect(storage.isReady(65));
}

test "sparse row sync storage reports every partial allocation failure as unready" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkSparseRowSyncStorageAllocationFailure,
        .{},
    );
}

test "sparse row sync storage recovers on the same object after every partial failure" {
    const row_count = 65;
    const allocation_count = count: {
        var probe = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const alloc = probe.allocator();
        var storage: helpers.SparseRowSyncStorage = .{};
        defer storage.deinit(alloc);
        try storage.prepare(alloc, row_count);
        break :count probe.alloc_index;
    };

    for (0..allocation_count) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
            .fail_index = fail_index,
        });
        const alloc = failing.allocator();
        var storage: helpers.SparseRowSyncStorage = .{};
        defer storage.deinit(alloc);

        try std.testing.expectError(error.OutOfMemory, storage.prepare(alloc, row_count));
        try std.testing.expect(!storage.isReady(row_count));
        for (storage.row_sync_full) |needs_full| try std.testing.expect(needs_full);

        // The production retry reuses the same partially-grown storage and
        // allocator. Disable the one injected failure and require every
        // remaining allocation plus row registration to complete.
        failing.fail_index = std.math.maxInt(usize);
        try storage.prepare(alloc, row_count);
        try std.testing.expect(storage.isReady(row_count));
        for (0..row_count) |row| {
            storage.flush_mapping_rows.appendAssumeCapacity(@intCast(row));
            storage.flush_mapping_dirty.set(row);
            storage.flush_dirty_rows.appendAssumeCapacity(@intCast(row));
            storage.flush_dirty.set(row);
        }
        try std.testing.expectEqual(row_count, storage.flush_mapping_rows.items.len);
        try std.testing.expectEqual(row_count, storage.flush_dirty_rows.items.len);
    }
}

test "sparse row sync storage recovers after only flush dirty was grown" {
    var storage: helpers.SparseRowSyncStorage = .{};
    defer storage.deinit(std.testing.allocator);

    const row_count = 65;
    try storage.flush_dirty.resize(std.testing.allocator, row_count, false);

    var no_memory: [0]u8 = .{};
    var fba = std.heap.FixedBufferAllocator.init(&no_memory);
    try std.testing.expectError(error.OutOfMemory, storage.prepare(fba.allocator(), row_count));
    try std.testing.expectEqual(row_count, storage.flush_dirty.bit_length);
    try std.testing.expect(!storage.isReady(row_count));

    try storage.prepare(std.testing.allocator, row_count);
    try std.testing.expect(storage.isReady(row_count));
}

test "sparse row sync storage keeps high-water sparse bitsets and stale rows on shrink" {
    var storage: helpers.SparseRowSyncStorage = .{};
    defer storage.deinit(std.testing.allocator);

    try storage.prepare(std.testing.allocator, 128);
    storage.row_sync_stale[0].set(100);
    storage.row_sync_rows[0].appendAssumeCapacity(100);

    try storage.prepare(std.testing.allocator, 32);
    try std.testing.expectEqual(@as(usize, 128), storage.prepared_rows);
    try std.testing.expectEqual(@as(usize, 32), storage.flush_dirty.bit_length);
    try std.testing.expectEqual(@as(usize, 128), storage.flush_mapping_dirty.bit_length);
    for (0..helpers.SparseRowSyncStorage.set_count) |i| {
        try std.testing.expectEqual(@as(usize, 128), storage.row_sync_stale[i].bit_length);
    }
    try std.testing.expect(storage.row_sync_stale[0].isSet(100));
    try std.testing.expectEqualSlices(u32, &.{100}, storage.row_sync_rows[0].items);
}

test "sparse row sync storage keeps registration allocation-free across shrink and grow" {
    var storage: helpers.SparseRowSyncStorage = .{};
    defer storage.deinit(std.testing.allocator);

    const high_rows = 128;
    const low_rows = 32;
    try storage.prepare(std.testing.allocator, high_rows);
    const high_capacity = storage.flush_dirty_rows.capacity;
    for (0..high_rows) |row| try std.testing.expect(storage.markFlushDirtyRow(row));
    try std.testing.expectEqual(high_rows, storage.flush_dirty_rows.items.len);

    try storage.prepare(std.testing.allocator, low_rows);
    try std.testing.expectEqual(low_rows, storage.flush_dirty_rows.items.len);
    for (storage.flush_dirty_rows.items) |row| try std.testing.expect(row < low_rows);

    try storage.prepare(std.testing.allocator, high_rows);
    for (0..high_rows) |row| try std.testing.expect(storage.markFlushDirtyRow(row));
    try std.testing.expectEqual(high_rows, storage.flush_dirty_rows.items.len);
    try std.testing.expectEqual(high_capacity, storage.flush_dirty_rows.capacity);
}

test "sparse row sync deduplicates rows and catches up across three rotations" {
    const Model = helpers.SparseRowSyncModel(8);
    var model = Model{};

    const first = model.begin().?;
    model.maps[first][3] = 11;
    model.commit(first, &.{ 3, 3 }, false);
    const second = model.begin().?;
    try std.testing.expectEqual(@as(u16, 11), model.maps[second][3]);
    model.maps[second][5] = 22;
    model.commit(second, &.{5}, false);
    const third = model.begin().?;
    try std.testing.expectEqual(@as(u16, 11), model.maps[third][3]);
    try std.testing.expectEqual(@as(u16, 22), model.maps[third][5]);
}

test "sparse row sync accumulates while reader holds a set" {
    const Model = helpers.SparseRowSyncModel(8);
    var model = Model{};
    model.reader[0] = true;

    const first = model.begin().?;
    model.maps[first][1] = 7;
    model.commit(first, &.{1}, false);
    const second = model.begin().?;
    model.maps[second][6] = 9;
    model.commit(second, &.{6}, false);

    try std.testing.expect(model.stale[0].isSet(1));
    try std.testing.expect(model.stale[0].isSet(6));
    model.reader[0] = false;
    const clean_spare: u8 = @intCast(3 - model.committed);
    model.reader[clean_spare] = true;
    const caught_up = model.begin().?;
    try std.testing.expectEqual(@as(u8, 0), caught_up);
    try std.testing.expectEqual(@as(u16, 7), model.maps[0][1]);
    try std.testing.expectEqual(@as(u16, 9), model.maps[0][6]);
}

test "sparse row sync abort and structural barrier force complete catch-up" {
    const Model = helpers.SparseRowSyncModel(8);
    var model = Model{};

    const aborted = model.begin().?;
    model.maps[aborted][2] = 99;
    model.abort(aborted);
    try std.testing.expect(model.full[aborted]);
    const other_spare: u8 = if (aborted == 1) 2 else 1;
    model.reader[other_spare] = true;
    const retry = model.begin().?;
    try std.testing.expectEqual(aborted, retry);
    try std.testing.expectEqual(@as(u16, 0), model.maps[retry][2]);

    model.maps[retry][4] = 42;
    model.commit(retry, &.{4}, true);
    for (0..3) |i| {
        if (i != retry and i != other_spare) try std.testing.expectEqual(@as(u16, 42), model.maps[i][4]);
    }
    try std.testing.expect(model.full[other_spare]);
    const clean_spare: u8 = @intCast(3 - retry - other_spare);
    model.reader[clean_spare] = true;
    model.reader[other_spare] = false;
    const barrier_catch_up = model.begin().?;
    try std.testing.expectEqual(other_spare, barrier_catch_up);
    try std.testing.expectEqual(@as(u16, 42), model.maps[barrier_catch_up][4]);
}

test "atlas reset admission never waits for an active paint" {
    var reset_active = std.atomic.Value(bool).init(false);
    var paint_active = std.atomic.Value(bool).init(false);
    var shutting_down = std.atomic.Value(bool).init(false);

    try std.testing.expect(helpers.tryBeginAtlasPaint(&reset_active, &paint_active));
    try std.testing.expectEqual(
        helpers.AtlasResetAdmission.busy,
        helpers.tryBeginAtlasReset(&reset_active, &paint_active, &shutting_down),
    );
    try std.testing.expect(!reset_active.load(.acquire));

    helpers.endAtlasPaint(&paint_active);
    try std.testing.expectEqual(
        helpers.AtlasResetAdmission.acquired,
        helpers.tryBeginAtlasReset(&reset_active, &paint_active, &shutting_down),
    );
    try std.testing.expect(reset_active.load(.acquire));
    try std.testing.expect(!helpers.tryBeginAtlasPaint(&reset_active, &paint_active));
}

test "atlas reset admission refuses shutdown" {
    var reset_active = std.atomic.Value(bool).init(false);
    var paint_active = std.atomic.Value(bool).init(false);
    var shutting_down = std.atomic.Value(bool).init(true);

    try std.testing.expectEqual(
        helpers.AtlasResetAdmission.shutting_down,
        helpers.tryBeginAtlasReset(&reset_active, &paint_active, &shutting_down),
    );
    try std.testing.expect(!reset_active.load(.acquire));
}

test "sorted row merge deduplicates an overlapping contiguous range" {
    var rows: std.ArrayListUnmanaged(u32) = .empty;
    defer rows.deinit(std.testing.allocator);
    var scratch: std.ArrayListUnmanaged(u32) = .empty;
    defer scratch.deinit(std.testing.allocator);
    try rows.appendSlice(std.testing.allocator, &.{ 1, 3, 4, 8 });

    try std.testing.expect(helpers.mergeSortedRowsWithRange(
        std.testing.allocator,
        &rows,
        &scratch,
        2,
        7,
    ));
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3, 4, 5, 6, 8 }, rows.items);
}

test "sorted row merge handles disjoint ranges on either side" {
    var rows: std.ArrayListUnmanaged(u32) = .empty;
    defer rows.deinit(std.testing.allocator);
    var scratch: std.ArrayListUnmanaged(u32) = .empty;
    defer scratch.deinit(std.testing.allocator);
    try rows.appendSlice(std.testing.allocator, &.{ 4, 5 });

    try std.testing.expect(helpers.mergeSortedRowsWithRange(std.testing.allocator, &rows, &scratch, 0, 2));
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 4, 5 }, rows.items);
    try std.testing.expect(helpers.mergeSortedRowsWithRange(std.testing.allocator, &rows, &scratch, 7, 9));
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 4, 5, 7, 8 }, rows.items);
}

test "sorted row merge leaves input intact on allocation failure" {
    var rows: std.ArrayListUnmanaged(u32) = .empty;
    defer rows.deinit(std.testing.allocator);
    try rows.appendSlice(std.testing.allocator, &.{ 1, 3 });
    var scratch: std.ArrayListUnmanaged(u32) = .empty;
    var no_memory: [0]u8 = .{};
    var fba = std.heap.FixedBufferAllocator.init(&no_memory);

    try std.testing.expect(!helpers.mergeSortedRowsWithRange(fba.allocator(), &rows, &scratch, 0, 5));
    try std.testing.expectEqualSlices(u32, &.{ 1, 3 }, rows.items);
}

test "present rect capacity covers a redraw set the row pass grows to every surface row" {
    // The main driver's case from WIN2 #1: one dirty row, then the scroll
    // shift and layer reach merge the whole surface in. Every rect the paint
    // adds afterwards must fit without a heap grow.
    var rows: std.ArrayListUnmanaged(u32) = .empty;
    defer rows.deinit(std.testing.allocator);
    var scratch: std.ArrayListUnmanaged(u32) = .empty;
    defer scratch.deinit(std.testing.allocator);
    const total_rows: u32 = 40;
    // Only eight rows have vertices yet, so the dirty set is bounded by 8,
    // while the pass can still merge rows up to the surface's 40.
    const max_valid_row: u32 = 8;
    try rows.append(std.testing.allocator, 7);
    const layers: usize = 2;
    const fixed: usize = 8;
    const capacity = helpers.presentRectCapacity(max_valid_row, total_rows, layers, fixed);

    try std.testing.expect(helpers.mergeSortedRowsWithRange(std.testing.allocator, &rows, &scratch, 0, total_rows));
    try std.testing.expect(rows.items.len + layers + fixed <= capacity);
    // One slot per row of the final set is the whole reason for the reserve.
    try std.testing.expect(capacity >= total_rows + layers + fixed);
}

test "present rect capacity keeps a redraw set that starts past the surface's row count" {
    // The main driver enumerates dirty rows below max_valid_row, which can
    // exceed the effective row count the pass merges up to. Both bounds
    // have to fit.
    var rows: std.ArrayListUnmanaged(u32) = .empty;
    defer rows.deinit(std.testing.allocator);
    var scratch: std.ArrayListUnmanaged(u32) = .empty;
    defer scratch.deinit(std.testing.allocator);
    const max_valid_row: u32 = 50;
    const total_rows: u32 = 40;
    try rows.appendSlice(std.testing.allocator, &.{ 45, 46, 49 });
    const capacity = helpers.presentRectCapacity(max_valid_row, total_rows, 0, 0);

    try std.testing.expect(helpers.mergeSortedRowsWithRange(std.testing.allocator, &rows, &scratch, 0, total_rows));
    try std.testing.expect(rows.items.len <= capacity);
    // Not a blank cheque: it reserves the larger bound, not their sum.
    try std.testing.expectEqual(@as(usize, 50), capacity);
}

test "present rect capacity is the same rule for both drivers" {
    // An external surface's enumeration bound is its row count, so its
    // capacity is rows + layers + its five singletons — what its driver
    // reserved before the rule was shared.
    try std.testing.expectEqual(@as(usize, 24 + 1 + 5), helpers.presentRectCapacity(24, 24, 1, 5));
    try std.testing.expectEqual(@as(usize, 0 + 3), helpers.presentRectCapacity(0, 0, 0, 3));
}

test "a decorated surface's forced-full frame presents in full even with no damage rects" {
    // Decorated external surfaces (cmdline, msg, popupmenu) clear and repaint
    // everything and keep no damage list. The shared gate must not read the
    // empty list as "nothing changed".
    for ([_]bool{ false, true }) |shader| {
        const gate = helpers.presentGate(.{
            .layout_ok = true,
            .metrics_ok = true,
            .force_full_rows = true,
            .preserve_back = false,
            .rows = 0,
            .rows_to_draw = 0,
            .skipped_empty = 0,
            .custom_shader = shader,
            .present_rects = 0,
        });
        try std.testing.expectEqual(helpers.PresentVerdict.present, gate.verdict);
        try std.testing.expect(gate.full);
    }
}

test "single sorted row insertion reports OOM without consuming scroll damage" {
    var storage: [2 * @sizeOf(u32)]u8 align(@alignOf(u32)) = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&storage);
    var rows: std.ArrayListUnmanaged(u32) = .empty;
    defer rows.deinit(fba.allocator());
    try rows.ensureTotalCapacityPrecise(fba.allocator(), 2);
    rows.appendSliceAssumeCapacity(&.{ 1, 3 });

    try std.testing.expect(!helpers.insertSortedRow(fba.allocator(), &rows, 2));
    try std.testing.expectEqualSlices(u32, &.{ 1, 3 }, rows.items);

    var success_rows: std.ArrayListUnmanaged(u32) = .empty;
    defer success_rows.deinit(std.testing.allocator);
    try success_rows.appendSlice(std.testing.allocator, &.{ 1, 3 });
    try std.testing.expect(helpers.insertSortedRow(std.testing.allocator, &success_rows, 2));
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, success_rows.items);
    try std.testing.expect(helpers.insertSortedRow(std.testing.allocator, &success_rows, 2));
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, success_rows.items);
}

test "a surface owes a full atlas upload whenever the generation moved" {
    var ledger: helpers.AtlasUploadLedger = .{};
    // Never uploaded: owes one whatever the generation is, zero included.
    try std.testing.expect(ledger.needsFull(0));
    ledger.fullUploaded(0);
    try std.testing.expect(!ledger.needsFull(0));
    try std.testing.expect(ledger.needsFull(1));
    // A failure owes one even at the generation it last uploaded.
    ledger.fullUploaded(7);
    ledger.forceFull();
    try std.testing.expect(ledger.needsFull(7));
    // The generation wraps; a ledger that compared with `<` stopped asking.
    ledger.fullUploaded(std.math.maxInt(u64));
    try std.testing.expect(ledger.needsFull(0));
}

test "an atlas upload owes a full paint only when no root row was redrawn" {
    try std.testing.expect(helpers.atlasUploadOwesFullPaint(true, false));
    try std.testing.expect(!helpers.atlasUploadOwesFullPaint(true, true));
    try std.testing.expect(!helpers.atlasUploadOwesFullPaint(false, false));
    try std.testing.expect(!helpers.atlasUploadOwesFullPaint(false, true));
}

test "cursor erase rows are claimed only for a root cursor and only in range" {
    var rows: std.ArrayListUnmanaged(u32) = .empty;
    defer rows.deinit(std.testing.allocator);
    try rows.append(std.testing.allocator, 5);

    // A layer's cursor claims nothing from the root.
    try std.testing.expect(helpers.insertCursorEraseRows(std.testing.allocator, &rows, .{ 1, 2 }, 10, false));
    try std.testing.expectEqualSlices(u32, &.{5}, rows.items);

    // A root cursor claims where it was and where it lands, in order, and a
    // row past the limit or absent is skipped.
    try std.testing.expect(helpers.insertCursorEraseRows(std.testing.allocator, &rows, .{ 7, null }, 10, true));
    try std.testing.expect(helpers.insertCursorEraseRows(std.testing.allocator, &rows, .{ 2, 10 }, 10, true));
    try std.testing.expectEqualSlices(u32, &.{ 2, 5, 7 }, rows.items);
}

test "a paint's row list is strictly ascending and below its limit" {
    try std.testing.expect(helpers.rowsSortedUnique(&.{}, null));
    try std.testing.expect(helpers.rowsSortedUnique(&.{}, 0));
    try std.testing.expect(helpers.rowsSortedUnique(&.{ 0, 3, 9 }, 10));
    try std.testing.expect(helpers.rowsSortedUnique(&.{ 0, 3, 9 }, null));
    // A duplicate is a double draw; out of order breaks span building.
    try std.testing.expect(!helpers.rowsSortedUnique(&.{ 2, 2 }, null));
    try std.testing.expect(!helpers.rowsSortedUnique(&.{ 3, 1 }, null));
    // The limit is exclusive.
    try std.testing.expect(!helpers.rowsSortedUnique(&.{ 0, 10 }, 10));
    try std.testing.expect(!helpers.rowsSortedUnique(&.{10}, 10));
}

test "a cursor erase row that cannot be claimed fails the paint" {
    // A dropped row would leave the previous cursor baked into the back
    // texture, so allocation failure must reach the caller.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var rows: std.ArrayListUnmanaged(u32) = .empty;
    defer rows.deinit(failing.allocator());

    try std.testing.expect(!helpers.insertCursorEraseRows(failing.allocator(), &rows, .{ 3, null }, 10, true));
    try std.testing.expectEqual(@as(usize, 0), rows.items.len);
    // Nothing to claim needs no memory.
    try std.testing.expect(helpers.insertCursorEraseRows(failing.allocator(), &rows, .{ 3, null }, 10, false));
}

test "cursor replacement dirties old and new rows" {
    var storage: [2]usize = undefined;
    try std.testing.expectEqualSlices(
        usize,
        &.{ 3, 8 },
        helpers.cursorDirtyRows(3, 8, 10, &storage),
    );
    try std.testing.expectEqualSlices(
        usize,
        &.{3},
        helpers.cursorDirtyRows(3, null, 10, &storage),
    );
    try std.testing.expectEqualSlices(
        usize,
        &.{3},
        helpers.cursorDirtyRows(3, 3, 10, &storage),
    );
    try std.testing.expectEqual(@as(usize, 0), helpers.cursorDirtyRows(12, null, 10, &storage).len);
}

test "slot backing retires once a layout shrink leaves it oversized" {
    // 80 columns of ordinary content, so the peak this layout produced is a
    // typical row: its own slots keep their backing, slack included.
    const peak: usize = 80 * 12;
    try std.testing.expect(!helpers.shouldRetireSlotBacking(0, peak));
    try std.testing.expect(!helpers.shouldRetireSlotBacking(peak, peak));
    try std.testing.expect(!helpers.shouldRetireSlotBacking(peak * 2, peak));
    try std.testing.expect(helpers.shouldRetireSlotBacking(peak * 2 + 1, peak));
    // A 340-column slot released after the shrink — what this exists to retire.
    try std.testing.expect(helpers.shouldRetireSlotBacking(340 * 12, peak));
}

test "a dense row keeps its backing across slot rotation" {
    // A row's vertex count has no per-cell bound: an unmerged background, a
    // two-quad block glyph and an underdouble already reach 30 verts/cell.
    // Measuring the layout rather than assuming 12/cell is what keeps this slot
    // off the retirement path -- were it retired, applySparseRowSync would
    // release it every flush and the next write would reallocate it.
    const dense_peak: usize = 200 * 30;
    try std.testing.expect(!helpers.shouldRetireSlotBacking(dense_peak, dense_peak));
    // Even the headroom an ArrayList grow left behind stays.
    try std.testing.expect(!helpers.shouldRetireSlotBacking(dense_peak * 2, dense_peak));
    // The same capacity would have been retired by a 12-verts/cell guess.
    try std.testing.expect(helpers.shouldRetireSlotBacking(dense_peak, 200 * 12));
}

test "slot backing is retained until the layout has produced a row" {
    // layout_peak_verts is 0 before the first write and after every width
    // change. Retiring then would free backing on nothing but a guess.
    try std.testing.expect(!helpers.shouldRetireSlotBacking(0, 0));
    try std.testing.expect(!helpers.shouldRetireSlotBacking(4096, 0));
    try std.testing.expect(!helpers.shouldRetireSlotBacking(std.math.maxInt(usize), 0));
}

test "paint policy keeps the previous frame only when nothing forces a redraw" {
    const quiet = helpers.PaintPolicyInputs{
        .force_full = false,
        .cursor_grid_changed = false,
        .glow_enabled = false,
        .opacity = 1.0,
        .back_tex_valid = true,
    };
    const p = helpers.paintPolicy(quiet);
    try std.testing.expect(!p.force_full_rows);
    try std.testing.expect(p.preserve_back);
}

test "paint policy forces a full redraw on each of its four terms" {
    const base = helpers.PaintPolicyInputs{
        .force_full = false,
        .cursor_grid_changed = false,
        .glow_enabled = false,
        .opacity = 1.0,
        .back_tex_valid = true,
    };
    var a = base;
    a.force_full = true;
    var b = base;
    b.cursor_grid_changed = true;
    var c2 = base;
    c2.glow_enabled = true;
    var d = base;
    d.opacity = 0.9;
    for ([_]helpers.PaintPolicyInputs{ a, b, c2, d }) |in| {
        const p = helpers.paintPolicy(in);
        try std.testing.expect(p.force_full_rows);
        // A forced full redraw never preserves the back buffer.
        try std.testing.expect(!p.preserve_back);
    }
}

/// Every external-driver gate input, built the way the driver builds it.
fn sweepExternalGate(comptime check: fn (helpers.PresentGateInputs, helpers.PresentGate) anyerror!void) !void {
    var bits: u32 = 0;
    while (bits < (1 << 7)) : (bits += 1) {
        const in = helpers.externalPresentGateInputs(
            bits & (1 << 0) != 0,
            bits & (1 << 1) != 0,
            bits & (1 << 6) != 0,
            bits & (1 << 2) != 0,
            bits & (1 << 3) != 0,
            bits & (1 << 4) != 0,
            if (bits & (1 << 5) != 0) 2 else 0,
        );
        try check(in, helpers.presentGate(in));
    }
}

test "external present gate: a stale layout or stale metrics refuses" {
    try sweepExternalGate(struct {
        fn f(in: helpers.PresentGateInputs, g: helpers.PresentGate) !void {
            if (in.frame_incomplete) return;
            const want_refuse = !in.layout_ok or !in.metrics_ok;
            try std.testing.expectEqual(want_refuse, g.verdict == .refuse);
        }
    }.f);
}

test "external present gate: a forced, overflowed or shader frame presents to every buffer" {
    try sweepExternalGate(struct {
        fn f(in: helpers.PresentGateInputs, g: helpers.PresentGate) !void {
            if (!in.layout_ok or !in.metrics_ok or in.frame_incomplete) return;
            const want_full = in.force_full_rows or in.present_rects_overflowed or in.custom_shader;
            try std.testing.expectEqual(want_full, g.full);
            if (want_full) try std.testing.expectEqual(helpers.PresentVerdict.present, g.verdict);
        }
    }.f);
}

test "external present gate: a partial frame presents its damage and skips when it has none" {
    try sweepExternalGate(struct {
        fn f(in: helpers.PresentGateInputs, g: helpers.PresentGate) !void {
            if (!in.layout_ok or !in.metrics_ok or in.frame_incomplete or g.full) return;
            const want: helpers.PresentVerdict = if (in.present_rects == 0) .skip else .present;
            try std.testing.expectEqual(want, g.verdict);
            // The external back_tex is never discarded by a present.
            try std.testing.expect(g.back_tex_valid);
        }
    }.f);
}

test "external back_tex with no valid frame refuses a partial present and presents a full one" {
    // A partial frame drawn over it must not reach the screen.
    const partial = helpers.externalPresentGateInputs(true, true, false, false, false, false, 2);
    try std.testing.expectEqual(helpers.PresentVerdict.refuse, helpers.presentGate(partial).verdict);
    // A full frame over it presents to every buffer.
    const full = helpers.presentGate(helpers.externalPresentGateInputs(true, true, false, true, false, false, 2));
    try std.testing.expectEqual(helpers.PresentVerdict.present, full.verdict);
    try std.testing.expect(full.full);
}

test "an incomplete frame never presents, with or without a seed" {
    var in = helpers.externalPresentGateInputs(true, true, true, true, false, false, 2);
    in.frame_incomplete = true;
    try std.testing.expectEqual(helpers.PresentVerdict.refuse, helpers.presentGate(in).verdict);
    in.seed = .{ .pending = false, .clear = true, .back_tex_valid = true, .rows_mismatch = false, .row_valid_count = 0 };
    try std.testing.expectEqual(helpers.PresentVerdict.refuse, helpers.presentGate(in).verdict);
}

test "both drivers' gate inputs refuse a stale layout even when everything else presents" {
    // External: the driver's own builder, with a forced full frame.
    const ext = helpers.externalPresentGateInputs(false, true, true, true, false, false, 2);
    try std.testing.expectEqual(helpers.PresentVerdict.refuse, helpers.presentGate(ext).verdict);
    // Main: a seed clear, which presents unconditionally once the inputs are
    // current, through the builder window.zig uses.
    var facts = mainSeedClearFacts();
    facts.layout_ok = false;
    try std.testing.expectEqual(helpers.PresentVerdict.refuse, helpers.presentGate(helpers.mainPresentGateInputs(facts)).verdict);
}

/// A main frame the gate presents: a seed clear on current inputs.
fn mainSeedClearFacts() helpers.MainPresentFacts {
    return .{
        .layout_ok = true,
        .metrics_ok = true,
        .frame_incomplete = false,
        .force_full_rows = true,
        .preserve_back = false,
        .rows = 4,
        .rows_to_draw = 4,
        .skipped_empty = 0,
        .custom_shader = false,
        .present_rects = 2,
        .present_rects_overflowed = false,
        .seed = .{ .pending = true, .clear = true, .back_tex_valid = true, .rows_mismatch = false, .row_valid_count = 4 },
    };
}

test "main gate inputs: the seed-clear baseline presents" {
    const g = helpers.presentGate(helpers.mainPresentGateInputs(mainSeedClearFacts()));
    try std.testing.expectEqual(helpers.PresentVerdict.present, g.verdict);
}

/// Every main-driver input combination, with its gate. The named properties
/// below must hold over this whole space.
fn sweepMainGate(comptime check: fn (helpers.PresentGateInputs, helpers.PresentGate) anyerror!void) !void {
    var bits: u32 = 0;
    while (bits < (1 << 12)) : (bits += 1) {
        for ([_]usize{ 0, 3, 4 }) |rows_to_draw| {
            for ([_]u32{ 0, 1 }) |skipped_empty| {
                for ([_]usize{ 0, 4 }) |rows| {
                    for ([_]usize{ 0, 4 }) |row_valid_count| {
                        const in = helpers.PresentGateInputs{
                            .layout_ok = bits & (1 << 0) != 0,
                            .metrics_ok = bits & (1 << 1) != 0,
                            .frame_incomplete = bits & (1 << 2) != 0,
                            .force_full_rows = bits & (1 << 3) != 0,
                            .preserve_back = bits & (1 << 4) != 0,
                            .custom_shader = bits & (1 << 5) != 0,
                            .present_rects_overflowed = bits & (1 << 6) != 0,
                            .present_rects = if (bits & (1 << 7) != 0) 2 else 0,
                            .rows = rows,
                            .rows_to_draw = rows_to_draw,
                            .skipped_empty = skipped_empty,
                            .empty_damage_presents_all = true,
                            .seed = .{
                                .pending = bits & (1 << 8) != 0,
                                .clear = bits & (1 << 9) != 0,
                                .back_tex_valid = bits & (1 << 10) != 0,
                                .rows_mismatch = bits & (1 << 11) != 0,
                                .row_valid_count = row_valid_count,
                            },
                        };
                        try check(in, helpers.presentGate(in));
                    }
                }
            }
        }
    }
}

fn drewEveryRow(in: helpers.PresentGateInputs) bool {
    return in.skipped_empty == 0 and in.rows_to_draw == in.rows;
}

test "present gate property: a stale layout, stale metrics or incomplete frame never presents" {
    try sweepMainGate(struct {
        fn f(in: helpers.PresentGateInputs, g: helpers.PresentGate) !void {
            if (!in.layout_ok or !in.metrics_ok or in.frame_incomplete)
                try std.testing.expectEqual(helpers.PresentVerdict.refuse, g.verdict);
        }
    }.f);
}

test "present gate property: a cleared back buffer presents to every swapchain buffer" {
    try sweepMainGate(struct {
        fn f(in: helpers.PresentGateInputs, g: helpers.PresentGate) !void {
            if (!in.layout_ok or !in.metrics_ok or in.frame_incomplete or !in.seed.?.clear) return;
            try std.testing.expectEqual(helpers.PresentVerdict.present, g.verdict);
            try std.testing.expect(g.full);
        }
    }.f);
}

test "present gate property: a seed with a row-count mismatch presents only when it drew rows and skipped none" {
    try sweepMainGate(struct {
        fn f(in: helpers.PresentGateInputs, g: helpers.PresentGate) !void {
            const s = in.seed.?;
            if (!in.layout_ok or !in.metrics_ok or in.frame_incomplete) return;
            if (s.clear or !s.pending or !in.preserve_back or !s.rows_mismatch or in.rows == 0) return;
            const want: helpers.PresentVerdict = if (in.rows_to_draw != 0 and in.skipped_empty == 0) .present else .refuse;
            try std.testing.expectEqual(want, g.verdict);
        }
    }.f);
}

test "present gate property: the first seed present without a back buffer covers every row, in full" {
    try sweepMainGate(struct {
        fn f(in: helpers.PresentGateInputs, g: helpers.PresentGate) !void {
            const s = in.seed.?;
            if (!in.layout_ok or !in.metrics_ok or in.frame_incomplete) return;
            if (s.clear or !s.pending or !in.preserve_back or s.back_tex_valid or s.rows_mismatch) return;
            if (g.verdict == .present) {
                try std.testing.expect(in.rows != 0 and s.row_valid_count == in.rows and drewEveryRow(in));
                try std.testing.expect(g.full);
            }
        }
    }.f);
}

test "present gate property: no row count yet never presents unless the seed resets the buffer" {
    try sweepMainGate(struct {
        fn f(in: helpers.PresentGateInputs, g: helpers.PresentGate) !void {
            const s = in.seed.?;
            if (in.rows != 0 or s.clear or (s.pending and !in.preserve_back)) return;
            try std.testing.expect(g.verdict != .present);
        }
    }.f);
}

test "present gate property: a frame that drew every row leaves back_tex valid" {
    try sweepMainGate(struct {
        fn f(in: helpers.PresentGateInputs, g: helpers.PresentGate) !void {
            if (in.rows != 0 and drewEveryRow(in)) try std.testing.expect(g.back_tex_valid);
            if (!in.preserve_back and !(in.rows != 0 and drewEveryRow(in))) try std.testing.expect(!g.back_tex_valid);
        }
    }.f);
}

test "a surface whose chrome draws without damage never skips an empty present" {
    const in = helpers.PresentGateInputs{
        .layout_ok = true,
        .metrics_ok = true,
        .force_full_rows = false,
        .preserve_back = true,
        .rows = 4,
        .rows_to_draw = 0,
        .skipped_empty = 0,
        .present_rects = 0,
        .empty_damage_presents_all = true,
    };
    try std.testing.expectEqual(helpers.PresentVerdict.present, helpers.presentGate(in).verdict);
}

test "paint policy refuses to preserve a back buffer that is not valid" {
    const in = helpers.PaintPolicyInputs{
        .force_full = false,
        .cursor_grid_changed = false,
        .glow_enabled = false,
        .opacity = 1.0,
        .back_tex_valid = false,
    };
    const p = helpers.paintPolicy(in);
    try std.testing.expect(!p.force_full_rows);
    try std.testing.expect(!p.preserve_back);
}

test "damage over two fifths of the surface warrants a whole present" {
    // The measured j frame: titlebar, scrolled card, scrollbar and a statusline.
    const j = [_]Rect{
        .{ .left = 0, .top = 0, .right = 1430, .bottom = 32 },
        .{ .left = 714, .top = 22, .right = 1429, .bottom = 770 },
        .{ .left = 1416, .top = 34, .right = 1428, .bottom = 822 },
        .{ .left = 714, .top = 726, .right = 1429, .bottom = 748 },
    };
    try std.testing.expect(helpers.damageWarrantsFullPresent(Rect, &j, 1430, 824));
    // A typing frame: a few rows of one card.
    const typing = [_]Rect{
        .{ .left = 6, .top = 38, .right = 711, .bottom = 104 },
        .{ .left = 6, .top = 380, .right = 711, .bottom = 402 },
    };
    try std.testing.expect(!helpers.damageWarrantsFullPresent(Rect, &typing, 1430, 824));
    // Empty rects add nothing; a zero surface never asks.
    const empty = [_]Rect{.{ .left = 5, .top = 5, .right = 5, .bottom = 900 }};
    try std.testing.expect(!helpers.damageWarrantsFullPresent(Rect, &empty, 1430, 824));
    try std.testing.expect(!helpers.damageWarrantsFullPresent(Rect, &j, 0, 824));
}

test "present rect clamping drops rects that clamp away and keeps the rest" {
    var rects = [_]Rect{
        .{ .left = -5, .top = -5, .right = 40, .bottom = 40 },
        .{ .left = 200, .top = 10, .right = 300, .bottom = 20 },
        .{ .left = 10, .top = 10, .right = 30, .bottom = 30 },
    };

    const len = helpers.clampPresentRects(Rect, &rects, 100, 100);
    try std.testing.expectEqual(@as(usize, 2), len);
    // The out-of-bounds rect is gone; the survivors are clamped in place.
    var saw_clamped = false;
    var saw_interior = false;
    for (rects[0..len]) |r| {
        if (std.meta.eql(r, Rect{ .left = 0, .top = 0, .right = 40, .bottom = 40 })) saw_clamped = true;
        if (std.meta.eql(r, Rect{ .left = 10, .top = 10, .right = 30, .bottom = 30 })) saw_interior = true;
    }
    try std.testing.expect(saw_clamped);
    try std.testing.expect(saw_interior);
}

test "present rect clamping trims a rect that overhangs the target" {
    var rects = [_]Rect{
        .{ .left = 80, .top = 80, .right = 500, .bottom = 500 },
    };

    const len = helpers.clampPresentRects(Rect, &rects, 100, 100);
    try std.testing.expectEqual(@as(usize, 1), len);
    try std.testing.expectEqual(Rect{ .left = 80, .top = 80, .right = 100, .bottom = 100 }, rects[0]);
}

test "a grid's layer origin: zero for the root, the layer's for a hosted grid, zero when missing" {
    const L = struct { grid_id: i64, x_px: i32, y_px: i32 };
    const layers = [_]L{
        .{ .grid_id = 4, .x_px = 0, .y_px = 0 },
        .{ .grid_id = 7, .x_px = 30, .y_px = 60 },
    };
    try std.testing.expectEqual([2]i32{ 0, 0 }, helpers.layerOriginPx(L, &layers, 4, 4));
    try std.testing.expectEqual([2]i32{ 30, 60 }, helpers.layerOriginPx(L, &layers, 7, 4));
    try std.testing.expectEqual([2]i32{ 0, 0 }, helpers.layerOriginPx(L, &layers, 9, 4));
    // The root answers zero even if the list carried an offset for it: its
    // layer IS the surface.
    const moved_root = [_]L{.{ .grid_id = 1, .x_px = 5, .y_px = 5 }};
    try std.testing.expectEqual([2]i32{ 0, 0 }, helpers.layerOriginPx(L, &moved_root, 1, 1));
}

test "a move into the main window lands on the top-left split it still shows" {
    const G = struct { grid_id: i64, zindex: i64, start_row: i32, start_col: i32, placed_by_surface: i64 };
    // Grid 2 is externalized (placed by itself); the main window keeps 5 and
    // 6 side by side, with a float over them and the global grid behind.
    const grids = [_]G{
        .{ .grid_id = 1, .zindex = 0, .start_row = 0, .start_col = 0, .placed_by_surface = 1 },
        .{ .grid_id = 2, .zindex = 0, .start_row = 0, .start_col = 0, .placed_by_surface = 2 },
        .{ .grid_id = 6, .zindex = 0, .start_row = 0, .start_col = 40, .placed_by_surface = 1 },
        .{ .grid_id = 5, .zindex = 0, .start_row = 0, .start_col = 0, .placed_by_surface = 1 },
        .{ .grid_id = 9, .zindex = 50, .start_row = 0, .start_col = 0, .placed_by_surface = 1 },
    };
    try std.testing.expectEqual(@as(i64, 5), helpers.mainMoveTargetGrid(G, &grids));
    // Nothing split in the main window: grid 2, as before.
    try std.testing.expectEqual(@as(i64, 2), helpers.mainMoveTargetGrid(G, grids[0..2]));
}

test "dirty rows become one full-width rect per run of adjacent rows" {
    var out: [6]Rect = undefined;
    const rows = [_]u32{ 1, 2, 3, 7, 9, 10 };
    const n = helpers.rowSpanRects(Rect, &rows, 24, 640, 10, &out);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqual(Rect{ .left = 0, .top = 34, .right = 640, .bottom = 64 }, out[0]);
    try std.testing.expectEqual(Rect{ .left = 0, .top = 94, .right = 640, .bottom = 104 }, out[1]);
    try std.testing.expectEqual(Rect{ .left = 0, .top = 114, .right = 640, .bottom = 134 }, out[2]);
    try std.testing.expectEqual(@as(usize, 0), helpers.rowSpanRects(Rect, &.{}, 0, 640, 10, &out));
}

test "damage compaction merges row spans and contained cursor damage" {
    var rects = [_]Rect{
        .{ .left = 40, .top = 12, .right = 50, .bottom = 18 },
        .{ .left = 0, .top = 20, .right = 100, .bottom = 30 },
        .{ .left = 0, .top = 0, .right = 100, .bottom = 10 },
        .{ .left = 0, .top = 10, .right = 100, .bottom = 20 },
    };

    const len = helpers.compactDamageRects(Rect, &rects);
    try std.testing.expectEqual(@as(usize, 1), len);
    try std.testing.expectEqual(Rect{ .left = 0, .top = 0, .right = 100, .bottom = 30 }, rects[0]);
}

test "damage compaction preserves disjoint rectangles" {
    var rects = [_]Rect{
        .{ .left = 20, .top = 20, .right = 30, .bottom = 30 },
        .{ .left = 0, .top = 0, .right = 10, .bottom = 10 },
    };

    const len = helpers.compactDamageRects(Rect, &rects);
    try std.testing.expectEqual(@as(usize, 2), len);
    try std.testing.expectEqual(Rect{ .left = 0, .top = 0, .right = 10, .bottom = 10 }, rects[0]);
    try std.testing.expectEqual(Rect{ .left = 20, .top = 20, .right = 30, .bottom = 30 }, rects[1]);
}

test "damage compaction keeps a full-height strip apart from the bands beside it" {
    // The editor card's left gutter, a caption band over it, and two row
    // bands of the content: only the bounding box of all four is the client.
    var rects = [_]Rect{
        .{ .left = 12, .top = 500, .right = 1000, .bottom = 560 },
        .{ .left = 0, .top = 0, .right = 12, .bottom = 1100 },
        .{ .left = 12, .top = 100, .right = 1000, .bottom = 140 },
        .{ .left = 0, .top = 0, .right = 1000, .bottom = 32 },
    };

    const len = helpers.compactDamageRects(Rect, &rects);
    try std.testing.expectEqual(@as(usize, 4), len);
    var area: i64 = 0;
    for (rects[0..len]) |r| area += @as(i64, r.right - r.left) * @as(i64, r.bottom - r.top);
    // Far below the 1000x1100 client the bounding box would damage.
    try std.testing.expect(area < 150_000);
}

test "a damage union is exact for containment and for a shared full edge only" {
    const band: Rect = .{ .left = 12, .top = 100, .right = 1000, .bottom = 140 };
    // Contained, either way round.
    try std.testing.expect(helpers.damageUnionIsExact(Rect, band, .{ .left = 40, .top = 110, .right = 60, .bottom = 130 }));
    try std.testing.expect(helpers.damageUnionIsExact(Rect, .{ .left = 40, .top = 110, .right = 60, .bottom = 130 }, band));
    // Same columns, rows touching or overlapping.
    try std.testing.expect(helpers.damageUnionIsExact(Rect, band, .{ .left = 12, .top = 140, .right = 1000, .bottom = 180 }));
    try std.testing.expect(helpers.damageUnionIsExact(Rect, band, .{ .left = 12, .top = 120, .right = 1000, .bottom = 180 }));
    // Same rows, columns touching.
    try std.testing.expect(helpers.damageUnionIsExact(Rect, band, .{ .left = 0, .top = 100, .right = 12, .bottom = 140 }));
    // Touching along part of an edge, or crossing: the bounding box is more.
    try std.testing.expect(!helpers.damageUnionIsExact(Rect, band, .{ .left = 0, .top = 0, .right = 12, .bottom = 1100 }));
    try std.testing.expect(!helpers.damageUnionIsExact(Rect, band, .{ .left = 12, .top = 140, .right = 500, .bottom = 180 }));
    try std.testing.expect(!helpers.damageUnionIsExact(Rect, band, .{ .left = 500, .top = 0, .right = 520, .bottom = 1100 }));
    // Same columns but a gap between the rows.
    try std.testing.expect(!helpers.damageUnionIsExact(Rect, band, .{ .left = 12, .top = 141, .right = 1000, .bottom = 180 }));
}

test "back damage: a strip that only touches a band stays its own rect" {
    var q = Damage{};
    q.clear(0);
    q.queue(&.{ tr(0, 0, 12, 100), tr(12, 40, 100, 50) }, false, 1, 100, 100);
    try std.testing.expectEqual(@as(usize, 2), q.pending(0).len);
}

// ---------------------------------------------------------------------------
// DWrite cluster-map inversion
//
// include/zonvie_core.h states the contract: out_clusters[i] is the index of
// the FIRST input scalar that produced glyph i. The macOS bridge satisfies it
// by forwarding HarfBuzz's cluster values directly; these cases pin the same
// contract for the DWrite side, which has to invert the map itself.
// ---------------------------------------------------------------------------

test "shapeChunkLen: a run within the limit is one chunk" {
    const s = [_]u32{ 'a', 'b', 'c' };
    try std.testing.expectEqual(@as(usize, 3), helpers.shapeChunkLen(&s, 3));
}

test "shapeChunkLen: a long run is cut just after its last space inside the limit" {
    // "ab cd->gh": the limit of 6 lands inside "->", so the cut goes after
    // the space and "cd->" stays in one chunk.
    const s = [_]u32{ 'a', 'b', ' ', 'c', 'd', '-', '>', 'g', 'h' };
    try std.testing.expectEqual(@as(usize, 3), helpers.shapeChunkLen(&s, 6));
}

test "shapeChunkLen: a long run without a space is cut at the limit" {
    const s = [_]u32{ 'a', 'b', 'c', 'd', 'e' };
    try std.testing.expectEqual(@as(usize, 4), helpers.shapeChunkLen(&s, 4));
}

fn expectInversion(
    cluster_map: []const u16,
    scalar_idx: []const u32,
    glyph_count: usize,
    expected: []const u32,
) !void {
    var out: [8]u32 = @splat(0);
    helpers.invertClusterMap(cluster_map, scalar_idx, glyph_count, &out);
    try std.testing.expectEqualSlices(u32, expected, out[0..glyph_count]);
}

test "cluster inversion: one glyph per scalar" {
    try expectInversion(
        &.{ 0, 1, 2, 3 },
        &.{ 0, 1, 2, 3 },
        4,
        &.{ 0, 1, 2, 3 },
    );
}

test "cluster inversion: one scalar producing several glyphs" {
    // A single position whose cluster covers two glyphs: both name that scalar.
    try expectInversion(&.{0}, &.{0}, 2, &.{ 0, 0 });
}

test "cluster inversion: a surrogate pair is one scalar" {
    // Both UTF-16 units carry the same scalar index, so the cluster's first and
    // last position resolve identically. This case is immune by construction.
    try expectInversion(&.{ 0, 0 }, &.{ 0, 0 }, 1, &.{0});
}

test "cluster inversion: many scalars to one glyph at the start of a run" {
    // Positions 0-1 fold into glyph 0. The contract names scalar 0, not 1.
    try expectInversion(
        &.{ 0, 0, 1, 2 },
        &.{ 0, 1, 2, 3 },
        3,
        &.{ 0, 2, 3 },
    );
}

test "cluster inversion: many scalars to one glyph mid-run" {
    // Positions 1-2 fold into glyph 1. This is the case shapeClustersValid
    // cannot catch: [0,2,3] starts at zero and is monotonic, so a wrong answer
    // here reaches vertex generation instead of falling back safely.
    try expectInversion(
        &.{ 0, 1, 1, 2 },
        &.{ 0, 1, 2, 3 },
        3,
        &.{ 0, 1, 3 },
    );
}

test "cluster inversion: a variation-selector emoji mid-run" {
    // "a" followed by U+26A0 U+FE0F shaped as one glyph. Naming the last scalar
    // makes the cluster look single-scalar and hands the rasterizer the
    // invisible selector as the cluster's base.
    try expectInversion(
        &.{ 0, 1, 1 },
        &.{ 0, 1, 2 },
        2,
        &.{ 0, 1 },
    );
}

// --- Row-scroll blit plan -------------------------------------------------
// The arithmetic itself is the core's now, and so are its tests
// (src/core/row_scroll.zig). What stays here is the Windows-only damage this
// frontend derives from a plan.

const row_h_px: i32 = 20;

test "the root repaints the rows its scroll copy dragged a layer onto" {
    // row_h_px is 20 here, so a float at y=200 covers rows 10..14.
    // A one-row scroll can carry its pixels to row 9 (up) or row 15 (down),
    // and the root owns both: the layer only repaints rows 10..14.
    try std.testing.expectEqual(
        [2]u32{ 9, 16 },
        helpers.rootRowsLayerScrollReached(200, 5, 1, row_h_px, 40).?,
    );
    // A three-row scroll reaches three rows either side.
    try std.testing.expectEqual(
        [2]u32{ 7, 18 },
        helpers.rootRowsLayerScrollReached(200, 5, 3, row_h_px, 40).?,
    );
    // No scroll: the layer's own band, which the layer repaints anyway. Marking
    // it costs a redraw, never a ghost.
    try std.testing.expectEqual(
        [2]u32{ 10, 15 },
        helpers.rootRowsLayerScrollReached(200, 5, 0, row_h_px, 40).?,
    );
    // Clamped at both edges of the surface rather than wrapping or going
    // negative: a float at the very top scrolled up reaches no further.
    try std.testing.expectEqual(
        [2]u32{ 0, 4 },
        helpers.rootRowsLayerScrollReached(0, 2, 2, row_h_px, 40).?,
    );
    try std.testing.expectEqual(
        [2]u32{ 36, 40 },
        helpers.rootRowsLayerScrollReached(760, 2, 2, row_h_px, 40).?,
    );
    // A layer with no rows owns nothing, and neither does a zero-row surface.
    try std.testing.expect(helpers.rootRowsLayerScrollReached(200, 0, 1, row_h_px, 40) == null);
    try std.testing.expect(helpers.rootRowsLayerScrollReached(200, 5, 1, row_h_px, 0) == null);
}

test "layer scrolls in one flush accumulate per region and saturate" {
    const first: helpers.LayerScroll =
        .{ .row_start = 2, .row_end = 20, .rows_delta = 3, .total_rows = 20, .total_cols = 80 };
    switch (helpers.mergeLayerScroll(null, first)) {
        .accumulate => |m| try std.testing.expectEqual(first, m),
        .conflict => return error.TestUnexpectedResult,
    }

    var second = first;
    second.rows_delta = -5;
    second.total_cols = 90;
    switch (helpers.mergeLayerScroll(first, second)) {
        .accumulate => |m| {
            try std.testing.expectEqual(@as(i32, -2), m.rows_delta);
            try std.testing.expectEqual(@as(u32, 90), m.total_cols);
        },
        .conflict => return error.TestUnexpectedResult,
    }

    var huge = first;
    huge.rows_delta = 1_000_000;
    switch (helpers.mergeLayerScroll(huge, huge)) {
        .accumulate => |m| try std.testing.expectEqual(@as(i32, 1_000_000), m.rows_delta),
        .conflict => return error.TestUnexpectedResult,
    }
    huge.rows_delta = -1_000_000;
    switch (helpers.mergeLayerScroll(huge, huge)) {
        .accumulate => |m| try std.testing.expectEqual(@as(i32, -1_000_000), m.rows_delta),
        .conflict => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(i32, 1_000_000), helpers.clampRowsDelta(std.math.maxInt(i32)));
    try std.testing.expectEqual(@as(i32, -1_000_000), helpers.clampRowsDelta(std.math.minInt(i32)));
}

test "layer scrolls of different regions report both regions" {
    const first: helpers.LayerScroll =
        .{ .row_start = 2, .row_end = 20, .rows_delta = 3, .total_rows = 20, .total_cols = 80 };
    var other = first;
    other.row_start = 5;
    other.rows_delta = -1;
    switch (helpers.mergeLayerScroll(first, other)) {
        .accumulate => return error.TestUnexpectedResult,
        .conflict => |m| {
            try std.testing.expectEqual(first, m.old);
            try std.testing.expectEqual(other, m.new);
        },
    }

    var shorter = first;
    shorter.row_end = 19;
    switch (helpers.mergeLayerScroll(first, shorter)) {
        .accumulate => return error.TestUnexpectedResult,
        .conflict => |m| try std.testing.expectEqual(shorter, m.new),
    }
}

test "blit rectangle stays inside the layer it scrolls" {
    const cell_w_px: i32 = 9;
    const tex_w: i32 = 1600;
    const tex_h: i32 = 900;
    const origins = [_][2]i32{ .{ 0, 0 }, .{ 90, 40 }, .{ 720, 300 }, .{ 1200, 860 } };
    const deltas = [_]i32{ -7, -3, -1, 1, 3, 7 };
    const cols: u32 = 40;
    const rows: u32 = 24;

    for (origins) |o| {
        for (deltas) |d| {
            var row_start: u32 = 0;
            while (row_start < 6) : (row_start += 1) {
                const p = core.row_scroll.make(
                    row_start,
                    rows,
                    d,
                    o[0],
                    o[1],
                    @as(i32, @intCast(cols)) * cell_w_px,
                    tex_w,
                    tex_h,
                    row_h_px,
                ) orelse continue;
                const r = core.row_scroll.blitRect(p);
                try std.testing.expect(r.left >= o[0]);
                try std.testing.expect(r.right <= o[0] + @as(i32, @intCast(cols)) * cell_w_px);
                try std.testing.expect(r.right <= tex_w);
                try std.testing.expect(r.top >= o[1] + @as(i32, @intCast(row_start)) * row_h_px);
                try std.testing.expect(r.bottom <= o[1] + @as(i32, @intCast(p.clamped_row_end)) * row_h_px);
                try std.testing.expect(r.bottom <= tex_h);
                try std.testing.expect(r.bottom > r.top and r.right > r.left);
            }
        }
    }
}

test "accepted blit rectangles only refuse layers that share pixels" {
    const accepted: helpers.BlitRectPx = .{ .left = 100, .top = 200, .right = 400, .bottom = 500 };
    // Touching edges are outside a half-open rectangle.
    try std.testing.expect(!helpers.blitRectsIntersect(
        .{ .left = 400, .top = 200, .right = 700, .bottom = 500 },
        accepted,
    ));
    try std.testing.expect(!helpers.blitRectsIntersect(
        .{ .left = 100, .top = 500, .right = 400, .bottom = 800 },
        accepted,
    ));
    try std.testing.expect(!helpers.blitRectsIntersect(
        .{ .left = 0, .top = 200, .right = 100, .bottom = 500 },
        accepted,
    ));
    try std.testing.expect(!helpers.blitRectsIntersect(
        .{ .left = 100, .top = 0, .right = 400, .bottom = 200 },
        accepted,
    ));
    // One pixel of overlap is an overlap, in either argument order.
    const nudged: helpers.BlitRectPx = .{ .left = 399, .top = 499, .right = 700, .bottom = 800 };
    try std.testing.expect(helpers.blitRectsIntersect(nudged, accepted));
    try std.testing.expect(helpers.blitRectsIntersect(accepted, nudged));
    // Contained on both axes.
    try std.testing.expect(helpers.blitRectsIntersect(
        .{ .left = 150, .top = 250, .right = 200, .bottom = 300 },
        accepted,
    ));
}

test "an accepted blit owes its whole rectangle as present damage, clipped to the client" {
    const R = struct { left: i32, top: i32, right: i32, bottom: i32 };
    const blit: helpers.BlitRectPx = .{ .left = 100, .top = 200, .right = 400, .bottom = 500 };
    // Inside the client: the rectangle itself, moved rows included.
    try std.testing.expectEqual(
        @as(?R, .{ .left = 100, .top = 200, .right = 400, .bottom = 500 }),
        helpers.blitPresentRect(R, blit, 800, 600),
    );
    // A client smaller than the back buffer bounds it.
    try std.testing.expectEqual(
        @as(?R, .{ .left = 100, .top = 200, .right = 300, .bottom = 450 }),
        helpers.blitPresentRect(R, blit, 300, 450),
    );
    // Nothing of it inside the client owes nothing.
    try std.testing.expectEqual(@as(?R, null), helpers.blitPresentRect(R, blit, 100, 600));
    try std.testing.expectEqual(@as(?R, null), helpers.blitPresentRect(R, blit, 800, 200));
}

// Two cards side by side with an 8 px gap, each window grid inset by a 6 px
// padding: grids at x 12..212 and 232..432, y 12..232. Content 444 x 300.
const split_grids = [_]helpers.BlitRectPx{
    .{ .left = 12, .top = 12, .right = 212, .bottom = 232 },
    .{ .left = 232, .top = 12, .right = 432, .bottom = 232 },
};
const split_content: helpers.BlitRectPx = .{ .left = 0, .top = 0, .right = 444, .bottom = 300 };

test "a translucent layer inside one window grid restores nothing" {
    const float: helpers.BlitRectPx = .{ .left = 40, .top = 60, .right = 200, .bottom = 120 };
    try std.testing.expectEqual(
        @as(?helpers.BlitRectPx, null),
        helpers.blendBaseRestoreRect(float, 40, 140, split_content, &split_grids),
    );
    // Flush with the grid's edges is still inside it.
    try std.testing.expectEqual(
        @as(?helpers.BlitRectPx, null),
        helpers.blendBaseRestoreRect(split_grids[0], 0, 300, split_content, &split_grids),
    );
}

test "a translucent layer over the gap or a card's padding restores what the band holds of it" {
    // Across the gap between the cards: inside neither grid.
    const across: helpers.BlitRectPx = .{ .left = 150, .top = 60, .right = 300, .bottom = 120 };
    try std.testing.expectEqual(
        @as(?helpers.BlitRectPx, .{ .left = 150, .top = 60, .right = 300, .bottom = 120 }),
        helpers.blendBaseRestoreRect(across, 40, 140, split_content, &split_grids),
    );
    // One pixel into the right padding of the first card.
    const padding: helpers.BlitRectPx = .{ .left = 100, .top = 60, .right = 213, .bottom = 120 };
    try std.testing.expectEqual(
        @as(?helpers.BlitRectPx, .{ .left = 100, .top = 60, .right = 213, .bottom = 120 }),
        helpers.blendBaseRestoreRect(padding, 40, 140, split_content, &split_grids),
    );
    // Below the grid, into the bottom padding.
    const below: helpers.BlitRectPx = .{ .left = 40, .top = 200, .right = 200, .bottom = 240 };
    try std.testing.expectEqual(
        @as(?helpers.BlitRectPx, .{ .left = 40, .top = 200, .right = 200, .bottom = 240 }),
        helpers.blendBaseRestoreRect(below, 180, 260, split_content, &split_grids),
    );
}

test "a base restore never leaves the band or the content" {
    const across: helpers.BlitRectPx = .{ .left = 150, .top = 60, .right = 300, .bottom = 120 };
    // Only the band's rows of the layer: the rest of it is not blended.
    try std.testing.expectEqual(
        @as(?helpers.BlitRectPx, .{ .left = 150, .top = 80, .right = 300, .bottom = 100 }),
        helpers.blendBaseRestoreRect(across, 80, 100, split_content, &split_grids),
    );
    // A band that misses the layer owes nothing.
    try std.testing.expectEqual(
        @as(?helpers.BlitRectPx, null),
        helpers.blendBaseRestoreRect(across, 120, 200, split_content, &split_grids),
    );
    try std.testing.expectEqual(
        @as(?helpers.BlitRectPx, null),
        helpers.blendBaseRestoreRect(across, 0, 60, split_content, &split_grids),
    );
    // A layer hanging off the content is cut to it, as its scissor is.
    const off: helpers.BlitRectPx = .{ .left = -20, .top = 280, .right = 500, .bottom = 340 };
    try std.testing.expectEqual(
        @as(?helpers.BlitRectPx, .{ .left = 0, .top = 280, .right = 444, .bottom = 300 }),
        helpers.blendBaseRestoreRect(off, 260, 400, split_content, &split_grids),
    );
    // Wholly outside the content: nothing is drawn, nothing restored.
    const out: helpers.BlitRectPx = .{ .left = 450, .top = 60, .right = 500, .bottom = 120 };
    try std.testing.expectEqual(
        @as(?helpers.BlitRectPx, null),
        helpers.blendBaseRestoreRect(out, 40, 140, split_content, &split_grids),
    );
}

test "the band's cut of a layer decides, not the whole layer" {
    // The layer leaves the grid only below row 232; a band above that holds
    // nothing of it outside the grid.
    const tall: helpers.BlitRectPx = .{ .left = 40, .top = 100, .right = 200, .bottom = 260 };
    try std.testing.expectEqual(
        @as(?helpers.BlitRectPx, null),
        helpers.blendBaseRestoreRect(tall, 100, 180, split_content, &split_grids),
    );
    try std.testing.expectEqual(
        @as(?helpers.BlitRectPx, .{ .left = 40, .top = 200, .right = 200, .bottom = 260 }),
        helpers.blendBaseRestoreRect(tall, 200, 280, split_content, &split_grids),
    );
}

test "with nothing opaque beneath, every blended pixel is restored" {
    const float: helpers.BlitRectPx = .{ .left = 40, .top = 60, .right = 200, .bottom = 120 };
    try std.testing.expectEqual(
        @as(?helpers.BlitRectPx, .{ .left = 40, .top = 60, .right = 200, .bottom = 120 }),
        helpers.blendBaseRestoreRect(float, 40, 140, split_content, &.{}),
    );
}

test "base restore property: null only inside one opaque rect, else exactly the cut" {
    // Sweep layer rects and bands over the two-card layout.
    var x: i32 = -10;
    while (x < 450) : (x += 37) {
        var w: i32 = 5;
        while (w < 300) : (w += 71) {
            var top: i32 = 0;
            while (top < 300) : (top += 43) {
                const layer: helpers.BlitRectPx = .{ .left = x, .top = top, .right = x + w, .bottom = top + 44 };
                const band_top = top - 22;
                const band_bottom = top + 30;
                const cut: helpers.BlitRectPx = .{
                    .left = @max(layer.left, 0),
                    .top = @max(layer.top, band_top, 0),
                    .right = @min(layer.right, 444),
                    .bottom = @min(layer.bottom, band_bottom, 300),
                };
                const empty = cut.right <= cut.left or cut.bottom <= cut.top;
                var inside = false;
                for (split_grids) |g| {
                    if (g.left <= cut.left and cut.right <= g.right and g.top <= cut.top and cut.bottom <= g.bottom) inside = true;
                }
                const got = helpers.blendBaseRestoreRect(layer, band_top, band_bottom, split_content, &split_grids);
                if (empty or inside) {
                    try std.testing.expectEqual(@as(?helpers.BlitRectPx, null), got);
                } else {
                    try std.testing.expectEqual(@as(?helpers.BlitRectPx, cut), got);
                }
            }
        }
    }
}

fn bitsFrom(alloc: std.mem.Allocator, len: usize, set: []const usize) !std.DynamicBitSetUnmanaged {
    var bits = try std.DynamicBitSetUnmanaged.initEmpty(alloc, len);
    for (set) |i| bits.set(i);
    return bits;
}

fn expectBits(bits: *const std.DynamicBitSetUnmanaged, expected: []const usize) !void {
    var i: usize = 0;
    while (i < bits.bit_length) : (i += 1) {
        const want = std.mem.indexOfScalar(usize, expected, i) != null;
        if (bits.isSet(i) != want) {
            std.debug.print("bit {d}: got {}, want {}\n", .{ i, bits.isSet(i), want });
            return error.TestUnexpectedResult;
        }
    }
}

test "a row bit follows its rows up a scroll region" {
    const alloc = std.testing.allocator;
    // grid_line marked row 5, then a second grid_scroll(+3) landed in the same
    // flush: the vertices are at row 2 now, so the bit has to be.
    var bits = try bitsFrom(alloc, 10, &.{5});
    defer bits.deinit(alloc);
    helpers.shiftRowBits(&bits, 0, 10, 3);
    try expectBits(&bits, &.{ 2, 7, 8, 9 });
}

test "a row bit follows its rows down a scroll region" {
    const alloc = std.testing.allocator;
    var bits = try bitsFrom(alloc, 10, &.{2});
    defer bits.deinit(alloc);
    helpers.shiftRowBits(&bits, 0, 10, -3);
    try expectBits(&bits, &.{ 0, 1, 2, 5 });
}

test "row bits outside the scroll region stay where they are" {
    const alloc = std.testing.allocator;
    var bits = try bitsFrom(alloc, 12, &.{ 1, 8, 11 });
    defer bits.deinit(alloc);
    helpers.shiftRowBits(&bits, 4, 10, 2);
    // 8 -> 6; the region vacated [8,10); 1 and 11 are untouched.
    try expectBits(&bits, &.{ 1, 6, 8, 9, 11 });
}

test "a shift the row storage refuses leaves the row bits alone" {
    const alloc = std.testing.allocator;
    var bits = try bitsFrom(alloc, 10, &.{5});
    defer bits.deinit(alloc);
    // Same guards shiftRows applies before it touches rows_buf.
    helpers.shiftRowBits(&bits, 0, 10, 0);
    try expectBits(&bits, &.{5});
    helpers.shiftRowBits(&bits, 10, 4, 3);
    try expectBits(&bits, &.{5});
    helpers.shiftRowBits(&bits, 0, 10, 10);
    try expectBits(&bits, &.{5});
    helpers.shiftRowBits(&bits, 0, 11, 3);
    try expectBits(&bits, &.{5});
}

test "checkShift: no-op, fitting and refused shifts" {
    try std.testing.expectEqual(helpers.ShiftCheck.noop, helpers.checkShift(0, 10, 0, 10));
    try std.testing.expectEqual(helpers.ShiftCheck.noop, helpers.checkShift(10, 4, 3, 10));
    try std.testing.expectEqual(helpers.ShiftCheck.fits, helpers.checkShift(0, 10, 9, 10));
    try std.testing.expectEqual(helpers.ShiftCheck.fits, helpers.checkShift(0, 10, -9, 10));
    // A shift covering the whole region leaves no row to carry.
    try std.testing.expectEqual(helpers.ShiftCheck.invalid, helpers.checkShift(0, 10, 10, 10));
    try std.testing.expectEqual(helpers.ShiftCheck.invalid, helpers.checkShift(0, 10, -10, 10));
    // The region runs past the storage.
    try std.testing.expectEqual(helpers.ShiftCheck.invalid, helpers.checkShift(0, 11, 3, 10));
}

test "two shifts in one flush compose" {
    const alloc = std.testing.allocator;
    var bits = try bitsFrom(alloc, 10, &.{6});
    defer bits.deinit(alloc);
    helpers.shiftRowBits(&bits, 0, 10, 2);
    // 6 -> 4, vacated [8,10).
    try expectBits(&bits, &.{ 4, 8, 9 });
    helpers.shiftRowBits(&bits, 0, 10, 2);
    // 4 -> 2, 8 -> 6, 9 -> 7, vacated [8,10) again.
    try expectBits(&bits, &.{ 2, 6, 7, 8, 9 });
}

// A hit test has to reach surface space before it can compare a point against
// `zonvie_layer.x_px`, which is surface-local, and must not pay the offset a
// second time on the way to the core. Getting either wrong moves every click by
// a fixed number of cells and fails silently, so the offset itself is pinned
// here rather than left to a hand test on Windows hardware.

test "a non-main window's surface starts at its client origin" {
    // An external window draws no chrome inside its own client rect, which is
    // why it can hand client pixels to a layer test unchanged.
    const o = helpers.surfaceOriginPx(.{
        .is_main_window = false,
        .ext_tabline_enabled = true,
        .style_is_sidebar = true,
        .sidebar_width_px = 120,
        .style_is_titlebar = true,
        .tab_bar_height_px = 30,
    });
    try std.testing.expectEqual(@as(i32, 0), o.x);
    try std.testing.expectEqual(@as(i32, 0), o.y);
}

test "no tabline means no offset at all" {
    const o = helpers.surfaceOriginPx(.{
        .is_main_window = true,
        .ext_tabline_enabled = false,
        .style_is_sidebar = true,
        .sidebar_width_px = 120,
    });
    try std.testing.expectEqual(@as(i32, 0), o.x);
    try std.testing.expectEqual(@as(i32, 0), o.y);
}

test "a left sidebar shifts the surface right; a right one does not" {
    const left = helpers.surfaceOriginPx(.{
        .is_main_window = true,
        .ext_tabline_enabled = true,
        .style_is_sidebar = true,
        .sidebar_on_right = false,
        .sidebar_width_px = 120,
    });
    try std.testing.expectEqual(@as(i32, 120), left.x);
    try std.testing.expectEqual(@as(i32, 0), left.y);

    // A sidebar on the right takes no leading columns.
    const right = helpers.surfaceOriginPx(.{
        .is_main_window = true,
        .ext_tabline_enabled = true,
        .style_is_sidebar = true,
        .sidebar_on_right = true,
        .sidebar_width_px = 120,
    });
    try std.testing.expectEqual(@as(i32, 0), right.x);
    try std.testing.expectEqual(@as(i32, 0), right.y);
}

test "a titlebar tabline shifts the surface down" {
    const inline_bar = helpers.surfaceOriginPx(.{
        .is_main_window = true,
        .ext_tabline_enabled = true,
        .style_is_titlebar = true,
        .tab_bar_height_px = 30,
    });
    try std.testing.expectEqual(@as(i32, 0), inline_bar.x);
    try std.testing.expectEqual(@as(i32, 30), inline_bar.y);
}

test "the two styles are exclusive, so only one axis ever shifts" {
    // tabline_style is one enum: sidebar and titlebar cannot both hold. The
    // predicate is written per-axis, so this pins that a future third style
    // cannot silently start shifting both.
    const sidebar = helpers.surfaceOriginPx(.{
        .is_main_window = true,
        .ext_tabline_enabled = true,
        .style_is_sidebar = true,
        .sidebar_width_px = 120,
        .tab_bar_height_px = 30,
    });
    try std.testing.expectEqual(@as(i32, 120), sidebar.x);
    try std.testing.expectEqual(@as(i32, 0), sidebar.y);
}

test "the unified title band shifts a sidebar surface down as well" {
    const banded = helpers.surfaceOriginPx(.{
        .is_main_window = true,
        .ext_tabline_enabled = true,
        .style_is_sidebar = true,
        .sidebar_width_px = 120,
        .tab_bar_height_px = 30,
        .title_band = true,
    });
    try std.testing.expectEqual(@as(i32, 120), banded.x);
    try std.testing.expectEqual(@as(i32, 30), banded.y);

    // Never for an external window: the band is the main window's.
    const external = helpers.surfaceOriginPx(.{ .is_main_window = false, .title_band = true, .tab_bar_height_px = 30 });
    try std.testing.expectEqual(@as(i32, 0), external.y);
}

test "externalCardLayoutPx: the card fills the client less its margin, the strip replaces the right padding" {
    try std.testing.expect(helpers.externalCardLayoutPx(false, false, false, 1.0) == null);
    const rules = core.frontend_rules;
    const m = rules.island_margin_pt * 2;
    const p = rules.island_padding_pt * 2;
    const l = helpers.externalCardLayoutPx(true, false, false, 2.0).?;
    try std.testing.expectEqual(rules.EdgeInsetsPx{ .left = m, .top = m, .right = m, .bottom = m }, l.card);
    try std.testing.expectEqual(rules.EdgeInsetsPx{ .left = m + p, .top = m + p, .right = m + p, .bottom = m + p }, l.grid);
    const col = helpers.externalCardLayoutPx(true, true, false, 2.0).?;
    try std.testing.expectEqual(m, col.grid.right);
    try std.testing.expectEqual(m + p, col.grid.left);
    try std.testing.expectEqual(m + p, col.grid.bottom);
}

test "externalCardLayoutPx: the horizontal bar's strip replaces the bottom padding" {
    const rules = core.frontend_rules;
    const m = rules.island_margin_pt * 2;
    const p = rules.island_padding_pt * 2;
    const row = helpers.externalCardLayoutPx(true, false, true, 2.0).?;
    try std.testing.expectEqual(m, row.grid.bottom);
    try std.testing.expectEqual(m + p, row.grid.right);
    try std.testing.expectEqual(m + p, row.grid.top);
    // The card itself keeps its edges.
    try std.testing.expectEqual(rules.EdgeInsetsPx{ .left = m, .top = m, .right = m, .bottom = m }, row.card);
    const both = helpers.externalCardLayoutPx(true, true, true, 2.0).?;
    try std.testing.expectEqual(m, both.grid.bottom);
    try std.testing.expectEqual(m, both.grid.right);
}

test "a blink-off frame draws no cursor vertices" {
    const V = struct { x: f32 };
    const cursor = [_]V{ .{ .x = 1 }, .{ .x = 2 } };
    try std.testing.expectEqual(@as(usize, 2), helpers.cursorVertsForFrame(V, &cursor, true).len);
    try std.testing.expectEqual(@as(usize, 0), helpers.cursorVertsForFrame(V, &cursor, false).len);
}

test "rotateRegion moves survivors and parks the scrolled-off entries in the vacated band" {
    // Rows outside [1, 6) stay put; content moves up by 2.
    var up = [_]u8{ 'x', 'a', 'b', 'c', 'd', 'e', 'y' };
    const up_band = helpers.rotateRegion(u8, &up, 1, 6, 2);
    try std.testing.expectEqualSlices(u8, "xcdeaby", &up);
    try std.testing.expectEqual(helpers.RowBand{ .start = 4, .end = 6 }, up_band);

    // Content moves down by 2.
    var down = [_]u8{ 'x', 'a', 'b', 'c', 'd', 'e', 'y' };
    const down_band = helpers.rotateRegion(u8, &down, 1, 6, -2);
    try std.testing.expectEqualSlices(u8, "xdeabcy", &down);
    try std.testing.expectEqual(helpers.RowBand{ .start = 1, .end = 3 }, down_band);
}

test "rotateRegion vacates the whole region when the shift covers it" {
    var items = [_]u8{ 'a', 'b', 'c' };
    const band = helpers.rotateRegion(u8, &items, 0, 3, -3);
    try std.testing.expectEqualSlices(u8, "abc", &items);
    try std.testing.expectEqual(helpers.RowBand{ .start = 0, .end = 3 }, band);
}

test "copyUtf8Truncated copies text that fits unchanged" {
    var buf: [8]u8 = undefined;
    const n = helpers.copyUtf8Truncated(&buf, "abcdefgh");
    try std.testing.expectEqualStrings("abcdefgh", buf[0..n]);
}

test "copyUtf8Truncated cuts an overflow at a UTF-8 boundary and marks it" {
    var buf: [8]u8 = undefined;
    // "a" + two 3-byte kana: the byte-count cut lands inside the second kana.
    const n = helpers.copyUtf8Truncated(&buf, "a\u{3042}\u{3044}xyz");
    try std.testing.expectEqualStrings("a\u{3042}\u{2026}", buf[0..n]);
    try std.testing.expect(std.unicode.utf8ValidateSlice(buf[0..n]));

    const m = helpers.copyUtf8Truncated(&buf, "abcdefghij");
    try std.testing.expectEqualStrings("abcde\u{2026}", buf[0..m]);
}

test "clampMiniContent keeps ten lines, or nine and a summary, as macOS" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("a\nb", buf[0..helpers.clampMiniContent(&buf, "a\nb\n")]);
    const ten = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10";
    try std.testing.expectEqualStrings(ten, buf[0..helpers.clampMiniContent(&buf, ten)]);
    try std.testing.expectEqualStrings(
        "1\n2\n3\n4\n5\n6\n7\n8\n9\n\u{2026}(3 more lines)",
        buf[0..helpers.clampMiniContent(&buf, "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n")],
    );
    // A head past the buffer is cut, and the summary still ends it.
    var small: [32]u8 = undefined;
    const long = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11";
    const out = small[0..helpers.clampMiniContent(&small, long)];
    try std.testing.expect(std.mem.endsWith(u8, out, "\n\u{2026}(2 more lines)"));
    try std.testing.expect(std.mem.startsWith(u8, out, "a"));
}

test "utf8TruncLen never keeps a lead byte without its continuation bytes" {
    // A text ending in a multibyte character that fits is kept whole.
    try std.testing.expectEqual(@as(usize, 3), helpers.utf8TruncLen("あ", 8));
    try std.testing.expectEqual(@as(usize, 3), helpers.utf8TruncLen("あ", 3));
    try std.testing.expectEqual(@as(usize, 0), helpers.utf8TruncLen("あ", 2));
    try std.testing.expectEqual(@as(usize, 0), helpers.utf8TruncLen("あ", 1));
    try std.testing.expectEqual(@as(usize, 6), helpers.utf8TruncLen("あい", 6));
    try std.testing.expectEqual(@as(usize, 3), helpers.utf8TruncLen("あい", 5));
    try std.testing.expectEqual(@as(usize, 3), helpers.utf8TruncLen("あい", 4));
    try std.testing.expectEqual(@as(usize, 3), helpers.utf8TruncLen("あい", 3));
    try std.testing.expectEqual(@as(usize, 6), helpers.utf8TruncLen("保存しました", 8));
    try std.testing.expectEqual(@as(usize, 2), helpers.utf8TruncLen("ab\u{2713}", 4));
    try std.testing.expectEqual(@as(usize, 5), helpers.utf8TruncLen("ab\u{2713}", 5));
    try std.testing.expectEqual(@as(usize, 2), helpers.utf8TruncLen("abc", 2));
}

test "utf8ValidPrefix stops at the UTF-16 bound and at invalid UTF-8" {
    try std.testing.expectEqualStrings("abc", helpers.utf8ValidPrefix("abc", 8));
    // Counted in UTF-16 units, not bytes: "あい" is 6 bytes but 2 units.
    try std.testing.expectEqualStrings("あい", helpers.utf8ValidPrefix("あい", 2));
    try std.testing.expectEqualStrings("あ", helpers.utf8ValidPrefix("あい", 1));
    try std.testing.expectEqualStrings("あ", helpers.utf8ValidPrefix("あ", 8));
    try std.testing.expectEqualStrings("", helpers.utf8ValidPrefix("あ", 0));
    // A supplementary character takes two units and is not split.
    try std.testing.expectEqualStrings("a", helpers.utf8ValidPrefix("a\u{1F600}", 2));
    try std.testing.expectEqualStrings("ab", helpers.utf8ValidPrefix("ab\xffcd", 8));
    // A latin1 "é" (0xE9) starts a 3-byte sequence it does not complete.
    try std.testing.expectEqualStrings("caf", helpers.utf8ValidPrefix("caf\xe9.txt", 16));
    try std.testing.expectEqualStrings("", helpers.utf8ValidPrefix("\x80", 4));
}

test "nextEnvAssignment cuts KEY=VALUE lines in place" {
    const text = std.unicode.utf8ToUtf16LeStringLiteral("A=1\r\n  B = x \n=bad\nnoeq\n\nC=\nPATH=C:\\あ;D:\\x");
    var buf: [text.len + 1]u16 = undefined;
    @memcpy(buf[0..text.len], text);
    var pos: usize = 0;
    const want = [_][2][]const u8{
        .{ "A", "1" },
        .{ "B ", " x" },
        .{ "C", "" },
        .{ "PATH", "C:\\あ;D:\\x" },
    };
    for (want) |kv| {
        const a = helpers.nextEnvAssignment(&buf, text.len, &pos).?;
        var k: [64]u8 = undefined;
        var v: [64]u8 = undefined;
        const key = std.mem.sliceTo(buf[a.key..], 0);
        const value = std.mem.sliceTo(buf[a.value..], 0);
        try std.testing.expectEqualStrings(kv[0], k[0..try std.unicode.utf16LeToUtf8(&k, key)]);
        try std.testing.expectEqualStrings(kv[1], v[0..try std.unicode.utf16LeToUtf8(&v, value)]);
    }
    try std.testing.expect(helpers.nextEnvAssignment(&buf, text.len, &pos) == null);
}

const TestRect = struct { left: i32, top: i32, right: i32, bottom: i32 };

fn layerRectsFor(
    rows: []const usize,
    draw_all: bool,
    cursor_rows: [2]?u32,
    blit: ?helpers.BlitRectPx,
    out: *std.ArrayListUnmanaged(TestRect),
) !void {
    const alloc = std.testing.allocator;
    var bits = try std.DynamicBitSetUnmanaged.initEmpty(alloc, 10);
    defer bits.deinit(alloc);
    for (rows) |r| bits.set(r);
    // A 10-row, 80 px wide layer at (100, 20), 16 px rows, in a 400x300 client.
    try helpers.appendLayerDrawRects(TestRect, alloc, out, .{
        .left_px = 100,
        .top_px = 20,
        .width_px = 80,
        .row_h_px = 16,
        .rows = 10,
        .row_limit = 10,
        .clip_right = 400,
        .clip_bottom = 300,
    }, draw_all, &bits, cursor_rows, blit);
}

test "layer present damage covers the drawn rows, not the whole layer" {
    var out: std.ArrayListUnmanaged(TestRect) = .empty;
    defer out.deinit(std.testing.allocator);

    // Rows 2-3 and 7 are two runs; the layer's other rows are not presented.
    try layerRectsFor(&.{ 2, 3, 7 }, false, .{ null, null }, null, &out);
    try std.testing.expectEqualSlices(TestRect, &.{
        .{ .left = 100, .top = 52, .right = 180, .bottom = 84 },
        .{ .left = 100, .top = 132, .right = 180, .bottom = 148 },
    }, out.items);

    // The cursor's rows join the runs they touch.
    out.clearRetainingCapacity();
    try layerRectsFor(&.{2}, false, .{ 3, 9 }, null, &out);
    try std.testing.expectEqualSlices(TestRect, &.{
        .{ .left = 100, .top = 52, .right = 180, .bottom = 84 },
        .{ .left = 100, .top = 164, .right = 180, .bottom = 180 },
    }, out.items);

    // The GPU copy's rect is presented as well, clipped to the client.
    out.clearRetainingCapacity();
    try layerRectsFor(&.{}, false, .{ null, null }, .{ .left = 100, .top = 36, .right = 500, .bottom = 100 }, &out);
    try std.testing.expectEqualSlices(TestRect, &.{
        .{ .left = 100, .top = 36, .right = 400, .bottom = 100 },
    }, out.items);

    // A whole-layer redraw presents the whole layer.
    out.clearRetainingCapacity();
    try layerRectsFor(&.{1}, true, .{ null, null }, null, &out);
    try std.testing.expectEqualSlices(TestRect, &.{
        .{ .left = 100, .top = 20, .right = 180, .bottom = 180 },
    }, out.items);

    // Nothing drawn, nothing presented.
    out.clearRetainingCapacity();
    try layerRectsFor(&.{}, false, .{ null, null }, null, &out);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
}

test "layer present damage ignores rows past the stored rows" {
    const alloc = std.testing.allocator;
    var out: std.ArrayListUnmanaged(TestRect) = .empty;
    defer out.deinit(alloc);
    var bits = try std.DynamicBitSetUnmanaged.initEmpty(alloc, 10);
    defer bits.deinit(alloc);
    bits.set(8);
    try helpers.appendLayerDrawRects(TestRect, alloc, &out, .{
        .left_px = 0,
        .top_px = 0,
        .width_px = 80,
        .row_h_px = 16,
        .rows = 10,
        .row_limit = 4,
        .clip_right = 400,
        .clip_bottom = 300,
    }, false, &bits, .{ 6, null }, null);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
}

test "the cursor row scissor stays inside the cursor's layer" {
    // Root cursor: the content's full width.
    try std.testing.expectEqual(
        TestRect{ .left = 10, .top = 30 + 3 * 16, .right = 500, .bottom = 30 + 4 * 16 },
        helpers.cursorRowScissor(TestRect, 10, 30, 500, 0, 0, null, 3, 16),
    );
    // The right half of a vertical split: its own columns only, so the
    // blink-off erase cannot reach the left neighbour.
    try std.testing.expectEqual(
        TestRect{ .left = 10 + 248, .top = 30 + 32 + 16, .right = 500, .bottom = 30 + 32 + 32 },
        helpers.cursorRowScissor(TestRect, 10, 30, 500, 248, 32, 400, 1, 16),
    );
    // The left half.
    try std.testing.expectEqual(
        TestRect{ .left = 10, .top = 30, .right = 10 + 240, .bottom = 46 },
        helpers.cursorRowScissor(TestRect, 10, 30, 500, 0, 0, 240, 0, 16),
    );
}

fn damageContains(damage: [3]?TestRect, r: TestRect) bool {
    for (damage) |d_opt| {
        const d = d_opt orelse continue;
        if (d.left <= r.left and d.top <= r.top and d.right >= r.right and d.bottom >= r.bottom) return true;
    }
    return false;
}

test "cursor damage covers the scissor band of the previous and the current cursor row" {
    // A 2 px underline cursor on row 5 of a layer at y=32; the previous
    // cursor was on row 2. The blink-off erase clears the whole scissor
    // band, not just the vertex box, so both full-height bands are damage.
    const bounds = core.cursor_rect.Rect{ .left = 10 + 248 + 80, .top = 30 + 32 + 5 * 16 + 14, .right = 10 + 248 + 88, .bottom = 30 + 32 + 6 * 16 };
    const damage = helpers.cursorDamageRects(TestRect, .{ 2, 5 }, bounds, 10, 30, 500, 32, 16, 600, 800);
    for ([_]u32{ 2, 5 }) |row| {
        // Any layer the cursor's grid can be: the root, either split half.
        try std.testing.expect(damageContains(damage, helpers.cursorRowScissor(TestRect, 10, 30, 500, 0, 32, null, row, 16)));
        try std.testing.expect(damageContains(damage, helpers.cursorRowScissor(TestRect, 10, 30, 500, 248, 32, 252, row, 16)));
        try std.testing.expect(damageContains(damage, helpers.cursorRowScissor(TestRect, 10, 30, 500, 0, 32, 240, row, 16)));
    }
}

test "cursor damage covers a cursor box that overhangs its row" {
    const bounds = core.cursor_rect.Rect{ .left = 40.5, .top = 30 + 3 * 16 - 2, .right = 49.5, .bottom = 30 + 4 * 16 + 3 };
    const damage = helpers.cursorDamageRects(TestRect, .{ null, 3 }, bounds, 0, 30, 500, 0, 16, 600, 800);
    try std.testing.expect(damageContains(damage, .{ .left = 40, .top = 30 + 3 * 16 - 2, .right = 50, .bottom = 30 + 4 * 16 + 3 }));
}

test "cursor damage is clipped to the client and never empty" {
    // No cursor at all: no damage.
    const none = helpers.cursorDamageRects(TestRect, .{ null, null }, null, 0, 0, 500, 0, 16, 600, 800);
    for (none) |d| try std.testing.expect(d == null);
    // A previous row past a shrunk client is dropped; a straddling one clipped.
    const damage = helpers.cursorDamageRects(TestRect, .{ 60, 49 }, null, 0, 0, 500, 0, 16, 600, 790);
    try std.testing.expect(damage[0] == null);
    try std.testing.expectEqual(TestRect{ .left = 0, .top = 784, .right = 500, .bottom = 790 }, damage[1].?);
}

// --- on_vertices_row disposition (zonvie_core.h, on_vertices_row) ---

test "a cursor-only update is the main surface's for grid 1 and its layers, the external path's otherwise" {
    const R = helpers.RowGridRoute;
    // Grid 1 never needs a route.
    for ([_]R{ .main_root, .main_layer, .external_root, .external_layer, .unplaced }) |r|
        try std.testing.expect(helpers.mainSurfaceTakesCursor(1, r));
    try std.testing.expect(helpers.mainSurfaceTakesCursor(5, .main_layer));
    try std.testing.expect(helpers.mainSurfaceTakesCursor(5, .main_root));
    try std.testing.expect(!helpers.mainSurfaceTakesCursor(5, .external_root));
    try std.testing.expect(!helpers.mainSurfaceTakesCursor(5, .external_layer));
    try std.testing.expect(!helpers.mainSurfaceTakesCursor(5, .unplaced));
}

test "clearing a different grid's cursor does not clear the owner's" {
    // Header: "clearing a different grid must not clear the current owner's cursor".
    try std.testing.expect(helpers.ignoresCursorClear(0, 1, 5));
    // The owner's own clear applies.
    try std.testing.expect(!helpers.ignoresCursorClear(0, 5, 5));
    // A non-empty cursor from any grid takes ownership.
    try std.testing.expect(!helpers.ignoresCursorClear(6, 1, 5));
    try std.testing.expect(!helpers.ignoresCursorClear(6, 5, 5));
}

test "external row disposition: every route crossed with cursor and window liveness" {
    const R = helpers.RowGridRoute;
    const D = helpers.ExternalRowDisposition;
    const Case = struct { main: bool = false, cursor: bool, route: R, live: bool, want: D };
    const cases = [_]Case{
        // A row for a grid some surface places as a layer goes to that layer,
        // whatever window exists.
        .{ .main = true, .cursor = false, .route = .main_root, .live = false, .want = .layer_row },
        .{ .main = true, .cursor = false, .route = .main_layer, .live = true, .want = .layer_row },
        .{ .main = true, .cursor = false, .route = .main_layer, .live = false, .want = .layer_row },
        .{ .main = true, .cursor = false, .route = .external_layer, .live = true, .want = .layer_row },
        .{ .main = true, .cursor = false, .route = .external_layer, .live = false, .want = .layer_row },
        // An external root or unplaced grid: its window, or a pending capture.
        .{ .main = true, .cursor = false, .route = .external_root, .live = true, .want = .live_row },
        .{ .main = true, .cursor = false, .route = .external_root, .live = false, .want = .pending_row },
        .{ .main = true, .cursor = false, .route = .unplaced, .live = true, .want = .live_row },
        .{ .main = true, .cursor = false, .route = .unplaced, .live = false, .want = .pending_row },
        // A cursor update never replaces row contents, so it is never a layer row.
        .{ .cursor = true, .route = .main_layer, .live = true, .want = .live_cursor },
        .{ .cursor = true, .route = .external_layer, .live = true, .want = .live_cursor },
        .{ .cursor = true, .route = .external_layer, .live = false, .want = .pending_cursor },
        .{ .cursor = true, .route = .external_root, .live = true, .want = .live_cursor },
        .{ .cursor = true, .route = .external_root, .live = false, .want = .pending_cursor },
        .{ .cursor = true, .route = .unplaced, .live = false, .want = .pending_cursor },
        // zonvie_core.h: "When MAIN is not set, existing row contents must be
        // retained." Neither flag replaces a row on any route.
        .{ .cursor = false, .route = .main_layer, .live = true, .want = .retain_rows },
        .{ .cursor = false, .route = .external_layer, .live = false, .want = .retain_rows },
        .{ .cursor = false, .route = .external_root, .live = true, .want = .retain_rows },
        .{ .cursor = false, .route = .external_root, .live = false, .want = .retain_rows },
        .{ .cursor = false, .route = .unplaced, .live = false, .want = .retain_rows },
    };
    for (cases) |cs| {
        try std.testing.expectEqual(cs.want, helpers.externalRowDisposition(.{
            .main = cs.main,
            .cursor = cs.cursor,
            .route = cs.route,
            .live_window = cs.live,
        }));
    }
}

test "main row disposition follows the on_vertices_row contract" {
    const D = helpers.MainRowDisposition;
    const Case = struct { main: bool, row_start: u32, row_count: u32, vert_count: usize, rows: u32, cols: u32, want: D };
    const cases = [_]Case{
        // "When MAIN is not set, existing row contents must be retained."
        .{ .main = false, .row_start = 0, .row_count = 1, .vert_count = 6, .rows = 4, .cols = 10, .want = .retain_rows },
        .{ .main = false, .row_start = 0, .row_count = 0, .vert_count = 0, .rows = 0, .cols = 0, .want = .retain_rows },
        // Layout-only zero-cell transition: row_count 0, no verts, a zero dimension.
        .{ .main = true, .row_start = 0, .row_count = 0, .vert_count = 0, .rows = 0, .cols = 10, .want = .layout_only },
        .{ .main = true, .row_start = 0, .row_count = 0, .vert_count = 0, .rows = 4, .cols = 0, .want = .layout_only },
        .{ .main = true, .row_start = 0, .row_count = 0, .vert_count = 0, .rows = 0, .cols = 0, .want = .layout_only },
        // Both dimensions non-zero: not a zero-cell layout.
        .{ .main = true, .row_start = 0, .row_count = 0, .vert_count = 0, .rows = 4, .cols = 10, .want = .no_row },
        // total_rows is authoritative: a row outside it is not row content.
        .{ .main = true, .row_start = 4, .row_count = 1, .vert_count = 6, .rows = 4, .cols = 10, .want = .out_of_range },
        .{ .main = true, .row_start = 9, .row_count = 0, .vert_count = 0, .rows = 4, .cols = 10, .want = .out_of_range },
        // No row count yet (first seed): a row payload is still row content.
        .{ .main = true, .row_start = 0, .row_count = 1, .vert_count = 6, .rows = 0, .cols = 10, .want = .single_row },
        .{ .main = true, .row_start = 3, .row_count = 1, .vert_count = 6, .rows = 4, .cols = 10, .want = .single_row },
        // An empty row is still a row: it replaces the old contents.
        .{ .main = true, .row_start = 0, .row_count = 1, .vert_count = 0, .rows = 4, .cols = 10, .want = .single_row },
        .{ .main = true, .row_start = 0, .row_count = 2, .vert_count = 12, .rows = 4, .cols = 10, .want = .multi_row },
    };
    for (cases) |cs| {
        try std.testing.expectEqual(cs.want, helpers.mainRowDisposition(.{
            .main = cs.main,
            .row_start = cs.row_start,
            .row_count = cs.row_count,
            .vert_count = cs.vert_count,
            .total_rows = cs.rows,
            .total_cols = cs.cols,
        }));
    }
}

// --- back-buffer damage queue ---

const Damage = helpers.BackDamageQueue(TestRect, 4, 64);

fn tr(l: i32, t: i32, r: i32, b: i32) TestRect {
    return .{ .left = l, .top = t, .right = r, .bottom = b };
}

test "back damage: a new queue owes every buffer a full copy" {
    const q = Damage{};
    for (q.full) |f| try std.testing.expect(f);
}

test "back damage: overlapping rects merge transitively into one" {
    var q = Damage{};
    q.clear(0);
    // Two disjoint rects, then one that bridges them.
    q.queue(&.{ tr(0, 0, 10, 10), tr(20, 0, 30, 10) }, false, 1, 100, 100);
    try std.testing.expectEqual(@as(usize, 2), q.pending(0).len);
    q.queue(&.{tr(5, 0, 25, 10)}, false, 1, 100, 100);
    try std.testing.expectEqualSlices(TestRect, &.{tr(0, 0, 30, 10)}, q.pending(0));
}

test "back damage: rects that touch without overlapping merge into one" {
    // Two adjacent full-width row spans share a whole edge: their union is
    // exact, and they become one span.
    var q = Damage{};
    q.clear(0);
    q.queue(&.{ tr(0, 0, 100, 10), tr(0, 10, 100, 20) }, false, 1, 100, 100);
    try std.testing.expectEqualSlices(TestRect, &.{tr(0, 0, 100, 20)}, q.pending(0));
}

test "back damage: only the first buffer_count buffers are queued" {
    var q = Damage{};
    for (0..4) |i| q.clear(i);
    q.queue(&.{tr(0, 0, 10, 10)}, false, 2, 100, 100);
    try std.testing.expectEqual(@as(usize, 1), q.pending(0).len);
    try std.testing.expectEqual(@as(usize, 1), q.pending(1).len);
    try std.testing.expectEqual(@as(usize, 0), q.pending(2).len);
}

test "back damage: the 65th disjoint rect promotes the buffer to a full copy" {
    var q = Damage{};
    q.clear(0);
    var i: i32 = 0;
    while (i < 64) : (i += 1) q.queue(&.{tr(i * 3, 0, i * 3 + 1, 1)}, false, 1, 1000, 10);
    try std.testing.expect(!q.full[0]);
    try std.testing.expectEqual(@as(usize, 64), q.pending(0).len);
    q.queue(&.{tr(500, 5, 501, 6)}, false, 1, 1000, 10);
    try std.testing.expect(q.full[0]);
    try std.testing.expectEqual(@as(usize, 0), q.pending(0).len);
}

test "back damage: a rect that clamps to nothing makes every queued buffer full" {
    var q = Damage{};
    for (0..4) |i| q.clear(i);
    q.queue(&.{ tr(0, 0, 10, 10), tr(200, 200, 300, 300) }, false, 3, 100, 100);
    try std.testing.expect(q.full[0] and q.full[1] and q.full[2]);
    try std.testing.expect(!q.full[3]);
}

test "back damage: rects clamp to the target" {
    try std.testing.expectEqual(@as(?TestRect, tr(0, 0, 100, 50)), Damage.clampRect(tr(-5, -5, 120, 50), 100, 80));
    try std.testing.expectEqual(@as(?TestRect, null), Damage.clampRect(tr(10, 10, 10, 20), 100, 80));
}

test "back damage: a full queue request drops the buffers' rects" {
    var q = Damage{};
    q.clear(0);
    q.queue(&.{tr(0, 0, 10, 10)}, false, 1, 100, 100);
    q.queue(&.{}, true, 1, 100, 100);
    try std.testing.expect(q.full[0]);
    try std.testing.expectEqual(@as(usize, 0), q.pending(0).len);
}

// --- content viewport scissor ---

test "content scissor is the whole viewport without a dirty rect" {
    try std.testing.expectEqual(tr(10, 20, 110, 70), helpers.contentScissor(TestRect, 10, 20, 100, 50, null));
}

test "content scissor translates a dirty rect into render-target space" {
    try std.testing.expectEqual(tr(15, 25, 40, 45), helpers.contentScissor(TestRect, 10, 20, 100, 50, tr(5, 5, 30, 25)));
}

test "content scissor clamps a dirty rect past the viewport's right and bottom edges" {
    try std.testing.expectEqual(tr(15, 25, 110, 70), helpers.contentScissor(TestRect, 10, 20, 100, 50, tr(5, 5, 500, 500)));
}

test "content scissor clamps a negative dirty origin to the render target's origin, not the viewport's" {
    // A dirty rect left of the viewport keeps the viewport-relative offset
    // down to the target's own origin.
    try std.testing.expectEqual(tr(0, 0, 40, 45), helpers.contentScissor(TestRect, 10, 20, 100, 50, tr(-30, -30, 30, 25)));
    try std.testing.expectEqual(tr(5, 15, 40, 45), helpers.contentScissor(TestRect, 10, 20, 100, 50, tr(-5, -5, 30, 25)));
}

test "a decorated surface presents a full frame when metrics held" {
    const g = helpers.presentGate(helpers.decoratedPresentGateInputs(true, false));
    try std.testing.expectEqual(helpers.PresentVerdict.present, g.verdict);
    try std.testing.expect(g.full);
}

test "a decorated surface drawn across a metrics change is refused" {
    // The border, icon, and cell size are read live during the draw, while
    // the vertices come from the committed set; a metrics change in between
    // mixes the two in one frame.
    const g = helpers.presentGate(helpers.decoratedPresentGateInputs(false, false));
    try std.testing.expectEqual(helpers.PresentVerdict.refuse, g.verdict);
}

test "pending scroll accumulates same-region shifts" {
    const r = helpers.accumulatePendingScroll(-32, -16, -2, -1).?;
    try std.testing.expectEqual(@as(i32, -48), r.dy_px);
    try std.testing.expectEqual(@as(i32, -3), r.vb_shift);
}

test "pending scroll that would overflow asks for a full paint instead" {
    // A minimized window never paints, so same-region scrolls accumulate
    // without bound; an i32 wrap would blit by a garbage offset.
    try std.testing.expect(helpers.accumulatePendingScroll(std.math.maxInt(i32), 1, 0, 0) == null);
    try std.testing.expect(helpers.accumulatePendingScroll(0, 0, std.math.minInt(i32), -1) == null);
}

test "pending scroll never stores a shift the paint cannot negate" {
    // app.zig negates vb_shift_rows; -minInt(i32) traps.
    try std.testing.expect(helpers.accumulatePendingScroll(0, 0, std.math.minInt(i32) + 1, -1) == null);
    try std.testing.expect(helpers.accumulatePendingScroll(std.math.minInt(i32) + 1, -1, 0, 0) == null);
}

// Viewport-local top of a root row's slot drawn at `row` with a smooth-scroll
// offset: what D3D clips against [0, viewport height].
fn rootRowLocalTopPx(shift: helpers.RootRowShift, origin_row: i32, h_px: i32, ease_offset_px: f32) f32 {
    return @as(f32, @floatFromInt(origin_row * h_px)) + shift.transform_dy_px + ease_offset_px;
}

test "a root row lands on its own row whether or not it eases" {
    for ([_]bool{ false, true }) |eased| {
        const s = helpers.rootRowShift(@floatFromInt(-3 * row_h_px), eased);
        try std.testing.expectEqual(@as(f32, -60), s.viewport_dy_px + s.transform_dy_px);
    }
    // At rest the root keeps its viewport shift; only an eased row moves it
    // into the transform.
    try std.testing.expectEqual(@as(f32, -60), helpers.rootRowShift(-60, false).viewport_dy_px);
    try std.testing.expectEqual(@as(f32, 0), helpers.rootRowShift(-60, true).viewport_dy_px);
}

test "an eased root row inside the grid is never outside its viewport" {
    // Every slot origin, every row it may have moved to, every offset up to
    // the ease's cap in either direction: wherever the row is drawn inside
    // the grid, the viewport it is drawn under must hold it, or D3D clips it
    // in whole-row bands the scissor cannot explain.
    const rows: i32 = 12;
    const grid_h_px: f32 = @floatFromInt(rows * row_h_px);
    const cap_px: i32 = 8 * row_h_px;
    var origin: i32 = 0;
    while (origin < rows) : (origin += 1) {
        var row: i32 = 0;
        while (row < rows) : (row += 1) {
            var off: i32 = -cap_px;
            while (off <= cap_px) : (off += 5) {
                const offset_px: f32 = @floatFromInt(off);
                const row_top_px: f32 = @floatFromInt(row * row_h_px);
                const drawn_top = row_top_px + offset_px;
                if (drawn_top < 0 or drawn_top + @as(f32, @floatFromInt(row_h_px)) > grid_h_px) continue;
                const s = helpers.rootRowShift(@floatFromInt((row - origin) * row_h_px), true);
                const local = rootRowLocalTopPx(s, origin, row_h_px, offset_px);
                try std.testing.expect(local >= 0);
                try std.testing.expect(local + @as(f32, @floatFromInt(row_h_px)) <= grid_h_px);
            }
        }
    }
}

test "a shifted viewport clips an eased edge slot" {
    // Why eased rows leave the viewport alone: the last row's slot, moved up
    // three rows and eased back down by them, is drawn inside the grid but
    // past the bottom of a viewport shifted with it.
    const rows: i32 = 12;
    const s = helpers.rootRowShift(@floatFromInt(-3 * row_h_px), false);
    const local = rootRowLocalTopPx(s, rows - 1, row_h_px, @floatFromInt(3 * row_h_px));
    try std.testing.expect(local + @as(f32, @floatFromInt(row_h_px)) > @as(f32, @floatFromInt(rows * row_h_px)));
}

test "a layer row is reset before it is drawn, unless it composites over what is beneath" {
    const clears = helpers.layerRowClearsFirst;
    // An opaque surface resets only a row the core emptied.
    try std.testing.expect(!clears(.{ .opacity = 1.0, .blur_enabled = false, .row_is_empty = false, .easing = false, .layer_is_translucent = false }));
    try std.testing.expect(clears(.{ .opacity = 1.0, .blur_enabled = false, .row_is_empty = true, .easing = false, .layer_is_translucent = false }));
    // A translucent surface resets every row.
    try std.testing.expect(clears(.{ .opacity = 0.8, .blur_enabled = false, .row_is_empty = false, .easing = false, .layer_is_translucent = false }));
    try std.testing.expect(clears(.{ .opacity = 1.0, .blur_enabled = true, .row_is_empty = false, .easing = false, .layer_is_translucent = false }));
    // An eased row is reset with its region, not on its own.
    try std.testing.expect(!clears(.{ .opacity = 0.8, .blur_enabled = true, .row_is_empty = true, .easing = true, .layer_is_translucent = false }));
    // A translucent layer never resets: that would erase the layers its
    // blended backgrounds composite over.
    for ([_]f32{ 1.0, 0.8 }) |opacity| for ([_]bool{ false, true }) |blur| for ([_]bool{ false, true }) |empty| {
        try std.testing.expect(!clears(.{ .opacity = opacity, .blur_enabled = blur, .row_is_empty = empty, .easing = false, .layer_is_translucent = true }));
    };
}

test "scrollbarTakesPointer: always mode always, otherwise only while drawn" {
    const takes = helpers.scrollbarTakesPointer;
    try std.testing.expect(takes(true, 0.0));
    try std.testing.expect(takes(true, 1.0));
    try std.testing.expect(!takes(false, 0.0));
    try std.testing.expect(!takes(false, 0.001));
    try std.testing.expect(takes(false, 0.15));
    try std.testing.expect(takes(false, 1.0));
}

/// The bars' chrome at 1x: 12 px thick, 2 px margins, a 20 px shortest knob.
const bar_chrome: helpers.ScrollbarChromePx = .{ .thickness_px = 12, .margin_px = 2, .min_knob_px = 20 };

test "scrollbarTrackPx: the vertical track runs down the right edge, the horizontal one along the bottom" {
    const track = helpers.scrollbarTrackPx;
    try std.testing.expectEqual(@as(f32, 16), bar_chrome.stripPx());

    const v = track(.vertical, 800, 600, .{}, bar_chrome);
    try std.testing.expectEqual(helpers.ScrollbarTrackPx{ .left = 786, .top = 2, .right = 798, .bottom = 598 }, v);
    const h = track(.horizontal, 800, 600, .{}, bar_chrome);
    try std.testing.expectEqual(helpers.ScrollbarTrackPx{ .left = 2, .top = 586, .right = 798, .bottom = 598 }, h);

    // The vertical bar ends above the horizontal bar's strip, and the
    // horizontal one left of a "column" vertical bar's: the two never share
    // a pixel.
    const v_above = track(.vertical, 800, 600, .{ .top = 32, .bottom = 16 }, bar_chrome);
    try std.testing.expectEqual(helpers.ScrollbarTrackPx{ .left = 786, .top = 34, .right = 798, .bottom = 582 }, v_above);
    const h_beside = track(.horizontal, 800, 600, .{ .left = 200, .right = 16 }, bar_chrome);
    try std.testing.expectEqual(helpers.ScrollbarTrackPx{ .left = 202, .top = 586, .right = 782, .bottom = 598 }, h_beside);
    try std.testing.expect(v_above.bottom <= h_beside.top);
    try std.testing.expect(h_beside.right <= v_above.left);

    // In an editor card both stand inside its margin.
    const h_card = track(.horizontal, 800, 600, .{ .left = 12, .right = 12, .bottom = 6 }, bar_chrome);
    try std.testing.expectEqual(helpers.ScrollbarTrackPx{ .left = 14, .top = 580, .right = 786, .bottom = 592 }, h_card);
}

test "scrollbarTrackDamageRect: whole pixels inside the client, null where no pixel is left" {
    const damage = helpers.scrollbarTrackDamageRect;
    const track = helpers.scrollbarTrackPx;
    try std.testing.expectEqual(
        TestRect{ .left = 786, .top = 2, .right = 798, .bottom = 598 },
        damage(TestRect, track(.vertical, 800, 600, .{}, bar_chrome), 800, 600).?,
    );
    try std.testing.expectEqual(
        TestRect{ .left = 2, .top = 586, .right = 798, .bottom = 598 },
        damage(TestRect, track(.horizontal, 800, 600, .{}, bar_chrome), 800, 600).?,
    );
    // Fractional chrome (1.25x): floor the near edge, ceil the far one.
    const chrome_125: helpers.ScrollbarChromePx = .{ .thickness_px = 15, .margin_px = 2.5, .min_knob_px = 25 };
    try std.testing.expectEqual(
        TestRect{ .left = 2, .top = 582, .right = 798, .bottom = 598 },
        damage(TestRect, track(.horizontal, 800, 600, .{}, chrome_125), 800, 600).?,
    );
    // A client shorter than the strip: the track is cut at the client's top.
    try std.testing.expectEqual(
        TestRect{ .left = 2, .top = 0, .right = 798, .bottom = 8 },
        damage(TestRect, track(.horizontal, 800, 10, .{}, bar_chrome), 800, 10).?,
    );
    // No pixel left: a client the margins use up, insets wider than the
    // client, an empty client.
    try std.testing.expect(damage(TestRect, track(.horizontal, 4, 600, .{}, bar_chrome), 4, 600) == null);
    try std.testing.expect(damage(TestRect, track(.horizontal, 800, 600, .{ .left = 500, .right = 400 }, bar_chrome), 800, 600) == null);
    try std.testing.expect(damage(TestRect, track(.vertical, 800, 2, .{}, bar_chrome), 800, 2) == null);
    try std.testing.expect(damage(TestRect, track(.horizontal, 0, 0, .{}, bar_chrome), 0, 0) == null);
}

test "scrollbarGeometry: the knob stays inside the track at both ends of the travel" {
    const geometry = helpers.scrollbarGeometry;
    const h_track = helpers.scrollbarTrackPx(.horizontal, 800, 600, .{}, bar_chrome);

    // A quarter of the content shown, at the left end.
    const left = geometry(.horizontal, h_track, true, 0.25, 0.0, 20);
    try std.testing.expect(left.is_scrollable);
    try std.testing.expectEqual(@as(f32, 2), left.knob_start);
    try std.testing.expectEqual(@as(f32, 2 + 199), left.knob_end);
    try std.testing.expectEqual(@as(f32, 796 - 199), left.knobTravelPx());
    // At the right end the knob ends where the track does.
    const right = geometry(.horizontal, h_track, true, 0.25, 1.0, 20);
    try std.testing.expectEqual(@as(f32, 798), right.knob_end);
    try std.testing.expectEqual(@as(f32, 798 - 199), right.knob_start);
    // A view scrolled past its content reports a position the core clamps
    // to 1; a raw value past either end is clamped here too.
    try std.testing.expectEqual(right, geometry(.horizontal, h_track, true, 0.25, 3.5, 20));
    try std.testing.expectEqual(left, geometry(.horizontal, h_track, true, 0.25, -1.0, 20));
    // The knob is across the track's whole thickness, less its inset.
    try std.testing.expectEqual([4]f32{ 2, 586, 201, 598 }, left.knobRectPx(0));
    try std.testing.expectEqual([4]f32{ 2, 587, 201, 597 }, left.knobRectPx(1));

    // A sliver of the content shown: the knob keeps its shortest length.
    const sliver = geometry(.horizontal, h_track, true, 0.001, 0.5, 20);
    try std.testing.expectEqual(@as(f32, 20), sliver.knob_end - sliver.knob_start);
    try std.testing.expectEqual(@as(f32, 2 + (796 - 20) / 2), sliver.knob_start);

    // The vertical bar is the same rule along y.
    const v_track = helpers.scrollbarTrackPx(.vertical, 800, 600, .{}, bar_chrome);
    const bottom = geometry(.vertical, v_track, true, 0.5, 1.0, 20);
    try std.testing.expectEqual(@as(f32, 598), bottom.knob_end);
    try std.testing.expectEqual(@as(f32, 598 - 298), bottom.knob_start);
    try std.testing.expectEqual([4]f32{ 787, 300, 797, 598 }, bottom.knobRectPx(1));
}

test "scrollbarGeometry: nothing scrollable and a tiny client leave a knob that spans the track" {
    const geometry = helpers.scrollbarGeometry;
    const h_track = helpers.scrollbarTrackPx(.horizontal, 800, 600, .{}, bar_chrome);
    // Nothing scrolls sideways (the longest line fits, or 'wrap').
    const still = geometry(.horizontal, h_track, false, 1.0, 0.0, 20);
    try std.testing.expect(!still.is_scrollable);
    try std.testing.expectEqual(@as(f32, 2), still.knob_start);
    try std.testing.expectEqual(@as(f32, 798), still.knob_end);
    try std.testing.expectEqual(@as(f32, 0), still.knobTravelPx());

    // A track shorter than the shortest knob: the knob is the track, with
    // no travel, and still inside it.
    const short = geometry(.horizontal, helpers.scrollbarTrackPx(.horizontal, 20, 600, .{}, bar_chrome), true, 0.25, 1.0, 20);
    try std.testing.expect(short.is_scrollable);
    try std.testing.expectEqual(@as(f32, 2), short.knob_start);
    try std.testing.expectEqual(@as(f32, 18), short.knob_end);
    try std.testing.expectEqual(@as(f32, 0), short.knobTravelPx());

    // A client the margins use up has no track: not scrollable.
    const gone = geometry(.horizontal, helpers.scrollbarTrackPx(.horizontal, 4, 600, .{}, bar_chrome), true, 0.25, 0.5, 20);
    try std.testing.expect(!gone.is_scrollable);
    try std.testing.expectEqual(helpers.ScrollbarHit.none, helpers.scrollbarHit(gone, true, 2, 590));
}

test "scrollbarHit: the knob, the track on either side of it, and nothing outside the track" {
    const hit = helpers.scrollbarHit;
    const Hit = helpers.ScrollbarHit;
    const h_track = helpers.scrollbarTrackPx(.horizontal, 800, 600, .{}, bar_chrome);
    // Knob over x 300.5 .. 499.5.
    const geom = helpers.scrollbarGeometry(.horizontal, h_track, true, 0.25, 0.5, 20);
    try std.testing.expectEqual(Hit.knob, hit(geom, false, 400, 590));
    try std.testing.expectEqual(Hit.knob, hit(geom, false, 301, 586));
    try std.testing.expectEqual(Hit.track_before, hit(geom, false, 300, 590));
    try std.testing.expectEqual(Hit.track_before, hit(geom, false, 2, 598));
    try std.testing.expectEqual(Hit.track_after, hit(geom, false, 500, 590));
    try std.testing.expectEqual(Hit.track_after, hit(geom, false, 798, 590));
    // The margins and the grid above the strip are not the track.
    try std.testing.expectEqual(Hit.none, hit(geom, false, 1, 590));
    try std.testing.expectEqual(Hit.none, hit(geom, false, 799, 590));
    try std.testing.expectEqual(Hit.none, hit(geom, false, 400, 585));
    try std.testing.expectEqual(Hit.none, hit(geom, false, 400, 599));

    // The vertical bar reads y.
    const v_geom = helpers.scrollbarGeometry(.vertical, helpers.scrollbarTrackPx(.vertical, 800, 600, .{}, bar_chrome), true, 0.5, 0.0, 20);
    try std.testing.expectEqual(Hit.knob, hit(v_geom, false, 790, 100));
    try std.testing.expectEqual(Hit.track_after, hit(v_geom, false, 790, 400));
    try std.testing.expectEqual(Hit.none, hit(v_geom, false, 400, 100));
}

test "scrollbarHit: with nothing to scroll, the track is the bar's in always mode only" {
    const hit = helpers.scrollbarHit;
    const Hit = helpers.ScrollbarHit;
    for ([_]helpers.ScrollbarAxis{ .vertical, .horizontal }) |axis| {
        const geom = helpers.scrollbarGeometry(axis, helpers.scrollbarTrackPx(axis, 800, 600, .{}, bar_chrome), false, 1.0, 0.0, 20);
        const x: i32 = if (axis == .vertical) 790 else 400;
        const y: i32 = if (axis == .vertical) 300 else 590;
        try std.testing.expectEqual(Hit.knob, hit(geom, true, x, y));
        try std.testing.expectEqual(Hit.none, hit(geom, true, 400, 300));
        try std.testing.expectEqual(Hit.none, hit(geom, false, x, y));
    }
    // No viewport yet: there is no track.
    try std.testing.expectEqual(Hit.none, hit(helpers.ScrollbarGeometry.none, true, 0, 0));
}

test "scrollbarDragRatio: the grabbed point of the knob stays under the pointer" {
    const ratio = helpers.scrollbarDragRatio;
    const h_track = helpers.scrollbarTrackPx(.horizontal, 800, 600, .{}, bar_chrome);
    // Knob 199 px long on a 796 px track: 597 px of travel from x = 2.
    const geom = helpers.scrollbarGeometry(.horizontal, h_track, true, 0.25, 0.0, 20);
    // Grabbed 50 px into the knob.
    try std.testing.expectEqual(@as(f64, 0.0), ratio(geom, 52, 50).?);
    try std.testing.expectEqual(@as(f64, 1.0), ratio(geom, 2 + 597 + 50, 50).?);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), ratio(geom, 2 + 298.5 + 50, 50).?, 1e-6);
    // Past either end of the travel the ratio is clamped.
    try std.testing.expectEqual(@as(f64, 0.0), ratio(geom, -400, 50).?);
    try std.testing.expectEqual(@as(f64, 1.0), ratio(geom, 5000, 50).?);

    // No travel: nothing scrollable, or a knob that fills the track.
    try std.testing.expect(ratio(helpers.scrollbarGeometry(.horizontal, h_track, false, 1.0, 0.0, 20), 400, 0) == null);
    try std.testing.expect(ratio(helpers.scrollbarGeometry(.horizontal, h_track, true, 1.0, 0.0, 20), 400, 0) == null);
    const short = helpers.scrollbarGeometry(.horizontal, helpers.scrollbarTrackPx(.horizontal, 20, 600, .{}, bar_chrome), true, 0.25, 0.0, 20);
    try std.testing.expect(ratio(short, 10, 0) == null);
}

test "hscrollbarStripContains: the whole band under the grid, drawn or not, and the corner under a column bar" {
    const in_strip = helpers.hscrollbarStripContains;
    // The band is y 584 .. 599 of a 600 px client.
    try std.testing.expect(in_strip(800, 600, .{}, 0, bar_chrome, 400, 584));
    try std.testing.expect(in_strip(800, 600, .{}, 0, bar_chrome, 400, 599));
    try std.testing.expect(in_strip(800, 600, .{}, 0, bar_chrome, 0, 590));
    try std.testing.expect(in_strip(800, 600, .{}, 0, bar_chrome, 799, 590));
    // The margins are the strip's too, though no track is there.
    try std.testing.expect(in_strip(800, 600, .{}, 0, bar_chrome, 1, 585));
    // The last grid row above it is not.
    try std.testing.expect(!in_strip(800, 600, .{}, 0, bar_chrome, 400, 583));
    try std.testing.expect(!in_strip(800, 600, .{}, 0, bar_chrome, 400, 600));

    // Beside a left sidebar and a "column" vertical bar: the sidebar keeps
    // its points, the corner under the vertical bar's strip is the band's.
    const lane: helpers.ScrollbarLanePx = .{ .left = 200, .right = 16 };
    try std.testing.expect(!in_strip(800, 600, lane, 16, bar_chrome, 199, 590));
    try std.testing.expect(in_strip(800, 600, lane, 16, bar_chrome, 200, 590));
    try std.testing.expect(in_strip(800, 600, lane, 16, bar_chrome, 790, 590));
    try std.testing.expect(!in_strip(800, 600, lane, 0, bar_chrome, 790, 590));

    // In an editor card the band stands above the card's margin.
    const card: helpers.ScrollbarLanePx = .{ .left = 12, .right = 12, .bottom = 6 };
    try std.testing.expect(!in_strip(800, 600, card, 0, bar_chrome, 400, 594));
    try std.testing.expect(in_strip(800, 600, card, 0, bar_chrome, 400, 593));
    try std.testing.expect(in_strip(800, 600, card, 0, bar_chrome, 400, 578));
    try std.testing.expect(!in_strip(800, 600, card, 0, bar_chrome, 400, 577));

    // A client shorter than the strip is all strip.
    try std.testing.expect(in_strip(800, 10, .{}, 0, bar_chrome, 400, 0));
}

const h_region: core.hscroll_ease.Region = .{ .row = 1, .rows = 20, .col = 4, .cols = 40 };

fn hShift(cols_delta: i32) helpers.HShiftDamage {
    return .{ .shift = .{ .cols_delta = cols_delta, .region = h_region } };
}

test "mergeHShift: shifts of one text area add up, anything else lands at once" {
    // Nothing incoming keeps what was there.
    try std.testing.expectEqual(helpers.HShiftDamage.none, helpers.mergeHShift(.none, .none));
    try std.testing.expectEqual(hShift(3), helpers.mergeHShift(hShift(3), .none));
    try std.testing.expectEqual(helpers.HShiftDamage.reset, helpers.mergeHShift(.reset, .none));
    // The first shift is taken as it is.
    try std.testing.expectEqual(hShift(3), helpers.mergeHShift(.none, hShift(3)));
    // Two flushes before one paint: the paint sees their sum.
    try std.testing.expectEqual(hShift(5), helpers.mergeHShift(hShift(3), hShift(2)));
    try std.testing.expectEqual(hShift(-1), helpers.mergeHShift(hShift(3), hShift(-4)));
    // Back where the painted rows are: nothing moved.
    try std.testing.expectEqual(helpers.HShiftDamage.none, helpers.mergeHShift(hShift(3), hShift(-3)));
    // The sum saturates instead of trapping.
    const max = std.math.maxInt(i32);
    try std.testing.expectEqual(hShift(max), helpers.mergeHShift(hShift(max), hShift(1)));
    // Another text area: the painted rows are not these rows moved sideways.
    var other = hShift(1);
    other.shift.region.col = 6;
    try std.testing.expectEqual(helpers.HShiftDamage.reset, helpers.mergeHShift(hShift(3), other));
    // A reset is sticky in either order, so a row shift and a sideways
    // shift in one flush snap whichever the core reports first.
    try std.testing.expectEqual(helpers.HShiftDamage.reset, helpers.mergeHShift(hShift(3), .reset));
    try std.testing.expectEqual(helpers.HShiftDamage.reset, helpers.mergeHShift(.reset, hShift(3)));
    try std.testing.expectEqual(helpers.HShiftDamage.reset, helpers.mergeHShift(.none, .reset));
}

fn hTerms(damage: helpers.HShiftDamage) helpers.HEaseTerms {
    return .{
        .damage = damage,
        .rows_moved = false,
        .animation = true,
        .grid_eases = true,
        .vertical_moving = false,
        .grid_rows = 21,
        .grid_cols = 44,
    };
}

test "hEaseAction: a shift seeds only a grid at rest that animates and holds the text area" {
    try std.testing.expectEqual(helpers.HEaseAction.keep, helpers.hEaseAction(hTerms(.none)));
    try std.testing.expectEqual(helpers.HEaseAction.reset, helpers.hEaseAction(hTerms(.reset)));
    try std.testing.expectEqual(helpers.HEaseAction.seed, helpers.hEaseAction(hTerms(hShift(2))));

    // A row shift, a clear or a resize wins over a shift and over nothing.
    var t = hTerms(hShift(2));
    t.rows_moved = true;
    try std.testing.expectEqual(helpers.HEaseAction.reset, helpers.hEaseAction(t));
    t = hTerms(.none);
    t.rows_moved = true;
    try std.testing.expectEqual(helpers.HEaseAction.reset, helpers.hEaseAction(t));

    // A shift that may not animate snaps.
    t = hTerms(hShift(2));
    t.animation = false;
    try std.testing.expectEqual(helpers.HEaseAction.reset, helpers.hEaseAction(t));
    t = hTerms(hShift(2));
    t.grid_eases = false;
    try std.testing.expectEqual(helpers.HEaseAction.reset, helpers.hEaseAction(t));
    t = hTerms(hShift(2));
    t.vertical_moving = true;
    try std.testing.expectEqual(helpers.HEaseAction.reset, helpers.hEaseAction(t));
    // The vertical ease moving alone does not stop an ease under way.
    t = hTerms(.none);
    t.vertical_moving = true;
    try std.testing.expectEqual(helpers.HEaseAction.keep, helpers.hEaseAction(t));

    // The text area ends exactly at the grid's last row and column: seeds.
    // One row or column short: the grid the paint holds is not the one the
    // shift was reported for.
    t = hTerms(hShift(2));
    t.grid_rows = 20;
    try std.testing.expectEqual(helpers.HEaseAction.reset, helpers.hEaseAction(t));
    t = hTerms(hShift(2));
    t.grid_cols = 43;
    try std.testing.expectEqual(helpers.HEaseAction.reset, helpers.hEaseAction(t));
}

test "hRegionRows: the text area's rows, cut to the rows the paint holds" {
    try std.testing.expectEqual([2]u32{ 1, 21 }, helpers.hRegionRows(h_region, 30));
    try std.testing.expectEqual([2]u32{ 1, 21 }, helpers.hRegionRows(h_region, 21));
    try std.testing.expectEqual([2]u32{ 1, 20 }, helpers.hRegionRows(h_region, 20));
    try std.testing.expectEqual([2]u32{ 1, 1 }, helpers.hRegionRows(h_region, 1));
    try std.testing.expectEqual([2]u32{ 0, 0 }, helpers.hRegionRows(h_region, 0));
    try std.testing.expectEqual([2]u32{ 0, 0 }, helpers.hRegionRows(.{}, 30));
}

fn hSpan(x0: i32, x1: i32) helpers.XSpanPx {
    return .{ .x0 = x0, .x1 = x1 };
}

test "hEasePassSpans: gutter, new rows, kept rows and the right margin partition the grid's columns" {
    // Text area x: [40, 440) of a grid 500 px wide at surface x 100.
    var e: core.hscroll_ease.HEase = .{};
    _ = e.seed(1, .{ .cols_delta = 3, .region = h_region }, 10, 6, .snap);
    var s = helpers.hEasePassSpans(e.passes(), 100, 100, 600);
    try std.testing.expectEqual(hSpan(100, 140), s.gutter_left);
    try std.testing.expectEqual(hSpan(140, 170), s.old);
    try std.testing.expectEqual(hSpan(170, 540), s.new);
    try std.testing.expectEqual(hSpan(540, 600), s.gutter_right);

    // The other way the strip opens at the right edge of the text area.
    e = .{};
    _ = e.seed(1, .{ .cols_delta = -2, .region = h_region }, 10, 6, .snap);
    s = helpers.hEasePassSpans(e.passes(), 100, 100, 600);
    try std.testing.expectEqual(hSpan(100, 140), s.gutter_left);
    try std.testing.expectEqual(hSpan(140, 520), s.new);
    try std.testing.expectEqual(hSpan(520, 540), s.old);
    try std.testing.expectEqual(hSpan(540, 600), s.gutter_right);

    // A grid cut by the surface: every span is cut with it, and one wholly
    // outside is empty.
    s = helpers.hEasePassSpans(e.passes(), 100, 150, 530);
    try std.testing.expect(s.gutter_left.empty());
    try std.testing.expectEqual(hSpan(150, 520), s.new);
    try std.testing.expectEqual(hSpan(520, 530), s.old);
    try std.testing.expect(s.gutter_right.empty());

    // At rest the new rows take the whole text area and nothing is kept.
    var now: i64 = 1;
    while (e.moving()) {
        now += std.time.ns_per_s / 60;
        e.tick(now);
    }
    s = helpers.hEasePassSpans(e.passes(), 100, 100, 600);
    try std.testing.expectEqual(hSpan(100, 140), s.gutter_left);
    try std.testing.expectEqual(hSpan(140, 540), s.new);
    try std.testing.expect(s.old.empty());
    try std.testing.expectEqual(hSpan(540, 600), s.gutter_right);

    // An inverted clip leaves nothing to draw.
    s = helpers.hEasePassSpans(e.passes(), 100, 600, 100);
    try std.testing.expect(s.gutter_left.empty() and s.new.empty() and s.old.empty() and s.gutter_right.empty());
}

test "cursorRidesHEase: only a cursor inside the text area's rows and columns moves with it" {
    // Text area: rows [1, 21), x [40, 440) at 10 px a cell.
    try std.testing.expect(helpers.cursorRidesHEase(1, 40, h_region, 10));
    try std.testing.expect(helpers.cursorRidesHEase(20, 439.5, h_region, 10));
    // The winbar row above and the row below.
    try std.testing.expect(!helpers.cursorRidesHEase(0, 40, h_region, 10));
    try std.testing.expect(!helpers.cursorRidesHEase(21, 40, h_region, 10));
    // The gutter and the column right of the text area.
    try std.testing.expect(!helpers.cursorRidesHEase(1, 39.5, h_region, 10));
    try std.testing.expect(!helpers.cursorRidesHEase(1, 440, h_region, 10));
    // No cell width, no text area.
    try std.testing.expect(!helpers.cursorRidesHEase(1, 40, h_region, 0));
    try std.testing.expect(!helpers.cursorRidesHEase(0, 0, .{}, 10));
}

test "horizontalScrollReportLevel: the bar measures the view, the animation alone takes the shift" {
    try std.testing.expectEqual(@as(c_int, 0), helpers.horizontalScrollReportLevel(false, false));
    try std.testing.expectEqual(@as(c_int, 1), helpers.horizontalScrollReportLevel(true, false));
    try std.testing.expectEqual(@as(c_int, 2), helpers.horizontalScrollReportLevel(false, true));
    try std.testing.expectEqual(@as(c_int, 1), helpers.horizontalScrollReportLevel(true, true));
}
