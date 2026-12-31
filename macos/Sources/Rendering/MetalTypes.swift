import AppKit
import Foundation
import Metal
import simd

struct Vertex {
    var position: simd_float2
    var texCoord: simd_float2
    var color: simd_float4
    var grid_id: Int64  // 1 = global grid, >1 = sub-grid (float window)
    var deco_flags: UInt32  // ZONVIE_DECO_* flags for decoration type
    var deco_phase: Float  // phase offset for undercurl (cell column position)
}

// DrawableSize struct matching Shaders.metal (for fragment shader clipping)
/// Allocation-free sparse set of row indices, shared by both surfaces.
///
/// The row list makes synchronization O(changed rows); the bitset prevents a
/// repeatedly updated row from growing that list. Capacity only ever grows, at
/// a `prepare` call, so the redraw/flush hot path reuses a high-water
/// allocation and never allocates. A surface that knows its ceiling up front
/// passes `preparedRows` and pays for the whole set at construction instead.
final class SparseRowSet {
    private(set) var rows: [UInt32] = []
    private var membership: [UInt64] = []
    private let rowLimit: Int
    private var preparedRowCount = 0

    init(rowLimit: Int, preparedRows: Int = 0) {
        self.rowLimit = rowLimit
        prepare(rowCount: preparedRows)
    }

    func prepare(rowCount: Int) {
        let target = min(rowLimit, max(0, rowCount))
        guard target > preparedRowCount else { return }
        let targetWords = (target + 63) / 64
        if targetWords > membership.count {
            membership.append(contentsOf: repeatElement(0, count: targetWords - membership.count))
        }
        rows.reserveCapacity(target)
        preparedRowCount = target
    }

    func insert(_ row: Int) {
        guard row >= 0, row < preparedRowCount else { return }
        let word = row >> 6
        let mask = UInt64(1) << UInt64(row & 63)
        guard membership[word] & mask == 0 else { return }
        membership[word] |= mask
        rows.append(UInt32(row))
    }

    func removeAll() {
        for storedRow in rows {
            let row = Int(storedRow)
            membership[row >> 6] &= ~(UInt64(1) << UInt64(row & 63))
        }
        rows.removeAll(keepingCapacity: true)
    }
}

/// After a commit published `committedIndex`, what every other buffer set owes
/// the next write that picks it up: the rows this commit changed, or a full
/// sync after a structural change. A set already owing a full sync records no
/// rows. Both surfaces keep this ledger for their root; it was written out in
/// each.
func recordCommittedRowMutation(
    stale: [SparseRowSet],
    needsFullSync: inout [Bool],
    committedIndex: Int,
    rows: some Sequence<Int>,
    structural: Bool
) {
    stale[committedIndex].removeAll()
    needsFullSync[committedIndex] = false
    if structural {
        for i in stale.indices where i != committedIndex {
            stale[i].removeAll()
            needsFullSync[i] = true
        }
        return
    }
    for row in rows {
        for i in stale.indices where i != committedIndex && !needsFullSync[i] {
            stale[i].insert(row)
        }
    }
}

/// A surface's three row sets each keep complete row metadata; a set that is
/// not committed needs only the rows changed since it last was, which spares a
/// one-row flush an O(totalRows) copy. Structural changes and a write set left
/// half-written fall back to a full copy. Both surfaces kept this pair of
/// arrays and the same three operations on it.
///
/// Prepared to the cap at construction. Growing on demand needed a main-queue
/// worker and a refusal path that escalated into an app-wide abort_flush, so
/// one external float's unprepared history stalled the main grid.
final class SurfaceRowSyncLedger {
    private let staleRows: [SparseRowSet] = (0..<3).map { _ in
        SparseRowSet(rowLimit: surfaceMaxRowBuffers, preparedRows: surfaceMaxRowBuffers)
    }
    private var needsFullSync = [false, false, false]

    /// Bring the write set `index` up to `src`.
    func sync(from src: SurfaceBufferSet, to dst: SurfaceBufferSet, index: Int, maxRowBuffers: Int) -> (mode: String, syncedRows: Int) {
        syncSurfaceWriteSetRowState(
            from: src,
            to: dst,
            staleRows: staleRows[index].rows,
            needsFullSync: needsFullSync[index],
            maxRowBuffers: maxRowBuffers
        )
    }

    /// The write set holds any prefix of an abandoned bracket: it cannot take
    /// part in sparse catch-up until fully overwritten.
    func abandon(_ index: Int) {
        needsFullSync[index] = true
        staleRows[index].removeAll()
    }

    /// Only a published write set advances the others' history.
    func recordCommit(committedIndex: Int, rows: some Sequence<Int>, structural: Bool) {
        recordCommittedRowMutation(
            stale: staleRows,
            needsFullSync: &needsFullSync,
            committedIndex: committedIndex,
            rows: rows,
            structural: structural
        )
    }
}

/// The drawable no longer matches the back buffer this surface keeps across
/// frames, so the frame it holds would be stretched. Nil when no back buffer
/// exists yet: the first frame is forced whole by `hasPresentedOnce` instead,
/// as is every frame after a reallocation. The main surface compared against
/// the size of its last DRAW, with a restore on bail; the back buffer is the
/// thing that actually holds the stale pixels.
func surfaceDrawableSizeChanged(backBufferSize: CGSize?, drawableSize: CGSize) -> Bool {
    guard let backBufferSize else { return false }
    return backBufferSize != drawableSize
}

/// The backing scale a surface assumes before its window tells it: the
/// Retina scale. Both surfaces had a fallback, 1.0 on one and 2.0 on the
/// other.
let surfaceFallbackBackingScale: CGFloat = 2.0

struct DrawableSize {
    var width: Float
    var height: Float
    var separatorFadePx: Float = 0
    var clipOriginX: Float = 0
    var clipOriginY: Float = 0
}

final class SurfaceRowBufferState {
    var buffers: [MTLBuffer?] = []
    var capacities: [Int] = []
    var counts: [Int] = []
    var dirtyRows: Set<Int> = []
    var usingRowBuffers: Bool = false



}

final class SurfaceRedrawScheduler {
    private let lock = NSLock()
    private var redrawPending = false
    private var pendingRedrawRect: NSRect? = nil

    func didDrawFrame() {
        lock.lock()
        pendingRedrawRect = nil
        redrawPending = false
        lock.unlock()
    }

    func requestRedraw(
        rect: NSRect?,
        bounds: NSRect,
        window: NSWindow?,
        perform: @escaping (NSRect) -> Void
    ) {
        lock.lock()

        if let rect {
            if let current = pendingRedrawRect {
                pendingRedrawRect = current.union(rect)
            } else {
                pendingRedrawRect = rect
            }
        } else {
            pendingRedrawRect = nil
        }

        if redrawPending {
            lock.unlock()
            return
        }
        redrawPending = true
        lock.unlock()

        let doPerform = { [weak self] in
            guard let self else { return }
            guard window != nil else {
                self.didDrawFrame()
                return
            }
            if window?.isMiniaturized == true {
                self.didDrawFrame()
                return
            }

            self.lock.lock()
            let redrawRect = self.pendingRedrawRect
            self.lock.unlock()
            perform(redrawRect ?? bounds)
        }

        if Thread.isMainThread {
            doPerform()
        } else {
            DispatchQueue.main.async(qos: .userInteractive, execute: doPerform)
        }
    }
}

/// A row that scrolled off a surface's edge, kept alive across the smooth
/// scroll so the vacated band shows the row that left.
///
/// By draw time the row is gone from the buffer sets: the slot remap rotates
/// it into the vacated band and Neovim writes the incoming row into that same
/// slot during the same flush. Hence a copy, taken before the slot is reused.
struct RetainedScrollRow {
    var buffer: MTLBuffer
    var count: Int
    var gridId: Int64
    /// Row the stored vertices were *built* for. The scroll fast path leaves
    /// vertices at their original row and compensates at draw time through
    /// rowSlotSourceRows, so after a few steps this is nowhere near the row
    /// the copy was taken from.
    var sourceRow: Int
    /// Row the copy must be displayed at, which walks off the edge of the grid
    /// (so it goes negative, or past the last row) as scrolling continues.
    var targetRow: Int
    /// Cell height the vertices were built for. A font or linespace change
    /// mid-ease invalidates their geometry.
    var cellHeightPx: Float
}

/// Retention of rows scrolled off a surface's edge, so the band a smooth
/// scroll opens shows the rows that left instead of the edge row's background
/// stretched across it (`pin_edges` in Shaders.metal).
///
/// Shared by the main surface and every external grid window: both capture
/// inside a flush bracket before the slots rotate, and both publish on commit
/// so a draw can never see a retained row ahead of the vertices it belongs to.
/// Only the copying differs, so that part stays with each surface.
///
/// Self-synchronising. Callers may hold their own lock across a call — this
/// class never calls back into them — but must then always take the two in
/// that order.
final class ScrollRetention {
    /// The ease covers at most a wheel event's worth of rows ('mousescroll'
    /// ver; zonvie_scroll_spring_seed), so the depth follows ver. Never below
    /// five: a held key at 60 rows/s trails the spring by ~4-4.5 rows, and a
    /// cap below that saturates every frame and passes arrival jitter through.
    static let minDepthRows = 5
    /// The spring's own cap (min(ver, 8) rows): a band no ease can open is
    /// never retained for.
    static let maxDepthRows = 8
    /// Round-robin over more buffers than can be live at once, so a capture
    /// never overwrites vertices a frame is still reading. Retained buffers
    /// are bound straight to the encoder and are not tracked by any in-flight
    /// counter, so ring size is the only thing keeping them alive.
    ///
    /// Both surfaces allow one frame in flight (their inflightSemaphore). The
    /// ring is sized for two, which leaves one frame's rows of slack. Pinned
    /// by ScrollRetentionTests' "ringSize must exceed the buffers that can be
    /// live at once".
    static let maxInFlightFrames = 2
    /// Windows that can hold a band at the same time. Enforced in `beginStep`,
    /// not merely assumed: the ring is the only thing keeping a retained buffer
    /// alive, so an unbounded grid count would wrap it onto rows a frame is
    /// still reading. Set to Neovim's own ceiling on a diff group (E96: at most
    /// eight buffers may have 'diff' set), so no diff can outgrow it; what is
    /// reachable in practice is four, and the spare slots cost only residency.
    static let maxRetainedGrids = 8
    /// Four sets can be live at once — one per in-flight frame, the published
    /// set, and the one being staged — each holding at most
    /// `maxRetainedGrids * maxDepthRows` rows. The fifth is spare because
    /// `ringNext` advances on every take whether or not the set it filled was
    /// ever drawn; sized exactly to the live count, the ring would wrap onto a
    /// slot still being read. No "several flushes per frame" factor: a
    /// published set replaced within a frame is released at once and pins
    /// nothing. `takeBuffer` walks every slot in turn, so the whole ring
    /// becomes resident after a few seconds of scrolling in ONE window — this
    /// is a memory figure, not a lazy cap.
    static let ringSize = (maxInFlightFrames + 3) * maxDepthRows * maxRetainedGrids

    struct Plan {
        let first: Int
        let count: Int
        /// Where the row that sits AGAINST the content edge ends up — the
        /// anchor the prune measures distance from.
        let pivotTargetRow: Int
    }

    private let device: MTLDevice
    private let lock = NSLock()
    private var ring: [MTLBuffer?] = []
    private var ringCaps: [Int] = []
    private var ringNext = 0
    /// Captured during a flush, published to `published` by `commit()`.
    private var staged: [RetainedScrollRow] = []
    private var stagedValid = false
    private var published: [RetainedScrollRow] = []
    /// Grids that have opened a step, least recent first. Bounds how many can
    /// hold rows at once — see `maxRetainedGrids`.
    private var stepOrder: [Int64] = []
    /// Grids the cap dropped rows for, since the caller last took them.
    private var evictedGrids: [Int64] = []
    private var depth = ScrollRetention.minDepthRows
    private var ver = 0

    init(device: MTLDevice) {
        self.device = device
    }

    // MARK: - Depth

    var depthRows: Int {
        lock.lock()
        defer { lock.unlock() }
        return depth
    }

    /// The depth a band this many rows wide is retained at.
    static func depthRows(forBandRows rows: Int) -> Int {
        min(max(rows, minDepthRows), maxDepthRows)
    }

    /// Raise the retention to cover a band this many rows wide, clamped to
    /// [`minDepthRows`, `maxDepthRows`].
    func setDepthRows(_ rows: Int) {
        let clamped = Self.depthRows(forBandRows: rows)
        lock.lock()
        depth = clamped
        ver = rows
        lock.unlock()
    }

    /// The 'mousescroll' ver the depth was last set from, unclamped: what
    /// decides whether a scroll is seeded (stageSurfaceEaseSeed).
    var mousescrollVer: Int {
        lock.lock()
        defer { lock.unlock() }
        return ver
    }

    // MARK: - Flush lifecycle

    /// Discard anything staged by a bracket that aborted instead of
    /// committing; publication only ever happens from a bracket's own commit.
    func beginFlush() {
        lock.lock()
        stagedValid = false
        staged.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    /// Publish this bracket's retention together with the vertices it belongs
    /// to. A retained row shown against pre-scroll content would draw the same
    /// line twice. Returns whether this bracket had staged anything, so the
    /// caller can publish its own per-step state on the same condition.
    @discardableResult
    func commit() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard stagedValid else { return false }
        stagedValid = false
        published.removeAll(keepingCapacity: true)
        published.append(contentsOf: staged)
        staged.removeAll(keepingCapacity: true)
        return true
    }

    func snapshotPublished() -> [RetainedScrollRow] {
        lock.lock()
        defer { lock.unlock() }
        return published
    }

    /// Drop published rows the caller can no longer place — typically a grid
    /// that is no longer displaced, whose retained row would be drawn one row
    /// off real content.
    func prunePublished(where shouldDrop: (RetainedScrollRow) -> Bool) {
        lock.lock()
        published.removeAll(where: shouldDrop)
        lock.unlock()
    }

    /// Drop the rows of every grid that is neither displaced now nor about to
    /// be. A published row fills the band a grid's sub-cell offset opens, so
    /// with no offset it would draw one row off real content — and its mere
    /// presence makes the grid's layer redraw every row (see
    /// `layerNeedsAllRows`). Hence every frame, not only the frames an ease
    /// happens to rebuild the offsets on.
    ///
    /// `seedGrids` names grids whose ease seed is committed but not yet spent.
    /// Seed and rows publish together while the offset they belong to is
    /// installed one main-thread step later, so a prune landing in between
    /// would empty the band of the ease that is about to start.
    ///
    /// No allocation: both lookups scan arrays the caller already owns.
    func pruneUndisplaced(
        offsets: [GridSurfaceRenderer.ScrollOffset],
        seedGrids: [(gridId: Int64, rowsDelta: Int)]
    ) {
        prunePublished { retained in
            !offsets.contains { Int64($0.grid_id) == retained.gridId }
                && !seedGrids.contains { $0.gridId == retained.gridId }
        }
    }

    /// Turn off the edge stretch of every grid in `offsets` whose band its
    /// published rows cover (see `coversBand`). One rule for every grid a
    /// surface displaces: an external surface asked it of its root only, so a
    /// float it hosts stretched its edge row over the rows it had retained.
    func releaseCoveredPins(_ offsets: inout [GridSurfaceRenderer.ScrollOffset], cellHeightNDC: Float) {
        releaseCoveredPins(&offsets) { _ in cellHeightNDC }
    }

    /// `cellHeightNDC` answers per grid: a grid drawn in its own font has
    /// its band measured in its own row height.
    func releaseCoveredPins(_ offsets: inout [GridSurfaceRenderer.ScrollOffset], cellHeightNDC: (Int32) -> Float) {
        for i in offsets.indices {
            let retained = publishedCount(gridId: Int64(offsets[i].grid_id))
            if retained > 0, Self.coversBand(
                retainedRows: retained,
                offsetNDC: offsets[i].offset_y,
                cellHeightNDC: cellHeightNDC(offsets[i].grid_id)
            ) {
                offsets[i].pin_edges = 0
            }
        }
    }

    func publishedCount(gridId: Int64) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return published.reduce(0) { $0 + ($1.gridId == gridId ? 1 : 0) }
    }

    // MARK: - Planning

    /// Which rows a step of `rowsDelta` takes out of [rowStart, rowEnd), cut
    /// down to the `depth` the retention can hold.
    ///
    /// Rows leaving through the top are the first `moved` of the region, and
    /// the band shows the LAST of them; leaving through the bottom they are
    /// the last `moved`, and the band shows the FIRST. A retained row at
    /// `targetRow = t` draws at screen row `t + o` for an offset of `o` rows,
    /// so at the top it is inside the band while `rowStart - o <= t <
    /// rowStart` — the row that survives longest as the finger consumes the
    /// offset is the one with the LARGEST target, `first + count - 1`. At the
    /// bottom the inequality flips and it is `first`.
    ///
    /// nil when the step replaces the whole region: every row the band could
    /// show is gone, so there is nothing worth easing.
    static func plan(rowStart: Int, rowEnd: Int, rowsDelta: Int, depth: Int) -> Plan? {
        let moved = abs(rowsDelta)
        guard moved > 0, moved < rowEnd - rowStart else { return nil }
        let count = min(moved, depth)
        guard count > 0 else { return nil }
        let first = rowsDelta > 0 ? rowStart + moved - count : rowEnd - moved
        let edgeAdjacent = rowsDelta > 0 ? first + count - 1 : first
        return Plan(first: first, count: count, pivotTargetRow: edgeAdjacent - rowsDelta)
    }

    /// The i-th row of a plan, ordered far-edge first: `stage` drops from the
    /// front, so the last row appended — the one against the content edge,
    /// which the band needs longest — is the last to be shed.
    static func planRow(_ plan: Plan, _ i: Int, rowsDelta: Int) -> Int {
        rowsDelta > 0 ? plan.first + i : plan.first + plan.count - 1 - i
    }

    /// Whether this many retained rows cover the whole band an offset opens.
    ///
    /// A grid whose band is covered must not also stretch its edge row's
    /// background across it: the stretch wins over the retained rows' own
    /// backgrounds, so the band would render one row's glyphs on its
    /// neighbour's background colour. Only when they cover the WHOLE band,
    /// though — a step whose row could not be retained (a row shared with an
    /// overlapping float, a jump past the depth) still moves the offset, and
    /// with the stretch also gone the uncovered part would show through as a
    /// gap, which is what the stretch is for.
    static func coversBand(retainedRows: Int, offsetNDC: Float, cellHeightNDC: Float) -> Bool {
        guard cellHeightNDC > 0 else { return false }
        let bandRows = Int(ceil(abs(offsetNDC) / cellHeightNDC - 0.001))
        return retainedRows >= bandRows
    }

    // MARK: - Credit arithmetic

    /// What a grid's sub-cell scroll offset becomes when Neovim reports that
    /// its content moved `rowsDelta` rows. `nil` means the offset settled on
    /// the cell grid and its entry should be dropped.
    ///
    /// Pure so it can be tested; the view owns the bookkeeping around it.
    ///
    /// - `heldPx` is the compensation currently being held, already including
    ///   any seed handed over when a bound window is first recognised.
    /// - `bookedRows` is what the gesture asked for and has not yet been
    ///   credited. Zero for a window the gesture merely drags along
    ///   ('scrollbind'), which is why `bound` is passed separately: the driving
    ///   window also runs its booking down to zero mid-gesture.
    static func creditedOffsetPx(
        heldPx: CGFloat,
        bookedRows: Int,
        rowsDelta: Int,
        rowHeightPx: CGFloat,
        stepRows: Int,
        bound: Bool,
        epsilonPx: CGFloat
    ) -> CGFloat? {
        let consumed = min(bookedRows, abs(rowsDelta))
        let creditedRows = bookedRows > 0 ? (rowsDelta < 0 ? -consumed : consumed) : rowsDelta
        var offset = heldPx + CGFloat(creditedRows) * rowHeightPx
        let stepPx = rowHeightPx * CGFloat(max(1, stepRows))
        if !bound {
            // Handing back what is held may overshoot zero by one step — the
            // allowance the lookahead runs on. A credit pushing AWAY from zero
            // is not handing anything back, so it may not deepen an offset that
            // already holds something.
            let deepens = heldPx == 0 || (offset < 0) == (heldPx < 0)
            let cap = deepens ? (heldPx == 0 ? stepPx : abs(heldPx)) : stepPx
            if abs(offset) > cap { offset = offset < 0 ? -cap : cap }
        } else if abs(offset) > stepPx {
            // A bound window books nothing, so its report is the only account
            // of how far it moved and must be allowed to deepen — bounded by
            // what the finger can consume before the next report lands.
            offset = offset < 0 ? -stepPx : stepPx
        }
        return abs(offset) < epsilonPx ? nil : offset
    }

    // MARK: - Capture

    /// Open a retention step: this grid's rows kept by earlier steps move
    /// `rowsDelta` further out of view, and the ones the ease can no longer
    /// show are dropped — rows past the clamp, and rows on the opposite edge
    /// after a direction reversal. Other grids are left alone; they lose their
    /// rows only to the `maxRetainedGrids` cap below. A step stages one or more
    /// rows, which is why this is separate from `stage`: rows of the same step
    /// must not displace each other.
    func beginStep(gridId: Int64, rowsDelta: Int, pivotTargetRow: Int) {
        lock.lock()
        // Seed from what is on screen before advancing it. Seeding after the
        // shift would reinstate the published rows at their old targetRow and
        // draw them a step behind the content.
        if !stagedValid {
            stagedValid = true
            staged.removeAll(keepingCapacity: true)
            staged.append(contentsOf: published)
            // Eviction takes a grid out of `staged` and out of the order, but
            // its rows leave `published` only at a commit — so a bracket that
            // aborts hands them back here for a grid the order no longer names,
            // and nothing would ever evict it again. Re-admit what the seed
            // brought, least-recent first, and drop names that hold nothing so
            // a live grid is never the victim in a ghost's place.
            stepOrder.removeAll { name in !staged.contains { $0.gridId == name } }
            for row in staged where !stepOrder.contains(row.gridId) {
                stepOrder.insert(row.gridId, at: 0)
            }
        }
        // Hold the ring's sizing assumption: rows are capped per grid, but a
        // `windo`/'scrollbind' group larger than `maxRetainedGrids` would wrap
        // the ring onto buffers a frame is still reading. The grid opening a
        // step is the one being scrolled now, so what is shed is least recent.
        stepOrder.removeAll { $0 == gridId }
        stepOrder.append(gridId)
        while stepOrder.count > Self.maxRetainedGrids {
            let dropped = stepOrder.removeFirst()
            staged.removeAll { $0.gridId == dropped }
            // Reported so the caller can forget it staged anything for this
            // grid: the row-scroll fast path stands down for a grid the
            // notification path already retained, and standing down for one
            // whose rows were just thrown away leaves its band empty AND
            // unretained.
            if !evictedGrids.contains(dropped) { evictedGrids.append(dropped) }
        }
        // Grid-scoped: 'scrollbind' (:vert diffsplit) scrolls two windows from
        // one gesture, each needing its own band. Shifting another grid's rows
        // here would move them a distance their content never travelled, and
        // dropping them would leave that window's band to the edge stretch.
        for i in staged.indices where staged[i].gridId == gridId {
            staged[i].targetRow -= rowsDelta
        }
        staged.removeAll {
            $0.gridId == gridId
                && (abs($0.targetRow - pivotTargetRow) >= depth
                    || ($0.targetRow - pivotTargetRow) * rowsDelta > 0)
        }
        lock.unlock()
    }

    /// Take the grids the cap has dropped rows for, clearing the record.
    /// Appends rather than replacing, so a caller can accumulate across steps.
    func takeEvictedGrids(into out: inout [Int64]) {
        lock.lock()
        defer { lock.unlock() }
        out.append(contentsOf: evictedGrids)
        evictedGrids.removeAll(keepingCapacity: true)
    }

    /// Grab the next ring slot with at least `needed` bytes.
    func takeBuffer(needed: Int) -> MTLBuffer? {
        lock.lock()
        defer { lock.unlock() }
        if ring.count != Self.ringSize {
            ring = Array(repeating: nil, count: Self.ringSize)
            ringCaps = Array(repeating: 0, count: Self.ringSize)
            ringNext = 0
        }
        let idx = ringNext
        ringNext = (idx + 1) % Self.ringSize
        if ring[idx] == nil || ringCaps[idx] < needed {
            // Rounded up to the next power of two so scrolling into
            // progressively wider rows converges after a few steps instead of
            // re-allocating on every widening — this runs inside the flush
            // bracket.
            var alloc = 4096
            while alloc < needed { alloc <<= 1 }
            let buf = device.makeBuffer(length: alloc, options: .storageModeShared)
            ring[idx] = buf
            ringCaps[idx] = buf == nil ? 0 : alloc
        }
        return ring[idx]
    }

    /// Append one row staged by the open step, clamping the set to the ease's
    /// reach. A step appends far-edge first (see `planRow`), so the
    /// drop-from-the-front clamp sheds what earlier steps left behind, then
    /// the rows furthest from the edge — the ones the band loses first as the
    /// finger consumes the offset.
    func stage(_ row: RetainedScrollRow) {
        lock.lock()
        staged.append(row)
        // Counted per grid: the depth is how far one band reaches, and two
        // windows scrolling together each get their own.
        var held = 0
        for candidate in staged where candidate.gridId == row.gridId { held += 1 }
        while held > depth, let oldest = staged.firstIndex(where: { $0.gridId == row.gridId }) {
            staged.remove(at: oldest)
            held -= 1
        }
        lock.unlock()
    }
}

/// Copy one outgoing row's retainable vertices into the retention ring: only
/// the vertices of `gridId` whose deco_flags carry `scrollableMask`
/// (DECO_SCROLLABLE — passed in because ScrollRetentionTests compiles this
/// file standalone, without the C header that defines it). Border and
/// margin-column cells (a float border's "│", a separator) do not carry the
/// flag, so the shader neither shifts them by the scroll offset nor marks them
/// for the fragment content clip; retained and translated to a targetRow they
/// would land statically on a margin row and persist in the back buffer.
/// Shared by GridSurfaceRenderer's grid_scroll capture and ExternalGridView's
/// pending-scroll capture, so both retain under one invariant: scrollable cells
/// of one grid, nothing else. nil when the row has nothing retainable (the band
/// then falls back to the edge stretch) or the ring has no buffer.
func copyRetainedScrollableRow(
    retention: ScrollRetention,
    srcBuf: MTLBuffer,
    vertexCount: Int,
    gridId: Int64,
    scrollableMask: UInt32
) -> (buffer: MTLBuffer, count: Int)? {
    let scrollable = scrollableMask
    let src = srcBuf.contents().bindMemory(to: Vertex.self, capacity: vertexCount)
    // Counted before a ring slot is taken, because taking one advances the
    // ring.
    var kept = 0
    for i in 0..<vertexCount where src[i].grid_id == gridId && (src[i].deco_flags & scrollable) != 0 {
        kept += 1
    }
    guard kept > 0 else { return nil }
    guard let dstBuf = retention.takeBuffer(needed: kept * MemoryLayout<Vertex>.stride) else { return nil }
    let dst = dstBuf.contents().bindMemory(to: Vertex.self, capacity: kept)
    var w = 0
    for i in 0..<vertexCount where src[i].grid_id == gridId && (src[i].deco_flags & scrollable) != 0 {
        dst[w] = src[i]
        w += 1
    }
    return (dstBuf, kept)
}

