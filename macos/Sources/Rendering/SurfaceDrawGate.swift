import Foundation

/// Whether a surface's draw call has anything to do.
///
/// Both surfaces reached this question independently and each answered it with
/// its own ten-term boolean chain. The chains drifted: one calls its rows
/// `dirtyRows` and the other `submittedDirtyRows`; one carries a dirty RECT the
/// other never had; one latches smooth scrolling off the last DRAW, the other
/// off the last PRESENT; one demands row mode before it will skip and the other
/// settles that in an earlier gate. Reading either one told you nothing about
/// the other, and a term added to one never reached the second.
///
/// Every term below belongs to at least one surface. A surface with no such
/// state leaves it at its default, and every default is the value that cannot
/// block a skip — so a surface never pays for a concept it does not have.
///
/// Deliberately free of Metal, Foundation collections and app types: it is
/// compiled standalone by the `surface-draw-gate-tests` step, whose whole job
/// is to re-state both original expressions and check this one still agrees.
struct SurfaceIdleTerms {
    /// The surface has presented at least one frame. Skipping before that
    /// leaves the window blank, so this is the one term that must be TRUE for
    /// a skip; it defaults false so an uninitialised surface always draws.
    var hasPresentedOnce = false

    /// Row vertices are in use, so the per-row dirty set can be trusted to
    /// describe the whole frame. A surface still on whole-grid buffers has no
    /// such set and must not skip on it. The main surface settles the
    /// whole-grid case in an earlier gate and passes true here.
    var rowModeSatisfied = true

    /// Committed content this draw has not acknowledged (`commitRevision`).
    var hasNewCommit = false

    /// Rows this surface's own grid owes.
    var hasDirtyRows = false

    /// A damaged pixel rectangle that no row expresses.
    var hasDirtyRect = false

    /// A layer this surface hosts owes rows, a shift, or a full redraw.
    var hasLayerWork = false

    /// A row scroll staged but not yet consumed.
    var hasStagedScroll = false

    /// The sub-row scroll offset differs from the one the last presented frame
    /// was drawn with, so the same pixels would now land somewhere else.
    var scrollOffsetChanged = false

    /// A scroll offset is active, or was active on the frame before this one —
    /// the extra frame matters because the back buffer still holds pixels
    /// rendered at a non-zero offset.
    var isSmoothScrolling = false

    /// The cursor's blink phase flipped.
    var blinkStateChanged = false

    /// The drawable resized; the old frame would be stretched.
    var drawableSizeChanged = false

    /// A loaded custom shader reads a time-varying uniform, so the frame must
    /// be re-encoded even with nothing else to say.
    var shaderAnimates = false

    /// The cursor rect a custom shader draws against moved.
    ///
    /// It is an input to the FRAGMENT stage over the whole surface, so moving
    /// it changes pixels everywhere the chain runs — and it moves on frames
    /// with no dirty row, no layer work and no blink, because the rect is
    /// published at commit and folded into screen space at pre-draw. Without
    /// this term the gate skipped every frame after such a commit and the
    /// cursor effect stayed where it last happened to be encoded, for as long
    /// as nothing else asked for a frame.
    var shaderCursorMoved = false

    /// The decision and every term behind it, for `ZONVIE_DRAW_TRACE=1`.
    ///
    /// Built here rather than at the two call sites, which is where the field
    /// sets drifted apart: each surface printed only the terms it happened to
    /// have, so a line from one could not be read against a line from the
    /// other. Every term is printed by every surface now, including the ones it
    /// leaves at their defaults — a term that is structurally always 0 is
    /// itself a fact worth seeing in the trace.
    func traceLine(surface: Int64) -> String {
        "surface=\(surface) gate=idle"
            + " presented=\(hasPresentedOnce ? 1 : 0) rowMode=\(rowModeSatisfied ? 1 : 0)"
            + " newCommit=\(hasNewCommit ? 1 : 0)"
            + " dirty=\(hasDirtyRows ? 1 : 0) rect=\(hasDirtyRect ? 1 : 0)"
            + " layerWork=\(hasLayerWork ? 1 : 0) scroll=\(hasStagedScroll ? 1 : 0)"
            + " scrollOff=\(scrollOffsetChanged ? 1 : 0) smooth=\(isSmoothScrolling ? 1 : 0)"
            + " shaderCur=\(shaderCursorMoved ? 1 : 0)"
            + " blink=\(blinkStateChanged ? 1 : 0) sizeChg=\(drawableSizeChanged ? 1 : 0)"
            + " anim=\(shaderAnimates ? 1 : 0)"
            + " -> \(skipsFrame ? "skip" : "draw")"
    }

