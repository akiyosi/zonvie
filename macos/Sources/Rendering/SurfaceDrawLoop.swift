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

    /// The picture is drawn at a scroll offset, so it moves on every frame.
    var isPictureSliding: Bool { get }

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

    /// New content was committed, on the core thread: start the loop, and draw
    /// at once what this refresh's frame came too early for.
    func surfaceContentCommitted() {
        (self as? GridInputView)?.core?.keyInput.noteContentCommitted()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // Starting the loop draws the first frame itself.
            guard self.drawLoopClock.isRunning else {
                self.activateSurfaceDrawLoopOnMain(firstFrameOnTick: false)
                return
            }
            self.drawLoopIdleCounter.noteActive()
            self.drawLoopClock.drawIfRefreshUnused()
        }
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

/// The continuous draw loop's clock: a CADisplayLink that has the view `draw()`
/// on the main thread once per tick. The view itself stays paused.
///
/// The link runs on a thread of its own: while one runs on the main run loop,
/// AppKit holds every key event until the next refresh.
///
/// The link follows the display the view is on, at whatever rate it runs, so
/// no rate is set here and the period is read from each tick.
///
/// It ticks right after the refresh and draws late in it, as late as still
/// makes the next one: FrameLead. While the picture slides it draws halfway,
/// and where a frame takes most of a refresh, at the tick. When the present
/// queue stays deep at the display a tick is left out: PresentQueueDrain.
///
/// AppKit stops the ticks while the view is on no display, so nothing that
/// must run for a hidden window may depend on them. Main thread only, but for
/// the link itself, which only LinkThread touches once it is added.
final class SurfaceDrawLoopClock: NSObject {
    /// The link retains its target, so the target is not the clock: the clock
    /// goes away with its view and invalidates the link then.
    ///
    /// Main thread only, but for `linkTicked` and `latest`.
    private final class Target: NSObject {
        weak var view: MTKView?
        var ticked = false
        var running = false
        /// This refresh's frame was drawn, and whether it had anything to show.
        private(set) var frameDrawn = false
        var framePresented = false
        let pace = FramePaceState()
        /// Starts the frame late in the refresh its tick opened.
        private var timer: DispatchSourceTimer?
        private(set) var drawBegan: CFTimeInterval = 0
        private(set) var framePeriod: CFTimeInterval?

        func draw() {
            drawBegan = CACurrentMediaTime()
            view?.draw()
            drawBegan = 0
            frameDrawn = true
        }

        private struct Refresh {
            let at: CFTimeInterval
            let next: CFTimeInterval
        }
        /// The refresh the main thread has yet to take up. A main thread that
        /// was busy for several draws once, for the last.
        private var latest: Refresh?
        private let latestLock = NSLock()

        /// LinkThread.
        @objc func linkTicked(_ link: CADisplayLink) {
            let refresh = Refresh(at: link.timestamp, next: link.targetTimestamp)
            let asked = latestLock.withLock {
                defer { latest = refresh }
                return latest != nil
            }
            if asked { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let taken = self.latestLock.withLock {
                    defer { self.latest = nil }
                    return self.latest
                }
                guard let taken, self.running else { return }
                self.tick(taken)
            }
        }

        private func tick(_ refresh: Refresh) {
            ticked = true
            frameDrawn = false
            framePresented = false
            let period = refresh.next - refresh.at
            framePeriod = period > 0 ? period : nil
            // A sliding picture moves evenly only if every frame has its row, so
            // it is drawn early enough to leave a reply almost a whole refresh.
            let gridView = view as? GridInputView
            let sliding = gridView?.isPictureSliding ?? false
            let lead = pace.lead(period: period, sliding: sliding)
            if let gridView {
                gridView.core?.keyInput.noteRefresh(
                    of: gridView, at: refresh.at, period: period, drawLead: lead, sliding: sliding)
            }
            if pace.takeSkip(framePeriod: framePeriod, sliding: sliding) {
                FrameTracer.trace(.presentQueueDrain)
                return
            }
            let wait = lead.map { refresh.next - $0 - CACurrentMediaTime() } ?? 0
            guard wait > 0.0002 else {
                draw()
                return
            }
            if timer == nil {
                let created = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
                created.setEventHandler { [weak self] in
                    guard let self, self.running else { return }
                    self.draw()
                }
                created.activate()
                timer = created
            }
            timer?.schedule(deadline: .now() + wait, leeway: .nanoseconds(0))
        }
    }