/// Copy one outgoing row's own scrollable vertices into the retention ring
/// and append it to the open step. A row with nothing to retain is skipped,
/// and the band falls back to the edge stretch. `readRow` is where the row
/// currently sits in `cs`, `targetRow` where it must be drawn; they differ by
/// more than rowsDelta once a replayed step has moved content the source set
/// has not caught up with. Both surfaces' grid-scroll captures run it.
func captureSurfaceRetainedRow(
    from cs: SurfaceBufferSet,
    gridId: Int64,
    readRow: Int,
    targetRow: Int,
    cellHeightPx: Float,
    retention: ScrollRetention,
    scrollableMask: UInt32
) {
    guard readRow >= 0, readRow < cs.rowLogicalToSlot.count else { return }
    let slot = cs.rowLogicalToSlot[readRow]
    guard slot >= 0, slot < cs.rowState.counts.count, slot < cs.rowState.buffers.count else { return }
    let vc = cs.rowState.counts[slot]
    guard vc > 0, let srcBuf = cs.rowState.buffers[slot] else { return }
    let sourceRow = slot < cs.rowSlotSourceRows.count ? cs.rowSlotSourceRows[slot] : readRow
    guard let copied = copyRetainedScrollableRow(
        retention: retention,
        srcBuf: srcBuf,
        vertexCount: vc,
        gridId: gridId,
        scrollableMask: scrollableMask
    ) else { return }
    retention.stage(RetainedScrollRow(
        buffer: copied.buffer,
        count: copied.count,
        gridId: gridId,
        sourceRow: sourceRow,
        targetRow: targetRow,
        cellHeightPx: cellHeightPx
    ))
}

/// The grid_scroll steps a surface consumed in brackets that did not commit,
/// kept so the next bracket can stage them again against the committed set.
///
/// Only `maxCapturable` steps that capture rows are kept (each takes ring
/// buffers). A step that is dropped, or that captures nothing, still moved its
/// grid's content, so its rows go to `leadShift`: every later capture of that
/// grid reads that much further into the committed set. Dropping a step loses
/// its retained rows, never its shift.
struct RetentionReplayLedger {
    struct Step: Equatable {
        let gridId: Int64
        var rowsDelta: Int
        let capturable: Bool
    }

    let maxCapturable: Int
    /// Oldest first. The first step, when there is one, is capturable.
    private(set) var steps: [Step] = []
    /// Per grid, rows moved by steps older than every entry of `steps`.
    private(set) var leadShift: [Int64: Int] = [:]

    init(maxCapturable: Int) {
        self.maxCapturable = maxCapturable
    }

    mutating func note(gridId: Int64, rowsDelta: Int, capturable: Bool) {
        if capturable {
            steps.append(Step(gridId: gridId, rowsDelta: rowsDelta, capturable: true))
        } else if steps.isEmpty {
            leadShift[gridId, default: 0] += rowsDelta
        } else if let last = steps.last, !last.capturable, last.gridId == gridId {
            steps[steps.count - 1].rowsDelta += rowsDelta
        } else {
            steps.append(Step(gridId: gridId, rowsDelta: rowsDelta, capturable: false))
        }
        var capturableCount = 0
        for step in steps where step.capturable { capturableCount += 1 }
        // The second bound keeps shift-only steps of alternating grids from
        // growing the list without limit.
        while capturableCount > maxCapturable || steps.count > maxCapturable * 8 {
            dropOldest()
            capturableCount -= 1
        }
    }

    /// Fold the oldest (capturable) step, and the shift-only steps it leaves
    /// at the front, into `leadShift`.
    private mutating func dropOldest() {
        guard !steps.isEmpty else { return }
        repeat {
            let first = steps.removeFirst()
            leadShift[first.gridId, default: 0] += first.rowsDelta
        } while steps.first.map({ !$0.capturable }) ?? false
    }

    mutating func removeAll() {
        steps.removeAll(keepingCapacity: true)
        leadShift.removeAll(keepingCapacity: true)
    }
}

/// Maps a layer's vertex space to clip space, mirroring `LayerTransform` in
/// Shaders.metal. Core row vertices arrive in grid-local pixels; the identity
/// value (scale 1, offset 0) submits clip-space vertices unchanged.
struct LayerTransform {
    var scale: simd_float2
    var offset: simd_float2

    static let identity = LayerTransform(scale: simd_float2(1, 1), offset: simd_float2(0, 0))

    /// Pixel-to-clip mapping for a layer whose top-left sits at `originPx`
    /// within a surface of `extentPx`, with +y down in pixel space.
    init(originPx: simd_float2 = simd_float2(0, 0), extentPx: simd_float2) {
        let w = max(1, extentPx.x)
        let h = max(1, extentPx.y)
        self.scale = simd_float2(2 / w, -2 / h)
        self.offset = simd_float2(originPx.x * 2 / w - 1, 1 - originPx.y * 2 / h)
    }

    init(scale: simd_float2, offset: simd_float2) {
        self.scale = scale
        self.offset = offset
    }
}

/// Bind the vertex stage's layer transform (buffer index 4).
func bindLayerTransform(encoder: MTLRenderCommandEncoder, _ transform: LayerTransform) {
    var t = transform
    encoder.setVertexBytes(&t, length: MemoryLayout<LayerTransform>.stride, index: 4)
}

struct SurfaceViewportMetrics {
    let viewportWidth: Double
    let viewportHeight: Double
    let originX: Double
    let originY: Double
    let fragmentWidth: Float
    let fragmentHeight: Float
    /// Where the layer being drawn sits inside the viewport. Zero for a
    /// surface's root layer; an anchored float carries its own offset.
    let layerOriginPx: simd_float2

    init(
        viewportWidth: Double,
        viewportHeight: Double,
        drawableSize: CGSize,
        originX: Double = 0,
        originY: Double = 0,
        layerOriginPx: simd_float2 = simd_float2(0, 0)
    ) {
        self.viewportWidth = viewportWidth
        self.viewportHeight = viewportHeight
        self.originX = originX
        self.originY = originY
        self.layerOriginPx = layerOriginPx
        self.fragmentWidth = Float(viewportWidth > 0 ? viewportWidth : Double(drawableSize.width))
        self.fragmentHeight = Float(viewportHeight > 0 ? viewportHeight : Double(drawableSize.height))
    }

    /// The pixel space core vertices arrive in: the layer's own top-left
    /// (`layerOriginPx`) within the viewport extent.
    var layerTransform: LayerTransform {
        LayerTransform(originPx: layerOriginPx, extentPx: simd_float2(fragmentWidth, fragmentHeight))
    }

    /// Sets the Metal viewport AND the vertex stage's layer transform, so the
    /// pixel space the core emits in can never drift from the viewport the
    /// result is mapped onto. `originX`/`originY` are carried by the viewport,
    /// so the transform itself maps from the layer's own top-left.
    func applyViewport(to encoder: MTLRenderCommandEncoder) {
        bindLayerTransform(encoder: encoder, layerTransform)
        guard viewportWidth > 0, viewportHeight > 0 else { return }
        encoder.setViewport(MTLViewport(originX: originX, originY: originY, width: viewportWidth, height: viewportHeight, znear: 0, zfar: 1))
    }
}

/// The decorated custom-shader chain compiles with preserve_alpha OFF, so it
/// discards alpha and takes RGB as the final colour: a premultiplied
/// transparent background would reach it as black. Opaque is the one
/// convention both consumers accept, and the chain forces its output opaque
/// anyway.
func resolveSurfaceBackgroundAlpha(
    blurEnabled: Bool,
    decoratedSurface: Bool,
    shaderChainConsumesSurface: Bool = false
) -> Float {
    if decoratedSurface {
        if shaderChainConsumesSurface {
            return 1.0
        }
        return blurEnabled ? 0.0 : 1.0
    }
    if blurEnabled {
        return ZonvieConfig.shared.backgroundAlpha
    }
    return 1.0
}

/// Clear color alpha for decorated surfaces. Always transparent so the
/// padding area outside the Metal viewport lets the container background
/// and icon views show through. The viewport area gets opaque backgrounds
/// from the shader (backgroundAlpha >= 1.0).
func resolveSurfaceClearAlpha(
    blurEnabled: Bool,
    decoratedSurface: Bool
) -> Double {
    if decoratedSurface {
        return 0.0
    }
    return Double(resolveSurfaceBackgroundAlpha(blurEnabled: blurEnabled, decoratedSurface: false))
}

/// Pack three 0...1 components into the 8-bit RGB both surfaces keep their
/// background as. The colour arrives from the core as 8-bit already; this is
/// for the paths that reach it through AppKit's CGFloat components.
func packSurfaceBgRGB(red: Double, green: Double, blue: Double) -> UInt32 {
    let r = UInt32(red * 255.0) & 0xFF
    let g = UInt32(green * 255.0) & 0xFF
    let b = UInt32(blue * 255.0) & 0xFF
    return (r << 16) | (g << 8) | b
}

/// Mirrors `PanesHeader` in Shaders.metal (ps_panes, fragment buffer 0).
struct PanesHeader {
    var bg: SIMD4<Float>
    /// What shows where no pane does.
    var ground: SIMD4<Float>
    var radius: Float
    var pad0: UInt32 = 0
    /// The target's size in px, for the pane quads' clip coordinates.
    var drawableSize: SIMD2<Float>
}

/// Mirrors `PaneEntry` in Shaders.metal (ps_panes, fragment buffer 1). Rects
/// are (minX, minY, maxX, maxY) in drawable px from the top-left.
struct PaneEntry {
    /// The rounded card of a framed pane.
    var card: SIMD4<Float>
    /// Where the pane's texture shows.
    var content: SIMD4<Float>
    /// Where the texture's logical (0, 0) lands (x, y) and its logical size (z, w).
    var texRect: SIMD4<Float>
    var uvScale: SIMD2<Float>
    /// 1: a card with its border; 0: the content rect alone; 2: the overlay
    /// (shown where covered; `texRect.xy` its origin, `uvScale` 1 / its size);
    /// 3: the content rect, its cells only in `card.x..card.z`, past them the
    /// edge cells' backgrounds (RGBA8 bit patterns in `card.y` / `card.w`,
    /// 0 for the default background).
    var framed: Float
    /// The texture slot (fragment texture index).
    var texIndex: Float
}

/// The most panes a surface composites: 32 split cards and the full-width
/// rows. ps_panes' texture array and entries hold one more, the overlay.
let surfacePanesMax = 34

/// The clear colour a surface's load action uses: its 8-bit background plus
/// the alpha its kind resolves to. GridSurfaceRenderer resolves that alpha
/// from `blurEnabled` on every draw; ExternalGridView is handed it by the app,
/// which picks a different one for a decorated surface's margin.
func makeSurfaceClearColor(bgRGB: UInt32, clearAlpha: Double) -> MTLClearColor {
    return MTLClearColor(
        red: Double((bgRGB >> 16) & 0xFF) / 255.0,
        green: Double((bgRGB >> 8) & 0xFF) / 255.0,
        blue: Double(bgRGB & 0xFF) / 255.0,
        alpha: clearAlpha
    )
}

func makeSurfaceClearColor(
    bgRGB: UInt32,
    blurEnabled: Bool,
    decoratedSurface: Bool = false
) -> MTLClearColor {
    return makeSurfaceClearColor(
        bgRGB: bgRGB,
        clearAlpha: resolveSurfaceClearAlpha(
            blurEnabled: blurEnabled,
            decoratedSurface: decoratedSurface
        )
    )
}

/// Canonicalize a persistent dirty-row scratch after contiguous fallback
/// ranges were appended. Sorting is in-place and the compaction only shortens
/// the array, so capacity is retained and the hot path performs no heap work.
/// This replaces contains-per-row expansion, which was O(R²) when a scroll
/// blit failed and the whole region had to be redrawn.
/// Resolve one row of the range a smooth scroll draws: the grid's own rows
/// first, then the rows retained past the edge it scrolled through.
///
/// Both surfaces had this written out, identical apart from the id each calls
/// its root: a retained row belonging to a LAYER is drawn in that layer's own
/// pass, where its transform places it, so drawing it here would put it at the
/// root's origin. The main surface's root is grid 1; an external surface's root
/// is its own grid id. Hence `rootGridId` rather than a literal.
///
/// A row whose cell height no longer matches is dropped rather than drawn: a
/// font or linespace change invalidates the geometry the copy was built with.
func resolveSurfaceSmoothRow(
    logicalRow: Int,
    retainedRowBase: Int,
    retainedRows: [RetainedScrollRow],
    rootGridId: Int64,
    cellHeightPx: Int,
    resolveRow: (Int) -> (vc: Int, vb: MTLBuffer, translationY: Float)?
) -> (vc: Int, vb: MTLBuffer, translationY: Float)? {
    guard logicalRow >= retainedRowBase else { return resolveRow(logicalRow) }
    let i = logicalRow - retainedRowBase
    guard i < retainedRows.count else { return nil }
    let r = retainedRows[i]
    guard r.gridId == rootGridId else { return nil }
    guard r.cellHeightPx == Float(cellHeightPx) else { return nil }
    // Same relation resolveRow uses: the vertices live at sourceRow and have to
    // appear at targetRow.
    let translationY = Float(r.targetRow - r.sourceRow) * Float(cellHeightPx)
    return (r.count, r.buffer, translationY)
}

/// Submit a command buffer whose encoded work is real but whose frame will not
/// be presented, and release the frame's GPU bookkeeping once the GPU is done
/// with it.
///
/// Every abandoned frame on both surfaces ends this way. The buffer has to be
/// committed or the IOAccelerator region attached to it is never reclaimed; the
/// in-flight semaphore has to be signalled or the next draw waits forever; and
/// the buffer set this frame read has to be released or `beginFlush` treats it
/// as in flight for the rest of the session. Written out at each site that was
/// nine copies of the same steps, and the cost of getting one wrong is a
/// permanently wedged surface.
///
/// `release` is supplied already built with the caller's own `[weak self]`. A
/// strong capture here would keep the view alive until the GPU finished, while
/// the lock and semaphore inside it are captured strongly on purpose so the
/// signal still fires when the view is already gone.
func submitSurfaceFrameWithoutPresenting(
    cmd: MTLCommandBuffer,
    release: @escaping () -> Void
) {
    cmd.addCompletedHandler { _ in release() }
    cmd.commit()
}

func surfaceSortAndDeduplicateRows(_ rows: inout [Int]) {
    guard rows.count > 1 else { return }
    rows.sort()
    var write = 1
    var read = 1
    while read < rows.count {
        let value = rows[read]
        if value != rows[write - 1] {
            rows[write] = value
            write += 1
        }
        read += 1
    }
    if write < rows.count {
        rows.removeLast(rows.count - write)
    }
}

/// Encode row draws for a collection of row indices. Resolution and scissor
/// are produced via closures so the caller does not have to materialize an
/// intermediate per-frame draw-item array (zero allocation on the hot path).
///
/// `rows` accepts any `Collection<Int>` — typically `Range<Int>` for the
/// full-grid path or `[Int]` for dirty-row paths.
@discardableResult
func encodeSurfaceRowDraws<C: Collection>(
    encoder: MTLRenderCommandEncoder,
    rows: C,
    resolve: (Int) -> (vc: Int, vb: MTLBuffer, translationY: Float)?,
    scissor: ((Int) -> MTLScissorRect?)? = nil,
    /// Where a row's vertices start in the buffer it resolves to, for rows
    /// that share one buffer; nil when every row starts its own.
    vertexStart: ((Int) -> Int)? = nil,
    pipeline: MTLRenderPipelineState,
    backgroundPipeline: MTLRenderPipelineState?,
    glyphPipeline: MTLRenderPipelineState?,
    useTwoPass: Bool,
    unifiedBlurPipeline: MTLRenderPipelineState? = nil
) -> Int where C.Element == Int {
    var drawnRows = 0

    func encodePass(with pipelineState: MTLRenderPipelineState, countDrawnRows: Bool) {
        encoder.setRenderPipelineState(pipelineState)
        for row in rows {
            guard let resolved = resolve(row), resolved.vc > 0 else { continue }
            if let scissorFn = scissor {
                guard let sr = scissorFn(row) else { continue }
                encoder.setScissorRect(sr)
            }
            var translation = resolved.translationY
            encoder.setVertexBytes(&translation, length: MemoryLayout<Float>.size, index: 3)
            encoder.setVertexBuffer(resolved.vb, offset: 0, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: vertexStart?(row) ?? 0, vertexCount: resolved.vc)
            if countDrawnRows {
                drawnRows += 1
            }
        }
    }

    // Single-pass via programmable blending supersedes the 2-pass discard
    // pattern when the unified pipeline is available — same visual output,
    // half the fragment-shader invocations.
    if useTwoPass, let unified = unifiedBlurPipeline {
        encodePass(with: unified, countDrawnRows: true)
    } else if useTwoPass, let backgroundPipeline, let glyphPipeline {
        encodePass(with: backgroundPipeline, countDrawnRows: true)
        encodePass(with: glyphPipeline, countDrawnRows: false)
    } else {
        encodePass(with: pipeline, countDrawnRows: true)
    }

    return drawnRows
}

/// Draw a grid whose text area is easing sideways, one clipped pass per rect
/// of `plan`: the grid outside the text area in place, the committed region
/// rows translated under the new clip, and `kept`'s rows translated under
/// the old clip. No rect overlaps another, so nothing is painted twice.
///
/// `baseScissor` is the grid's own clip on the render target and
/// (`originXPx`, `originYPx`) its top-left there. `bindTransform` binds the
/// grid's layer transform moved that many pixels right. Returns with the
/// scissor at `baseScissor` and the transform unmoved. The result is the
/// number of row draws encoded.
@discardableResult
func encodeSurfaceHScrollRows(
    encoder: MTLRenderCommandEncoder,
    plan: HScrollDrawPlan,
    kept: HScrollKeptFrame?,
    rowCount: Int,
    resolve: (Int) -> (vc: Int, vb: MTLBuffer, translationY: Float)?,
    baseScissor: MTLScissorRect,
    originXPx: Int,
    originYPx: Int,
    bindTransform: (Float) -> Void,
    pipeline: MTLRenderPipelineState,
    backgroundPipeline: MTLRenderPipelineState?,
    glyphPipeline: MTLRenderPipelineState?,
    useTwoPass: Bool,
    unifiedBlurPipeline: MTLRenderPipelineState?
) -> Int {
    var encoded = 0
    func draw(
        _ rect: HScrollRectPx, rows: Range<Int>, dxPx: Int,
        resolve: (Int) -> (vc: Int, vb: MTLBuffer, translationY: Float)?,
        vertexStart: ((Int) -> Int)? = nil
    ) {
        guard !rows.isEmpty,
              let clip = hscrollScissor(rect, originXPx: originXPx, originYPx: originYPx, within: baseScissor)
        else { return }
        encoder.setScissorRect(clip)
        bindTransform(Float(dxPx))
        encoded += encodeSurfaceRowDraws(
            encoder: encoder, rows: rows, resolve: resolve, vertexStart: vertexStart,
            pipeline: pipeline, backgroundPipeline: backgroundPipeline, glyphPipeline: glyphPipeline,
            useTwoPass: useTwoPass, unifiedBlurPipeline: unifiedBlurPipeline)
    }
    draw(plan.above, rows: plan.aboveRows, dxPx: 0, resolve: resolve)
    draw(plan.below, rows: plan.belowRows(rowCount: rowCount), dxPx: 0, resolve: resolve)
    draw(plan.gutter, rows: plan.regionRows, dxPx: 0, resolve: resolve)
    draw(plan.trailing, rows: plan.regionRows, dxPx: 0, resolve: resolve)
    draw(plan.newClip, rows: plan.regionRows, dxPx: plan.newDxPx, resolve: resolve)
    if let kept, let buffer = kept.buffer {
        draw(
            plan.oldClip, rows: plan.regionRows, dxPx: plan.oldDxPx,
            resolve: { row in
                kept.row(row).map { (vc: $0.vertexCount, vb: buffer, translationY: $0.translationYPx) }
            },
            vertexStart: { kept.row($0)?.vertexStart ?? 0 })
    }
    encoder.setScissorRect(baseScissor)
    bindTransform(0)
    return encoded
}

// MARK: - SurfaceBufferSet (shared row-buffer state)

/// One grid's triple-buffered vertex storage, looked up by grid id so a
/// surface can draw several grids as ordered layers. Each surface owns its own
/// registry, so rows are NOT retained when a grid moves between the main
/// window and an external window. `carryLayerRows` only shares row references
/// between this registry's own sets. The core thread
/// inserts (a new grid's first row) and releases (grid destroy) while the draw
/// thread reads, so the dictionary carries its own lock: a Swift Dictionary
/// rehashing under a concurrent read is a crash, not a stale value.
final class GridBufferRegistry {
    private let registryLock = NSLock()
    private var sets: [Int64: [SurfaceBufferSet]] = [:]
    /// Insertion-ordered ids, maintained alongside `sets` so per-flush
    /// iteration does not allocate a fresh key array.
    private var ids: [Int64] = []

    /// The three buffer sets for `gridId`, creating them on first use.
    func sets(for gridId: Int64) -> [SurfaceBufferSet] {
        registryLock.lock()
        defer { registryLock.unlock() }
        if let existing = sets[gridId] { return existing }
        let created = [SurfaceBufferSet(), SurfaceBufferSet(), SurfaceBufferSet()]
        sets[gridId] = created
        ids.append(gridId)
        return created
    }

    /// The buffer sets for `gridId` if it has any, without creating them.
    func existingSets(for gridId: Int64) -> [SurfaceBufferSet]? {
        registryLock.lock()
        defer { registryLock.unlock() }
        return sets[gridId]
    }

    /// Release a destroyed grid's buffers.
    func release(gridId: Int64) {
        registryLock.lock()
        defer { registryLock.unlock() }
        sets.removeValue(forKey: gridId)
        if let i = ids.firstIndex(of: gridId) { ids.remove(at: i) }
    }

    /// Snapshot of the ids into the caller's array, which is reused.
    func copyGridIds(into out: inout [Int64]) {
        registryLock.lock()
        defer { registryLock.unlock() }
        out.removeAll(keepingCapacity: true)
        out.append(contentsOf: ids)
    }

    /// Carry every grid but the surface's root from the committed set into a
    /// bracket's write set. The write set is two rotations old, so a grid the
    /// core does not resend this flush would otherwise publish stale rows.
    func carryLayerRows(skipping rootGridId: Int64, from src: Int, to dst: Int, scratch: inout [Int64]) {
        copyGridIds(into: &scratch)
        for id in scratch where id != rootGridId {
            let gridSets = sets(for: id)
            copySurfaceBufferSetRowState(from: gridSets[src], to: gridSets[dst])
        }
    }
}

/// One grid placed on one surface, mirroring `zonvie_layer` in
/// include/zonvie_core.h.
struct SurfaceLayer {
    var gridId: Int64
    var anchorGrid: Int64
    var originPx: simd_float2
    var rows: Int
    var cols: Int
    var z: Int
    var followsScroll: Bool
    /// The layer accepts mouse input. A hit test must skip a layer without it:
    /// Neovim refuses an event addressed to such a window rather than passing
    /// it to what is behind, so targeting one swallows the event.
    var mouseEnabled: Bool = true
    /// A floating window (Neovim zindex > 0), not a split; `z` is the paint
    /// rank and is > 0 for both.
    var isFloat: Bool = false
    /// Neovim's msg grid (ZONVIE_LAYER_MSG). Also `isFloat`, but not a
    /// win_float_pos float: iBelowFloats keeps it.
    var isMsg: Bool = false
    /// ZONVIE_LAYER_TRANSLUCENT: its blended backgrounds composite over the
    /// layers beneath. Its rows are never reset before they are drawn, its
    /// pixels are never carried by a scroll copy, and it hides nothing.
    var isTranslucent: Bool = false
    /// ZONVIE_LAYER_SHADER_CHAIN: the layer's window has a shader chain of
    /// its own, and its cell text is on a band of the surface's plane.
    var hasShaderChain: Bool = false
    /// A grid drawn in its own font (on_grid_font): its cell and the pixel
    /// box the core clips it to, margin included. 0 = the surface's cell.
    var cellWidthPx: Int = 0
    var cellHeightPx: Int = 0
    var extentWidthPx: Int = 0
    var extentHeightPx: Int = 0

    func rowHeightPx(surfaceCellHeightPx: Int) -> Int {
        cellHeightPx > 0 ? cellHeightPx : surfaceCellHeightPx
    }

    func drawWidthPx(surfaceCellWidthPx: Int) -> Int {
        extentWidthPx > 0 ? extentWidthPx : cols * surfaceCellWidthPx
    }

    /// The first `rows` rows; all of them reach the extent, whose bottom
    /// margin the core emits with the last row.
    func drawHeightPx(rows n: Int, surfaceCellHeightPx: Int) -> Int {
        let h = n * rowHeightPx(surfaceCellHeightPx: surfaceCellHeightPx)
        guard extentHeightPx > 0 else { return h }
        return n >= rows ? extentHeightPx : min(h, extentHeightPx)
    }
}

/// One published cursor, and the buffers the frames reading it need.
///
/// The cursor used to live on `SurfaceBufferSet`, which tied publishing a
/// cursor to rotating a ROW set: plain cursor motion — the commonest flush a
/// surface sees — had to find a free row set, resynchronize every grid's row
/// state into it and rotate, or be dropped when all three were GPU-in-flight.
/// Cursor callbacks replace the cursor outright, so a slot needs no
/// copy-forward; three are enough for the committed one plus the frames in
/// flight.
///
/// ExternalGridView split it out first. The main renderer kept its cursor in
/// the row-set objects and indexed that array with the CURSOR index, which is
/// only correct because nothing else in a set is read at that index.
final class SurfaceCursorSlot {
    var vertexBuffer: MTLBuffer? = nil
    var vertexBufferCap: Int = 0
    var vertexCount: Int = 0

    /// Replace the cursor with `count` vertices from `ptr` (0 clears it),
    /// growing the buffer when it is nil or too small. No COW detach: a cursor
    /// callback replaces the cursor outright, so a slot never shares a buffer
    /// with the committed one. False when the buffer cannot grow; the caller
    /// fails its flush. Caller guarantees no GPU frame reads this slot.
    func write(device: MTLDevice, ptr: UnsafeRawPointer?, count: Int) -> Bool {
        guard count > 0, let ptr else {
            vertexCount = 0
            return true
        }
        vertexCount = 0
        guard let needed = surfaceSafeNeededBytes(vertexCount: count) else { return false }
        if vertexBuffer == nil || needed > vertexBufferCap {
            guard let nextCap = surfaceGrowCapacity(current: vertexBufferCap, needed: max(1, needed)) else {
                return false
            }
            vertexBuffer = device.makeBuffer(length: nextCap, options: .storageModeShared)
            vertexBufferCap = vertexBuffer != nil ? nextCap : 0
        }
        guard let vertexBuffer else { return false }
        memcpy(vertexBuffer.contents(), ptr, count * MemoryLayout<Vertex>.stride)
        vertexCount = count
        return true
    }
}

/// Where the grid that owns the cursor sits on a surface, and how it moves.
///
/// Both surfaces answer this from their committed layer list, and both treat
/// their OWN root grid specially: the cursor there sits at the surface origin,
/// follows nothing and anchors to nothing. GridSurfaceRenderer said that by
/// returning zero for grid 1; ExternalGridView said it with a `!= gridId`
/// clause on two of its three lookups and not on the third, which therefore
/// took the root layer's own origin. One resolve, and one scan where the
/// external surface made three.
struct SurfaceCursorPlacement {
    var originPx: simd_float2
    var followsScroll: Bool
    var anchorGrid: Int64
}