    /// The blink phase flipped and nothing else that could owe pixels did.
    /// The shader terms are left out: an animating shader still redraws a
    /// blink-only frame in full, and the caller decides what to skip.
    var isBlinkOnly: Bool {
        blinkStateChanged
            && hasPresentedOnce
            && rowModeSatisfied
            && !hasNewCommit
            && !hasDirtyRows
            && !hasDirtyRect
            && !hasLayerWork
            && !hasStagedScroll
            && !scrollOffsetChanged
            && !isSmoothScrolling
            && !drawableSizeChanged
    }

    /// A blink toggle on a surface with no cursor vertices: invisible in
    /// either phase, so the whole draw cycle — drawable acquire, copy pass,
    /// present, next-vsync wake — buys nothing. Every term consumed under the
    /// surface lock is in `isBlinkOnly`, so skipping loses no update. A moved
    /// shader cursor still needs its frame: `shaderCursorMoved` is reported
    /// once, and skipping it left the effect where it was.
    func skipsBlinkWithNoCursor(cursorVertexCount: Int) -> Bool {
        isBlinkOnly && cursorVertexCount == 0 && !shaderAnimates && !shaderCursorMoved
    }

    /// True when nothing this surface tracks has changed, so no frame is
    /// encoded or presented.
    var skipsFrame: Bool {
        hasPresentedOnce
            && rowModeSatisfied
            && !hasNewCommit
            && !hasDirtyRows
            && !hasDirtyRect
            && !hasLayerWork
            && !hasStagedScroll
            && !scrollOffsetChanged
            && !isSmoothScrolling
            && !blinkStateChanged
            && !drawableSizeChanged
            && !shaderAnimates
            && !shaderCursorMoved
    }
}

/// A surface's draw-loop idle accounting: how many consecutive frames produced
/// nothing, and when that means the loop should go back to on-demand drawing.
///
/// Both surfaces kept their own copy of this — the counter, the threshold, and
/// the three statements that move them — and one of them had since grown a
/// clause the other never got. The thresholds had drifted too (15 frames on the
/// main surface, 10 on an external one) with nothing on either side recording
/// why. One number now: the main surface's, the longer one, since stopping a
/// loop early mid-scroll stutters and running five frames longer costs a
/// quarter of a vsync-second of idle encoding.
struct DrawLoopIdleCounter {
    /// Consecutive frames that produced nothing.
    private(set) var idleFrames = 0

    /// How many of those are allowed before the loop stops.
    let threshold: Int

    static let surfaceThreshold = 15

    /// The refresh the threshold is meant for. A faster display allows more
    /// frames, so the loop outlasts the same pause between commits.
    static let referencePeriod = 1.0 / 60.0

    init(threshold: Int = DrawLoopIdleCounter.surfaceThreshold) {
        self.threshold = threshold
    }

    /// A frame rendered.
    mutating func noteActive() {
        idleFrames = 0
    }

    /// A frame produced nothing. Returns true when the draw loop should switch
    /// back to on-demand rendering.
    ///
    /// - Parameter hadRecentCommit: content was committed within the last few
    ///   vsync periods. The idle frame is then most likely a timing race — the
    ///   flush landed between this draw's snapshot and the next vsync — and
    ///   counting it deactivates the loop in the middle of a scroll, which
    ///   stutters.
    /// - Parameter heldActive: something outside this frame needs the loop as
    ///   its clock, such as a synthesized key repeat, so it may never stop on
    ///   frames that happen to have nothing to draw.
    /// - Parameter framePeriod: seconds between frames.
    mutating func noteIdle(
        hadRecentCommit: Bool, heldActive: Bool = false, framePeriod: Double = referencePeriod
    ) -> Bool {
        if heldActive || hadRecentCommit {
            idleFrames = 0
            return false
        }
        idleFrames += 1
        return idleFrames > Self.frames(threshold, framePeriod: framePeriod)
    }

