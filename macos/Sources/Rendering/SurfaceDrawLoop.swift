import MetalKit

/// A surface's MTKView, seen only as something that can switch between the
/// continuous draw loop and on-demand drawing.
///
/// Both surfaces did this identically, and ExternalGridView's copy carried a
/// comment saying so ("as MetalTerminalView does it") — a coupling written
/// down but not enforced, so a change to one would have left the other behind.
protocol SurfaceDrawLoopHost: MTKView {
    /// How many consecutive frames this surface has had nothing to draw.
    var drawLoopIdleCounter: DrawLoopIdleCounter { get set }

    /// Named in the `[drawloop]` trace lines, so a capture says which surface
    /// switched mode.
    var drawLoopTraceName: String { get }

    /// Ticks the continuous loop; running is what being in it means.
    var drawLoopClock: SurfaceDrawLoopClock { get }
}

extension SurfaceDrawLoopHost {
    /// Put this surface into the continuous draw loop.
    ///
    /// `noteActive()` is OUTSIDE the running test on purpose: a surface
    /// calls this every frame while a shader animates, an edge bounce settles
    /// or a scroll eases, and none of those is a commit, so `noteIdle`'s
    /// `hadRecentCommit` clause does not reset the run. Counting them as idle
    /// deactivated the loop every eleventh frame and the next call woke it
    /// again.
    ///
    /// Starting the loop draws the first frame at once, so a lone keystroke
    /// does not wait for the tick. `firstFrameOnTick` leaves it to the tick: at
    /// the start of a stream, where the present queue settles shallow more
    /// often from a first present right after the refresh.
    ///
    /// Called from draw() on every animated frame, so a main-thread caller is
    /// served in place: the hop allocated a closure per call, up to three per
    /// frame. The core thread's calls still hop.
    func activateSurfaceDrawLoop(firstFrameOnTick: Bool = false) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.activateSurfaceDrawLoopOnMain(firstFrameOnTick: firstFrameOnTick)
            }
            return
        }
        activateSurfaceDrawLoopOnMain(firstFrameOnTick: firstFrameOnTick)
    }

    private func activateSurfaceDrawLoopOnMain(firstFrameOnTick: Bool) {
        guard window != nil else { return }
        drawLoopIdleCounter.noteActive()
        guard !drawLoopClock.isRunning else { return }
        ZonvieCore.appLogScrollMode(
            "[drawloop] activate: \(drawLoopTraceName) switching to continuous rendering"
        )
        enableSetNeedsDisplay = false
        drawLoopClock.start(driving: self, firstFrameOnTick: firstFrameOnTick)
    }

    /// Switch back to on-demand rendering (setNeedsDisplay-driven).
    func deactivateSurfaceDrawLoop() {
        guard drawLoopClock.isRunning else { return }
        ZonvieCore.appLogScrollMode(
            "[drawloop] deactivate: \(drawLoopTraceName) switching to on-demand rendering"
                + " (idle=\(drawLoopIdleCounter.idleFrames))"
        )
        drawLoopClock.stop()
        enableSetNeedsDisplay = true
    }
}

/// The continuous draw loop's clock: a CADisplayLink on the main run loop that
/// calls the view's `draw()` once per tick. The view itself stays paused.
///
/// It ticks right after the refresh, where MTKView's own loop draws about 9ms
/// into it, and a stream started on a tick queues deep at the display less
/// often. A queue that is deep anyway gets a tick left out: PresentQueueDrain.
///
/// AppKit stops the ticks while the view is on no display, so nothing that
/// must run for a hidden window may depend on them. Main thread only.
final class SurfaceDrawLoopClock: NSObject {
    /// The link retains its target, so the target is not the clock: the clock
    /// goes away with its view and invalidates the link then.
    private final class Target: NSObject {
        weak var view: MTKView?
        var ticked = false
        let drain = PresentQueueDrainState()

        @objc func tick(_ link: CADisplayLink) {
            ticked = true
            if drain.takeSkip() {
                FrameTracer.trace(.presentQueueDrain)
                return
            }
            view?.draw()
        }
    }

    private let target = Target()
    private var link: CADisplayLink?
    private(set) var isRunning = false

    func start(driving view: MTKView, firstFrameOnTick: Bool) {
        isRunning = true
        if link == nil {
            target.view = view
            let created = view.displayLink(target: target, selector: #selector(Target.tick(_:)))
            created.add(to: .main, forMode: .common)
            link = created
        }
        // The link ticks at the panel's rate; the view's stays the limit.
        let rate = Float(view.preferredFramesPerSecond)
        if let screen = view.window?.screen, Float(screen.maximumFramesPerSecond) > rate {
            link?.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
        } else {
            link?.preferredFrameRateRange = .default
        }
        target.ticked = false
        target.drain.loopStarted()
        link?.isPaused = false
        if firstFrameOnTick { return }
        // Not in place: a draw can start the loop.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isRunning, !self.target.ticked else { return }
            self.target.view?.draw()
        }
    }

    /// Every present of the view, before `present` is called on `drawable`.
    func notePresent(_ drawable: MTLDrawable) {
        guard isRunning else { return }
        let submitNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        drawable.addPresentedHandler { [drain = target.drain] shown in
            drain.framePresented(submitNs: submitNs, shownNs: UInt64(max(0, shown.presentedTime) * 1e9))
        }
    }

    func stop() {
        isRunning = false
        link?.isPaused = true
    }

    /// The view left its window. The next start makes a new link.
    func invalidate() {
        stop()
        link?.invalidate()
        link = nil
    }

    deinit { link?.invalidate() }
}

/// PresentQueueDrain behind a lock: frames report from Metal's own thread,
/// the ticks ask on the main one.
final class PresentQueueDrainState: @unchecked Sendable {
    private let lock = NSLock()
    private var drain = PresentQueueDrain()

    func loopStarted() {
        lock.withLock { drain.loopStarted(nowNs: clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) }
    }

    func framePresented(submitNs: UInt64, shownNs: UInt64) {
        lock.withLock { drain.framePresented(submitNs: submitNs, shownNs: shownNs) }
    }

    func takeSkip() -> Bool {
        lock.withLock { drain.takeSkip(nowNs: clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) }
    }
}