func resolveSurfaceCursorPlacement(
    ownerGridId: Int64,
    rootGridId: Int64,
    layers: [SurfaceLayer]
) -> SurfaceCursorPlacement {
    guard ownerGridId != rootGridId,
          let layer = layers.first(where: { $0.gridId == ownerGridId })
    else {
        return SurfaceCursorPlacement(
            originPx: simd_float2(0, 0),
            followsScroll: false,
            anchorGrid: rootGridId
        )
    }
    return SurfaceCursorPlacement(
        originPx: layer.originPx,
        followsScroll: layer.followsScroll,
        anchorGrid: layer.anchorGrid
    )
}

/// Resolve a retained row in grid-local pixels, including a prior slot shift.
func resolveSurfaceGridRow(_ set: SurfaceBufferSet, row: Int, cellHeightPx: Float)
    -> (vc: Int, vb: MTLBuffer, translationY: Float)? {
    resolveSurfaceRowSlot(
        row: row,
        rowLogicalToSlot: set.rowLogicalToSlot,
        buffers: set.rowState.buffers,
        counts: set.rowState.counts,
        rowSlotSourceRows: set.rowSlotSourceRows,
        cellHeightPx: cellHeightPx
    )
}

/// resolveSurfaceGridRow over arrays a surface has already snapshotted. Pixels,
/// y down: the vertices live at their source row and must appear at `row`.
func resolveSurfaceRowSlot(
    row: Int,
    rowLogicalToSlot: [Int],
    buffers: [MTLBuffer?],
    counts: [Int],
    rowSlotSourceRows: [Int],
    cellHeightPx: Float
) -> (vc: Int, vb: MTLBuffer, translationY: Float)? {
    guard row >= 0, row < rowLogicalToSlot.count else { return nil }
    let slot = rowLogicalToSlot[row]
    guard slot >= 0, slot < buffers.count, slot < counts.count,
          let buffer = buffers[slot], counts[slot] > 0
    else { return nil }
    let source = slot < rowSlotSourceRows.count ? rowSlotSourceRows[slot] : row
    return (counts[slot], buffer, Float(row - source) * cellHeightPx)
}

/// Refill `scratch` with the indices in `retained` that belong to `gridId` at
/// this cell height, and return how many there are. The list is the surface's
/// persistent scratch, so a layer costs no allocation per frame. A row whose
/// cell height no longer matches is dropped: a font or linespace change
/// invalidated the geometry the copy was built with. A layer with no scroll
/// offset this frame gets none, as the root does: nothing would shift or clip
/// them, so they would land at their targetRow over the layer's margin rows.
@discardableResult
func collectSurfaceLayerRetainedRows(
    gridId: Int64,
    retained: [RetainedScrollRow],
    hasScrollOffset: Bool,
    cellHeightPx: Float,
    into scratch: inout [Int]
) -> Int {
    scratch.removeAll(keepingCapacity: true)
    guard hasScrollOffset else { return 0 }
    for (i, r) in retained.enumerated()
    where r.gridId == gridId && r.cellHeightPx == cellHeightPx {
        scratch.append(i)
    }
    return scratch.count
}

/// Resolve one row of a layer's draw range: the layer's own rows first, then
/// the rows its smooth scroll retained (`retainedIndices` into `retained`),
/// all in the layer's grid-local space. A row past `rowCount` resolves to
/// nothing even when the buffer set still holds it: the layer's placement
/// says how tall it is, and a dirty row can name a row the layer lost.
func resolveSurfaceLayerRow(
    _ row: Int,
    set: SurfaceBufferSet,
    rowCount: Int,
    retained: [RetainedScrollRow],
    retainedIndices: [Int],
    cellHeightPx: Float
) -> (vc: Int, vb: MTLBuffer, translationY: Float)? {
    if row >= rowCount {
        let i = row - rowCount
        guard i < retainedIndices.count else { return nil }
        let r = retained[retainedIndices[i]]
        return (r.count, r.buffer, Float(r.targetRow - r.sourceRow) * cellHeightPx)
    }
    guard row >= 0 else { return nil }
    return resolveSurfaceGridRow(set, row: row, cellHeightPx: cellHeightPx)
}

/// A layer drawn at a fractional origin is mid-ease. Its scissor floors the
/// origin, so it has to cover the row of pixels the flooring would otherwise
/// clip.
func surfaceLayerScissorPadY(topPx: Float) -> Int {
    topPx == topPx.rounded(.down) ? 0 : 1
}

/// The rectangle a layer drawn at `originPx` is clipped to, in a target
/// `scale` times the surface's size (the glow pass renders at half size).
/// nil when nothing of it is on the target.
func makeSurfaceLayerScissor(
    originPx: simd_float2,
    viewportOriginPx: simd_float2 = simd_float2(0, 0),
    widthPx: Int,
    heightPx: Int,
    scale: Float = 1,
    targetWidth: Int,
    targetHeight: Int
) -> MTLScissorRect? {
    let topPx = (viewportOriginPx.y + originPx.y) * scale
    return clampScissor(
        x: Int(((viewportOriginPx.x + originPx.x) * scale).rounded(.down)),
        y: Int(topPx.rounded(.down)),
        width: Int(Float(widthPx) * scale),
        height: Int(Float(heightPx) * scale) + surfaceLayerScissorPadY(topPx: topPx),
        targetWidth: targetWidth,
        targetHeight: targetHeight
    )
}

final class SurfaceBufferSet {
    let rowState = SurfaceRowBufferState()
    var rowLogicalToSlot: [Int] = []        // logical row -> physical slot
    var rowSlotSourceRows: [Int] = []       // physical slot -> row encoded in vertex positions
    var knownTotalRows: Int = 0
    var knownTotalCols: Int = 0
    var pendingScroll: SurfaceRowScroll? = nil
    // Font generation shared by every retained row in this set. External
    // grids advance it only after a flush regenerated every logical row.
    var fontGeneration: UInt64 = 0

    // Atlas texture frozen at commit time alongside this set's vertex data
    // (ExternalGridView only; GridSurfaceRenderer reads committedAtlasTexture
    // under its own `lock` in the same scope as its committed-index snapshot).
    // Without it, ExternalGridView.draw(in:) fetching the atlas from the main
    // renderer at a LATER, independent point in the same draw call could pair
    // THIS commit's vertices/UVs with a different atlas layout a core-thread
    // commit installed in between. Published in ExternalGridView.commitFlush()
    // with committedSetIndex, under the same tripleBufferLock.
    var atlasTextureSnapshot: MTLTexture? = nil
    // Detach pool: buffers saved from this set before beginFlush overwrites them.
    // On COW detach, reuse a pool buffer instead of calling device.makeBuffer().
    var detachPoolRowBuffers: [MTLBuffer?] = []
    var detachPoolRowCapacities: [Int] = []

    // Private per-row buffer pool, owned exclusively by this set: the safe
    // write target when the detach pool cannot be reused (sharesSource &&
    // gpuInFlight && pool buffer aliases src).
    //
    // Two slots per row: after rotation the COW shallow-copy chain can leave
    // src.rowState[R] aliasing this set's only private buffer, so a single slot
    // would corrupt the in-flight committed frame. Two guarantee one unaliased
    // slot after warm-up.
    //
    // The alternative in that fallback path is device.makeBuffer(): each fresh
    // MTLBuffer creates an IOAccelerator region that the macOS Metal allocator
    // pools internally rather than returning to the kernel, so phys_footprint
    // grows monotonically across scroll bursts.
    // Total bound: 3 sets x N rows x 2 slots x peak cap.
    var privateRowBuffers0: [MTLBuffer?] = []
    var privateRowCapacities0: [Int] = []
    var privateRowBuffers1: [MTLBuffer?] = []
    var privateRowCapacities1: [Int] = []
    /// 0 or 1: which slot to try first on next detach for this row.
    /// Toggles after each successful reuse so slots alternate naturally.
    var privateRowNextSlot: [Int] = []

}

/// Index of a set that is neither `committedIndex` nor GPU in-flight, for a
/// flush to write into; -1 when none is free.
/// The buffers at physical `slot` of the sets a GPU frame is still reading,
/// for the COW detach alias guard (ensureSurfaceRowBuffer). Buffer objects
/// only alias across sets at the same slot index: shallow copies preserve
/// array positions, and slot remaps permute the logical->slot mapping, not
/// the buffers array. Two at most, one per frame in flight. Caller holds the
/// surface lock that guards `gpuInFlightCount`.
func surfaceInflightRowBuffers(
    sets: [SurfaceBufferSet],
    gpuInFlightCount: [Int],
    slot: Int
) -> (MTLBuffer?, MTLBuffer?) {
    guard slot >= 0 else { return (nil, nil) }
    var first: MTLBuffer?
    var second: MTLBuffer?
    for index in 0..<min(sets.count, gpuInFlightCount.count) where gpuInFlightCount[index] > 0 {
        let buffers = sets[index].rowState.buffers
        guard slot < buffers.count, let buffer = buffers[slot] else { continue }
        if first == nil { first = buffer } else { second = buffer }
    }
    return (first, second)
}

func pickFreeBufferSetIndex(
    count: Int,
    committedIndex: Int,
    gpuInFlightCount: [Int]
) -> Int {
    for i in 0..<count {
        if i != committedIndex && gpuInFlightCount[i] == 0 {
            return i
        }
    }
    return -1
}

struct SurfaceRowScroll {
    var rowStart: Int
    var rowEnd: Int
    var colStart: Int
    var colEnd: Int
    var rowsDelta: Int
    var totalRows: Int
    var totalCols: Int
}

/// What one grid a surface places as a layer owes the next frame.
///
/// A reference type, so mutating one grid's entry never detaches the
/// dictionary's storage while the draw thread holds a reference into it.
///
/// `flushDirtyRows` belongs to the core thread inside the flush bracket;
/// `pendingDirtyRows`, `pendingScrollAccum` and `needsFullRedraw` cross to
/// the draw thread under the surface's lock; the `draw*` fields belong to the
/// draw thread for one frame. Every row number here is grid-local.
///
/// Only the main renderer keeps these today; ExternalGridView carries nil in
/// every layer frame. It is declared here so both surfaces can name the same
/// frame entry.
final class SurfaceLayerDrawState {
    var flushDirtyRows = IndexSet()
    var pendingDirtyRows = IndexSet()
    var pendingScrollAccum: SurfaceRowScroll? = nil
    var needsFullRedraw = false
    /// Consumed under the surface's lock at the top of a frame; capacity is reused.
    var drawRows: [Int] = []
    var drawScroll: SurfaceRowScroll? = nil
    var drawAllRows = false
    /// The grid's own work this frame as consumed (rows, a shift or a full
    /// redraw), before surface damage bands widen `drawRows` with rows other
    /// layers expose. Split panes redraw for this, as they share no pixels.
    var drawOwnWork = false
    /// `drawRows` as consumed, before the bands widen it; capacity is reused.
    var drawOwnRows: [Int] = []
    /// The band this frame's accepted GPU scroll copy vacated, in the layer's
    /// own pixel space, or nil when no blit ran for this layer.
    var drawBlitClearBand: (clearTopPx: Int, clearBottomPx: Int)? = nil
    var lastDrawnRowCount = 0
}

/// One layer a frame draws, with the buffer set it reads and what it owes.
///
/// Both surfaces take this snapshot under their own lock and then draw from it
/// without the lock. GridSurfaceRenderer held three arrays read at the same
/// index, then one array of its own struct; ExternalGridView held an array of
/// `(layer, set)` pairs. One type, and both resolve the triple-buffer index
/// where the snapshot is taken rather than at each later use.
///
/// Which layers are admitted is still each surface's own: the main renderer's
/// entry 0 is its root grid, and ExternalGridView leaves its own grid out and
/// admits only layers whose grid has submitted.
struct SurfaceLayerFrame {
    let layer: SurfaceLayer
    /// The committed set of the layer's grid, nil for one that has never
    /// submitted.
    let set: SurfaceBufferSet?
    /// What the layer owes this frame; nil on a surface that keeps no
    /// per-layer draw state, and treated as owing everything.
    let state: SurfaceLayerDrawState?
}

/// Clamp a scroll-delta accumulator (produced via wrapping &+ to avoid a
/// hard trap on the add itself) so it can never reach Int.min/max. Callers
/// eventually pass rowsDelta to abs(), which traps on Int.min — this bound
/// is astronomically larger than any real terminal row count, so it never
/// affects legitimate scrolling, and a value already within it plus another
/// clamped value can never itself overflow on the next accumulation.
func clampRowsDelta(_ value: Int) -> Int {
    max(-1_000_000, min(1_000_000, value))
}

/// A value one surface measured inside its flush bracket, published only by
/// that surface's own commit. At a flush end every surface commits in turn,
/// the main one first; a value another surface staged describes vertices that
/// surface has not committed yet, and publishing it early pairs it with the
/// rows of the previous flush for any frame drawn in between.
struct SurfaceCommitStaged<Value> {
    private var slot: (value: Value, stager: ObjectIdentifier)?

    mutating func stage(_ value: Value, by stager: ObjectIdentifier) {
        slot = (value, stager)
    }

    mutating func take(committedBy committer: ObjectIdentifier) -> Value? {
        guard let s = slot, s.stager == committer else { return nil }
        slot = nil
        return s.value
    }

    mutating func drop() {
        slot = nil
    }

    /// Rewrite a staged value in place, keeping its stager.
    mutating func update(_ body: (inout Value) -> Void) {
        guard var s = slot else { return }
        body(&s.value)
        slot = s
    }
}

/// Fold a committed shift into the one no draw has blitted yet. Both surfaces
/// run this at commit, for a root and for a layer alike. The same region adds;
/// another region cannot share one blit, so the old shift is dropped and the
/// rows it would have moved are dirtied — their slots were already remapped,
/// so the committed vertices are post-scroll and a redraw lands them.
func mergeCommittedSurfaceScroll(
    into accum: inout SurfaceRowScroll?,
    _ ps: SurfaceRowScroll,
    dirtyRows: inout IndexSet
) {
    if let existing = accum, existing.rowStart == ps.rowStart, existing.rowEnd == ps.rowEnd {
        var merged = ps
        // &+ mirrors the core's own +%= idiom; the clamp keeps the result away
        // from Int.min, which abs() downstream traps on.
        merged.rowsDelta = clampRowsDelta(existing.rowsDelta &+ ps.rowsDelta)
        accum = merged
        return
    }
    if let existing = accum, existing.rowEnd > existing.rowStart {
        dirtyRows.insert(integersIn: existing.rowStart..<existing.rowEnd)
    }
    accum = ps
}

/// Publish the shift a committed write set staged: marks an earlier bracket
/// left, that no draw has consumed, still name pre-shift rows (this bracket
/// rotated the slots under them), so they move first; then the shift joins the
/// one the draw has yet to blit, and leaves the set so no later frame applies
/// it twice. Both surfaces call this under their lock, after the committed
/// index moved, so a draw never sees a shift ahead of its vertices. Returns
/// the published shift.
@discardableResult
func publishStagedSurfaceScroll(
    _ set: SurfaceBufferSet,
    into accum: inout SurfaceRowScroll?,
    dirtyRows: inout IndexSet
) -> SurfaceRowScroll? {
    guard let ps = set.pendingScroll else { return nil }
    shiftSurfaceRowIndices(&dirtyRows, rowStart: ps.rowStart, rowEnd: ps.rowEnd, rowsDelta: ps.rowsDelta)
    mergeCommittedSurfaceScroll(into: &accum, ps, dirtyRows: &dirtyRows)
    set.pendingScroll = nil
    return ps
}

// MARK: - Surface Buffer Helpers

/// Maximum vertex buffer capacity (256 MB), bounding a single row's vertex
/// data. Deliberately generous headroom, not a tight budget: normal content
/// stays in the low single-digit MB range, the ceiling guards pathological
/// per-cell decoration counts, and hitting it terminates the redraw session
/// (see failHardRender in nvim_core.zig).
///
/// Below MAX_VERTEX_BYTES_PER_CALLBACK in src/core/flush.zig (1 GiB in a
/// release build): the core can hand over a row this buffer rejects on size
/// alone, and the rejection fails the render budget. Not the binding per-row
/// ceiling either: surfaceMaxProvisionedRowBytes below is lower once
/// spread across three sets with two private slots each (~42 MiB per row), and
/// that is the limit the provisioning path actually enforces.
// Not private: SurfaceRowProvisionTests pins the budget ceiling against it.
let surfaceMaxVertexBufferCapacity: Int = 256 * 1024 * 1024

/// Row buffers a surface keeps, bounding worst-case memory growth: row storage
/// grows lazily per row and neither the C ABI nor Neovim's redraw protocol
/// imposes a limit, so rows beyond the cap silently stop updating. 20000 rows
/// is ~800KB of bookkeeping, a safety net against a corrupt row index rather
/// than a content limit, and the same for every surface: an external window
/// has no smaller row bound than the main one.
let surfaceMaxRowBuffers = 20_000
// Provisioning may hold two private row buffers in each of three sets. Bound
// both the allocation peak and the IOAccelerator object count independently
// from the core's logical vertex budget.
let surfaceMaxProvisionedRowBytes: Int = 256 * 1024 * 1024
let surfaceMaxProvisionedRowBufferCount: Int = 16_384
let processMaxProvisionedRowBytes: Int = 512 * 1024 * 1024
let processMaxProvisionedRowBufferCount: Int = 32_768

func surfaceProvisionBudgetAllows(
    liveBytes: Int,
    liveBufferCount: Int,
    plannedBytes: Int,
    plannedBufferCount: Int,
    byteLimit: Int,
    bufferCountLimit: Int
) -> Bool {
    guard liveBytes >= 0, liveBufferCount >= 0,
          plannedBytes >= 0, plannedBufferCount >= 0,
          byteLimit >= 0, bufferCountLimit >= 0
    else { return false }
    let (peakBytes, byteOverflow) = liveBytes.addingReportingOverflow(plannedBytes)
    let (peakCount, countOverflow) = liveBufferCount.addingReportingOverflow(plannedBufferCount)
    return !byteOverflow && !countOverflow
        && peakBytes <= byteLimit
        && peakCount <= bufferCountLimit
}

/// Process-wide owner for row MTLBuffer allocations across the main renderer
/// and every external surface. Weak registrations follow ARC ownership, while
/// reservations make concurrent replacement peaks visible before allocation.
final class SurfaceRowProvisionBudget {
    struct Reservation {
        fileprivate let id: UInt64
    }

    static let shared = SurfaceRowProvisionBudget(
        byteLimit: processMaxProvisionedRowBytes,
        bufferCountLimit: processMaxProvisionedRowBufferCount
    )

    private final class LiveBuffer {
        weak var object: AnyObject?
        let bytes: Int

        init(_ buffer: MTLBuffer) {
            object = buffer as AnyObject
            bytes = buffer.length
        }
    }

    private struct ReservedCapacity {
        let bytes: Int
        let count: Int
    }

    private let lock = NSLock()
    private let byteLimit: Int
    private let bufferCountLimit: Int
    private var liveBuffers: [ObjectIdentifier: LiveBuffer] = [:]
    private var reservations: [UInt64: ReservedCapacity] = [:]
    private var nextReservationID: UInt64 = 1

    init(byteLimit: Int, bufferCountLimit: Int) {
        self.byteLimit = byteLimit
        self.bufferCountLimit = bufferCountLimit
    }

    private func pruneLocked() {
        liveBuffers = liveBuffers.filter { $0.value.object != nil }
    }

    private func totalsLocked() -> (bytes: Int, count: Int)? {
        var bytes = 0
        var count = 0
        for buffer in liveBuffers.values {
            let (nextBytes, byteOverflow) = bytes.addingReportingOverflow(buffer.bytes)
            if byteOverflow { return nil }
            bytes = nextBytes
            count += 1
        }
        for reservation in reservations.values {
            let (nextBytes, byteOverflow) = bytes.addingReportingOverflow(reservation.bytes)
            let (nextCount, countOverflow) = count.addingReportingOverflow(reservation.count)
            if byteOverflow || countOverflow { return nil }
            bytes = nextBytes
            count = nextCount
        }
        return (bytes, count)
    }

    func observe(_ buffers: [MTLBuffer]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        pruneLocked()
        for buffer in buffers {
            let identity = ObjectIdentifier(buffer as AnyObject)
            if liveBuffers[identity] == nil {
                liveBuffers[identity] = LiveBuffer(buffer)
            }
        }
        guard let totals = totalsLocked() else { return false }
        return surfaceProvisionBudgetAllows(
            liveBytes: totals.bytes,
            liveBufferCount: totals.count,
            plannedBytes: 0,
            plannedBufferCount: 0,
            byteLimit: byteLimit,
            bufferCountLimit: bufferCountLimit
        )
    }

    func reserve(bytes: Int, bufferCount: Int) -> Reservation? {
        lock.lock()
        defer { lock.unlock() }
        pruneLocked()
        guard let totals = totalsLocked(),
              surfaceProvisionBudgetAllows(
                  liveBytes: totals.bytes,
                  liveBufferCount: totals.count,
                  plannedBytes: bytes,
                  plannedBufferCount: bufferCount,
                  byteLimit: byteLimit,
                  bufferCountLimit: bufferCountLimit
              )
        else { return nil }

        var id = nextReservationID
        while id == 0 || reservations[id] != nil {
            nextReservationID &+= 1
            id = nextReservationID
        }
        nextReservationID = id &+ 1
        reservations[id] = ReservedCapacity(bytes: bytes, count: bufferCount)
        return Reservation(id: id)
    }

    /// Replace a peak reservation with weak ownership records for the buffers
    /// actually created. Partial allocation failures therefore retain only
    /// their successful prefix in the process ledger.
    func complete(_ reservation: Reservation, createdBuffers: [MTLBuffer]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        reservations.removeValue(forKey: reservation.id)
        pruneLocked()
        for buffer in createdBuffers {
            let identity = ObjectIdentifier(buffer as AnyObject)
            if liveBuffers[identity] == nil {
                liveBuffers[identity] = LiveBuffer(buffer)
            }
        }
        guard let totals = totalsLocked() else { return false }
        return surfaceProvisionBudgetAllows(
            liveBytes: totals.bytes,
            liveBufferCount: totals.count,
            plannedBytes: 0,
            plannedBufferCount: 0,
            byteLimit: byteLimit,
            bufferCountLimit: bufferCountLimit
        )
    }

    func cancel(_ reservation: Reservation) {
        lock.lock()
        reservations.removeValue(forKey: reservation.id)
        lock.unlock()
    }

    func currentTotals() -> (bytes: Int, count: Int)? {
        lock.lock()
        defer { lock.unlock() }
        pruneLocked()
        return totalsLocked()
    }
}

/// Bytes for a vertex count; nil on overflow.
func surfaceSafeNeededBytes(vertexCount: Int) -> Int? {
    if vertexCount <= 0 { return 0 }
    let stride = MemoryLayout<Vertex>.stride
    let vc64 = Int64(vertexCount)
    let stride64 = Int64(stride)
    if vc64 > 0 && stride64 > 0 {
        let (prod, overflow) = vc64.multipliedReportingOverflow(by: stride64)
        if overflow { return nil }
        if prod > Int64(Int.max) { return nil }
        return Int(prod)
    }
    return nil
}

/// Grow capacity with doubling, clamped to max.
func surfaceGrowCapacity(current: Int, needed: Int) -> Int? {
    if needed < 0 { return nil }
    if needed <= current { return current }
    if needed > surfaceMaxVertexBufferCapacity { return nil }

    let doubled: Int
    if current <= 0 {
        doubled = 0
    } else if current > (Int.max / 2) {
        doubled = surfaceMaxVertexBufferCapacity
    } else {
        doubled = current * 2
    }
    let next = min(max(needed, doubled), surfaceMaxVertexBufferCapacity)
    if next <= 0 { return nil }
    return next
}

private func surfaceCapacityIsOversized(_ capacity: Int, neededBytes: Int) -> Bool {
    guard capacity > 0 else { return false }
    if neededBytes == 0 { return true }
    let (doubleNeeded, overflow) = neededBytes.multipliedReportingOverflow(by: 2)
    return !overflow && capacity > doubleNeeded
}

private func surfaceCapacityBasisForDemand(_ capacity: Int, neededBytes: Int) -> Int {
    surfaceCapacityIsOversized(capacity, neededBytes: neededBytes) ? 0 : capacity
}

/// Resolve a logical row through the exact set that will receive the write.
/// Scroll remaps physical slots on the write set, so consulting the source
/// set here can provision a different slot and make retry non-convergent.
func surfacePhysicalCapacityRow(logicalRow: Int, logicalToSlot: [Int]) -> Int {
    guard logicalRow >= 0, logicalRow < logicalToSlot.count else {
        return logicalRow
    }
    return logicalToSlot[logicalRow]
}

/// Ensure row storage arrays cover at least `row + 1` entries.
func ensureSurfaceRowStorage(bufferSet: SurfaceBufferSet, _ row: Int, maxRowBuffers: Int) {
    if row < 0 { return }
    if row >= maxRowBuffers { return }
    if row < bufferSet.rowState.buffers.count { return }
    let oldCount = bufferSet.rowState.buffers.count
    let newCount = row + 1
    bufferSet.rowState.buffers.reserveCapacity(newCount)
    bufferSet.rowState.capacities.reserveCapacity(newCount)
    bufferSet.rowState.counts.reserveCapacity(newCount)
    bufferSet.rowLogicalToSlot.reserveCapacity(newCount)
    bufferSet.rowSlotSourceRows.reserveCapacity(newCount)
    for index in oldCount..<newCount {
        bufferSet.rowState.buffers.append(nil)
        bufferSet.rowState.capacities.append(0)
        bufferSet.rowState.counts.append(0)
        bufferSet.rowLogicalToSlot.append(index)
        bufferSet.rowSlotSourceRows.append(index)
    }
}

/// A buffer allocated outside the core redraw callback and installed into one
/// set's private two-slot row pool during the short publication phase.
struct SurfaceRowProvisionEntry {
    let setIndex: Int
    let row: Int
    let slot0: MTLBuffer?
    let slot0Capacity: Int
    let slot1: MTLBuffer?
    let slot1Capacity: Int
}

struct SurfaceRowProvisionMetrics {
    let liveBufferBytes: Int
    let liveBufferCount: Int
    let plannedReplacementBytes: Int
    let plannedReplacementCount: Int
    let allocationAttemptCount: Int
    let createdBufferBytes: Int
    let createdBufferCount: Int
}

struct SurfaceRowProvisionPlan {
    let rowCount: Int
    let entries: [SurfaceRowProvisionEntry]
    let metrics: SurfaceRowProvisionMetrics
}

enum SurfaceRowProvisionPlanResult {
    case ready(SurfaceRowProvisionPlan)
    case overBudget
    // Successfully allocated private buffers remain owned by this partial
    // plan. The caller publishes only those private capacities, then retries
    // the still-missing suffix; live rowState content remains untouched.
    case allocationFailed(SurfaceRowProvisionPlan)
}

enum SurfaceRowProvisionStatus: Equatable {
    case ready
    case retry
    case hardFailure
}