    /// As many frames as last as long as `count` do at 60Hz, never fewer.
    static func frames(_ count: Int, framePeriod: Double) -> Int {
        guard framePeriod > 0 else { return count }
        return max(count, Int((Double(count) * referencePeriod / framePeriod).rounded()))
    }
}

/// Which rows a surface's own pass draws this frame.
///
/// The two ladders that chose this had the same skeleton — blur or not, then
/// the cursor row, a scroll, the dirty rows, or everything — and the same four
/// outcomes, but the conditions had drifted and neither could be read against
/// the other. This is the decision alone; the encoding stays where each surface
/// keeps its row resolution.
enum SurfaceRowPassPlan: Equatable {
    /// The rows the frame marked dirty, each scissored to its own band.
    case dirtyRowsOnly

    /// The rows the frame marked dirty, plus the band a GPU scroll blit
    /// vacated, which holds no valid pixels after the shift.
    case dirtyRowsAfterScrollBlit

    /// Every row, including the ones a smooth scroll retains past the edge.
    case allRowsWithRetained

    /// Every row of the grid, with no retained rows and no scissor.
    case allRows
}

/// Whether a surface is showing a sub-row scroll offset, and whether it was
/// showing one on the frame before.
///
/// Both surfaces tracked exactly this, as two Bools each under their own names
/// — `hasActiveScrollOffset`/`lastDrawnHadActiveScrollOffset` on one,
/// `scrollOffsetActive`/`lastPresentedScrollOffsetActive` on the other — and
/// each derived "smooth scrolling" from its own pair. Holding the concept once
/// is what makes the remaining difference legible: they latch at different
/// moments, which is a real question and is now asked in one place.
///
/// A struct of two Bools, stored inline. No allocation, no reference counting,
/// nothing added to a per-frame path.
struct SurfaceScrollOffsetLatch {
    /// An offset applies to the frame being built now.
    private(set) var isActive = false

    /// The frame this surface last committed to was drawn with one.
    private(set) var previousFrameWasActive = false

    mutating func setActive(_ active: Bool) {
        isActive = active
    }

    /// True for one frame past the offset reaching zero: the back buffer still
    /// holds pixels rendered at a non-zero offset, and blitting those again is
    /// a one-row jitter.
    var isSmoothScrolling: Bool {
        isActive || previousFrameWasActive
    }

    /// Record `activeThisFrame` as what the previous frame carried, returning
    /// what the latch held so a frame later abandoned can put it back.
    ///
    /// The caller passes the value rather than the latch reading `isActive`
    /// itself, because the two surfaces latch at different moments: one when a
    /// frame is committed to being drawn, the other when it is presented.
    @discardableResult
    mutating func latch(_ activeThisFrame: Bool) -> Bool {
        let previous = previousFrameWasActive
        previousFrameWasActive = activeThisFrame
        return previous
    }

    /// Undo a latch whose frame never reached the screen.
    mutating func restore(previousFrameWasActive previous: Bool) {
        previousFrameWasActive = previous
    }
}