    private let target = Target()
    private var link: CADisplayLink?
    private(set) var isRunning = false

    /// Seconds between frames: the latest tick's, or the display's shortest
    /// before the first.
    var framePeriod: Double {
        if let ticked = target.framePeriod { return ticked }
        let shortest = target.view?.window?.screen?.minimumRefreshInterval ?? 0
        return shortest > 0 ? shortest : DrawLoopIdleCounter.referencePeriod
    }

    func start(driving view: MTKView, firstFrameOnTick: Bool) {
        isRunning = true
        if link == nil {
            target.view = view
            let created = view.displayLink(target: target, selector: #selector(Target.linkTicked(_:)))
            LinkThread.shared.perform { created.add(to: .current, forMode: .common) }
            link = created
        }
        target.ticked = false
        target.running = true
        target.pace.loopStarted()
        setPaused(false)
        if firstFrameOnTick { return }
        // Not in place: a draw can start the loop.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isRunning, !self.target.ticked else { return }
            self.target.draw()
        }
    }

    /// Draw now if this refresh's frame was due already and had nothing to show.
    /// One present per refresh: a second would only deepen the queue. Before
    /// the frame is due it is left to it, which reaches the glass as early.
    func drawIfRefreshUnused() {
        guard isRunning, target.frameDrawn, !target.framePresented else { return }
        target.draw()
    }

    /// Every present of the view, before `cmd` is committed.
    func notePresent(_ drawable: MTLDrawable, on cmd: MTLCommandBuffer) {
        target.framePresented = true
        guard isRunning else { return }
        let submitNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        drawable.addPresentedHandler { [pace = target.pace] shown in
            pace.framePresented(submitNs: submitNs, shownNs: UInt64(max(0, shown.presentedTime) * 1e9))
        }
        // 0 for a frame AppKit asked for: the clock did not see it begin.
        let began = target.drawBegan
        guard began != 0 else { return }
        cmd.addCompletedHandler { [pace = target.pace] done in
            pace.frameFinished(work: done.gpuEndTime - began)
        }
    }

    func stop() {
        isRunning = false
        target.running = false
        setPaused(true)
    }

    private func setPaused(_ paused: Bool) {
        guard let link else { return }
        LinkThread.shared.perform { link.isPaused = paused }
    }

    /// The view left its window. The next start makes a new link.
    func invalidate() {
        stop()
        invalidateLink()
    }

    private func invalidateLink() {
        guard let link else { return }
        LinkThread.shared.perform { link.invalidate() }
        self.link = nil
    }

    deinit { invalidateLink() }
}

/// The run loop every surface's display link ticks on. It forwards the times of
/// each refresh to the main thread and does nothing else.
private final class LinkThread {
    static let shared = LinkThread()
    private var runLoop: CFRunLoop!

    private init() {
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [unowned self] in
            // A run loop with no source returns at once.
            RunLoop.current.add(NSMachPort(), forMode: .common)
            self.runLoop = CFRunLoopGetCurrent()
            ready.signal()
            while true { CFRunLoopRun() }
        }
        thread.name = "zonvie.display-link"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
    }

    /// In the order asked.
    func perform(_ work: @escaping () -> Void) {
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue, work)
        CFRunLoopWakeUp(runLoop)
    }
}

/// PresentQueueDrain and FrameLead behind a lock: frames report from Metal's own thread,
/// the ticks ask on the main one.
final class FramePaceState: @unchecked Sendable {
    private let lock = NSLock()
    private var drain = PresentQueueDrain()
    private var frameLead = FrameLead()

    func loopStarted() {
        lock.withLock { drain.loopStarted(nowNs: clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) }
    }

    func framePresented(submitNs: UInt64, shownNs: UInt64) {
        lock.withLock { drain.framePresented(submitNs: submitNs, shownNs: shownNs) }
    }

    func frameFinished(work: Double) {
        lock.withLock { frameLead.frameFinished(work: work) }
    }

    func lead(period: Double, sliding: Bool) -> Double? {
        lock.withLock { sliding ? frameLead.slidingSeconds(period: period) : frameLead.seconds(period: period) }
    }

    func takeSkip(framePeriod: Double?, sliding: Bool) -> Bool {
        lock.withLock {
            if let framePeriod { drain.framePeriod = framePeriod }
            return drain.takeSkip(nowNs: clock_gettime_nsec_np(CLOCK_UPTIME_RAW), sliding: sliding)
        }
    }
}