/// The per-row capacity demand all three provisioning paths derive the same
/// way: the bytes the row needs, and the largest capacity any set already has
/// for that row, normalised by surfaceCapacityBasisForDemand so a stale
/// oversized capacity does not keep the demand inflated.
///
/// Returns nil when the vertex count cannot be sized or exceeds the
/// per-buffer budget -- surfaceRowCapacityIsPrepared reads that as "not
/// prepared", the provisioning plan reads it as .overBudget.
///
/// This deliberately stops short of surfaceGrowCapacity. Only two of the
/// three callers can hoist that out of their per-set loop:
/// surfaceRowCapacityIsPrepared calls it inside the loop, so an empty
/// bufferSets never reaches it, and moving it out would turn a vacuous true
/// into false.
func surfaceRowCapacityDemand(
    bufferSets: [SurfaceBufferSet],
    row: Int,
    vertexCount: Int
) -> (neededBytes: Int, capacityBasis: Int)? {
    guard let neededBytes = surfaceSafeNeededBytes(vertexCount: max(0, vertexCount)),
          neededBytes <= surfaceMaxVertexBufferCapacity
    else { return nil }
    var basis = 0
    for set in bufferSets where row < set.rowState.capacities.count {
        basis = max(basis, set.rowState.capacities[row])
    }
    return (neededBytes, surfaceCapacityBasisForDemand(basis, neededBytes: neededBytes))
}

/// Whether one private row slot already satisfies a row's demand: it exists,
/// is at least requiredCapacity, and is not so much larger than the row needs
/// that it should be replaced with a right-sized buffer.
///
/// Pass nil / 0 for a slot the arrays do not reach; an absent slot is never
/// ready. That is what lets the three call sites share one predicate.
func surfaceRowSlotIsReady(
    buffer: MTLBuffer?,
    capacity: Int,
    requiredCapacity: Int,
    neededBytes: Int
) -> Bool {
    guard buffer != nil, capacity >= requiredCapacity else { return false }
    return !surfaceCapacityIsOversized(capacity, neededBytes: neededBytes)
}

/// What one row's capacity check owes the surface that asked.
enum SurfaceRowCapacityVerdict: Equatable {
    /// Storage already covers the row; it may be written.
    case ready
    /// Arguments out of range. The caller fails the flush but must NOT latch
    /// `rowCapacityHardFailure`: that flag is never cleared, so latching it on
    /// a soft condition permanently stops the surface from presenting. The
    /// terminal case is the provisioner's `.overBudget`, which pairs with the
    /// documented-terminal `zonvie_core_fail_render_budget`.
    case invalid
    /// Storage has to grow first. The caller folds these into its ledger under
    /// its own lock and fails the flush so the retry drives provisioning.
    case needsProvisioning(capacityRow: Int, requiredRows: Int, vertexCount: Int)
}

/// Decide what one row's capacity check owes, touching no surface state.
///
/// Both surfaces carried their own copy of this decision. The copies already
/// agreed on every term but the physical-row mapping — the main surface can be
/// asked about a row that is already physical, an external one never is — so
/// the difference is an argument, not a second implementation.
///
/// `mappingSetIndex` is the set whose logical→slot mapping places the row:
/// the write set while a flush is staging into it, the flush source otherwise.
func surfaceRowCapacityVerdict(
    bufferSets: [SurfaceBufferSet],
    row: Int,
    vertexCount: Int,
    totalRows: Int,
    maxRowBuffers: Int,
    mappingSetIndex: Int,
    rowIsPhysical: Bool
) -> SurfaceRowCapacityVerdict {
    let capacityRow: Int
    if !rowIsPhysical,
       mappingSetIndex >= 0,
       mappingSetIndex < bufferSets.count {
        capacityRow = surfacePhysicalCapacityRow(
            logicalRow: row,
            logicalToSlot: bufferSets[mappingSetIndex].rowLogicalToSlot
        )
    } else {
        capacityRow = row
    }
    if surfaceRowCapacityIsPrepared(
        bufferSets: bufferSets,
        row: capacityRow,
        vertexCount: vertexCount,
        totalRows: totalRows,
        maxRowBuffers: maxRowBuffers
    ) {
        return .ready
    }
    guard capacityRow >= 0, capacityRow < maxRowBuffers,
          totalRows >= 0, totalRows <= maxRowBuffers,
          surfaceSafeNeededBytes(vertexCount: max(0, vertexCount)) != nil
    else { return .invalid }
    return .needsProvisioning(
        capacityRow: capacityRow,
        requiredRows: max(totalRows, capacityRow + 1),
        vertexCount: max(0, vertexCount)
    )
}

func surfaceRowCapacityIsPrepared(
    bufferSets: [SurfaceBufferSet],
    row: Int,
    vertexCount: Int,
    totalRows: Int,
    maxRowBuffers: Int
) -> Bool {
    guard row >= 0, row < maxRowBuffers,
          totalRows >= 0, totalRows <= maxRowBuffers,
          let demand = surfaceRowCapacityDemand(
              bufferSets: bufferSets,
              row: row,
              vertexCount: vertexCount
          )
    else { return false }
    let neededBytes = demand.neededBytes

    let requiredRows = max(totalRows, row + 1)
    for set in bufferSets {
        guard set.rowState.buffers.count >= requiredRows,
              set.rowState.capacities.count >= requiredRows,
              set.rowState.counts.count >= requiredRows,
              set.rowLogicalToSlot.count >= requiredRows,
              set.rowSlotSourceRows.count >= requiredRows,
              set.detachPoolRowBuffers.count >= requiredRows,
              set.detachPoolRowCapacities.count >= requiredRows,
              set.privateRowBuffers0.count >= requiredRows,
              set.privateRowCapacities0.count >= requiredRows,
              set.privateRowBuffers1.count >= requiredRows,
              set.privateRowCapacities1.count >= requiredRows,
              set.privateRowNextSlot.count >= requiredRows
        else { return false }

        if neededBytes > 0 {
            guard let requiredCapacity = surfaceGrowCapacity(
                current: demand.capacityBasis,
                needed: max(1, neededBytes)
            ),
            surfaceRowSlotIsReady(
                buffer: set.privateRowBuffers0[row],
                capacity: set.privateRowCapacities0[row],
                requiredCapacity: requiredCapacity,
                neededBytes: neededBytes
            ),
            surfaceRowSlotIsReady(
                buffer: set.privateRowBuffers1[row],
                capacity: set.privateRowCapacities1[row],
                requiredCapacity: requiredCapacity,
                neededBytes: neededBytes
            )
            else { return false }
        }
    }
    return true
}

/// Allocate every missing private row buffer without touching live renderer
/// metadata. The owner excludes flush-bracket mutation while this plan is
/// built, then publishes it under its render-state lock.
func makeSurfaceRowProvisionPlan(
    bufferSets: [SurfaceBufferSet],
    device: MTLDevice,
    requiredRowCount: Int,
    requiredVertexCounts: [Int],
    maxRowBuffers: Int,
    shouldFailAllocationAtAttempt: ((Int) -> Bool)? = nil,
    budgetOwner: SurfaceRowProvisionBudget = .shared
) -> SurfaceRowProvisionPlanResult {
    guard requiredRowCount >= 0, requiredRowCount <= maxRowBuffers else { return .overBudget }
    var entries: [SurfaceRowProvisionEntry] = []
    entries.reserveCapacity(requiredRowCount * bufferSets.count)

    var provisionedBytes = 0
    var provisionedBufferCount = 0
    var liveBufferIDs = Set<ObjectIdentifier>()
    var liveBufferBytes = 0
    var liveBufferCount = 0
    var plannedReplacementBytes = 0
    var plannedReplacementCount = 0
    var allocationAttemptCount = 0
    var createdBufferBytes = 0
    var createdBufferCount = 0
    var liveBuffersForProcess: [MTLBuffer] = []
    var createdBuffersForProcess: [MTLBuffer] = []
    var budgetReservation: SurfaceRowProvisionBudget.Reservation?

    func metrics() -> SurfaceRowProvisionMetrics {
        SurfaceRowProvisionMetrics(
            liveBufferBytes: liveBufferBytes,
            liveBufferCount: liveBufferCount,
            plannedReplacementBytes: plannedReplacementBytes,
            plannedReplacementCount: plannedReplacementCount,
            allocationAttemptCount: allocationAttemptCount,
            createdBufferBytes: createdBufferBytes,
            createdBufferCount: createdBufferCount
        )
    }

    func allocationFailure() -> SurfaceRowProvisionPlanResult {
        if let reservation = budgetReservation {
            budgetReservation = nil
            if !budgetOwner.complete(reservation, createdBuffers: createdBuffersForProcess) {
                return .overBudget
            }
        }
        return .allocationFailed(SurfaceRowProvisionPlan(
            rowCount: requiredRowCount,
            entries: entries,
            metrics: metrics()
        ))
    }

    func appendProvisionEntry(
        setIndex: Int,
        row: Int,
        slot0: MTLBuffer?,
        existingSlot0Capacity: Int,
        slot1: MTLBuffer?,
        existingSlot1Capacity: Int,
        requiredCapacity: Int
    ) {
        guard slot0 != nil || slot1 != nil else { return }
        entries.append(SurfaceRowProvisionEntry(
            setIndex: setIndex,
            row: row,
            slot0: slot0,
            slot0Capacity: slot0 == nil ? existingSlot0Capacity : requiredCapacity,
            slot1: slot1,
            slot1Capacity: slot1 == nil ? existingSlot1Capacity : requiredCapacity
        ))
    }

    func accountLiveBuffer(_ buffer: MTLBuffer?) -> Bool {
        guard let buffer else { return true }
        let identity = ObjectIdentifier(buffer as AnyObject)
        guard liveBufferIDs.insert(identity).inserted else { return true }
        liveBuffersForProcess.append(buffer)
        let (nextBytes, overflow) = provisionedBytes.addingReportingOverflow(buffer.length)
        if overflow { return false }
        provisionedBytes = nextBytes
        provisionedBufferCount += 1
        return provisionedBytes <= surfaceMaxProvisionedRowBytes
            && provisionedBufferCount <= surfaceMaxProvisionedRowBufferCount
    }

    // Count every currently-live row buffer by Metal object identity. The
    // active and detach arrays intentionally alias buffers across sets during
    // COW publication; identity de-duplication counts each allocation once
    // while still charging old buffers that remain live during replacement.
    for set in bufferSets {
        for buffer in set.rowState.buffers where !accountLiveBuffer(buffer) { return .overBudget }
        for buffer in set.detachPoolRowBuffers where !accountLiveBuffer(buffer) { return .overBudget }
        for buffer in set.privateRowBuffers0 where !accountLiveBuffer(buffer) { return .overBudget }
        for buffer in set.privateRowBuffers1 where !accountLiveBuffer(buffer) { return .overBudget }
    }
    liveBufferBytes = provisionedBytes
    liveBufferCount = provisionedBufferCount

    // Account the allocation peak before creating any MTLBuffer. Replaced
    // buffers remain live in their sets until the completed plan is published.
    for row in 0..<requiredRowCount {
        let vertexCount = row < requiredVertexCounts.count ? requiredVertexCounts[row] : 0
        guard let demand = surfaceRowCapacityDemand(
            bufferSets: bufferSets,
            row: row,
            vertexCount: vertexCount
        ) else { return .overBudget }
        let neededBytes = demand.neededBytes
        guard neededBytes > 0 else { continue }
        guard let requiredCapacity = surfaceGrowCapacity(
            current: demand.capacityBasis,
            needed: max(1, neededBytes)
        ) else { return .overBudget }

        for set in bufferSets {
            let slot0Ready = surfaceRowSlotIsReady(
                buffer: row < set.privateRowBuffers0.count ? set.privateRowBuffers0[row] : nil,
                capacity: row < set.privateRowCapacities0.count ? set.privateRowCapacities0[row] : 0,
                requiredCapacity: requiredCapacity,
                neededBytes: neededBytes
            )
            let slot1Ready = surfaceRowSlotIsReady(
                buffer: row < set.privateRowBuffers1.count ? set.privateRowBuffers1[row] : nil,
                capacity: row < set.privateRowCapacities1.count ? set.privateRowCapacities1[row] : 0,
                requiredCapacity: requiredCapacity,
                neededBytes: neededBytes
            )
            for ready in [slot0Ready, slot1Ready] where !ready {
                let (nextBytes, overflow) = provisionedBytes.addingReportingOverflow(requiredCapacity)
                if overflow { return .overBudget }
                provisionedBytes = nextBytes
                provisionedBufferCount += 1
                let (nextReplacementBytes, replacementOverflow) = plannedReplacementBytes.addingReportingOverflow(requiredCapacity)
                if replacementOverflow { return .overBudget }
                plannedReplacementBytes = nextReplacementBytes
                plannedReplacementCount += 1
            }
        }
        if provisionedBytes > surfaceMaxProvisionedRowBytes
            || provisionedBufferCount > surfaceMaxProvisionedRowBufferCount {
            return .overBudget
        }
    }

    guard budgetOwner.observe(liveBuffersForProcess),
          let reservation = budgetOwner.reserve(
              bytes: plannedReplacementBytes,
              bufferCount: plannedReplacementCount
          )
    else { return .overBudget }
    budgetReservation = reservation
    defer {
        if let reservation = budgetReservation {
            budgetOwner.cancel(reservation)
        }
    }

    for row in 0..<requiredRowCount {
        let vertexCount = row < requiredVertexCounts.count ? requiredVertexCounts[row] : 0
        guard let demand = surfaceRowCapacityDemand(
            bufferSets: bufferSets,
            row: row,
            vertexCount: vertexCount
        ) else { return .overBudget }
        let neededBytes = demand.neededBytes
        guard neededBytes > 0 else { continue }

        for (setIndex, set) in bufferSets.enumerated() {
            guard let requiredCapacity = surfaceGrowCapacity(
                current: demand.capacityBasis,
                needed: max(1, neededBytes)
            ) else { return .overBudget }

            let existingSlot0 = row < set.privateRowBuffers0.count
                ? set.privateRowBuffers0[row]
                : nil
            let existingSlot0Capacity = row < set.privateRowCapacities0.count
                ? set.privateRowCapacities0[row]
                : 0
            let existingSlot1 = row < set.privateRowBuffers1.count
                ? set.privateRowBuffers1[row]
                : nil
            let existingSlot1Capacity = row < set.privateRowCapacities1.count
                ? set.privateRowCapacities1[row]
                : 0

            var slot0: MTLBuffer? = nil
            var slot1: MTLBuffer? = nil
            if !surfaceRowSlotIsReady(
                buffer: existingSlot0,
                capacity: existingSlot0Capacity,
                requiredCapacity: requiredCapacity,
                neededBytes: neededBytes
            ) {
                allocationAttemptCount += 1
                if shouldFailAllocationAtAttempt?(allocationAttemptCount) == true {
                    return allocationFailure()
                }
                guard let allocated = device.makeBuffer(
                    length: requiredCapacity,
                    options: .storageModeShared
                ) else { return allocationFailure() }
                slot0 = allocated
                createdBufferBytes += requiredCapacity
                createdBufferCount += 1
                createdBuffersForProcess.append(allocated)
            }
            if !surfaceRowSlotIsReady(
                buffer: existingSlot1,
                capacity: existingSlot1Capacity,
                requiredCapacity: requiredCapacity,
                neededBytes: neededBytes
            ) {
                allocationAttemptCount += 1
                if shouldFailAllocationAtAttempt?(allocationAttemptCount) == true {
                    appendProvisionEntry(
                        setIndex: setIndex,
                        row: row,
                        slot0: slot0,
                        existingSlot0Capacity: existingSlot0Capacity,
                        slot1: nil,
                        existingSlot1Capacity: existingSlot1Capacity,
                        requiredCapacity: requiredCapacity
                    )
                    return allocationFailure()
                }
                guard let allocated = device.makeBuffer(
                    length: requiredCapacity,
                    options: .storageModeShared
                ) else {
                    appendProvisionEntry(
                        setIndex: setIndex,
                        row: row,
                        slot0: slot0,
                        existingSlot0Capacity: existingSlot0Capacity,
                        slot1: nil,
                        existingSlot1Capacity: existingSlot1Capacity,
                        requiredCapacity: requiredCapacity
                    )
                    return allocationFailure()
                }
                slot1 = allocated
                createdBufferBytes += requiredCapacity
                createdBufferCount += 1
                createdBuffersForProcess.append(allocated)
            }
            appendProvisionEntry(
                setIndex: setIndex,
                row: row,
                slot0: slot0,
                existingSlot0Capacity: existingSlot0Capacity,
                slot1: slot1,
                existingSlot1Capacity: existingSlot1Capacity,
                requiredCapacity: requiredCapacity
            )
        }
    }
    if let reservation = budgetReservation {
        budgetReservation = nil
        guard budgetOwner.complete(reservation, createdBuffers: createdBuffersForProcess) else {
            return .overBudget
        }
    }
    return .ready(SurfaceRowProvisionPlan(
        rowCount: requiredRowCount,
        entries: entries,
        metrics: metrics()
    ))
}

/// Publish a completed provision plan. Callers hold their render-state lock
/// and have excluded a concurrent flush bracket.
func applySurfaceRowProvisionPlan(
    _ plan: SurfaceRowProvisionPlan,
    to bufferSets: [SurfaceBufferSet],
    maxRowBuffers: Int
) {
    guard plan.rowCount > 0 else { return }
    let lastRow = plan.rowCount - 1
    for set in bufferSets {
        ensureSurfaceRowStorage(bufferSet: set, lastRow, maxRowBuffers: maxRowBuffers)
        while set.detachPoolRowBuffers.count < plan.rowCount {
            set.detachPoolRowBuffers.append(nil)
            set.detachPoolRowCapacities.append(0)
        }
        while set.privateRowBuffers0.count < plan.rowCount {
            set.privateRowBuffers0.append(nil)
            set.privateRowCapacities0.append(0)
            set.privateRowBuffers1.append(nil)
            set.privateRowCapacities1.append(0)
            set.privateRowNextSlot.append(0)
        }
    }

    for entry in plan.entries {
        guard entry.setIndex >= 0, entry.setIndex < bufferSets.count,
              entry.row >= 0, entry.row < plan.rowCount
        else { continue }
        let set = bufferSets[entry.setIndex]
        if let slot0 = entry.slot0 {
            set.privateRowBuffers0[entry.row] = slot0
            set.privateRowCapacities0[entry.row] = entry.slot0Capacity
        }
        if let slot1 = entry.slot1 {
            set.privateRowBuffers1[entry.row] = slot1
            set.privateRowCapacities1[entry.row] = entry.slot1Capacity
        }
    }
}

/// Release GPU buffers belonging only to logical rows removed by a grid
/// contraction. The buffer-set arrays retain capacity for future growth, but
/// the expensive MTLBuffer objects and spare-pool references do not stay at the
/// historical row-count high-water mark. Call only for a write set that is not
/// GPU in flight. Dropping a reference is safe even when another COW set still
/// aliases the same object; ARC keeps that other set's read alive.
private func evictSurfaceRowsOutsideLogicalRange(
    bufferSet: SurfaceBufferSet,
    totalRows: Int
) {
    guard totalRows >= 0, totalRows < bufferSet.rowLogicalToSlot.count else { return }
    for logicalRow in totalRows..<bufferSet.rowLogicalToSlot.count {
        let slot = bufferSet.rowLogicalToSlot[logicalRow]
        guard slot >= 0, slot < bufferSet.rowState.buffers.count else { continue }
        bufferSet.rowState.buffers[slot] = nil
        bufferSet.rowState.capacities[slot] = 0
        bufferSet.rowState.counts[slot] = 0

        if slot < bufferSet.detachPoolRowBuffers.count {
            bufferSet.detachPoolRowBuffers[slot] = nil
        }
        if slot < bufferSet.detachPoolRowCapacities.count {
            bufferSet.detachPoolRowCapacities[slot] = 0
        }
        if slot < bufferSet.privateRowBuffers0.count {
            bufferSet.privateRowBuffers0[slot] = nil
            bufferSet.privateRowCapacities0[slot] = 0
        }
        if slot < bufferSet.privateRowBuffers1.count {
            bufferSet.privateRowBuffers1[slot] = nil
            bufferSet.privateRowCapacities1[slot] = 0
        }
    }
}

/// Record the layout on a row-mode set before a write, releasing the rows a
/// row-count change dropped.
func prepareSurfaceRowModeSetForWrite(bufferSet: SurfaceBufferSet, totalRows: Int, totalCols: Int) {
    let previousTotalRows = bufferSet.knownTotalRows
    bufferSet.knownTotalRows = max(0, totalRows)
    bufferSet.knownTotalCols = max(0, totalCols)
    bufferSet.rowState.usingRowBuffers = true

    // submitSurfaceRowVertices calls this once per dirty row. Clearing the
    // complete historical tail on every call made a D-row update after shrink
    // O(D * (peakRows - totalRows)). The tail only changes when dimensions do;
    // copied buffer sets already inherit the source set's cleared counts.
    if totalRows >= 0,
       totalRows != previousTotalRows,
       totalRows < bufferSet.rowLogicalToSlot.count {
        evictSurfaceRowsOutsideLogicalRange(bufferSet: bufferSet, totalRows: totalRows)
        // Zero counts for logical rows >= totalRows using the logical-to-slot
        // mapping. After scroll remap, slot indices are shuffled — zeroing by
        // raw slot index would corrupt data belonging to valid lower rows.
        for r in totalRows..<bufferSet.rowLogicalToSlot.count {
            let slot = bufferSet.rowLogicalToSlot[r]
            if slot >= 0, slot < bufferSet.rowState.counts.count {
                bufferSet.rowState.counts[slot] = 0
            }
        }
    }
}

/// Publish a zero-cell layout into a non-in-flight write set without allocating
/// or destroying backing storage. Commit-time retirement owns the actual
/// resource release so an aborted flush cannot alter the committed set.
func applySurfaceZeroCellLayout(
    bufferSet: SurfaceBufferSet,
    totalRows: Int,
    totalCols: Int
) -> Bool {
    guard totalRows >= 0,
          totalCols >= 0,
          totalRows == 0 || totalCols == 0
    else { return false }

    bufferSet.knownTotalRows = totalRows
    bufferSet.knownTotalCols = totalCols
    bufferSet.rowState.usingRowBuffers = true
    for index in bufferSet.rowState.counts.indices {
        bufferSet.rowState.counts[index] = 0
    }
    bufferSet.pendingScroll = nil
    return true
}

/// Drop oversized row backing only while replacing that row in a non-in-flight
/// write set after a column contraction. Other COW sets retain any aliased
/// MTLBuffer until their own GPU reads complete.
private func retireOversizedSurfaceRowStorage(
    bufferSet: SurfaceBufferSet,
    row: Int,
    neededBytes: Int
) {
    guard row >= 0, row < bufferSet.rowState.buffers.count else { return }

    if surfaceCapacityIsOversized(bufferSet.rowState.capacities[row], neededBytes: neededBytes) {
        bufferSet.rowState.buffers[row] = nil
        bufferSet.rowState.capacities[row] = 0
    }
    if row < bufferSet.detachPoolRowCapacities.count,
       surfaceCapacityIsOversized(bufferSet.detachPoolRowCapacities[row], neededBytes: neededBytes) {
        bufferSet.detachPoolRowBuffers[row] = nil
        bufferSet.detachPoolRowCapacities[row] = 0
    }
    if row < bufferSet.privateRowCapacities0.count,
       surfaceCapacityIsOversized(bufferSet.privateRowCapacities0[row], neededBytes: neededBytes) {
        bufferSet.privateRowBuffers0[row] = nil
        bufferSet.privateRowCapacities0[row] = 0
    }
    if row < bufferSet.privateRowCapacities1.count,
       surfaceCapacityIsOversized(bufferSet.privateRowCapacities1[row], neededBytes: neededBytes) {
        bufferSet.privateRowBuffers1[row] = nil
        bufferSet.privateRowCapacities1[row] = 0
    }
}

/// Retire a stale set against the largest row payload measured in the newly
/// committed layout. Call only for a set that is not GPU in flight. When
/// `includeActiveBuffers` is false, active row references remain intact and
/// only the detach/private candidates are reclaimed.
func retireSurfaceRowStorageForContractedLayout(
    bufferSet: SurfaceBufferSet,
    demandSet: SurfaceBufferSet,
    includeActiveBuffers: Bool
) {
    var peakNeededBytes = 0
    for count in demandSet.rowState.counts {
        guard let neededBytes = surfaceSafeNeededBytes(vertexCount: max(0, count)),
              neededBytes <= surfaceMaxVertexBufferCapacity
        else { return }
        peakNeededBytes = max(peakNeededBytes, neededBytes)
    }

    func isOversized(_ capacity: Int) -> Bool {
        guard capacity > 0 else { return false }
        if peakNeededBytes == 0 { return true }
        return capacity > peakNeededBytes * 2
    }

    if includeActiveBuffers {
        for row in bufferSet.rowState.capacities.indices
        where isOversized(bufferSet.rowState.capacities[row]) {
            bufferSet.rowState.buffers[row] = nil
            bufferSet.rowState.capacities[row] = 0
        }
    }
    for row in bufferSet.detachPoolRowCapacities.indices
    where isOversized(bufferSet.detachPoolRowCapacities[row]) {
        bufferSet.detachPoolRowBuffers[row] = nil
        bufferSet.detachPoolRowCapacities[row] = 0
    }
    for row in bufferSet.privateRowCapacities0.indices
    where isOversized(bufferSet.privateRowCapacities0[row]) {
        bufferSet.privateRowBuffers0[row] = nil
        bufferSet.privateRowCapacities0[row] = 0
    }
    for row in bufferSet.privateRowCapacities1.indices
    where isOversized(bufferSet.privateRowCapacities1[row]) {
        bufferSet.privateRowBuffers1[row] = nil
        bufferSet.privateRowCapacities1[row] = 0
    }
}

/// Durable retirement state for the three row-buffer sets owned by a surface.
/// A fixed representation avoids allocation when commits or GPU completions
/// update the state.
struct SurfaceRowStorageRetirementState {
    private var pending0 = false
    private var pending1 = false
    private var pending2 = false

    mutating func markPending(_ index: Int) {
        switch index {
        case 0: pending0 = true
        case 1: pending1 = true
        case 2: pending2 = true
        default: break
        }
    }

    mutating func clearPending(_ index: Int) {
        switch index {
        case 0: pending0 = false
        case 1: pending1 = false
        case 2: pending2 = false
        default: break
        }
    }

    func isPending(_ index: Int) -> Bool {
        switch index {
        case 0: return pending0
        case 1: return pending1
        case 2: return pending2
        default: return false
        }
    }

    var hasPending: Bool {
        pending0 || pending1 || pending2
    }
}

/// Record a contraction for every set, then retire each idle set against the
/// latest committed demand. Busy sets remain pending until their GPU
/// completion calls this function again. Looking up the demand by committed
/// index, rather than copying row counts into the pending state, makes a
/// repeated contraction automatically supersede an older demand without a
/// per-frame allocation.
/// Release one buffer set's GPU read and let any storage that was waiting on it
/// retire.
///
/// Getting the guard wrong strands a set as permanently in-flight, which
/// `beginFlush` then refuses forever, so it is worth having in one place.
func completeSurfaceGpuRead(
    setIndex: Int,
    gpuInFlightCount: inout [Int],
    bufferSets: [SurfaceBufferSet],
    committedSetIndex: Int,
    retirement: inout SurfaceRowStorageRetirementState
) {
    // A release without a matching mark is a double release or a mark/complete
    // index mismatch; the guard below only keeps Release from going negative.
    assert(setIndex >= 0 && setIndex < gpuInFlightCount.count && gpuInFlightCount[setIndex] > 0,
           "GPU read released for a set that was never marked in flight")
    guard setIndex >= 0,
          setIndex < gpuInFlightCount.count,
          gpuInFlightCount[setIndex] > 0
    else { return }
    gpuInFlightCount[setIndex] -= 1
    serviceSurfaceRowStorageRetirement(
        bufferSets: bufferSets,
        gpuInFlightCount: gpuInFlightCount,
        committedSetIndex: committedSetIndex,
        layoutContracted: false,
        state: &retirement
    )
}