/// Which grid this surface's one cursor belongs to, staged inside a flush
/// bracket and published by that bracket's commit.
///
/// A surface draws one cursor but many grids can own it, and a cursor CLEAR
/// arrives for whichever grid lost it rather than only for the one holding it —
/// so taking a clear from a grid that does not own the cursor erases one that is
/// still on screen. Both surfaces carried that guard, and both carried the same
/// bracket protocol around it: stage into pending, publish on commit, put
/// pending back from committed when a bracket is abandoned.
///
/// What each surface calls "no particular layer" differs and stays theirs. The
/// main surface's root IS grid 1, so it starts at 1 and never holds nil; an
/// external surface starts at nil, meaning nothing has been staged yet, which
/// is why `owns` compares the stored value rather than resolving a root — a nil
/// owner owns nothing, and on the main surface there is no nil to resolve.
///
/// The root row the core named for the cursor travels with the owner: -1
/// whenever a layer owns it, because a layer's cursor is in that grid's rows,
/// not the root's. Published with the owner so a frame's blink scissor names
/// the cursor it draws, not the one the next flush will. Both surfaces kept
/// this row beside the owner as two fields with the same bracket; one of them
/// forgot the -1 when the cursor entered a layer.
struct SurfaceCursorOwner {
    private(set) var staged: Int64?
    private(set) var committed: Int64?
    private(set) var stagedRootRow: Int = -1
    private(set) var committedRootRow: Int = -1

    init(initial: Int64?) {
        staged = initial
        committed = initial
    }

    /// Does the grid being submitted own the cursor this bracket has staged?
    func owns(_ gridId: Int64) -> Bool {
        staged == gridId
    }

    /// `rootRow` is the row a ROOT cursor sits on; a layer's cursor passes
    /// none.
    mutating func stage(_ gridId: Int64?, rootRow: Int = -1) {
        staged = gridId
        stagedRootRow = rootRow
    }

    /// Stage `gridId` for a cursor submission and return true, or return
    /// false for an empty clear from a grid that does not own the cursor:
    /// clearing another grid must not erase the owner's cursor.
    mutating func admit(_ gridId: Int64, count: Int, rootRow: Int = -1) -> Bool {
        guard count != 0 || owns(gridId) else { return false }
        stage(gridId, rootRow: rootRow)
        return true
    }

    /// Publish what the bracket staged.
    mutating func commit() {
        committed = staged
        committedRootRow = stagedRootRow
    }

    /// Put the staged owner back to what is on screen. A bracket that is
    /// abandoned must not leave a half-moved cursor staged, or the next
    /// bracket's clear from the true owner is dropped as coming from a
    /// non-owner and a cursor stays drawn where it no longer is.
    mutating func restoreStagedFromCommitted() {
        staged = committed
        stagedRootRow = committedRootRow
    }
}


/// The dimensions the committed vertices were baked for.
///
/// A surface's viewport has to match what the core generated NDC against, or
/// every row lands at the wrong height. Both surfaces published that pair at
/// commit and read it back at draw with a fallback to the live value — one in
/// drawable pixels, the other in grid rows and columns, which is why the fields
/// here are named for their role rather than their unit and each surface says
/// which it means at its own declaration.
///
/// The pair is published together, so it is all-or-nothing: a surface has
/// either committed both or neither. One surface tested both and the other
/// tested each separately, which is the same answer under that invariant —
/// stated once here, and the safer of the two if it were ever broken, because
/// a committed width beside a live height describes no frame that existed.
struct SurfaceCommittedExtent {
    private(set) var width: UInt32 = 0
    private(set) var height: UInt32 = 0

    mutating func commit(width: UInt32, height: UInt32) {
        self.width = width
        self.height = height
    }

    /// The committed pair, or the live one when nothing has been committed.
    func resolved(liveWidth: UInt32, liveHeight: UInt32) -> (width: UInt32, height: UInt32) {
        guard width > 0, height > 0 else { return (liveWidth, liveHeight) }
        return (width, height)
    }
}

/// The finger travel of one scroll event, in points, above which a precise
/// gesture is handed to discrete wheel scrolling.
///
/// Discrete scrolling books nothing and drops the sub-row compensation, so
/// every row it lands is a whole-row jump of the content — and of the cursor
/// with it, which a cursor shader draws as a trail. It exists so a gesture
/// faster than the lookahead can ask for rows does not run the picture past
/// what has arrived. The old cut-over was ONE row of travel per event, which
/// an ordinary flick crosses on most of its events: a real trackpad log
/// switched fifteen times in one session at 22 to 29 points. The bound the
/// lookahead actually has is what it may request per input — up to
/// `maxEventsPerInput` wheel events, each 'mousescroll' rows — so that is the
/// cut-over now. 'mousescroll' ver:0 disables mouse scrolling and never
/// reaches this; it still answers one row rather than zero.
func fastScrollThresholdPt(
    rowHeightPx: Double,
    rowsPerWheelEvent: Int,
    maxEventsPerInput: Int,
    scale: Double
) -> Double {
    let rows = max(1, rowsPerWheelEvent * maxEventsPerInput)
    return rowHeightPx * Double(rows) / scale
}

/// The surface-wide reasons no GPU scroll blit may run this frame, shared by
/// both surfaces. Each surface adds its own per-layer or per-surface terms.
struct SurfaceScrollBlitGate {
    var hasPresentedOnce: Bool
    var smoothScrolling: Bool
    var drawableSizeChanged: Bool
    var hasNewCommit: Bool
    var glowEnabled: Bool
    var blurEnabled: Bool
    var useTwoPass: Bool

    /// The first reason that refuses a blit, or nil when one may run.
    var refusal: String? {
        // The back texture's pixels are not a previous frame yet.
        if !hasPresentedOnce { return "presented" }
        // An eased frame's pixels are already shifted by the shader offset;
        // shifting them again is the 1-row jitter.
        if smoothScrolling { return "smooth" }
        // No previous pixels at these coordinates, or no new commit and so no
        // remapped row slots to shift.
        if drawableSizeChanged || !hasNewCommit { return "resize" }
        // Bloom composites the whole back texture and forces .clear, which
        // erases anything the blit moved.
        if glowEnabled { return "glow" }
        // Blur's partial redraw needs the overwrite-background and alpha-glyph
        // pipelines; fail closed to a full redraw.
        if blurEnabled && !useTwoPass { return "blur" }
        return nil
    }
}

/// Settle a surface's frame-side scroll state against ITS OWN commit, and
/// take the hold its committed snapshot is read under. Returns with `lock`
/// held either way; false means a commit landed after the last service, so
/// the snapshot would pair new rows with stale scroll state and the caller
/// must not draw from it.
///
/// Three things describe one cursor on the glass — the committed rows, the
/// cursor rect the shader is handed, and the displacement that cancels a row
/// that just landed — and a frame must take all three from one commit. The
/// main surface serviced its scroll state in a hook just before its hold and
/// the external surface at the top of its draw; both left a window in which a
/// commit could land after the service and before the hold, so the frame drew
/// the new rows against the old displacement, one row step off. The external
/// surface's window was wider, and it also evaluated the shader rect late in
/// the frame, so that is where the step was seen. One rule now: service,
/// take the hold, and if the commit revision moved in between, service again.
/// Bounded so a commit storm cannot keep a frame from ever snapshotting.
func settleSurfaceAgainstOwnCommit(
    lock: NSLock,
    commitRevision: () -> UInt64,
    service: () -> Void,
    maxAttempts: Int = 3
) -> Bool {
    var attempts = 0
    while true {
        lock.lock()
        let serviced = commitRevision()
        lock.unlock()
        service()
        lock.lock()
        attempts += 1
        if commitRevision() == serviced { return true }
        if attempts >= maxAttempts { return false }
        lock.unlock()
    }
}

/// The frames in a row that wait for the core's grid list to hold a grid that
/// slides. The list is read without waiting for the core, so through a long
/// flush it stays behind; past `limit` the frame is drawn with that grid
/// unplaced, sooner than the whole surface stands still.
struct GridListWait {
    static let limit = 3
    private var waited = 0

    /// Whether this frame waits. `missing`: a sliding grid is not listed yet.
    mutating func waits(missing: Bool) -> Bool {
        guard missing else {
            waited = 0
            return false
        }
        guard waited < Self.limit else { return false }
        waited += 1
        return true
    }
}

/// A surface's cursor blink phase, and what its last frame drew with.
///
/// Both surfaces kept the same two fields and the same lock-guarded accessor,
/// twelve identical lines each. The lock is passed in rather than owned: the
/// draw reads `visible` inside the same critical section as the rest of its
/// snapshot, and giving this its own lock would split that atomicity.
struct SurfaceBlinkState {
    /// Visible now — false while the blink hides the cursor. Written by the
    /// blink timer, read by the draw, both under the surface's lock.
    private var visible = true