/// Cycle the input context so the system IME candidate window picks up the
/// current Light/Dark appearance — unless the user is mid-composition, where
/// cycling would break the session.
///
/// A rule, not plumbing, and it was written out on both surfaces.
func surfaceCycleInputContextForAppearance(_ context: NSTextInputContext?, hasMarkedText: Bool) {
    guard let context, !hasMarkedText else { return }
    context.deactivate()
    context.activate()
}

func serviceSurfaceRowStorageRetirement(
    bufferSets: [SurfaceBufferSet],
    gpuInFlightCount: [Int],
    committedSetIndex: Int,
    layoutContracted: Bool,
    state: inout SurfaceRowStorageRetirementState
) {
    guard bufferSets.count == 3,
          gpuInFlightCount.count == 3,
          committedSetIndex >= 0,
          committedSetIndex < bufferSets.count
    else { return }

    if layoutContracted {
        for index in bufferSets.indices {
            state.markPending(index)
        }
    }

    let demandSet = bufferSets[committedSetIndex]
    if state.hasPending {
        let committedLayoutIsEmpty =
            demandSet.knownTotalRows == 0 || demandSet.knownTotalCols == 0
        for index in bufferSets.indices
        where state.isPending(index) && gpuInFlightCount[index] == 0 {
            retireSurfaceRowStorageForContractedLayout(
                bufferSet: bufferSets[index],
                demandSet: demandSet,
                includeActiveBuffers: index != committedSetIndex || committedLayoutIsEmpty
            )
            state.clearPending(index)
        }
    }
}

/// Ensure a writable row buffer for the given slot.
/// If the current buffer is shared with the source set (COW), detach by
/// taking a buffer from the detach pool (saved in copySurfaceBufferSetRowState).
/// A new MTLBuffer via device.makeBuffer is only created when no pool buffer
/// of sufficient capacity exists.
func ensureSurfaceRowBuffer(
    bufferSet: SurfaceBufferSet,
    sourceSet: SurfaceBufferSet?,
    device: MTLDevice,
    row: Int,
    vertexCount: Int,
    maxRowBuffers: Int,
    allowAllocation: Bool = true,
    inflightRowBuffers: (MTLBuffer?, MTLBuffer?) = (nil, nil),
    onBudgetRefused: () -> Void = {}
) -> MTLBuffer? {
    guard row >= 0 && row < maxRowBuffers else { return nil }
    if allowAllocation {
        ensureSurfaceRowStorage(bufferSet: bufferSet, row, maxRowBuffers: maxRowBuffers)
    }
    guard row < bufferSet.rowState.buffers.count else { return nil }
    guard let neededBytes = surfaceSafeNeededBytes(vertexCount: max(0, vertexCount)) else { return nil }

    // Check if we share this buffer with the source (committed) set.
    let srcRowBuffer = sourceSet.flatMap { src in
        row < src.rowState.buffers.count ? src.rowState.buffers[row] : nil
    }
    let sharesSource = sourceSet != nil && srcRowBuffer != nil
        && bufferSet.rowState.buffers[row] === srcRowBuffer

    let activeCapacity = bufferSet.rowState.capacities[row]
    let needsNewBuffer = sharesSource
        || bufferSet.rowState.buffers[row] == nil
        || neededBytes > activeCapacity
        || surfaceCapacityIsOversized(activeCapacity, neededBytes: neededBytes)

    if needsNewBuffer {
        let capacityBasis = surfaceCapacityBasisForDemand(
            activeCapacity,
            neededBytes: neededBytes
        )
        guard let nextCap = surfaceGrowCapacity(
            current: capacityBasis,
            needed: max(1, neededBytes)
        ) else { return nil }

        // Try to reuse a buffer from the detach pool (saved before shallow copy).
        // Guard: the pool buffer must not alias the source (committed) buffer
        // NOR the same-slot buffer of a GPU in-flight set.
        // - src exclusion is unconditional: draw() can mark the committed set
        //   in-flight at any moment between this check and the caller's
        //   memcpy (check-then-write race).
        // - inflightRowBuffers covers OLDER sets the GPU is still reading
        //   (one per surface, whose in-flight semaphore is 1): the COW chain
        //   can leave the same buffer object shared into a set that is
        //   in-flight while src already holds a detached replacement, so
        //   comparing against src alone misses it (torn row mid-scroll).
        //
        // Reuse deliberately accepts storage larger than this row needs. The
        // oversize rejection belonged to an earlier async provisioning, which
        // reached here with allowAllocation: false so the provisioner refilled
        // the slot off the redraw callback; synchronous allocation is back
        // at the hot sites now, so the same rejection would now land as
        // device.makeBuffer() inside the callback (the provisioner survives as
        // the allocation-failure fallback). Whether it fires depends on how the
        // row widths a slot sees line up with the pool-and-ring cycle, not on
        // any single width ratio: four rotating widths measured 45 allocations
        // per flush where two or three measured none. Worst case is a flush
        // that re-submits every row, where a slot warmed to its widest demand
        // misses on every narrower one: 26.7 makeBuffer per flush against 0.02,
        // with resident growth unbounded against flat (0.77 against 0.06 when
        // the scroll fast path resubmits only the vacated rows).
        //
        // Oversize storage is reclaimed by the retire* helpers on layout
        // contraction, not here. Content narrowing at a constant window size
        // is never reclaimed; that costs a per-slot high-water mark, measured
        // at 12.5 MB retained for 60x200.
        var reused = false
        if row < bufferSet.detachPoolRowBuffers.count,
           let poolBuf = bufferSet.detachPoolRowBuffers[row],
           row < bufferSet.detachPoolRowCapacities.count,
           bufferSet.detachPoolRowCapacities[row] >= nextCap,
           poolBuf !== srcRowBuffer,
           poolBuf !== inflightRowBuffers.0,
           poolBuf !== inflightRowBuffers.1
        {
            bufferSet.rowState.buffers[row] = poolBuf
            bufferSet.rowState.capacities[row] = bufferSet.detachPoolRowCapacities[row]
            bufferSet.detachPoolRowBuffers[row] = nil  // consumed
            reused = true
        }

        if !reused {
            // Prefer this set's per-row private slots over device.makeBuffer();
            // see the privateRowBuffers0/1 field comment for why there are two
            // and why fresh allocations here grow phys_footprint.
            if !allowAllocation && (
                bufferSet.privateRowBuffers0.count <= row ||
                bufferSet.privateRowCapacities0.count <= row ||
                bufferSet.privateRowBuffers1.count <= row ||
                bufferSet.privateRowCapacities1.count <= row ||
                bufferSet.privateRowNextSlot.count <= row
            ) {
                return nil
            }
            while bufferSet.privateRowBuffers0.count <= row {
                bufferSet.privateRowBuffers0.append(nil)
                bufferSet.privateRowCapacities0.append(0)
                bufferSet.privateRowBuffers1.append(nil)
                bufferSet.privateRowCapacities1.append(0)
                bufferSet.privateRowNextSlot.append(0)
            }

            // Try slots in order [nextSlot, otherSlot]. Use the first slot
            // whose buffer satisfies cap AND is not aliased with src or a
            // GPU in-flight set's same-slot buffer (the COW chain spreads
            // private buffers across sets, see comment above).
            let primarySlot = bufferSet.privateRowNextSlot[row]
            var pickedSlotIdx: Int = -1
            for tryIdx in 0..<2 {
                let slot = (primarySlot + tryIdx) % 2
                let buf = (slot == 0) ? bufferSet.privateRowBuffers0[row] : bufferSet.privateRowBuffers1[row]
                let cap = (slot == 0) ? bufferSet.privateRowCapacities0[row] : bufferSet.privateRowCapacities1[row]
                if let priv = buf, cap >= nextCap, priv !== srcRowBuffer,
                   priv !== inflightRowBuffers.0, priv !== inflightRowBuffers.1 {
                    pickedSlotIdx = slot
                    bufferSet.rowState.buffers[row] = priv
                    bufferSet.rowState.capacities[row] = cap
                    break
                }
            }

            if pickedSlotIdx >= 0 {
                // Reuse: toggle nextSlot so future detaches alternate naturally.
                bufferSet.privateRowNextSlot[row] = 1 - pickedSlotIdx
            } else {
                guard allowAllocation else { return nil }
                // Both private slots are unusable (nil, too small, or aliased).
                // Allocate a fresh buffer into the primary slot. Old contents
                // (if any) are dropped from this set; ARC will eventually
                // release once other sets drop their COW references.
                // Charged to the process ledger like the provisioner's own
                // allocations. A refusal is terminal, not an allocation
                // failure a retry could get past, so the caller is told.
                let budget = SurfaceRowProvisionBudget.shared
                var newBuf: MTLBuffer?
                if let reservation = budget.reserve(bytes: nextCap, bufferCount: 1) {
                    newBuf = device.makeBuffer(length: nextCap, options: .storageModeShared)
                    if let newBuf {
                        _ = budget.complete(reservation, createdBuffers: [newBuf])
                    } else {
                        budget.cancel(reservation)
                    }
                } else {
                    onBudgetRefused()
                }
                if newBuf == nil {
                    bufferSet.rowState.capacities[row] = 0
                    bufferSet.rowState.buffers[row] = nil
                    return nil
                }
                if primarySlot == 0 {
                    bufferSet.privateRowBuffers0[row] = newBuf
                    bufferSet.privateRowCapacities0[row] = nextCap
                } else {
                    bufferSet.privateRowBuffers1[row] = newBuf
                    bufferSet.privateRowCapacities1[row] = nextCap
                }
                bufferSet.rowState.buffers[row] = newBuf
                bufferSet.rowState.capacities[row] = nextCap
                bufferSet.privateRowNextSlot[row] = 1 - primarySlot
            }
        }
    }
    return bufferSet.rowState.buffers[row]
}

private func reverseSurfaceRowSlots(_ slots: inout [Int], in range: Range<Int>) {
    var lower = range.lowerBound
    var upper = range.upperBound - 1
    while lower < upper {
        slots.swapAt(lower, upper)
        lower += 1
        upper -= 1
    }
}

func remapSurfaceRowSlots(
    bufferSet: SurfaceBufferSet,
    rowStart: Int,
    rowEnd: Int,
    rowsDelta: Int,
    totalRows: Int,
    totalCols: Int,
    maxRowBuffers: Int
) {
    prepareSurfaceRowModeSetForWrite(bufferSet: bufferSet, totalRows: totalRows, totalCols: totalCols)
    let regionHeight = rowEnd - rowStart
    guard rowsDelta != Int.min else { return }
    let shift = abs(rowsDelta)
    guard shift > 0, shift < regionHeight else { return }
    ensureSurfaceRowStorage(bufferSet: bufferSet, rowEnd - 1, maxRowBuffers: maxRowBuffers)
    guard rowEnd <= bufferSet.rowLogicalToSlot.count else { return }

    if rowsDelta > 0 {
        // Rotate left in place. Building Array(slice) here allocated on every
        // scroll event, which is part of the redraw hot path.
        reverseSurfaceRowSlots(&bufferSet.rowLogicalToSlot, in: rowStart..<(rowStart + shift))
        reverseSurfaceRowSlots(&bufferSet.rowLogicalToSlot, in: (rowStart + shift)..<rowEnd)
        reverseSurfaceRowSlots(&bufferSet.rowLogicalToSlot, in: rowStart..<rowEnd)
        for logicalRow in (rowEnd - shift)..<rowEnd {
            let slot = bufferSet.rowLogicalToSlot[logicalRow]
            bufferSet.rowState.counts[slot] = 0
            bufferSet.rowSlotSourceRows[slot] = logicalRow
        }
    } else {
        // Rotate right in place, retaining the Array's storage.
        reverseSurfaceRowSlots(&bufferSet.rowLogicalToSlot, in: rowStart..<rowEnd)
        reverseSurfaceRowSlots(&bufferSet.rowLogicalToSlot, in: rowStart..<(rowStart + shift))
        reverseSurfaceRowSlots(&bufferSet.rowLogicalToSlot, in: (rowStart + shift)..<rowEnd)
        for logicalRow in rowStart..<(rowStart + shift) {
            let slot = bufferSet.rowLogicalToSlot[logicalRow]
            bufferSet.rowState.counts[slot] = 0
            bufferSet.rowSlotSourceRows[slot] = logicalRow
        }
    }
}

/// Carry a grid's pending redraw rows with the content a row shift moved.
///
/// `remapSurfaceRowSlots` rotates logical rows onto other slots, so a row marked
/// before the shift describes content that is no longer there: with the GPU blit
/// accepted, the row it moved TO is never repainted and keeps what the copy
/// dragged into it. `rowsDelta > 0` means content moved up, so what was row
/// `r + rowsDelta` is now row `r`.
///
/// The vacated band is marked, not cleared: those rows lost their vertices and
/// have to be repainted regardless. Mirrors Windows `shiftRowBits`, including
/// its no-op guards -- the core never stages a shift at or past the region
/// height, and `remapSurfaceRowSlots` declines the same ones.
func shiftSurfaceRowIndices(
    _ rows: inout IndexSet,
    rowStart: Int,
    rowEnd: Int,
    rowsDelta: Int
) {
    guard rowsDelta != 0, rowEnd > rowStart, rowStart >= 0 else { return }
    let shift = abs(rowsDelta)
    guard shift < rowEnd - rowStart else { return }

    let region = rowStart..<rowEnd
    var moved = IndexSet()
    for row in rows.intersection(IndexSet(integersIn: region)) {
        let destination = row - rowsDelta
        if region.contains(destination) { moved.insert(destination) }
    }
    rows.remove(integersIn: region)
    rows.formUnion(moved)

    let vacatedStart = rowsDelta > 0 ? rowEnd - shift : rowStart
    rows.insert(integersIn: vacatedStart..<(vacatedStart + shift))
}

/// Copy buffer set state from source to destination for the start of a new flush.
/// Before copying src's buffer references into dst's independently-owned Array,
/// dst's own buffers are saved into the detach pool. On buffer detach, pool buffers
/// are reused instead of calling device.makeBuffer(), keeping the total
/// MTLBuffer count bounded at 3 sets × rows.
func copySurfaceBufferSetRowState(from src: SurfaceBufferSet, to dst: SurfaceBufferSet) {
    let destinationRowsBeforeCopy = dst.knownTotalRows
    let destinationColsBeforeCopy = dst.knownTotalCols
    // Save dst's own row buffers into the detach pool before overwriting. Copy
    // into independently-owned, retained-capacity Arrays: assigning the Arrays
    // here would share Swift backing storage and force an O(rows) COW allocation
    // on the first row mutation of every flush.
    dst.detachPoolRowBuffers.removeAll(keepingCapacity: true)
    dst.detachPoolRowBuffers.append(contentsOf: dst.rowState.buffers)
    dst.detachPoolRowCapacities.removeAll(keepingCapacity: true)
    dst.detachPoolRowCapacities.append(contentsOf: dst.rowState.capacities)
    dst.knownTotalRows = src.knownTotalRows
    dst.knownTotalCols = src.knownTotalCols
    dst.fontGeneration = src.fontGeneration
    dst.rowState.buffers.removeAll(keepingCapacity: true)
    dst.rowState.buffers.append(contentsOf: src.rowState.buffers)
    dst.rowState.capacities.removeAll(keepingCapacity: true)
    dst.rowState.capacities.append(contentsOf: src.rowState.capacities)
    dst.rowState.counts.removeAll(keepingCapacity: true)
    dst.rowState.counts.append(contentsOf: src.rowState.counts)
    dst.rowState.usingRowBuffers = src.rowState.usingRowBuffers
    dst.rowLogicalToSlot.removeAll(keepingCapacity: true)
    dst.rowLogicalToSlot.append(contentsOf: src.rowLogicalToSlot)
    dst.rowSlotSourceRows.removeAll(keepingCapacity: true)
    dst.rowSlotSourceRows.append(contentsOf: src.rowSlotSourceRows)
    if src.knownTotalRows < destinationRowsBeforeCopy {
        // Evict after installing the source mapping. Scroll remaps make the
        // logical tail a non-contiguous set of physical slots; using dst's old
        // mapping here could release a still-live copied row and retain an old
        // tail buffer. This single scan clears copied row references plus the
        // write set's detach/private candidates for exactly the new tail.
        evictSurfaceRowsOutsideLogicalRange(
            bufferSet: dst,
            totalRows: src.knownTotalRows
        )
    }
    // Zero-column retirement is owned by commit, which can include the newly
    // committed active set. Doing it here would also discard narrow private
    // buffers provisioned for a following zero-to-narrow expansion.
    if src.knownTotalCols > 0, src.knownTotalCols < destinationColsBeforeCopy {
        retireSurfaceRowStorageForContractedLayout(
            bufferSet: dst,
            demandSet: src,
            includeActiveBuffers: false
        )
    }
    // The correct reset for a set two rotations old, so callers must stage a
    // new shift only AFTER the prepare that runs this copy.
    dst.pendingScroll = nil
}

/// Bring only selected logical rows in `dst` up to the committed `src` state.
///
/// This is the steady-state counterpart to `copySurfaceBufferSetRowState` for
/// the main renderer's triple buffer. Each set keeps complete, independently
/// owned metadata arrays, while the renderer records which rows a non-committed
/// set missed. A one-row update can therefore synchronize only the few rows
/// changed since that set was last committed instead of retaining/copying every
/// row reference at the start of the flush.
///
/// Returns false when the two sets do not have the same logical-to-physical
/// mapping. That means a structural operation (scroll/remap/resize) crossed the
/// sparse history; callers must use the full-copy helper in that case.
func copySurfaceBufferSetRows(
    from src: SurfaceBufferSet,
    to dst: SurfaceBufferSet,
    logicalRows: [UInt32],
    maxRowBuffers: Int
) -> Bool {
    // Validate the entire patch before changing dst. Sparse synchronization is
    // a steady-state path: if storage/mapping/pool shape differs, the caller's
    // full-copy fallback owns any required growth and performs one atomic
    // metadata replacement rather than observing a partially patched set.
    for storedRow in logicalRows {
        let logicalRow = Int(storedRow)
        guard logicalRow >= 0,
              logicalRow < src.rowLogicalToSlot.count
        else { return false }

        let slot = src.rowLogicalToSlot[logicalRow]
        guard slot >= 0,
              slot < src.rowState.buffers.count,
              slot < src.rowState.capacities.count,
              slot < src.rowState.counts.count,
              slot < src.rowSlotSourceRows.count,
              slot < maxRowBuffers,
              logicalRow < dst.rowLogicalToSlot.count,
              dst.rowLogicalToSlot[logicalRow] == slot,
              slot < dst.rowState.buffers.count,
              slot < dst.rowState.capacities.count,
              slot < dst.rowState.counts.count,
              slot < dst.rowSlotSourceRows.count,
              slot < dst.detachPoolRowBuffers.count,
              slot < dst.detachPoolRowCapacities.count
        else { return false }
    }

    for storedRow in logicalRows {
        let logicalRow = Int(storedRow)
        let slot = src.rowLogicalToSlot[logicalRow]
        // Preserve dst's previous physical buffer as its detach candidate
        // before installing src's committed reference. ensureSurfaceRowBuffer
        // still rejects candidates aliasing src or an in-flight set.
        dst.detachPoolRowBuffers[slot] = dst.rowState.buffers[slot]
        dst.detachPoolRowCapacities[slot] = dst.rowState.capacities[slot]

        dst.rowState.buffers[slot] = src.rowState.buffers[slot]
        dst.rowState.capacities[slot] = src.rowState.capacities[slot]
        dst.rowState.counts[slot] = src.rowState.counts[slot]
        dst.rowSlotSourceRows[slot] = src.rowSlotSourceRows[slot]
    }

    dst.knownTotalRows = src.knownTotalRows
    dst.knownTotalCols = src.knownTotalCols
    dst.fontGeneration = src.fontGeneration
    dst.rowState.usingRowBuffers = src.rowState.usingRowBuffers
    dst.pendingScroll = nil
    return true
}

/// Bring a freshly picked write set's row state up to date from the set it
/// rotates off, patching only the rows that went stale where that is sound.
///
/// `needsFullSync` is the caller's barrier flag: a structural transition it
/// already knows crossed this set. The second full copy is NOT an
/// optimisation being skipped — a missed structural transition must never be
/// approximated by row patches, because mappings are frame state, not per-row
/// content, so a sparse patch that reports a mapping mismatch falls all the way
/// back to a full copy.
///
/// Returns what it did and how many rows that touched, which both surfaces
/// report under their own perf-log key.
func syncSurfaceWriteSetRowState(
    from src: SurfaceBufferSet,
    to dst: SurfaceBufferSet,
    staleRows: [UInt32],
    needsFullSync: Bool,
    maxRowBuffers: Int
) -> (mode: String, syncedRows: Int) {
    if needsFullSync {
        copySurfaceBufferSetRowState(from: src, to: dst)
        return ("full_barrier", src.rowState.buffers.count)
    }
    if copySurfaceBufferSetRows(
        from: src,
        to: dst,
        logicalRows: staleRows,
        maxRowBuffers: maxRowBuffers
    ) {
        return ("sparse", staleRows.count)
    }
    copySurfaceBufferSetRowState(from: src, to: dst)
    return ("full_mapping_fallback", src.rowState.buffers.count)
}

/// Submit vertices for a single row into a SurfaceBufferSet.
/// Shared between GridSurfaceRenderer and ExternalGridView.
///
/// - Parameters:
///   - target: The buffer set to write into (write set during flush, or committed set)
///   - ptr: Raw pointer to vertex data (nil clears the row). Must point to
///          memory laid out as `Vertex` (same layout as `zonvie_vertex`).
///   - totalCols: Total columns in the grid (used to detect structural shrink)
///   - inflightRowBuffers: Resolves the physical slot index to the same-slot
///          buffers of the sets currently GPU in-flight (up to two; nil when
///          none). Used by ensureSurfaceRowBuffer's alias guard; a closure
///          because the slot is only known after the logical->slot lookup
///          below.
/// Returns false when the row's content could NOT be written (capacity
/// overflow or MTLBuffer allocation failure) — the caller must treat this as
/// a flush failure (abort/cancel + force a resend), not silently commit a
/// buffer set with an empty/stale row. Returns true both on a successful
/// write AND on a legitimate "clear this row" call (nil ptr / count == 0).
@discardableResult
func submitSurfaceRowVertices(
    target: SurfaceBufferSet,
    sourceSet: SurfaceBufferSet?,
    device: MTLDevice,
    rowStart: Int,
    ptr: UnsafeRawPointer?,
    count: Int,
    maxRowBuffers: Int,
    totalRows: Int,
    totalCols: Int,
    allowAllocation: Bool = true,
    inflightRowBuffers: (Int) -> (MTLBuffer?, MTLBuffer?) = { _ in (nil, nil) },
    onBudgetRefused: () -> Void = {}
) -> Bool {
    let columnsContracted =
        (sourceSet?.knownTotalCols ?? 0) > totalCols || target.knownTotalCols > totalCols
    prepareSurfaceRowModeSetForWrite(bufferSet: target, totalRows: totalRows, totalCols: totalCols)

    guard rowStart >= 0, rowStart < maxRowBuffers else { return false }
    let row = rowStart

    if allowAllocation {
        ensureSurfaceRowStorage(bufferSet: target, row, maxRowBuffers: maxRowBuffers)
    }
    guard row < target.rowLogicalToSlot.count else { return false }
    let slot = target.rowLogicalToSlot[row]
    guard slot >= 0 && slot < target.rowState.buffers.count else { return false }

    guard let neededBytes = surfaceSafeNeededBytes(vertexCount: max(0, count)),
          neededBytes <= surfaceMaxVertexBufferCapacity
    else {
        target.rowState.counts[slot] = 0
        return false
    }
    if columnsContracted && allowAllocation {
        retireOversizedSurfaceRowStorage(
            bufferSet: target,
            row: slot,
            neededBytes: neededBytes
        )
    }

    guard count > 0, let validPtr = ptr else {
        target.rowState.counts[slot] = 0
        if slot < target.rowSlotSourceRows.count {
            target.rowSlotSourceRows[slot] = row
        }
        return true
    }

    guard let dstBuffer = ensureSurfaceRowBuffer(
        bufferSet: target,
        sourceSet: sourceSet,
        device: device,
        row: slot,
        vertexCount: count,
        maxRowBuffers: maxRowBuffers,
        allowAllocation: allowAllocation,
        inflightRowBuffers: inflightRowBuffers(slot),
        onBudgetRefused: onBudgetRefused
    ) else {
        target.rowState.counts[slot] = 0
        return false
    }

    memcpy(dstBuffer.contents(), validPtr, count * MemoryLayout<Vertex>.stride)
    target.rowState.counts[slot] = count
    if slot < target.rowSlotSourceRows.count {
        target.rowSlotSourceRows[slot] = row
    }
    return true
}

/// The scroll entry that displaces `gridId` this frame, or nil when nothing
/// does. `offsets` is sorted by grid_id, which updateScrollOffsets guarantees
/// and the shader's own per-vertex lookup already relies on.
func surfaceScrollOffset(
    gridId: Int64,
    offsets: [GridSurfaceRenderer.ScrollOffset]
) -> GridSurfaceRenderer.ScrollOffset? {
    let key = Int32(truncatingIfNeeded: gridId)
    var lo = 0
    var hi = offsets.count
    while lo < hi {
        let mid = lo + (hi - lo) / 2
        if offsets[mid].grid_id < key { lo = mid + 1 } else { hi = mid }
    }
    guard lo < offsets.count, offsets[lo].grid_id == key else { return nil }
    return offsets[lo]
}

/// Where a bodily-moved layer actually lands.
///
/// `move_all` translates every one of a layer's vertices, so the layer can be
/// drawn at a shifted origin instead, with no scroll offset bound at all. Clip
/// and geometry then live in one space: the scissor stays the layer's own size
/// and cannot reach a neighbouring layer, which matters because floats stack
/// edge to edge and a layer's background pass overwrites under blur.
/// ExternalGridView.drawHostedLayers does the same for its hosted grids.
///
/// `offset_y` is NDC against the cell-snapped viewport the layer transform maps
/// into, so `viewportHeightPx` recovers pixels exactly; +y is down in the pixel
/// space the core emits, hence the negation.
func displacedLayerOriginPx(
    originPx: simd_float2,
    offset: GridSurfaceRenderer.ScrollOffset,
    viewportHeightPx: Float
) -> simd_float2 {
    guard viewportHeightPx > 0, offset.offset_y.isFinite else { return originPx }
    return simd_float2(originPx.x, originPx.y - offset.offset_y * viewportHeightPx / 2)
}