    /// What the last frame this surface drew showed. Draw thread only.
    var lastRendered = true

    /// For a caller that already holds the lock.
    var visibleLocked: Bool {
        get { visible }
        set { visible = newValue }
    }

    func isVisible(lock: NSLock) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return visible
    }

    mutating func setVisible(_ newValue: Bool, lock: NSLock) {
        lock.lock()
        visible = newValue
        lock.unlock()
    }
}

/// Decides when the continuous draw loop leaves out a present so the queue in
/// front of the display gets shorter.
///
/// The loop presents once per refresh and the display takes one per refresh,
/// so a queue that got deep stays deep, and every frame is shown a refresh
/// later per extra step. Leaving out one present shortens it by one while the
/// display goes on showing what was queued.
///
/// A frame's depth is the number of presented frames not yet on the glass when
/// it was submitted, itself included. Two is the least a steady loop reaches.
struct PresentQueueDrain {
    static let targetDepth = 2
    /// Deep frames in a row before a present is left out, at 60Hz: what it
    /// outlasts takes a time, not a number of frames. One left out while
    /// the window server is still taking up a new stream of frames leaves a
    /// hole on the glass and shortens nothing, so this outlasts that.
    static let streakLength = 8
    /// Left-out presents without effect before the depth is accepted. One can
    /// miss by chance and the next one work.
    static let attempts = 4
    /// Shallow frames in a row, at 60Hz, that make a drain count as having worked. Where
    /// the window server holds the queue deep, one left out can shorten it for
    /// a few frames, and taking that for success would leave out more for ever.
    static let lastingRun = 60

    /// Seconds between frames.
    var framePeriod = DrawLoopIdleCounter.referencePeriod

    /// When the latest shown frames reached the glass, a ring.
    private var glassNs: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) =
        (0, 0, 0, 0, 0, 0, 0, 0)
    private var glassNext = 0

    private var streak = 0
    private var shallowRun = 0
    private var skipOwed = false
    private var failures = 0
    /// Attempts for this run: one once a run used them all in vain, so a
    /// display that is never shallower costs a frame per run, not four.
    private var attemptsAllowed = attempts
    /// Frames submitted before this were queued ahead of the last left-out
    /// present and say nothing about its effect.
    private var judgeFromNs: UInt64 = 0
    /// Frames after a left-out present still to pass over: until the queue has
    /// filled again behind the gap, a frame counts fewer ahead of it than it
    /// waits for.
    private var framesToSettle = 0
    /// The depth the last drain started from, 0 before any.
    private var drainedFrom = 0
    /// A depth draining did not improve: the window server or the GPU holds
    /// the queue there, and leaving out more presents would only drop frames.
    private var acceptedDepth = targetDepth

    /// The loop started. What an earlier run accepted may no longer hold.
    mutating func loopStarted(nowNs: UInt64) {
        streak = 0
        shallowRun = 0
        skipOwed = false
        failures = 0
        drainedFrom = 0
        framesToSettle = 0
        acceptedDepth = Self.targetDepth
        judgeFromNs = nowNs
    }

    /// A frame reached the glass, or never did (`shownNs` 0). Frames report in
    /// the order they were submitted.
    mutating func framePresented(submitNs: UInt64, shownNs: UInt64) {
        guard shownNs != 0 else { return }
        var depth = 1
        withUnsafeBytes(of: glassNs) { raw in
            for earlier in raw.bindMemory(to: UInt64.self) where earlier > submitNs { depth += 1 }
        }
        withUnsafeMutableBytes(of: &glassNs) { raw in
            raw.bindMemory(to: UInt64.self)[glassNext] = shownNs
        }
        glassNext = (glassNext + 1) % 8

        guard submitNs >= judgeFromNs, !skipOwed else { return }
        guard framesToSettle == 0 else {
            framesToSettle -= 1
            return
        }
        guard depth > acceptedDepth else {
            streak = 0
            shallowRun += 1
            if shallowRun >= DrawLoopIdleCounter.frames(Self.lastingRun, framePeriod: framePeriod), drainedFrom != 0 {
                attemptsAllowed = Self.attempts
                drainedFrom = 0
                failures = 0
            }
            return
        }
        shallowRun = 0
        streak += 1
        guard streak >= DrawLoopIdleCounter.frames(Self.streakLength, framePeriod: framePeriod) else { return }
        streak = 0
        if drainedFrom != 0 {
            failures = depth < drainedFrom ? 0 : failures + 1
            if failures >= attemptsAllowed {
                attemptsAllowed = 1
                acceptedDepth = depth
                drainedFrom = 0
                failures = 0
                return
            }
        }
        drainedFrom = depth
        skipOwed = true
        framesToSettle = depth
    }

    /// Called once per tick. True: draw nothing this tick.
    ///
    /// Never while the picture slides (`sliding`): the frame after a refresh
    /// left out there moves half as far again, which shows. The drain is then
    /// forgotten, not a failure.
    mutating func takeSkip(nowNs: UInt64, sliding: Bool) -> Bool {
        guard skipOwed else { return false }
        skipOwed = false
        judgeFromNs = nowNs
        if sliding {
            drainedFrom = 0
            framesToSettle = 0
            return false
        }
        return true
    }
}

/// How long before the next refresh a frame starts drawing.
///
/// A frame started any time in a refresh reaches the glass at the same one, as
/// long as it makes the window server's deadline, so starting late costs
/// nothing and shows newer content: a held key's reply lands about 10ms into
/// the refresh. The lead covers the time the latest frames took, up to the end
/// of their GPU work, plus the server's own.
struct FrameLead {
    static let shortest = 0.006
    /// Before the refresh the window server no longer takes a frame.
    static let serverMargin = 0.0025

    /// The latest frames' longest time, halved in some 35 frames.
    private var recentWork = 0.0
    /// Their usual time, over some 16 frames.
    private var usualWork = 0.0

    mutating func frameFinished(work: Double) {
        recentWork = max(work, recentWork * 0.98)
        usualWork += (max(work, 0) - usualWork) / 16
    }

    /// Nil: draw at the tick. Frames that take most of a refresh have no time to
    /// wait, and a start that follows their varying length spaces them unevenly
    /// and runs into the one before still on the GPU.
    func seconds(period: Double) -> Double? {
        let needed = recentWork + Self.serverMargin
        return needed > max(Self.shortest, period / 2) ? nil : max(Self.shortest, needed)
    }

    /// While the picture slides: halfway through the refresh, or as much sooner
    /// as the frames usually need. Nil: draw at the tick.
    ///
    /// The usual time and not the longest: a frame drawn at the tick shares the
    /// GPU with the window server and takes longer for it, so one slow frame
    /// would keep the rest there.
    func slidingSeconds(period: Double) -> Double? {
        let needed = usualWork + Self.serverMargin
        return needed > period * 0.75 ? nil : max(period / 2, needed)
    }
}

/// How long Neovim takes to answer a held key, so the key goes out as late as
/// still has its reply in the frame it is meant for. A reply that misses its
/// frame leaves one frame still and doubles the next one's step.
///
/// Every commit after a send counts, up to the next send: a plugin's own redraw
/// moves the picture too.
struct KeyReplyTime {
    /// Neovim with no plugins, at p95.
    static let shortest = 0.0027
    /// A key goes out no sooner than this after the frame before.
    static let afterFrame = 0.001

    /// The latest replies' longest time, halved in some 140 of them.
    private var recent = 0.0

    mutating func replied(after seconds: Double) {
        recent = max(seconds, recent * 0.995)
    }

    /// Before the next refresh, for a frame that starts `drawLead` before it.
    func sendLead(drawLead: Double, period: Double) -> Double {
        drawLead + min(max(Self.shortest, recent + Self.afterFrame), period - Self.afterFrame)
    }
}