/// The displacement, in pixels, a surface folds into the shared shader cursor
/// rect this frame, or nil when the cursor is not this surface's to displace.
///
/// The rect is one value for every surface and each folds in the displacement
/// IT draws the cursor's grid with. Two facts decide, the same way on both
/// surfaces: the rect's grid is this surface's when it is the grid its own
/// committed cursor owner names; and the displacement is recovered from the
/// offset that grid is DRAWN with — debt and all — against the viewport height
/// the NDC was built on, so the effect and the body cannot answer different
/// numbers. The main surface used to take the pixels from the input side and
/// fold the debt in separately; the external one recovered them here. Both are
/// the same value while the height is the latched one, and this is the shorter
/// road to it. A grid with no offset stands still, and so does its effect.
func surfaceShaderCursorOffsetPx(
    rawGridId: Int64,
    ownerGridId: Int64,
    offset: GridSurfaceRenderer.ScrollOffset?,
    viewportHeightPx: Float
) -> Float? {
    guard rawGridId == ownerGridId else { return nil }
    guard let offset, viewportHeightPx > 0, offset.offset_y.isFinite else { return 0 }
    return -offset.offset_y * viewportHeightPx / 2.0
}

/// Horizontal wheel events owed for a scroll input. The result is signed:
/// positive sends "left", negative "right". A wheel (non-precise) event is one
/// event per input; a swipe banks its travel and pays one event per `stepPx`.
/// A swipe that is mostly vertical carries sideways jitter and pays nothing.
struct HorizontalScrollAccumulator {
    private var pendingPx: CGFloat = 0

    mutating func consume(deltaX: CGFloat, deltaY: CGFloat, precise: Bool, scale: CGFloat, stepPx: CGFloat) -> Int {
        guard deltaX != 0 else { return 0 }
        guard precise else {
            pendingPx = 0
            return deltaX > 0 ? 1 : -1
        }
        guard stepPx > 0, abs(deltaX) > abs(deltaY) else {
            pendingPx = 0
            return 0
        }
        pendingPx += deltaX * scale
        let steps = Int(pendingPx / stepPx)
        pendingPx -= CGFloat(steps) * stepPx
        return steps
    }
}

// MARK: - Sideways scroll ease (src/core/hscroll_ease.zig)

/// A window's text area in its grid, in cells (zonvie_hscroll_region).
struct HScrollRegion: Equatable {
    var row: Int
    var rows: Int
    var col: Int
    var cols: Int
}

/// zonvie_hscroll_passes: x in pixels from the grid's left edge, clips
/// half-open. `oldSlot` < 0: no kept frame covers the old clip.
struct HScrollPasses: Equatable {
    var newDxPx: Int
    var newClipX0Px: Int
    var newClipX1Px: Int
    var oldSlot: Int
    var oldDxPx: Int
    var oldClipX0Px: Int
    var oldClipX1Px: Int
}

/// What a commit does to one grid's sideways ease before its new rows
/// replace the old.
enum HScrollCommitAction: Equatable {
    /// The flush did not move the view sideways: an ease in flight goes on.
    case leave
    /// Zero the ease and drop its kept frames.
    case reset
    /// Hand the shift to zonvie_hscroll_ease_seed.
    case seed
}

/// A vertical move and a sideways ease never run together, and the vertical
/// one wins: a flush that shifted the grid's rows or changed its size voids
/// the ease whatever else it carried, and a shift landing while the vertical
/// ease moves snaps.
func hscrollCommitAction(
    rowsShifted: Bool,
    sizeChanged: Bool,
    hasShift: Bool,
    animationEnabled: Bool,
    verticalEaseMoving: Bool
) -> HScrollCommitAction {
    if rowsShifted || sizeChanged { return .reset }
    guard hasShift else { return .leave }
    return animationEnabled && !verticalEaseMoving ? .seed : .reset
}

/// A half-open rectangle in a grid's own pixels, y down.
struct HScrollRectPx: Equatable {
    var x0: Int
    var y0: Int
    var x1: Int
    var y1: Int

    static let empty = HScrollRectPx(x0: 0, y0: 0, x1: 0, y1: 0)

    var isEmpty: Bool { x1 <= x0 || y1 <= y0 }

    func contains(xPx: Float, yPx: Float) -> Bool {
        xPx >= Float(x0) && xPx < Float(x1) && yPx >= Float(y0) && yPx < Float(y1)
    }
}

/// How one frame draws a grid whose text area is easing sideways, in the
/// grid's own pixels.
///
/// Invariant: `above`, `below`, `gutter`, `trailing`, `newClip` and
/// `oldClip` do not overlap, so no pass paints over another (a translucent
/// background would otherwise composite twice). The first four are the grid
/// outside the text area and are drawn in place; `newClip` takes the
/// committed rows `regionRows` translated by `newDxPx`; `oldClip` takes the
/// kept frame `oldSlot` translated by `oldDxPx`, and is empty when no frame
/// is kept for it. Whatever of the text area neither clip covers shows the
/// background.
struct HScrollDrawPlan: Equatable {
    let regionRows: Range<Int>
    let textArea: HScrollRectPx
    let above: HScrollRectPx
    let below: HScrollRectPx
    let gutter: HScrollRectPx
    let trailing: HScrollRectPx
    let newClip: HScrollRectPx
    let newDxPx: Int
    let oldClip: HScrollRectPx
    let oldDxPx: Int
    let oldSlot: Int

    /// The rows drawn under `above`.
    var aboveRows: Range<Int> { 0..<regionRows.lowerBound }

    /// The rows drawn under `below`, of `rowCount`. The last region row is
    /// one of them: the core emits a grid's bottom margin with its last row.
    func belowRows(rowCount: Int) -> Range<Int> {
        let first = max(regionRows.upperBound - 1, 0)
        return first..<max(first, rowCount)
    }

    /// nil when the grid is drawn as always: the ease is at rest or within
    /// half a pixel of it (`newDxPx` 0), or no row of the region is on a
    /// grid of `rowCount` rows drawn `widthPx` by `heightPx`.
    static func make(
        passes: HScrollPasses,
        region: HScrollRegion,
        rowCount: Int,
        cellHeightPx: Int,
        widthPx: Int,
        heightPx: Int
    ) -> HScrollDrawPlan? {
        guard passes.newDxPx != 0, cellHeightPx > 0, widthPx > 0, heightPx > 0 else { return nil }
        let firstRow = max(region.row, 0)
        let endRow = min(region.row + region.rows, rowCount)
        guard endRow > firstRow else { return nil }
        // The clips partition the text area's width.
        let textX0 = max(0, min(passes.newClipX0Px, passes.oldClipX0Px))
        let textX1 = min(widthPx, max(passes.newClipX1Px, passes.oldClipX1Px))
        let y0 = min(firstRow * cellHeightPx, heightPx)
        let y1 = min(endRow * cellHeightPx, heightPx)
        guard textX1 > textX0, y1 > y0 else { return nil }

        /// `[x0, x1)` of rows translated by `dxPx`, cut to the text columns
        /// those rows hold once translated: a kept frame that does not reach
        /// across its clip must not bring its gutter into the text area.
        func clip(_ x0: Int, _ x1: Int, dxPx: Int) -> HScrollRectPx {
            let left = max(x0, textX0, textX0 + dxPx)
            let right = min(x1, textX1, textX1 + dxPx)
            return right > left ? HScrollRectPx(x0: left, y0: y0, x1: right, y1: y1) : .empty
        }
        return HScrollDrawPlan(
            regionRows: firstRow..<endRow,
            textArea: HScrollRectPx(x0: textX0, y0: y0, x1: textX1, y1: y1),
            above: HScrollRectPx(x0: 0, y0: 0, x1: widthPx, y1: y0),
            below: HScrollRectPx(x0: 0, y0: y1, x1: widthPx, y1: heightPx),
            gutter: HScrollRectPx(x0: 0, y0: y0, x1: textX0, y1: y1),
            trailing: HScrollRectPx(x0: textX1, y0: y0, x1: widthPx, y1: y1),
            newClip: clip(passes.newClipX0Px, passes.newClipX1Px, dxPx: passes.newDxPx),
            newDxPx: passes.newDxPx,
            oldClip: passes.oldSlot >= 0
                ? clip(passes.oldClipX0Px, passes.oldClipX1Px, dxPx: passes.oldDxPx) : .empty,
            oldDxPx: passes.oldDxPx,
            oldSlot: passes.oldSlot
        )
    }

    /// Whether a cursor whose top-left is at this point of the grid moves
    /// with the text: it is on a region row and a text column.
    func carriesCursor(xPx: Float, yPx: Float) -> Bool {
        textArea.contains(xPx: xPx, yPx: yPx)
    }
}

/// `rect` of a grid whose top-left is at (`originXPx`, `originYPx`) of a
/// render target, cut to `base`. nil when nothing of it is inside.
func hscrollScissor(
    _ rect: HScrollRectPx,
    originXPx: Int,
    originYPx: Int,
    within base: MTLScissorRect
) -> MTLScissorRect? {
    guard !rect.isEmpty else { return nil }
    let left = max(base.x, originXPx + rect.x0)
    let top = max(base.y, originYPx + rect.y0)
    let right = min(base.x + base.width, originXPx + rect.x1)
    let bottom = min(base.y + base.height, originYPx + rect.y1)
    guard right > left, bottom > top else { return nil }
    return MTLScissorRect(x: left, y: top, width: right - left, height: bottom - top)
}

/// The rows of a text area as they were before a sideways shift: one copy of
/// their vertices, kept so the strip the ease opens shows what was there.
///
/// A copy, because the buffer sets reuse a row's storage two flushes later.
/// The buffer only grows, so a steady scroll allocates nothing.
final class HScrollKeptFrame {
    struct Row {
        var vertexStart: Int
        var vertexCount: Int
        var translationYPx: Float
    }

    private(set) var buffer: MTLBuffer?
    private var capacityBytes = 0
    private var firstRow = 0
    private var rows: [Row] = []

    /// A kept row's vertices in `buffer`, or nil for a row outside the frame
    /// or one that had none.
    func row(_ row: Int) -> Row? {
        let i = row - firstRow
        guard i >= 0, i < rows.count, rows[i].vertexCount > 0 else { return nil }
        return rows[i]
    }

    /// Replace the frame with rows `range` of `set`. False, the frame left
    /// empty, when the buffer could not be made.
    /// Precondition: no frame being encoded or in flight reads this frame
    /// (`HScrollKeptFrames.take`).
    func capture(from set: SurfaceBufferSet, rows range: Range<Int>, cellHeightPx: Float, device: MTLDevice) -> Bool {
        rows.removeAll(keepingCapacity: true)
        firstRow = range.lowerBound
        var total = 0
        for row in range {
            total += resolveSurfaceGridRow(set, row: row, cellHeightPx: cellHeightPx)?.vc ?? 0
        }
        guard total > 0 else { return true }
        guard let needed = surfaceSafeNeededBytes(vertexCount: total) else { return false }
        if buffer == nil || capacityBytes < needed {
            var alloc = 4096
            while alloc < needed { alloc <<= 1 }
            buffer = device.makeBuffer(length: alloc, options: .storageModeShared)
            capacityBytes = buffer == nil ? 0 : alloc
        }
        guard let buffer else { return false }
        let stride = MemoryLayout<Vertex>.stride
        var start = 0
        for row in range {
            guard let src = resolveSurfaceGridRow(set, row: row, cellHeightPx: cellHeightPx) else {
                rows.append(Row(vertexStart: start, vertexCount: 0, translationYPx: 0))
                continue
            }
            memcpy(buffer.contents() + start * stride, src.vb.contents(), src.vc * stride)
            rows.append(Row(vertexStart: start, vertexCount: src.vc, translationYPx: src.translationY))
            start += src.vc
        }
        return true
    }
}

/// The kept frames of one grid's sideways ease: which frame each of the
/// ease's slots holds, and which frame the next capture may overwrite.
///
/// Invariant: `take` never hands out a frame a slot holds, and a frame a
/// slot gave up is handed out again only after every other free frame of the
/// ring was, so the captures a frame in flight outlives are `ringSize -
/// slotCount - 1`. A kept frame's buffer is bound straight to the encoder and
/// tracked by no in-flight counter, so that distance is what keeps a capture
/// from writing vertices a frame is still reading.
final class HScrollKeptFrames {
    /// ZONVIE_HSCROLL_SLOT_COUNT.
    static let slotCount = 2
    static let ringSize = slotCount + ScrollRetention.maxInFlightFrames + 1

    private let ring: [HScrollKeptFrame]
    private var ringNext = 0
    /// Ring index per slot, -1 for a slot holding nothing.
    private var held = [Int](repeating: -1, count: slotCount)

    init() {
        ring = (0..<Self.ringSize).map { _ in HScrollKeptFrame() }
    }

    func frame(slot: Int) -> HScrollKeptFrame? {
        guard slot >= 0, slot < Self.slotCount, held[slot] >= 0 else { return nil }
        return ring[held[slot]]
    }

    /// Give `slot` a frame to capture into, releasing the one it held.
    func take(slot: Int) -> HScrollKeptFrame {
        precondition(slot >= 0 && slot < Self.slotCount, "slot out of range")
        var index = ringNext
        while held.contains(index) { index = (index + 1) % Self.ringSize }
        ringNext = (index + 1) % Self.ringSize
        held[slot] = index
        return ring[index]
    }

    func release(slot: Int) {
        precondition(slot >= 0 && slot < Self.slotCount, "slot out of range")
        held[slot] = -1
    }

    func releaseAll() {
        for slot in 0..<Self.slotCount { held[slot] = -1 }
    }
}

/// Where a press lands among floats that follow their anchor, which are drawn
/// displaced bodily (the anchor's offset plus their debt) and have no offset
/// of their own for the ease rule (the core's cellInGridEased) to undo.
///
/// Each follower is tested where it is drawn: the pixel is moved back by its
/// displacement and the core's resolver, with every other grid left out, is
/// asked about the cell it came from, so the core's rules (mouse_enabled,
/// bounds) still decide. A float over that source cell is not drawn at the
/// point, so it must not hide the follower. The
/// follower drawn in front (paint rank, then grid id) wins over the static hit
/// if it is drawn above it. A static hit that names a follower which has moved
/// off the cell is re-resolved with the displaced followers left out, which is
/// what is drawn there now. Grid 1 cannot stand in for that: Neovim resolves
/// it to splits only, skipping any float underneath.
///
/// `resolveAtY` is the resolver of a surface whose grids are not on a plain
/// cell lattice (split islands): the grid under the point moved to another
/// y, the named grids left out. Given, it stands in for `resolveExcluding`
/// of row `y / cellHeightPx`, column `globalCol`.
///
/// Returns nil when the static hit stands.
func resolveDisplacedFollowerHit(
    pointPxY: CGFloat,
    cellHeightPx: CGFloat,
    globalCol: Int32,
    staticGridId: Int64,
    followers: [Int64: CGFloat],
    paintRankOf: (Int64) -> Int?,
    resolveAtY: ((CGFloat, (Int64) -> Bool) -> (gridId: Int64, row: Int32, col: Int32)?)? = nil,
    resolveExcluding: (Int32, Int32, (Int64) -> Bool) -> (gridId: Int64, row: Int32, col: Int32)?
) -> DisplacedFollowerHit? {
    guard cellHeightPx > 0, !followers.isEmpty else { return nil }
    func resolve(_ y: CGFloat, _ excluded: @escaping (Int64) -> Bool) -> (gridId: Int64, row: Int32, col: Int32)? {
        if let resolveAtY { return resolveAtY(y, excluded) }
        return resolveExcluding(Int32((y / cellHeightPx).rounded(.down)), globalCol, excluded)
    }
    let minDisplacementPx: CGFloat = 0.5
    var best: (gridId: Int64, row: Int32, col: Int32, rank: Int)?
    for (followerId, offsetPx) in followers where abs(offsetPx) >= minDisplacementPx {
        guard let rank = paintRankOf(followerId) else { continue }
        guard let hit = resolve(pointPxY - offsetPx, { $0 != followerId }),
              hit.gridId == followerId else { continue }
        if let b = best, (rank, followerId) <= (b.rank, b.gridId) { continue }
        best = (followerId, hit.row, hit.col, rank)
    }
    let staticMoved = abs(followers[staticGridId] ?? 0) >= minDisplacementPx
    if let best, staticMoved || best.rank > (paintRankOf(staticGridId) ?? Int.min) {
        return .follower(gridId: best.gridId, row: best.row, col: best.col)
    }
    if staticMoved {
        return .uncovered(resolve(pointPxY) {
            abs(followers[$0] ?? 0) >= minDisplacementPx
        })
    }
    return nil
}

enum DisplacedFollowerHit {
    /// A follower drawn under the point, in its own cells.
    case follower(gridId: Int64, row: Int32, col: Int32)
    /// Replaces the static hit (nil: nothing is under the point); the caller
    /// treats it as it would the static hit.
    case uncovered((gridId: Int64, row: Int32, col: Int32)?)
}

/// Which of the core's two pointer rules under split islands an event reads
/// (include/zonvie_core.h), for a grid 1 cell and for the pixel a split
/// window's cell is read at. On the lattice they are one.
enum SplitCellRule: Equatable {
    /// What OWNS the pixel. Grid 1: zonvie_split_map_hit_cell_at, the rule
    /// zonvie_core_resolve_pointer_px picks the grid with; every pixel of a
    /// card is its own window's, never the neighbour's across the gap. A
    /// split window: ZONVIE_SPLIT_POINTER_OWNED, the pixel clamped into the
    /// window's grid.
    case hit
    /// Where the pointer has GONE. Grid 1: zonvie_split_map_drag_cell_at; a
    /// pressed separator or statusline moves a cell per cell the pointer has
    /// travelled since the press, any other cell is the pixel's position on
    /// the map. A split window: ZONVIE_SPLIT_POINTER_DRAG; its own card's
    /// padding and slack are its edge cells, past the card the cells run on
    /// and Neovim scrolls the drag.
    case position
}

/// A pointer event, as far as the cell it reports goes.
enum PointerCellEvent: CaseIterable {
    case press, wheel, hover, drag, release

    /// A press, the wheel and a hover ask which grid and cell the pointer is
    /// ON, and must agree with the grid the hit test names. A drag and its
    /// release stay on the grid the press chose and report WHERE the pointer
    /// has gone, the same rule for both so a release adds no motion.
    var splitCellRule: SplitCellRule {
        switch self {
        case .press, .wheel, .hover: return .hit
        case .drag, .release: return .position
        }
    }
}

/// What a drag on grid 1 moves under split islands: the core's answer
/// (zonvie_split_drag_divider, ZONVIE_SPLIT_DIVIDER_*).
enum SplitDivider: Int32 {
    case none = 0
    /// A separator column: the windows beside it change width.
    case cols = 1
    /// A statusline or a separator row: the windows change height.
    case rows = 2
}

/// The shape the pointer shows over a grid surface.
enum PointerShape: Equatable {
    case arrow, hand, columnResize, rowResize

    /// The shape of a pointer resting where a press would begin a drag of
    /// `divider`, over a cell that holds a URL or not. Pure. In order:
    ///   1. a divider's resize arrow: the press there resizes windows,
    ///      whatever the cell holds (`hasURL` is not asked);
    ///   2. the hand over a URL;
    ///   3. the arrow.
    static func resting(divider: SplitDivider, hasURL: @autoclosure () -> Bool) -> PointerShape {
        if let shape = dragging(divider) { return shape }
        return hasURL() ? .hand : .arrow
    }

    /// The shape while a drag of `divider` is in progress; nil for a drag
    /// that moves none, which leaves the shape as it is. Pure.
    static func dragging(_ divider: SplitDivider) -> PointerShape? {
        switch divider {
        case .none: return nil
        case .cols: return .columnResize
        case .rows: return .rowResize
        }
    }

    /// The divider this shape stands for; none for the arrow and the hand.
    var divider: SplitDivider {
        switch self {
        case .arrow, .hand: return .none
        case .columnResize: return .cols
        case .rowResize: return .rows
        }
    }
}

/// A float's two running counters as they stood when its debt was last zero,
/// and the grid whose landed rows the first one counts.
struct FloatDebtBaseline: Equatable {
    var anchorRowsUp: Int
    var placementRowsUp: Int
    var anchorGridId: Int64 = 0
}

/// The baseline a float's debt is read against this frame: the stored one
/// while it follows the same grid, one fixed now when it follows another or
/// none is stored. An editor-anchored float follows whichever window it
/// overlaps most, and two windows' counters share no zero; reading one's
/// baseline against the other's count made the debt jump by the difference.
/// A seeded baseline owes nothing this frame.
func floatDebtBaselineFollowing(
    anchorGridId: Int64,
    stored: FloatDebtBaseline?,
    anchorRowsUp: Int,
    placementRowsUp: Int
) -> (baseline: FloatDebtBaseline, seeded: Bool) {
    if let stored, stored.anchorGridId == anchorGridId { return (stored, false) }
    return (FloatDebtBaseline(anchorRowsUp: anchorRowsUp, placementRowsUp: placementRowsUp,
                              anchorGridId: anchorGridId), true)
}

/// Rows of scroll compensation a float is carrying that its own placement has
/// not performed.
///
/// A landing hands the anchor a compensation cancelling the rows its content
/// just moved, so the picture does not jump when the flush lands. A float
/// following that anchor inherits the compensation, but Neovim re-places the
/// float through win_float_pos, which need not reach the frontend in the same
/// commit. Between the two the float carries a compensation for a step it has
/// not taken, and is drawn that many rows away from where it belongs.
///
/// Both counters run from whenever their grid first appeared, so they are only
/// comparable against a common zero: `baseline` is where the two agreed.
/// The result is zero whenever the pair arrives together, which is the case
/// that already worked and must stay untouched.
func floatDebtRowsUp(
    anchorRowsUp: Int,
    placementRowsUp: Int,
    baseline: FloatDebtBaseline
) -> Int {
    (anchorRowsUp - baseline.anchorRowsUp) - (placementRowsUp - baseline.placementRowsUp)
}

/// One surface's float-debt ledger: each float's zero and the last debt
/// logged. Only the draw seeds (`seeding`): the frame that first shows a float
/// following defines its zero, and a reader arriving before it gets 0. The
/// caller holds the lock that guards it. `log`, when logging is on, gets one
/// `[float_debt]` line per change of a grid's debt.
struct SurfaceFloatDebtLedger {
    private var baselines: [Int64: FloatDebtBaseline] = [:]
    private var lastLogged: [Int64: Int] = [:]

    mutating func rows(
        gridId: Int64,
        anchorGridId: Int64,
        anchorRowsUp: Int,
        placementRowsUp: Int,
        seeding: Bool,
        surfaceId: Int64,
        log: ((String) -> Void)?
    ) -> Int {
        let resolved = floatDebtBaselineFollowing(
            anchorGridId: anchorGridId,
            stored: baselines[gridId],
            anchorRowsUp: anchorRowsUp,
            placementRowsUp: placementRowsUp
        )
        if resolved.seeded {
            if seeding { baselines[gridId] = resolved.baseline }
            return 0
        }
        let base = resolved.baseline
        let rows = floatDebtRowsUp(anchorRowsUp: anchorRowsUp, placementRowsUp: placementRowsUp, baseline: base)
        if seeding, let log, lastLogged[gridId] != rows {
            lastLogged[gridId] = rows
            log("[float_debt] surface=\(surfaceId) gridId=\(gridId) rows=\(rows) anchorUp=\(anchorRowsUp) placeUp=\(placementRowsUp) base=(\(base.anchorRowsUp),\(base.placementRowsUp))")
        }
        return rows
    }

    mutating func prune(to staged: [SurfaceLayer]) {
        pruneSurfaceLayerLedger(&baselines, to: staged)
        pruneSurfaceLayerLedger(&lastLogged, to: staged)
    }
}

/// Clip a layer rect to the render target. Returns nil when nothing of it is
/// visible, so the caller can skip the draw entirely.
func clampScissor(
    x: Int,
    y: Int,
    width: Int,
    height: Int,
    targetWidth: Int,
    targetHeight: Int
) -> MTLScissorRect? {
    guard targetWidth > 0, targetHeight > 0, width > 0, height > 0 else { return nil }
    let left = max(0, x)
    let top = max(0, y)
    let right = min(targetWidth, x + width)
    let bottom = min(targetHeight, y + height)
    guard right > left, bottom > top else { return nil }
    return MTLScissorRect(x: left, y: top, width: right - left, height: bottom - top)
}

/// The geometry every row this frame draws is placed with: a cell's height,
/// how wide and tall a full-width band is, and the render target rows are
/// clipped to.
///
/// All six are settled once the frame's metrics and back texture are known, and
/// both surfaces then recomputed them at each row-drawing call site — the same
/// `Int(cellHi)`, the same `backTex.width`/`.height`, the same
/// `vpWidth > 0 ? vpWidth : drawableSize.width` fallback, six times each. They
/// are decided once a frame, so they are stated once a frame.
struct SurfaceRowGeometry {
    let cellHeightPx: Int
    let drawableWidthPx: Int
    let renderTargetWidthPx: Int
    let renderTargetHeightPx: Int
    let bandWidthPx: Float
    let bandHeightPx: Float

    init(
        cellHeightPx: Int,
        renderTarget: MTLTexture,
        viewportMetrics: SurfaceViewportMetrics,
        drawableSize: CGSize
    ) {
        self.cellHeightPx = cellHeightPx
        // Both surfaces derived this the same way from the drawable; there is
        // no reason for either to hand it in.
        self.drawableWidthPx = max(0, Int(drawableSize.width.rounded(.down)))
        self.renderTargetWidthPx = renderTarget.width
        self.renderTargetHeightPx = renderTarget.height
        // A viewport of zero means "not resolved yet"; the drawable is the only
        // size known to be real then.
        let vw = viewportMetrics.viewportWidth
        let vh = viewportMetrics.viewportHeight
        self.bandWidthPx = Float(vw > 0 ? vw : Double(drawableSize.width))
        self.bandHeightPx = Float(vh > 0 ? vh : Double(drawableSize.height))
    }
}

func makeRowScissorRect(
    row: Int,
    cellHeight_px: Int,
    drawableWidth_px: Int,
    renderTargetWidth_px: Int,
    renderTargetHeight_px: Int
) -> MTLScissorRect? {
    guard row >= 0, drawableWidth_px > 0, cellHeight_px > 0,
          renderTargetWidth_px > 0, renderTargetHeight_px > 0
    else { return nil }
    let (y, overflow) = row.multipliedReportingOverflow(by: cellHeight_px)
    guard !overflow, y < renderTargetHeight_px else { return nil }
    let width = min(drawableWidth_px, renderTargetWidth_px)
    let height = min(cellHeight_px, renderTargetHeight_px - y)
    guard width > 0, height > 0 else { return nil }
    return MTLScissorRect(x: 0, y: y, width: width, height: height)
}

// MARK: - Fixed-Float Mask Geometry

/// Build the fragment-shader fixed-float mask (bands plus z-carrying interval
/// segments) from fixed-float rects. Pure geometry, shared between the
/// renderer and the standalone test harness. Where rects overlap within a
/// band, intervals are split at the rects' x edges and each segment carries
/// the MAX zindex of the rects covering it, so the shader's per-fragment
/// z comparison needs a single lookup. Outputs and scratch buffers retain
/// capacity; the steady path allocates nothing.
func buildSurfaceFixedFloatMask(
    rects: [GridSurfaceRenderer.FixedFloatRect],
    bands: inout [GridSurfaceRenderer.FixedFloatBand],
    intervals: inout [GridSurfaceRenderer.FixedFloatInterval],
    yEdgesScratch: inout [Float],
    xEdgesScratch: inout [Float],
    coveringScratch: inout [GridSurfaceRenderer.FixedFloatRect]
) {
    bands.removeAll(keepingCapacity: true)
    intervals.removeAll(keepingCapacity: true)
    yEdgesScratch.removeAll(keepingCapacity: true)

    guard !rects.isEmpty else { return }

    for rect in rects where rect.x0 < rect.x1 && rect.top < rect.bottom {
        yEdgesScratch.append(rect.top)
        yEdgesScratch.append(rect.bottom)
    }
    guard yEdgesScratch.count >= 2 else { return }

    yEdgesScratch.sort(by: <)
    dedupSortedSurfaceEdges(&yEdgesScratch)

    for edgeIndex in 0..<(yEdgesScratch.count - 1) {
        let top = yEdgesScratch[edgeIndex]
        let bottom = yEdgesScratch[edgeIndex + 1]
        let sampleY = (top + bottom) * 0.5

        coveringScratch.removeAll(keepingCapacity: true)
        xEdgesScratch.removeAll(keepingCapacity: true)
        for rect in rects
            where rect.x0 < rect.x1 && sampleY > rect.top && sampleY < rect.bottom
        {
            coveringScratch.append(rect)
            xEdgesScratch.append(rect.x0)
            xEdgesScratch.append(rect.x1)
        }
        guard !coveringScratch.isEmpty else { continue }
        xEdgesScratch.sort(by: <)
        dedupSortedSurfaceEdges(&xEdgesScratch)

        // Assign each x segment the max z of the rects covering it; merge
        // contiguous segments with equal z so the common non-overlapping
        // case emits exactly one interval per rect, as before.
        let start = intervals.count
        var pending: GridSurfaceRenderer.FixedFloatInterval?
        for xIndex in 0..<(xEdgesScratch.count - 1) {
            let x0 = xEdgesScratch[xIndex]
            let x1 = xEdgesScratch[xIndex + 1]
            let sampleX = (x0 + x1) * 0.5
            var maxZ: Int32?
            for rect in coveringScratch where sampleX > rect.x0 && sampleX < rect.x1 {
                maxZ = max(maxZ ?? rect.zindex, rect.zindex)
            }
            guard let z = maxZ else {
                if let flushed = pending {
                    intervals.append(flushed)
                    pending = nil
                }
                continue
            }
            let zf = Float(z)
            if var merged = pending, merged.x1 == x0, merged.z == zf {
                merged.x1 = x1
                pending = merged
            } else {
                if let flushed = pending { intervals.append(flushed) }
                pending = GridSurfaceRenderer.FixedFloatInterval(x0: x0, x1: x1, z: zf)
            }
        }
        if let flushed = pending { intervals.append(flushed) }
        guard intervals.count > start else { continue }
        bands.append(GridSurfaceRenderer.FixedFloatBand(
            top: top,
            bottom: bottom,
            intervalStart: UInt32(start),
            intervalCount: UInt32(intervals.count - start)
        ))
    }
}

/// In-place dedup of a sorted edge list (exact float equality is intended:
/// edges come from identical cell-grid products, not accumulated math).
private func dedupSortedSurfaceEdges(_ values: inout [Float]) {
    guard values.count > 1 else { return }
    var uniqueCount = 1
    for i in 1..<values.count where values[i] != values[uniqueCount - 1] {
        values[uniqueCount] = values[i]
        uniqueCount += 1
    }
    if uniqueCount < values.count {
        values.removeLast(values.count - uniqueCount)
    }
}

// MARK: - Surface Encoder Binding Helpers

/// Bind scroll offset data to a render encoder, with a dummy entry standing in
/// for an empty array.
///
/// setVertexBytes takes at most 4096 bytes. The offsets are capped upstream
/// (MetalTerminalView.maxScrollOffsets, 128 × 28 B = 3584 B), so they always
/// fit; a larger array is a broken cap, asserted in debug and truncated in
/// release rather than bound past the limit.
func bindSurfaceScrollOffsets(
    encoder: MTLRenderCommandEncoder,
    offsets: [GridSurfaceRenderer.ScrollOffset]
) {
    let maxSetVertexBytesSize = 4096
    let stride = MemoryLayout<GridSurfaceRenderer.ScrollOffset>.stride
    let count = min(offsets.count, maxSetVertexBytesSize / stride)
    assert(count == offsets.count, "scroll offsets exceed setVertexBytes' 4096-byte limit")
    var effectiveCount = UInt32(count)
    if count > 0 {
        offsets.withUnsafeBytes { ptr in
            encoder.setVertexBytes(ptr.baseAddress!, length: count * stride, index: 1)
        }
    } else {
        var dummy = GridSurfaceRenderer.ScrollOffset(grid_id: 0, offset_y: 0, content_top_y: 0, content_bottom_y: 0)
        encoder.setVertexBytes(&dummy, length: MemoryLayout<GridSurfaceRenderer.ScrollOffset>.stride, index: 1)
    }
    encoder.setVertexBytes(&effectiveCount, length: MemoryLayout<UInt32>.size, index: 2)
}

/// Bind the zero-or-one scroll offset used by an external grid without
/// constructing a temporary Swift Array in the per-frame draw path.
func bindSingleSurfaceScrollOffset(
    encoder: MTLRenderCommandEncoder,
    offset: GridSurfaceRenderer.ScrollOffset?
) {
    var effectiveCount: UInt32 = 0
    if var value = offset {
        encoder.setVertexBytes(
            &value,
            length: MemoryLayout<GridSurfaceRenderer.ScrollOffset>.stride,
            index: 1
        )
        effectiveCount = 1
    } else {
        var dummy = GridSurfaceRenderer.ScrollOffset(
            grid_id: 0,
            offset_y: 0,
            content_top_y: 0,
            content_bottom_y: 0
        )
        encoder.setVertexBytes(
            &dummy,
            length: MemoryLayout<GridSurfaceRenderer.ScrollOffset>.stride,
            index: 1
        )
    }
    encoder.setVertexBytes(&effectiveCount, length: MemoryLayout<UInt32>.size, index: 2)
}

/// Bind fragment-side state shared by all surface draw passes:
/// drawable size, background alpha buffer, and cursor blink buffer.
/// One surface's fixed-float mask: the rectangles scrolled content must not
/// bleed over, kept in the band/interval form the fragment shader binary-
/// searches, and rebuilt only when the rectangles actually change.
///
/// Every surface that hosts layers owes one. The main renderer was the only
/// one that kept it, so `bindSurfaceFragmentState` fell back to its zero-band
/// default on every external surface and the shader guard was dead there —
/// even though an external window hosts floats and eases its own scrolls.
final class SurfaceFixedFloatMask {
    /// One entry beyond this selects the cell-aligned fallback instead of a
    /// partial mask, which would let shifted content bleed through an omitted
    /// float. setFragmentBytes is limited to 4096 bytes; sixteen arbitrary
    /// rectangles produce at most 31 bands and 496 intervals, fitting both
    /// buffers.
    static let maxRects = 16

    /// Whether `layer` is a fixed float scrolled content must not bleed over.
    /// A translucent float shows the content under it, so that content is
    /// drawn and the float composites over it.
    static func masks(_ layer: SurfaceLayer, rootGridId: Int64) -> Bool {
        layer.isFloat && layer.gridId != rootGridId && !layer.followsScroll && !layer.isTranslucent
    }

    /// Glow is off while a scroll eases against a fixed float: the bloom pass
    /// blurs a flattened surface and cannot keep the z-order boundary between
    /// shifted content and that float.
    static func permitsGlow(configured: Bool, smoothScrolling: Bool,
                            bands: [GridSurfaceRenderer.FixedFloatBand]) -> Bool {
        configured && !(smoothScrolling && !bands.isEmpty)
    }

    /// Put `offsets` on the mask's scale: each grid's paint rank among
    /// `layers`, 0 for a grid that is not one (the root). The shader drops a
    /// scrolled fragment under an interval with a strictly higher z, so a
    /// float left at its Neovim zindex below its own rank masks itself.
    /// Writes only a changed entry, so a ranked array is not copied again.
    static func rankOffsets(_ offsets: inout [GridSurfaceRenderer.ScrollOffset], layers: [SurfaceLayer]) {
        for i in offsets.indices {
            let gridId = Int64(offsets[i].grid_id)
            let rank = Int32(clamping: layers.first { $0.gridId == gridId }?.z ?? 0)
            if offsets[i].zindex != rank { offsets[i].zindex = rank }
        }
    }

    /// Whether a surface's committed layers hold more fixed floats than a
    /// mask can represent: the rects `update` would be handed while a scroll
    /// eases are exactly these. Answerable before any offset is applied, so a
    /// surface can drop its transform in the same snapshot that latches it.
    static func overflows(layers: [SurfaceLayer], rootGridId: Int64) -> Bool {
        var count = 0
        for layer in layers where masks(layer, rootGridId: rootGridId) {
            count += 1
            if count > maxRects { return true }
        }
        return false
    }

    /// A layer's bottom-right corner; a grid in its own font ends at its extent.
    static func layerEnd(_ l: SurfaceLayer, cellW: Float, cellH: Float) -> (x1: Float, y1: Float) {
        (l.originPx.x + (l.extentWidthPx > 0 ? Float(l.extentWidthPx) : Float(l.cols) * cellW),
         l.originPx.y + (l.extentHeightPx > 0 ? Float(l.extentHeightPx) : Float(l.rows) * cellH))
    }

    /// Whether a fixed float at `rect` can receive a scrolled fragment at
    /// all: the fragment shader clips scrolled content to its own grid's
    /// rectangle (`content_top_y`/`content_bottom_y`), so a float that meets
    /// no scrolled layer's rectangle is never tested against and only costs
    /// every fragment a band search. A scrolled root covers the surface.
    /// `offsets` lists the grids whose vertices the shader treats as scrolled.
    static func reachable(
        _ rect: GridSurfaceRenderer.FixedFloatRect,
        offsets: [GridSurfaceRenderer.ScrollOffset],
        layers: [SurfaceLayerFrame], rootGridId: Int64,
        cellW: Float, cellH: Float
    ) -> Bool {
        for offset in offsets {
            let gridId = Int64(offset.grid_id)
            if gridId == rootGridId { return true }
            // A scrolled grid the layout does not place is drawn nowhere, so
            // it reaches nothing; a placed one reaches its own rectangle.
            guard let entry = layers.first(where: { $0.layer.gridId == gridId }) else { continue }
            let l = entry.layer
            let (x1, y1) = Self.layerEnd(l, cellW: cellW, cellH: cellH)
            if l.originPx.x < rect.x1 && x1 > rect.x0 && l.originPx.y < rect.bottom && y1 > rect.top {
                return true
            }
        }
        return false
    }

    /// Rebuild the mask from `layers` for a frame that eases a scroll, or
    /// clear it for one that does not. Only the floats a scrolled grid can
    /// reach are kept (`reachable`): the mask is a per-fragment search, and a
    /// message grid docked below a scrolling split costs a frame a millisecond
    /// of GPU time while masking nothing. `scratch` is the caller's persistent
    /// rect buffer. Draw thread only.
    /// `rootScrolled` says the root's own offset is live when the caller
    /// keeps it apart from `offsets` (the external surface does): a scrolled
    /// root reaches every float.
    func rebuild(
        layers: [SurfaceLayerFrame], rootGridId: Int64, smoothScrolling: Bool,
        offsets: [GridSurfaceRenderer.ScrollOffset], rootScrolled: Bool = false,
        cellW: Float, cellH: Float, scratch: inout [GridSurfaceRenderer.FixedFloatRect]
    ) {
        scratch.removeAll(keepingCapacity: true)
        if smoothScrolling {
            for entry in layers where Self.masks(entry.layer, rootGridId: rootGridId) {
                let layer = entry.layer
                let (x1, y1) = Self.layerEnd(layer, cellW: cellW, cellH: cellH)
                let rect = GridSurfaceRenderer.FixedFloatRect(
                    x0: layer.originPx.x,
                    x1: x1,
                    top: layer.originPx.y,
                    bottom: y1,
                    zindex: Int32(clamping: layer.z)
                )
                if !rootScrolled && !Self.reachable(rect, offsets: offsets, layers: layers, rootGridId: rootGridId, cellW: cellW, cellH: cellH) {
                    continue
                }
                scratch.append(rect)
                // One rect past the representable count is enough to select
                // the cell-aligned fallback; stop rather than grow the scratch.
                if scratch.count > Self.maxRects { break }
            }
        }
        // An unrepresentable union already dropped the transform in the
        // committed snapshot; the mask is emptied to match.
        if !update(scratch) { update([]) }
    }

    private(set) var bands: [GridSurfaceRenderer.FixedFloatBand] = []
    private(set) var intervals: [GridSurfaceRenderer.FixedFloatInterval] = []
    private var input: [GridSurfaceRenderer.FixedFloatRect] = []
    private var overflowed = false
    private var yEdgesScratch: [Float] = []
    private var xEdgesScratch: [Float] = []
    private var coveringScratch: [GridSurfaceRenderer.FixedFloatRect] = []

    /// False when the union cannot be represented. A partial transform is
    /// visibly wrong, so the caller must drop the whole scroll transform rather
    /// than mask part of it.
    @discardableResult
    func update(_ rects: [GridSurfaceRenderer.FixedFloatRect]) -> Bool {
        if rects.count > Self.maxRects {
            if !overflowed {
                input.removeAll(keepingCapacity: true)
                bands.removeAll(keepingCapacity: true)
                intervals.removeAll(keepingCapacity: true)
                yEdgesScratch.removeAll(keepingCapacity: true)
                overflowed = true
            }
            return false
        }
        if !overflowed && rects == input { return true }
        overflowed = false
        input.removeAll(keepingCapacity: true)
        input.append(contentsOf: rects)
        buildSurfaceFixedFloatMask(
            rects: rects,
            bands: &bands,
            intervals: &intervals,
            yEdgesScratch: &yEdgesScratch,
            xEdgesScratch: &xEdgesScratch,
            coveringScratch: &coveringScratch
        )
        return true
    }
}

func bindSurfaceFragmentState(
    encoder: MTLRenderCommandEncoder,
    viewportMetrics: SurfaceViewportMetrics,
    backgroundAlpha: Float,
    fixedFloatBands: [GridSurfaceRenderer.FixedFloatBand] = [],
    fixedFloatIntervals: [GridSurfaceRenderer.FixedFloatInterval] = [],
    separatorFadePx: Float = 0,
    clipOriginPx: simd_float2 = simd_float2(0, 0)
) {
    var size = DrawableSize(width: viewportMetrics.fragmentWidth, height: viewportMetrics.fragmentHeight,
                            separatorFadePx: separatorFadePx,
                            clipOriginX: clipOriginPx.x, clipOriginY: clipOriginPx.y)
    encoder.setFragmentBytes(&size, length: MemoryLayout<DrawableSize>.size, index: 0)

    var alpha = backgroundAlpha
    encoder.setFragmentBytes(&alpha, length: MemoryLayout<Float>.size, index: 1)

    // Always 1. The shader reads it only for DECO_CURSOR fragments, which only
    // the cursor overlay draws, and the overlay is skipped on the CPU while
    // blink is off.
    var blinkVisible: UInt32 = 1
    encoder.setFragmentBytes(&blinkVisible, length: MemoryLayout<UInt32>.size, index: 2)

    // Exact fixed-float union (fragment buffers 3/4/5). Bands and their
    // interval slices are both sorted and disjoint, so each fragment needs
    // two binary searches instead of a linear scan over every float.
    let bandStride = MemoryLayout<GridSurfaceRenderer.FixedFloatBand>.stride
    let intervalStride = MemoryLayout<GridSurfaceRenderer.FixedFloatInterval>.stride
    var fixedBandCount = UInt32(fixedFloatBands.count)
    if fixedFloatBands.isEmpty {
        var dummyBand = GridSurfaceRenderer.FixedFloatBand(top: 0, bottom: 0, intervalStart: 0, intervalCount: 0)
        encoder.setFragmentBytes(&dummyBand, length: bandStride, index: 3)
    } else {
        fixedFloatBands.withUnsafeBytes { ptr in
            encoder.setFragmentBytes(ptr.baseAddress!, length: fixedFloatBands.count * bandStride, index: 3)
        }
    }
    encoder.setFragmentBytes(&fixedBandCount, length: MemoryLayout<UInt32>.size, index: 4)
    if fixedFloatIntervals.isEmpty {
        var dummyInterval = GridSurfaceRenderer.FixedFloatInterval(x0: 0, x1: 0)
        encoder.setFragmentBytes(&dummyInterval, length: intervalStride, index: 5)
    } else {
        fixedFloatIntervals.withUnsafeBytes { ptr in
            encoder.setFragmentBytes(ptr.baseAddress!, length: fixedFloatIntervals.count * intervalStride, index: 5)
        }
    }
}

// MARK: - Bloom (Neon Glow) Shared Helpers

/// The bloom chain's geometry: how large each scratch texture is, and which
/// one every pass reads and writes.
///
/// The arithmetic is the core's (`src/core/glow_chain.zig`,
/// `zonvie_core_glow_chain_plan`), so both frontends step the same ladder.
/// This is a plain value rather than the C struct because build.zig hands this
/// file to swiftc on its own, with no ZonvieCore; the callers translate.
struct SurfaceGlowChain {
    static let mipCount = 3
    /// A pass's source or destination: this, or a mip index.
    static let extractTarget = -1

    struct Pass {
        var src: Int
        var dst: Int
        var dstWidthPx: Int
        var dstHeightPx: Int
    }

    var halfWidthPx: Int
    var halfHeightPx: Int
    var mipWidthPx: [Int]
    var mipHeightPx: [Int]
    /// Only the passes to run. How many there are follows the radius: a tight
    /// one stops a level short of the smallest mip. The extents above do not,
    /// so the textures need no resize when the radius changes.
    var down: [Pass]
    var up: [Pass]
}

/// Shared glow texture state managed per-view (sizes differ per window).
final class SurfaceGlowTextures {
    var extractTex: MTLTexture?
    var mipTextures: [MTLTexture?] = [nil, nil, nil]
    var texSize: CGSize = .zero
    var intensityBuffer: MTLBuffer?
    /// The last chain and what it was planned for: planning builds arrays,
    /// and the inputs change only on resize or a radius change.
    var chain: SurfaceGlowChain?
    var chainKey = (widthPx: 0, heightPx: 0, radiusScale: Float(0))

    /// Ensure the glow textures exist at the sizes `chain` gives. The chain is
    /// sized from the drawable, not the grid viewport, so blur can bleed into
    /// the margins.
    @discardableResult
    func ensure(device: MTLDevice, chain: SurfaceGlowChain, pixelFormat: MTLPixelFormat) -> Bool {
        let halfSize = CGSize(width: chain.halfWidthPx, height: chain.halfHeightPx)
        if extractTex != nil, mipTextures.allSatisfy({ $0 != nil }), texSize == halfSize { return true }

        let desc = MTLTextureDescriptor()
        desc.textureType = .type2D
        desc.pixelFormat = pixelFormat
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .private
        desc.mipmapLevelCount = 1

        desc.width = max(1, Int(halfSize.width))
        desc.height = max(1, Int(halfSize.height))
        guard let newExtract = device.makeTexture(descriptor: desc) else { return false }

        var newMips: [MTLTexture?] = [nil, nil, nil]
        for i in 0..<SurfaceGlowChain.mipCount {
            desc.width = chain.mipWidthPx[i]
            desc.height = chain.mipHeightPx[i]
            guard let mip = device.makeTexture(descriptor: desc) else { return false }
            newMips[i] = mip
        }
        extractTex = newExtract
        mipTextures = newMips
        texSize = halfSize
        return true
    }

    @discardableResult
    func ensureIntensityBuffer(device: MTLDevice) -> Bool {
        if intensityBuffer == nil {
            intensityBuffer = device.makeBuffer(length: MemoryLayout<Float>.size, options: .storageModeShared)
        }
        return intensityBuffer != nil
    }
}

/// Encode bloom post-process passes (extract → downsample → upsample → composite).
/// The extract pass draws vertices via the `encodeExtractVertices` closure, which
/// receives the encoder with pipeline/viewport/fragment state already configured.
///
/// - `viewportSize`: grid-snapped pixel dimensions matching the main render pass viewport.
///   Used for the extract viewport only; NDC is viewport relative, so the half-size
///   viewport keeps the NDC ↔ pixel mapping aligned with the main pass.
/// - `drawableSize`: raw drawable pixel dimensions. Used for extract texture sizing so that
///   blur can bleed beyond the grid viewport into surrounding margin areas.
/// - `layerTransform`: the pixel space the extract vertices arrive in. Bound before the
///   closure runs so no call site can forget it; a closure that draws several layers
///   rebinds it per layer.
///
/// Returns true if bloom was applied.
@discardableResult
func encodeSurfaceBloomPasses(
    cmd: MTLCommandBuffer,
    backTex: MTLTexture,
    viewportSize: CGSize,
    drawableSize: CGSize,
    viewportOrigin: CGPoint = .zero,
    layerTransform: LayerTransform,
    glowTextures: SurfaceGlowTextures,
    extractPipeline: MTLRenderPipelineState,
    kawaseDownPipeline: MTLRenderPipelineState,
    kawaseUpPipeline: MTLRenderPipelineState,
    compositePipeline: MTLRenderPipelineState,
    copyVertexBuffer: MTLBuffer,
    bilinearSampler: MTLSamplerState,
    intensity: Float,
    chain: SurfaceGlowChain,
    /// `vim.g.zonvie_glow.radius` as a tap-offset multiplier; 1.0 is the
    /// default radius. It sets how far each Kawase tap reaches; how deep the
    /// chain goes is already decided, in `chain`.
    radiusScale: Float,
    /// False when the caller composites the halos itself
    /// (encodeSurfaceGlowComposite) onto another target.
    compositeIntoBackTex: Bool = true,
    encodeExtractVertices: (MTLRenderCommandEncoder) -> Void
) -> Bool {
    guard let extractTex = glowTextures.extractTex,
          glowTextures.mipTextures.allSatisfy({ $0 != nil }),
          let intensityBuf = glowTextures.intensityBuffer
    else { return false }

    intensityBuf.contents().storeBytes(of: intensity, as: Float.self)
    // The glow chain is planned over the back buffer's whole allocated
    // extent, so its passes sample every texture whole.
    var fullUVScale = SIMD2<Float>(1, 1)

    let halfW = max(1, Int(viewportSize.width / 2.0))
    let halfH = max(1, Int(viewportSize.height / 2.0))
    let extractViewport = MTLViewport(originX: viewportOrigin.x / 2.0, originY: viewportOrigin.y / 2.0,
                                       width: Double(halfW), height: Double(halfH),
                                       znear: 0, zfar: 1)

    // Pass 1: Glow extract
    let extractRPD = MTLRenderPassDescriptor()
    extractRPD.colorAttachments[0].texture = extractTex
    extractRPD.colorAttachments[0].loadAction = .clear
    extractRPD.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
    extractRPD.colorAttachments[0].storeAction = .store

    guard let extractEnc = cmd.makeRenderCommandEncoder(descriptor: extractRPD) else { return false }
    extractEnc.setRenderPipelineState(extractPipeline)
    extractEnc.setViewport(extractViewport)
    // Vertices are in their layer's own pixel space. The extract viewport is
    // half-size, but NDC is viewport relative, so the same transform maps correctly.
    bindLayerTransform(encoder: extractEnc, layerTransform)
    encodeExtractVertices(extractEnc)
    extractEnc.endEncoding()

    // Down then up, both the same shape: bind the pass's target, size the
    // viewport to it, bind its source, draw. Which texture each end is comes
    // from the core's plan.
    func glowTexture(_ target: Int) -> MTLTexture? {
        target == SurfaceGlowChain.extractTarget ? extractTex : glowTextures.mipTextures[target]
    }
    for (stage, passes) in [chain.down, chain.up].enumerated() {
        for pass in passes {
            guard let srcTex = glowTexture(pass.src), let dstTex = glowTexture(pass.dst) else { return false }

            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = dstTex
            rpd.colorAttachments[0].loadAction = .dontCare
            rpd.colorAttachments[0].storeAction = .store

            guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return false }
            enc.setRenderPipelineState(stage == 0 ? kawaseDownPipeline : kawaseUpPipeline)
            var radius = radiusScale
            enc.setFragmentBytes(&radius, length: MemoryLayout<Float>.size, index: 0)
            enc.setViewport(MTLViewport(originX: 0, originY: 0,
                                         width: Double(pass.dstWidthPx), height: Double(pass.dstHeightPx),
                                         znear: 0, zfar: 1))
            enc.setVertexBuffer(copyVertexBuffer, offset: 0, index: 0)
            enc.setVertexBytes(&fullUVScale, length: MemoryLayout<SIMD2<Float>>.size, index: 1)
            enc.setFragmentTexture(srcTex, index: 0)
            enc.setFragmentSamplerState(bilinearSampler, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            enc.endEncoding()
        }
    }

    // A surface that composites the halos elsewhere (split islands: onto the
    // composited frame) leaves the back buffer as drawn.
    guard compositeIntoBackTex else { return true }
    // No viewport: the full back buffer, so blur bleed extends naturally
    // into margin areas beyond the grid viewport.
    return encodeSurfaceGlowComposite(
        cmd: cmd, target: backTex, viewport: nil, uvScale: fullUVScale,
        glowTextures: glowTextures, compositePipeline: compositePipeline,
        copyVertexBuffer: copyVertexBuffer, bilinearSampler: bilinearSampler)
}

/// The bloom's last pass: the blurred extract added over `target` (additive
/// blend), the extract's full extent mapped onto `viewport` (nil: the whole
/// target) with `uvScale` selecting the part of it that lands there.
/// Pre: encodeSurfaceBloomPasses encoded this frame's extract and blur into
/// `glowTextures` earlier in the same command buffer.
func encodeSurfaceGlowComposite(
    cmd: MTLCommandBuffer, target: MTLTexture, viewport: MTLViewport?, uvScale: SIMD2<Float>,
    glowTextures: SurfaceGlowTextures, compositePipeline: MTLRenderPipelineState,
    copyVertexBuffer: MTLBuffer, bilinearSampler: MTLSamplerState
) -> Bool {
    guard let extractTex = glowTextures.extractTex, let intensityBuf = glowTextures.intensityBuffer else { return false }
    let compositeRPD = MTLRenderPassDescriptor()
    compositeRPD.colorAttachments[0].texture = target
    compositeRPD.colorAttachments[0].loadAction = .load
    compositeRPD.colorAttachments[0].storeAction = .store

    guard let compositeEnc = cmd.makeRenderCommandEncoder(descriptor: compositeRPD) else { return false }
    compositeEnc.setRenderPipelineState(compositePipeline)
    if let viewport { compositeEnc.setViewport(viewport) }
    var scale = uvScale
    compositeEnc.setVertexBuffer(copyVertexBuffer, offset: 0, index: 0)
    compositeEnc.setVertexBytes(&scale, length: MemoryLayout<SIMD2<Float>>.size, index: 1)
    compositeEnc.setFragmentTexture(extractTex, index: 0)
    compositeEnc.setFragmentSamplerState(bilinearSampler, index: 0)
    compositeEnc.setFragmentBuffer(intensityBuf, offset: 0, index: 0)
    compositeEnc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
    compositeEnc.endEncoding()
    return true
}

// MARK: - Row Capacity Provisioning

/// What a surface's flush found missing, and whether a provisioning pass is
/// already running. Both surfaces keep exactly these fields, guarded by the
/// surface's own triple-buffer lock — which is why the lock is handed to the
/// provisioner rather than owned here.
final class SurfaceRowCapacityLedger {
    var hardFailure = false
    var requiredRows = 0
    var requiredVertexCounts: [Int]
    var provisioning = false

    init(maxRowBuffers: Int) {
        requiredVertexCounts = [Int](repeating: 0, count: maxRowBuffers)
    }

    /// Neither a draw may take its committed snapshot nor a flush open its
    /// bracket: rows are still being provisioned, or were found missing, or
    /// cannot be provisioned at all. Both surfaces asked this with the same
    /// three terms at both gates. Caller holds the surface lock that guards
    /// the fields.
    var blocksDraw: Bool {
        provisioning || requiredRows > 0 || hardFailure
    }
}

/// Accumulate how far each hosted layer's committed placement has travelled,
/// in rows, counted upwards to match on_grid_scroll's rowsDelta.
///
/// The float ledger pairs this with the anchor's compensation so a float is
/// not handed the offset for a scroll step its own placement has already
/// performed. Accumulated at commit, on both surfaces, because that is the
/// only point a placement change is a discrete, known event. Both surfaces
/// had the arithmetic inline, character for character.
func accumulateSurfaceLayerPlacementTravel(
    staged: [SurfaceLayer],
    committed: [SurfaceLayer],
    rootGridId: Int64,
    rowHeightPx: (Int64) -> Float,
    into rowsUp: inout [Int64: Int]
) {
    for layer in staged where layer.gridId != rootGridId {
        guard let previous = committed.first(where: { $0.gridId == layer.gridId }) else { continue }
        // Counted in the ANCHOR's rows, as its compensation is: a font grid's
        // rows are not the global cell height.
        let cellHeightPx = rowHeightPx(layer.anchorGrid)
        guard cellHeightPx > 0 else { continue }
        let travelled = Int(((previous.originPx.y - layer.originPx.y) / cellHeightPx).rounded())
        if travelled != 0 { rowsUp[layer.gridId, default: 0] += travelled }
    }
}

/// Drop a per-layer ledger's entries for grids the staged layout no longer
/// places. A destroyed grid's entry describes a layer that no longer exists,
/// and its id is reused by the next float a scroll makes — which would
/// otherwise inherit the last one's travel, baseline or last-logged value.
/// Only rebuilds the dictionary when an entry has gone. A count comparison
/// could not say so: the ledgers never hold the root, every layout does.
func pruneSurfaceLayerLedger<Key: BinaryInteger, Value>(
    _ ledger: inout [Key: Value],
    to staged: [SurfaceLayer]
) {
    guard ledger.keys.contains(where: { key in !staged.contains { $0.gridId == Int64(key) } }) else { return }
    ledger = ledger.filter { entry in
        staged.contains { $0.gridId == Int64(entry.key) }
    }
}


// MARK: - Background Clear Band

/// Draw the solid background band a scroll blit vacated, in the pixel space of
/// whatever layer transform is currently bound: the surface for a root-grid
/// band, the layer's own rect for a layer's band.
///
/// The vertex stage binary-searches scrollOffsets by grid_id, so a band must
/// carry the id of the grid it covers: tagging a layer's band with the root's
/// id would move it by the root's scroll offset.
func drawSurfaceBackgroundClearBand(
    _ encoder: MTLRenderCommandEncoder,
    clearBand: (clearTopPx: Int, clearBottomPx: Int),
    xRangePx: (leftPx: Float, rightPx: Float),
    drawableHeight: Float,
    bgRGB: UInt32,
    gridId: Int64
) {
    let top = max(0, clearBand.clearTopPx)
    let bottom = max(top, clearBand.clearBottomPx)
    guard bottom > top else { return }
    let r = Float((bgRGB >> 16) & 0xFF) / 255.0
    let g = Float((bgRGB >> 8) & 0xFF) / 255.0
    let b = Float(bgRGB & 0xFF) / 255.0
    let color = simd_float4(r, g, b, 1.0)
    _ = drawableHeight
    let x0 = xRangePx.leftPx
    let x1 = xRangePx.rightPx
    guard x1 > x0 else { return }
    let y0 = Float(top)
    let y1 = Float(bottom)
    let tl = Vertex(position: simd_float2(x0, y0), texCoord: simd_float2(-1, -1), color: color, grid_id: gridId, deco_flags: 0, deco_phase: 0)
    let tr = Vertex(position: simd_float2(x1, y0), texCoord: simd_float2(-1, -1), color: color, grid_id: gridId, deco_flags: 0, deco_phase: 0)
    let bl = Vertex(position: simd_float2(x0, y1), texCoord: simd_float2(-1, -1), color: color, grid_id: gridId, deco_flags: 0, deco_phase: 0)
    let br = Vertex(position: simd_float2(x1, y1), texCoord: simd_float2(-1, -1), color: color, grid_id: gridId, deco_flags: 0, deco_phase: 0)
    // Stack-allocated scratch buffer via withUnsafeTemporaryAllocation
    // (no heap) instead of building a fresh [Vertex] array every scroll frame.
    withUnsafeTemporaryAllocation(of: Vertex.self, capacity: 6) { buffer in
        buffer[0] = tl
        buffer[1] = bl
        buffer[2] = tr
        buffer[3] = tr
        buffer[4] = bl
        buffer[5] = br
        encoder.setVertexBytes(buffer.baseAddress!, length: MemoryLayout<Vertex>.stride * 6, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
    }
}


/// The state a glow extract pass starts from: atlas, sampler, the background
/// alpha the occlusion pass reads at fragment buffer(1) -- the same one the
/// main pass paints with, so the two agree on what a layer hides -- the
/// surface's scroll offsets, and a zero row translation. The pipeline is the
/// bloom helper's.
func bindSurfaceGlowExtractState(
    encoder enc: MTLRenderCommandEncoder,
    atlasTexture: MTLTexture?,
    sampler: MTLSamplerState,
    backgroundAlpha: Float,
    bindScrollOffsets: (MTLRenderCommandEncoder) -> Void
) {
    if let atlasTexture {
        enc.setFragmentTexture(atlasTexture, index: 0)
    }
    enc.setFragmentSamplerState(sampler, index: 0)
    var alpha = backgroundAlpha
    enc.setFragmentBytes(&alpha, length: MemoryLayout<Float>.size, index: 1)
    bindScrollOffsets(enc)
    var zeroTranslation: Float = 0
    enc.setVertexBytes(&zeroTranslation, length: MemoryLayout<Float>.size, index: 3)
}

/// One layer's glow: first attenuate what the layers below already extracted
/// by this layer's background coverage (skipped without an occlusion
/// pipeline), then add this layer's own light, over the same rows. Back to
/// front over the layer list, which is the screen order the extract pass
/// otherwise has no way to honour. Both surfaces run it per layer.
func encodeSurfaceLayerGlowRows(
    encoder enc: MTLRenderCommandEncoder,
    rows: Range<Int>,
    resolve: (Int) -> (vc: Int, vb: MTLBuffer, translationY: Float)?,
    occludePipeline: MTLRenderPipelineState?,
    extractPipeline: MTLRenderPipelineState
) {
    if let occludePipeline {
        enc.setRenderPipelineState(occludePipeline)
        encodeSurfaceResolvedRows(encoder: enc, rows: rows, resolve: resolve)
    }
    enc.setRenderPipelineState(extractPipeline)
    encodeSurfaceResolvedRows(encoder: enc, rows: rows, resolve: resolve)
}

/// The cursor's contribution to a glow extract, in its own layer's pixel
/// space. `bindScrollOffsets` binds what displaces the cursor's grid; the
/// extract pipeline is already bound. The last draw of the extract pass.
func encodeSurfaceCursorGlowExtract(
    encoder enc: MTLRenderCommandEncoder,
    vertexBuffer: MTLBuffer,
    vertexCount: Int,
    layerOriginPx: simd_float2,
    viewportMetrics: SurfaceViewportMetrics,
    bindScrollOffsets: (MTLRenderCommandEncoder) -> Void
) {
    bindLayerTransform(
        encoder: enc,
        LayerTransform(
            originPx: layerOriginPx,
            extentPx: simd_float2(viewportMetrics.fragmentWidth, viewportMetrics.fragmentHeight)
        )
    )
    bindScrollOffsets(enc)
    var zeroTranslation: Float = 0
    enc.setVertexBytes(&zeroTranslation, length: MemoryLayout<Float>.size, index: 3)
    enc.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertexCount)
}

/// Draw each resolved row with the pipeline already bound.
func encodeSurfaceResolvedRows<C: Collection>(
    encoder enc: MTLRenderCommandEncoder,
    rows: C,
    resolve: (Int) -> (vc: Int, vb: MTLBuffer, translationY: Float)?
) where C.Element == Int {
    for row in rows {
        guard let resolved = resolve(row), resolved.vc > 0 else { continue }
        var rowTranslation = resolved.translationY
        enc.setVertexBytes(&rowTranslation, length: MemoryLayout<Float>.size, index: 3)
        enc.setVertexBuffer(resolved.vb, offset: 0, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: resolved.vc)
    }
}

/// The state every row pass starts from: viewport, pipeline, atlas, the
/// surface's scroll offsets, fragment state and a zero row translation. Both
/// surfaces' back passes and the cursor overlay open with it.
func beginSurfaceRowPass(
    encoder enc: MTLRenderCommandEncoder,
    viewportMetrics: SurfaceViewportMetrics,
    pipeline: MTLRenderPipelineState,
    atlasTexture: MTLTexture?,
    sampler: MTLSamplerState,
    backgroundAlpha: Float,
    fixedFloatBands: [GridSurfaceRenderer.FixedFloatBand],
    fixedFloatIntervals: [GridSurfaceRenderer.FixedFloatInterval],
    separatorFadePx: Float = 0,
    clipOriginPx: simd_float2 = simd_float2(0, 0),
    bindScrollOffsets: (MTLRenderCommandEncoder) -> Void
) {
    viewportMetrics.applyViewport(to: enc)
    enc.setRenderPipelineState(pipeline)
    if let atlasTexture {
        enc.setFragmentTexture(atlasTexture, index: 0)
    }
    enc.setFragmentSamplerState(sampler, index: 0)
    bindScrollOffsets(enc)
    bindSurfaceFragmentState(
        encoder: enc,
        viewportMetrics: viewportMetrics,
        backgroundAlpha: backgroundAlpha,
        fixedFloatBands: fixedFloatBands,
        fixedFloatIntervals: fixedFloatIntervals,
        separatorFadePx: separatorFadePx,
        clipOriginPx: clipOriginPx
    )
    var zeroTranslation: Float = 0
    enc.setVertexBytes(&zeroTranslation, length: MemoryLayout<Float>.size, index: 3)
}

/// Copy `input` into `output` through a fullscreen render pass.
///
/// A render pass rather than an MTLBlitCommandEncoder: a blit's internal
/// shaders cannot be cached in an MTLBinaryArchive, and the XPC compiler
/// service is unavailable after fork() — which is exactly where this path is
/// the last step between a finished back buffer and the screen.
///
/// `prepare` runs on the descriptor before the encoder is made; the main
/// surface attaches its GPU counter samples there.
/// backTex -> drawable: the custom post-process chain when one is configured
/// for `.afterBloom`, otherwise the plain copy pass.
///
/// Both surfaces wrote this ladder out — the same four conditions in the same
/// order, the same fall-through, the same "encoded nothing" answer — and
/// differed only in two places, which are the two closures. The uniforms differ
/// because an external window's screen-space origin is not the main window's;
/// `prepareCopy` differs because only the main surface attaches GPU performance
/// samples to the copy pass.
///
/// `makeUniforms` is a closure rather than a value: building them costs a
/// cursor-shader evaluation on the external side, and the chain only runs when
/// all four conditions hold.
///
/// `.notEncoded` means nothing could be encoded. Both callers read that as
/// "submit what is already encoded, present nothing, and do not consume this
/// frame's state" — the drawable would otherwise be presented untouched.
/// The cursor, composited onto the drawable after the copy, or onto the frame
/// a custom shader chain reads before it runs (`drawableTexture` either way).
///
/// It never goes into the back buffer, so a GPU scroll copy cannot drag stale
/// cursor pixels, and so nothing repaints over it — which is also why the
/// fixed-float mask has to be bound here: without it a cursor easing with a
/// scroll slides across a hosted fixed float instead of being discarded
/// under it.
///
/// Both surfaces wrote this pass out in full. The two that could not be plain
/// parameters are closures: `prepare` because only the main surface attaches GPU
/// performance samples, and `bindScrollOffsets` because the main surface binds
/// an array of per-grid offsets where an external one binds the single offset of
/// the grid that owns the cursor.
///
/// Returns false when the encoder could not be created. Both callers treat that
/// as "submit what is encoded, present nothing": presenting the copy without the
/// cursor it was asked for would consume the cursor revision and leave a
/// visibly incomplete transaction.
func encodeSurfaceCursorOverlay(
    cmd: MTLCommandBuffer,
    drawableTexture: MTLTexture,
    pipeline: MTLRenderPipelineState,
    atlasTexture: MTLTexture?,
    sampler: MTLSamplerState,
    viewportMetrics: SurfaceViewportMetrics,
    cursorVertexBuffer: MTLBuffer,
    cursorVertexCount: Int,
    layerOriginPx: simd_float2,
    backgroundAlpha: Float,
    fixedFloatBands: [GridSurfaceRenderer.FixedFloatBand],
    fixedFloatIntervals: [GridSurfaceRenderer.FixedFloatInterval],
    /// Where the space the scroll offsets' clip bounds and the fixed-float
    /// mask are given in starts on `drawableTexture`.
    clipOriginPx: simd_float2 = simd_float2(0, 0),
    /// What the cursor is clipped to on `drawableTexture`; nil for all of it.
    scissor: MTLScissorRect? = nil,
    prepare: (MTLRenderPassDescriptor) -> Void = { _ in },
    bindScrollOffsets: (MTLRenderCommandEncoder) -> Void
) -> Bool {
    let rpd = MTLRenderPassDescriptor()
    rpd.colorAttachments[0].texture = drawableTexture
    rpd.colorAttachments[0].loadAction = .load
    rpd.colorAttachments[0].storeAction = .store
    prepare(rpd)
    guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return false }
    beginSurfaceRowPass(
        encoder: enc,
        viewportMetrics: viewportMetrics,
        pipeline: pipeline,
        atlasTexture: atlasTexture,
        sampler: sampler,
        backgroundAlpha: backgroundAlpha,
        fixedFloatBands: fixedFloatBands,
        fixedFloatIntervals: fixedFloatIntervals,
        clipOriginPx: clipOriginPx,
        bindScrollOffsets: bindScrollOffsets
    )
    // The cursor is in its own layer's pixel space; applyViewport above set the
    // viewport to the root layer's.
    bindLayerTransform(
        encoder: enc,
        LayerTransform(
            originPx: layerOriginPx,
            extentPx: simd_float2(viewportMetrics.fragmentWidth, viewportMetrics.fragmentHeight)
        )
    )
    if let scissor { enc.setScissorRect(scissor) }
    enc.setVertexBuffer(cursorVertexBuffer, offset: 0, index: 0)
    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: cursorVertexCount)
    enc.endEncoding()
    return true
}

/// Whether the native cursor is drawn into the frame the custom shader chain
/// reads, in place of onto the drawable after it. So whenever a chain runs
/// and no shader in it draws the cursor itself (`@zonvie-owns-cursor`): the
/// cursor is part of iChannel0, as on the other frontends.
func surfaceCursorGoesInShaderInput(runsChain: Bool, chainIsEmpty: Bool, shaderDrawsCursor: Bool) -> Bool {
    runsChain && !chainIsEmpty && !shaderDrawsCursor
}

func encodeSurfaceDrawableCopy(
    cmd: MTLCommandBuffer,
    input: MTLTexture,
    output: MTLTexture,
    pipeline: MTLRenderPipelineState,
    copyVertexBuffer: MTLBuffer,
    sampler: MTLSamplerState,
    /// `input`'s defined region, which `output` covers exactly.
    uvScale: SIMD2<Float>,
    prepare: (MTLRenderPassDescriptor) -> Void
) -> Bool {
    let rpd = MTLRenderPassDescriptor()
    rpd.colorAttachments[0].texture = output
    rpd.colorAttachments[0].loadAction = .dontCare
    rpd.colorAttachments[0].storeAction = .store
    prepare(rpd)
    guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return false }
    enc.setRenderPipelineState(pipeline)
    enc.setVertexBuffer(copyVertexBuffer, offset: 0, index: 0)
    var scale = uvScale
    enc.setVertexBytes(&scale, length: MemoryLayout<SIMD2<Float>>.size, index: 1)
    enc.setFragmentTexture(input, index: 0)
    enc.setFragmentSamplerState(sampler, index: 0)
    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
    enc.endEncoding()
    return true
}

/// Repaint the background band under every dirty row, before the rows
/// themselves are drawn.
///
/// The band spans the whole viewport width, so it also repaints the margin
/// strip beside the row, which the row's own vertices never cover — that strip
/// is why a row that already has content still gets a band. The external
/// surface used to band only rows with no resolvable content and left its
/// margin to whatever the previous frame had.
func encodeSurfaceDirtyRowBands<C: Collection>(
    encoder: MTLRenderCommandEncoder,
    rows: C,
    pipeline: MTLRenderPipelineState,
    cellHeightPx: Int,
    widthPx: Float,
    heightPx: Float,
    bgRGB: UInt32,
    gridId: Int64
) where C.Element == Int {
    encoder.setRenderPipelineState(pipeline)
    for row in rows {
        let topPx = row * cellHeightPx
        drawSurfaceBackgroundClearBand(
            encoder,
            clearBand: (clearTopPx: topPx, clearBottomPx: topPx + cellHeightPx),
            xRangePx: (leftPx: 0, rightPx: widthPx),
            drawableHeight: heightPx,
            bgRGB: bgRGB,
            gridId: gridId
        )
    }
}

/// The scissored single-pass dirty-row draw both surfaces perform: band every
/// dirty row, then draw the rows one scissor rect each. Reached from the
/// GPU-scroll-copy arm and from the plain partial-redraw arm.
///
/// Under `.load` a dirty row must overwrite its old pixels rather than draw on
/// top of them: the core drops the root's default-background runs while the
/// surface has layers (flush.zig `skip_default_bg`), so a row that lost or kept
/// a glyph covers neither. Single-pass means no blur, where `backgroundAlpha`
/// is 1.0 and the solid quad overwrites, so one pipeline serves both the bands
/// and the rows.
func encodeSurfaceScissoredDirtyRows(
    encoder: MTLRenderCommandEncoder,
    rows: [Int],
    pipeline: MTLRenderPipelineState,
    resolve: (Int) -> (vc: Int, vb: MTLBuffer, translationY: Float)?,
    geometry: SurfaceRowGeometry,
    bgRGB: UInt32,
    gridId: Int64
) {
    let cellHeightPx = geometry.cellHeightPx
    let bandWidthPx = geometry.bandWidthPx
    let bandHeightPx = geometry.bandHeightPx
    let drawableWidthPx = geometry.drawableWidthPx
    let renderTargetWidthPx = geometry.renderTargetWidthPx
    let renderTargetHeightPx = geometry.renderTargetHeightPx
    encodeSurfaceDirtyRowBands(
        encoder: encoder,
        rows: rows,
        pipeline: pipeline,
        cellHeightPx: cellHeightPx,
        widthPx: bandWidthPx,
        heightPx: bandHeightPx,
        bgRGB: bgRGB,
        gridId: gridId
    )
    _ = encodeSurfaceRowDraws(
        encoder: encoder,
        rows: rows,
        resolve: resolve,
        scissor: { row in
            makeRowScissorRect(
                row: row,
                cellHeight_px: cellHeightPx,
                drawableWidth_px: drawableWidthPx,
                renderTargetWidth_px: renderTargetWidthPx,
                renderTargetHeight_px: renderTargetHeightPx
            )
        },
        pipeline: pipeline,
        backgroundPipeline: nil,
        glyphPipeline: nil,
        useTwoPass: false
    )
}

// MARK: - Shared Surface Timing

/// Resolved once for the process. Both surfaces carried a private copy of this
/// same lazy static to convert their own commit stamps.
private let surfaceMachTimebaseInfo: mach_timebase_info_data_t = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return info
}()

/// True when a commit landed within `withinNs` of now. `lastCommitTime` is a
/// `mach_absolute_time()` stamp, or 0 for "never committed".
///
/// The draw loop's idle detector uses this so a flush completing between vsync
/// intervals does not read as an idle surface. The caller reads the stamp under
/// its own lock and passes the value, because the two surfaces guard it with
/// differently named locks.
func surfaceHadRecentCommit(lastCommitTime: UInt64, withinNs: UInt64) -> Bool {
    if lastCommitTime == 0 { return false }
    let now = mach_absolute_time()
    let info = surfaceMachTimebaseInfo
    let elapsedNs = (now - lastCommitTime) * UInt64(info.numer) / UInt64(info.denom)
    return elapsedNs < withinNs
}

// MARK: - Shared Off-Screen Surface Textures

/// Descriptor for an off-screen texture sized from a drawable.
///
/// The `max(1, …)` floor is the load-bearing part: a window mid-resize or
/// freshly ordered out reports a zero-sized drawable, and a zero extent is an
/// invalid descriptor. `.private` is the storage mode every texture here wants —
/// nothing reads them back on the CPU.
func makeSurfaceTextureDescriptor(
    size: CGSize,
    pixelFormat: MTLPixelFormat,
    usage: MTLTextureUsage
) -> MTLTextureDescriptor {
    let desc = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: pixelFormat,
        width: max(1, Int(size.width)),
        height: max(1, Int(size.height)),
        mipmapped: false
    )
    desc.usage = usage
    desc.storageMode = .private
    return desc
}

/// The allocated extent of a surface's back buffer for a drawable of
/// `logicalSize`. Every other off-screen texture a surface owns is sized from
/// the back buffer's allocated extent, so this is the one capacity rule.
///
/// During a live resize the capacity only grows, with 25% headroom per axis, so
/// a drag allocates a handful of textures instead of one set per size tick
/// (each is an IOAccelerator resource). Outside a live resize it is the exact
/// size, which is also how a drag's slack is given back: the first draw after
/// the drag ends reallocates once at the final size. While capacity exceeds
/// the logical size, only the top-left logical region is defined and every
/// pass that samples these textures with normalized UVs scales them by
/// `surfaceUVScale`.
func surfaceTextureCapacity(current: MTLTexture?, logicalSize: CGSize, inLiveResize: Bool) -> (widthPx: Int, heightPx: Int) {
    let wantW = max(1, Int(logicalSize.width))
    let wantH = max(1, Int(logicalSize.height))
    guard inLiveResize, let current else { return (wantW, wantH) }
    if wantW <= current.width, wantH <= current.height { return (current.width, current.height) }
    // 16384 is the 2D texture limit of every Mac GPU this app runs on.
    let maxPx = 16384
    func grow(_ want: Int, _ have: Int) -> Int {
        want <= have ? have : max(want, min(maxPx, have + have / 4))
    }
    return (grow(wantW, current.width), grow(wantH, current.height))
}

/// Normalized-UV scale that maps a full-target quad onto the defined
/// `logicalSize` region of a texture of `capacity` extent.
func surfaceUVScale(logicalSize: CGSize, capacity: MTLTexture) -> SIMD2<Float> {
    SIMD2<Float>(
        Float(max(1, Int(logicalSize.width))) / Float(capacity.width),
        Float(max(1, Int(logicalSize.height))) / Float(capacity.height)
    )
}

/// The off-screen texture pair a multi-pass custom shader chain ping-pongs
/// between. Both surfaces size it from their own drawable, so the pair lives
/// with this holder rather than being restated per surface class.
final class SurfacePingPongTextures {
    private(set) var textures: [MTLTexture?] = [nil, nil]
    private(set) var size: CGSize = .zero

    var ready: Bool { textures[0] != nil && textures[1] != nil }

    subscript(index: Int) -> MTLTexture? { textures[index] }

    func invalidate() {
        textures[0] = nil
        textures[1] = nil
        size = .zero
    }

    /// Allocate only when the size changed. This is reached from the present
    /// path every frame a chain is configured, so the size guard is what keeps
    /// texture creation out of the per-frame path.
    func ensure(device: MTLDevice, size newSize: CGSize, pixelFormat: MTLPixelFormat) {
        if ready, size == newSize { return }
        let desc = makeSurfaceTextureDescriptor(
            size: newSize,
            pixelFormat: pixelFormat,
            usage: [.renderTarget, .shaderRead]
        )
        textures[0] = device.makeTexture(descriptor: desc)
        textures[1] = device.makeTexture(descriptor: desc)
        size = newSize
    }
}

/// The feedback pair backing a custom shader's `iPrevFrame`. While a chain
/// that reads the edit inputs runs, its last pass writes into `write` instead
/// of the drawable, a copy moves that onto the drawable, and the NEXT frame
/// reads it back as `read`. Per surface, because each has its own drawable
/// and history.
final class SurfaceFeedbackTextures {
    private var textures: [MTLTexture?] = [nil, nil]
    private(set) var size: CGSize = .zero
    private var index = 0
    /// True once a full frame has been written into the slot `read` names;
    /// before that it holds uninitialized memory.
    private(set) var primed = false

    var ready: Bool { textures[0] != nil && textures[1] != nil }
    var write: MTLTexture? { textures[index] }
    var read: MTLTexture? { textures[1 - index] }

    /// Forget the frame in `read` and keep the textures: the next frame is
    /// the first of a new history.
    func resetHistory() {
        index = 0
        primed = false
    }

    func invalidate() {
        textures = [nil, nil]
        size = .zero
        index = 0
        primed = false
    }

    /// Allocate only when the size changed, as the ping-pong pair does: this
    /// is reached from the present path every frame.
    func ensure(device: MTLDevice, size newSize: CGSize, pixelFormat: MTLPixelFormat) {
        if textures[0] != nil, textures[1] != nil, size == newSize { return }
        let desc = makeSurfaceTextureDescriptor(
            size: newSize,
            pixelFormat: pixelFormat,
            usage: [.renderTarget, .shaderRead]
        )
        textures[0] = device.makeTexture(descriptor: desc)
        textures[1] = device.makeTexture(descriptor: desc)
        size = newSize
        index = 0
        primed = false
    }

    /// The frame written into `write` reached the drawable: it becomes the
    /// next frame's `read`.
    func rotate() {
        index = 1 - index
        primed = true
    }
}

/// The off-screen copy of the back buffer a scroll blit reads from, so the
/// shift cannot sample pixels it has already written.
final class SurfaceScrollScratchTexture {
    private(set) var texture: MTLTexture? = nil
    private(set) var size: CGSize = .zero

    func invalidate() {
        texture = nil
        size = .zero
    }

    /// `drawableSize` is the back buffer's allocated extent: a blit may span
    /// all of it.
    func ensure(device: MTLDevice, drawableSize: CGSize, pixelFormat: MTLPixelFormat) {
        if texture != nil, size == drawableSize { return }
        // `.shaderRead` alone, matching the descriptor default this used to
        // take: the scratch is a blit destination and a sampling source, never
        // a render target.
        let desc = makeSurfaceTextureDescriptor(
            size: drawableSize,
            pixelFormat: pixelFormat,
            usage: .shaderRead
        )
        texture = device.makeTexture(descriptor: desc)
        size = drawableSize
    }
}

