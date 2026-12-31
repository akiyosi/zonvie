import Foundation
import AppKit
import os
import Metal
import UserNotifications
import Carbon.HIToolbox

// Private macOS API for controlling window blur radius
// Types based on wezterm implementation: connection=id(pointer), windowId=NSInteger, radius=i64
@_silgen_name("CGSSetWindowBackgroundBlurRadius")
private func CGSSetWindowBackgroundBlurRadius(_ connection: UInt, _ windowNumber: Int, _ radius: Int) -> Int32

@_silgen_name("CGSMainConnectionID")
private func CGSMainConnectionID() -> UInt

/// Lock-protected result publication for a bounded main-thread callback.
/// `@unchecked Sendable` is justified by keeping every mutable field behind
/// `lock`; the callback body itself executes without holding that lock.
private final class MainThreadCallbackState<Result>: @unchecked Sendable {
    let lock = NSLock()
    let completed = DispatchSemaphore(value: 0)
    var result: Result?
    var isFinished = false
    var isCancelled = false
}

final class ZonvieCore {
    private var core: OpaquePointer?
    private var ctxPtr: UnsafeMutableRawPointer?

    /// Public accessor for the core pointer (needed by atlas callbacks).
    var corePtr: OpaquePointer? { core }

    // SSH_ASKPASS script path for cleanup
    private var sshAskpassPath: String?

    // Set by the `--dialog` startup dialog before start(). When present, its
    // fields take priority over CLI flags / config.toml when start() resolves
    // the connection mode (SSH / devcontainer / local) and ext_* options.
    var connectionConfig: ConnectionConfig?

    // Devcontainer progress dialog
    private var progressWindow: NSWindow?
    private var isDevcontainerMode: Bool = false

    // Native font picker controller (`:set guifont=*`), created on first use.
    private var fontPicker: FontPickerController?

    // Monotonic per-instance id, used for logging and session identity in the
    // multi-session model (one ZonvieCore per session window).
    let instanceId = ZonvieCore.nextInstanceId()
    private static var instanceCounter = 0
    private static func nextInstanceId() -> Int { instanceCounter += 1; return instanceCounter }

    // Wire this from ViewController.
    weak var terminalView: MetalTerminalView? {
        didSet {
            if let renderer = terminalView?.renderer {
                // Held directly, not reached through the view: the atlas
                // transaction is the flush's, and on_flush_end must be able to
                // close it even if the main window has gone. Strong, because
                // nothing else owns it once the view is torn down and a
                // half-open transaction would wedge the atlas's writer gate.
                sharedResources = renderer.shared
            }
            if terminalView != nil {
                processPendingExternalWindows()
            }
        }
    }

    /// The GPU objects every surface borrows, including the glyph atlas and its
    /// per-flush upload transaction. Set when the first surface's renderer is
    /// registered; see `terminalView`'s observer.
    private var sharedResources: SharedRenderResources?

    /// The glyph atlas every surface of this session samples. The core's atlas
    /// callbacks and the font setting use it directly: it used to be reached
    /// through the main view's renderer, so it answered nothing without one.
    var sharedAtlas: GlyphAtlas? { sharedResources?.atlas }

    /// The scroll state every surface of this session scrolls through.
    let scrollModel = SessionScrollModel()

    /// The keyDown path and key-repeat synthesis every surface shares.
    let keyInput = SessionKeyInput()

    // Drives msg_show throttle / auto-hide ticks via a one-shot timer armed
    // only while the core reports a pending deadline. The session's, not the
    // main view's: messages show in external windows too, and the main window
    // being in the Dock stopped them there.
    private var msgTimer: Timer?

    /// Every window of this session is in the Dock: nothing shows a message,
    /// and the core is not queried.
    private var allSessionWindowsMiniaturized: Bool {
        guard terminalView?.window?.isMiniaturized == true else { return false }
        return !externalWindows.values.contains { $0.isVisible && !$0.isMiniaturized }
    }

    /// Schedule a one-shot tick at the core's next pending msg timeout.
    /// No timer is armed when the core reports no pending work (idle case),
    /// so the app does not wake the CPU while the editor is idle.
    /// Main thread only.
    func scheduleMsgTimer() {
        msgTimer?.invalidate()
        msgTimer = nil
        if allSessionWindowsMiniaturized { return }
        let ms = tryNextMsgTimeoutMs()
        if ms == -2 {
            // Core's grid lock was busy (mid-flush). Do NOT treat this as
            // "nothing pending" -- an already-armed auto-hide deadline could
            // be missed. Retry shortly instead of polling every frame.
            msgTimer = Timer.scheduledTimer(withTimeInterval: 0.016, repeats: false) { [weak self] _ in
                self?.scheduleMsgTimer()
            }
            return
        }
        guard ms >= 0 else { return }  // -1 => nothing pending
        msgTimer = Timer.scheduledTimer(withTimeInterval: Double(max(0, ms)) / 1000.0,
                                        repeats: false) { [weak self] _ in
            guard let self else { return }
            // Re-check at fire time: the windows may have been minimized
            // after the timer was armed. Let the timer die here;
            // windowDidDeminiaturize re-arms it on restore.
            if self.allSessionWindowsMiniaturized { return }
            self.tickMsgThrottle()
            self.scheduleMsgTimer()  // re-arm for the next deadline, if any
        }
    }

    /// Stop the msg throttle timer. Main thread only.
    func cancelMsgTimer() {
        msgTimer?.invalidate()
        msgTimer = nil
    }

    static var appLogEnabled = false
    /// When true, only [perf...] tagged lines reach the on_log callback at the
    /// core boundary. Set from config.log.perfOnly during configureLogging.
    static var appLogPerfOnly = false
    /// Scroll-pipeline analysis mode: only [perf...], [scroll_debug], and
    /// [keyDown] lines are emitted (both at the core boundary and for
    /// frontend appLog calls), so the j-repeat input -> grid_scroll -> flush
    /// -> commit -> draw -> present chain can be traced without other debug
    /// noise. Takes precedence over appLogPerfOnly when both are set.
    static var appLogScrollOnly = false
    /// Verbose tier: also emit the core's per-row/per-glyph lines
    /// ([perf] row_mode / row_mode_post, [shape_dump], [glyph_quad]).
    /// Off by default — the logging cost itself perturbs the pipeline.
    /// Set from config.log.verbose during configureLogging.
    static var appLogVerbose = false
    // Core callback thread only; shared with every surface in this bracket.
    private var renderTraceFlushId: UInt64 = 0
    /// Whether a core flush bracket is open. A destroy that arrives outside one
    /// has no on_flush_end to publish against and would be cleared by the next
    /// begin, so it is released immediately instead of staged.
    private var coreFlushActive = false

    static func renderTrace(_ message: @autoclosure () -> String) {
        guard appLogEnabled && appLogVerbose && !appLogPerfOnly && !appLogScrollOnly else { return }
        appLog("[render_trace] side=macos \(message())")
    }

    /// Whether `drawTrace` emits. Its own gate, deliberately NOT `verbose`:
    /// verbose costs 1-2 ms per flush and perturbs the very timing a draw
    /// trace records, and only two of the suite's fixtures set it. An
    /// environment variable rather than a config key, because a config key is
    /// a field in the core's config view — an ABI change this work does not
    /// make, for an instrument no user sets.
    static let drawTraceEnabled: Bool =
        ProcessInfo.processInfo.environment["ZONVIE_DRAW_TRACE"] == "1"

    /// One decision a draw took, as the terms it read and the outcome it
    /// reached — NOT what the frame ended up containing.
    ///
    /// The distinction is the whole point. A frame's composition depends on
    /// which commits landed before it, and that depends on a 2 ms main-thread
    /// guard-band spin, on `hadRecentCommit`'s wall clock, and on when an
    /// animated shader asked for the next frame. Two runs of one scenario
    /// coalesce different flush sets into a frame, so `rows=` and `bands=`
    /// differ run to run on identical source and cannot be compared.
    ///
    /// A gate's inputs and its outcome are a property of the decision
    /// function instead. Comparing "for every (gate, input tuple) seen, the
    /// outcome matched" is falsifiable across a refactor; comparing frames is
    /// not.
    static func drawTrace(_ message: @autoclosure () -> String) {
        guard drawTraceEnabled else { return }
        appLog("[dtrace] \(message())")
    }
    static var appLogFilePath: String? = nil
    private static var logFileHandle: FileHandle? = nil
    /// Process start time captured at first appLog reference; used to prefix
    /// log lines with elapsed milliseconds for startup latency diagnostics.
    private static let appLogStartNs: UInt64 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)

    // First-occurrence flags for startup latency diagnostics. Each is set
    // once and gates a single appLog call, so they have no effect on
    // steady-state hot paths.
    private var loggedFirstFlushBegin: Bool = false

    /// One-shot retry pending for a backpressure/OOM-aborted flush (main
    /// thread only). Flushes are driven by incoming Neovim redraw batches;
    /// an abort alone does not cause another attempt. Without this, if the
    /// busy condition (all triple-buffer sets GPU-in-flight, or a transient
    /// allocation failure) clears with no further redraw event arriving,
    /// the pending content stays unflushed and the screen stays stale
    /// forever. Mirrors the cursorBlinkRetryScheduled / TIMER_CURSOR_BLINK_RETRY
    /// idiom already used for the same class of "retry once busy might have
    /// cleared" problem.
    // Plain Bool would be a data race: scheduleFlushRetry() is called from
    // the core/RPC thread (on_flush_begin/on_flush_end run there), while the
    // asyncAfter closure below clears the flag on the main thread.
    private var flushRetryScheduledLock = os_unfair_lock()
    private var flushRetryScheduled = false
    private var flushRetryAccepting = true
    private var flushRetryGeneration: UInt64 = 0
    private var flushRetryBackoff = FlushRetryBackoff()
    private let flushRetryQueue = DispatchQueue(label: "com.zonvie.flush-retry", qos: .userInitiated)
    private let flushRetryQueueKey = DispatchSpecificKey<UInt8>()

    /// Snapshot buffer for the poll below. Reused so the flush path does not
    /// allocate; separate from extViewsScratch, which the flush-end closure
    /// still owns while this runs.
    private var pendingCapacityScratch: [ExternalGridView] = []

    /// Tell every external surface which font generation its rows must match.
    ///
    /// Any bump of the atlas's font generation owes this: the external views
    /// gate their committed rows on it (`committedFontIsCurrent`), so a
    /// generation they were never told about leaves them drawing stale rows
    /// against a rebuilt atlas. guifont was the only caller, which left the
    /// backing-scale rebuild — same field, same clearCaches — unannounced.
    ///
    /// The MAIN surface is deliberately not here; see the design spec's §4.3.
    /// Its root grid is the ext_multigrid container, so "every row regenerated"
    /// — the condition `commitGeneration` requires to publish a new generation
    /// — never holds for it, and the gate would latch stale forever.
    @discardableResult
    func stageFontGenerationOnExternalSurfaces(_ generation: UInt64) -> [ExternalGridView] {
        externalGridViewsLock.lock()
        let views = Array(externalGridViews.values)
        externalGridViewsLock.unlock()
        for gridView in views {
            gridView.stageFontChanged(generation: generation)
        }
        return views
    }

    /// Which surface owns one grid's per-flush work.
    enum GridRoute {
        /// Grid 1, the main window's own root.
        case mainRoot
        /// A float or split the main window places as a layer.
        case mainLayer
        /// The grid is rendered as its own external surface.
        case externalRoot(ExternalGridView)
        /// An external surface places this grid as a layer.
        case externalLayer(host: ExternalGridView)
        /// The owning surface is known but its view is not registered yet. The
        /// host's asynchronous creation schedules a full replay.
        case deferred(surfaceId: Int64)
        /// No surface places this grid yet; the ABI requires tolerating it.
        case unplaced
    }

    /// Resolve `gridId` to the surface that owns its work right now.
    ///
    /// Every callback carrying per-grid work asked this independently and the
    /// answers drifted: the row path defers when the owning surface has no view
    /// yet, while the scroll path fell through to the main renderer, which has
    /// no sets for that grid and fails the whole flush. One rule, every caller.
    ///
    /// The owner map decides, not the view registry. The core un-externalizes a
    /// grid and resends all of its rows in ONE flush, publishing the new layout
    /// first, so by the time the work arrives the owner is already the main
    /// surface while `externalGridViews` still holds the old view until the
    /// close's main-queue hop runs. Both reads happen under one hold, so there
    /// is no window between deciding and acting.

    func resolveGridRoute(gridId: Int64) -> GridRoute {
        if gridId == 1 { return .mainRoot }
        if let route = resolveExternalGridRoute(gridId: gridId) { return route }
        // The owner map names the main surface for exactly the grids the main
        // renderer's staged-else-committed layer list holds: both are written
        // by the same onSurfaceLayout. Asking the renderer too was a third copy
        // of ownership, and a linear scan per row.
        externalGridViewsLock.lock()
        let owner = (pendingGridSurfaceOwners ?? gridSurfaceOwners)[gridId]
        externalGridViewsLock.unlock()
        return owner == 1 ? .mainLayer : .unplaced
    }

    /// The part of `resolveGridRoute` that reads only the owner map: an
    /// external surface's root or layer, a deferred host, or nil for a grid the
    /// main surface would own. Safe on any thread, which the rest of the rule
    /// is not.
    func resolveExternalGridRoute(gridId: Int64) -> GridRoute? {
        externalGridViewsLock.lock()
        let ownerId = (pendingGridSurfaceOwners ?? gridSurfaceOwners)[gridId]
        let ownView = (ownerId == nil || ownerId == gridId) ? externalGridViews[gridId] : nil
        let hostView = ownerId.flatMap { externalGridViews[$0] }
        externalGridViewsLock.unlock()
        if let ownView { return .externalRoot(ownView) }
        if let hostView { return .externalLayer(host: hostView) }
        if let ownerId, ownerId != 1, ownerId != gridId { return .deferred(surfaceId: ownerId) }
        return nil
    }

    /// Snapshot buffer for the seed drain below. Its own, not shared with
    /// pendingCapacityScratch: that one is owned by the flush path, and this
    /// runs on the main thread's ease tick.
    private var smoothScrollSeedScratch: [ExternalGridView] = []

    /// Drain every external window's sub-row ease seeds into `out`. The offsets
    /// those seeds feed live in the main view's shared per-grid store, so one
    /// tick spends every surface's. Snapshots under the map lock and releases
    /// it before asking any view, so externalGridViewsLock is never held across
    /// a surface lock.
    func appendExternalSmoothScrollSeeds(into out: inout [(gridId: Int64, rowsDelta: Int)]) {
        externalGridViewsLock.lock()
        smoothScrollSeedScratch.removeAll(keepingCapacity: true)
        smoothScrollSeedScratch.append(contentsOf: externalGridViews.values)
        externalGridViewsLock.unlock()
        defer { smoothScrollSeedScratch.removeAll(keepingCapacity: true) }
        for view in smoothScrollSeedScratch {
            // Real external windows only. A negative id is a Zonvie-managed
            // surface (ext_cmdline, ext_messages), which handleScrollInput
            // already keeps out of pixel smooth scrolling: seeding one
            // displaces a grid the user never scrolls, and the cursor shader
            // uniform follows that displacement away from the real cursor.
            guard view.gridId > 1 else { continue }
            out.append(contentsOf: view.takeSmoothScrollSeeds())
        }
    }

    /// True while any surface still owes a row-capacity provisioning pass.
    /// Snapshots under the map lock and releases it before asking any view, so
    /// externalGridViewsLock is never held across a surface lock.
    private func hasPendingSurfaceRowCapacityWork() -> Bool {
        if let renderer = terminalView?.renderer, renderer.hasPendingRowCapacityWork {
            return true
        }
        externalGridViewsLock.lock()
        pendingCapacityScratch.removeAll(keepingCapacity: true)
        pendingCapacityScratch.append(contentsOf: externalGridViews.values)
        externalGridViewsLock.unlock()
        defer { pendingCapacityScratch.removeAll(keepingCapacity: true) }
        for gridView in pendingCapacityScratch where gridView.hasPendingRowCapacityWork {
            return true
        }
        return false
    }

    /// Provision row metadata and Metal buffers without holding core grid_mu.
    /// Views gate new flush brackets while their plans are being published.
    private func provisionPendingSurfaceRowCapacity() -> SurfaceRowProvisionStatus {
        var status: SurfaceRowProvisionStatus = .ready
        if let renderer = terminalView?.renderer {
            switch renderer.provisionPendingRowCapacity() {
            case .hardFailure: return .hardFailure
            case .retry: status = .retry
            case .ready: break
            }
        }

        externalGridViewsLock.lock()
        let gridViews = Array(externalGridViews.values)
        externalGridViewsLock.unlock()
        for gridView in gridViews {
            switch gridView.provisionPendingRowCapacity() {
            case .hardFailure: return .hardFailure
            case .retry: status = .retry
            case .ready: break
            }
        }
        return status
    }

    /// Schedule a one-shot retry of an aborted flush. Safe to call from the
    /// core thread (on_flush_begin runs there); the actual retry call
    /// (zonvie_core_retry_flush) is dispatched to fire later, off that
    /// callback's stack.
    func scheduleFlushRetry() {
        os_unfair_lock_lock(&flushRetryScheduledLock)
        if !flushRetryAccepting || flushRetryScheduled {
            os_unfair_lock_unlock(&flushRetryScheduledLock)
            return
        }
        flushRetryGeneration &+= 1
        let generation = flushRetryGeneration
        let delaySeconds = flushRetryBackoff.takeDelaySeconds()
        flushRetryScheduled = true
        os_unfair_lock_unlock(&flushRetryScheduledLock)
        ZonvieCore.appLogScrollMode("[scroll_debug] flush_retry_scheduled gen=\(generation) delaySeconds=\(delaySeconds)")
        // A valid retry may wait on grid_mu and then perform a complete flush.
        // Run it on a dedicated serial queue so neither wait nor composition
        // blocks AppKit input/drawing on the main thread.
        flushRetryQueue.asyncAfter(deadline: .now() + delaySeconds) { [weak self] in
            guard let self else { return }

            // Most retries become stale because a normal redraw commits first.
            // Reject those before reading the Core pointer or provisioning so
            // a delayed closure cannot race lifecycle teardown.
            os_unfair_lock_lock(&self.flushRetryScheduledLock)
            let shouldAttempt = self.flushRetryAccepting
                && self.flushRetryScheduled
                && self.flushRetryGeneration == generation
            os_unfair_lock_unlock(&self.flushRetryScheduledLock)
            ZonvieCore.appLogScrollMode("[scroll_debug] flush_retry_fired gen=\(generation) shouldAttempt=\(shouldAttempt)")
            guard shouldAttempt else { return }
            guard let corePtr = self.core else { return }

            // A row callback that discovered new geometry only recorded its
            // requirements. Allocate and publish those capacities here,
            // before grid_mu is acquired and before the core regenerates the
            // full transaction. If a concurrent normal flush still owns a
            // bracket, re-arm with backoff instead of allocating under it.
            let provisionStatus = self.provisionPendingSurfaceRowCapacity()
            ZonvieCore.appLogScrollMode("[scroll_debug] flush_retry_provision gen=\(generation) status=\(provisionStatus)")
            if provisionStatus == .hardFailure {
                os_unfair_lock_lock(&self.flushRetryScheduledLock)
                let stillCurrent = self.flushRetryAccepting
                    && self.flushRetryGeneration == generation
                if stillCurrent {
                    self.flushRetryScheduled = false
                }
                os_unfair_lock_unlock(&self.flushRetryScheduledLock)
                if stillCurrent {
                    zonvie_core_fail_render_budget(corePtr)
                }
                return
            }
            guard provisionStatus == .ready else {
                os_unfair_lock_lock(&self.flushRetryScheduledLock)
                let shouldRearm = self.flushRetryAccepting
                    && self.flushRetryScheduled
                    && self.flushRetryGeneration == generation
                if shouldRearm {
                    self.flushRetryScheduled = false
                }
                os_unfair_lock_unlock(&self.flushRetryScheduledLock)
                if shouldRearm {
                    self.scheduleFlushRetry()
                }
                return
            }

            // Serialize the final generation check with normal redraws. If
            // this timer was waiting for grid_mu while an RPC flush committed,
            // on_flush_end has already invalidated the generation by the time
            // this lock is acquired, so no stale full flush is launched.
            let tGridMuWaitStart = ZonvieCore.appLogEnabled ? CFAbsoluteTimeGetCurrent() : 0
            zonvie_core_lock_grid(corePtr)
            defer { zonvie_core_unlock_grid(corePtr) }
            if ZonvieCore.appLogEnabled {
                let waitUs = (CFAbsoluteTimeGetCurrent() - tGridMuWaitStart) * 1_000_000
                ZonvieCore.appLogScrollMode("[scroll_debug] flush_retry_grid_mu_acquired gen=\(generation) waitUs=\(Int(waitUs))")
            }

            os_unfair_lock_lock(&self.flushRetryScheduledLock)
            guard self.flushRetryAccepting,
                  self.flushRetryScheduled,
                  self.flushRetryGeneration == generation else {
                os_unfair_lock_unlock(&self.flushRetryScheduledLock)
                ZonvieCore.appLogScrollMode("[scroll_debug] flush_retry_stale gen=\(generation)")
                return
            }
            self.flushRetryScheduled = false
            os_unfair_lock_unlock(&self.flushRetryScheduledLock)
            ZonvieCore.appLogScrollMode("[scroll_debug] flush_retry_invoking_core gen=\(generation)")
            zonvie_core_retry_flush_locked(corePtr)
            ZonvieCore.appLogScrollMode("[scroll_debug] flush_retry_core_done gen=\(generation)")
        }
    }

    /// Invalidate a queued retry after any successful flush. A stale
    /// asyncAfter closure must not launch another full flush or schedule a new
    /// retry after the content it was meant to recover already committed.
    private func cancelScheduledFlushRetry() {
        // Runs on every successful flush, so ask the cheap question first:
        // with no retry armed there is nothing to disarm, and polling every
        // surface would put a lock round-trip per surface on the flush path.
        os_unfair_lock_lock(&flushRetryScheduledLock)
        let armed = flushRetryScheduled
        os_unfair_lock_unlock(&flushRetryScheduledLock)

        // A surface that recorded a row-capacity shortfall is driven only by
        // the scheduled retry: its draw path short-circuits ahead of the
        // replay that would record the shortfall again, so nothing re-arms
        // once this generation is invalidated. A commit on another surface
        // says nothing about that one, and disarming here would leave it
        // unable to present at all.
        if armed && hasPendingSurfaceRowCapacityWork() { return }

        os_unfair_lock_lock(&flushRetryScheduledLock)
        // The sample above and this disarm are separate acquisitions, and a
        // surface raises its ledger before it arms. A retry that appeared in
        // between was therefore armed for work this pass never looked at;
        // killing it would strand exactly the surface the poll exists to
        // protect. Leave it, and leave the backoff alone — the fresh arm has
        // already taken its delay from it.
        if flushRetryScheduled && !armed {
            os_unfair_lock_unlock(&flushRetryScheduledLock)
            return
        }
        flushRetryScheduled = false
        flushRetryGeneration &+= 1
        flushRetryBackoff.reset()
        os_unfair_lock_unlock(&flushRetryScheduledLock)
    }
    private var loggedFirstFlushEnd: Bool = false

    // Tracks whether the very first frame has been presented to the screen,
    // and stashes any guifont payload that arrives before that point.
    //
    // The RPC thread reads firstPresentDone (and writes pendingGuiFontPayload)
    // from onGuiFont; GridSurfaceRenderer flips firstPresentDone to true from
    // its first present-completed handler (dispatched to main). Both fields
    // are guarded by pendingGuiFontLock so the test/store sequences are
    // atomic with respect to each other.
    //
    // Purpose: defer the real-font atlas rebuild past the first present,
    // eliminating a 100-150ms present-stall when nvim's `option_set guifont=…`
    // event lands in the same window as the main thread's first draw(in:)
    // call (the atlas reset and the draw both want the atlas mutex).
    private let pendingGuiFontLock = NSLock()
    private var firstPresentDone: Bool = false
    private var pendingGuiFontPayload: (name: String, size: Double, features: String)?
    // Set when the user picks a font in the panel: the next guifont broadcast
    // is that explicit choice and must override config.toml [font] precedence
    // (which otherwise ignores the nvim payload). Consumed once. Guarded by
    // pendingGuiFontLock.
    private var fontPickerSelectionPending = false

    // Notification posted when Neovim is ready (first vertices received)
    static let neovimReadyNotification = NSNotification.Name("ZonvieNeovimReady")
    private var hasNotifiedReady = false
    /// Main-thread copy of hasNotifiedReady, set just before the notification.
    private(set) var isNeovimReady = false

    // Notification posted when colorscheme (default bg/fg) changes
    static let colorschemeDidChangeNotification = NSNotification.Name("ZonvieColorschemeDidChange")
    /// default_colors_set awaiting a committed flush. Core thread, under grid_mu.
    private var pendingDefaultColors: (fg: UInt32, bg: UInt32)?

    // Timeout for quit request (to handle unresponsive Neovim)
    private var quitTimeoutWorkItem: DispatchWorkItem?
    private var quitTimeoutFired: Bool = false  // Ignore delayed responses after timeout
    private static let quitTimeoutSeconds: Double = 5.0

    // Frontend input trace state used to correlate sendInput -> draw timing.
    private let inputTraceLock = NSLock()
    private var inputTraceSeq: UInt64 = 0
    private var inputTraceSentNs: Int64 = 0
    private var inputTraceLastDrawLoggedSeq: UInt64 = 0
    private var inputTraceLastFlushEndLoggedSeq: UInt64 = 0
    private var inputTraceLastDrawStartLoggedSeq: UInt64 = 0
    private var inputTraceLastRequestRedrawLoggedSeq: UInt64 = 0

    /// Lock-free atomic query: is post-process bloom glow enabled?
    /// Safe to call from draw thread without locking.
    func isGlowEnabled() -> Bool {
        guard let c = core else { return false }
        return zonvie_core_get_glow_enabled(c)
    }

    /// Lock-free atomic query: glow bloom intensity (0.0–1.0).
    func getGlowIntensity() -> Float {
        guard let c = core else { return 0.0 }
        return zonvie_core_get_glow_intensity(c)
    }

    func getGlowRadiusScale() -> Float {
        guard let c = core else { return 1.0 }
        return zonvie_core_get_glow_radius_scale(c)
    }

    /// Which log tiers a line belongs to. The core Logger (src/core/log.zig)
    /// and the Windows sink (windows/app_log.zig) classify by the format
    /// string's prefix at comptime, before any formatting happens. Swift
    /// cannot inspect an @autoclosure without evaluating it, so the tier is
    /// selected by which entry point the call site uses instead — same
    /// "decide before you build the string" cost model. Picking the tier
    /// post-hoc from the rendered message (as this did) means every
    /// suppressed line still pays for its interpolation.
    ///
    /// BEHAVIOR CHANGE: `appLogPerfOnly` was previously forwarded to the core
    /// but never consulted here, so `perf_only` filtered nothing on the Swift
    /// side and `--log-perf-only` still produced full frontend logs. It now
    /// filters, matching src/core/log.zig and windows/app_log.zig. A call site
    /// whose prefix is `[perf]`/`[perf_` or `[scroll_debug]` MUST use the
    /// tiered entry points below or it will go silent in those modes; the
    /// compiler cannot check that correspondence.
    enum LogTier {
        /// Debug detail: suppressed by both perf_only and scroll_only.
        case debug
        /// "[perf]" / "[perf_" equivalent: passes every mode.
        case perf
        /// "[scroll_debug]" equivalent, plus the [keyDown]/[drawloop]/
        /// [keyRepeat] lines that make scroll traces readable: passes in
        /// scroll_only, suppressed by perf_only.
        case scrollMode
    }

    private static func tierPasses(_ tier: LogTier) -> Bool {
        if appLogScrollOnly { return tier != .debug }
        if appLogPerfOnly { return tier == .perf }
        return true
    }

    static func appLog(_ message: @autoclosure () -> String, tier: LogTier = .debug) {
        // Gate BEFORE evaluating the autoclosure: under perf_only/scroll_only
        // the suppressed tiers must cost nothing. This project has a
        // documented case of log formatting alone (~1-2ms/flush) pushing
        // scroll latency past a vsync, so the filter must not be what pays it.
        if !appLogEnabled { return }
        if !tierPasses(tier) { return }
        autoreleasepool {
            let msg = message()
            // Prefix with elapsed milliseconds since process start for startup
            // latency diagnostics. Sub-millisecond resolution on Apple Silicon.
            let nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            let elapsedMs = Double(nowNs &- appLogStartNs) / 1_000_000.0
            let line = String(format: "[zonvie] [%9.3fms] %@\n", elapsedMs, msg)

            if let handle = logFileHandle {
                if let data = line.data(using: .utf8) {
                    handle.write(data)
                }
            } else {
                fputs(line, stderr)
            }
        }
    }

    /// "[perf]" / "[perf_" lines: emitted in every mode while logging is on.
    static func appLogPerf(_ message: @autoclosure () -> String) {
        appLog(message(), tier: .perf)
    }

    /// Tier for an already-rendered line that arrived from C (the Zig core's
    /// log callback, the glyph-atlas bridge). Selecting the tier by entry
    /// point is impossible there — one callback carries every prefix — so
    /// these are classified by prefix at runtime, mirroring
    /// `shouldEmitBytes` in windows/app_log.zig. The "don't pay for the
    /// interpolation" argument does not apply: the string already exists, so
    /// the only cost is a prefix compare.
    ///
    /// Without this the core's own already-filtered output (it applies
    /// src/core/log.zig's tiers before calling us) would arrive as `.debug`
    /// and be dropped wholesale by perf_only and scroll_only — including
    /// [perf] grid_lock_contention, the counter this frontend reads to
    /// measure grid_mu contention.
    private static func tierForRenderedLine(_ msg: String) -> LogTier {
        if msg.hasPrefix("[perf]") || msg.hasPrefix("[perf_") { return .perf }
        if msg.hasPrefix("[scroll_debug]") || msg.hasPrefix("[keyDown]")
            || msg.hasPrefix("[drawloop]") || msg.hasPrefix("[keyRepeat]") { return .scrollMode }
        return .debug
    }

    /// Emit a line that was rendered elsewhere (C callbacks). See
    /// `tierForRenderedLine`.
    static func appLogRendered(_ message: String) {
        appLog(message, tier: tierForRenderedLine(message))
    }

    /// Lines that scroll-pipeline analysis needs but perf_only should drop.
    static func appLogScrollMode(_ message: @autoclosure () -> String) {
        appLog(message(), tier: .scrollMode)
    }

    /// Configure logging with file path (called from AppDelegate)
    static func configureLogging(enabled: Bool, filePath: String?, perfOnly: Bool = false, scrollOnly: Bool = false, verbose: Bool = false) {
        appLogEnabled = enabled
        appLogPerfOnly = perfOnly
        appLogScrollOnly = scrollOnly
        appLogVerbose = verbose
        appLogFilePath = filePath

        // Close existing handle if any
        if let handle = logFileHandle {
            try? handle.close()
            logFileHandle = nil
        }

        // Open log file if path specified
        if enabled, let path = filePath {
            let fileManager = FileManager.default
            let url = URL(fileURLWithPath: path)

            // Create parent directory if needed
            let parentDir = url.deletingLastPathComponent()
            try? fileManager.createDirectory(at: parentDir, withIntermediateDirectories: true)

            // Create file if doesn't exist
            if !fileManager.fileExists(atPath: path) {
                fileManager.createFile(atPath: path, contents: nil)
            }

            // Open for appending
            if let handle = FileHandle(forWritingAtPath: path) {
                handle.seekToEndOfFile()
                logFileHandle = handle
            }
        }
    }

    /// Apply blur effect to window using private macOS API
    static func applyWindowBlur(window: NSWindow, radius: Int) {
        appLog("[DEBUG-BLUR] applyWindowBlur called: window=\(window.windowNumber) radius=\(radius) isOpaque=\(window.isOpaque) backgroundColor=\(String(describing: window.backgroundColor))")
        // Inside the autoclosure: symbolicating the stack is not free.
        appLog("[DEBUG-BLUR] callStack:\n  \(Thread.callStackSymbols.prefix(5).joined(separator: "\n  "))")

        let connection = CGSMainConnectionID()
        let windowNumber = window.windowNumber  // Already Int (NSInteger)

        let result = CGSSetWindowBackgroundBlurRadius(connection, windowNumber, radius)
        if result == 0 {
            appLog("[Blur] Applied blur radius=\(radius) to window \(windowNumber)")
        } else {
            appLog("[Blur] Failed to apply blur, error=\(result)")
        }
    }

    init() {
        flushRetryQueue.setSpecific(key: flushRetryQueueKey, value: 1)
        scrollModel.core = self
        keyInput.core = self
        let unmanaged = Unmanaged.passUnretained(self)
        self.ctxPtr = unmanaged.toOpaque()

        var cb = zonvie_callbacks(
            // Declares the callbacks layout this frontend was built against;
            // zonvie_core_create returns NULL on a mismatch.
            abi_version: UInt32(ZONVIE_CALLBACKS_ABI_VERSION),
            // The callbacks below that reach Metal objects each run inside
            // their own autorelease pool. The core calls them on its own
            // thread, which has no run loop to drain one, and reading a
            // buffer's length or contents() there leaves an autoreleased
            // reference: without a pool, no row buffer the thread ever
            // touched is released, a destroyed grid's included.
            on_vertices_row: { ctx, gridId, rowStart, rowCount, verts, vertCount, flags, totalRows, totalCols in
                let pool = objc_autoreleasePoolPush()
                defer { objc_autoreleasePoolPop(pool) }
                guard let ctx else { return }

                let core = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()

                // Notify that Neovim is ready (first vertices received)
                ZonvieCore.renderTrace("flush=\(core.renderTraceFlushId) event=row_receive grid=\(gridId) row=\(rowStart) row_count=\(rowCount) vertices=\(vertCount) flags=\(flags)")
                if !core.hasNotifiedReady {
                    core.hasNotifiedReady = true
                    ZonvieCore.appLog("zonvie: posting neovimReadyNotification")
                    DispatchQueue.main.async {
                        core.isNeovimReady = true
                        NotificationCenter.default.post(name: ZonvieCore.neovimReadyNotification, object: core)
                        // Close devcontainer progress dialog if shown
                        core.hideDevcontainerProgress()
                    }
                }

                let rs = Int(rowStart)
                let rc = Int(rowCount)
                let fl = flags
                let tr = Int(totalRows)
                let tc = Int(totalCols)
                let update = VertexRowUpdate(flags: fl)
                let isCursorUpdate = update == .cursorOnly

                // Set by whichever route accepted the work. guicursor carries a
                // blink cadence per mode, so a cursor update has to refresh it,
                // and only the two main-surface routes did — the cadence stayed
                // stale for as long as the cursor sat in an external window.
                var delivered = false
                defer {
                    if isCursorUpdate && delivered {
                        DispatchQueue.main.async { core.updateCursorBlinking() }
                    }
                }

                switch core.resolveGridRoute(gridId: gridId) {
                case .deferred(let surfaceId):
                    // Dropped without aborting: the host's registration forces
                    // a full resend of every row it owns, so the committed
                    // flush loses nothing this row carried.
                    ZonvieCore.renderTrace("flush=\(core.renderTraceFlushId) event=route_defer surface=\(surfaceId) grid=\(gridId) reason=host_not_registered")

                case .mainRoot:
                    // beginMainFlushIfNeeded first: it aborts the flush when no
                    // renderer can take the row, which a nil-view short-circuit
                    // would skip, letting the core commit a row nobody stored.
                    guard core.beginMainFlushIfNeeded(), let view = core.terminalView else { return }
                    view.submitVerticesRowRaw(
                        rowStart: rs,
                        rowCount: rc,
                        ptr: verts,
                        count: Int(vertCount),
                        flags: fl,
                        totalRows: tr,
                        totalCols: tc
                    )
                    delivered = true

                case .mainLayer:
                    // A grid the main surface places as a layer: a float or
                    // split that lives in the main window, not its own. Same
                    // shape as `.externalLayer` below — the surface is the
                    // renderer here and the view there, but the two arms ask it
                    // the same two questions with the same argument types.
                    ZonvieCore.renderTrace("flush=\(core.renderTraceFlushId) event=row_route surface=1 grid=\(gridId) row=\(rs) vertices=\(vertCount) flags=\(fl)")
                    guard core.beginMainFlushIfNeeded(), let renderer = core.terminalView?.renderer else { return }
                    switch update {
                    case .main:
                        renderer.submitLayerRow(gridId: gridId, rowStart: rs, ptr: verts,
                            count: Int(vertCount), totalRows: tr, totalCols: tc)
                    case .cursorOnly:
                        // The surface draws one cursor; remember which layer it
                        // belongs to so it is placed with that layer's transform.
                        renderer.submitLayerCursor(gridId: gridId, ptr: verts, count: Int(vertCount))
                    case .none:
                        break
                    }
                    delivered = true

                case .externalLayer(let hostView):
                    ZonvieCore.renderTrace("flush=\(core.renderTraceFlushId) event=row_route surface=\(hostView.gridId) grid=\(gridId) row=\(rs) vertices=\(vertCount) flags=\(fl)")
                    guard core.beginExternalFlushIfNeeded(hostView) else { return }
                    switch update {
                    case .main:
                        hostView.submitLayerRow(gridId: gridId, rowStart: rs, ptr: verts,
                            count: Int(vertCount), totalRows: tr, totalCols: tc)
                    case .cursorOnly:
                        hostView.submitLayerCursor(gridId: gridId, ptr: verts, count: Int(vertCount))
                    case .none:
                        break
                    }
                    delivered = true
                case .externalRoot(let gridView):
                    guard core.beginExternalFlushIfNeeded(gridView) else { return }
                    let kind = core.classifyExternalGridKind(gridId)
                    if kind == .normal {
                        // Normal grid hot path: pass raw pointer directly (zero-copy).
                        // The pointer is valid for the duration of this callback.
                        gridView.submitVerticesRowRaw(
                            rowStart: rs,
                            rowCount: rc,
                            ptr: verts,
                            count: Int(vertCount),
                            flags: fl,
                            totalRows: tr,
                            totalCols: tc
                        )
                        // First-row config (UI work) deferred to main thread
                        if rs == 0 && !isCursorUpdate {
                            // Size only: a normal grid's background is the
                            // core's default bg (resolveHlGroupBgColor), never
                            // row 0's quads, which the core drops under blur.
                            // Framed in the font these rows were drawn in: the
                            // block can run before this flush's
                            // commitGridFonts, and the committed table then
                            // still holds the previous font.
                            let font = core.sharedResources?.flushGridFont(gridId)
                            DispatchQueue.main.async { [weak core] in
                                guard let core = core else { return }
                                core.configureExternalGridFromRow(
                                    gridId: gridId,
                                    gridView: gridView,
                                    rows: totalRows,
                                    cols: totalCols,
                                    font: font
                                )
                            }
                        }
                    } else {
                        // Decorated grid: copy + adjust vertex colors, then submit.
                        // Decorated grids (cmdline, popup, messages) are not scroll-critical.
                        if let verts = verts, vertCount > 0 {
                            let vertexArray = Array(UnsafeBufferPointer(start: verts, count: Int(vertCount)))
                            let prepared = core.prepareExternalVertexArray(gridId: gridId, vertices: vertexArray)
                            prepared.vertices.withUnsafeBufferPointer { buffer in
                                gridView.submitVerticesRowRaw(
                                    rowStart: rs,
                                    rowCount: rc,
                                    ptr: buffer.baseAddress,
                                    count: buffer.count,
                                    flags: fl,
                                    totalRows: tr,
                                    totalCols: tc
                                )
                            }
                            // Save the config to pending as fallback for the
                            // hide/re-show race: the gridView found above may
                            // belong to the previous session (close dispatch
                            // pending on main). Skip cursor-only updates: cursor
                            // vertices carry the cursor fg color as bg.
                            if !isCursorUpdate, rs == 0, let bgColor = prepared.bgColor {
                                DispatchQueue.main.async { [weak core] in
                                    guard let core = core else { return }
                                    core.pendingExternalGridConfig[gridId] = (bgColor: bgColor, rows: totalRows, cols: totalCols)
                                    if let window = core.externalWindows[gridId] {
                                        core.applyExternalGridConfig(
                                            gridId: gridId,
                                            window: window,
                                            gridView: gridView,
                                            bgColor: bgColor,
                                            rows: totalRows,
                                            cols: totalCols
                                        )
                                    }
                                }
                            }
                        } else {
                            gridView.submitVerticesRowRaw(
                                rowStart: rs,
                                rowCount: rc,
                                ptr: nil,
                                count: 0,
                                flags: fl,
                                totalRows: tr,
                                totalCols: tc
                            )
                        }
                    }
                    // NOTE: do NOT call gridView.requestRedraw() here.
                    // External grid redraws are triggered from on_flush_end,
                    // after commitFlush() has published the committed state.
                    delivered = true
                case .unplaced:
                    // No gridView yet: keep only the atlas-independent config
                    // (background, size) for window registration. Vertex content
                    // is never kept: its UVs belong to this flush's atlas
                    // generation, and window creation schedules a bracketed full
                    // resend. Cursor geometry carries no config.
                    guard !isCursorUpdate else { return }
                    let background = ZonvieCore.extractExternalGridBackground(
                        verts: verts,
                        vertCount: Int(vertCount)
                    )
                    DispatchQueue.main.async { [weak core] in
                        guard let core = core else { return }
                        // Window creation already scheduled a full resend. A delayed
                        // source-flush config must not overwrite that newer transaction.
                        guard core.externalGridViews[gridId] == nil else { return }
                        let isPopupmenu = (gridId == ZonvieCore.popupmenuGridId)
                        guard let bgColor = isPopupmenu ? core.popupmenuBgColor : background?.color else { return }
                        // Row 0 decides; another row only fills an empty slot.
                        if rs == 0 || core.pendingExternalGridConfig[gridId] == nil {
                            core.pendingExternalGridConfig[gridId] = (bgColor: bgColor, rows: totalRows, cols: totalCols)
                        }
                    }
                }
            },

            // NULL on purpose. These are the Phase 1 (frontend-managed atlas)
            // entry points, and the core skips them entirely whenever the three
            // Phase 2 callbacks below are set — which this frontend always does.
            on_atlas_ensure_glyph: nil,
            on_atlas_ensure_glyph_styled: nil,

            on_log: { ctx, bytes, len in
                guard let ctx, let bytes else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                if !ZonvieCore.appLogEnabled { return }
                me.onLog(bytes: bytes, len: Int(len))
            },
            on_guifont: { ctx, bytes, len in
                guard let ctx, let bytes else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                me.onGuiFont(bytes: bytes, len: Int(len))
            },

            on_linespace: { ctx, px in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                me.onLineSpace(px: px)
            },
            on_exit: { ctx, exitCode in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                me.onExitFromNvim(exitCode: exitCode)
            },
            on_set_title: { ctx, title, titleLen in
                guard let ctx, let title else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                me.onSetTitle(title: title, titleLen: Int(titleLen))
            },
            on_external_window: { ctx, gridId, win, rows, cols, startRow, startCol in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                me.onExternalWindow(gridId: gridId, win: win, rows: rows, cols: cols, startRow: startRow, startCol: startCol)
            },
            on_external_window_close: { ctx, gridId in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                me.onExternalWindowClose(gridId: gridId)
            },
            on_cursor_grid_changed: { ctx, gridId in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                me.onCursorGridChanged(gridId: gridId)
            },
            // ext_cmdline callbacks
            on_cmdline_show: { ctx, content, contentCount, pos, firstc, prompt, promptLen, indent, level, promptHlId in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                me.onCmdlineShow(
                    content: content, contentCount: contentCount,
                    pos: pos, firstc: firstc,
                    prompt: prompt, promptLen: promptLen,
                    indent: indent, level: level, promptHlId: promptHlId
                )
            },
            on_cmdline_hide: { ctx, level in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                me.onCmdlineHide(level: level)
            },
            // The core never invokes these five: cmdline state reaches the
            // screen as CMDLINE_GRID_ID, composed by flush.
            on_cmdline_pos: nil,
            on_cmdline_special_char: nil,
            on_cmdline_block_show: nil,
            on_cmdline_block_append: nil,
            on_cmdline_block_hide: nil,
            // ext_popupmenu callbacks
            on_popupmenu_show: { ctx, items, itemCount, selected, row, col, gridId, colors in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                me.onPopupmenuShow(items: items, itemCount: itemCount, selected: selected, row: row, col: col, gridId: gridId, colors: colors)
            },
            on_popupmenu_hide: { ctx in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                me.onPopupmenuHide()
            },
            // The core never invokes it.
            on_popupmenu_select: nil,
            // ext_messages callbacks
            on_msg_show: { ctx, view, kind, kindLen, chunks, chunkCount, replaceLast, history, append, msgId, timeoutMs in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                me.onMsgShow(view: view, kind: kind, kindLen: kindLen, chunks: chunks, chunkCount: chunkCount,
                             replaceLast: replaceLast, history: history, append: append, msgId: msgId, timeoutMs: timeoutMs)
            },
            on_msg_clear: { ctx in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                me.onMsgClear()
            },
            on_msg_showmode: { ctx, view, chunks, chunkCount in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                me.onMsgStatus(.showmode, label: "showmode", view: view, chunks: chunks, chunkCount: chunkCount)
            },
            on_msg_showcmd: { ctx, view, chunks, chunkCount in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                me.onMsgStatus(.showcmd, label: "showcmd", view: view, chunks: chunks, chunkCount: chunkCount)
            },
            on_msg_ruler: { ctx, view, chunks, chunkCount in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                me.onMsgStatus(.ruler, label: "ruler", view: view, chunks: chunks, chunkCount: chunkCount)
            },
            // Clipboard callbacks
            on_clipboard_get: { ctx, register, outBuf, outLen, maxLen in
                guard let ctx, let outBuf, let outLen else { return 0 }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                return me.onClipboardGet(register: register, outBuf: outBuf, outLen: outLen, maxLen: maxLen)
            },
            on_clipboard_set: { ctx, register, data, len in
                guard let ctx, let data else { return 0 }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                return me.onClipboardSet(register: register, data: data, len: len)
            },
            on_ssh_auth_prompt: { ctx, prompt, promptLen in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                let promptStr: String
                if let prompt, promptLen > 0 {
                    promptStr = String(bytes: UnsafeBufferPointer(start: prompt, count: Int(promptLen)), encoding: .utf8) ?? "SSH Password:"
                } else {
                    promptStr = "SSH Password:"
                }
                me.onSSHAuthPrompt(prompt: promptStr)
            },
            on_tabline_update: { ctx, curtab, tabs, tabCount, curbuf, buffers, bufferCount in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                me.onTablineUpdate(curtab: curtab, tabs: tabs, tabCount: Int(tabCount),
                                   curbuf: curbuf, buffers: buffers, bufferCount: Int(bufferCount))
            },
            on_tabline_hide: { ctx in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                me.onTablineHide()
            },
            on_grid_scroll: { ctx, gridId, rowsDelta in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                me.onGridScroll(gridId: gridId, rowsDelta: Int(rowsDelta))
            },
            on_ime_off: { ctx in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                DispatchQueue.main.async {
                    // The input source is system-wide: only the session in
                    // front switches it.
                    if SessionManager.shared.isFront(me) { ZonvieCore.setIMEOff() }
                }
            },
            on_quit_requested: { ctx, hasUnsaved in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                me.onQuitRequested(hasUnsaved: hasUnsaved != 0)
            },

            on_rasterize_glyph: { ctx, scalar, styleFlags, outBitmap in
                return zonvie_macos_rasterize_glyph(ctx, scalar, styleFlags, outBitmap)
            },
            on_atlas_upload: { ctx, destX, destY, width, height, bitmap in
                zonvie_macos_atlas_upload(ctx, destX, destY, width, height, bitmap)
            },
            on_atlas_create: { ctx, atlasW, atlasH in
                zonvie_macos_atlas_create(ctx, atlasW, atlasH)
            },
            on_flush_begin: { ctx in
                let pool = objc_autoreleasePoolPush()
                defer { objc_autoreleasePoolPop(pool) }
                guard let ctx else { return }
                FrameTracer.trace(.coreFlushBegin)
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                if ZonvieCore.appLogEnabled, !me.loggedFirstFlushBegin {
                    me.loggedFirstFlushBegin = true
                    ZonvieCore.appLog("[startup] first on_flush_begin")
                }
                me.renderTraceFlushId &+= 1
                me.terminalView?.renderer.renderTraceFlushId = me.renderTraceFlushId
                ZonvieCore.renderTrace("flush=\(me.renderTraceFlushId) event=begin")
                // The shader cursor has one staged slot for the whole flush,
                // written by whichever surface draws the cursor. A measurement
                // left by a flush that never committed describes vertices that
                // never reached the screen, so it goes here, once per flush —
                // not at a surface's bracket open: an external bracket opens
                // lazily mid-flush and would drop a rect this flush already
                // staged, and the main one returned early at its capacity gate
                // before reaching the drop.
                me.terminalView?.renderer.shared.shaderCursor.dropStaged()
                // The atlas transaction is the flush's, opened once here before
                // any surface joins -- on the main surface's queue, which is
                // what orders its blit before the main surface samples.
                let atlasBegin = me.terminalView?.renderer.beginAtlasTransaction() ?? .drop("no main surface")
                guard let corePtr = me.core else { return }
                me.extViewsScratch.removeAll(keepingCapacity: true)
                me.externalFlushAborted = false
                me.pendingGridDestroys.removeAll(keepingCapacity: true)
                me.coreFlushActive = true
                me.externalGridViewsLock.lock()
                me.pendingGridSurfaceOwners = nil
                me.externalGridViewsLock.unlock()

                switch atlasBegin {
                case .drop(let reason):
                    // Frontend cannot accept this flush — tell core to skip vertex/atlas work.
                    ZonvieCore.appLog("[WARNING] flush begin: \(reason)")
                    zonvie_core_abort_flush(corePtr)
                    me.externalFlushAborted = true
                    // Retry once a GPU frame likely completed, or this content
                    // stays unflushed forever if Neovim sends no further redraw.
                    me.scheduleFlushRetry()
                case .opened(let opened) where opened.needsCoreInvalidation:
                    // Scale change detected — invalidate core glyph cache.
                    // This triggers resetCoreAtlas → on_atlas_create → recreateTexture.
                    zonvie_core_invalidate_glyph_cache(corePtr)
                    // If recreateTexture failed (makeTexture returned nil), needsAtlasRebuild
                    // is still set (only cleared on success). Continuing would generate
                    // vertices with new UVs that don't match the old front atlas.
                    // Note: do NOT use hasAtlasStateRequiringAttention() here — on success,
                    // atlasModified is true which would also trigger abort.
                    if me.sharedAtlas?.needsAtlasRebuildPending == true {
                        me.sharedResources?.abortFlushTransaction()
                        zonvie_core_abort_flush(corePtr)
                        me.externalFlushAborted = true
                        me.scheduleFlushRetry()
                    }
                case .opened:
                    break
                }

                // Every surface's bracket, the main one's included, opens
                // lazily on the first callback that writes to it (the begin*
                // FlushIfNeeded pair). Most flushes touch one surface; opening
                // every one here made each pay its copy work and backpressure.
            },
            on_flush_end: { ctx in
                let pool = objc_autoreleasePoolPush()
                defer { objc_autoreleasePoolPop(pool) }
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                defer {
                    // Every exit, not just the committed one: an aborted flush
                    // that returns early used to leave this set, and a session
                    // reset arriving before the next successful flush then
                    // staged its destroys into a list the next begin clears.
                    me.coreFlushActive = false
                    let aborted = me.core.map { zonvie_core_flush_was_aborted($0) } ?? true
                    ZonvieCore.renderTrace("flush=\(me.renderTraceFlushId) event=end outcome=\(aborted ? "abort" : "commit") destroyed_pending=\(me.pendingGridDestroys.count) metadata_budget=enforcement_pending")
                    me.externalGridViewsLock.lock()
                    me.pendingGridSurfaceOwners = nil
                    me.externalGridViewsLock.unlock()
                    me.pendingGridDestroys.removeAll(keepingCapacity: true)
                    if FrameTracer.enabled {
                        let aborted = me.core.map { zonvie_core_flush_was_aborted($0) } ?? true
                        FrameTracer.trace(.coreFlushEnd, a: aborted ? 1 : 0)
                    }
                }
                if ZonvieCore.appLogEnabled, !me.loggedFirstFlushEnd {
                    me.loggedFirstFlushEnd = true
                    ZonvieCore.appLog("[startup] first on_flush_end")
                }

                // Check every bracket for a mid-flush buffer-allocation
                // failure BEFORE committing any of them. A write set with
                // content the renderer could not actually store (e.g. an
                // MTLBuffer allocation failed under memory pressure) must
                // not become the new committed frame — that would silently
                // drop rows/cursor/main content until an unrelated redraw.
                // Consumed (not just read) from every view up front so a
                // failure anywhere cancels ALL brackets uniformly, matching
                // windows/callbacks.zig onFlushEnd's flush_failed handling.
                // Consume even when an external begin already aborted: using a
                // short-circuit expression here would leave the main failure
                // latched and poison the next otherwise-successful flush.
                let mainFailed = me.terminalView?.renderer.consumeFlushFailed() ?? false
                var anyFailed = me.externalFlushAborted || mainFailed
                for gridView in me.extViewsScratch {
                    if gridView.consumeFlushFailed() {
                        anyFailed = true
                    }
                }
                // Core-detected failure: an atlas reset during the deferred
                // external-grid pass means THIS flush's main vertices were
                // already dispatched with pre-reset UVs (markAllDirty alone
                // only fixes the NEXT flush) — committing now would present
                // one frame of glyph corruption against the freshly repacked
                // atlas. grid_mu is still held here (on_flush_end runs
                // inside handleRedraw), which is exactly what this query
                // requires.
                if let corePtr = me.core, zonvie_core_flush_had_atlas_corruption(corePtr) {
                    anyFailed = true
                }
                // Core-internal failure: an allocation error during vertex
                // composition (not a frontend-signaled abort) is caught
                // inside onFlush and surfaced here the same way — the
                // write-set this callback would otherwise commit only has
                // partial content composed before the failure.
                if let corePtr = me.core, zonvie_core_flush_was_aborted(corePtr) {
                    anyFailed = true
                }
                if anyFailed {
                    if let corePtr = me.core {
                        // on_flush_end is the frontend's commit decision.
                        // Propagate a late renderer rejection into the same
                        // core transaction so its vertex accounting is
                        // invalidated along with the frontend write sets.
                        zonvie_core_abort_flush(corePtr)
                    }
                    me.terminalView?.renderer.abortFlush()
                    me.sharedResources?.abortFlushTransaction()
                    me.terminalView?.renderer.shared.cellText.discard()
                    for gridView in me.extViewsScratch {
                        gridView.cancelFlush()
                    }
                    me.extViewsScratch.removeAll(keepingCapacity: true)
                    let retryable = me.core.map { zonvie_core_flush_is_retryable($0) } ?? false
                    if retryable {
                        me.scheduleFlushRetry()
                    }
                    return
                }

                // Read drawable size from core while grid_mu is still held.
                // These values match exactly what the flush used for NDC computation.
                var dw: UInt32 = 0
                var dh: UInt32 = 0
                if let corePtr = me.core {
                    zonvie_core_get_layout(corePtr, &dw, &dh, nil, nil)
                }
                // Close the atlas transaction BEFORE any surface publishes.
                // The gate is the transaction, not a surface: a deferred close
                // means nobody may publish UVs that address the texture it did
                // not swap. This used to be the main renderer's commitFlush
                // returning false, which read as "the main window is special"
                // and made `terminalView == nil` abort every flush forever.
                let publishedAtlasTexture: MTLTexture?
                switch me.sharedResources?.endFlushTransaction() ?? .deferred("no shared resources") {
                case .deferred(let reason):
                    // The back-sync is still in flight (or failed). Retry after
                    // grid_mu is released rather than waiting for the GPU here.
                    ZonvieCore.appLog("[flush] deferred: \(reason)")
                    me.terminalView?.renderer.abortFlush()
                    for gridView in me.extViewsScratch {
                        gridView.cancelFlush()
                    }
                    me.extViewsScratch.removeAll(keepingCapacity: true)
                    if let corePtr = me.core {
                        zonvie_core_abort_flush(corePtr)
                    }
                    me.scheduleFlushRetry()
                    return
                case .published(let texture):
                    publishedAtlasTexture = texture
                }

                // Neovim's default background, for the viewport-edge clear
                // colour, published by the commit it came with.
                let defaultBg = me.core.map { zonvie_core_get_default_bg($0) } ?? 0
                // Per-grid fonts go out with the rows this flush drew in them.
                me.sharedResources?.commitGridFonts()
                // Only a surface that joined commits, the main one as an
                // external one; the one that did not still draws from the
                // texture this flush published.
                let mainJoined = me.terminalView?.renderer.isFlushOpen ?? false
                let hscroll = me.hscrollCommitInputs()
                if mainJoined {
                    me.terminalView?.renderer.commitFlush(
                        drawableW: dw, drawableH: dh,
                        publishedAtlasTexture: publishedAtlasTexture,
                        defaultBgRGB: defaultBg,
                        hscroll: hscroll
                    )
                } else {
                    me.terminalView?.renderer.adoptPublishedAtlas(publishedAtlasTexture)
                }
                if ZonvieCore.appLogEnabled {
                    let snap = me.currentInputTraceSnapshot()
                    if snap.seq != 0, snap.sentNs != 0, snap.lastFlushEndLoggedSeq != snap.seq {
                        let nowNs = zonvie_core_perf_now_ns()
                        let deltaUs = max(Int64(0), (nowNs - snap.sentNs) / 1_000)
                        ZonvieCore.appLogPerf("[perf_input] seq=\(snap.seq) stage=flush_end delta_us=\(deltaUs)")
                        me.markInputTraceFlushEndLogged(seq: snap.seq)
                    }
                }
                // Coalesced scrollbar update: once per flush instead of once
                // per submitted row (the per-row enqueues in
                // submitVerticesRowRaw were removed).
                // Skip the dispatch entirely when the scrollbar is disabled —
                // updateScrollbarIfNeeded's own guard would make it a no-op,
                // but the main-queue hop per flush is not free during scroll
                // storms. Safe to read here: ZonvieConfig.shared is written
                // only at startup.
                if mainJoined {
                    if ZonvieConfig.shared.scrollbar.enabled {
                        DispatchQueue.main.async {
                            me.terminalView?.updateScrollbarIfNeeded()
                        }
                    }
                    // Activate continuous draw loop so the new commit gets rendered
                    // at display refresh rate without async dispatch latency.
                    me.terminalView?.surfaceContentCommitted()
                    // requestRedraw as fallback: triggers setNeedsDisplay for the
                    // first frame when still in paused mode.  No-op in active mode
                    // (enableSetNeedsDisplay=false).
                    me.terminalView?.requestRedraw()
                }
                // Re-evaluate the msg throttle/auto-hide deadline after this
                // flush armed/cleared it.  Dispatched async so grid_mu (held
                // here on the core thread) is released before scheduleMsgTimer
                // queries tryNextMsgTimeoutMs(), which re-acquires it.
                DispatchQueue.main.async {
                    me.scheduleMsgTimer()
                }
                // Commit external grids directly from core thread — commitFlush()
                // is thread-safe (uses tripleBufferLock). This eliminates async
                // dispatch latency that caused smoothness gap vs main window.
                // Reuses the scratch snapshotted at the top of this callback
                // (for the flushFailed check) — nothing mutates
                // externalGridViews between there and here.
                for gridView in me.extViewsScratch {
                    gridView.commitFlush(publishedAtlasTexture: publishedAtlasTexture, hscroll: hscroll)
                }
                if let colors = me.pendingDefaultColors {
                    me.pendingDefaultColors = nil
                    DispatchQueue.main.async {
                        // What the toast, prompt and minis paint with, as
                        // Windows' colorscheme_fg/bg: Normal arrives here, not
                        // in the core's hl_group_set name table.
                        if colors.bg != 0xFFFF_FFFF { me.defaultColors.bg = colors.bg }
                        if colors.fg != 0xFFFF_FFFF { me.defaultColors.fg = colors.fg }
                        // Only .normal external windows have a delegate (and a title band or card).
                        for gridId in me.externalWindowDelegates.keys {
                            if let w = me.externalWindows[gridId] { me.applyExternalChromeColors(w) }
                        }
                        NotificationCenter.default.post(
                            name: ZonvieCore.colorschemeDidChangeNotification,
                            object: me,
                            userInfo: ["bgRGB": colors.bg, "fgRGB": colors.fg]
                        )
                    }
                }
                me.externalGridViewsLock.lock()
                if let owners = me.pendingGridSurfaceOwners { me.gridSurfaceOwners = owners }
                me.externalGridViewsLock.unlock()
                for gridId in me.pendingGridDestroys {
                    me.onGridDestroy(gridId: gridId)
                }
                me.pendingGridDestroys.removeAll(keepingCapacity: true)
                // commitFlush activates each touched view's automatic draw loop;
                // a second requestRedraw dispatch per view only allocated more
                // main-queue work and could redraw untouched surfaces.
                me.extViewsScratch.removeAll(keepingCapacity: true)
                // Only a fully published main+external transaction resets the
                // retry cadence. Resetting before main commit would turn a
                // permanent atlas back-sync failure back into a 16ms loop.
                me.cancelScheduledFlushRetry()
            },

            // Colorscheme change (default_colors_set). Runs on the core thread
            // with grid_mu held. Staged and published by the commit on
            // on_flush_end, as Windows pending_colorscheme_*: posted here, the
            // chrome restyled ahead of cells an aborted flush had not drawn.
            on_default_colors_set: { ctx, fg, bg in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                me.pendingDefaultColors = (fg: fg, bg: bg)
            },

            // ext_windows layout operation callbacks
            on_win_move: { ctx, gridId, win, flags in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                ZonvieCore.appLog("[ext_win] on_win_move: grid=\(gridId) win=\(win) flags=\(flags)")
                DispatchQueue.main.async { [weak me] in me?.handleWinMove(gridId: gridId, flags: flags) }
            },
            on_win_exchange: { ctx, gridId, win, count in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                ZonvieCore.appLog("[ext_win] on_win_exchange: grid=\(gridId) win=\(win) count=\(count)")
                DispatchQueue.main.async { [weak me] in me?.handleWinExchange(gridId: gridId, count: count) }
            },
            on_win_rotate: { ctx, gridId, win, direction, count in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                ZonvieCore.appLog("[ext_win] on_win_rotate: grid=\(gridId) win=\(win) direction=\(direction) count=\(count)")
                DispatchQueue.main.async { [weak me] in me?.handleWinRotate(direction: direction, count: count) }
            },
            on_win_resize_equal: { ctx in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                ZonvieCore.appLog("[ext_win] on_win_resize_equal")
                DispatchQueue.main.async { [weak me] in me?.handleWinResizeEqual() }
            },
            on_win_move_cursor: { ctx, direction, count in
                guard let ctx else { return 0 }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                ZonvieCore.appLog("[ext_win] on_win_move_cursor: direction=\(direction) count=\(count)")
                return me.handleWinMoveCursor(direction: direction, count: count)
            },

            on_shape_text_run: { ctx, scalars, scalarCount, styleFlags, outGlyphIDs, outClusters, outXAdvance, outXOffset, outYOffset, outCap in
                guard let ctx else { return 0 }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                guard let atlas = me.sharedAtlas else { return 0 }
                return atlas.shapeTextRun(
                    scalars: scalars!, scalarCount: scalarCount,
                    styleFlags: styleFlags,
                    outGlyphIDs: outGlyphIDs!, outClusters: outClusters!,
                    outXAdvance: outXAdvance!, outXOffset: outXOffset!, outYOffset: outYOffset!,
                    outCap: outCap
                )
            },

            on_rasterize_glyph_by_id: { ctx, glyphID, styleFlags, outBitmap in
                guard let ctx else { return 0 }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                guard let atlas = me.sharedAtlas else { return 0 }
                return atlas.rasterizeByGlyphID(glyphID: glyphID, styleFlags: styleFlags, outBitmap: outBitmap!) ? 1 : 0
            },

            on_get_ascii_table: { ctx, styleFlags, outGlyphIDs, outXAdvances, outLigTriggers in
                guard let ctx else { return 0 }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                guard let atlas = me.sharedAtlas else { return 0 }
                return atlas.getAsciiTable(
                    styleFlags: styleFlags,
                    outGlyphIDs: outGlyphIDs!, outXAdvances: outXAdvances!,
                    outLigTriggers: outLigTriggers!
                )
            },

            on_grid_row_scroll: { ctx, gridId, rowStart, rowEnd, colStart, colEnd, rowsDelta, totalRows, totalCols in
                let pool = objc_autoreleasePoolPush()
                defer { objc_autoreleasePoolPop(pool) }
                guard let ctx else { return }
                let core = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                let gid = Int64(gridId)
                let viewMoved = core.gridViewMovedInFlush(gid)
                ZonvieCore.renderTrace("flush=\(core.renderTraceFlushId) event=row_shift_receive grid=\(gid) start=\(rowStart) end=\(rowEnd) delta=\(rowsDelta)")
                // Call applyRowScroll directly from core thread — it operates
                // on the write set (owned by flush bracket) under tripleBufferLock.
                // The route comes from the one resolver the row path uses: a
                // grid moving back into the main window still has its old view
                // registered until the close's main-queue hop, and shifting that
                // view's rows leaves the real destination holding pre-scroll
                // content with only the vacated rows filled in.
                switch core.resolveGridRoute(gridId: gid) {
                case .deferred(let surfaceId):
                    // The owning surface has no view yet. The row path has always
                    // deferred here; this one fell through to the main renderer,
                    // which holds no sets for the grid and failed the whole flush.
                    ZonvieCore.renderTrace("flush=\(core.renderTraceFlushId) event=route_defer surface=\(surfaceId) grid=\(gid) reason=host_not_registered")

                case .unplaced:
                    // An external grid whose own view is not registered yet.
                    // As on the row path, the hint is dropped: registration
                    // force-resends every row. Sent to the main renderer it
                    // failed the whole flush (no sets), or shifted a copy of a
                    // former main layer that is no longer drawn.
                    ZonvieCore.renderTrace("flush=\(core.renderTraceFlushId) event=route_defer surface=\(gid) grid=\(gid) reason=view_not_registered")

                case .mainRoot, .mainLayer:
                    // A grid the main surface places as a layer shifts its own
                    // row slots in that surface's renderer. The call ignores
                    // grid 1, which holds no layer sets.
                    guard core.beginMainFlushIfNeeded() else { return }
                    core.terminalView?.renderer?.applyLayerRowScroll(
                        gridId: gid,
                        rowStart: Int(rowStart), rowEnd: Int(rowEnd),
                        colStart: Int(colStart), colEnd: Int(colEnd),
                        rowsDelta: Int(rowsDelta), viewMoved: viewMoved,
                        totalRows: Int(totalRows), totalCols: Int(totalCols)
                    )

                case .externalLayer(let host):
                    guard core.beginExternalFlushIfNeeded(host) else { return }
                    host.applyLayerRowScroll(gridId: gid, rowStart: Int(rowStart), rowEnd: Int(rowEnd),
                        colStart: Int(colStart), colEnd: Int(colEnd),
                        rowsDelta: Int(rowsDelta), viewMoved: viewMoved,
                        totalRows: Int(totalRows), totalCols: Int(totalCols))

                case .externalRoot(let view):
                    guard core.beginExternalFlushIfNeeded(view) else { return }
                    view.applyRowScroll(
                        rowStart: Int(rowStart), rowEnd: Int(rowEnd),
                        colStart: Int(colStart), colEnd: Int(colEnd),
                        rowsDelta: Int(rowsDelta), viewMoved: viewMoved,
                        totalRows: Int(totalRows), totalCols: Int(totalCols)
                    )
                }
            },
            on_restart: { ctx, addrPtr, addrLen in
                ZonvieCore.handleSessionSwap(ctx, "restart: reconnecting to listen_addr", addrPtr, addrLen)
            },
            on_connect: { ctx, addrPtr, addrLen in
                ZonvieCore.handleSessionSwap(ctx, "connect: hot-swap to server_addr", addrPtr, addrLen)
            },
            on_agent_status: { ctx, tabHandle, state, titlePtr, titleLen in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                let title: String
                if let p = titlePtr, titleLen > 0 {
                    title = String(decoding: UnsafeRawBufferPointer(start: p, count: titleLen), as: UTF8.self)
                } else {
                    title = ""
                }
                me.onAgentStatus(tabHandle: tabHandle, state: state, title: title)
            },
            on_main_grid_size: { ctx, rows, cols in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                me.onMainGridSize(rows: rows, cols: cols)
            },
            on_surface_layout: { ctx, surfaceId, layers, count, surfaceRows, surfaceCols in
                let pool = objc_autoreleasePoolPush()
                defer { objc_autoreleasePoolPop(pool) }
                guard let ctx, let layers else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                var parsed: [SurfaceLayer] = []
                parsed.reserveCapacity(count)
                for i in 0..<count {
                    let l = layers[i]
                    parsed.append(SurfaceLayer(
                        gridId: l.grid_id,
                        anchorGrid: l.anchor_grid,
                        originPx: SIMD2<Float>(Float(l.x_px), Float(l.y_px)),
                        rows: Int(l.rows),
                        cols: Int(l.cols),
                        z: Int(l.z),
                        followsScroll: (l.flags & UInt32(ZONVIE_LAYER_FOLLOWS_SCROLL)) != 0,
                        mouseEnabled: (l.flags & UInt32(ZONVIE_LAYER_MOUSE_ENABLED)) != 0,
                        isFloat: (l.flags & UInt32(ZONVIE_LAYER_FLOAT)) != 0,
                        isMsg: (l.flags & UInt32(ZONVIE_LAYER_MSG)) != 0,
                        isTranslucent: (l.flags & UInt32(ZONVIE_LAYER_TRANSLUCENT)) != 0,
                        hasShaderChain: (l.flags & UInt32(ZONVIE_LAYER_SHADER_CHAIN)) != 0
                    ))
                }
                me.onSurfaceLayout(
                    surfaceId: surfaceId,
                    layers: parsed,
                    surfaceRows: surfaceRows,
                    surfaceCols: surfaceCols
                )
            },
            on_grid_destroy: { ctx, gridId in
                let pool = objc_autoreleasePoolPush()
                defer { objc_autoreleasePoolPop(pool) }
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                // Outside a flush bracket there is no on_flush_end to publish
                // against, and the next begin clears this list -- a staged
                // destroy would be thrown away. The core uses that form on
                // session reset, where the storage has to go now or never.
                guard me.coreFlushActive else {
                    ZonvieCore.renderTrace("flush=\(me.renderTraceFlushId) event=destroy_now grid=\(gridId)")
                    me.onGridDestroy(gridId: gridId)
                    return
                }
                ZonvieCore.renderTrace("flush=\(me.renderTraceFlushId) event=destroy_stage grid=\(gridId)")
                me.pendingGridDestroys.append(gridId)
            },
            on_callback_error: { ctx, code, component, componentLen in
                _ = ctx
                let componentStr = component.map { ptr in
                    String(bytes: UnsafeRawBufferPointer(start: ptr, count: Int(componentLen)), encoding: .utf8) ?? ""
                } ?? ""
                ZonvieCore.appLog("callback error: code=\(code) component=\(componentStr)")
            },
            on_cell_age_stamps: { ctx, stamps, n, clear in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                // Core thread, grid_mu held. Only the CPU mirror is written;
                // each surface uploads its own texture when it draws.
                guard let shared = me.terminalView?.renderer.shared else { return }
                let buf = (stamps != nil && n > 0)
                    ? UnsafeBufferPointer(start: stamps!, count: n)
                    : UnsafeBufferPointer<zonvie_cell_stamp>(start: nil, count: 0)
                shared.cellAge.apply(buf, clear: clear != 0, now: shared.shaderTimeNow())
            },
            on_font_slot_load: { ctx, fontId, utf8, len, scale, outW, outH in
                guard let ctx, let outW, let outH else { return 0 }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                let payload = utf8.map {
                    String(decoding: UnsafeRawBufferPointer(start: $0, count: len), as: UTF8.self)
                } ?? ""
                // Synchronous by contract: the core sizes the grid from the answer.
                // Runs under grid_mu; a one-time cost per new font.
                guard let cell = me.loadFontSlot(fontId: fontId, payload: payload, scale: CGFloat(scale)) else { return 0 }
                outW.pointee = cell.cellWidthPx
                outH.pointee = cell.cellHeightPx
                return 1
            },
            on_font_slot_release: { ctx, fontId in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                me.sharedAtlas?.releaseSlot(fontId: fontId)
            },
            on_grid_font: { ctx, gridId, fontId, cellW, cellH, extentW, extentH in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                me.sharedResources?.setGridFont(gridId, fontId == 0 ? nil : GridFontPx(
                    fontId: fontId, cellWidthPx: cellW, cellHeightPx: cellH,
                    extentWidthPx: extentW, extentHeightPx: extentH))
            },
            on_shape_text_run_ex: { ctx, fontId, scalars, scalarCount, styleFlags, outGlyphIDs, outClusters, outXAdvance, outXOffset, outYOffset, outCap in
                guard let ctx else { return 0 }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                guard let atlas = me.sharedAtlas else { return 0 }
                return atlas.shapeTextRun(
                    fontId: fontId,
                    scalars: scalars!, scalarCount: scalarCount,
                    styleFlags: styleFlags,
                    outGlyphIDs: outGlyphIDs!, outClusters: outClusters!,
                    outXAdvance: outXAdvance!, outXOffset: outXOffset!, outYOffset: outYOffset!,
                    outCap: outCap
                )
            },
            on_rasterize_glyph_ex: { ctx, fontId, scalar, styleFlags, outBitmap in
                guard let ctx, let outBitmap else { return 0 }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                guard let atlas = me.sharedAtlas else { return 0 }
                return atlas.rasterizeOnly(fontId: fontId, scalar: scalar, styleFlags: styleFlags,
                                           corePtr: me.core, outBitmap: outBitmap) ? 1 : 0
            },
            on_rasterize_glyph_by_id_ex: { ctx, fontId, glyphID, styleFlags, outBitmap in
                guard let ctx, let outBitmap else { return 0 }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                guard let atlas = me.sharedAtlas else { return 0 }
                return atlas.rasterizeByGlyphID(fontId: fontId, glyphID: glyphID, styleFlags: styleFlags,
                                                outBitmap: outBitmap) ? 1 : 0
            },
            on_cell_text_row: { ctx, row in
                guard let ctx, let row else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                // Core thread, grid_mu held. Only the CPU mirror is written.
                // Not gated: the core sends rows only while some chain reads
                // cell text, and resends every row when that turns on.
                guard let shared = me.terminalView?.renderer.shared else { return }
                shared.cellText.apply(row)
            },
            on_shader_chains_changed: { ctx in
                guard let ctx else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                // Core RPC thread (or a result reporter's); the registry is
                // read and compiled against on the main thread.
                DispatchQueue.main.async { [weak me] in
                    me?.terminalView?.renderer?.shared.syncShaderChainsFromCore()
                }
            },
            on_surface_cards: { ctx, surfaceId, cards, count, extentW, extentH, map in
                guard let ctx, surfaceId == 1 else { return }
                let me = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
                // Only when the cards change, so the copy is off the frame path.
                var staged: GridSurfaceRenderer.SplitCards? = nil
                if count > 0, let cards, let map {
                    staged = GridSurfaceRenderer.SplitCards(
                        cards: Array(UnsafeBufferPointer(start: cards, count: count)),
                        extentWPx: extentW, extentHPx: extentH, map: map.pointee)
                }
                me.onSurfaceCards(staged)
            }
        )

        self.core = zonvie_core_create(&cb, MemoryLayout<zonvie_callbacks>.size, self.ctxPtr)

        setupSSHNotificationObserver()
        setupMessageFloatFollowObservers()
    }

    deinit {
        startCancelledFlag.withLock { $0 = true }
        // Remove notification observer to prevent orphaned observer accumulation.
        if let observer = sshNotificationObserver {
            NotificationCenter.default.removeObserver(observer)
            sshNotificationObserver = nil
        }
        for observer in messageFloatFollowObservers {
            NotificationCenter.default.removeObserver(observer)
        }

        stop()
        if let core { zonvie_core_destroy(core) }
        core = nil
        ctxPtr = nil

        // Cleanup SSH_ASKPASS script. It is per process, like the SSH_ASKPASS
        // variable, so it stays while another SSH session may still spawn ssh
        // (a remote :restart does). The session list is main-thread state.
        if let path = sshAskpassPath {
            let stillUsed = !Thread.isMainThread || SessionManager.shared.sessions.contains { s in
                guard let other = s.viewController?.core, other !== self else { return false }
                return other.sshAskpassPath == path
            }
            if !stillUsed { try? FileManager.default.removeItem(atPath: path) }
        }
    }

    /// Enable ext_cmdline UI extension. Must be called before start().
    func setExtCmdline(_ enabled: Bool) {
        guard let core else { return }
        zonvie_core_set_ext_cmdline(core, enabled ? 1 : 0)
    }

    /// Enable ext_popupmenu UI extension. Must be called before start().
    func setExtPopupmenu(_ enabled: Bool) {
        guard let core else { return }
        zonvie_core_set_ext_popupmenu(core, enabled ? 1 : 0)
        ZonvieCore.appLog("[ZonvieCore] setExtPopupmenu(\(enabled))")
    }

    /// Enable ext_messages UI extension. Must be called before start().
    func setExtMessages(_ enabled: Bool) {
        guard let core else { return }
        zonvie_core_set_ext_messages(core, enabled ? 1 : 0)
        ZonvieCore.appLog("[ZonvieCore] setExtMessages(\(enabled))")
    }

    /// Enable ext_tabline UI extension. Must be called before start().
    func setExtTabline(_ enabled: Bool) {
        guard let core else { return }
        zonvie_core_set_ext_tabline(core, enabled ? 1 : 0)
        ZonvieCore.appLog("[ZonvieCore] setExtTabline(\(enabled))")
    }

    /// Enable ext_windows UI extension. Must be called before start().
    func setExtWindows(_ enabled: Bool) {
        guard let core else { return }
        zonvie_core_set_ext_windows(core, enabled ? 1 : 0)
        ZonvieCore.appLog("[ZonvieCore] setExtWindows(\(enabled))")
    }

    /// Enable blur transparency for background. Must be called before start().
    func setBlurEnabled(_ enabled: Bool) {
        guard let core else { return }
        zonvie_core_set_blur_enabled(core, enabled ? 1 : 0)
        ZonvieCore.appLog("[ZonvieCore] setBlurEnabled(\(enabled))")
    }

    /// Set inherit_cwd flag. Must be called before start().
    func setInheritCwd(_ enabled: Bool) {
        guard let core else { return }
        zonvie_core_set_inherit_cwd(core, enabled ? 1 : 0)
        ZonvieCore.appLog("[ZonvieCore] setInheritCwd(\(enabled))")
    }

    /// Check if msg_show throttle timeout has expired.
    /// Frontend should call this periodically (e.g., every frame) to ensure
    /// messages are displayed even when Neovim is waiting for user input.
    func tickMsgThrottle() {
        guard let core else { return }
        zonvie_core_tick_msg_throttle(core)
    }

    /// Report pointer enter/exit on a message ext_float window so the core can
    /// hold its auto-hide countdown while the user reads the message or reaches
    /// for the copy button.
    ///
    /// Deliberately async even though it is already on the main thread: the
    /// call takes the core's grid lock, and AppKit can drive a tracking-area
    /// update from inside a core callback that already holds it
    /// (zonvie_core_tick_msg_throttle fires on_external_window_close and
    /// on_msg_clear on this thread with the lock held). Hopping to the next
    /// runloop turn keeps that from self-deadlocking; the queue preserves
    /// enter/exit order.
    func setMsgHover(gridId: Int64, hovered: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let core = self.core else { return }
            zonvie_core_set_msg_hover(core, gridId, hovered ? 1 : 0)
            // Pausing or resuming moved the earliest deadline, so the one-shot
            // timer armed for the old one has to be re-armed.
            self.scheduleMsgTimer()
        }
    }

    /// Milliseconds until the core's earliest pending msg_show/msg_history
    /// timeout (throttle or auto-hide), clamped to >= 0, without blocking:
    /// returns -1 if no timeout is armed, or -2 if the core's grid lock was
    /// busy. Used to schedule a one-shot tick instead of polling. Unlike the
    /// cache pattern used elsewhere in this file, -2 must NOT be treated as
    /// "nothing pending" (that's -1, a real answer) -- the caller should
    /// retry shortly rather than skip arming its timer, or an
    /// already-armed auto-hide deadline could be missed.
    func tryNextMsgTimeoutMs() -> Int64 {
        guard let core else { return -1 }
        return zonvie_core_try_next_msg_timeout_ms(core)
    }

    /// Neovim was spawned or connected: there is an nvim to ask before
    /// quitting. Main thread only.
    private(set) var didStart = false
    /// The session asked to start (main thread only). Between this and
    /// didStart a close cancels the start instead of asking nvim.
    var startRequested = false
    /// Set by cancelPendingStart or deinit; read from any thread (a local
    /// start and the devcontainer poller run off main).
    private let startCancelledFlag = OSAllocatedUnfairLock(initialState: false)
    var startCancelled: Bool { startCancelledFlag.withLock { $0 } }

    /// A local start runs off main; the flag is main-thread state.
    private func noteStarted(_ ok: Bool) {
        if Thread.isMainThread { didStart = ok; return }
        DispatchQueue.main.async { [weak self] in self?.didStart = ok }
    }

    /// Close a session whose start was requested but whose nvim cannot answer
    /// yet: a queued start or devcontainer exec is dropped, a devcontainer
    /// poll only cleans up once `up` (which runs on) finishes, 30 minutes at
    /// most, and deinit stops anything already spawned once the window
    /// releases the ViewController.
    func cancelPendingStart(window win: NSWindow) {
        startCancelledFlag.withLock { $0 = true }
        progressWindow?.close()
        progressWindow = nil
        closeSessionWindow(win)
    }

    /// One argument as the core's command tokenizer hands it back unchanged.
    nonisolated private static func spawnArgQuoted(_ arg: String) -> String {
        var q = arg.withCString { zonvie_core_spawn_arg_quote($0, strlen($0)) }
        if q == 0 { return arg }
        if q < 0 { q = 0x22 }
        let quote = String(UnicodeScalar(UInt8(q)))
        return quote + arg + quote
    }

    func start(nvimPath: String, rows: UInt32, cols: UInt32) -> Int32 {
        guard let core else { return -1 }

        // Load config into Zig core for message routing
        let configPath = ZonvieConfig.configFilePath.path
        configPath.withCString { cPath in
            let result = zonvie_core_load_config(core, cPath)
            ZonvieCore.appLog("[start] zonvie_core_load_config(\(configPath)) = \(result)")
        }

        let args = CommandLine.arguments
        ZonvieCore.appLog("[start] CommandLine.arguments = \(args)")

        // ext_cmdline: connection dialog (if any) > CLI flag > config file
        let hasExtCmdline = connectionConfig?.extCmdline ?? (zonvieArgs.contains("--extcmdline") || ZonvieConfig.shared.cmdline.external)
        ZonvieCore.appLog("[start] hasExtCmdline = \(hasExtCmdline) (cli=\(zonvieArgs.contains("--extcmdline")), config=\(ZonvieConfig.shared.cmdline.external))")

        if hasExtCmdline {
            ZonvieCore.appLog("[start] enabling ext_cmdline")
            setExtCmdline(true)
        }

        // ext_popupmenu: connection dialog (if any) > CLI flag > config file
        let hasExtPopup = connectionConfig?.extPopupmenu ?? (zonvieArgs.contains("--extpopup") || ZonvieConfig.shared.popup.external)
        ZonvieCore.appLog("[start] hasExtPopup = \(hasExtPopup) (cli=\(zonvieArgs.contains("--extpopup")), config=\(ZonvieConfig.shared.popup.external))")

        if hasExtPopup {
            ZonvieCore.appLog("[start] enabling ext_popupmenu")
            setExtPopupmenu(true)
        }

        // ext_messages: connection dialog (if any) > CLI flag > config file
        let hasExtMessages = connectionConfig?.extMessages ?? (zonvieArgs.contains("--extmessages") || ZonvieConfig.shared.messages.external)
        ZonvieCore.appLog("[start] hasExtMessages = \(hasExtMessages) (cli=\(zonvieArgs.contains("--extmessages")), config=\(ZonvieConfig.shared.messages.external))")

        if hasExtMessages {
            ZonvieCore.appLog("[start] enabling ext_messages")
            setExtMessages(true)
        }

        // ext_tabline: connection dialog (if any) > CLI flag > config file
        let hasExtTabline = connectionConfig?.extTabline ?? (zonvieArgs.contains("--exttabline") || ZonvieConfig.shared.tabline.external)
        ZonvieCore.appLog("[start] hasExtTabline = \(hasExtTabline) (cli=\(zonvieArgs.contains("--exttabline")), config=\(ZonvieConfig.shared.tabline.external))")

        if hasExtTabline {
            ZonvieCore.appLog("[start] enabling ext_tabline")
            setExtTabline(true)
        }

        // ext_windows: connection dialog (if any) > CLI flag > config file
        let hasExtWindows = connectionConfig?.extWindows ?? (zonvieArgs.contains("--extwindows") || ZonvieConfig.shared.windows.external)
        ZonvieCore.appLog("[start] hasExtWindows = \(hasExtWindows) (cli=\(zonvieArgs.contains("--extwindows")), config=\(ZonvieConfig.shared.windows.external))")

        if hasExtWindows {
            ZonvieCore.appLog("[start] enabling ext_windows")
            setExtWindows(true)
        }

        // Parse SSH arguments from CLI: --ssh=user@host[:port], --ssh-identity=path
        var sshHost: String? = nil
        var sshPort: Int? = nil
        var sshIdentity: String? = nil

        // Parse devcontainer arguments from CLI: --devcontainer=path, --devcontainer-config=path, --devcontainer-rebuild
        var devcontainerWorkspace: String? = nil
        var devcontainerConfig: String? = nil
        var devcontainerRebuild: Bool = false

        // Parse connect-mode arguments: --connect-nvim=<addr> or --remote-ui=<addr> (alias).
        // When set, Zonvie skips spawning nvim and attaches to the running server
        // at <addr> instead. Mutually exclusive with SSH / devcontainer modes.
        var connectAddr: String? = nil

        var argIdx = 0
        while argIdx < args.count {
            let arg = args[argIdx]
            // Stop parsing zonvie-side options at `--`; everything after the
            // separator is forwarded verbatim to nvim. Without this guard,
            // `zonvie -- --ssh=...` (where `--ssh=...` is meant for nvim)
            // would erroneously trip zonvie's SSH/connect/devcontainer paths.
            if arg == "--" {
                break
            }
            // A bare flag takes the next token as its value only when that is
            // not itself a flag, as the dialog seed (main.swift) and
            // windows/main.zig read it.
            let valueFollows = ZonvieCore.cliNextIsValue(args, after: argIdx)
            if arg.hasPrefix("--connect-nvim=") {
                connectAddr = String(arg.dropFirst("--connect-nvim=".count))
            } else if arg == "--connect-nvim" {
                // Defense-in-depth: main.swift already exits 1 for a bare
                // --connect-nvim, but ZonvieCore.start can be invoked
                // with arbitrary CommandLine.arguments. Set an empty
                // address so the addr.isEmpty branch below returns -3
                // instead of falling through to a regular nvim spawn.
                if valueFollows {
                    connectAddr = args[argIdx + 1]
                    argIdx += 1
                } else {
                    connectAddr = ""
                }
            } else if arg.hasPrefix("--remote-ui=") {
                connectAddr = String(arg.dropFirst("--remote-ui=".count))
            } else if arg == "--remote-ui" {
                // Mirror --connect-nvim: bare flag with no value yields
                // an empty address that gets rejected synchronously.
                if valueFollows {
                    connectAddr = args[argIdx + 1]
                    argIdx += 1
                } else {
                    connectAddr = ""
                }
            } else if arg.hasPrefix("--ssh=") {
                let target = ZonvieCore.sshTarget(String(arg.dropFirst("--ssh=".count)))
                sshHost = target.host
                if let port = target.port { sshPort = port }
            } else if arg == "--ssh" && valueFollows {
                let target = ZonvieCore.sshTarget(args[argIdx + 1])
                argIdx += 1
                sshHost = target.host
                if let port = target.port { sshPort = port }
            } else if arg.hasPrefix("--ssh-identity=") {
                sshIdentity = String(arg.dropFirst("--ssh-identity=".count))
            } else if arg == "--ssh-identity" && valueFollows {
                sshIdentity = args[argIdx + 1]
                argIdx += 1
            } else if arg.hasPrefix("--devcontainer=") {
                devcontainerWorkspace = String(arg.dropFirst("--devcontainer=".count))
            } else if arg == "--devcontainer" && valueFollows {
                devcontainerWorkspace = args[argIdx + 1]
                argIdx += 1
            } else if arg.hasPrefix("--devcontainer-config=") {
                devcontainerConfig = String(arg.dropFirst("--devcontainer-config=".count))
            } else if arg == "--devcontainer-config" && valueFollows {
                devcontainerConfig = args[argIdx + 1]
                argIdx += 1
            } else if arg == "--devcontainer-rebuild" {
                devcontainerRebuild = true
            }
            argIdx += 1
        }

        // Fall back to config if not specified via CLI
        let config = ZonvieConfig.shared
        if sshHost == nil && config.neovim.ssh {
            sshHost = config.neovim.sshHost
            sshPort = sshPort ?? config.neovim.sshPort
            sshIdentity = sshIdentity ?? config.neovim.sshIdentity
        }

        // `--dialog` dialog selection has the final say over CLI flags and
        // config.toml. The three modes are mutually exclusive, so selecting one
        // clears the others (guarding against any CLI/config-derived leftovers).
        if let cc = connectionConfig {
            // The dialog offers no attach mode: `--connect-nvim` from the app's
            // launch would otherwise re-attach every New Session to it.
            connectAddr = nil
            if cc.isSSH {
                sshHost = cc.sshHost
                sshPort = Int(cc.sshPort)   // "" -> nil (default port)
                sshIdentity = cc.sshIdentity.isEmpty ? nil : cc.sshIdentity
                devcontainerWorkspace = nil
                devcontainerConfig = nil
                devcontainerRebuild = false
            } else if cc.isDevcontainer {
                devcontainerWorkspace = cc.devcontainerWorkspace
                devcontainerConfig = cc.devcontainerConfig.isEmpty ? nil : cc.devcontainerConfig
                devcontainerRebuild = cc.devcontainerRebuild
                sshHost = nil
                sshPort = nil
                sshIdentity = nil
            } else {
                // Local connection: clear any remote mode.
                sshHost = nil
                sshPort = nil
                sshIdentity = nil
                devcontainerWorkspace = nil
                devcontainerConfig = nil
                devcontainerRebuild = false
            }
        }

        // Expand a leading `~` in filesystem paths (the CLI / dialog may pass
        // "~/..."). Without this, `devcontainer exec --workspace-folder "~/..."`
        // resolves the tilde against cwd → "/Users/x/~/..." and fails with
        // "Dev container config not found". expandingTildeInPath leaves
        // already-absolute paths untouched.
        devcontainerWorkspace = devcontainerWorkspace.map { ($0 as NSString).expandingTildeInPath }
        devcontainerConfig = devcontainerConfig.map { ($0 as NSString).expandingTildeInPath }
        sshIdentity = sshIdentity.map { ($0 as NSString).expandingTildeInPath }

        ZonvieCore.appLog("[start] SSH config: host=\(sshHost ?? "nil"), port=\(sshPort ?? -1), identity=\(sshIdentity ?? "nil")")

        // === Connect mode (--connect-nvim / --remote-ui) ===
        // Attach to a running Neovim server at <addr>; skip spawn entirely.
        // Mutually exclusive with SSH / devcontainer (and their config.toml
        // twins). The combination is rejected up front in main.swift's
        // pre-fork validation; this function double-checks and returns -3
        // if a wrapper-mode flag still slipped through (matches Windows
        // main.zig's reject behavior).
        if let addr = connectAddr {
            // main.swift filters this earlier, but treat empty addresses
            // as invalid here too: ZonvieCore.start can be invoked with
            // arbitrary CommandLine.arguments, and an empty Swift string
            // makes Array("".utf8).withUnsafeBufferPointer hand back a
            // nil baseAddress, which previously masked the real failure
            // (invalid address) as a generic "Invalid core handle" (-1).
            // Reject up front so the frontend reports -3 (invalid addr).
            if addr.isEmpty {
                ZonvieCore.appLog("[start] connect mode: empty listen_addr -> -3")
                return -3
            }
            // CLI contract: --connect-nvim is mutually exclusive with
            // --ssh / --devcontainer (and their config.toml twins
            // [neovim].ssh / .wsl). main.swift's pre-fork validation
            // already exits 1 in that case before reaching here, and
            // Windows main.zig does the same. Keep this defensive
            // reject so ZonvieCore.start cannot accidentally pick
            // connect over a wrapper config — silently dropping the
            // user's --ssh would be a worse failure than -3.
            if sshHost != nil || devcontainerWorkspace != nil {
                ZonvieCore.appLog("[start] connect mode rejected: mutually exclusive with --ssh / --devcontainer / [neovim].ssh / [neovim].wsl -> -3")
                return -3
            }
            ZonvieCore.appLog("[start] connect mode: attaching to listen_addr=\(addr)")

            applyCoreStartOptions()

            let utf8 = Array(addr.utf8)
            let result = utf8.withUnsafeBufferPointer { buf -> Int32 in
                guard let base = buf.baseAddress else { return -1 }
                return zonvie_core_start_connect(core, base, buf.count, rows, cols)
            }
            noteStarted(result == 0)
            return result
        }

        var finalPath = ZonvieCore.spawnArgQuoted(nvimPath)
        if let host = sshHost {
            // Create SSH_ASKPASS script that shows dialog on demand
            // This handles both password auth and key passphrase
            let tempDir = FileManager.default.temporaryDirectory
            let askpassPath = tempDir.appendingPathComponent("zonvie_askpass_\(ProcessInfo.processInfo.processIdentifier).sh")
            let logPath = tempDir.appendingPathComponent("zonvie_askpass_\(ProcessInfo.processInfo.processIdentifier).log").path

            // Script uses osascript to show dialog when SSH requests password/passphrase
            let scriptContent = """
                #!/bin/bash
                echo "SSH_ASKPASS called at $(date)" >> "\(logPath)"
                echo "Prompt: $1" >> "\(logPath)"
                PASS=$(osascript -e 'display dialog "'"$1"'" default answer "" with hidden answer buttons {"Cancel", "OK"} default button "OK"' -e 'text returned of result' 2>/dev/null)
                if [ $? -ne 0 ]; then
                    echo "User cancelled" >> "\(logPath)"
                    exit 1
                fi
                echo "$PASS"
                """
            do {
                try scriptContent.write(to: askpassPath, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: askpassPath.path)
                setenv("SSH_ASKPASS", askpassPath.path, 1)
                setenv("SSH_ASKPASS_REQUIRE", "force", 1)
                setenv("DISPLAY", ":0", 1)
                ZonvieCore.appLog("[start] SSH_ASKPASS script created: \(askpassPath.path)")
                self.sshAskpassPath = askpassPath.path
            } catch {
                ZonvieCore.appLog("[start] Failed to create SSH_ASKPASS script: \(error)")
            }

            // Build SSH command with ssh-askpass prefix
            // SSH will call SSH_ASKPASS only when it needs password/passphrase
            var sshCmd = "ssh-askpass /usr/bin/ssh"
            if let port = sshPort {
                sshCmd += " -p \(port)"
            }
            if let identity = sshIdentity {
                ZonvieCore.appLog("[start] SSH mode: public key auth (identity=\(identity))")
                // The core splits the command on spaces; quoted, as Windows
                // does, so a key path with a space survives.
                sshCmd += identity.contains(" ") ? " -i \"\(identity)\"" : " -i \(identity)"
                sshCmd += " -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no"
            } else {
                ZonvieCore.appLog("[start] SSH mode: password auth")
            }
            sshCmd += " -o StrictHostKeyChecking=accept-new"
            // Remote nvim: the dialog's Neovim path, else --nvim, else bare
            // "nvim" (PATH lookup). Windows stores the dialog path the same way.
            let dialogNvim = connectionConfig.flatMap { $0.nvimPath.isEmpty ? nil : $0.nvimPath }
            let remoteNvim = dialogNvim ?? cliNvimPath ?? "nvim"
            // Escape \ for remote shell double-quote context
            let escapedNvim = remoteNvim.replacingOccurrences(of: "\\", with: "\\\\")
            // Quote path with \" for remote shell: Zig parser preserves \" inside single-quotes,
            // remote shell interprets \" as literal " which protects spaces in the path
            sshCmd += " \(host) '$SHELL --login -c \"\\\"\(escapedNvim)\\\" --embed\"'"
            finalPath = sshCmd
            ZonvieCore.appLog("[start] SSH mode enabled, command: \(finalPath)")
        } else if let workspace = devcontainerWorkspace {
            isDevcontainerMode = true
            let configArg = devcontainerConfig

            if devcontainerRebuild {
                // Rebuild: 'devcontainer up' (with --remove-existing-container)
                // rebuilds the container — installing nvim via the injected
                // feature — then execs into it.
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.startCancelled else { return }
                    self.showDevcontainerProgress()
                    self.updateProgressLabel("Rebuilding devcontainer...")
                    self.runDevcontainerUp(workspace: workspace, configPath: configArg, rebuild: true, rows: rows, cols: cols)
                }
                // Return early - core is started after devcontainer up completes.
                return 0
            } else {
                // Normal: exec directly into the (already running) container.
                // We do NOT run `devcontainer up` here: `up --additional-features`
                // would force a rebuild whenever the effective config differs from
                // how the container was built (e.g. a devpod-managed container),
                // which is slow and can fail. Use "Rebuild on start" to build /
                // (re)start a container that isn't up yet.
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.startCancelled else { return }
                    self.showDevcontainerProgress()
                    self.updateProgressLabel("Connecting...")
                    self.startDevcontainerExec(workspace: workspace, configPath: configArg, rows: rows, cols: cols)
                }
                return 0
            }
        }

        // Append extra arguments for nvim (collected in main.swift)
        // Only for native mode (not SSH/devcontainer - local file paths don't make sense on remote)
        if sshHost == nil && !isDevcontainerMode && !nvimExtraArgs.isEmpty {
            let escapedArgs = nvimExtraArgs.map(ZonvieCore.spawnArgQuoted)
            finalPath += " " + escapedArgs.joined(separator: " ")
            ZonvieCore.appLog("[start] Added nvim extra args: \(nvimExtraArgs)")
        }

        applyCoreStartOptions()

        let cstr = (finalPath as NSString).utf8String
        let result = Int32(zonvie_core_start(core, cstr, rows, cols))
        noteStarted(result == 0)

        // NOTE: zonvie_core_notify_layout_ready() is intentionally NOT called
        // here. The RPC thread blocks on the core's layout-ready wait
        // (ui_attach_cond in rpc_session.zig) until the actual
        // post-layout drawable size is known. MetalTerminalView.maybeResizeCoreGrid()
        // calls notifyInitialLayout() with computed rows/cols on its first valid
        // drawable update, which is what unblocks ui_attach. This mirrors the
        // Windows doEarlyCoreInit() / WM_SIZE flow where notify_layout_ready
        // also fires after the actual window dimensions settle.

        return result
    }

    /// Notify the Zig core that the actual rows/cols layout is known.
    /// Called by MetalTerminalView on its first valid drawable size, and
    /// is idempotent on the core side (subsequent calls are no-ops).
    func notifyInitialLayout(rows: UInt32, cols: UInt32) {
        guard let core else { return }
        zonvie_core_notify_layout_ready(core, rows, cols)
    }

    func stop() {
        os_unfair_lock_lock(&flushRetryScheduledLock)
        flushRetryAccepting = false
        flushRetryScheduled = false
        flushRetryGeneration &+= 1
        flushRetryBackoff.reset()
        os_unfair_lock_unlock(&flushRetryScheduledLock)

        // Wait for retry work which already began provisioning or is blocked
        // on grid_mu. A future asyncAfter closure is made harmless by the
        // admission/generation checks before it reads the Core pointer.
        // deinit can run as the last operation on this serial queue; that
        // current closure is already the only in-flight worker.
        if DispatchQueue.getSpecific(key: flushRetryQueueKey) == nil {
            flushRetryQueue.sync {}
        }

        guard let core else { return }
        zonvie_core_stop(core)
    }

    // MARK: - Devcontainer Progress Dialog

    private var progressLabel: NSTextField?
    private var progressSpinner: NSProgressIndicator?

    private func showDevcontainerProgress() {
        guard progressWindow == nil else { return }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 80),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.title = "Devcontainer"
        window.isReleasedWhenClosed = false

        let contentView = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 80))

        let spinner = NSProgressIndicator(frame: NSRect(x: 20, y: 25, width: 30, height: 30))
        spinner.style = .spinning
        spinner.startAnimation(nil)
        contentView.addSubview(spinner)
        progressSpinner = spinner

        let label = NSTextField(labelWithString: "Building devcontainer...")
        label.frame = NSRect(x: 60, y: 30, width: 220, height: 20)
        label.font = NSFont.systemFont(ofSize: 13)
        label.isBezeled = false
        label.drawsBackground = false
        label.isEditable = false
        label.isSelectable = false
        contentView.addSubview(label)
        progressLabel = label

        window.contentView = contentView
        window.center()
        window.makeKeyAndOrderFront(nil)

        progressWindow = window
        ZonvieCore.appLog("[devcontainer] Progress dialog shown")
    }

    private func updateProgressLabel(_ text: String) {
        progressLabel?.stringValue = text
    }

    private func hideDevcontainerProgress() {
        DispatchQueue.main.async { [weak self] in
            guard let window = self?.progressWindow else { return }
            window.close()
            self?.progressWindow = nil
            self?.progressLabel = nil
            self?.progressSpinner = nil
            self?.isDevcontainerMode = false
            ZonvieCore.appLog("[devcontainer] Progress dialog closed")
        }
    }

    /// Check if Docker is running by executing `docker info`
    private static func isDockerRunning() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/local/bin/docker")
        process.arguments = ["info"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            // Try with /opt/homebrew/bin/docker (Apple Silicon)
            let process2 = Process()
            process2.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/docker")
            process2.arguments = ["info"]
            process2.standardOutput = FileHandle.nullDevice
            process2.standardError = FileHandle.nullDevice
            do {
                try process2.run()
                process2.waitUntilExit()
                return process2.terminationStatus == 0
            } catch {
                return false
            }
        }
    }

    /// Start Docker Desktop and wait until it's ready
    private static func ensureDockerRunning(isCancelled: () -> Bool, updateLabel: @escaping (String) -> Void) -> Bool {
        if isDockerRunning() {
            ZonvieCore.appLog("[devcontainer] Docker is already running")
            return true
        }

        ZonvieCore.appLog("[devcontainer] Docker not running, starting Docker Desktop...")
        updateLabel("Starting Docker...")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-a", "Docker"]
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            ZonvieCore.appLog("[devcontainer] Failed to start Docker: \(error.localizedDescription)")
            return false
        }

        let maxWaitSeconds = 60
        for i in 0..<maxWaitSeconds {
            Thread.sleep(forTimeInterval: 1.0)
            if isCancelled() { return false }
            if isDockerRunning() {
                ZonvieCore.appLog("[devcontainer] Docker started successfully after \(i+1) seconds")
                return true
            }
            updateLabel("Starting Docker... (\(i+1)s)")
        }

        ZonvieCore.appLog("[devcontainer] Docker failed to start within \(maxWaitSeconds) seconds")
        return false
    }

    private func runDevcontainerUp(workspace: String, configPath: String?, rebuild: Bool, rows: UInt32, cols: UInt32) {
        let homeDir = FileManager.default.homeDirectoryForCurrentUser.path
        let upArgs = ZonvieCore.devcontainerUpArgs(nvimConfigDir: "\(homeDir)/.config/nvim", rebuild: rebuild)

        // Held instead of self, so a closed session is released (on main)
        // while `devcontainer up` still runs.
        let cancelled = startCancelledFlag
        let isCancelled = { cancelled.withLock { $0 } }
        let token = "\(ProcessInfo.processInfo.processIdentifier)_\(instanceId)"

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let dockerReady = ZonvieCore.ensureDockerRunning(isCancelled: isCancelled) { text in
                DispatchQueue.main.async {
                    self?.updateProgressLabel(text)
                }
            }
            if isCancelled() { return }

            if !dockerReady {
                DispatchQueue.main.async { [weak self] in
                    self?.failDevcontainerStart("Docker failed to start.")
                }
                return
            }

            DispatchQueue.main.async { [weak self] in
                self?.updateProgressLabel("Building devcontainer...")
            }

            // Marker files for completion detection
            let tempDir = FileManager.default.temporaryDirectory.path
            let doneFile = "\(tempDir)/devcontainer_done_\(token)"
            let failFile = "\(tempDir)/devcontainer_fail_\(token)"
            // Capture `devcontainer up` output so a failure reason is visible
            // (it used to be discarded to /dev/null, which made failures opaque).
            let upLogFile = "\(tempDir)/devcontainer_up_\(token).log"

            try? FileManager.default.removeItem(atPath: doneFile)
            try? FileManager.default.removeItem(atPath: failFile)
            try? FileManager.default.removeItem(atPath: upLogFile)

            // Use environment variables to pass arguments (avoids shell escaping issues)
            var env = ProcessInfo.processInfo.environment
            env["DC_WORKSPACE"] = workspace
            env["DC_DONE"] = doneFile
            env["DC_FAIL"] = failFile
            env["DC_LOG"] = upLogFile
            if let config = configPath {
                env["DC_CONFIG"] = config
            }

            var shellCmd = "script -q /dev/null sh -c '"
            shellCmd += "devcontainer up --workspace-folder \"$DC_WORKSPACE\""
            if configPath != nil {
                shellCmd += " --config \"$DC_CONFIG\""
            }
            for (i, arg) in upArgs.enumerated() {
                env["DC_ARG\(i)"] = arg
                shellCmd += " \"$DC_ARG\(i)\""
            }
            shellCmd += " && touch \"$DC_DONE\" || touch \"$DC_FAIL\"' > \"$DC_LOG\" 2>&1 &"

            ZonvieCore.appLog("[devcontainer] Running: \(shellCmd)")

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-l", "-c", shellCmd]
            process.environment = env

            do {
                ZonvieCore.appLog("[devcontainer] Starting background process...")
                try process.run()
                process.waitUntilExit()  // This returns immediately since command ends with &
                ZonvieCore.appLog("[devcontainer] Background process launched")
            } catch {
                ZonvieCore.appLog("[devcontainer] Process error: \(error.localizedDescription)")
                DispatchQueue.main.async { [weak self] in
                    self?.failDevcontainerStart(error.localizedDescription)
                }
                return
            }

            ZonvieCore.appLog("[devcontainer] Polling for completion...")
            // A cancelled start keeps polling until `up` (which keeps running)
            // writes its marker, so the marker and log are still removed --
            // for 30 minutes at most: an `up` that was killed never writes one.
            var cancelledPolls = 0
            while true {
                Thread.sleep(forTimeInterval: 1.0)
                let done = FileManager.default.fileExists(atPath: doneFile)
                let failed = !done && FileManager.default.fileExists(atPath: failFile)
                if isCancelled() {
                    cancelledPolls += 1
                    if cancelledPolls > 1800 && !done && !failed {
                        try? FileManager.default.removeItem(atPath: upLogFile)
                        ZonvieCore.appLog("[devcontainer] cancelled start: stopped waiting for up")
                        break
                    }
                }
                if (done || failed) && isCancelled() {
                    try? FileManager.default.removeItem(atPath: doneFile)
                    try? FileManager.default.removeItem(atPath: failFile)
                    try? FileManager.default.removeItem(atPath: upLogFile)
                    ZonvieCore.appLog("[devcontainer] up finished after the start was cancelled")
                    break
                }

                if done {
                    try? FileManager.default.removeItem(atPath: doneFile)
                    try? FileManager.default.removeItem(atPath: upLogFile)
                    ZonvieCore.appLog("[devcontainer] up completed successfully")

                    DispatchQueue.main.async { [weak self] in
                        self?.updateProgressLabel("Connecting to Neovim...")
                        self?.startDevcontainerExec(workspace: workspace, configPath: configPath, rows: rows, cols: cols)
                    }
                    break
                }

                if failed {
                    try? FileManager.default.removeItem(atPath: failFile)

                    // Surface the failure reason (up output was captured to
                    // upLogFile) into the app log, and show the tail to the user.
                    let fullLog = (try? String(contentsOfFile: upLogFile, encoding: .utf8)) ?? ""
                    try? FileManager.default.removeItem(atPath: upLogFile)
                    let tail = fullLog.split(separator: "\n").suffix(20).joined(separator: "\n")
                    ZonvieCore.appLog("[devcontainer] up failed. Output tail:\n\(tail)")

                    DispatchQueue.main.async { [weak self] in
                        self?.failDevcontainerStart(tail.isEmpty
                            ? "`devcontainer up` failed. See the log for details."
                            : String(tail.suffix(800)))
                    }
                    break
                }
            }
        }
    }

    /// No nvim ever started in this window: say why, then end the session
    /// as any failed start does.
    private func failDevcontainerStart(_ detail: String) {
        guard !startCancelled else { return }
        hideDevcontainerProgress()
        let alert = NSAlert()
        alert.messageText = "Devcontainer failed to start"
        alert.informativeText = detail
        alert.alertStyle = .critical
        alert.addButton(withTitle: "Close")
        alert.runModal()
        endFailedStart()
    }

    private func startDevcontainerExec(workspace: String, configPath: String?, rows: UInt32, cols: UInt32) {
        guard let core = core, !startCancelled else { return }

        var cmd = [CChar](repeating: 0, count: 4096)
        let ws = Array(workspace.utf8)
        let cfg = configPath.map { Array($0.utf8) }
        ws.withUnsafeBufferPointer { wsBuf in
            if let cfg {
                cfg.withUnsafeBufferPointer { cfgBuf in
                    _ = zonvie_core_devcontainer_exec_cmd(&cmd, cmd.count, wsBuf.baseAddress, ws.count, cfgBuf.baseAddress, cfg.count)
                }
            } else {
                _ = zonvie_core_devcontainer_exec_cmd(&cmd, cmd.count, wsBuf.baseAddress, ws.count, nil, 0)
            }
        }

        ZonvieCore.appLog("[devcontainer] Starting exec: \(String(cString: cmd))")

        applyCoreStartOptions()
        let rc = zonvie_core_start(core, cmd, rows, cols)
        didStart = rc == 0
        if rc != 0 {
            failDevcontainerStart("Neovim could not be started (rc=\(rc)).")
            return
        }
        // NOTE: zonvie_core_notify_layout_ready() is intentionally NOT called
        // here. The rows/cols passed in from ViewController are placeholders
        // (1×1) — calling notify with them would race with the legitimate
        // notify from MetalTerminalView.maybeResizeCoreGrid() and, if it
        // arrives first, latch ui_attach_ready to (1, 1) forever (the core
        // call is idempotent: first writer wins). Trust the
        // MetalTerminalView path to deliver the actual rows/cols computed
        // from the post-layout drawable size, exactly like the native path.

        // Note: Progress dialog will be closed by neovimReadyNotification observer
        // Don't close it here - nvim may not be ready yet
    }

    /// The options every session start gives the core before its run thread
    /// starts (connect, spawn and devcontainer alike; the devcontainer start
    /// used to skip them all).
    private func applyCoreStartOptions() {
        guard let core else { return }
        // Unconditionally true, independently of `config.window.blur` (which
        // drives only the renderer's own pipelines and alphas): the core gates
        // its default-background run on `main_has_layers and blur_enabled`
        // (flush.zig), so this is what stops grid 1 emitting a full-width
        // background under every layer. The renderer compensates by banding a
        // dirty root row before drawing it and dirtying the layer rows that
        // band crosses.
        setBlurEnabled(true)
        setInheritCwd(noforkMode)
        // The bar needs the longest shown line measured; the sideways ease
        // alone needs only the shift, which costs Neovim nothing per key.
        let hscrollReport = ZonvieConfig.shared.scrollbar.horizontal
            ? ZONVIE_HSCROLL_REPORT_VIEW
            : ZonvieConfig.shared.scroll.animation ? ZONVIE_HSCROLL_REPORT_SHIFT : ZONVIE_HSCROLL_REPORT_OFF
        zonvie_core_set_horizontal_scroll_report(core, hscrollReport)
        // The run thread logs from its first instruction, so its logger
        // must already be in its final state.
        applyCoreLogOptions()
        // [performance] sizes and option_as_meta: zonvie_core_load_config.
    }

    /// Core logging follows the app's. The tier filters apply core-side,
    /// before formatting: a line the sink would drop is then never formatted,
    /// crossed over on_log and copied into Swift strings.
    private func applyCoreLogOptions() {
        guard let core else { return }
        zonvie_core_set_log_enabled(core, ZonvieCore.appLogEnabled ? 1 : 0)
        zonvie_core_set_log_perf_only(core, ZonvieCore.appLogPerfOnly ? 1 : 0)
        zonvie_core_set_log_scroll_only(core, ZonvieCore.appLogScrollOnly ? 1 : 0)
        zonvie_core_set_log_verbose(core, ZonvieCore.appLogVerbose ? 1 : 0)
    }

    func sendInput(_ s: String) {
        guard let core else {
            ZonvieCore.appLog("[sendInput] core is nil")
            return
        }
        if ZonvieCore.appLogEnabled {
            let traceSentNs: Int64 = zonvie_core_perf_now_ns()
            inputTraceLock.lock()
            let traceSeq = inputTraceSeq &+ 1
            inputTraceLock.unlock()
            // Non-blocking: this trace exists to measure input latency and
            // must not itself add to it. Commit the new seq (and log the
            // frontend stage line) only when the core accepted the sample;
            // otherwise the core keeps reporting the previous seq and the
            // downstream stage lines would pair with the wrong keypress.
            if zonvie_core_try_note_input_trace(core, traceSeq, traceSentNs) {
                inputTraceLock.lock()
                inputTraceSeq = traceSeq
                inputTraceSentNs = traceSentNs
                inputTraceLastDrawLoggedSeq = 0
                inputTraceLastFlushEndLoggedSeq = 0
                inputTraceLastDrawStartLoggedSeq = 0
                inputTraceLastRequestRedrawLoggedSeq = 0
                inputTraceLock.unlock()
                ZonvieCore.appLogPerf("[perf_input] seq=\(traceSeq) stage=input_send_frontend sent_ns=\(traceSentNs)")
            }
        }
        let data = s.data(using: .utf8) ?? Data()
        ZonvieCore.appLog("[sendInput] sending \"\(s)\" (\(data.count) bytes)")
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else {
                ZonvieCore.appLog("[sendInput] failed to get base address")
                return
            }
            zonvie_core_send_input(core, base, data.count)
        }
    }

    func currentInputTraceSnapshot() -> (seq: UInt64, sentNs: Int64, lastDrawLoggedSeq: UInt64, lastFlushEndLoggedSeq: UInt64, lastDrawStartLoggedSeq: UInt64, lastRequestRedrawLoggedSeq: UInt64) {
        inputTraceLock.lock()
        defer { inputTraceLock.unlock() }
        return (inputTraceSeq, inputTraceSentNs, inputTraceLastDrawLoggedSeq, inputTraceLastFlushEndLoggedSeq, inputTraceLastDrawStartLoggedSeq, inputTraceLastRequestRedrawLoggedSeq)
    }

    func markInputTraceDrawLogged(seq: UInt64) {
        inputTraceLock.lock()
        defer { inputTraceLock.unlock() }
        if inputTraceSeq == seq {
            inputTraceLastDrawLoggedSeq = seq
        }
    }

    func markInputTraceFlushEndLogged(seq: UInt64) {
        inputTraceLock.lock()
        defer { inputTraceLock.unlock() }
        if inputTraceSeq == seq {
            inputTraceLastFlushEndLoggedSeq = seq
        }
    }

    func markInputTraceDrawStartLogged(seq: UInt64) {
        inputTraceLock.lock()
        defer { inputTraceLock.unlock() }
        if inputTraceSeq == seq {
            inputTraceLastDrawStartLoggedSeq = seq
        }
    }

    func markInputTraceRequestRedrawLogged(seq: UInt64) {
        inputTraceLock.lock()
        defer { inputTraceLock.unlock() }
        if inputTraceSeq == seq {
            inputTraceLastRequestRedrawLoggedSeq = seq
        }
    }

    /// Set a global Neovim option (via nvim_set_option_value). Used to write
    /// the font chosen in the picker back to `guifont`.
    func setOptionValue(_ name: String, _ value: String) {
        guard let core else {
            ZonvieCore.appLog("[setOptionValue] core is nil")
            return
        }
        let nameData = name.data(using: .utf8) ?? Data()
        let valueData = value.data(using: .utf8) ?? Data()
        nameData.withUnsafeBytes { nraw in
            valueData.withUnsafeBytes { vraw in
                guard let nbase = nraw.bindMemory(to: UInt8.self).baseAddress,
                      let vbase = vraw.bindMemory(to: UInt8.self).baseAddress else { return }
                zonvie_core_set_option_value(core, nbase, nameData.count, vbase, valueData.count)
            }
        }
    }

    /// Open the native font panel in response to `:set guifont=*`. Seeds the
    /// selection with the font currently rendered. Must run on the main thread.
    private func openFontPicker() {
        let current: NSFont
        if let atlas = sharedAtlas {
            current = NSFont(name: atlas.currentFontName, size: atlas.currentPointSize)
                ?? NSFont.userFixedPitchFont(ofSize: atlas.currentPointSize)
                ?? NSFont.systemFont(ofSize: atlas.currentPointSize)
        } else {
            current = NSFont.userFixedPitchFont(ofSize: 14) ?? NSFont.systemFont(ofSize: 14)
        }
        if fontPicker == nil { fontPicker = FontPickerController(core: self) }
        fontPicker?.show(currentFont: current)
    }

    /// Rewrite nvim's `guifont` to the font currently rendered, so it is never
    /// left as the literal "*". Without this, a `:set guifont=*` that doesn't
    /// change the value (because guifont is already "*") sends no option_set,
    /// so the picker can never be re-triggered, and `:set guifont?` shows "*".
    /// Called whenever "*" is observed (picker request); picking a font later
    /// overwrites this value.
    private func resetGuifontToCurrent() {
        guard let atlas = sharedAtlas else { return }
        let name = atlas.currentFontName
        guard !name.isEmpty else { return }
        let size = Int(atlas.currentPointSize.rounded())
        setOptionValue("guifont", "\(name):h\(size)")
    }

    /// Set guifont to a font the user explicitly chose in the panel. Marks the
    /// selection pending so the resulting guifont broadcast overrides config
    /// precedence, then writes it back to nvim (so it applies and `:set
    /// guifont?` reflects it).
    func setGuifontFromPicker(name: String, pointSize: Int) {
        pendingGuiFontLock.lock()
        fontPickerSelectionPending = true
        pendingGuiFontLock.unlock()
        setOptionValue("guifont", "\(name):h\(pointSize)")
    }

    /// Open files with `:drop` (one command for all) or one `:tab drop` per
    /// file. Paths go unescaped; the server escapes each with fnameescape.
    func dropPaths(_ paths: [String], tabPerFile: Bool) {
        guard let core, !paths.isEmpty else { return }
        let cstrs = paths.map { strdup($0) }
        defer { cstrs.forEach { free($0) } }
        let ptrs: [UnsafePointer<UInt8>?] = cstrs.map { $0.map { UnsafeRawPointer($0).assumingMemoryBound(to: UInt8.self) } }
        let lens = cstrs.map { $0.map { strlen($0) } ?? 0 }
        ptrs.withUnsafeBufferPointer { p in
            lens.withUnsafeBufferPointer { l in
                zonvie_core_drop_paths(core, p.baseAddress, l.baseAddress, paths.count, tabPerFile ? 1 : 0)
            }
        }
        ZonvieCore.appLog("[dropPaths] count=\(paths.count) tabPerFile=\(tabPerFile)")
    }

    /// Move a dragged tab (the core's command, shared with Windows).
    func moveTab(from fromIndex: Int, toDropIndex dropIndex: Int, tabCount: Int) {
        guard let core, fromIndex >= 0, dropIndex >= 0 else { return }
        _ = zonvie_core_tab_move(core, UInt32(fromIndex), UInt32(dropIndex), UInt32(tabCount))
    }

    /// Open tab `index`'s only window externally (the core's command).
    func externalizeTab(index: Int) {
        guard let core, index >= 0 else { return }
        zonvie_core_externalize_tab(core, UInt32(index))
    }

    func sendCommand(_ cmd: String) {
        guard let core else {
            ZonvieCore.appLog("[sendCommand] core is nil")
            return
        }
        let data = cmd.data(using: .utf8) ?? Data()
        ZonvieCore.appLog("[sendCommand] sending \"\(cmd)\" (\(data.count) bytes)")
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else {
                ZonvieCore.appLog("[sendCommand] failed to get base address")
                return
            }
            zonvie_core_send_command(core, base, data.count)
        }
    }

    /// Set/update IME preedit (composition) text.
    /// `attributed` is the IME's marked text (carrying clause-segment info);
    /// `selectedRange` is the IME selection in UTF-16 units. The converting
    /// (target) clause is resolved and converted to UTF-8 byte offsets so the
    /// core can highlight it distinctly.
    /// Returns true if the core placed the preedit as an inline extmark (the
    /// caller should hide its overlay), false if the caller should display the
    /// preedit via its own overlay.
    func setPreedit(_ attributed: NSAttributedString, selectedRange: NSRange) -> Bool {
        guard let core else { return false }
        let text = attributed.string
        let nsstr = text as NSString
        let total = nsstr.length
        // Resolve the converting clause, then convert it to UTF-8 byte offsets.
        let target = ZonvieCore.targetClauseRange(attributed, selectedRange: selectedRange)
        var targetStart = 0
        var targetEnd = 0
        if target.length > 0 {
            let loc = min(max(0, target.location), total)
            let len = min(target.length, total - loc)
            targetStart = nsstr.substring(to: loc).utf8.count
            targetEnd = targetStart + nsstr.substring(with: NSRange(location: loc, length: len)).utf8.count
        }
        let data = text.data(using: .utf8) ?? Data()
        return data.withUnsafeBytes { raw -> Bool in
            let base = raw.bindMemory(to: UInt8.self).baseAddress
            return zonvie_core_set_preedit(core, base, data.count, targetStart, targetEnd) != 0
        }
    }

    /// Resolve the converting (target) clause range, matching the overlay's
    /// thick-underline logic: the marked clause segment containing the IME
    /// selection, falling back to the selected range itself. Returns an empty
    /// range when there is no distinct target clause.
    private static func targetClauseRange(_ attributed: NSAttributedString, selectedRange: NSRange) -> NSRange {
        let fullRange = NSRange(location: 0, length: attributed.length)
        guard fullRange.length > 0 else { return NSRange(location: 0, length: 0) }
        var clauseRanges: [NSRange] = []
        attributed.enumerateAttribute(.markedClauseSegment, in: fullRange, options: []) { value, range, _ in
            if value != nil { clauseRanges.append(range) }
        }
        if !clauseRanges.isEmpty, selectedRange.location != NSNotFound {
            for clause in clauseRanges {
                if clause.location <= selectedRange.location &&
                    selectedRange.location < clause.location + clause.length {
                    return clause
                }
            }
        }
        if selectedRange.location != NSNotFound && selectedRange.length > 0 {
            return selectedRange
        }
        return NSRange(location: 0, length: 0)
    }

    /// Clear any inline preedit extmark (called on IME commit or cancel).
    func clearPreedit() {
        guard let core else { return }
        zonvie_core_clear_preedit(core)
    }

    /// Request graceful quit (called by frontend on window close button).
    /// Checks for unsaved buffers and calls on_quit_requested callback with result.
    /// Includes a timeout to handle unresponsive Neovim.
    func requestQuit() {
        guard let core else {
            ZonvieCore.appLog("[requestQuit] core is nil")
            return
        }
        // A repeated close while a request is pending must not push the
        // timeout back (Windows ignores it too).
        if let pending = quitTimeoutWorkItem, !pending.isCancelled, !quitTimeoutFired {
            ZonvieCore.appLog("[requestQuit] already pending")
            return
        }

        quitTimeoutFired = false

        let timeoutWork = DispatchWorkItem { [weak self] in
            ZonvieCore.appLog("[requestQuit] timeout - Neovim not responding")
            self?.quitTimeoutFired = true
            self?.showNotRespondingDialog()
        }
        quitTimeoutWorkItem = timeoutWork
        DispatchQueue.main.asyncAfter(
            deadline: .now() + ZonvieCore.quitTimeoutSeconds,
            execute: timeoutWork
        )

        ZonvieCore.appLog("[requestQuit] requesting quit (timeout=\(ZonvieCore.quitTimeoutSeconds)s)")
        zonvie_core_request_quit(core)
    }

    /// Confirm quit after user dialog.
    /// force: if true, use :qa! (discard changes), otherwise :qa
    func confirmQuit(force: Bool) {
        guard let core else {
            ZonvieCore.appLog("[confirmQuit] core is nil")
            return
        }
        ZonvieCore.appLog("[confirmQuit] confirming quit (force=\(force))")
        zonvie_core_quit_confirmed(core, force ? 1 : 0)
    }

    /// Called from on_quit_requested callback when quit is requested.
    private func onQuitRequested(hasUnsaved: Bool) {
        ZonvieCore.appLog("[onQuitRequested] hasUnsaved=\(hasUnsaved)")

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }

            // Ignore delayed response if timeout already fired and user chose to wait
            if self.quitTimeoutFired {
                ZonvieCore.appLog("[onQuitRequested] ignoring - timeout already fired")
                return
            }

            self.quitTimeoutWorkItem?.cancel()
            self.quitTimeoutWorkItem = nil

            if hasUnsaved {
                self.showUnsavedDialog()
            } else {
                self.confirmQuit(force: false)
            }
        }
    }

    /// Show native dialog for unsaved buffers confirmation.
    private func showUnsavedDialog() {
        let alert = NSAlert()
        alert.messageText = "Unsaved Changes"
        alert.informativeText = "You have unsaved changes. Do you want to discard them and quit?"
        alert.alertStyle = .warning
        let discard = alert.addButton(withTitle: "Discard and Quit")
        alert.addButton(withTitle: "Cancel")
        // Return must not discard (Windows defaults to Cancel); discarding
        // needs a click. "Cancel" keeps NSAlert's Escape equivalent.
        discard.keyEquivalent = ""
        discard.hasDestructiveAction = true

        presentQuitAlert(alert) { [weak self] in self?.confirmQuit(force: true) }
        // Cancel -> do nothing
    }

    /// Cmd+Q asks every session at once, so each alert is a sheet on its own
    /// session's window and names the session when there are several.
    private func presentQuitAlert(_ alert: NSAlert, onFirstButton: @escaping () -> Void) {
        let win = terminalView?.window
        let sessions = SessionManager.shared.sessions
        if sessions.count > 1, let win, let name = sessions.first(where: { $0.window === win })?.name {
            alert.messageText += " (\(name))"
        }
        guard let win, win.isVisible else {
            if alert.runModal() == .alertFirstButtonReturn { onFirstButton() }
            return
        }
        win.makeKeyAndOrderFront(nil)
        if let sheet = win.attachedSheet {
            // An earlier quit alert is stale once a new answer arrives (a
            // "Not Responding" nvim that then replied); another sheet cannot
            // be stacked on, so the question is asked app-modally.
            guard sheet === quitAlertSheet else {
                if alert.runModal() == .alertFirstButtonReturn { onFirstButton() }
                return
            }
            win.endSheet(sheet, returnCode: .cancel)
        }
        quitAlertSheet = alert.window
        alert.beginSheetModal(for: win) { response in
            if response == .alertFirstButtonReturn { onFirstButton() }
        }
    }

    private weak var quitAlertSheet: NSWindow?

    /// Show dialog when Neovim is not responding to quit request.
    private func showNotRespondingDialog() {
        let alert = NSAlert()
        alert.messageText = "Neovim Not Responding"
        alert.informativeText = "Neovim is not responding. Do you want to force quit?"
        alert.alertStyle = .critical
        alert.addButton(withTitle: "Force Quit")
        alert.addButton(withTitle: "Wait")

        presentQuitAlert(alert) { [weak self] in
            ZonvieCore.appLog("[showNotRespondingDialog] user chose Force Quit")
            self?.endSession()
        }
        // Wait -> do nothing, user can try closing again later
    }

    /// Ends this session without asking nvim: the app for the last session,
    /// else only its window.
    func endSession() {
        if SessionManager.shared.sessions.count <= 1 {
            AppDelegate.terminateApp()
        } else if let win = terminalView?.window {
            // No stop() here: it frees the grid while this window's timers
            // and queued callbacks can still reach it. Closing releases the
            // ViewController, and deinit stops and destroys the core.
            closeSessionWindow(win)
        }
    }

    /// Ends a session whose nvim never started: only its window, or for the
    /// last session exit(1), so a caller scripting around zonvie sees the
    /// failure (NSApp.terminate would exit 0).
    func endFailedStart() {
        if SessionManager.shared.sessions.count > 1 {
            endSession()
        } else {
            // Same last-session exit onExitFromNvim uses: the window frame
            // and UserDefaults must not be lost just because nvim never
            // started (--dialog, a devcontainer or SSH start failure).
            ZonvieCore.exitCode = 1
            stopAppAsLastSession()
        }
    }

    /// The drop point for the next external window created via
    /// nvim_win_set_config(external=true), from tab externalization. Good for
    /// 500 ms, so a failed externalization leaves no stale point.
    func setPendingExternalWindowPosition(_ position: NSPoint) {
        ZonvieCore.appLog("[external_window] setPendingExternalWindowPosition: \(position)")
        zonvie_placement_set_pending(&externalPlacement, position.x, position.y, ZonvieCore.monotonicMs())
    }


    /// `user@host[:port]` split by the core's rule.
    static func sshTarget(_ value: String) -> (host: String, port: Int?) {
        var hostLen: Int = 0
        var port: Int32 = -1
        let bytes = Array(value.utf8)
        bytes.withUnsafeBufferPointer { buf in
            zonvie_core_parse_ssh_target(buf.baseAddress, bytes.count, &hostLen, &port)
        }
        return (String(decoding: bytes[0..<hostLen], as: UTF8.self), port < 0 ? nil : Int(port))
    }

    /// Whether the bare flag at args[idx] takes args[idx + 1] as its value.
    static func cliNextIsValue(_ args: [String], after idx: Int) -> Bool {
        guard idx + 1 < args.count else { return false }
        return args[idx + 1].withCString { zonvie_core_cli_next_is_value($0, strlen($0)) }
    }

    /// The `devcontainer up` arguments after the workspace and config paths,
    /// one shell word each.
    static func devcontainerUpArgs(nvimConfigDir: String, rebuild: Bool) -> [String] {
        var out = [UInt8](repeating: 0, count: 2048)
        let n = nvimConfigDir.withCString { dir in
            out.withUnsafeMutableBufferPointer {
                zonvie_core_devcontainer_up_args($0.baseAddress, $0.count, dir, strlen(dir), rebuild)
            }
        }
        return out[0..<n].split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }

    /// `path` escaped for insertion into the command line, as fnameescape()
    /// would escape it for a `:e` argument.
    static func escapePathForCmdline(_ path: String) -> String {
        var bytes = Array(path.utf8)
        var out = [UInt8](repeating: 0, count: bytes.count * 2 + 1)
        let n = bytes.withUnsafeMutableBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                zonvie_core_escape_path_for_cmdline(src.baseAddress, src.count, false, dst.baseAddress, dst.count)
            }
        }
        return String(decoding: out[0..<n], as: UTF8.self)
    }

    func sendKeyEvent(
        keyCode: UInt32,
        mods: UInt32,
        characters: String?,
        charactersIgnoringModifiers: String?
    ) {
        guard let core else { return }

        // The pointers are valid only inside the closure: the Data stays alive
        // across the C call.
        func withBytes(_ d: Data?, _ body: (UnsafePointer<UInt8>?, Int32) -> Void) {
            guard let d else { return body(nil, 0) }
            d.withUnsafeBytes { body($0.bindMemory(to: UInt8.self).baseAddress, Int32(d.count)) }
        }
        withBytes(characters?.data(using: .utf8)) { cBase, cLen in
            withBytes(charactersIgnoringModifiers?.data(using: .utf8)) { iBase, iLen in
                zonvie_core_send_key_event(core, keyCode, mods, cBase, cLen, iBase, iLen)
            }
        }
    }

    func resize(rows: UInt32, cols: UInt32) {
        guard let core else { return }
        zonvie_core_resize(core, rows, cols)
    }

    /// The font a grid is drawn in when it is not the global one.
    func gridCellPx(_ gridId: Int64) -> GridFontPx? {
        sharedResources?.gridFont(gridId)
    }

    /// on_font_slot_load: the first available candidate of `payload` (the
    /// guifont list format; empty = the global font), sizes defaulting to the
    /// global font's. Core thread; loads synchronously.
    fileprivate func loadFontSlot(fontId: UInt32, payload: String, scale: CGFloat) -> (cellWidthPx: UInt32, cellHeightPx: UInt32)? {
        guard let shared = sharedResources else { return nil }
        var face: (name: String, pointSize: CGFloat, features: String)? = nil
        if !payload.isEmpty {
            let defaultSize = Double(shared.atlas.currentPointSize)
            for line in payload.split(separator: "\n", omittingEmptySubsequences: true) {
                guard let parsed = Self.parseFontCandidate(String(line), defaultSize: defaultSize, sizeExplicit: false) else { continue }
                // CTFontCreateWithName substitutes a missing family silently.
                if Self.isFontAvailable(parsed.name) {
                    face = (parsed.name, CGFloat(parsed.size), parsed.features)
                    break
                }
            }
            guard face != nil else {
                Self.appLog("[font_slot] font_id=\(fontId) no available font in '\(payload)'")
                return nil
            }
        }
        return shared.atlas.loadSlot(fontId: fontId, face: face, scale: scale, lineSpacePx: shared.lineSpacePx)
    }

    /// Request resize of a specific grid (for external windows).
    func tryResizeGrid(gridId: Int64, rows: UInt32, cols: UInt32) {
        guard let core else { return }
        zonvie_core_try_resize_grid(core, gridId, rows, cols)
    }

    func externalResizeOutstanding(gridId: Int64, rows: UInt32, cols: UInt32) -> Bool {
        guard let core else { return false }
        return zonvie_core_external_resize_outstanding(core, gridId, rows, cols) != 0
    }

    /// Split islands on with `metrics` (device px), or off with nil.
    func setSplitIslands(_ metrics: zonvie_split_islands_metrics?) {
        guard let core else { return }
        if var m = metrics {
            zonvie_core_set_split_islands(core, &m)
        } else {
            zonvie_core_set_split_islands(core, nil)
        }
    }

    func updateLayoutPx(drawableW: UInt32, drawableH: UInt32, cellW: UInt32, cellH: UInt32) {
        guard let core else { return }
        zonvie_core_update_layout_px(core, drawableW, drawableH, cellW, cellH)
    }

    /// Non-blocking version of updateLayoutPx. Returns false ("busy") if
    /// grid_mu could not be acquired (core thread mid-flush) -- the caller
    /// must retry shortly rather than treat this as a no-op, since a resize
    /// is a write that must not be dropped.
    ///
    /// `screenCols` is applied inside the same lock acquisition; pass 0 to
    /// keep the drawable-width-derived value. Calling
    /// zonvie_core_set_screen_cols after this would take grid_mu a second time
    /// and block, defeating the purpose.
    func tryUpdateLayoutPx(
        drawableW: UInt32,
        drawableH: UInt32,
        cellW: UInt32,
        cellH: UInt32,
        screenCols: UInt32,
        cmdlineDefaultCols: UInt32
    ) -> Bool {
        guard let core else { return true }
        return zonvie_core_try_update_layout_px(
            core, drawableW, drawableH, cellW, cellH, screenCols, cmdlineDefaultCols
        )
    }

    /// Tell the core which shader inputs to build: per-flush cell-age stamp lists
    /// for a shader that reads the edit inputs, and cell-text rows for one that
    /// reads iCellText. Driven by the loaded shader set, so the default path
    /// costs nothing and an iCellAge-only shader never pays for cell text.
    /// Ghostty colour uniforms from the core's seqlocked snapshot; any thread.
    func fillShaderColors(_ u: inout zonvie_shader_uniforms) {
        guard let core else { return }
        zonvie_shader_fill_colors(core, &u)
    }

    /// Main thread, after SharedRenderResources repointed the active chain.
    /// Every surface drops its iPrevFrame history and draws again. When "no
    /// chain" and "a chain" traded places, the decorated surfaces redo what
    /// depends on that (prepareExternalVertexArray, updateDecoratedBackground):
    /// their margin now, their cells by a resend of those surfaces only.
    func activeShaderChainChanged(presenceChanged: Bool) {
        terminalView?.renderer?.activeShaderChainChanged()
        externalGridViewsLock.lock()
        let views = externalGridViews
        externalGridViewsLock.unlock()
        var decorated: [Int64] = []
        for (gridId, gridView) in views {
            gridView.activeShaderChainChanged()
            let kind = classifyExternalGridKind(gridId)
            guard presenceChanged, kind != .normal,
                  let context = makeDecoratedGridContext(gridId: gridId) else { continue }
            let theme = decoratedThemeColors(kind: kind)
            let blendAlpha = kind == .popupmenu ? (self.popupmenuBgColor?.alphaComponent ?? 1.0) : 1.0
            updateDecoratedBackground(context: context, gridView: gridView, themeBg: theme.bg, bgColor: nil, blendAlpha: blendAlpha)
            decorated.append(gridId)
        }
        requestRedraw()
        guard !decorated.isEmpty else { return }
        // One main-queue turn later, as the external-window path does: the
        // resend takes grid_mu, which a caller up this stack may hold.
        DispatchQueue.main.async { [weak self] in
            guard let self, let corePtr = self.core else { return }
            for gridId in decorated { zonvie_core_force_resend_surface(corePtr, gridId) }
            self.scheduleFlushRetry()
        }
    }

    /// Main thread, after the core was told new config-chain input flags.
    /// The core resends every row's inputs at its next flush; one is driven
    /// so a newly enabled input fills now, not at the next change on
    /// screen. One main-queue turn later for the same reason as
    /// activeShaderChainChanged's resend. An input a defined chain turns on
    /// needs none of this: the core fills it itself.
    func shaderConfigInputsChanged() {
        DispatchQueue.main.async { [weak self] in
            self?.scheduleFlushRetry()
        }
    }

    /// Main thread, after the windows that have a shader chain, or a chain
    /// one of them draws with, changed. Every surface draws again, and one
    /// flush is driven: the core flags the layers at its next flush, and with
    /// nothing changing on screen Neovim sends none. No resend is forced; the
    /// core resends a surface's cell text itself when its band set changes.
    /// One main-queue turn later for the same reason as shaderConfigInputsChanged.
    func windowShaderChainsChanged() {
        requestRedraw()
        externalGridViewsLock.lock()
        let views = externalGridViews
        externalGridViewsLock.unlock()
        for (_, gridView) in views { gridView.requestRedraw() }
        DispatchQueue.main.async { [weak self] in
            self?.scheduleFlushRetry()
        }
    }

    /// Neovim changed the main grid size itself (`:set columns=` / `:set lines=`).
    /// Resize the main window so the grid area (the view less its grid
    /// insets, what zonvie_core_update_layout_px is given) becomes the one
    /// that holds rows x cols: whole cells, or under split islands the
    /// layout's own size for that grid, its margins, paddings and gaps
    /// included, with an axis whose count did not change left at its pixels
    /// (SplitCards.resizePx). The layout update the resize sends then
    /// fits the same rows x cols, so repeating the command changes nothing.
    /// Runs on the core thread with grid_mu held, so the window work is
    /// dispatched to the main thread.
    private func onMainGridSize(rows: UInt32, cols: UInt32) {
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  let view = self.terminalView,
                  let renderer = view.renderer,
                  let window = view.window else { return }
            let scale = window.backingScaleFactor
            guard scale > 0 else { return }

            let cell = renderer.coreCellPx
            let split = view.splitIslandsEnabled ? renderer.committedSplitCardsSnapshot() : nil
            let areaPx = view.currentDrawableSize
            let wantPx = split?.resizePx(
                wPx: Int32(clamping: Int(areaPx.width)), hPx: Int32(clamping: Int(areaPx.height)), rows: rows, cols: cols
            ).map { CGSize(width: CGFloat($0.w), height: CGFloat($0.h)) }
                ?? CGSize(width: CGFloat(cols) * CGFloat(cell.w), height: CGFloat(rows) * CGFloat(cell.h))
            // Whole points, rounded up: a size a pixel short of the wanted
            // one would fit a column or a row less.
            let dw = (wantPx.width / scale).rounded(.up) - (areaPx.width / scale).rounded(.up)
            let dh = (wantPx.height / scale).rounded(.up) - (areaPx.height / scale).rounded(.up)
            if abs(dw) < 0.5 && abs(dh) < 0.5 { return }

            // Apply the terminal-area delta to the window frame so tab bar /
            // sidebar chrome keeps its size. The top-left corner stays fixed.
            var frame = window.frame
            frame.origin.y -= dh
            frame.size.width += dw
            frame.size.height += dh
            window.setFrame(frame, display: true)

            ZonvieCore.appLog("[main_grid_size] rows=\(rows) cols=\(cols) delta=(\(dw),\(dh))")
        }
    }

    // MARK: - Smooth Scrolling Support

    /// Grid info for hit-testing (Swift-friendly wrapper)
    struct GridInfo {
        var gridId: Int64
        var zindex: Int64
        var startRow: Int32
        var startCol: Int32
        var rows: Int32
        var cols: Int32
        // Viewport margins (rows/cols NOT part of scrollable area)
        var marginTop: Int32
        var marginBottom: Int32
        var marginLeft: Int32
        var marginRight: Int32
        // Total buffer line count (from win_viewport), 0 if unknown. Used to
        // decide logical scrollability without a blocking viewport query.
        var lineCount: Int64
        // For float sub-grids, the grid this float is anchored to (1 = editor).
        var anchorGrid: Int64
        // True if this float has been repositioned since creation (tracks the
        // buffer on scroll). A fixed float stays false and must not pixel-shift.
        var followsScroll: Bool
        // True if this is an external (separate top-level) window grid; excluded
        // from main-window hit-testing.
        var isExternal: Bool
        // Which surface COMPOSITES this grid: 1 for the main window, an
        // external window's own grid id for anything it draws. `isExternal`
        // answers "is this a window of its own", which is a different question
        // and the one nine defects on this branch asked by mistake.
        var placedBySurface: Int64
    }

    private static func gridInfo(from grid: zonvie_grid_info) -> GridInfo {
        GridInfo(
            gridId: grid.grid_id,
            zindex: grid.zindex,
            startRow: grid.start_row,
            startCol: grid.start_col,
            rows: grid.rows,
            cols: grid.cols,
            marginTop: grid.margin_top,
            marginBottom: grid.margin_bottom,
            marginLeft: grid.margin_left,
            marginRight: grid.margin_right,
            lineCount: grid.line_count,
            anchorGrid: grid.anchor_grid,
            followsScroll: grid.follows_scroll != 0,
            isExternal: grid.is_external != 0,
            placedBySurface: grid.placed_by_surface
        )
    }

    /// The same snapshot as `cachedVisibleGrids`, unconverted, for the core's
    /// pointer resolver.
    private var cachedVisibleGridsRaw: [zonvie_grid_info] = []

    /// Whether the last `getVisibleGridsCached()` read the core's grids. False:
    /// the core was busy, and a grid that has just opened may be missing.
    private(set) var visibleGridsAreCurrent = true

    /// Cached visible grids for non-blocking UI queries (main thread only).
    /// Pre-reserved to 16 elements to avoid reallocation in steady state.
    private var cachedVisibleGrids: [GridInfo] = {
        var arr = [GridInfo]()
        arr.reserveCapacity(16)
        return arr
    }()

    /// Persistent C query storage. It grows only when the number of visible
    /// grids reaches a new high-water mark and is reused by later snapshots.
    private var visibleGridQueryBuffer = [zonvie_grid_info](
        repeating: zonvie_grid_info(),
        count: 16
    )

    /// Visible grids for hit-testing (highest zindex wins), without blocking.
    /// Attempts tryLock on grid_mu; on success updates cache in-place.
    /// On failure returns previously cached data to avoid blocking the UI thread.
    /// Allocation-free in steady state (after query/cache high-water marks).
    func getVisibleGridsCached() -> [GridInfo] {
        visibleGridsAreCurrent = true
        guard let core else { return cachedVisibleGrids }
        visibleGridsAreCurrent = false

        // Bound this UI-thread query to two try-lock snapshots. If the grid
        // set keeps growing between them, retain the enlarged query storage
        // for next frame and keep serving the previous complete cache.
        for attempt in 0..<2 {
            var totalCount = 0
            let result = visibleGridQueryBuffer.withUnsafeMutableBufferPointer { buffer in
                zonvie_core_try_get_visible_grids_complete(
                    core,
                    buffer.baseAddress,
                    buffer.count,
                    &totalCount
                )
            }
            guard result >= 0 else { return cachedVisibleGrids }

            if totalCount > visibleGridQueryBuffer.count {
                let newCount = max(totalCount, visibleGridQueryBuffer.count * 2)
                visibleGridQueryBuffer.reserveCapacity(newCount)
                visibleGridQueryBuffer.append(
                    contentsOf: repeatElement(
                        zonvie_grid_info(),
                        count: newCount - visibleGridQueryBuffer.count
                    )
                )
                if attempt == 0 { continue }
                return cachedVisibleGrids
            }

            let count = Int(result)
            // Never publish a partial snapshot. The count and total are from
            // the same grid_mu critical section, so equality means it fit.
            guard count == totalCount else { return cachedVisibleGrids }

            cachedVisibleGrids.reserveCapacity(count)
            while cachedVisibleGrids.count > count { cachedVisibleGrids.removeLast() }
            for i in 0..<count {
                let info = Self.gridInfo(from: visibleGridQueryBuffer[i])
                if i < cachedVisibleGrids.count {
                    cachedVisibleGrids[i] = info
                } else {
                    cachedVisibleGrids.append(info)
                }
                // The raw structs too: the core's pointer resolver reads them
                // directly, and a Swift mirror would have to carry every field
                // the rule reads — which is how the rule came to be written out
                // twice in the first place.
                if i < cachedVisibleGridsRaw.count {
                    cachedVisibleGridsRaw[i] = visibleGridQueryBuffer[i]
                } else {
                    cachedVisibleGridsRaw.append(visibleGridQueryBuffer[i])
                }
            }
            while cachedVisibleGridsRaw.count > count { cachedVisibleGridsRaw.removeLast() }
            visibleGridsAreCurrent = true
            return cachedVisibleGrids
        }
        return cachedVisibleGrids
    }

    /// Which grid a pointer at (`row`, `col`) of `surfaceId` names.
    ///
    /// The rule lives in the core (`zonvie_core_resolve_pointer_grid`) because
    /// both frontends had written it out and the two drifted: this one
    /// hit-tested floats an external window hosts, and the Windows main-window
    /// branch applied neither the mouse flag nor the scrollability rule.
    ///
    /// Reads the snapshot `getVisibleGridsCached()` last took, so callers
    /// refresh it first — which every caller already does.
    func resolvePointerGrid(
        surfaceId: Int64,
        row: Int32,
        col: Int32,
        requireScrollable: Bool
    ) -> (gridId: Int64, row: Int32, col: Int32)? {
        Self.resolvePointerGrid(in: cachedVisibleGridsRaw, surfaceId: surfaceId, row: row, col: col,
                                requireScrollable: requireScrollable)
    }

    /// The same, with the grids `excluding` names left out of the snapshot:
    /// what lies under a float drawn away from its cells. Input path only.
    func resolvePointerGrid(
        surfaceId: Int64,
        row: Int32,
        col: Int32,
        requireScrollable: Bool,
        excluding: (Int64) -> Bool
    ) -> (gridId: Int64, row: Int32, col: Int32)? {
        pointerResolveScratch.removeAll(keepingCapacity: true)
        for info in cachedVisibleGridsRaw where !excluding(info.grid_id) {
            pointerResolveScratch.append(info)
        }
        return Self.resolvePointerGrid(in: pointerResolveScratch, surfaceId: surfaceId, row: row, col: col,
                                       requireScrollable: requireScrollable)
    }

    /// resolvePointerGrid for the main surface under split islands, from the
    /// pixel (zonvie_core_resolve_pointer_px): a split window and the root
    /// by `split`'s cell for the pixel, a float by the rect it is drawn in,
    /// which lies on no cell of the map. `pointPx` is in grid-area pixels,
    /// the cell size the one the surface's layers are drawn in. `excluding`
    /// leaves grids out as the cell variant does. Reads the same snapshot.
    func resolvePointerPx(
        surfaceId: Int64,
        split: GridSurfaceRenderer.SplitCards,
        pointPx: CGPoint,
        cellW: CGFloat,
        cellH: CGFloat,
        requireScrollable: Bool,
        excluding: (Int64) -> Bool = { _ in false }
    ) -> (gridId: Int64, row: Int32, col: Int32)? {
        pointerResolveScratch.removeAll(keepingCapacity: true)
        for info in cachedVisibleGridsRaw where !excluding(info.grid_id) {
            pointerResolveScratch.append(info)
        }
        var hit = zonvie_pointer_hit()
        let found = pointerResolveScratch.withUnsafeBufferPointer { buf in
            withUnsafePointer(to: split.map) { map in
                zonvie_core_resolve_pointer_px(
                    buf.baseAddress, buf.count, surfaceId, map,
                    Int32(pointPx.x.rounded(.down)), Int32(pointPx.y.rounded(.down)),
                    UInt32(max(0, cellW.rounded())), UInt32(max(0, cellH.rounded())),
                    requireScrollable ? 1 : 0, &hit)
            }
        }
        guard found != 0 else { return nil }
        return (hit.grid_id, hit.row, hit.col)
    }

    private var pointerResolveScratch: [zonvie_grid_info] = []

    private static func resolvePointerGrid(
        in grids: [zonvie_grid_info],
        surfaceId: Int64,
        row: Int32,
        col: Int32,
        requireScrollable: Bool
    ) -> (gridId: Int64, row: Int32, col: Int32)? {
        var hit = zonvie_pointer_hit()
        let found = grids.withUnsafeBufferPointer { buf in
            zonvie_core_resolve_pointer_grid(
                buf.baseAddress,
                buf.count,
                surfaceId,
                row,
                col,
                requireScrollable ? 1 : 0,
                &hit
            )
        }
        guard found != 0 else { return nil }
        return (hit.grid_id, hit.row, hit.col)
    }

    /// The grid this surface's scrollbar should show: the cursor's grid when
    /// this surface composites it, and the surface's own root otherwise.
    ///
    /// nil when the core's grid lock was held, which means "leave the knob
    /// where it is" — the same answer a busy viewport read already gives.
    func scrollbarGridNonBlocking(surfaceId: Int64) -> Int64? {
        guard let core else { return nil }
        var grid: Int64 = 0
        guard zonvie_core_try_scrollbar_grid(core, surfaceId, &grid) != 0 else { return nil }
        return grid
    }

    /// Viewport info for scrollbar rendering (Swift-friendly wrapper)
    struct ViewportInfo {
        var gridId: Int64
        var topline: Int64     // First visible line (0-based)
        var botline: Int64     // First line below window (exclusive)
        var lineCount: Int64   // Total lines in buffer
        var curline: Int64     // Current cursor line
        var curcol: Int64      // Current cursor column
        var scrollDelta: Int64 // Lines scrolled since last update

        /// Whether a scrollbar is needed, how far down its knob sits and how
        /// much of the track it covers.
        ///
        /// The core answers it (`zonvie_core_scrollbar_metrics`). This was
        /// written out here and again in `windows/ui/scrollbar.zig`, and the
        /// two disagreed at three corners: a zero-row viewport, which only
        /// Windows refused to call scrollable; a window showing its whole
        /// buffer, where dividing by `max(1, lineCount - visible)` reported
        /// `topline` as the position rather than 0; and a window scrolled past
        /// the last line, where neither clamped and Windows drew its knob
        /// below the bottom of its own track.
        ///
        /// One C call per scrollbar update, which happens on a viewport
        /// change rather than per frame.
        var scrollbarMetrics: zonvie_scrollbar_metrics {
            var m = zonvie_scrollbar_metrics()
            zonvie_core_scrollbar_metrics(topline, botline, lineCount, &m)
            return m
        }

        /// The line a knob dragged to `ratio` of its travel names, and which
        /// edge to align it with (`zonvie_core_scrollbar_drag_target`).
        func dragTarget(ratio: Double) -> zonvie_scrollbar_drag_target {
            var t = zonvie_scrollbar_drag_target()
            zonvie_core_scrollbar_drag_target(ratio, topline, botline, lineCount, &t)
            return t
        }

        /// Single mapping point from the C ABI struct, shared by the blocking
        /// and non-blocking queries so field additions cannot drift apart.
        init(_ vp: zonvie_viewport_info) {
            gridId = vp.grid_id
            topline = vp.topline
            botline = vp.botline
            lineCount = vp.line_count
            curline = vp.curline
            curcol = vp.curcol
            scrollDelta = vp.scroll_delta
        }
    }

    /// Cached viewports for the non-blocking query below (main thread only).
    private var cachedViewports: [Int64: ViewportInfo] = [:]

    /// Viewport info for a grid, with cache fallback.
    /// Attempts tryLock on grid_mu; on success updates the per-grid cache.
    /// On lock contention returns the previously cached value so the input
    /// path never blocks on the core thread's handleRedraw.
    func getViewportNonBlocking(gridId: Int64) -> ViewportInfo? {
        var lockBusy = false
        return getViewportNonBlocking(gridId: gridId, lockBusy: &lockBusy)
    }

    /// Borrow 'smoothscroll' for this grid's window for the duration of a
    /// trackpad gesture, or hand it back. Returns false when the request could
    /// not be issued and must be retried.
    func setGestureSmoothScroll(gridId: Int64, enable: Bool) -> Bool {
        guard let core else { return true }
        return zonvie_core_set_gesture_smooth_scroll(core, gridId, enable) == 1
    }

    /// Same as getViewportNonBlocking(gridId:), but reports lock contention:
    /// lockBusy is set when the returned value came from the stale cache
    /// because grid_mu was held, so a caller with no later healing read (e.g.
    /// the once-per-flush scrollbar update) can schedule a retry.
    func getViewportNonBlocking(gridId: Int64, lockBusy: inout Bool) -> ViewportInfo? {
        lockBusy = false
        guard let core else { return cachedViewports[gridId] }

        var vp = zonvie_viewport_info()
        let result = zonvie_core_try_get_viewport(core, gridId, &vp)
        if result == 1 {
            let info = ViewportInfo(vp)
            cachedViewports[gridId] = info
            return info
        }
        if result == 0 {
            // Grid genuinely has no viewport info — drop any stale cache entry.
            cachedViewports.removeValue(forKey: gridId)
            return nil
        }
        // Lock busy — reuse the last known viewport (at most one flush stale).
        lockBusy = true
        return cachedViewports[gridId]
    }

    // MARK: - Cursor Blink

    /// Timer for cursor blinking
    private var cursorBlinkTimer: Timer?
    /// The cadence and the last settings, the core's state machine (shared
    /// with Windows); this class keeps the timer, the gate and the redraws.
    private var blink = zonvie_blink(wait_ms: 0, on_ms: 0, off_ms: 0, phase: 0, visible: true)
    /// Current cursor blink state (true = visible, false = hidden)
    var cursorBlinkState: Bool { blink.visible }

    /// Single gate for whether the cursor blink timer may run: only while the
    /// app is frontmost and the window showing the cursor is visible.
    /// Centralizes the focus/occlusion check so that background flushes (e.g.
    /// a mode change in an unfocused nvim, routed through updateCursorBlinking)
    /// cannot revive a timer that the resign-active / occlusion handlers
    /// intentionally stopped. It asked the MAIN window whatever surface held
    /// the cursor, so editing in an external window with the main window
    /// minimized or covered left the cursor solid.
    private var cursorBlinkAllowed: Bool {
        let surfaceId = showingSurfaceId(for: lastCursorGrid)
        guard let window = surfaceId == 1 ? terminalView?.window : externalWindows[surfaceId] else { return false }
        return NSApp.isActive && window.occlusionState.contains(.visible) && !window.isMiniaturized
    }

    /// Arm or stop the blink timer to match `cursorBlinkAllowed` now. For the
    /// events that change the answer without a blink setting changing: the
    /// main window being covered or uncovered, and the cursor moving to a
    /// window whose visibility differs.
    func refreshCursorBlinkGate() {
        if cursorBlinkAllowed {
            if cursorBlinkTimer == nil { resetCursorBlink() }
        } else if cursorBlinkTimer != nil {
            stopCursorBlinking()
        }
    }

    /// Get current cursor blink parameters from core (non-blocking).
    /// Pre-seeds with the last-known values: zonvie_core_try_get_cursor_blink
    /// leaves its out params untouched on lock contention, so a busy lock
    /// here naturally reads back as "unchanged since last call" (mirrors
    /// windows/input.zig's updateCursorBlinking pre-seed pattern). lockBusy
    /// reports the contention so updateCursorBlinking can retry: a guicursor
    /// blink change triggers exactly ONE cursor callback, so a busy read there
    /// has no guaranteed later callback to heal it (same reason windows/input.zig
    /// added TIMER_CURSOR_BLINK_RETRY).
    func getCursorBlink(lockBusy: inout Bool) -> (waitMs: UInt32, onMs: UInt32, offMs: UInt32) {
        lockBusy = false
        guard let core else { return (blink.wait_ms, blink.on_ms, blink.off_ms) }
        var waitMs: UInt32 = blink.wait_ms
        var onMs: UInt32 = blink.on_ms
        var offMs: UInt32 = blink.off_ms
        lockBusy = !zonvie_core_try_get_cursor_blink(core, &waitMs, &onMs, &offMs)
        return (waitMs, onMs, offMs)
    }

    /// One-shot retry pending for updateCursorBlinking (main thread only).
    private var cursorBlinkRetryScheduled = false

    /// Check if cursor blink settings changed and update timer if needed
    func updateCursorBlinking() {
        var lockBusy = false
        let (waitMs, onMs, offMs) = getCursorBlink(lockBusy: &lockBusy)
        if lockBusy, !cursorBlinkRetryScheduled {
            // grid_mu was held (core thread mid-handleRedraw): the pre-seeded
            // values read back as "unchanged" even if the settings did change.
            // One-shot main-thread retry, mirroring windows/input.zig's
            // TIMER_CURSOR_BLINK_RETRY (16ms ≈ one frame).
            cursorBlinkRetryScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
                self?.cursorBlinkRetryScheduled = false
                self?.updateCursorBlinking()
            }
        }

        if waitMs == blink.wait_ms && onMs == blink.on_ms && offMs == blink.off_ms {
            return // No change
        }

        ZonvieCore.appLog("[blink] blink params changed, starting blink timer")
        startCursorBlinking(waitMs: waitMs, onMs: onMs, offMs: offMs)
    }

    /// Start cursor blinking with given parameters. The settings are recorded
    /// even when the timer may not run, so a later gate refresh restarts with
    /// them.
    func startCursorBlinking(waitMs: UInt32, onMs: UInt32, offMs: UInt32) {
        ZonvieCore.appLog("[blink] startCursorBlinking: wait=\(waitMs) on=\(onMs) off=\(offMs)")

        cursorBlinkTimer?.invalidate()
        cursorBlinkTimer = nil
        let wasHidden = !blink.visible
        let delayMs = zonvie_blink_start(&blink, waitMs, onMs, offMs)
        showBlinkPhase(changed: wasHidden)

        // Do not arm the timer while the window is not frontmost/visible.
        // The cursor is left solid-visible. The applicationDidBecomeActive /
        // occlusion handlers re-arm via resetCursorBlink once the window is
        // foregrounded again.
        if !cursorBlinkAllowed {
            ZonvieCore.appLog("[blink] window not frontmost/visible, not arming")
            zonvie_blink_stop(&blink)
            return
        }
        armBlinkTimer(delayMs)
    }

    private func armBlinkTimer(_ delayMs: UInt32) {
        guard delayMs > 0 else { return }
        cursorBlinkTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(delayMs) / 1000.0, repeats: false) { [weak self] _ in
            guard let self else { return }
            let wasVisible = self.blink.visible
            let next = zonvie_blink_tick(&self.blink)
            if self.blink.visible != wasVisible {
                // gui-test counts this line to tell the timer ran.
                ZonvieCore.appLog("[blink] blink toggled to \(self.blink.visible), calling requestRedraw")
            }
            self.showBlinkPhase(changed: self.blink.visible != wasVisible)
            self.armBlinkTimer(next)
        }
    }

    /// Hand the phase to every surface of this session and redraw the ones it
    /// changes. The main view reads the state only when it draws: left in the
    /// off phase it kept the cursor hidden until something else redrew it.
    private func showBlinkPhase(changed: Bool) {
        guard changed else { return }
        let visible = blink.visible
        for (_, gridView) in externalGridViews {
            gridView.cursorBlinkState = visible
            gridView.setNeedsDisplay(gridView.bounds)
        }
        requestRedraw()
    }

    /// Stop cursor blinking (cursor becomes always visible)
    func stopCursorBlinking() {
        cursorBlinkTimer?.invalidate()
        cursorBlinkTimer = nil
        let wasHidden = !blink.visible
        zonvie_blink_stop(&blink)
        showBlinkPhase(changed: wasHidden)
    }

    /// Reset cursor blink timer (called on user input to restart blink cycle)
    func resetCursorBlink() {
        startCursorBlinking(waitMs: blink.wait_ms, onMs: blink.on_ms, offMs: blink.off_ms)
    }

    /// Request a redraw (to be set by the view)
    var requestRedraw: () -> Void = {}

    func sendMouseScroll(gridId: Int64, row: Int32, col: Int32, direction: String, modifier: String = "") {
        guard let core else { return }
        direction.withCString { dirCStr in
            modifier.withCString { modCStr in
                zonvie_core_send_mouse_scroll(core, gridId, row, col, dirCStr, modCStr)
            }
        }

        // A throttled msg float scroll is a core deadline (nextMsgTimeoutNs)
        // with no flush to re-arm the message timer after it.
        if gridId == ZonvieCore.messageGridId {
            scheduleMsgTimer()
        }
    }

    /// Scroll to specific line (1-based) - used for scrollbar knob drag
    /// If useBottom is true, positions line at screen bottom (zb), otherwise at top (zt).
    /// `gridId` names the window to scroll — the surface whose scrollbar was
    /// dragged, not whichever one holds the cursor.
    func scrollToLine(gridId: Int64, _ line: Int64, useBottom: Bool = false) {
        guard let core else { return }
        zonvie_core_scroll_to_line(core, gridId, line, useBottom)
    }

    /// Scroll `gridId`'s window sideways so display column `leftcol` is its
    /// first text column: the horizontal scrollbar's drag and page.
    func scrollToLeftcol(gridId: Int64, _ leftcol: Int64) {
        guard let core else { return }
        zonvie_core_scroll_to_leftcol(core, gridId, leftcol)
    }

    /// A window's sideways view (zonvie_horizontal_view_info), in display
    /// columns, with the horizontal bar's rules over it.
    struct HorizontalViewInfo: Equatable {
        var leftcol: Int64
        var textCols: Int64
        var contentCols: Int64

        var scrollbarMetrics: zonvie_scrollbar_metrics {
            var m = zonvie_scrollbar_metrics()
            zonvie_core_hscrollbar_metrics(leftcol, textCols, contentCols, &m)
            return m
        }

        /// The leftcol a knob at `ratio` of its travel names.
        func dragLeftcol(ratio: Double) -> Int64 {
            zonvie_core_hscrollbar_drag_leftcol(ratio, leftcol, textCols, contentCols)
        }

        /// The leftcol a press on the track beside the knob asks for.
        func pageLeftcol(forward: Bool) -> Int64 {
            zonvie_core_hscrollbar_page_leftcol(forward, leftcol, textCols, contentCols)
        }
    }

    /// Cached sideways views for the non-blocking query below (main thread only).
    private var cachedHorizontalViews: [Int64: HorizontalViewInfo] = [:]

    /// getViewportNonBlocking(gridId:lockBusy:) for the sideways view: the
    /// last known value while grid_mu is held, nil for a grid with none.
    func getHorizontalViewNonBlocking(gridId: Int64, lockBusy: inout Bool) -> HorizontalViewInfo? {
        lockBusy = false
        guard let core else { return cachedHorizontalViews[gridId] }
        var v = zonvie_horizontal_view_info()
        switch zonvie_core_try_get_horizontal_view(core, gridId, &v) {
        case 1:
            let info = HorizontalViewInfo(leftcol: v.leftcol, textCols: v.text_cols, contentCols: v.content_cols)
            cachedHorizontalViews[gridId] = info
            return info
        case 0:
            cachedHorizontalViews.removeValue(forKey: gridId)
            return nil
        default:
            lockBusy = true
            return cachedHorizontalViews[gridId]
        }
    }

    /// Scroll a window by one page (Neovim's <C-f>/<C-b>).
    /// gridId: target grid (-1 for cursor grid / current window).
    func pageScroll(gridId: Int64, forward: Bool) {
        guard let core else { return }
        zonvie_core_page_scroll(core, gridId, forward)
    }

    /// Cached URL state for non-blocking queries (main thread only).
    private var cachedUrlState: (gridId: Int64, row: Int32, col: Int32, hasUrl: Bool) = (0, 0, 0, false)

    /// Non-blocking check whether a cell has a URL highlight attribute.
    /// Returns cached result when tryLock fails (same cell) or false (different cell).
    func cellHasURL(gridId: Int64, row: Int32, col: Int32) -> Bool {
        guard let core else { return false }
        let result = zonvie_core_try_cell_has_url(core, gridId, row, col)
        if result >= 0 {
            cachedUrlState = (gridId, row, col, result == 1)
            return result == 1
        }
        // tryLock failed: return cached value only if same cell
        if cachedUrlState.gridId == gridId && cachedUrlState.row == row && cachedUrlState.col == col {
            return cachedUrlState.hasUrl
        }
        return false
    }

    /// Send mouse input event to Neovim (click, drag, release)
    func sendMouseInput(button: String, action: String, modifier: String, gridId: Int64, row: Int32, col: Int32) {
        guard let core else { return }
        button.withCString { btnCStr in
            action.withCString { actCStr in
                modifier.withCString { modCStr in
                    zonvie_core_send_mouse_input(core, btnCStr, actCStr, modCStr, gridId, row, col)
                }
            }
        }
    }

    /// Pointer motion with no button held ('mousemoveevent'); the core
    /// filters by the option and by cell.
    func sendMouseMove(modifier: String, gridId: Int64, row: Int32, col: Int32) {
        guard let core else { return }
        modifier.withCString { zonvie_core_send_mouse_move(core, $0, gridId, row, col) }
    }

    struct CursorPosition {
        var gridId: Int64
        var row: Int32
        var col: Int32
    }

    /// Cached cursor position for the non-blocking query below (main thread only).
    private var cachedCursorPos: CursorPosition?

    /// Current cursor position, without blocking.
    /// Attempts tryLock on grid_mu; on success updates the cache. On lock
    /// contention returns the previously cached position (at most one
    /// flush stale) so IME composition never blocks on the core thread's
    /// handleRedraw.
    func getCursorPositionNonBlocking() -> CursorPosition {
        let fallback = cachedCursorPos ?? CursorPosition(gridId: -1, row: -1, col: -1)
        guard let core else { return fallback }
        var row: Int32 = 0
        var col: Int32 = 0
        let gridId = zonvie_core_try_get_cursor_position(core, &row, &col)
        guard gridId != -2 else { return fallback }
        let pos = CursorPosition(gridId: gridId, row: row, col: col)
        cachedCursorPos = pos
        return pos
    }

    /// Get current mode name (e.g., "normal", "insert", "terminal")
    func getCurrentMode() -> String {
        guard let core else { return "" }
        guard let cstr = zonvie_core_get_current_mode(core) else { return "" }
        return String(cString: cstr)
    }

    /// Cached mode state for the non-blocking query below (main thread only).
    /// Cold-start default keeps cursorVisible=true, matching the current
    /// smooth-scrolling-enabled default behavior.
    private var cachedModeState: (mode: String, cursorVisible: Bool) = ("", true)
    /// False until the first real read. The cold default above must never be
    /// served under lock contention: (mode: "", cursorVisible: true) would
    /// misclassify a busy terminal TUI on the scroll path and deliver a
    /// precise/momentum burst the TUI never asked for.
    private var modeStateCachePrimed = false

    /// Non-blocking combined read of current mode + cursor visibility.
    /// Attempts tryLock on grid_mu; on success updates the cache. On lock
    /// contention returns the previously cached value; if the cache was
    /// never populated, falls back to the blocking read once so the first
    /// query always returns real values. Called per scroll event, so the
    /// steady state stays heap-free: stack buffer, and the mode String is
    /// only rebuilt when the mode actually changed.
    func getModeStateNonBlocking() -> (mode: String, cursorVisible: Bool) {
        guard let core else { return cachedModeState }
        var cursorVisible = false
        let status = withUnsafeTemporaryAllocation(of: CChar.self, capacity: 24) { ptr -> Int32 in
            let status = zonvie_core_try_get_mode_state(core, ptr.baseAddress, ptr.count, &cursorVisible)
            if status == 1 {
                let changed = cachedModeState.mode.withCString { strcmp($0, ptr.baseAddress!) != 0 }
                if changed { cachedModeState.mode = String(cString: ptr.baseAddress!) }
            }
            return status
        }
        if status == 1 {
            cachedModeState.cursorVisible = cursorVisible
            modeStateCachePrimed = true
        } else if !modeStateCachePrimed {
            cachedModeState = (getCurrentMode(), isCursorVisible())
            modeStateCachePrimed = true
        }
        return cachedModeState
    }

    /// Get option_as_meta value (0=both, 1=none, 2=only_left, 3=only_right).
    /// Lock-free atomic read; safe to call from any thread.
    func getOptionAsMeta() -> UInt8 {
        guard let core else { return ZonvieConfig.shared.ime.optionAsMeta.rawValue }
        return zonvie_core_get_option_as_meta(core)
    }

    /// Rows one wheel event scrolls: the 'ver' component of 'mousescroll'.
    /// 0 means 'ver:0', which disables mouse scrolling in Neovim entirely.
    /// Lock-free atomic read; safe to call from any thread.
    func getMouseScrollVer() -> Int {
        guard let core else { return 0 }
        return Int(zonvie_core_get_mousescroll_ver(core))
    }

    /// Whether the view of `gridId` moved in the batch being flushed; a row
    /// shift without it is an edit, not a scroll. Reads core state without
    /// locking: core thread, inside a flush bracket only.
    func gridViewMovedInFlush(_ gridId: Int64) -> Bool {
        guard let core else { return false }
        return zonvie_core_grid_view_moved_locked(core, gridId)
    }

    /// What the flush being committed shifted `gridId`'s text area sideways
    /// by, nil when it did not. Reads core state without locking: core
    /// thread, inside a flush bracket only.
    func gridHorizontalShiftInFlush(_ gridId: Int64) -> zonvie_hscroll_shift? {
        guard let core else { return nil }
        var shift = zonvie_hscroll_shift()
        return zonvie_core_grid_horizontal_shift_locked(core, gridId, &shift) ? shift : nil
    }

    /// What this flush's commit hands each surface for the sideways ease.
    /// Core thread, inside a flush bracket.
    func hscrollCommitInputs() -> SurfaceHScrollCommitInputs {
        SurfaceHScrollCommitInputs(
            core: self,
            nowNs: Int64(clamping: DispatchTime.now().uptimeNanoseconds),
            mousescrollHor: Int32(clamping: getMouseScrollHor()),
            animationEnabled: ZonvieConfig.shared.scroll.animation,
            largeJump: ZonvieConfig.shared.scroll.largeJump
        )
    }

    /// The 'hor' component of 'mousescroll', read the same way.
    func getMouseScrollHor() -> Int {
        guard let core else { return 0 }
        return Int(zonvie_core_get_mousescroll_hor(core))
    }

    /// Check if cursor is visible (false during busy, true otherwise)
    func isCursorVisible() -> Bool {
        guard let core else { return true }
        return zonvie_core_is_cursor_visible(core)
    }

    private func onLog(bytes: UnsafePointer<UInt8>, len: Int) {
        // Skip Data allocation if logging is disabled
        guard ZonvieCore.appLogEnabled else { return }
        autoreleasepool {
            let data = Data(bytes: bytes, count: max(0, len))
            if let s = String(data: data, encoding: .utf8) {
                if s.hasPrefix("[render_trace] ") {
                    ZonvieCore.appLog("[render_trace] flush=\(renderTraceFlushId) \(s.dropFirst(15))")
                    return
                }
                // The core already applied its own tier filter before calling
                // us; classify by prefix so perf_only/scroll_only do not drop
                // what it deliberately let through.
                ZonvieCore.appLogRendered(s)
            }
        }
    }

    /// Check whether a named font family is available on the system.
    /// Used by both the guifont fallback path and the renderer's
    /// initial-font selection from config's candidate list.
    static func isFontAvailable(_ name: String) -> Bool {
        let desc = CTFontDescriptorCreateWithAttributes(
            [kCTFontFamilyNameAttribute: name] as CFDictionary
        )
        let matched = CTFontDescriptorCreateMatchingFontDescriptor(desc, nil)
        return matched != nil
    }

    /// Read one font candidate line, "<name>\t<size>[\t<features>]" (the
    /// guifont payload and the config's font_family list), the way the core
    /// reads it for every frontend (zonvie_core_parse_font_candidate). The
    /// size is the line's unless `sizeExplicit` ([font] size wins over
    /// guifont) or the line has none, then `defaultSize`.
    static func parseFontCandidate(_ line: String, defaultSize: Double, sizeExplicit: Bool) -> (name: String, size: Double, features: String)? {
        let bytes = Array(line.utf8)
        var nameLen = 0
        var pointSize: Float = 0
        var featuresOffset = 0
        var featuresLen = 0
        let ok = bytes.withUnsafeBufferPointer { buf -> Bool in
            guard let base = buf.baseAddress else { return false }
            return base.withMemoryRebound(to: CChar.self, capacity: buf.count) {
                zonvie_core_parse_font_candidate($0, buf.count, Float(defaultSize), sizeExplicit,
                                                 &nameLen, &pointSize, &featuresOffset, &featuresLen)
            }
        }
        guard ok else { return nil }
        let name = String(decoding: bytes[0..<nameLen], as: UTF8.self)
        let features = featuresLen > 0
            ? String(decoding: bytes[featuresOffset..<(featuresOffset + featuresLen)], as: UTF8.self)
            : ""
        return (name, Double(pointSize), features)
    }

    private func onGuiFont(bytes: UnsafePointer<UInt8>, len: Int) {
        guard let view = terminalView else { return }

        let data = Data(bytes: bytes, count: max(0, len))
        guard let s = String(data: data, encoding: .utf8) else { return }

        // `:set guifont=*` is a picker request: open the native font panel
        // instead of applying a font. The chosen font is written back to nvim
        // as a concrete "Family:hN" (see FontPickerController.changeFont),
        // which returns here as a normal guifont payload and applies below.
        // Dispatch to main async: this callback runs on the core thread with
        // grid_mu held, but opening the panel touches no font state, so the
        // async hop is safe (unlike async font application).
        if s == "*" {
            // Gate the picker on firstPresentDone so nvim's initial guifont
            // broadcast at attach (which may already be "*") does not pop the
            // dialog at startup. Either way, always clear the "*" by writing
            // the current font back to nvim: this unsticks a leftover "*" at
            // startup and prevents a cancelled picker from leaving guifont="*"
            // (which would make a repeated `:set guifont=*` a no-op).
            pendingGuiFontLock.lock()
            let ready = firstPresentDone
            pendingGuiFontLock.unlock()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if ready { self.openFontPicker() }
                self.resetGuifontToCurrent()
            }
            return
        }

        // Font priority:
        //   1. config.font.family/size when explicitly set in config.toml
        //   2. guifont payload from nvim
        //   3. config.font defaults
        //   4. OS default (Menlo)
        //
        // Nvim sends its own default `guifont` at ui_attach time even when
        // the user hasn't set one. Letting that default override an explicit
        // config.toml [font] entry surprises users. If the user wants
        // `:set guifont=...` to control the font, they should leave [font]
        // out of config.toml.
        let configFont = ZonvieConfig.shared.font.family.isEmpty ? "Menlo" : ZonvieConfig.shared.font.family
        let configSize = ZonvieConfig.shared.font.size > 0 ? ZonvieConfig.shared.font.size : 14.0
        let configCandidates = ZonvieConfig.shared.font.candidates

        // A font the user just chose in the panel must win over config.toml
        // [font] precedence. Consume the one-shot flag and, when set, treat
        // this broadcast as a non-explicit payload so the chosen font AND its
        // size apply (bypass both family and size precedence).
        pendingGuiFontLock.lock()
        let pickerSelection = fontPickerSelectionPending
        fontPickerSelectionPending = false
        pendingGuiFontLock.unlock()
        let familyExplicit = ZonvieConfig.shared.font.familyExplicit && !pickerSelection
        let sizeExplicit = ZonvieConfig.shared.font.sizeExplicit && !pickerSelection

        // The payload may contain multiple newline-separated candidates
        // (guifont fallback list).  Try each in order; use the first
        // font family that is available on the system.
        let candidates = s.split(separator: "\n", omittingEmptySubsequences: true)

        var name: String = configFont
        var size: Double = configSize
        var features: String = ""
        var found = false

        // If the user explicitly set font.family in config.toml, skip the
        // nvim payload and walk the config's candidate list with the same
        // availability-based fallback rules instead.
        if familyExplicit {
            Self.appLog("[onGuiFont] family_explicit set, walking config candidate list")
            if let picked = ZonvieConfig.pickFirstAvailable(from: configCandidates, skipLogPrefix: "[onGuiFont] config candidate") {
                name = picked.name
                size = sizeExplicit ? configSize : picked.size
                features = picked.features
                found = true
                Self.appLog("[onGuiFont] selected from config '\(name)' size=\(size) features='\(features)'")
            }
        } else {
            for candidate in candidates {
                guard let parsed = Self.parseFontCandidate(String(candidate), defaultSize: configSize, sizeExplicit: sizeExplicit) else {
                    continue
                }
                if Self.isFontAvailable(parsed.name) {
                    name = parsed.name
                    size = parsed.size
                    features = parsed.features
                    found = true
                    Self.appLog("[onGuiFont] selected '\(name)' size=\(size) features='\(features)'")
                    break
                }
                Self.appLog("[onGuiFont] skipped unavailable font '\(parsed.name)'")
            }

            // Single-entry payload (no newline) — use as-is even if not "available"
            // to preserve backward compatibility with direct :set guifont=... usage.
            if !found && candidates.count == 1 {
                if let parsed = Self.parseFontCandidate(String(candidates[0]), defaultSize: configSize, sizeExplicit: sizeExplicit) {
                    name = parsed.name
                    size = parsed.size
                    features = parsed.features
                    found = true
                    Self.appLog("[onGuiFont] single candidate, using '\(name)' size=\(size)")
                }
            }
        }

        if !found {
            Self.appLog("[onGuiFont] no loadable font, using config font '\(configFont)' size=\(configSize)")
        }

        Self.appLog("[onGuiFont] name='\(name)' size=\(size) features='\(features)'")

        // Defer the real-font atlas rebuild until after the first present.
        //
        // The very first guifont event from nvim usually lands within ~50ms
        // of the first frame's flush_end on macOS. If we let setFont() run
        // synchronously here, its rebuildFont_locked() → resetAtlas_locked()
        // → makeTexture path takes the atlas mutex while the main thread is
        // already trying to draw the first frame. The mutex stall pushes
        // first present from ~350ms to ~490ms (a ~140ms regression that is
        // visible to the user as a delayed first paint).
        //
        // Stash the payload and bail. The actual setFont/updateLayoutPx/
        // invalidate sequence runs from markFirstPresentDone() once the
        // first frame is on screen. The first frame is rendered with the
        // initial (config-derived) font; the next frame uses the real font.
        //
        // After first present, this branch is never taken again because
        // firstPresentDone stays true for the lifetime of the core.
        // Lock order discipline: this path runs on the RPC thread inside
        // handleRedraw, so grid_mu is ALREADY held. We acquire
        // pendingGuiFontLock under it. The deferred path
        // (markFirstPresentDone) takes the same locks in the same order
        // (grid_mu via zonvie_core_lock_grid first, then
        // pendingGuiFontLock), so the two paths cannot deadlock.
        pendingGuiFontLock.lock()
        if !firstPresentDone {
            pendingGuiFontPayload = (name: name, size: size, features: features)
            pendingGuiFontLock.unlock()
            Self.appLog("[onGuiFont] deferred (first present not yet complete)")
            return
        }
        // Sync path: clear any stale deferred payload BEFORE applying the
        // new font. Otherwise a markFirstPresentDone() racing with us could
        // observe the old payload (captured before this sync apply) and
        // overwrite our new font with the stale one. With this clear, the
        // deferred path will read pending=nil and skip; the most recent
        // sync apply always wins.
        pendingGuiFontPayload = nil
        pendingGuiFontLock.unlock()

        applyGuiFontPayload(name: name, size: size, features: features, view: view)
    }

    /// Apply a guifont payload: rebuild atlas, push new cell metrics into
    /// the core, invalidate caches, and trigger a redraw. Called either
    /// inline from onGuiFont (when first present has already happened) or
    /// from markFirstPresentDone() to flush a deferred payload.
    ///
    /// The whole sequence (atlas setFont → updateLayoutPx → invalidate)
    /// MUST run while grid_mu is held so the RPC thread cannot run a
    /// handleRedraw cycle in between and observe a partially-updated state
    /// (atlas reset but core caches still pointing to old UVs, or cell
    /// metrics changed but glyph cache stale, etc.). The caller holds it:
    /// onGuiFont via handleRedraw, markFirstPresentDone via
    /// zonvie_core_lock_grid, which then publishes with retry_flush.
    private func applyGuiFontPayload(name: String, size: Double, features: String, view: MetalTerminalView) {
        guard let c = core else { return }

        // atlas.setFont() is thread-safe (protected by os_unfair_lock) and
        // is safe to call regardless of who holds grid_mu.
        let atlas = view.renderer.shared.atlas
        atlas.setFont(name: name, pointSize: CGFloat(size), features: features)
        let fontGeneration = atlas.fontGenerationSnapshot()

        // Stage the generation synchronously, before this redraw bracket can
        // submit/commit external rows. The main-queue presentation callback
        // below may run after that commit, so it must not be the first place
        // the generation transition becomes visible to external grids.
        let externalViews = stageFontGenerationOnExternalSurfaces(fontGeneration)

        // Notify core of new cell dimensions so vertex positions match
        // the new glyph metrics. The caller holds grid_mu, so use the
        // *_locked variant.
        let (cw, ch) = view.renderer.coreCellPx
        let ds = view.currentDrawableSize
        let dw = max(1, Int(ds.width))
        let dh = max(1, Int(ds.height))
        zonvie_core_update_layout_px_locked(c, UInt32(dw), UInt32(dh), UInt32(cw), UInt32(ch))

        // Force-dirty all rows and invalidate the glyph/shape caches.
        // When only the font weight changes (same cell dimensions), Neovim
        // does not send a full redraw.  Without this, row-mode reuses cached
        // vertex data whose atlas UVs point into the old (now cleared) texture.
        // zonvie_core_invalidate_glyph_cache mutates grid state and assumes
        // its caller holds grid_mu — both call paths satisfy this.
        zonvie_core_invalidate_glyph_cache(c)

        // GUI-only updates (redraw, external window notify) can be async.
        // Window content size snap also runs here so it executes after the
        // current grid_mu hold is released — setFrame on the main NSWindow
        // can trigger windowDidResize → updateLayoutPx, which would deadlock
        // if grid_mu were still held by this thread.
        // Re-frame every external window from the metric change itself, for the
        // reason onLineSpace states: leaving it to the main window's draw()
        // skipped it entirely while that window was minimized or covered.
        view.renderer.notifyCellMetricsIfChanged()

        DispatchQueue.main.async { [weak self] in
            self?.scheduleWindowSnap()
            view.requestRedraw()
            externalViews.forEach {
                $0.notifyFontChanged(generation: fontGeneration)
                $0.requestRedraw()
            }
        }
    }

    /// Coalesces window snaps that arrive in a burst. Replaces a direct
    /// snapMainWindowContentToCell() call.
    ///
    /// During startup nvim emits the built-in default `guifont` first and the
    /// user's configured `guifont` a moment later (typically <200ms apart), so
    /// two cell-metric changes fire back to back with *different* cell sizes.
    /// Snapping on each one compounds: the first snap shrinks the restored
    /// frame to the default font's grid, then the second snaps that
    /// already-shrunk frame to the real font's grid. Because the saved frame
    /// was restored aligned to the *final* font's grid, the only snap that
    /// should run is the last one in the burst — for which the remainder is
    /// zero, making it a no-op and keeping the window size stable across
    /// launches. Without coalescing the window loses a remainder strip on
    /// every launch and shrinks indefinitely.
    ///
    /// LIMITATIONS — the 300ms below is a probabilistic threshold, not an
    /// invariant:
    ///
    ///   1. Fragile to slow startup. The coalescing assumes the user's
    ///      `guifont` arrives within 300ms of the default. On a slow machine,
    ///      a heavy init.lua, or late plugin-driven `guifont`/`linespace`, the
    ///      user font can land *after* the window has already fired, splitting
    ///      the burst into two snaps with different cell sizes — and the
    ///      shrink-per-launch bug recurs. A truly robust design would gate the
    ///      snap on a startup-complete / config-settled event instead of a
    ///      timer; 300ms is a pragmatic compromise, not a guarantee.
    ///
    ///   2. Adds 300ms to steady-state font changes. A `:set guifont=...` run
    ///      interactively now snaps 300ms late, so the remainder strip this
    ///      snap exists to remove is visible for that window — i.e. the very
    ///      artifact the snap fixes briefly flashes. Minor and accepted.
    ///
    /// Synchronization: the work item is created, cancelled, and executed
    /// exclusively on the main thread (this method is only reached from the
    /// main-queue block above), so `snapWorkItem` needs no additional locking.
    private var snapWorkItem: DispatchWorkItem?
    private func scheduleWindowSnap() {
        snapWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.snapWorkItem = nil
            self?.snapMainWindowContentToCell()
        }
        snapWorkItem = item
        // 300ms spans the observed ~150ms default→user guifont gap with margin
        // while staying a single, barely-perceptible settle after first paint.
        // See LIMITATIONS above: this is a heuristic threshold, not a bound.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
    }

    /// The user's *desired* terminal size, in points, that this snaps. It is
    /// the restored frame's terminal area at launch, then whatever a user or
    /// system resize sets — never our own snap result. Read and written on the
    /// main thread only (the snap below; MetalTerminalView.maybeResizeCoreGrid),
    /// never from the RPC thread, so it needs no lock.
    var desiredTermPx: CGSize?
    /// Terminal point size the last snap set the window to. Lets
    /// maybeResizeCoreGrid distinguish the resize echo from our own setFrame
    /// (which matches this) from a genuine user resize (which does not), so the
    /// echo does not overwrite desiredTermPx. Main-thread only.
    var lastSnappedTermPx: CGSize?

    /// Snap the main NSWindow's content size down to the largest multiple of the
    /// current cell dimensions that still fits the existing content rect, on
    /// every cell-metrics change. Without it the drawable's bottom/right
    /// remainder strip — `clientPx % cellPx` — falls outside the cell-aligned
    /// NDC viewport, is never drawn or cleared, and keeps whatever was first
    /// written there (black, from the first .clear before bg was known).
    ///
    /// Main thread only (touches NSWindow), and grid_mu must NOT be held —
    /// setFrame can trigger windowDidResize synchronously. No-op when the window
    /// already holds the target size, so steady-state user resizes are safe.
    /// A user drag leaves `clientPx % cellPx` uncovered just as a cell change
    /// does, so the end of a live resize snaps too. maybeResizeCoreGrid has
    /// already taken the dragged size as desiredTermPx. Main thread only.
    func snapMainWindowAfterLiveResize() {
        snapMainWindowContentToCell()
    }

    private func snapMainWindowContentToCell() {
        guard let view = terminalView else { return }
        guard let window = view.window else { return }
        // Split islands: the grid area is no multiple of the cell (margins,
        // paddings and gaps lie in it), and the core runs the edge cards on
        // over what the grid leaves, so no strip is left uncovered and
        // there is nothing to snap to. Snapping to whole cells could also
        // take the pixels a column or a row needs.
        guard !view.splitIslandsEnabled else { return }
        // Don't fight a maximized/full-screen window's OS-managed size.
        guard !window.isZoomed, !window.styleMask.contains(.fullScreen) else { return }
        guard let renderer = view.renderer else { return }
        let (cellWPx, cellHPx) = renderer.coreCellPx
        let scale = window.backingScaleFactor
        guard scale > 0 else { return }

        // Snap the *desired* terminal size, not the live view.bounds. During
        // startup the cell metrics change twice (the built-in default guifont,
        // then the user's configured guifont) and each requests a snap. Snap is
        // idempotent only for the *same* cell — snap(snap(x, c1), c2) ≤
        // snap(x, c2) — so chaining each snap onto the previous one's (already
        // shrunk) result loses a strip on every launch. Snapping a stable
        // reference makes the final snap reproduce the same frame no matter how
        // many intermediate snaps ran or how far apart they arrived, which is
        // what removes the timing dependency of the scheduleWindowSnap debounce
        // (LIMITATION #1 there): even if the burst splits, correctness holds.
        let actualContentPt = CGSize(
            width: view.bounds.width - view.gridInsetsPt.left - view.gridInsetsPt.right,
            height: view.bounds.height - view.gridInsetsPt.top - view.gridInsetsPt.bottom)
        if desiredTermPx == nil { desiredTermPx = actualContentPt }
        let baseContentPt = desiredTermPx ?? actualContentPt

        let baseWPx = Int((baseContentPt.width * scale).rounded(.toNearestOrAwayFromZero))
        let baseHPx = Int((baseContentPt.height * scale).rounded(.toNearestOrAwayFromZero))
        let snappedWPx = Int(zonvie_core_snap_terminal_px(UInt32(baseWPx), UInt32(cellWPx)))
        let snappedHPx = Int(zonvie_core_snap_terminal_px(UInt32(baseHPx), UInt32(cellHPx)))
        if snappedWPx <= 0 || snappedHPx <= 0 { return }

        // No-op when the window already holds the target terminal size on both
        // axes — steady state, or the resize echo from our own setFrame.
        let curWPx = Int((actualContentPt.width * scale).rounded(.toNearestOrAwayFromZero))
        let curHPx = Int((actualContentPt.height * scale).rounded(.toNearestOrAwayFromZero))
        if snappedWPx == curWPx && snappedHPx == curHPx { return }

        // terminalView may be inset within the window's content view: the
        // 36pt Chrome tab bar in titlebar mode (vertical) or the sidebar
        // width in sidebar mode (horizontal). Snapping operates on the
        // terminal area, but the frame is rebuilt from the full window
        // content size, so the inset must be preserved. Without this, each
        // launch sets the window content to the snapped *terminal* size,
        // dropping the inset every time and shrinking the window by the tab
        // bar height (or sidebar width) on every startup. The inset is taken
        // from the live rects (actual content), not the desired size.
        let windowContentPt = window.contentView?.bounds.size ?? actualContentPt
        let insetWPt = windowContentPt.width - actualContentPt.width
        let insetHPt = windowContentPt.height - actualContentPt.height

        let newContentPt = CGSize(
            width: CGFloat(snappedWPx) / scale + insetWPt,
            height: CGFloat(snappedHPx) / scale + insetHPt
        )

        // Record the terminal size this snap produces so the resize echo it
        // triggers is recognised in maybeResizeCoreGrid and not mistaken for a
        // user resize that would overwrite desiredTermPx.
        lastSnappedTermPx = CGSize(width: CGFloat(snappedWPx) / scale,
                                   height: CGFloat(snappedHPx) / scale)

        // Keep the top-left corner fixed (macOS frame origin is bottom-left).
        let oldFrame = window.frame
        let oldTop = oldFrame.origin.y + oldFrame.height
        let contentRect = NSRect(x: oldFrame.origin.x, y: 0,
                                 width: newContentPt.width, height: newContentPt.height)
        let frameRect = window.frameRect(forContentRect: contentRect)
        let newFrame = NSRect(
            x: oldFrame.origin.x,
            y: oldTop - frameRect.height,
            width: frameRect.width,
            height: frameRect.height
        )
        Self.appLog("[snap] cell=(\(cellWPx)x\(cellHPx)) base_px=(\(baseWPx)x\(baseHPx)) cur_px=(\(curWPx)x\(curHPx)) -> (\(snappedWPx)x\(snappedHPx))")
        window.setFrame(newFrame, display: true)
    }

    /// Called from GridSurfaceRenderer's first present-completed handler
    /// (dispatched to main). Marks the firstPresentDone flag and applies any
    /// guifont payload that was deferred from onGuiFont.
    func markFirstPresentDone() {
        guard let c = core else { return }
        guard let view = terminalView else { return }

        // Lock order discipline: acquire grid_mu FIRST, then
        // pendingGuiFontLock. Both onGuiFont (inline sync path) and this
        // method follow the same order, so the two cannot deadlock with
        // an RPC-thread handleRedraw cycle that is concurrently entering
        // onGuiFont (handleRedraw holds grid_mu and then attempts to take
        // pendingGuiFontLock for the same clear-or-stash decision).
        //
        // Setting firstPresentDone, reading the pending payload, clearing
        // it, AND running setFont/updateLayoutPx/invalidate ALL
        // happen under the same continuous grid_mu hold. That makes the
        // deferred apply atomic with respect to handleRedraw exactly like
        // the inline path: an onGuiFont arriving on the RPC thread either
        // (a) blocks on grid_mu until we finish, then runs its sync apply
        //     on top — last writer wins,
        // or (b) runs first if it acquired grid_mu before us; on entry it
        //     observes firstPresentDone=true and clears the pending payload,
        //     so we then read pending=nil and skip — the sync apply also
        //     wins.
        zonvie_core_lock_grid(c)

        pendingGuiFontLock.lock()
        if firstPresentDone {
            pendingGuiFontLock.unlock()
            zonvie_core_unlock_grid(c)
            return
        }
        firstPresentDone = true
        let pending = pendingGuiFontPayload
        pendingGuiFontPayload = nil
        pendingGuiFontLock.unlock()

        guard let pending else {
            zonvie_core_unlock_grid(c)
            return
        }
        Self.appLog("[markFirstPresentDone] applying deferred guifont '\(pending.name)' size=\(pending.size)")
        applyGuiFontPayload(name: pending.name, size: pending.size, features: pending.features, view: view)
        zonvie_core_unlock_grid(c)

        // This deferred path has no surrounding redraw batch. Publish the
        // regenerated main/external vertices after releasing grid_mu.
        zonvie_core_retry_flush(c)
    }

    private func onLineSpace(px: Int32) {
        guard let view = terminalView else { return }

        // Apply linespace synchronously so cell height is correct for
        // vertex generation in the current flush.
        view.renderer.setLineSpace(px: px)

        // Notify core of new cell dimensions (cell height includes linespace).
        let (cw, ch) = view.renderer.coreCellPx
        let ds = view.currentDrawableSize
        let dw = max(1, Int(ds.width))
        let dh = max(1, Int(ds.height))
        updateLayoutPx(drawableW: UInt32(dw), drawableH: UInt32(dh),
                       cellW: UInt32(cw), cellH: UInt32(ch))

        // Re-frame every external window from the metric change itself. Leaving
        // it to the main window's draw() meant a minimized or covered main
        // window never re-framed them, while the core had already regenerated
        // their rows at the new cell size.
        view.renderer.notifyCellMetricsIfChanged()

        // The row height changed, so snap the window as a guifont change does.
        DispatchQueue.main.async { [weak self] in
            self?.scheduleWindowSnap()
            view.requestRedraw(nil)
        }
    }

    private func onSetTitle(title: UnsafePointer<UInt8>, titleLen: Int) {
        let data = Data(bytes: title, count: max(0, titleLen))
        guard let titleStr = String(data: data, encoding: .utf8) else { return }

        DispatchQueue.main.async { [weak self] in
            guard let window = self?.terminalView?.window else { return }
            window.title = titleStr
        }
    }

    /// The `restart` or `connect` UI event: the core reconnects transparently
    /// while the GUI keeps running, and suppresses the matching `on_exit`, so
    /// this is the only signal that nvim swapped underneath.
    fileprivate static func handleSessionSwap(_ ctx: UnsafeMutableRawPointer?, _ label: String, _ addrPtr: UnsafePointer<UInt8>?, _ addrLen: Int) {
        guard let ctx else { return }
        let core = Unmanaged<ZonvieCore>.fromOpaque(ctx).takeUnretainedValue()
        let addr = addrPtr.map { String(decoding: UnsafeBufferPointer(start: $0, count: addrLen), as: UTF8.self) } ?? ""
        core.advanceExternalWindowSessionGeneration()
        core.resetCoreReportedCursorGrid()
        ZonvieCore.appLog("\(label)=\(addr)")
    }

    /// The new session's grid ids restart and the core forgets its last cursor
    /// grid; forget ours too, or its first report of a reused id reads as a
    /// repeat. Queued behind the old session's reports, ahead of the new ones.
    private func resetCoreReportedCursorGrid() {
        DispatchQueue.main.async { [weak self] in self?.coreReportedCursorGrid = 1 }
    }



    // Exit code from Neovim (for propagation to main.swift)
    private static var exitCode: Int32 = 0

    /// Get the exit code set by Neovim (0 = normal, 1+ = error)
    static func getExitCode() -> Int32 {
        return exitCode
    }

    // Build-time version string from the Zig core (git describe).
    static func version() -> String {
        return String(cString: zonvie_version())
    }

    private func onExitFromNvim(exitCode: Int32) {
        ZonvieCore.exitCode = exitCode
        Self.appLog("[ZonvieCore] onExitFromNvim: code=\(exitCode) instance#\(instanceId)")
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            // Force Quit already closed this session.
            if self.sessionWindowClosed { return }

            // Multi-session: if other sessions remain, close ONLY this session's
            // window. The last session instead
            // stops the run loop so app.run() returns to main.swift's
            // Darwin.exit(exitCode), preserving nvim's exit code (matters in
            // --nofork mode); NSApp.terminate would exit(0) and lose it.
            let isLastSession = SessionManager.shared.sessions.count <= 1
            if let win = self.terminalView?.window, !isLastSession {
                self.closeSessionWindow(win)
                return
            }

            self.stopAppAsLastSession()
        }
    }

    /// Ends the process as the last (or only) session: saves the window
    /// frame, then stops the run loop so app.run() returns to main.swift's
    /// Darwin.exit(ZonvieCore.getExitCode()), which also flushes UserDefaults
    /// (a C exit() skips cfprefsd's natural drain). Callers set exitCode
    /// first; onExitFromNvim already did through its ZonvieCore.exitCode
    /// assignment above.
    private func stopAppAsLastSession() {
        if let win = terminalView?.window { Self.saveWindowFrame(win) }
        NSApp.stop(nil)
        let event = NSEvent.otherEvent(
            with: .applicationDefined,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            subtype: 0,
            data1: 0,
            data2: 0
        )
        if let event { NSApp.postEvent(event, atStart: true) }
    }

    private var sessionWindowClosed = false

    /// Force-flush the window's frame to UserDefaults (setFrameAutosaveName
    /// writes are in-memory; shutdown may bypass AppKit's natural flush).
    private static func saveWindowFrame(_ win: NSWindow) {
        if !win.frameAutosaveName.isEmpty { win.saveFrame(usingName: win.frameAutosaveName) }
    }

    /// Ends this session while other sessions keep the app running. close()
    /// bypasses windowShouldClose, so no quit request is re-triggered.
    private func closeSessionWindow(_ win: NSWindow) {
        sessionWindowClosed = true
        Self.saveWindowFrame(win)
        // The core sends no external-window close on exit, and the
        // app outlives this session, so its external windows would
        // stay on screen with a dead core behind them.
        pendingExternalWindowRequests.removeAll()
        for gridId in Array(externalWindows.keys) {
            if let window = removeInstalledExternalWindow(gridId: gridId) {
                Self.closeRemovedExternalWindow(window)
            }
        }
        for parked in parkedDecoratedWindows.values {
            Self.closeRemovedExternalWindow(parked.window)
        }
        parkedDecoratedWindows.removeAll()
        // Its message, prompt and mini panels are floating windows
        // of their own and would outlive it the same way.
        hideMessageWindow()
        hidePromptWindow()
        for state in miniWindows.values { state.window?.orderOut(nil) }
        // close() does not detach the views, and the key's keyUp now reaches
        // another session: nothing else would stop the repeat display link.
        keyInput.disarmKeyRepeatSynthesis("session closed")
        win.close()
    }

    // MARK: - External Window Support

    private var externalWindows: [Int64: NSWindow] = [:]
    /// Decorated windows ordered out at close, reused by the next open of the
    /// same grid. Absent from every map above, so nothing routes to or asks
    /// about them while hidden. Main thread.
    private var parkedDecoratedWindows: [Int64: (window: NSWindow, view: ExternalGridView)] = [:]

    /// Whether `window` is this session's: its main window or one of its
    /// external windows. Main thread.
    func owns(window: NSWindow) -> Bool {
        terminalView?.window === window || externalWindows.values.contains { $0 === window }
    }
    /// Tracks grid_id -> Neovim window handle for external windows
    private var externalWindowWinIds: [Int64: Int64] = [:]
    /// Main-thread-only token of the latest open applied to each installed
    /// window/view registry entry. Close callbacks use this to remove only the
    /// incarnation that existed when the close was ordered.
    private var externalWindowInstalledLifecycleTokens: [Int64: UInt64] = [:]
    private var externalWindowInstalledSessionGenerations: [Int64: UInt64] = [:]

    /// Where the next regular external window goes: a tab drag's drop point,
    /// or the origin the grid's window closed at. The rule is the core's.
    private var externalPlacement = zonvie_placement_memory()

    private static func monotonicMs() -> Int64 {
        Int64(ProcessInfo.processInfo.systemUptime * 1000)
    }
    /// Tracks external grid views (grid_id -> ExternalGridView).
    /// Mutations happen on main thread only (window create/close).
    /// Reads also happen from core thread (flush callbacks) under externalGridViewsLock.
    private var externalGridViews: [Int64: ExternalGridView] = [:]
    // Protected by externalGridViewsLock; rebuilt on layout changes only.
    private var gridSurfaceOwners: [Int64: Int64] = [:]
    private var pendingGridSurfaceOwners: [Int64: Int64]?
    private var surfaceOwnerRemovalScratch: [Int64] = []
    private var pendingGridDestroys: [Int64] = []
    /// Protects externalGridViews for cross-thread read access from core thread.
    private let externalGridViewsLock = NSLock()
    /// Per-flush snapshot scratch for external grid views (CORE THREAD ONLY —
    /// the on_flush_begin/on_flush_end callbacks). Reused with retained
    /// capacity so the flush hot path stops allocating a fresh Array (plus
    /// ARC traffic) twice per flush.
    private var extViewsScratch: [ExternalGridView] = []
    /// Core/RPC-thread transaction state. Contains only external surfaces that
    /// actually received content in the current flush.
    private var externalFlushAborted = false

    /// The main surface joins a flush on its first write, as an external one
    /// does below; a refusal cancels the whole flush the same way.
    func beginMainFlushIfNeeded() -> Bool {
        if externalFlushAborted || !coreFlushActive {
            return terminalView?.renderer.isFlushOpen ?? false
        }
        guard let renderer = terminalView?.renderer else {
            // Nothing received this surface's content, so the core must not
            // commit it; the retry resends everything once a view is wired.
            abortFlushAfterBeginFailure(surface: 1)
            return false
        }
        if renderer.isFlushOpen { return true }
        if renderer.beginFlush() { return true }
        abortFlushAfterBeginFailure(surface: 1)
        return false
    }

    private func beginExternalFlushIfNeeded(_ gridView: ExternalGridView) -> Bool {
        // Outside on_flush_begin..on_flush_end nothing would commit or cancel
        // the bracket; it would answer .alreadyOpen for good and never publish.
        if externalFlushAborted || !coreFlushActive { return false }
        gridView.renderTraceFlushId = renderTraceFlushId
        switch gridView.beginFlushIfNeeded() {
        case .alreadyOpen:
            return true
        case .opened:
            extViewsScratch.append(gridView)
            return true
        case .failed:
            abortFlushAfterBeginFailure(surface: gridView.gridId)
            return false
        }
    }

    /// A surface refused to open its bracket: abort the core's flush, the
    /// atlas transaction and every bracket this flush opened, and retry. The
    /// main renderer's abort is a no-op when it had not joined.
    private func abortFlushAfterBeginFailure(surface: Int64) {
        ZonvieCore.renderTrace("flush=\(renderTraceFlushId) event=surface_begin_failed surface=\(surface)")
        externalFlushAborted = true
        terminalView?.renderer.abortFlush()
        sharedResources?.abortFlushTransaction()
        if let core {
            zonvie_core_abort_flush(core)
        }
        for opened in extViewsScratch {
            opened.cancelFlush()
            _ = opened.consumeFlushFailed()
        }
        extViewsScratch.removeAll(keepingCapacity: true)
        scheduleFlushRetry()
    }
    private var externalWindowDelegates: [Int64: ExternalWindowDelegate] = [:]
    /// Pending background color configuration (applied when window is created).
    /// Vertex content is never kept for a window that does not exist yet:
    /// window creation drives a bracketed full resend instead. Main thread only.
    private var pendingExternalGridConfig: [Int64: (bgColor: NSColor?, rows: UInt32, cols: UInt32)] = [:]

    /// Pending external window requests (queued when terminalView or pipeline is not ready yet)
    private struct PendingExternalWindowRequest {
        let gridId: Int64
        let win: Int64
        let rows: UInt32
        let cols: UInt32
        let startRow: Int32
        let startCol: Int32
        let lifecycleToken: UInt64
        let sessionGeneration: UInt64
    }
    private var pendingExternalWindowRequests: [PendingExternalWindowRequest] = []
    private var externalResourceRetryDelayByGrid: [Int64: TimeInterval] = [:]
    private var externalWindowRetryDeadlineByGrid: [Int64: TimeInterval] = [:]

    // External-window callbacks can arrive on the core thread while their
    // AppKit work is queued on the main thread. A per-grid token prevents an
    // older open/retry from running after a newer update or close. The global
    // counter keeps tokens unique even after a closed grid's map entry is
    // removed and the same grid id is later reused.
    private var externalWindowLifecycleLock = os_unfair_lock()
    private var nextExternalWindowLifecycleToken: UInt64 = 0
    private var externalWindowLifecycleTokens: [Int64: UInt64] = [:]
    /// Close intent is published before its AppKit closure is enqueued. This
    /// lets a newer open closure that happens to run first retire the old
    /// installed incarnation instead of mistaking it for the new window.
    private var externalWindowPendingCloseTokens: [Int64: UInt64] = [:]
    private var externalWindowSessionGeneration: UInt64 = 0

    private func advanceExternalWindowSessionGeneration() {
        os_unfair_lock_lock(&externalWindowLifecycleLock)
        externalWindowSessionGeneration &+= 1
        os_unfair_lock_unlock(&externalWindowLifecycleLock)
    }

    private func currentExternalWindowSessionGeneration() -> UInt64 {
        os_unfair_lock_lock(&externalWindowLifecycleLock)
        let generation = externalWindowSessionGeneration
        os_unfair_lock_unlock(&externalWindowLifecycleLock)
        return generation
    }

    private func advanceExternalWindowLifecycleToken(
        gridId: Int64,
        recordsPendingClose: Bool = false
    ) -> UInt64 {
        os_unfair_lock_lock(&externalWindowLifecycleLock)
        nextExternalWindowLifecycleToken &+= 1
        let token = nextExternalWindowLifecycleToken
        externalWindowLifecycleTokens[gridId] = token
        if recordsPendingClose {
            externalWindowPendingCloseTokens[gridId] = token
        }
        os_unfair_lock_unlock(&externalWindowLifecycleLock)
        return token
    }

    private func pendingExternalWindowCloseToken(gridId: Int64) -> UInt64? {
        os_unfair_lock_lock(&externalWindowLifecycleLock)
        let token = externalWindowPendingCloseTokens[gridId]
        os_unfair_lock_unlock(&externalWindowLifecycleLock)
        return token
    }

    private func clearPendingExternalWindowCloseToken(gridId: Int64, token: UInt64) {
        os_unfair_lock_lock(&externalWindowLifecycleLock)
        if externalWindowPendingCloseTokens[gridId] == token {
            externalWindowPendingCloseTokens.removeValue(forKey: gridId)
        }
        os_unfair_lock_unlock(&externalWindowLifecycleLock)
    }

    private func isCurrentExternalWindowLifecycleToken(gridId: Int64, token: UInt64) -> Bool {
        os_unfair_lock_lock(&externalWindowLifecycleLock)
        let isCurrent = externalWindowLifecycleTokens[gridId] == token
        os_unfair_lock_unlock(&externalWindowLifecycleLock)
        return isCurrent
    }

    private func clearExternalWindowLifecycleToken(gridId: Int64, token: UInt64) {
        os_unfair_lock_lock(&externalWindowLifecycleLock)
        if externalWindowLifecycleTokens[gridId] == token {
            externalWindowLifecycleTokens.removeValue(forKey: gridId)
        }
        os_unfair_lock_unlock(&externalWindowLifecycleLock)
    }

    /// A close ordered at `closingToken` may remove an installed incarnation
    /// created by that action or any earlier action, but never a later one.
    /// Kept pure so lifecycle ordering can be covered without AppKit objects.
    static func externalWindowIncarnationCanBeClosed(
        installedToken: UInt64?,
        closingToken: UInt64
    ) -> Bool {
        guard let installedToken else { return true }
        return installedToken <= closingToken
    }

    /// A newer open must replace the installed normal window when an older
    /// close was already ordered but its main-queue cleanup has not run yet.
    static func externalWindowIncarnationMustBeReplaced(
        installedToken: UInt64?,
        pendingCloseToken: UInt64?,
        openingToken: UInt64,
        installedSessionGeneration: UInt64?,
        openingSessionGeneration: UInt64
    ) -> Bool {
        if let installedSessionGeneration,
           installedSessionGeneration < openingSessionGeneration {
            return true
        }
        guard let installedToken, let pendingCloseToken else { return false }
        return installedToken <= pendingCloseToken && pendingCloseToken < openingToken
    }

    /// Current cmdline firstc character (':', '/', '?', etc.)
    private var cmdlineFirstc: UInt8 = 0
    /// Cmdline icon view (for search/command icons)
    private var cmdlineIconView: NSImageView?
    /// Close badge in the msg_show window's top-left corner. One window,
    /// parked and reused between shows, so one badge.
    private var msgShowCloseButton: MsgCloseBadgeButton?
    /// The msg_show window's pointer and placement state (frontend_rules,
    /// shared with Windows). Main thread only.
    private var msgShowChrome = zonvie_msg_show_chrome()

    /// The msg_show close badge: reports the pointer entering and leaving it.
    /// Its look is drawn from the shared chrome state, not from NSButton's.
    final class MsgCloseBadgeButton: NSButton {
        var onHoverChange: ((Bool) -> Void)?
        private var hoverTrackingArea: NSTrackingArea?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
            // .activeAlways: these windows never become key.
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
            addTrackingArea(area)
            hoverTrackingArea = area
        }

        override func mouseEntered(with event: NSEvent) { onHoverChange?(true) }
        override func mouseExited(with event: NSEvent) { onHoverChange?(false) }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    /// Copy-content button installed on decorated external windows
    /// (ext_cmdline / ext_messages). Carries the grid it copies from so the
    /// action needs no side table keyed by button identity.
    final class CopyContentButton: NSButton {
        let gridId: Int64

        /// Wash drawn behind the icon while the pointer is over the button.
        /// Derived from the colorscheme rather than the system appearance, so
        /// it stays visible on both dark and light themes.
        var hoverBackgroundColor: NSColor = .clear {
            didSet { updateHoverBackground() }
        }
        private var isHovered = false
        private var hoverTrackingArea: NSTrackingArea?

        init(gridId: Int64) {
            self.gridId = gridId
            super.init(frame: .zero)
            wantsLayer = true
            layer?.cornerRadius = 4.0
            layer?.cornerCurve = .continuous
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let hoverTrackingArea {
                removeTrackingArea(hoverTrackingArea)
            }
            // .activeAlways for the same reason as acceptsFirstMouse: these
            // windows never become key, so .activeInKeyWindow would never fire.
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self
            )
            addTrackingArea(area)
            hoverTrackingArea = area
        }

        override func mouseEntered(with event: NSEvent) {
            isHovered = true
            updateHoverBackground()
        }

        override func mouseExited(with event: NSEvent) {
            isHovered = false
            updateHoverBackground()
        }

        private func updateHoverBackground() {
            layer?.backgroundColor = isHovered ? hoverBackgroundColor.cgColor : nil
        }

        // These windows are borderless and never become key, so without this a
        // click while the app is inactive would only raise the app.
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    /// Content view of the decorated message windows (msg_show / msg_history).
    ///
    /// Reports pointer enter/exit so the core can hold the view's auto-hide
    /// countdown while the user reads the message or reaches for the copy
    /// button. The tracking area covers the whole container, so moving onto the
    /// copy button — a subview with its own tracking area — is not an exit.
    final class MsgHoverContainerView: NSView {
        var onHoverChange: ((Bool) -> Void)?
        private var hoverTrackingArea: NSTrackingArea?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let hoverTrackingArea {
                removeTrackingArea(hoverTrackingArea)
            }
            // .activeAlways for the same reason as CopyContentButton: these
            // windows never become key.
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self
            )
            addTrackingArea(area)
            hoverTrackingArea = area
            reportPointerIfInside()
        }

        override func mouseEntered(with event: NSEvent) {
            onHoverChange?(true)
        }

        override func mouseExited(with event: NSEvent) {
            onHoverChange?(false)
        }

        /// AppKit posts no mouseEntered for an area installed under a pointer
        /// that never moves, and a message float routinely appears right under
        /// one. Without this the countdown would run while the user is already
        /// on the window. Only entry is reported: the core drops the flag
        /// itself when the view hides.
        private func reportPointerIfInside() {
            guard let window else { return }
            let pointInView = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            if bounds.contains(pointInView) {
                onHoverChange?(true)
            }
        }
    }

    /// Content view of the decorated cmdline window.
    ///
    /// AppKit resolves a drag destination by hit-testing and then walking UP
    /// the superview chain — never to a sibling underneath. The firstc icon and
    /// the copy button are stacked ABOVE the grid view, so a drop on the left
    /// icon strip or the right button would skip the registered
    /// ExternalGridView entirely and fall through to whatever is behind the
    /// window. Registering the container catches those and forwards.
    final class CmdlineDropContainerView: NSView {
        weak var dropTarget: ExternalGridView?

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            dropTarget?.draggingEntered(sender) ?? []
        }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            dropTarget?.performDragOperation(sender) ?? false
        }
    }

    /// Delegate for external window resize handling
    private class ExternalWindowDelegate: NSObject, NSWindowDelegate {
        weak var core: ZonvieCore?
        let gridId: Int64
        var cellWidthPx: CGFloat
        var cellHeightPx: CGFloat
        /// Transparent titlebar: shows the window buttons on hover while the window lives.
        var titlebarReveal: WindowButtonHoverReveal?
        /// When true, suppress tryResizeGrid in windowDidResize (programmatic resize from grid_resize).
        var suppressResizeCallback = false
        /// Last grid rows/cols set by applyExternalGridConfig (for exact change detection).
        var lastGridRows: UInt32 = 0
        var lastGridCols: UInt32 = 0
        /// Stationary-edge anchors detected from the user's live-resize drag.
        /// When grid_resize snaps the window to a cell-quantized size, the snap
        /// must keep the edge the user is NOT dragging fixed (default: top-left).
        var userResizeAnchorsBottom = false
        var userResizeAnchorsRight = false
        /// When the most recent live resize ended. The anchors describe one
        /// gesture, so they expire shortly after it: see anchorsDescribeCurrentGesture.
        private var liveResizeEndedAt = -Double.greatestFiniteMagnitude
        /// Previous window frame, used to detect which edges moved during live resize.
        private var previousFrame: NSRect?

        /// Neovim confirms a drag's final size a few milliseconds after mouse-up,
        /// so the anchors must outlive the gesture by a short grace period. They
        /// then expire on their own, keeping them out of later Neovim-driven
        /// resizes (:resize, <C-w>+, guifont change), which must anchor top-left.
        /// The window covers the observed ext-grid flush stalls with margin.
        var anchorsDescribeCurrentGesture: Bool {
            ProcessInfo.processInfo.systemUptime - liveResizeEndedAt < 0.25
        }

        init(core: ZonvieCore, gridId: Int64, cellWidthPx: CGFloat, cellHeightPx: CGFloat) {
            self.core = core
            self.gridId = gridId
            self.cellWidthPx = cellWidthPx
            self.cellHeightPx = cellHeightPx
            super.init()
        }

        func windowDidResize(_ notification: Notification) {
            guard let window = notification.object as? NSWindow else { return }
            let frame = window.frame
            defer { previousFrame = frame }

            // Skip resize callback when window is being resized programmatically
            // (from Neovim grid_resize). Only report back on user-initiated resizes.
            if suppressResizeCallback { return }

            if window.inLiveResize, let prev = previousFrame {
                // The stationary edge is the anchor the programmatic cell-snap
                // must preserve (macOS coords: minY = bottom edge).
                let bottomMoved = abs(prev.minY - frame.minY) > 0.5
                let topMoved = abs(prev.maxY - frame.maxY) > 0.5
                if topMoved != bottomMoved { userResizeAnchorsBottom = topMoved }
                let leftMoved = abs(prev.minX - frame.minX) > 0.5
                let rightMoved = abs(prev.maxX - frame.maxX) > 0.5
                if leftMoved != rightMoved { userResizeAnchorsRight = leftMoved }
            }

            guard let core = core else { return }

            let scale = window.backingScaleFactor
            let contentSize = window.contentView?.frame.size ?? window.frame.size

            // Calculate rows/cols from what the chrome leaves of the window.
            // A grid in its own font counts its rows and columns in that font.
            let grid = ZonvieCore.externalWindowChrome.gridSize(contentSize: contentSize)
            let widthPx = grid.width * scale
            let heightPx = grid.height * scale
            let gf = core.gridCellPx(gridId)
            let cols = UInt32(widthPx / (gf.map { CGFloat($0.cellWidthPx) } ?? cellWidthPx))
            let rows = UInt32(heightPx / (gf.map { CGFloat($0.cellHeightPx) } ?? cellHeightPx))

            ZonvieCore.appLog("[external_window] windowDidResize gridId=\(gridId) contentSize=\(contentSize) scale=\(scale) cellH=\(cellHeightPx) cellW=\(cellWidthPx) heightPx=\(heightPx) widthPx=\(widthPx) rows=\(rows) cols=\(cols) lastGridRows=\(lastGridRows) lastGridCols=\(lastGridCols) suppress=\(suppressResizeCallback)")

            // Skip if rows/cols match the last programmatic resize (from grid_resize).
            // windowDidResize can fire asynchronously after suppressResizeCallback
            // is cleared, so this check prevents overriding Neovim's grid dimensions.
            // While another size is out Neovim will end at that one, not at
            // lastGridRows/Cols, so even a size equal to the last grid must
            // be sent: the core queues it behind the one out.
            if rows == lastGridRows && cols == lastGridCols && !resizeOutstanding(rows: rows, cols: cols) {
                return
            }

            // Only resize if we have valid dimensions. The core keeps one
            // request out per window and sends the newest on each answer.
            if rows > 0 && cols > 0 {
                ZonvieCore.appLog("[external_window] resize gridId=\(gridId) rows=\(rows) cols=\(cols)")
                core.tryResizeGrid(gridId: gridId, rows: rows, cols: cols)
            }
        }

        /// The window is at a user size other than `rows` x `cols` that Neovim
        /// has not answered yet (zonvie_core_external_resize_outstanding).
        func resizeOutstanding(rows: UInt32, cols: UInt32) -> Bool {
            core?.externalResizeOutstanding(gridId: gridId, rows: rows, cols: cols) ?? false
        }

        func windowDidEndLiveResize(_ notification: Notification) {
            liveResizeEndedAt = ProcessInfo.processInfo.systemUptime
        }

        // The msg timer's gate counts external windows, so their Dock state
        // must re-evaluate it as the main window's does (AppDelegate).
        func windowDidMiniaturize(_ notification: Notification) {
            core?.scheduleMsgTimer()
        }

        func windowDidDeminiaturize(_ notification: Notification) {
            core?.scheduleMsgTimer()
        }

        func windowDidMove(_ notification: Notification) {
            // Keep previousFrame fresh so the first live-resize event after a
            // title-bar drag compares against the post-move frame.
            if let window = notification.object as? NSWindow {
                previousFrame = window.frame
            }
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            guard let core else { return true }
            // Keep the AppKit window and its Metal resources alive until
            // Neovim confirms the window close through on_external_window_close.
            // Closing locally first would leave the core continuing to submit
            // rows into a hidden, strongly-retained ExternalGridView.
            core.requestExternalWindowCloseFromUser(gridId: gridId)
            return false
        }

        func windowWillClose(_ notification: Notification) {
            ZonvieCore.appLog("[external_window] delegate: windowWillClose gridId=\(gridId)")
        }
    }

    /// Resize external windows when cell metrics change (e.g., guifont change).
    /// This updates window sizes to match new cell dimensions while keeping row/col counts.
    func resizeExternalWindows(cellWidthPx: CGFloat, cellHeightPx: CGFloat) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            ZonvieCore.appLog("[resizeExternalWindows] cellW=\(cellWidthPx) cellH=\(cellHeightPx)")

            for (gridId, window) in self.externalWindows {
                // Skip special windows (cmdline, popupmenu, msg_show, msg_history)
                // These are handled differently and don't need resize
                if self.classifyExternalGridKind(gridId) != .normal { continue }
                guard let gridView = self.externalGridViews[gridId],
                      let delegate = self.externalWindowDelegates[gridId] else { continue }
                // The delegate's counts: gridView.gridRows/gridCols are
                // core-thread bracket state.
                // New metrics go on the delegate before setFrame, so
                // windowDidResize cannot report a row count computed from the
                // old metrics -- also for a window not configured yet, whose
                // next user drag would otherwise count rows with the old size.
                delegate.cellWidthPx = cellWidthPx
                delegate.cellHeightPx = cellHeightPx
                let rows = delegate.lastGridRows
                let cols = delegate.lastGridCols
                guard rows > 0 && cols > 0 else { continue }
                // No grid resize round-trip: the core regenerates every
                // surface's rows for the new metrics (invalidate_glyph_cache),
                // as Windows relies on. Asking Neovim for rows+1 then rows made
                // every window grow a row and shrink, with two WinResized.
                let grid = Self.externalGridPx(rows: rows, cols: cols, font: self.gridCellPx(gridId),
                                               cellW: cellWidthPx, cellH: cellHeightPx)
                self.frameExternalWindow(window, gridView: gridView, delegate: delegate,
                                         gridPx: grid, applyAnchors: false)
                ZonvieCore.appLog("[resizeExternalWindows] gridId=\(gridId) rows=\(rows) cols=\(cols)")
            }
        }
    }

    /// A regular external window's grid in pixels. A grid in its own font
    /// fills the core's extent, its frame; the rest is `rows x cols` cells.
    /// The chrome round it is ExternalWindowChrome's.
    private static func externalGridPx(rows: UInt32, cols: UInt32, font: GridFontPx?,
                                       cellW: CGFloat, cellH: CGFloat) -> CGSize {
        // on_grid_font: a font grid's extent is its frame (zonvie_core.h).
        if let f = font {
            return CGSize(width: CGFloat(f.extentWidthPx), height: CGFloat(f.extentHeightPx))
        }
        return CGSize(width: CGFloat(cols) * cellW, height: CGFloat(rows) * cellH)
    }

    /// Size a regular external window so its grid is `gridPx` pixels, in the
    /// window's own scale (the main window's put a window on a different-DPI
    /// screen at a size whose drawable no longer matched the viewport), with
    /// the chrome round it. The resize callback is suppressed across setFrame.
    /// Anchors: top-left, except (`applyAnchors`) during a user drag that
    /// fixes the bottom or right edge; a font change always keeps the top-left.
    private func frameExternalWindow(
        _ window: NSWindow, gridView: ExternalGridView, delegate: ExternalWindowDelegate,
        gridPx: CGSize,
        applyAnchors: Bool = true, display: Bool = false
    ) {
        let scale = window.backingScaleFactor
        let chrome = Self.externalWindowChrome
        let content = chrome.contentSize(gridSize: CGSize(width: gridPx.width / scale, height: gridPx.height / scale))
        delegate.suppressResizeCallback = true
        let oldFrame = window.frame
        let anchorsApply = applyAnchors && (window.inLiveResize || delegate.anchorsDescribeCurrentGesture)
        let anchorBottom = anchorsApply && delegate.userResizeAnchorsBottom
        let anchorRight = anchorsApply && delegate.userResizeAnchorsRight
        let frameRect = window.frameRect(forContentRect: NSRect(origin: .zero, size: content))
        window.setFrame(NSRect(
            x: anchorRight ? oldFrame.maxX - frameRect.width : oldFrame.origin.x,
            y: anchorBottom ? oldFrame.origin.y : oldFrame.maxY - frameRect.height,
            width: frameRect.width,
            height: frameRect.height
        ), display: display)
        gridView.frame = chrome.viewFrame(contentSize: content)
        delegate.suppressResizeCallback = false
    }

    /// Custom NSWindow subclass for cmdline window.
    /// - Allows borderless window to become key window for IME input
    /// - Tracks position for persistence across cmdline show/hide cycles
    /// - Disables resize and prevents becoming main window to avoid focus stealing
    private class CmdlineWindow: NSWindow, NSWindowDelegate {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }  // Don't steal main from main window

        /// Saved position for next cmdline show (nil = use default center)
        static var savedOrigin: CGPoint?

        /// When true, suppress saving position (used during programmatic confirm-relative positioning)
        var suppressPositionSave = false

        /// Called when window is moved - save position (only for user-initiated moves)
        func windowDidMove(_ notification: Notification) {
            if suppressPositionSave { return }
            CmdlineWindow.savedOrigin = frame.origin
            ZonvieCore.appLog("[CmdlineWindow] saved position: \(frame.origin)")
        }
    }

    /// The core's reserved grid ids for the ext_* windows, from the ABI
    /// header rather than restated here.
    // Not private: ExternalGridView checks it to decide whether a file drop
    // should insert a path into the cmdline instead of opening the file.
    static let cmdlineGridId = Int64(ZONVIE_GRID_ID_CMDLINE)
    static let popupmenuGridId = Int64(ZONVIE_GRID_ID_POPUPMENU)
    static let messageGridId = Int64(ZONVIE_GRID_ID_MESSAGE)
    private static let msgHistoryGridId = Int64(ZONVIE_GRID_ID_MSG_HISTORY)
    private static let specialWindowCornerRadius: CGFloat = 4.0
    private static let specialWindowBorderLayerName = "ZonvieSpecialWindowBorder"

    /// Background for transparent windows that keep a drop shadow.
    /// A fully `.clear` background makes macOS compute the window's contact
    /// shadow against a transparent shape, which bleeds through the content's
    /// outermost pixel as a ~1px dark line around the window edge. A
    /// near-zero-alpha color gives the window a defined shape so the shadow
    /// renders cleanly while staying visually transparent. Matches the
    /// workaround used by kitty, Ghostty, and Neovide.
    private static let transparentShadowedWindowBackground = NSColor.white.withAlphaComponent(0.001)

    typealias TextPanel = (window: NSWindow, container: NSView, textField: NSTextField)

    /// Message panel for ext_messages (top-right for echo/error/warning)
    private var messagePanel: TextPanel?
    private var extFloatWindow: NSWindow? { messagePanel?.window }
    /// Work item for message auto-hide timer (timeout_ms based)
    private var messageAutoHideWorkItem: DispatchWorkItem?
    /// Pending messages for stack display (echo/error/warning only)
    private var pendingMessages: [(kind: String, content: String, hlId: Int32)] = []

    /// Prompt panel for confirm-view messages (centred on the app window)
    private var promptPanel: TextPanel?
    private var promptWindow: NSWindow? { promptPanel?.window }

    // MARK: - Mini View System (showmode/showcmd/ruler)

    /// Identifies a mini window type for routing
    enum MiniWindowId: String, Hashable, CaseIterable {
        case showmode
        case showcmd
        case ruler
        case custom  // For msg_show routed to mini view
    }

    struct MiniWindowState {
        var window: NSWindow?
        var label: NSTextField?
        var content: String = ""
        var isVisible: Bool { !content.isEmpty }
        var hideWorkItem: DispatchWorkItem? = nil
    }

    /// Dictionary of mini windows by type
    private var miniWindows: [MiniWindowId: MiniWindowState] = [:]

    /// Pmenu background color delivered by the core via on_popupmenu_show.
    /// Used as the container background for the popupmenu external grid view
    /// so that margin/padding areas always show the unselected (Pmenu) color.
    /// Updated on every popupmenu_show (including re-shows without hide).
    /// Written on the core thread, read on main as well, hence the lock.
    private var popupmenuBgColor: NSColor? {
        get { popupmenuBgColorLock.lock(); defer { popupmenuBgColorLock.unlock() }; return popupmenuBgColorStorage }
        set { popupmenuBgColorLock.lock(); popupmenuBgColorStorage = newValue; popupmenuBgColorLock.unlock() }
    }
    private var popupmenuBgColorStorage: NSColor? = nil
    private let popupmenuBgColorLock = NSLock()

    /// Track last cursor grid to detect transitions from external windows
    private var lastCursorGrid: Int64 = 1
    /// The grid the core last reported (main thread). Repeats are detected
    /// against this, not lastCursorGrid, which window creation also writes
    /// for a window the cursor may never enter.
    private var coreReportedCursorGrid: Int64 = 1


    private func onExternalWindow(
        gridId: Int64,
        win: Int64,
        rows: UInt32,
        cols: UInt32,
        startRow: Int32,
        startCol: Int32,
        lifecycleToken existingToken: UInt64? = nil,
        sessionGeneration existingSessionGeneration: UInt64? = nil
    ) {
        let lifecycleToken = existingToken ?? advanceExternalWindowLifecycleToken(gridId: gridId)
        let sessionGeneration = existingSessionGeneration ?? currentExternalWindowSessionGeneration()
        ZonvieCore.appLog("[external_window] open gridId=\(gridId) win=\(win) rows=\(rows) cols=\(cols) pos=(\(startRow),\(startCol)) blurEnabled=\(ZonvieConfig.shared.blurEnabled)")

        let openOnMain: () -> Void = { [weak self] in
            guard let self = self else { return }
            guard self.isCurrentExternalWindowLifecycleToken(gridId: gridId, token: lifecycleToken) else {
                ZonvieCore.appLog("[external_window] dropping stale open gridId=\(gridId) token=\(lifecycleToken)")
                return
            }
            // A close callback records its intent before enqueueing AppKit
            // cleanup. If this newer open closure runs first, remove exactly
            // the old installed normal-window incarnation now. The delayed
            // close then observes the newer installed token and preserves it.
            if self.classifyExternalGridKind(gridId) == .normal,
               let oldWindow = self.externalWindows[gridId],
               let installedToken = self.externalWindowInstalledLifecycleTokens[gridId],
               Self.externalWindowIncarnationMustBeReplaced(
                   installedToken: installedToken,
                   pendingCloseToken: self.pendingExternalWindowCloseToken(gridId: gridId),
                   openingToken: lifecycleToken,
                   installedSessionGeneration: self.externalWindowInstalledSessionGenerations[gridId],
                   openingSessionGeneration: sessionGeneration
               ) {
                self.detachSupersededExternalWindow(
                    gridId: gridId,
                    window: oldWindow,
                    installedToken: installedToken,
                    installedSessionGeneration: self.externalWindowInstalledSessionGenerations[gridId]
                )
            }
            self.externalWindowWinIds[gridId] = win
            let request = PendingExternalWindowRequest(gridId: gridId, win: win, rows: rows, cols: cols, startRow: startRow, startCol: startCol, lifecycleToken: lifecycleToken, sessionGeneration: sessionGeneration)

            guard let mainView = self.terminalView else {
                ZonvieCore.appLog("[external_window] no terminalView, queuing request for gridId=\(gridId)")
                self.queuePendingExternalWindowRequest(
                    request,
                    retryAfter: nil
                )
                return
            }

            let renderer = mainView.renderer!
            let cellW = CGFloat(renderer.cellWidthPx)
            let cellH = CGFloat(renderer.cellHeightPx)
            let scale = mainView.window?.backingScaleFactor ?? 1.0
            let specialKind = self.classifyExternalGridKind(gridId)
            let geometry = self.buildExternalWindowGeometry(
                kind: specialKind,
                rows: rows,
                cols: cols,
                cellW: cellW,
                cellH: cellH,
                scale: scale
            )

            if let existingWindow = self.externalWindows[gridId],
               let existingGridView = self.externalGridViews[gridId] {
                self.externalWindowInstalledLifecycleTokens[gridId] = lifecycleToken
                self.externalWindowInstalledSessionGenerations[gridId] = sessionGeneration
                guard specialKind != .normal else { return }
                // Nil for the message kinds: their layout places them.
                let preLayoutFrame = self.buildReusedDecoratedWindowFrame(
                    kind: specialKind,
                    existingWindow: existingWindow,
                    win: win,
                    startRow: startRow,
                    startCol: startCol,
                    mainView: mainView,
                    cellW: cellW,
                    cellH: cellH,
                    geometry: geometry
                )
                if let cmdWin = existingWindow as? CmdlineWindow {
                    cmdWin.suppressPositionSave = (preLayoutFrame != nil)
                }
                self.refreshDecoratedExternalWindow(
                    gridId: gridId,
                    window: existingWindow,
                    gridView: existingGridView,
                    rows: rows,
                    cols: cols,
                    preLayoutFrame: preLayoutFrame
                )
                return
            }

            // Pipeline readiness precedes AppKit host construction. A failed
            // Metal build is retried by the renderer with bounded backoff, so
            // a permanent failure cannot create/close NSWindows at 10 Hz.
            guard renderer.shared.ensurePipelineReady(view: mainView),
                  renderer.shared.pipeline != nil,
                  renderer.shared.sampler != nil else {
                ZonvieCore.appLog("[external_window] renderer pipelines not ready, queuing request for gridId=\(gridId)")
                self.queuePendingExternalWindowRequest(
                    request,
                    retryAfter: renderer.shared.pipelineRetryDelay()
                )
                return
            }

            let windowRect = self.buildInitialExternalWindowRect(
                kind: specialKind,
                gridId: gridId,
                win: win,
                startRow: startRow,
                startCol: startCol,
                mainView: mainView,
                cellW: cellW,
                cellH: cellH,
                scale: scale,
                geometry: geometry,
                sessionGeneration: sessionGeneration
            )

            let window: NSWindow
            let gridView: ExternalGridView
            if let parked = self.parkedDecoratedWindows.removeValue(forKey: gridId) {
                // The shell, view and queue from this grid's last showing; its
                // rows were released at close, so nothing old can be drawn.
                window = parked.window
                gridView = parked.view
                window.setFrame(windowRect, display: false)
                gridView.hideWindowUntilFirstPresent()
            } else {
                guard let commandQueue = renderer.metalDevice.makeCommandQueue() else {
                    let retryDelay = self.nextExternalResourceRetryDelay(gridId: gridId)
                    ZonvieCore.appLog("[external_window] required Metal resources unavailable; retrying gridId=\(gridId) in \(retryDelay)s")
                    self.queuePendingExternalWindowRequest(
                        request,
                        retryAfter: retryDelay
                    )
                    return
                }

                window = self.makeExternalHostWindow(
                    kind: specialKind,
                    contentRect: windowRect,
                    styleMask: self.styleMaskForExternalWindow(kind: specialKind)
                )
                self.applyExternalWindowSettings(window, kind: specialKind, win: win)

                gridView = ExternalGridView(
                    gridId: gridId,
                    device: renderer.metalDevice,
                    commandQueue: commandQueue,
                    initialRows: Int(rows),
                    atlas: renderer.glyphAtlas,
                    shared: renderer.shared,
                    blurEnabled: ZonvieConfig.shared.blurEnabled,
                    isDecoratedSurface: self.isDecoratedExternalGridKind(specialKind)
                )
                self.externalResourceRetryDelayByGrid.removeValue(forKey: gridId)
                self.externalWindowRetryDeadlineByGrid.removeValue(forKey: gridId)

                // Window construction can initialize Metal/AppKit resources and
                // process nested work. Do not publish a window if a newer close or
                // replacement request arrived while that work was in progress.
                guard self.isCurrentExternalWindowLifecycleToken(gridId: gridId, token: lifecycleToken) else {
                    ZonvieCore.appLog("[external_window] discarding stale constructed window gridId=\(gridId) token=\(lifecycleToken)")
                    window.close()
                    return
                }

                gridView.mainTerminalView = mainView  // Enable key event forwarding
                gridView.core = self

                self.attachExternalGridView(gridId: gridId, window: window, gridView: gridView, kind: specialKind, geometry: geometry)

                self.installExternalWindowDelegateIfNeeded(
                    gridId: gridId,
                    kind: specialKind,
                    window: window,
                    cellW: cellW,
                    cellH: cellH
                )
            }
            self.prepareExternalWindowForDisplay(window: window, kind: specialKind)
            self.registerExternalWindow(
                gridId: gridId,
                kind: specialKind,
                window: window,
                gridView: gridView,
                rows: rows,
                cols: cols,
                lifecycleToken: lifecycleToken,
                sessionGeneration: sessionGeneration
            )
            self.activateExternalWindow(
                gridId: gridId,
                kind: specialKind,
                window: window,
                gridView: gridView
            )

            self.applyPendingExternalState(gridId: gridId, window: window, gridView: gridView)

            // msg_show stacks below the msg_history just shown.
            if gridId == ZonvieCore.msgHistoryGridId {
                self.repositionMessageFloats()
            }

            if ZonvieConfig.shared.blurEnabled, let mainWindow = self.terminalView?.window {
                ZonvieCore.appLog("[DEBUG-BLUR-REFRESH] Re-applying blur to main window after external window shown")
                Self.applyWindowBlur(window: mainWindow, radius: ZonvieConfig.shared.window.blurRadius)
            }
        }
        // Never run AppKit construction inline from a flush callback. A retry
        // flush can execute on the main thread while holding core grid_mu, and
        // window decoration queries core APIs that acquire the same mutex.
        DispatchQueue.main.async(execute: openOnMain)
    }

    /// Keep one latest creation request per grid and optionally retry it later.
    private func queuePendingExternalWindowRequest(
        _ request: PendingExternalWindowRequest,
        retryAfter delay: TimeInterval?
    ) {
        guard isCurrentExternalWindowLifecycleToken(
            gridId: request.gridId,
            token: request.lifecycleToken
        ) else {
            return
        }
        if let index = pendingExternalWindowRequests.firstIndex(where: { $0.gridId == request.gridId }) {
            pendingExternalWindowRequests[index] = request
        } else {
            pendingExternalWindowRequests.append(request)
        }
        if let delay {
            let deadline = ProcessInfo.processInfo.systemUptime + delay
            externalWindowRetryDeadlineByGrid[request.gridId] = deadline
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.processPendingExternalWindows()
            }
        } else {
            externalWindowRetryDeadlineByGrid.removeValue(forKey: request.gridId)
        }
    }

    private func nextExternalResourceRetryDelay(gridId: Int64) -> TimeInterval {
        let delay = externalResourceRetryDelayByGrid[gridId] ?? 0.1
        externalResourceRetryDelayByGrid[gridId] = min(delay * 2, 5.0)
        return delay
    }

    /// Process requests queued while terminalView, pipelines, or GPU resources were unavailable.
    private func processPendingExternalWindows() {
        guard !pendingExternalWindowRequests.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        var requests: [PendingExternalWindowRequest] = []
        var deferred: [PendingExternalWindowRequest] = []
        requests.reserveCapacity(pendingExternalWindowRequests.count)
        deferred.reserveCapacity(pendingExternalWindowRequests.count)
        for request in pendingExternalWindowRequests {
            if let deadline = externalWindowRetryDeadlineByGrid[request.gridId],
               deadline > now {
                deferred.append(request)
            } else {
                externalWindowRetryDeadlineByGrid.removeValue(forKey: request.gridId)
                requests.append(request)
            }
        }
        pendingExternalWindowRequests = deferred
        guard !requests.isEmpty else { return }
        ZonvieCore.appLog("[external_window] processing \(requests.count) pending request(s)")
        for req in requests {
            guard isCurrentExternalWindowLifecycleToken(
                gridId: req.gridId,
                token: req.lifecycleToken
            ) else {
                continue
            }
            onExternalWindow(
                gridId: req.gridId,
                win: req.win,
                rows: req.rows,
                cols: req.cols,
                startRow: req.startRow,
                startCol: req.startCol,
                lifecycleToken: req.lifecycleToken,
                sessionGeneration: req.sessionGeneration
            )
        }
    }

    private struct ExternalGridBackground {
        let rgba: SIMD4<Float>

        var color: NSColor {
            NSColor(red: CGFloat(rgba.x), green: CGFloat(rgba.y), blue: CGFloat(rgba.z), alpha: CGFloat(rgba.w))
        }
    }

    /// Extract only atlas-independent metadata while the core callback's raw
    /// vertex pointer is valid. The returned value is allocation-free.
    private static func extractExternalGridBackground(
        verts: UnsafePointer<zonvie_vertex>?,
        vertCount: Int
    ) -> ExternalGridBackground? {
        guard let verts, vertCount > 0 else { return nil }
        for i in 0..<vertCount {
            let vertex = verts[i]
            if vertex.texCoord.0 < 0 {
                return ExternalGridBackground(
                    rgba: SIMD4<Float>(
                        vertex.color.0,
                        vertex.color.1,
                        vertex.color.2,
                        vertex.color.3
                    )
                )
            }
        }
        return nil
    }

    /// Configure the window layout (and default-bg clear) for a normal external grid.
    private func configureExternalGridFromRow(
        gridId: Int64,
        gridView: ExternalGridView,
        rows: UInt32,
        cols: UInt32,
        font: GridFontPx?
    ) {
        precondition(Thread.isMainThread, "configureExternalGridFromRow must be called on the main thread")
        ZonvieCore.appLog("[configureExtGridRow] gridId=\(gridId) rows=\(rows) cols=\(cols)")

        // No nested async hop: the resize must complete before
        // requestRedraw() so the drawable size stays in sync with the NDC viewport.
        guard let window = self.externalWindows[gridId] else {
            ZonvieCore.appLog("[configureExtGridRow] gridId=\(gridId) window not found, saving pending config")
            self.pendingExternalGridConfig[gridId] = (bgColor: nil, rows: rows, cols: cols)
            return
        }

        self.applyExternalGridConfig(
            gridId: gridId,
            window: window,
            gridView: gridView,
            bgColor: nil,
            rows: rows,
            cols: cols,
            font: font
        )
    }

    /// Apply background color and layout configuration to an external grid.
    /// Called from configureExternalGridFromRow (normal path) and onExternalWindow (pending config path).
    /// `font` is the font the grid's rows were drawn in, when the caller
    /// knows it; omitted, the committed table answers.
    private func applyExternalGridConfig(
        gridId: Int64,
        window: NSWindow,
        gridView: ExternalGridView,
        bgColor: NSColor?,
        rows: UInt32,
        cols: UInt32,
        font: GridFontPx?? = nil
    ) {
        if classifyExternalGridKind(gridId) != .normal {
            updateDecoratedExternalGrid(
                gridId: gridId,
                gridView: gridView,
                bgColor: bgColor,
                rows: rows,
                cols: cols
            )
            return
        }

        guard let mainView = self.terminalView, let renderer = mainView.renderer else { return }
        // A grid in its own font is framed in that font's cells.
        let gf = font ?? gridCellPx(gridId)
        let gridPx = Self.externalGridPx(rows: rows, cols: cols, font: gf,
                                         cellW: CGFloat(renderer.cellWidthPx),
                                         cellH: CGFloat(renderer.cellHeightPx))
        // Regular ext_windows grid: Neovim controls grid dimensions (<C-w>+, :resize, etc.).
        // Resize the OS window to match the grid size. Integer row/col counts
        // on the delegate, not the frame, so floating-point drift cannot
        // re-frame it.
        if let delegate = window.delegate as? ExternalWindowDelegate,
           rows != delegate.lastGridRows || cols != delegate.lastGridCols {
            // Recorded BEFORE setFrame: windowDidResize may run synchronously,
            // and its lastGridRows/Cols check keeps it from calling
            // tryResizeGrid with stale window dimensions.
            delegate.lastGridRows = rows
            delegate.lastGridCols = cols
            // A superseded answer is not framed; the newer size is out, and
            // its answer frames the window.
            if !delegate.resizeOutstanding(rows: rows, cols: cols) {
                frameExternalWindow(window, gridView: gridView, delegate: delegate,
                                    gridPx: gridPx, display: true)
            }
            ZonvieCore.appLog("[ext_windows] resized grid=\(gridId) rows=\(rows) cols=\(cols)")
        } else if gf != nil, let delegate = window.delegate as? ExternalWindowDelegate, !window.inLiveResize {
            // Same counts, other pixels: a font change the grid kept its
            // size through. Every surface is redrawn then, row 0 included.
            // The core's lock is taken only once the pixels differ: this
            // branch runs on every row-0 update of a font grid.
            let scale = window.backingScaleFactor
            let contentSize = window.contentView?.frame.size ?? window.frame.size
            let current = Self.externalWindowChrome.gridSize(contentSize: contentSize)
            if abs(current.width * scale - gridPx.width) >= 1 || abs(current.height * scale - gridPx.height) >= 1,
               !delegate.resizeOutstanding(rows: rows, cols: cols) {
                frameExternalWindow(window, gridView: gridView, delegate: delegate,
                                    gridPx: gridPx, applyAnchors: false, display: true)
            }
        }

        // Set clear color from the NormalFloat highlight group (external windows are floats).
        // Falls back to vertex-extracted bgColor if the group is not defined.
        let background = resolveExternalWindowBackground(kind: .normal, gridId: gridId, vertexBgColor: bgColor)
        gridView.setGridBackground(rgb: background.rgb, clearAlpha: background.clearAlpha)
    }

    /// Called when an external grid is closed.
    private func requestExternalWindowCloseFromUser(gridId: Int64) {
        precondition(Thread.isMainThread, "external window close requests must originate on the main thread")
        guard let core else { return }
        // The command is the core's, shared with Windows.
        let sent = zonvie_core_request_win_close(core, gridId) != 0
        ZonvieCore.appLog("[external_window] user close gridId=\(gridId) requested=\(sent)")
    }

    /// Remove only the installed incarnation identified by both object identity
    /// and lifecycle token. Pending row/config data is intentionally preserved:
    /// those callbacks are unversioned and may already describe the newer open.
    private func detachSupersededExternalWindow(
        gridId: Int64,
        window: NSWindow,
        installedToken: UInt64,
        installedSessionGeneration: UInt64?
    ) {
        precondition(Thread.isMainThread, "external window replacement must run on the main thread")
        guard externalWindows[gridId] === window,
              externalWindowInstalledLifecycleTokens[gridId] == installedToken,
              externalWindowInstalledSessionGenerations[gridId] == installedSessionGeneration else {
            return
        }

        _ = removeInstalledExternalWindow(gridId: gridId)
        Self.closeRemovedExternalWindow(window)
        ZonvieCore.appLog("[external_window] detached superseded window gridId=\(gridId) installedToken=\(installedToken)")
    }

    /// The teardown a superseded detach and a close share: forget the
    /// installed incarnation of `gridId` and return its window, not closed.
    private func removeInstalledExternalWindow(gridId: Int64) -> NSWindow? {
        externalWindowDelegates.removeValue(forKey: gridId)
        externalWindowInstalledLifecycleTokens.removeValue(forKey: gridId)
        externalWindowInstalledSessionGenerations.removeValue(forKey: gridId)
        externalGridViewsLock.lock()
        let removedView = externalGridViews.removeValue(forKey: gridId)
        terminalView?.renderer.shared.cellAge.drop(grid: gridId)
        terminalView?.renderer.shared.cellText.drop(grid: gridId)
        externalGridViewsLock.unlock()
        // The view's own vertex storage goes when the view does, not on
        // on_grid_destroy: that fires while this close is still queued and
        // would blank the window it is still drawing.
        removedView?.releaseGridBuffers(gridId: gridId)
        externalWindowWinIds.removeValue(forKey: gridId)
        // Nothing else evicts these once the grid is gone (a dead grid_id is
        // never re-queried); mirrors Windows closeExternalWindowOnUIThread.
        cachedViewports.removeValue(forKey: gridId)
        if cachedUrlState.gridId == gridId {
            cachedUrlState = (0, 0, 0, false)
        }
        return externalWindows.removeValue(forKey: gridId)
    }

    private static func closeRemovedExternalWindow(_ window: NSWindow) {
        window.delegate = nil
        // Release contentView before close so the ExternalGridView can
        // deallocate now instead of with the deferred NSWindow deallocation.
        window.contentView = nil
        window.close()
    }

    private func onExternalWindowClose(gridId: Int64) {
        let lifecycleToken = advanceExternalWindowLifecycleToken(
            gridId: gridId,
            recordsPendingClose: true
        )
        ZonvieCore.appLog("[external_window] close gridId=\(gridId)")

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let installedToken = self.externalWindowInstalledLifecycleTokens[gridId]
            let installedSessionGeneration = self.externalWindowInstalledSessionGenerations[gridId]
            let currentSessionGeneration = self.currentExternalWindowSessionGeneration()
            let closeIsLatestAction = self.isCurrentExternalWindowLifecycleToken(
                gridId: gridId,
                token: lifecycleToken
            )
            if installedToken == nil && !closeIsLatestAction {
                // A newer open detached the old window and is still building
                // its replacement. There is no old installed incarnation left
                // for this close to remove, and clearing unversioned pending
                // state here would corrupt that replacement.
                ZonvieCore.appLog("[external_window] preserving newer pending open gridId=\(gridId) closeToken=\(lifecycleToken)")
                self.clearPendingExternalWindowCloseToken(gridId: gridId, token: lifecycleToken)
                return
            }
            guard Self.externalWindowIncarnationCanBeClosed(
                installedToken: installedToken,
                closingToken: lifecycleToken
            ) else {
                ZonvieCore.appLog("[external_window] preserving newer incarnation gridId=\(gridId) installedToken=\(installedToken!) closeToken=\(lifecycleToken)")
                self.clearPendingExternalWindowCloseToken(gridId: gridId, token: lifecycleToken)
                return
            }

            self.externalGridViewsLock.lock()
            let removedView = self.externalGridViews[gridId]
            self.externalGridViewsLock.unlock()
            let removedWindow = self.removeInstalledExternalWindow(gridId: gridId)
            if gridId == ZonvieCore.messageGridId {
                zonvie_msg_show_chrome_reset(&self.msgShowChrome)
                self.applyMsgCloseBadgeLook()
            }

            // Drop config stashed before window creation for this grid.
            if closeIsLatestAction {
                self.pendingExternalGridConfig.removeValue(forKey: gridId)
            }

            // Drop any queued window-creation request for this gridId.
            // resetSessionState fires close callbacks for every external
            // grid at session boundary; if a request was queued (window
            // not yet created when the request landed in the queue),
            // a later processPendingExternalWindows() would otherwise
            // resurrect the stale gridId from the previous session.
            self.pendingExternalWindowRequests.removeAll {
                $0.gridId == gridId && $0.lifecycleToken <= lifecycleToken
            }
            self.externalResourceRetryDelayByGrid.removeValue(forKey: gridId)
            self.externalWindowRetryDeadlineByGrid.removeValue(forKey: gridId)

            if let window = removedWindow {
                // Preserve positions only for same-session tab close/reopen.
                // Session restart/connect must not transplant the previous
                // server's position into a reused grid id.
                // No installed generation is never the current one.
                zonvie_placement_save(
                    &self.externalPlacement, gridId, window.frame.origin.x, window.frame.origin.y,
                    installedSessionGeneration ?? currentSessionGeneration &+ 1, currentSessionGeneration)
                ZonvieCore.appLog("[external_window] saved position for gridId=\(gridId): \(window.frame.origin)")
                // The cmdline, popupmenu and message windows close on every
                // hide; rebuilding the shell, view and Metal queue each time
                // was the bulk of showing one. Their grid ids are fixed.
                if self.isDecoratedExternalGridKind(self.classifyExternalGridKind(gridId)),
                   let view = removedView {
                    window.orderOut(nil)
                    self.parkedDecoratedWindows[gridId] = (window, view)
                } else {
                    Self.closeRemovedExternalWindow(window)
                }
                ZonvieCore.appLog("[external_window] closed window for gridId=\(gridId)")
                // msg_show was stacked below msg_history: move it back up.
                if gridId == ZonvieCore.msgHistoryGridId {
                    self.repositionMessageFloats()
                }
            }

            // Force redraw of main terminal view to clear any residual artifacts
            // This is needed when blur is enabled because transparent layers may cache
            // content from overlapping windows
            if ZonvieConfig.shared.blurEnabled {
                self.terminalView?.needsDisplay = true
                // Also invalidate the blur layer to refresh
                if let contentView = self.terminalView?.window?.contentView {
                    contentView.needsDisplay = true
                    for subview in contentView.subviews {
                        if subview is NSVisualEffectView {
                            subview.needsDisplay = true
                        }
                    }
                }
            }

            self.clearExternalWindowLifecycleToken(gridId: gridId, token: lifecycleToken)
            self.clearPendingExternalWindowCloseToken(gridId: gridId, token: lifecycleToken)
        }
    }

    // MARK: - ext_windows Layout Operations

    /// Info about a window (main or external) for layout operations.
    private struct WindowLayoutInfo {
        let gridId: Int64
        let winId: Int64
        let frame: NSRect
        let window: NSWindow
    }

    /// Collect layout info for all visible windows. Must be called on main thread.
    /// Entries are OS windows, keyed by the surface id: the main window is 1
    /// whatever grids it holds, an external window its own root grid. It used
    /// to be registered as grid 2, which is only the main window's grid until
    /// that window is externalized — then two entries shared the id and a
    /// direction search from either one skipped both.
    private func allWindowLayoutInfos() -> [WindowLayoutInfo] {
        var result: [WindowLayoutInfo] = []

        if let mainWindow = terminalView?.window {
            result.append(WindowLayoutInfo(gridId: 1, winId: mainWindowTargetWinId(), frame: mainWindow.frame, window: mainWindow))
        }

        // External windows (skip special windows like cmdline/popupmenu/msg and hidden windows)
        for (gridId, window) in externalWindows {
            if gridId < 0 { continue }  // Skip special windows (cmdline=-100, popupmenu=-101, etc.)
            if !window.isVisible { continue }  // Skip hidden windows
            let winId = externalWindowWinIds[gridId] ?? 0
            result.append(WindowLayoutInfo(gridId: gridId, winId: winId, frame: window.frame, window: window))
        }

        return result
    }

    /// The surface that shows `gridId`: the external window that is the grid
    /// or hosts it, otherwise the main window (1) — including a grid whose
    /// host has no window yet. The one answer to "which window shows this
    /// grid" on the main thread; six places used to ask it five ways (the view
    /// registry, the owner map with two fallbacks, the core's
    /// `placed_by_surface`, "is it a window of its own"). The owner map is the
    /// one routing reads, staged first the way routing reads it.
    func showingSurfaceId(for gridId: Int64) -> Int64 {
        externalViewShowing(gridId: gridId)?.gridId ?? 1
    }

    /// The external view that shows `gridId`, or nil for the main window.
    func externalViewShowing(gridId: Int64) -> ExternalGridView? {
        externalGridViewsLock.lock()
        defer { externalGridViewsLock.unlock() }
        let owner = (pendingGridSurfaceOwners ?? gridSurfaceOwners)[gridId] ?? gridId
        return externalGridViews[owner]
    }

    /// The Neovim window a move INTO the main window lands on: the top-left
    /// split the main window still shows. Grid 2 is only that window until it
    /// is externalized.
    private func mainWindowTargetWinId() -> Int64 {
        guard let core else { return 0 }
        let mainSplit = getVisibleGridsCached()
            .filter { $0.gridId > 1 && $0.zindex <= 0 && showingSurfaceId(for: $0.gridId) == 1 }
            .min { ($0.startRow, $0.startCol) < ($1.startRow, $1.startCol) }
        return zonvie_core_get_win_id(core, mainSplit?.gridId ?? 2)
    }

    /// How far apart two window centres may be and still read as one row in
    /// reading order. Windows passes the same band, scaled.
    private static let windowLayoutRowBand: Double = 20

    /// `infos` as frames for the core's window-layout plan: top-left origin, y
    /// down, each id its index. AppKit is y-up, so y is -maxY; the plan only
    /// compares positions and moves top-left corners, so no screen height is
    /// needed.
    private func layoutFrames(_ infos: [WindowLayoutInfo]) -> [zonvie_win_frame] {
        infos.enumerated().map { index, info in
            zonvie_win_frame(
                id: Int64(index),
                x: Double(info.frame.minX),
                y: Double(-info.frame.maxY),
                w: Double(info.frame.width),
                h: Double(info.frame.height)
            )
        }
    }

    /// Plan a window-layout operation with the core's rule
    /// (zonvie_core_win_layout_plan) and apply every frame it changed. The
    /// direction search, reading order, swap, rotation and averaging were
    /// written out here and again on Windows, and had drifted.
    private func planAndApplyWindowLayout(op: Int32, arg: Int32, count: Int32, sourceGridId: Int64?, name: String) {
        let infos = allWindowLayoutInfos()
        var frames = layoutFrames(infos)
        var sourceIndex: Int64 = 0
        if let gridId = sourceGridId {
            let sourceId = showingSurfaceId(for: gridId)
            guard let index = infos.firstIndex(where: { $0.gridId == sourceId }) else {
                ZonvieCore.appLog("[ext_win] \(name): source grid=\(gridId) not found in \(infos.count) windows")
                return
            }
            sourceIndex = Int64(index)
        }
        let changed = frames.withUnsafeMutableBufferPointer { buffer in
            zonvie_core_win_layout_plan(op, arg, count, sourceIndex, Self.windowLayoutRowBand, buffer.baseAddress, buffer.count)
        }
        guard changed else { return }
        for (info, frame) in zip(infos, frames) {
            let newFrame = NSRect(x: frame.x, y: -frame.y - frame.h, width: frame.w, height: frame.h)
            if newFrame != info.frame { info.window.setFrame(newFrame, display: true) }
        }
        ZonvieCore.appLog("[ext_win] \(name): applied to \(infos.count) windows arg=\(arg) count=\(count)")
    }

    /// Handle win_move: swap this window's position with the nearest window in direction.
    private func handleWinMove(gridId: Int64, flags: Int32) {
        planAndApplyWindowLayout(op: Int32(ZONVIE_WIN_LAYOUT_MOVE), arg: flags, count: 1, sourceGridId: gridId, name: "handleWinMove")
    }

    /// Handle win_exchange: swap with the count-th window in reading order.
    private func handleWinExchange(gridId: Int64, count: Int32) {
        planAndApplyWindowLayout(op: Int32(ZONVIE_WIN_LAYOUT_EXCHANGE), arg: 0, count: count, sourceGridId: gridId, name: "handleWinExchange")
    }

    /// Handle win_rotate: cycle all window positions.
    private func handleWinRotate(direction: Int32, count: Int32) {
        planAndApplyWindowLayout(op: Int32(ZONVIE_WIN_LAYOUT_ROTATE), arg: direction, count: count, sourceGridId: nil, name: "handleWinRotate")
    }

    /// Handle win_resize_equal: make all windows equal size, top-left corners kept.
    private func handleWinResizeEqual() {
        planAndApplyWindowLayout(op: Int32(ZONVIE_WIN_LAYOUT_RESIZE_EQUAL), arg: 0, count: 0, sourceGridId: nil, name: "handleWinResizeEqual")
    }

    /// Run a synchronous frontend callback on the main thread without making
    /// the core/RPC thread wait forever. During teardown the main thread can be
    /// blocked in zonvie_core_stop/destroy while that thread is inside a
    /// callback; DispatchQueue.main.sync would then deadlock the join.
    /// Callbacks Neovim blocks on (clipboard get/set, win_move_cursor) wait
    /// the same 5s as Windows' clipboard bridge; Windows answers them without
    /// a UI-thread hop, so a main-thread stall must not turn into "none".
    nonisolated private static let blockingMainThreadTimeout: DispatchTimeInterval = .seconds(5)

    nonisolated private func performMainThreadCallback<T>(
        timeout: DispatchTimeInterval = .milliseconds(250),
        _ body: @escaping () -> T
    ) -> T? {
        if Thread.isMainThread { return body() }

        let state = MainThreadCallbackState<T>()

        DispatchQueue.main.async {
            state.lock.lock()
            guard !state.isCancelled else {
                state.lock.unlock()
                state.completed.signal()
                return
            }
            state.lock.unlock()

            let bodyResult = body()

            state.lock.lock()
            if !state.isCancelled {
                state.result = bodyResult
                state.isFinished = true
            }
            state.lock.unlock()
            state.completed.signal()
        }

        _ = state.completed.wait(timeout: .now() + timeout)
        state.lock.lock()
        defer { state.lock.unlock() }
        if state.isFinished { return state.result }
        state.isCancelled = true
        return nil
    }

    /// Handle win_move_cursor: find window in direction and return its win_id. Synchronous.
    private func handleWinMoveCursor(direction: Int32, count: Int32) -> Int64 {
        let work = { [weak self] () -> Int64 in
            guard let self else { return 0 }
            let infos = allWindowLayoutInfos()
            var targetWin: Int64 = 0

            // Find current cursor grid
            var cursorRow: Int32 = 0
            var cursorCol: Int32 = 0
            let cursorGrid = (core != nil) ? zonvie_core_get_cursor_position(core, &cursorRow, &cursorCol) : Int64(1)

            ZonvieCore.appLog("[ext_win] handleWinMoveCursor: cursorGrid=\(cursorGrid) direction=\(direction) count=\(count) infos=\(infos.map { "grid=\($0.gridId) win=\($0.winId) frame=\($0.frame)" })")

            // The window the cursor's grid is shown in — a float an external
            // window hosts is found through its host, which a lookup by grid
            // id missed and sent back to the main window.
            let currentId = showingSurfaceId(for: cursorGrid)
            guard let currentIndex = infos.firstIndex(where: { $0.gridId == currentId }) else {
                ZonvieCore.appLog("[ext_win] handleWinMoveCursor: cursorGrid=\(cursorGrid) not found in infos")
                return targetWin
            }

            let frames = layoutFrames(infos)
            let targetIndex = frames.withUnsafeBufferPointer { buffer in
                zonvie_core_win_layout_find(Int64(currentIndex), direction, count, buffer.baseAddress, buffer.count)
            }
            if targetIndex >= 0, Int(targetIndex) < infos.count {
                let target = infos[Int(targetIndex)]
                targetWin = target.winId
                ZonvieCore.appLog("[ext_win] handleWinMoveCursor: found target grid=\(target.gridId) win=\(target.winId) frame=\(target.frame)")
            } else {
                ZonvieCore.appLog("[ext_win] handleWinMoveCursor: no target found for direction=\(direction)")
            }
            return targetWin
        }

        let targetWin = performMainThreadCallback(timeout: Self.blockingMainThreadTimeout, work) ?? 0

        ZonvieCore.appLog("[ext_win] handleWinMoveCursor: direction=\(direction) count=\(count) -> win=\(targetWin)")
        return targetWin
    }

    /// Repaint every non-cursor background vertex that currently carries `from`
    /// with `to`. Decorated grids use this to swap the core's background colour
    /// for the window-chrome-adjusted one without touching glyphs, decorations
    /// or the cursor.
    ///
    /// Only background quads are considered (texCoord.0 < 0). The 0.005
    /// tolerance absorbs the float round-trip through the vertex colours; cells
    /// the core painted from a different highlight -- PmenuSel, for one -- miss
    /// it and keep their own colour, which is what leaves the popupmenu
    /// selection visible over a shader.
    private static func replaceDecoratedBackgroundColor(
        in adjustedVertices: inout [zonvie_vertex],
        from: (r: CGFloat, g: CGFloat, b: CGFloat),
        to: (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat)
    ) {
        let (origR, origG, origB) = from
        let (adjR, adjG, adjB, adjA) = to
        for i in adjustedVertices.indices {
            if (adjustedVertices[i].deco_flags & ZONVIE_DECO_CURSOR) != 0 { continue }
            if adjustedVertices[i].texCoord.0 < 0 {
                let vr = CGFloat(adjustedVertices[i].color.0)
                let vg = CGFloat(adjustedVertices[i].color.1)
                let vb = CGFloat(adjustedVertices[i].color.2)
                let tolerance: CGFloat = 0.005
                if abs(vr - origR) < tolerance && abs(vg - origG) < tolerance && abs(vb - origB) < tolerance {
                    adjustedVertices[i].color.0 = Float(adjR)
                    adjustedVertices[i].color.1 = Float(adjG)
                    adjustedVertices[i].color.2 = Float(adjB)
                    adjustedVertices[i].color.3 = Float(adjA)
                }
            }
        }
    }

    /// Called to update vertices for an external grid.
    private func prepareExternalVertexArray(
        gridId: Int64,
        vertices: [zonvie_vertex]
    ) -> (vertices: [zonvie_vertex], bgColor: NSColor?) {
        let kind = classifyExternalGridKind(gridId)
        guard kind != .normal else { return (vertices, nil) }

        // Core thread (on_vertices_row): the published flag, not the arrays a
        // main-thread switch rewrites.
        let shaderActive = terminalView?.renderer?.shared.shaderChainActive.withLock { $0 } ?? false

        // When a custom post-process shader is active, skip the decorated-surface
        // background rewrite below — the +0.05 "panel" lightening
        // (adjustedForCmdlineBackground) AND the `alpha = blur ? 0 : 1` opacity
        // override. A shader that keys its effect on background luminance (e.g.
        // hyperspace: draw stars only where max(rgb) < ~0.12) needs the cmdline
        // to carry the SAME raw, darker, low-alpha background the main window
        // does; the lighten + opaque override pushes it above that cutoff, so the
        // effect the main window shows vanishes here. The core already sends the
        // cmdline background transparent, so leaving its vertices untouched
        // matches the main window (the shader supplies the panel distinction).
        // NOTE: popupmenu is handled in its own branch below — it is NOT skipped,
        // because the core sends its cells OPAQUE (alpha 1). It needs the alpha
        // override to force them transparent so the shader shows through; only
        // the +0.05 lightening is dropped under a shader.
        let firstBg: NSColor? = kind == .popupmenu ? nil : vertices.withUnsafeBufferPointer {
            ZonvieCore.extractExternalGridBackground(verts: $0.baseAddress, vertCount: $0.count)?.color
        }
        if kind != .popupmenu, shaderActive {
            return (vertices, firstBg)
        }

        // For popupmenu, the container bg color comes from the core callback
        // (on_popupmenu_show delivers resolved Pmenu bg). We do NOT inspect
        // vertex colors because the grid is sent row-by-row and the selected
        // row's PmenuSel would be mistaken for the dominant color. Cmdline and
        // msg grids use their first bg vertex.
        guard let bgColor = kind == .popupmenu ? self.popupmenuBgColor : firstBg else {
            return (vertices, nil)
        }

        // Only the popupmenu gets here under a shader: skip the +0.05 lightening
        // and force the default cells fully transparent (alpha 0) so a
        // luminance-keyed shader draws through them exactly as it does on the
        // cmdline / main window. PmenuSel cells do not match origBg, so they
        // stay opaque (selection remains visible over the shader).
        var adjustedVertices = vertices
        let adjustedBg = shaderActive ? bgColor : bgColor.adjustedForCmdlineBackground()
        var adjR: CGFloat = 0, adjG: CGFloat = 0, adjB: CGFloat = 0, adjA: CGFloat = 0
        adjustedBg.usingColorSpace(.sRGB)?.getRed(&adjR, green: &adjG, blue: &adjB, alpha: &adjA)

        var origR: CGFloat = 0, origG: CGFloat = 0, origB: CGFloat = 0, origA: CGFloat = 1
        bgColor.usingColorSpace(.sRGB)?.getRed(&origR, green: &origG, blue: &origB, alpha: &origA)
        // Under 'pumblend' (the popupmenu colour's alpha, onPopupmenuShow)
        // the Pmenu cells let the container's fill through as they do under
        // blur: the fill carries the menu's alpha once, where an opaque cell
        // over it would hide what is behind the window. The core flags these
        // cells ZONVIE_DECO_BLEND_BG then, so the shaders honour the 0.
        adjA = (shaderActive || ZonvieConfig.shared.blurEnabled || origA < 1.0) ? 0.0 : 1.0

        ZonvieCore.replaceDecoratedBackgroundColor(
            in: &adjustedVertices,
            from: (origR, origG, origB),
            to: (adjR, adjG, adjB, adjA)
        )
        return (adjustedVertices, bgColor)
    }

    private enum ExternalGridKind {
        case normal
        case cmdline
        case popupmenu
        case msgShow
        case msgHistory
    }

    private func isDecoratedExternalGridKind(_ kind: ExternalGridKind) -> Bool {
        kind != .normal
    }

    private func externalGridKindLogLabel(_ kind: ExternalGridKind) -> String {
        switch kind {
        case .cmdline:
            return "cmdline"
        case .popupmenu:
            return "popupmenu"
        case .msgShow:
            return "msg_show"
        case .msgHistory:
            return "msg_history"
        case .normal:
            return "regular"
        }
    }

    private struct DecoratedGridContext {
        let window: NSWindow
        let containerView: NSView
        let renderer: GridSurfaceRenderer
        let scale: CGFloat
    }

    private struct DecoratedExternalLayout {
        let containerFrame: NSRect
        let gridFrame: NSRect
        let windowFrame: NSRect
        let iconFrame: NSRect?
        let linkedMsgShowFrame: NSRect?
        var copyButtonFrame: NSRect? = nil
        var closeButtonFrame: NSRect? = nil
    }

    /// Copy button position: trailing edge of the container. The single-row
    /// cmdline centres it vertically; the multi-row message surfaces pin it to
    /// the top so it does not drift to the middle of a tall history window.
    private func copyButtonFrame(
        containerWidth: CGFloat,
        containerHeight: CGFloat,
        alignTop: Bool
    ) -> NSRect {
        let size = ZonvieConfig.copyButtonSize
        let centredY = (containerHeight - size) / 2
        // AppKit's origin is bottom-left, so "top" is the larger y. The max()
        // keeps a container too short for the inset from pushing the button
        // above its own bounds.
        let topY = containerHeight - size - ZonvieConfig.copyButtonMarginRight
        return NSRect(
            x: containerWidth - size - ZonvieConfig.copyButtonMarginRight,
            y: alignTop ? max(topY, centredY) : centredY,
            width: size,
            height: size
        )
    }

    private struct ExternalWindowGeometry {
        let contentWidth: CGFloat
        let contentHeight: CGFloat
        let containerWidth: CGFloat
        let containerHeight: CGFloat
        let windowWidth: CGFloat
        let windowHeight: CGFloat
    }

    private func makeExternalHostWindow(
        kind: ExternalGridKind,
        contentRect: NSRect,
        styleMask: NSWindow.StyleMask
    ) -> NSWindow {
        switch kind {
        case .cmdline:
            let cmdlineWindow = CmdlineWindow(
                contentRect: contentRect,
                styleMask: styleMask,
                backing: .buffered,
                defer: false
            )
            cmdlineWindow.delegate = cmdlineWindow
            cmdlineWindow.suppressPositionSave = (self.promptWindow?.isVisible == true)
            return cmdlineWindow

        case .normal where ZonvieConfig.shared.externalTitlebarLayout.windowKind == .captionless:
            return CaptionlessWindow(
                contentRect: contentRect,
                styleMask: styleMask,
                backing: .buffered,
                defer: false
            )

        case .normal, .popupmenu, .msgShow, .msgHistory:
            return NSWindow(
                contentRect: contentRect,
                styleMask: styleMask,
                backing: .buffered,
                defer: false
            )
        }
    }

    /// The floating-panel recipe shared by the ext-UI popupmenu/message
    /// windows and the standalone short-message and prompt windows.
    /// hidesOnDeactivate is the only setting the callers disagree on.
    private static func applyFloatingPanelSettings(_ window: NSWindow, hidesOnDeactivate: Bool) {
        window.hasShadow = true
        window.level = .floating
        window.isOpaque = false
        window.backgroundColor = transparentShadowedWindowBackground
        window.hidesOnDeactivate = hidesOnDeactivate
        window.isReleasedWhenClosed = false
    }

    /// The rounded, optionally blur-tinted container the three standalone
    /// panels put inside their borderless window.
    private static func makeRoundedPanelContainer(
        width: CGFloat,
        height: CGFloat,
        background: NSColor,
        border: NSColor,
        borderWidth: CGFloat
    ) -> NSView {
        let containerView = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        containerView.wantsLayer = true
        containerView.layer?.cornerRadius = 8.0
        containerView.layer?.masksToBounds = true
        containerView.layer?.backgroundColor = panelBackground(background)
        containerView.layer?.borderColor = border.cgColor
        containerView.layer?.borderWidth = borderWidth
        return containerView
    }

    private static func panelBackground(_ background: NSColor) -> CGColor {
        guard ZonvieConfig.shared.blurEnabled else { return background.cgColor }
        return background.withAlphaComponent(CGFloat(ZonvieConfig.shared.backgroundAlpha)).cgColor
    }

    /// The mini windows' variant: a shade more translucent than the toast.
    private static func miniPanelBackground(_ background: NSColor) -> CGColor {
        guard ZonvieConfig.shared.blurEnabled else { return background.withAlphaComponent(0.9).cgColor }
        return background.withAlphaComponent(CGFloat(ZonvieConfig.shared.backgroundAlpha) * 0.8).cgColor
    }

    /// The font both text panels use: 85% of the editor cell, at least 12pt.
    private static func textPanelFont(cellHeightPx: Float, scale: CGFloat) -> NSFont {
        NSFont.monospacedSystemFont(ofSize: max(12, (CGFloat(cellHeightPx) / scale) * 0.85), weight: .regular)
    }

    /// A text panel's width for `content`, and the text's wrapped height.
    private static func measureTextPanel(_ content: String, font: NSFont, maxWidth: CGFloat,
                                         padding: CGFloat) -> (width: CGFloat, textHeight: CGFloat) {
        let box = content.boundingRect(
            with: CGSize(width: maxWidth - (padding * 2), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font],
            context: nil
        )
        return (max(100, min(maxWidth, box.width + (padding * 2) + 10)), box.height)
    }

    /// The borderless text panel the ext-float toast and the confirm prompt
    /// share. Every call applies the current font and colours, so a guifont or
    /// colorscheme change reaches a panel that already exists. The caller
    /// orders it in (orderPanelFront).
    private static func showTextPanel(
        existing: TextPanel?,
        frame: NSRect,
        content: String,
        font: NSFont,
        fg: NSColor,
        bg: NSColor,
        border: NSColor,
        borderWidth: CGFloat,
        padding: CGFloat
    ) -> TextPanel {
        let textFrame = NSRect(x: padding, y: padding, width: frame.width - (padding * 2), height: frame.height - (padding * 2))
        if let existing {
            existing.textField.stringValue = content
            existing.textField.font = font
            existing.textField.textColor = fg
            existing.container.layer?.backgroundColor = panelBackground(bg)
            existing.container.layer?.borderColor = border.cgColor
            existing.window.setFrame(frame, display: true)
            existing.container.frame = NSRect(x: 0, y: 0, width: frame.width, height: frame.height)
            existing.textField.frame = textFrame
            return existing
        }

        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        // `false` here is what the cmdline window takes deliberately, and
        // it pays for it by following activation with its level (see
        // floatingPanelLevel). Nothing here needs to outlive
        // deactivation: a config.toml parse error reaches the toast with
        // timeout 0 and no close button, and a `.floating` panel that never
        // hides would sit above every other application.
        applyFloatingPanelSettings(window, hidesOnDeactivate: true)

        let containerView = makeRoundedPanelContainer(
            width: frame.width, height: frame.height,
            background: bg, border: border, borderWidth: borderWidth)

        let textField = NSTextField(frame: textFrame)
        textField.stringValue = content
        textField.font = font
        textField.textColor = fg
        textField.backgroundColor = .clear
        textField.isBordered = false
        textField.isEditable = false
        textField.isSelectable = false
        textField.drawsBackground = false
        textField.alignment = .left
        textField.lineBreakMode = .byWordWrapping
        textField.maximumNumberOfLines = 0

        containerView.addSubview(textField)
        window.contentView = containerView

        if ZonvieConfig.shared.blurEnabled {
            applyWindowBlur(window: window, radius: ZonvieConfig.shared.window.blurRadius)
        }

        return (window, containerView, textField)
    }

    private func applyExternalWindowSettings(
        _ window: NSWindow,
        kind: ExternalGridKind,
        win: Int64
    ) {
        switch kind {
        case .cmdline:
            window.hasShadow = true
            window.isOpaque = false
            window.backgroundColor = Self.transparentShadowedWindowBackground
            window.isMovableByWindowBackground = true
            // Stays visible while another app is frontmost, so a file can be
            // dragged onto it from Finder. The level follows activation
            // instead (see floatingPanelLevel) — a .floating window that
            // never hides would sit above every other app's windows.
            window.hidesOnDeactivate = false
            window.level = floatingPanelLevel()

        case .popupmenu, .msgShow, .msgHistory:
            Self.applyFloatingPanelSettings(window, hidesOnDeactivate: true)
            window.level = floatingPanelLevel()

        case .normal:
            window.title = "Window \(win)"
            ZonvieConfig.shared.externalTitlebarLayout.apply(to: window)
        }

        window.isReleasedWhenClosed = false
    }

    /// The self-drawn title band over a normal external window's grid
    /// (`TitlebarLayout.titleBand`); 0 when the window has none.
    private static var externalTitleBandPt: CGFloat {
        ZonvieConfig.shared.externalTitlebarLayout.titleBand ? TitlebarBand.heightPt : 0
    }

    /// A normal external window's chrome round its grid, from the config.
    private static var externalWindowChrome: ExternalWindowChrome {
        ExternalWindowChrome(layout: ZonvieConfig.shared.externalTitlebarLayout,
                             bandPt: externalTitleBandPt,
                             columnPt: ZonvieConfig.shared.scrollbar.columnWidthPt,
                             rowPt: ZonvieConfig.shared.scrollbar.rowHeightPt)
    }

    /// The band takes the editor's default colours; blur keeps it clear. An
    /// editor card lies on the ground the main window's has, with its border.
    private func applyExternalChromeColors(_ window: NSWindow) {
        if let band = window.contentView?.subviews.first(where: { $0 is TitleBandView }) as? TitleBandView {
            let bg = ZonvieConfig.shared.blurEnabled ? NSColor.clear
                : defaultColors.bg == 0xFFFF_FFFF ? NSColor.windowBackgroundColor : Self.rgbColor(defaultColors.bg)
            band.setColors(background: bg,
                           foreground: defaultColors.fg == 0xFFFF_FFFF ? .labelColor : Self.rgbColor(defaultColors.fg))
        }
        guard Self.externalWindowChrome.hasCard,
              let container = window.contentView,
              let card = container.subviews.first(where: { $0 is ExternalGridView }),
              let containerLayer = container.layer, let cardLayer = card.layer else { return }
        // Unknown bg until Neovim sends one: the main surface starts black too.
        let bgRGB = defaultColors.bg == 0xFFFF_FFFF ? 0 : defaultColors.bg
        let alpha = CGFloat(resolveSurfaceClearAlpha(blurEnabled: ZonvieConfig.shared.blurEnabled, decoratedSurface: false))
        func cg(_ rgb: UInt32) -> CGColor { Self.rgbColor(rgb).withAlphaComponent(alpha).cgColor }
        containerLayer.backgroundColor = cg(TabSidebarView.islandGroundRGB(bgRGB: bgRGB))
        cardLayer.borderColor = cg(EditorCardLayout.borderRGB(bgRGB: bgRGB))
        // One device pixel, as the main card's shader draws it.
        cardLayer.borderWidth = 1 / window.backingScaleFactor
    }

    private func buildExternalWindowGeometry(
        kind: ExternalGridKind,
        rows: UInt32,
        cols: UInt32,
        cellW: CGFloat,
        cellH: CGFloat,
        scale: CGFloat
    ) -> ExternalWindowGeometry {
        var contentWidth = CGFloat(cols) * cellW / scale
        let contentHeight = CGFloat(rows) * cellH / scale

        let cmdlinePadding: CGFloat = kind == .cmdline ? ZonvieConfig.cmdlinePadding : 0.0
        let popupmenuPadding: CGFloat = kind == .popupmenu ? Self.popupmenuTextInsetPt : 0.0
        let msgPadding: CGFloat = (kind == .msgShow || kind == .msgHistory) ? 8.0 : 0.0
        let shadowMargin: CGFloat = kind == .cmdline ? 150.0 : 0.0
        let cmdlineIconTotalWidth: CGFloat = kind == .cmdline ? ZonvieConfig.cmdlineIconTotalWidth : 0.0

        if kind == .cmdline, let screen = terminalView?.window?.screen ?? NSScreen.main {
            let maxContentWidth = screen.visibleFrame.width - (cmdlinePadding * 2) - cmdlineIconTotalWidth - copyButtonReservedWidth(for: kind) - ZonvieConfig.cmdlineScreenMargin
            contentWidth = min(contentWidth, maxContentWidth)
        }

        // Only a normal window has chrome round its grid: the title band,
        // the "column" scrollbar strip (hostsScrollbar) and the editor card.
        let chrome = kind == .normal ? Self.externalWindowChrome.grid : EdgeInsetsPt()
        let containerWidth = contentWidth + (cmdlinePadding * 2) + cmdlineIconTotalWidth + (popupmenuPadding * 2) + (msgPadding * 2) + copyButtonReservedWidth(for: kind) + closeButtonReservedWidth(for: kind) + chrome.horizontal
        let containerHeight = contentHeight + (cmdlinePadding * 2) + (popupmenuPadding * 2) + (msgPadding * 2)
        let windowWidth = containerWidth + (shadowMargin * 2)
        let windowHeight = containerHeight + (shadowMargin * 2) + chrome.vertical

        return ExternalWindowGeometry(
            contentWidth: contentWidth,
            contentHeight: contentHeight,
            containerWidth: containerWidth,
            containerHeight: containerHeight,
            windowWidth: windowWidth,
            windowHeight: windowHeight
        )
    }

    private func styleMaskForExternalWindow(kind: ExternalGridKind) -> NSWindow.StyleMask {
        switch kind {
        case .normal:
            // Transparent adds .fullSizeContentView: frame and content rects
            // then coincide, so the grid fills the window and the frame math
            // in frameExternalWindow still holds.
            return ZonvieConfig.shared.externalTitlebarLayout.styleMask([.titled, .closable, .resizable])
        case .cmdline, .popupmenu, .msgShow, .msgHistory:
            return [.borderless]
        }
    }

    private func attachExternalGridView(
        gridId: Int64,
        window: NSWindow,
        gridView: ExternalGridView,
        kind: ExternalGridKind,
        geometry: ExternalWindowGeometry
    ) {
        if kind != .normal {
            self.installDecoratedExternalWindowShell(
                gridId: gridId,
                kind: kind,
                window: window,
                gridView: gridView,
                containerWidth: geometry.containerWidth,
                containerHeight: geometry.containerHeight
            )
            return
        }

        let bandPt = Self.externalTitleBandPt
        let chrome = Self.externalWindowChrome
        if bandPt > 0 || chrome.hasCard {
            // The band sits above the grid view, and the card's ground round
            // it; the view keeps the rest. Fixed margins: autoresizing keeps
            // the chrome's insets through a resize.
            let contentSize = CGSize(width: geometry.windowWidth, height: geometry.windowHeight)
            let container = NSView(frame: NSRect(origin: .zero, size: contentSize))
            gridView.frame = chrome.viewFrame(contentSize: contentSize)
            gridView.autoresizingMask = [.width, .height]
            container.addSubview(gridView)
            if chrome.hasCard {
                // The card is the view itself, clipped round; the grid sits
                // inside its padding, the scroller along its right edge. The
                // compositor clips and strokes it: no extra pass per frame.
                container.wantsLayer = true
                gridView.wantsLayer = true
                gridView.layer?.cornerRadius = EditorCardLayout.radiusPt
                gridView.layer?.cornerCurve = .circular
                gridView.layer?.masksToBounds = true
                gridView.viewportOriginPt = chrome.gridOriginInView
            }
            let sb = chrome.scrollbarInView
            gridView.scrollbarCardInsetsPt = (right: sb.right, top: sb.top, bottom: sb.bottom)
            let hsb = chrome.horizontalScrollbarInView
            gridView.horizontalScrollbarInsetsPt = (left: hsb.left, right: hsb.right, bottom: hsb.bottom)
            if bandPt > 0 {
                let band = TitleBandView(leadingReservePt: TitlebarBand.controlsWidthPt)
                band.frame = NSRect(x: 0, y: geometry.windowHeight - bandPt, width: geometry.windowWidth, height: bandPt)
                band.autoresizingMask = [.width, .minYMargin]
                band.title = window.title
                container.addSubview(band)
            }
            window.contentView = container
            applyExternalChromeColors(window)
        } else {
            gridView.frame = NSRect(x: 0, y: 0, width: geometry.windowWidth, height: geometry.windowHeight)
            window.contentView = gridView
        }
        if kind == .normal, ZonvieConfig.shared.externalTitlebarLayout.captionless {
            // The grid reaches the window top: the band's drag bar moves the window.
            let bar = TitlebarDragBar(frame: .zero)
            bar.translatesAutoresizingMaskIntoConstraints = false
            gridView.addSubview(bar)
            NSLayoutConstraint.activate([
                bar.leadingAnchor.constraint(equalTo: gridView.leadingAnchor),
                bar.trailingAnchor.constraint(equalTo: gridView.trailingAnchor),
                bar.topAnchor.constraint(equalTo: gridView.topAnchor),
                bar.heightAnchor.constraint(equalToConstant: TitlebarBand.heightPt),
            ])
        }
        if ZonvieConfig.shared.blurEnabled {
            window.isOpaque = false
            window.backgroundColor = Self.transparentShadowedWindowBackground
        }
    }

    private func installExternalWindowDelegateIfNeeded(
        gridId: Int64,
        kind: ExternalGridKind,
        window: NSWindow,
        cellW: CGFloat,
        cellH: CGFloat
    ) {
        guard kind == .normal else { return }

        let delegate = ExternalWindowDelegate(
            core: self,
            gridId: gridId,
            cellWidthPx: cellW,
            cellHeightPx: cellH
        )
        window.delegate = delegate
        if ZonvieConfig.shared.externalTitlebarLayout.captionless {
            delegate.titlebarReveal = WindowButtonHoverReveal(window: window)
        }
        self.externalWindowDelegates[gridId] = delegate
    }

    private func prepareExternalWindowForDisplay(window: NSWindow, kind: ExternalGridKind) {
        window.orderFront(nil)
        if ZonvieConfig.shared.blurEnabled && kind == .normal {
            Self.applyWindowBlur(window: window, radius: ZonvieConfig.shared.window.blurRadius)
        }
    }

    private func registerExternalWindow(
        gridId: Int64,
        kind: ExternalGridKind,
        window: NSWindow,
        gridView: ExternalGridView,
        rows: UInt32,
        cols: UInt32,
        lifecycleToken: UInt64,
        sessionGeneration: UInt64
    ) {
        self.externalWindows[gridId] = window
        self.externalWindowInstalledLifecycleTokens[gridId] = lifecycleToken
        self.externalWindowInstalledSessionGenerations[gridId] = sessionGeneration
        self.externalGridViewsLock.lock()
        self.externalGridViews[gridId] = gridView
        self.externalGridViewsLock.unlock()
        if kind != .normal {
            self.updateDecoratedExternalGrid(gridId: gridId, gridView: gridView, bgColor: nil, rows: rows, cols: cols)
        }
    }

    private func activateExternalWindow(
        gridId: Int64,
        kind: ExternalGridKind,
        window: NSWindow,
        gridView: ExternalGridView
    ) {
        // Only a window the cursor may enter; a popupmenu or message window
        // gets no cursor report, so
        // recording it named a grid the cursor never left for, and the blink
        // gate asked a window that had since closed. The gate cannot read the
        // core instead: the change arrives mid-flush, while grid_mu is held.
        if kind == .normal || kind == .cmdline {
            self.lastCursorGrid = gridId
        }
        // Same rule as onCursorGridChanged, now that the window has its frame.
        self.externalGridViewsLock.lock()
        let suspects = self.externalGridViews.values.filter { $0 !== gridView }
        self.externalGridViewsLock.unlock()
        self.terminalView?.markOcclusionSuspect(ifCoveredBy: window)
        for view in suspects { view.markOcclusionSuspect(ifCoveredBy: window) }
        // A session in the background must not take the key window from the
        // one the user is typing into (as onCursorGridChanged).
        if SessionManager.shared.isFront(self) {
            window.makeKeyAndOrderFront(nil)
        } else {
            // Shown with its own session's windows, not over the front one.
            window.order(.above, relativeTo: terminalView?.window?.windowNumber ?? 0)
        }
        window.makeFirstResponder(gridView)
        let windowType = self.externalGridKindLogLabel(kind)
        ZonvieCore.appLog("[external_window] created \(windowType) window for gridId=\(gridId)")
    }

    private func applyPendingExternalState(
        gridId: Int64,
        window: NSWindow,
        gridView: ExternalGridView
    ) {
        if let pendingConfig = self.pendingExternalGridConfig.removeValue(forKey: gridId) {
            ZonvieCore.appLog("[external_window] applying pending config for gridId=\(gridId) bgColor=\(pendingConfig.bgColor)")
            self.applyExternalGridConfig(
                gridId: gridId,
                window: window,
                gridView: gridView,
                bgColor: pendingConfig.bgColor,
                rows: pendingConfig.rows,
                cols: pendingConfig.cols
            )
        }

        // Content sent before the window existed was generated against an
        // earlier flush's atlas and was not kept. Regenerate this surface's
        // grids through the normal flush bracket, which commits the atlas
        // before external views; no other surface lost anything.
        DispatchQueue.main.async { [weak self] in
            guard let self, let corePtr = self.core else { return }
            // Always defer one main-queue turn: this method can run inline from
            // zonvie_core_retry_flush on the main thread while grid_mu is held.
            zonvie_core_force_resend_surface(corePtr, gridId)
            self.scheduleFlushRetry()
        }
    }

    /// Where msg_show or msg_history of `size` goes: the core's top-right rule
    /// (shared with Windows) against getExtFloatTargetFrame, msg_show below a
    /// visible msg_history. In AppKit's Y-up screen space, so Y is negated on
    /// the way in and out, as the popupmenu rules do.
    private func messageFloatFrame(size: NSSize, below history: NSRect?) -> NSRect {
        let target = getExtFloatTargetFrame()
        var x: Int32 = 0
        var y: Int32 = 0
        zonvie_core_msg_float_origin(
            Int32(target.minX.rounded()), Int32((-target.maxY).rounded()),
            Int32(target.maxX.rounded()), Int32((-target.minY).rounded()),
            Int32(size.width.rounded()),
            history != nil, Int32((-(history?.minY ?? 0)).rounded()),
            10, 4, &x, &y)
        return NSRect(x: CGFloat(x), y: -CGFloat(y) - size.height, width: size.width, height: size.height)
    }

    /// msg_history's frame when msg_show should stack below it.
    private func visibleMessageHistoryFrame() -> NSRect? {
        guard let window = self.externalWindows[ZonvieCore.msgHistoryGridId], window.isVisible else { return nil }
        return window.frame
    }

    /// Points the popupmenu draws its grid in from its frame's edges.
    static let popupmenuTextInsetPt: CGFloat = 8.0

    /// A popupmenu window's left edge: the core's rule, shared with Windows --
    /// the anchor column less the text inset, shifted left to stay on
    /// `screen`'s visible frame.
    static func popupmenuLeft(anchorX: CGFloat, windowWidth: CGFloat, screen: NSScreen?) -> CGFloat {
        let visible = screen?.visibleFrame
        return CGFloat(zonvie_core_popupmenu_left(
            Int32(anchorX.rounded()),
            Int32(windowWidth.rounded()),
            Int32(popupmenuTextInsetPt),
            visible.map { Int32($0.minX.rounded()) } ?? Int32.min,
            visible.map { Int32($0.maxX.rounded()) } ?? Int32.max))
    }

    /// Place the cmdline-completion popupmenu against the cmdline window:
    /// just above it, or just below when there is no room above on that
    /// screen. Returns nil when there is no cmdline window, which the two
    /// call sites answer with different fallbacks -- the create path with a
    /// screen-centred rect, the update path by leaving the frame alone.
    private func cmdlinePopupmenuPlacement(
        startCol: Int32,
        cellW: CGFloat,
        windowWidth: CGFloat,
        windowHeight: CGFloat
    ) -> NSRect? {
        guard let cmdlineWindow = self.externalWindows[ZonvieCore.cmdlineGridId] else {
            return nil
        }
        // The column is in the cmdline window's pixels, as the grid anchor
        // case uses its anchor window's scale; the main window's was used.
        let scale = cmdlineWindow.backingScaleFactor
        let cmdlineFrame = cmdlineWindow.frame
        let cmdlineContentX = ZonvieConfig.cmdlinePadding + ZonvieConfig.cmdlineIconTotalWidth
        let x = Self.popupmenuLeft(
            anchorX: cmdlineFrame.origin.x + cmdlineContentX + CGFloat(startCol) * cellW / scale,
            windowWidth: windowWidth,
            screen: cmdlineWindow.screen)
        let gap: CGFloat = 4.0
        let screenTop = (cmdlineWindow.screen ?? NSScreen.main)?.visibleFrame.maxY ?? CGFloat(Int32.max)
        // Above or below is the core's rule, shared with Windows. It works
        // with Y growing downward, which here is the negated screen Y.
        let popupTopDown = zonvie_core_cmdline_popupmenu_top(
            Int32((-cmdlineFrame.maxY).rounded()),
            Int32((-cmdlineFrame.minY).rounded()),
            Int32(windowHeight.rounded()),
            Int32(gap),
            Int32((-screenTop).rounded())
        )
        let y = -CGFloat(popupTopDown) - windowHeight
        popupmenuPlacedAbove = y > cmdlineFrame.minY
        return NSRect(x: x, y: y, width: windowWidth, height: windowHeight)
    }

    /// The core publishes cmdline completion with start_row -1, as Windows reads it.
    private func isCmdlinePopupmenu(startRow: Int32) -> Bool {
        startRow == -1
    }

    /// The popupmenu frame for both creation and reuse: against the cmdline
    /// for cmdline completion, else against Neovim's anchor cell in the
    /// anchor external window or the terminal view. Nil when there is nothing
    /// to place it against; each caller has its own fallback.
    private func popupmenuPlacement(
        win: Int64,
        startRow: Int32,
        startCol: Int32,
        mainView: MetalTerminalView,
        cellW: CGFloat,
        cellH: CGFloat,
        windowWidth: CGFloat,
        windowHeight: CGFloat
    ) -> NSRect? {
        if isCmdlinePopupmenu(startRow: startRow) {
            return cmdlinePopupmenuPlacement(
                startCol: startCol, cellW: cellW,
                windowWidth: windowWidth, windowHeight: windowHeight
            )
        }

        // The anchor window's own scale: its cells are laid out in its own
        // points, which differ from another window's on a screen of another
        // density.
        guard let anchorWindow = (win > 0 ? self.externalWindows[win] : nil) ?? mainView.window else {
            return nil
        }
        // The anchor cell's top-left, in screen points: an external window's
        // cells are on its lattice, the main surface's where it draws them.
        let scale = anchorWindow.backingScaleFactor
        let referenceFrame = gridContentScreenFrame(of: anchorWindow)
        let onExternal = win > 0 && self.externalWindows[win] != nil
        var anchor = onExternal
            ? Self.cellScreenRect(content: referenceFrame, row: startRow, col: startCol, rows: 0, cols: 0,
                                  cellWPt: cellW / scale, cellHPt: cellH / scale)
            : mainSurfaceCellScreenRect(content: referenceFrame, row: startRow, col: startCol, rows: 0, cols: 0,
                                        cellWPt: cellW / scale, cellHPt: cellH / scale, scale: scale)
        // Under split islands the core names the anchor's pixel itself: an
        // anchor in a float is on no cell of the split map
        // (zonvie_core_popupmenu_anchor_px; 0 when it does not apply).
        var anchorXPx: Int32 = 0, anchorYPx: Int32 = 0
        if !onExternal, scale > 0, let core, zonvie_core_popupmenu_anchor_px(core, &anchorXPx, &anchorYPx) != 0 {
            anchor = NSRect(x: referenceFrame.minX + CGFloat(anchorXPx) / scale,
                            y: referenceFrame.maxY - CGFloat(anchorYPx) / scale, width: 0, height: 0)
        }
        return popupmenuWindowRect(
            anchor: anchor,
            windowWidth: windowWidth,
            windowHeight: windowHeight,
            cellH: cellH,
            scale: scale,
            referenceFrame: referenceFrame,
            screenTop: (anchorWindow.screen ?? NSScreen.main)?.visibleFrame.maxY ?? .greatestFiniteMagnitude
        )
    }

    private func buildInitialDecoratedWindowRect(
        kind: ExternalGridKind,
        win: Int64,
        startRow: Int32,
        startCol: Int32,
        mainView: MetalTerminalView,
        cellW: CGFloat,
        cellH: CGFloat,
        containerWidth: CGFloat,
        containerHeight: CGFloat,
        windowWidth: CGFloat,
        windowHeight: CGFloat
    ) -> NSRect {
        switch kind {
        case .cmdline:
            if let mainWindow = mainView.window,
               let frame = cmdlineFrameBelowPrompt(size: NSSize(width: containerWidth, height: containerHeight), mainWindow: mainWindow) {
                ZonvieCore.appLog("[external_window] cmdline positioned below prompt at (\(frame.minX), \(frame.minY))")
                return frame
            }

            // Kept on the screen the saved origin is on (the core's rule,
            // shared with Windows), not NSScreen.main, which pulled a cmdline
            // dragged to another screen back to the key window's.
            if let savedOrigin = CmdlineWindow.savedOrigin,
               let screen = NSScreen.screens.first(where: { $0.frame.contains(savedOrigin) }) ?? NSScreen.main {
                let screenFrame = screen.visibleFrame
                var cx: Int32 = 0
                var cy: Int32 = 0
                zonvie_core_clamp_window_origin(
                    Int32(savedOrigin.x.rounded()), Int32(savedOrigin.y.rounded()),
                    Int32(containerWidth.rounded()), Int32(containerHeight.rounded()),
                    Int32(screenFrame.minX.rounded()), Int32(screenFrame.minY.rounded()),
                    Int32(screenFrame.maxX.rounded()), Int32(screenFrame.maxY.rounded()),
                    &cx, &cy)
                let x = CGFloat(cx)
                let y = CGFloat(cy)
                ZonvieCore.appLog("[external_window] cmdline using saved position: (\(x), \(y))")
                return NSRect(x: x, y: y, width: containerWidth, height: containerHeight)
            }

            if let screen = NSScreen.main {
                let screenFrame = screen.visibleFrame
                let x = screenFrame.midX - containerWidth / 2
                let y = screenFrame.midY - containerHeight / 2
                return NSRect(x: x, y: y, width: containerWidth, height: containerHeight)
            }

            return NSRect(x: 100, y: 100, width: containerWidth, height: containerHeight)

        case .popupmenu:
            if let frame = popupmenuPlacement(
                win: win, startRow: startRow, startCol: startCol, mainView: mainView,
                cellW: cellW, cellH: cellH,
                windowWidth: windowWidth, windowHeight: windowHeight
            ) {
                ZonvieCore.appLog("[external_window] popupmenu positioned at (\(frame.origin.x),\(frame.origin.y)) win=\(win) anchor=(\(startRow),\(startCol))")
                return frame
            }
            if isCmdlinePopupmenu(startRow: startRow), let screen = NSScreen.main {
                let screenFrame = screen.visibleFrame
                return NSRect(x: screenFrame.midX - windowWidth / 2, y: screenFrame.midY,
                              width: windowWidth, height: windowHeight)
            }
            return NSRect(x: 100, y: 100, width: windowWidth, height: windowHeight)

        case .msgHistory, .msgShow:
            let frame = messageFloatFrame(
                size: NSSize(width: windowWidth, height: windowHeight),
                below: kind == .msgShow ? visibleMessageHistoryFrame() : nil)
            ZonvieCore.appLog("[external_window] \(externalGridKindLogLabel(kind)) positioned at (\(frame.origin.x),\(frame.origin.y))")
            return frame

        case .normal:
            return NSRect(x: 100, y: 100, width: windowWidth, height: windowHeight)
        }
    }

    private func buildInitialExternalWindowRect(
        kind: ExternalGridKind,
        gridId: Int64,
        win: Int64,
        startRow: Int32,
        startCol: Int32,
        mainView: MetalTerminalView,
        cellW: CGFloat,
        cellH: CGFloat,
        scale: CGFloat,
        geometry: ExternalWindowGeometry,
        sessionGeneration: UInt64
    ) -> NSRect {
        if isDecoratedExternalGridKind(kind) {
            return buildInitialDecoratedWindowRect(
                kind: kind,
                win: win,
                startRow: startRow,
                startCol: startCol,
                mainView: mainView,
                cellW: cellW,
                cellH: cellH,
                containerWidth: geometry.containerWidth,
                containerHeight: geometry.containerHeight,
                windowWidth: geometry.windowWidth,
                windowHeight: geometry.windowHeight
            )
        }

        // A drag-out drop point is the user's latest word on where this window
        // goes, so it wins over a position saved from an earlier undock. The
        // rule is the core's; the drop point centres the title bar.
        var px: Double = 0
        var py: Double = 0
        switch zonvie_placement_take(&self.externalPlacement, gridId, sessionGeneration, ZonvieCore.monotonicMs(), &px, &py) {
        case Int32(ZONVIE_PLACEMENT_PENDING):
            let titleBarHeight: CGFloat = 28
            let x = px - geometry.windowWidth / 2
            let y = py - geometry.windowHeight - titleBarHeight / 2
            ZonvieCore.appLog("[external_window] positioned at (\(x),\(y)) from pending position (\(px),\(py)) (title bar centered)")
            return NSRect(x: x, y: y, width: geometry.windowWidth, height: geometry.windowHeight)
        case Int32(ZONVIE_PLACEMENT_SAVED):
            ZonvieCore.appLog("[external_window] restored saved position for gridId=\(gridId) at (\(px),\(py))")
            return NSRect(x: px, y: py, width: geometry.windowWidth, height: geometry.windowHeight)
        default:
            break
        }

        if startRow >= 0 && startCol >= 0, let tvFrame = self.terminalViewScreenFrame() {
            let cell = mainSurfaceCellScreenRect(content: tvFrame, row: startRow, col: startCol, rows: 0, cols: 0,
                                                 cellWPt: cellW / scale, cellHPt: cellH / scale, scale: scale)
            let origin = NSPoint(x: cell.minX, y: cell.maxY - geometry.windowHeight)
            ZonvieCore.appLog("[external_window] positioned at (\(origin.x),\(origin.y)) from win_pos (\(startRow),\(startCol))")
            return NSRect(x: origin.x, y: origin.y, width: geometry.windowWidth, height: geometry.windowHeight)
        }

        return NSRect(x: 100, y: 100, width: geometry.windowWidth, height: geometry.windowHeight)
    }

    /// Position popupmenu relative to the anchor cell from Neovim's
    /// popupmenu_show event. Per the Neovim UI protocol the anchor cell is
    /// "where the first character of the completed word will be"; `anchor`
    /// is its top-left in screen points, as its window draws it.
    /// Default: place the popup directly below that row.
    /// Flip above if it would exceed the reference frame bottom.
    private func popupmenuWindowRect(
        anchor: NSRect,
        windowWidth: CGFloat,
        windowHeight: CGFloat,
        cellH: CGFloat,
        scale: CGFloat,
        referenceFrame: NSRect,
        screenTop: CGFloat
    ) -> NSRect {
        let cellHeight = cellH / scale

        // The popup's text inset is taken off here too: it was only on the
        // cmdline path, so an anchored popup's text sat one inset right of the
        // column it completes.
        let referenceScreen = NSScreen.screens.first {
            $0.frame.contains(NSPoint(x: referenceFrame.midX, y: referenceFrame.midY))
        }
        let x = Self.popupmenuLeft(
            anchorX: anchor.minX,
            windowWidth: windowWidth,
            screen: referenceScreen ?? NSScreen.main)

        // Below or above is the core's rule, shared with Windows. It works
        // with Y growing downward, which here is the negated screen Y.
        let popupTopDown = zonvie_core_popupmenu_top(
            Int32((-anchor.maxY).rounded()),
            Int32(cellHeight.rounded()),
            Int32(windowHeight.rounded()),
            Int32((-referenceFrame.origin.y).rounded()),
            Int32((-screenTop).rounded())
        )
        // Back to AppKit's bottom-left origin.
        let y = -CGFloat(popupTopDown) - windowHeight
        popupmenuPlacedAbove = CGFloat(popupTopDown) < -anchor.maxY

        return NSRect(x: x, y: y, width: windowWidth, height: windowHeight)
    }

    /// Whether the last placement put the popupmenu above what it completes.
    /// The layout resizes the window with its own screen's scale (placement
    /// used the main window's), and must keep the edge that faces the anchor:
    /// keeping the top of a menu flipped above grew it down over the anchor
    /// row. Main thread only.
    private var popupmenuPlacedAbove = false

    private func buildReusedDecoratedWindowFrame(
        kind: ExternalGridKind,
        existingWindow: NSWindow,
        win: Int64,
        startRow: Int32,
        startCol: Int32,
        mainView: MetalTerminalView,
        cellW: CGFloat,
        cellH: CGFloat,
        geometry: ExternalWindowGeometry
    ) -> NSRect? {
        switch kind {
        case .popupmenu:
            return popupmenuPlacement(
                win: win, startRow: startRow, startCol: startCol, mainView: mainView,
                cellW: cellW, cellH: cellH,
                windowWidth: geometry.windowWidth, windowHeight: geometry.windowHeight
            ) ?? existingWindow.frame

        case .cmdline:
            guard let mainWindow = mainView.window else { return nil }
            return cmdlineFrameBelowPrompt(size: existingWindow.frame.size, mainWindow: mainWindow)

        case .msgShow, .msgHistory, .normal:
            return nil
        }
    }

    /// The cmdline below a visible confirm prompt, centred on the app window
    /// and kept inside the prompt's screen by the core's clamp, as Windows
    /// places it. Nil when no prompt is showing.
    private func cmdlineFrameBelowPrompt(size: NSSize, mainWindow: NSWindow) -> NSRect? {
        guard let promptWin = promptWindow, promptWin.isVisible,
              let screen = promptWin.screen ?? NSScreen.main else { return nil }
        let screenFrame = screen.visibleFrame
        var x: Int32 = 0
        var y: Int32 = 0
        zonvie_core_clamp_window_origin(
            Int32((mainWindow.frame.midX - size.width / 2).rounded()),
            Int32((promptWin.frame.minY - 4 - size.height).rounded()),
            Int32(size.width.rounded()), Int32(size.height.rounded()),
            Int32(screenFrame.minX.rounded()), Int32(screenFrame.minY.rounded()),
            Int32(screenFrame.maxX.rounded()), Int32(screenFrame.maxY.rounded()),
            &x, &y)
        return NSRect(x: CGFloat(x), y: CGFloat(y), width: size.width, height: size.height)
    }

    private func refreshDecoratedExternalWindow(
        gridId: Int64,
        window: NSWindow,
        gridView: ExternalGridView,
        rows: UInt32,
        cols: UInt32,
        preLayoutFrame: NSRect? = nil
    ) {
        if let preLayoutFrame {
            window.setFrame(preLayoutFrame, display: false)
        }
        updateDecoratedExternalGrid(gridId: gridId, gridView: gridView, bgColor: nil, rows: rows, cols: cols)
        orderPanelFront(window)
    }

    private func installDecoratedExternalWindowShell(
        gridId: Int64,
        kind: ExternalGridKind,
        window: NSWindow,
        gridView: ExternalGridView,
        containerWidth: CGFloat,
        containerHeight: CGFloat
    ) {
        let containerFrame = NSRect(x: 0, y: 0, width: containerWidth, height: containerHeight)
        let containerView: NSView
        if gridView.acceptsFileDrops {
            let dropContainer = CmdlineDropContainerView(frame: containerFrame)
            dropContainer.dropTarget = gridView
            dropContainer.registerForDraggedTypes([.fileURL])
            containerView = dropContainer
        } else if kind == .msgShow || kind == .msgHistory {
            let hoverContainer = MsgHoverContainerView(frame: containerFrame)
            hoverContainer.onHoverChange = { [weak self] hovered in
                self?.setMsgHover(gridId: gridId, hovered: hovered)
                // The close badge shows only under the pointer, as a macOS
                // notification's does.
                if kind == .msgShow, let self {
                    self.updateMsgShowPointer(onSurface: hovered, onBadge: hovered && self.msgShowChrome.on_badge)
                }
            }
            containerView = hoverContainer
        } else {
            containerView = NSView(frame: containerFrame)
        }
        containerView.wantsLayer = true
        containerView.layer?.masksToBounds = true

        if ZonvieConfig.shared.blurEnabled {
            let opacity = ZonvieConfig.shared.backgroundAlpha
            containerView.layer?.backgroundColor = NSColor.black.withAlphaComponent(CGFloat(opacity)).cgColor
        } else {
            containerView.layer?.backgroundColor = NSColor.black.cgColor
        }

        updateDecoratedWindowChrome(kind: kind, containerView: containerView)

        if kind == .cmdline {
            let iconView = NSImageView(frame: NSRect(
                x: ZonvieConfig.cmdlineIconMarginLeft,
                y: (containerHeight - ZonvieConfig.cmdlineIconSize) / 2,
                width: ZonvieConfig.cmdlineIconSize,
                height: ZonvieConfig.cmdlineIconSize
            ))
            iconView.imageScaling = .scaleProportionallyUpOrDown
            // NSImageView registers itself as a drag destination. Left alone it
            // would win the hit test over the icon strip and refuse the drop,
            // and AppKit stops searching at the first registered view rather
            // than continuing up to CmdlineDropContainerView.
            iconView.unregisterDraggedTypes()
            containerView.addSubview(iconView)
            self.cmdlineIconView = iconView
            ZonvieCore.appLog("[cmdline] window created, firstc=\(self.cmdlineFirstc), calling updateCmdlineIcon()")
            self.updateCmdlineIcon()
        }

        var copyButton: CopyContentButton? = nil
        if copyButtonEnabled(for: kind) {
            let button = makeCopyContentButton(gridId: gridId)
            button.frame = copyButtonFrame(
                containerWidth: containerWidth,
                containerHeight: containerHeight,
                alignTop: kind != .cmdline
            )
            containerView.addSubview(button)
            copyButton = button
        }

        var closeButton: MsgCloseBadgeButton? = nil
        if kind == .msgShow {
            let button = makeCloseMessageButton()
            button.frame = closeButtonFrame(containerWidth: containerWidth, containerHeight: containerHeight) ?? .zero
            containerView.addSubview(button)
            self.msgShowCloseButton = button
            applyMsgCloseBadgeLook()
            closeButton = button
        }

        gridView.frame = NSRect(x: 0, y: 0, width: containerWidth, height: containerHeight)
        containerView.addSubview(gridView)
        // Re-stack the cmdline firstc icon above the MTKView so it is not
        // obscured when the drawable becomes opaque (e.g. user-supplied
        // post-process shaders fill alpha=1 across the whole drawable,
        // collapsing the alpha=0 padding that normally lets the icon
        // composite through from underneath).
        if kind == .cmdline, let iconView = self.cmdlineIconView {
            containerView.addSubview(iconView, positioned: .above, relativeTo: gridView)
        }
        // Same reasoning for the copy button, which additionally has to stay
        // hit-testable above the MTKView.
        if let copyButton {
            containerView.addSubview(copyButton, positioned: .above, relativeTo: gridView)
        }
        if let closeButton {
            containerView.addSubview(closeButton, positioned: .above, relativeTo: gridView)
        }
        window.contentView = containerView
        window.backgroundColor = Self.transparentShadowedWindowBackground
        window.isOpaque = false
        window.hasShadow = true

        if ZonvieConfig.shared.blurEnabled {
            ZonvieCore.applyWindowBlur(window: window, radius: ZonvieConfig.shared.window.blurRadius)
        }
    }

    /// The level of this session's floating panels (cmdline, popupmenu,
    /// message windows, toast, prompt, minis): .floating only while the app
    /// is frontmost and this session is the front one. The cmdline does not
    /// hide on deactivate (a Finder drag has to reach it), and no panel hides
    /// on a switch between sessions, so the level keeps them from hovering
    /// over another app or another session.
    private func floatingPanelLevel(appActive: Bool = NSApp.isActive) -> NSWindow.Level {
        appActive && SessionManager.shared.isFront(self) ? .floating : .normal
    }

    /// Show a floating panel: to the front for the front session, else just
    /// above this session's main window, not over the front session.
    private func orderPanelFront(_ window: NSWindow) {
        window.level = floatingPanelLevel()
        if SessionManager.shared.isFront(self) {
            window.orderFront(nil)
        } else {
            window.order(.above, relativeTo: terminalView?.window?.windowNumber ?? 0)
        }
    }

    /// Re-level every floating panel after app activation or a session switch.
    func setFloatingPanelsActive(_ appActive: Bool) {
        let level = floatingPanelLevel(appActive: appActive)
        let panels = [ZonvieCore.cmdlineGridId, ZonvieCore.popupmenuGridId,
                      ZonvieCore.messageGridId, ZonvieCore.msgHistoryGridId].map { self.externalWindows[$0] }
            + [extFloatWindow, promptWindow] + miniWindows.values.map { $0.window }
        for case let window? in panels where window.level != level {
            window.level = level
            // A background session's window dropped to .normal lands on top
            // of that level, over the front session's window: keep it with
            // its own session. The front session's already is the topmost.
            if level == .normal && window.isVisible && !SessionManager.shared.isFront(self) {
                window.order(.above, relativeTo: terminalView?.window?.windowNumber ?? 0)
            }
        }
    }

    /// True while the command line is a separate window. The terminal view uses
    /// this to know whether it is showing the command line itself (built-in
    /// bottom row) or is purely the buffer.
    var hasExternalCmdlineWindow: Bool {
        self.externalWindows[ZonvieCore.cmdlineGridId] != nil
    }

    private func classifyExternalGridKind(_ gridId: Int64) -> ExternalGridKind {
        switch gridId {
        case ZonvieCore.cmdlineGridId: return .cmdline
        case ZonvieCore.popupmenuGridId: return .popupmenu
        case ZonvieCore.messageGridId: return .msgShow
        case ZonvieCore.msgHistoryGridId: return .msgHistory
        default: return .normal
        }
    }

    /// Resolve bg color from the appropriate highlight group for the window kind.
    /// Float-origin normal windows use NormalFloat; ext_windows splits use default bg.
    /// Cmdline/messages use MsgArea, popupmenu uses Pmenu.
    /// Returns nil if the group is not defined or the window is a regular split (caller should fall back).
    private func resolveHlGroupBgColor(kind: ExternalGridKind, gridId: Int64) -> NSColor? {
        guard let corePtr = self.core else { return nil }
        var bg: UInt32 = 0
        let name: String?
        switch kind {
        case .normal:
            // The default background: the core's, the value the main window
            // clears with. The core drops a surface root's default-background
            // runs while it hosts a layer (blur_enabled is always on in the
            // core), and this fill is what shows under them, so it has to be
            // that colour whatever the window is. A float given a window of
            // its own used to be filled with NormalFloat, which painted its
            // Normal cells — `winhighlight=NormalFloat:Normal` — pink under
            // a hosted float; its NormalFloat cells arrive as explicit quads
            // anyway. It was also once recovered from the first background
            // quad of row 0, exactly the quads the core drops, so a split
            // holding a float opened black. Not looked up by the name
            // "Normal": Neovim sends it as the default colours, not as a
            // named group, and the lookup reports it missing.
            _ = gridId
            return Self.rgbColor(zonvie_core_get_default_bg(corePtr))
        case .cmdline, .msgShow, .msgHistory:
            name = "MsgArea"
        case .popupmenu:
            name = "Pmenu"
        }
        guard let name else { return nil }
        let found = zonvie_core_get_hl_by_name(corePtr, name, nil, &bg)
        if found == 0 { return nil }
        return Self.rgbColor(bg)
    }

    /// Resolve an external window's background — the 8-bit colour and the clear
    /// alpha — from its highlight group. Falls back to the vertex-extracted
    /// bgColor if the highlight group is not defined.
    private func resolveExternalWindowBackground(
        kind: ExternalGridKind,
        gridId: Int64,
        vertexBgColor: NSColor?
    ) -> (rgb: UInt32, clearAlpha: Double) {
        let bgColor = resolveHlGroupBgColor(kind: kind, gridId: gridId) ?? vertexBgColor
        let clearAlpha = ZonvieConfig.shared.blurEnabled ? Double(ZonvieConfig.shared.backgroundAlpha) : 1.0
        return (bgColor.map(Self.packSurfaceBg) ?? 0, clearAlpha)
    }

    /// An NSColor as the surface clear colour, read in sRGB: the space the
    /// cell vertices are recoloured in, so a decorated margin matches its
    /// cells on a non-sRGB display too.
    private static func packSurfaceBg(_ color: NSColor) -> UInt32 {
        guard let srgb = color.usingColorSpace(.sRGB) else { return 0 }
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        srgb.getRed(&r, green: &g, blue: &b, alpha: &a)
        return packSurfaceBgRGB(red: Double(r), green: Double(g), blue: Double(b))
    }

    private func updateDecoratedExternalGrid(
        gridId: Int64,
        gridView: ExternalGridView,
        bgColor: NSColor?,
        rows: UInt32,
        cols: UInt32
    ) {
        let kind = classifyExternalGridKind(gridId)
        guard kind != .normal else { return }
        guard let context = makeDecoratedGridContext(gridId: gridId) else { return }

        let theme = decoratedThemeColors(kind: kind)
        // Only the popupmenu's colour carries a blend ('pumblend') as its
        // alpha; another surface's colour comes from a vertex, whose alpha is
        // a transport value.
        let blendAlpha = kind == .popupmenu ? (self.popupmenuBgColor?.alphaComponent ?? 1.0) : 1.0
        updateDecoratedBackground(context: context, gridView: gridView, themeBg: theme.bg, bgColor: bgColor, blendAlpha: blendAlpha)
        updateDecoratedLayout(kind: kind, context: context, gridView: gridView, rows: rows, cols: cols)
        // Chrome must be updated AFTER layout so border uses the new layer.bounds
        updateDecoratedWindowChrome(kind: kind, containerView: context.containerView, borderColor: theme.border)
    }

    /// A decorated kind's theme background (MsgArea, or Pmenu) and, for the
    /// cmdline and popupmenu, its Search border, under one grid_mu take: this
    /// runs on the main thread on every show, where each separate lookup could
    /// wait out a whole redraw batch.
    private func decoratedThemeColors(kind: ExternalGridKind) -> (bg: NSColor?, border: NSColor?) {
        guard let corePtr = self.core else { return (nil, nil) }
        let bgName = kind == .popupmenu ? "Pmenu" : "MsgArea"
        let wantsBorder = kind == .cmdline || kind == .popupmenu
        var fg: [UInt32] = [0, 0]
        var bg: [UInt32] = [0, 0]
        var found: [Int32] = [0, 0]
        let ok = bgName.withCString { bgPtr in
            "Search".withCString { searchPtr in
                let names: [UnsafePointer<CChar>?] = [bgPtr, wantsBorder ? searchPtr : nil]
                return zonvie_core_get_hl_by_names_batch(corePtr, names, &fg, &bg, &found, 2)
            }
        }
        guard ok != 0 else { return (nil, nil) }
        let themeBg = found[0] != 0 ? Self.rgbColor(bg[0]) : nil
        let border: NSColor? = wantsBorder ? (found[1] != 0 ? Self.rgbColor(bg[1]) : .yellow) : nil
        return (themeBg, border)
    }

    private func makeDecoratedGridContext(gridId: Int64) -> DecoratedGridContext? {
        guard let window = self.externalWindows[gridId],
              let containerView = window.contentView,
              let mainView = self.terminalView,
              let renderer = mainView.renderer else { return nil }
        // The window's own scale, as resizeExternalWindows uses: its view
        // builds its drawable from it, and a decorated window on a screen of
        // another density was sized for the main window's pixels.
        let scale = window.backingScaleFactor
        return DecoratedGridContext(window: window, containerView: containerView, renderer: renderer, scale: scale)
    }

    /// `blendAlpha` thins the fill by 'pumblend' (1 = no blend).
    private func updateDecoratedBackground(context: DecoratedGridContext, gridView: ExternalGridView, themeBg: NSColor?, bgColor: NSColor?, blendAlpha: CGFloat) {
        let resolvedBg = themeBg ?? bgColor
        guard let resolvedBg else { return }

        let adjustedBg = resolvedBg.adjustedForCmdlineBackground()
        let containerAlpha = (ZonvieConfig.shared.blurEnabled
            ? CGFloat(ZonvieConfig.shared.backgroundAlpha)
            : 1.0) * blendAlpha
        context.containerView.layer?.backgroundColor = adjustedBg.withAlphaComponent(containerAlpha).cgColor

        // Margin (padding) clear: match the grid CONTENT's background so a
        // custom shader with preserve_alpha reaches the padding seamlessly.
        // - RGB must follow the SAME rule prepareExternalVertexArray applies to
        //   the content cells, which depends on whether a custom shader is
        //   loaded. With a shader the cells keep the RAW theme bg (a
        //   luminance-keyed effect such as hyperspace shows only where
        //   max(rgb) < ~0.12, and the +0.05 of adjustedForCmdlineBackground
        //   would read as foreground and hide the effect in the padding while
        //   the main window still shows it). Without a shader the cells are
        //   lightened by adjustedForCmdlineBackground, so the padding must be
        //   lightened too — using the raw bg unconditionally is what made the
        //   margin visibly darker than the content in the no-shader case.
        // - alpha = the content cells' background alpha: blur on -> 0 (blur
        //   shows through both cells and padding, unchanged); blur off -> 1 so
        //   the padding is opaque like the cells and preserve_alpha keeps the
        //   shader visible instead of collapsing to alpha 0 (the flat margin).
        // Rounded corners stay clipped by the container's masksToBounds, and the
        // cmdline icon is re-stacked above the MTKView, so an opaque padding is
        // safe (see installDecoratedExternalWindowShell).
        let shaderActive = (terminalView?.renderer?.shared.customShaderPipelines.isEmpty == false)
        let marginBg = shaderActive ? resolvedBg : adjustedBg
        // A blended popupmenu's padding lets the container through as its
        // cells do.
        let marginAlpha = blendAlpha < 1.0 ? 0.0 : resolveSurfaceBackgroundAlpha(
            blurEnabled: ZonvieConfig.shared.blurEnabled,
            decoratedSurface: true
        )
        gridView.setGridBackground(rgb: Self.packSurfaceBg(marginBg), clearAlpha: Double(marginAlpha))
    }

    /// `borderColor` nil looks the Search colour up.
    private func updateDecoratedWindowChrome(kind: ExternalGridKind, containerView: NSView, borderColor: NSColor? = nil) {
        containerView.layer?.cornerRadius = Self.specialWindowCornerRadius
        containerView.layer?.cornerCurve = .continuous

        switch kind {
        case .cmdline, .popupmenu:
            let borderColor = borderColor ?? self.getSearchHighlightColor()
            self.updateSpecialWindowBorder(containerView: containerView, borderColor: borderColor, lineWidth: 1.0)
        case .msgShow, .msgHistory, .normal:
            break
        }
    }

    private func updateDecoratedLayout(
        kind: ExternalGridKind,
        context: DecoratedGridContext,
        gridView: ExternalGridView,
        rows: UInt32,
        cols: UInt32
    ) {
        let layout: DecoratedExternalLayout?
        switch kind {
        case .cmdline:
            layout = buildDecoratedCmdlineLayout(context: context, rows: rows, cols: cols)
        case .popupmenu:
            layout = buildDecoratedPopupmenuLayout(context: context, rows: rows, cols: cols)
        case .msgShow, .msgHistory:
            layout = buildDecoratedMessageLayout(kind: kind, context: context, rows: rows, cols: cols)
        case .normal:
            layout = nil
        }

        guard let layout else { return }
        applyDecoratedLayout(layout, context: context, gridView: gridView)
    }

    private func applyDecoratedLayout(
        _ layout: DecoratedExternalLayout,
        context: DecoratedGridContext,
        gridView: ExternalGridView
    ) {
        // Expand MTKView to fill the entire container so bloom blur can bleed
        // into the padding area around grid content.
        gridView.frame = layout.containerFrame
        gridView.viewportOriginPt = CGPoint(x: layout.gridFrame.origin.x, y: layout.gridFrame.origin.y)
        context.containerView.frame = layout.containerFrame
        if let iconFrame = layout.iconFrame, let iconView = self.cmdlineIconView {
            iconView.frame = iconFrame
        }
        if let copyButtonFrame = layout.copyButtonFrame,
           let button = context.containerView.subviews.compactMap({ $0 as? CopyContentButton }).first {
            button.frame = copyButtonFrame
        }
        if let closeButtonFrame = layout.closeButtonFrame, let button = msgShowCloseButton {
            button.frame = closeButtonFrame
        }
        // A cmdline re-centred as it grows is not a drag: saving that origin
        // reopened the next, shorter cmdline off to the left.
        let cmdlineWindow = context.window as? CmdlineWindow
        let savedSuppress = cmdlineWindow?.suppressPositionSave ?? false
        let oldFrame = context.window.frame
        cmdlineWindow?.suppressPositionSave = true
        context.window.setFrame(layout.windowFrame, display: true)
        cmdlineWindow?.suppressPositionSave = savedSuppress
        // The completion menu is placed against the cmdline, which moves as it
        // grows: carry it along with the edge it sits on (as Windows does).
        // The cmdline keeps its centre, so its top and bottom move apart.
        if cmdlineWindow != nil,
           let pumWindow = self.externalWindows[ZonvieCore.popupmenuGridId] {
            let dx = layout.windowFrame.minX - oldFrame.minX
            let dy = pumWindow.frame.minY >= oldFrame.maxY
                ? layout.windowFrame.maxY - oldFrame.maxY
                : layout.windowFrame.minY - oldFrame.minY
            if dx != 0 || dy != 0 {
                pumWindow.setFrameOrigin(NSPoint(x: pumWindow.frame.minX + dx, y: pumWindow.frame.minY + dy))
            }
        }
        if let linkedMsgShowFrame = layout.linkedMsgShowFrame, zonvie_msg_show_chrome_follows_anchor(&msgShowChrome),
           let msgShowWindow = self.externalWindows[ZonvieCore.messageGridId] {
            msgShowWindow.setFrame(linkedMsgShowFrame, display: true)
        }
    }

    private func buildDecoratedCmdlineLayout(
        context: DecoratedGridContext,
        rows: UInt32,
        cols: UInt32
    ) -> DecoratedExternalLayout {
        let cellW = CGFloat(context.renderer.cellWidthPx)
        let cellH = CGFloat(context.renderer.cellHeightPx)
        let cmdlinePadding = ZonvieConfig.cmdlinePadding
        let cmdlineIconTotalWidth = ZonvieConfig.cmdlineIconTotalWidth
        let copyButtonWidth = copyButtonReservedWidth(for: .cmdline)
        var contentWidth = CGFloat(cols) * cellW / context.scale
        let contentHeight = CGFloat(rows) * cellH / context.scale
        if let screen = context.window.screen ?? NSScreen.main {
            let maxContentWidth = screen.visibleFrame.width - (cmdlinePadding * 2) - cmdlineIconTotalWidth - copyButtonWidth - ZonvieConfig.cmdlineScreenMargin
            contentWidth = min(contentWidth, maxContentWidth)
        }

        let containerWidth = contentWidth + (cmdlinePadding * 2) + cmdlineIconTotalWidth + copyButtonWidth
        let containerHeight = contentHeight + (cmdlinePadding * 2)
        let gridViewX = cmdlinePadding + cmdlineIconTotalWidth
        let iconFrame = NSRect(
            x: ZonvieConfig.cmdlineIconMarginLeft,
            y: (containerHeight - ZonvieConfig.cmdlineIconSize) / 2,
            width: ZonvieConfig.cmdlineIconSize,
            height: ZonvieConfig.cmdlineIconSize
        )

        // Keeps its centre, centred once 90% of the screen, kept on it: the
        // core's rule, shared with Windows (Y negated for AppKit's Y-up).
        let oldFrame = context.window.frame
        var newX = oldFrame.midX - containerWidth / 2
        var newY = oldFrame.midY - containerHeight / 2
        if let screen = context.window.screen ?? NSScreen.main {
            let area = screen.visibleFrame
            var x: Int32 = 0
            var yDown: Int32 = 0
            zonvie_core_cmdline_origin(
                Int32(oldFrame.minX.rounded()), Int32((-oldFrame.maxY).rounded()),
                Int32(oldFrame.maxX.rounded()), Int32((-oldFrame.minY).rounded()),
                Int32(containerWidth.rounded()), Int32(containerHeight.rounded()),
                Int32(area.minX.rounded()), Int32((-area.maxY).rounded()),
                Int32(area.maxX.rounded()), Int32((-area.minY).rounded()),
                &x, &yDown)
            newX = CGFloat(x)
            newY = -CGFloat(yDown) - containerHeight
        }

        return DecoratedExternalLayout(
            containerFrame: NSRect(x: 0, y: 0, width: containerWidth, height: containerHeight),
            gridFrame: NSRect(x: gridViewX, y: cmdlinePadding, width: contentWidth, height: contentHeight),
            windowFrame: NSRect(x: newX, y: newY, width: containerWidth, height: containerHeight),
            iconFrame: iconFrame,
            linkedMsgShowFrame: nil,
            copyButtonFrame: copyButtonWidth > 0
                ? copyButtonFrame(containerWidth: containerWidth, containerHeight: containerHeight, alignTop: false)
                : nil
        )
    }

    private func buildDecoratedPopupmenuLayout(
        context: DecoratedGridContext,
        rows: UInt32,
        cols: UInt32
    ) -> DecoratedExternalLayout {
        let cellW = CGFloat(context.renderer.cellWidthPx)
        let cellH = CGFloat(context.renderer.cellHeightPx)
        let oldFrame = context.window.frame
        let popupmenuPadding = Self.popupmenuTextInsetPt
        let contentWidth = CGFloat(cols) * cellW / context.scale
        let contentHeight = CGFloat(rows) * cellH / context.scale
        let containerWidth = contentWidth + (popupmenuPadding * 2)
        let containerHeight = contentHeight + (popupmenuPadding * 2)

        // Window position is managed by popupmenuWindowRect (called from
        // on_external_window). Do not recalculate it here — keep the edge the
        // placement put against the anchor. The size is the container's: the
        // placement was sized with the main window's scale, or kept a stale
        // frame when it had no anchor. A wider frame stays on its screen.
        let y = popupmenuPlacedAbove ? oldFrame.minY : oldFrame.maxY - containerHeight
        var x = oldFrame.minX
        if let visible = (context.window.screen ?? NSScreen.main)?.visibleFrame {
            x = max(visible.minX, min(x, visible.maxX - containerWidth))
        }
        return DecoratedExternalLayout(
            containerFrame: NSRect(x: 0, y: 0, width: containerWidth, height: containerHeight),
            gridFrame: NSRect(x: popupmenuPadding, y: popupmenuPadding, width: contentWidth, height: contentHeight),
            windowFrame: NSRect(x: x, y: y, width: containerWidth, height: containerHeight),
            iconFrame: nil,
            linkedMsgShowFrame: nil
        )
    }

    private func buildDecoratedMessageLayout(
        kind: ExternalGridKind,
        context: DecoratedGridContext,
        rows: UInt32,
        cols: UInt32
    ) -> DecoratedExternalLayout {
        let cellW = CGFloat(context.renderer.cellWidthPx)
        let cellH = CGFloat(context.renderer.cellHeightPx)
        let msgPadding: CGFloat = 8.0
        let copyButtonWidth = copyButtonReservedWidth(for: kind)
        let closeButtonWidth = closeButtonReservedWidth(for: kind)
        let contentWidth = CGFloat(cols) * cellW / context.scale
        let contentHeight = CGFloat(rows) * cellH / context.scale
        let containerWidth = contentWidth + (msgPadding * 2) + copyButtonWidth + closeButtonWidth
        let containerHeight = contentHeight + (msgPadding * 2)

        // The same history test as creation: only a visible msg_history
        // pushes msg_show down (a hidden one used to, here only). A msg_show
        // the user dragged resizes in place, its top-left corner kept.
        let size = NSSize(width: containerWidth, height: containerHeight)
        let windowFrame: NSRect
        if kind == .msgShow, !zonvie_msg_show_chrome_follows_anchor(&msgShowChrome) {
            let current = context.window.frame
            windowFrame = NSRect(x: current.minX, y: current.maxY - size.height, width: size.width, height: size.height)
        } else {
            windowFrame = messageFloatFrame(size: size, below: kind == .msgShow ? visibleMessageHistoryFrame() : nil)
        }
        var linkedMsgShowFrame: NSRect? = nil
        if kind == .msgHistory, let msgShowWindow = self.externalWindows[ZonvieCore.messageGridId] {
            linkedMsgShowFrame = messageFloatFrame(size: msgShowWindow.frame.size, below: windowFrame)
        }

        return DecoratedExternalLayout(
            containerFrame: NSRect(x: 0, y: 0, width: containerWidth, height: containerHeight),
            gridFrame: NSRect(x: msgPadding + closeButtonWidth, y: msgPadding, width: contentWidth, height: contentHeight),
            windowFrame: windowFrame,
            iconFrame: nil,
            linkedMsgShowFrame: linkedMsgShowFrame,
            copyButtonFrame: copyButtonWidth > 0
                ? copyButtonFrame(containerWidth: containerWidth, containerHeight: containerHeight, alignTop: true)
                : nil,
            closeButtonFrame: closeButtonWidth > 0 ? closeButtonFrame(containerWidth: containerWidth, containerHeight: containerHeight) : nil
        )
    }

    /// The main surface's split cards changed (core thread, inside the flush
    /// bracket). Staged even when the bracket cannot open: the core does not
    /// resend unchanged cards, so the next commit must still promote them.
    private func onSurfaceCards(_ cards: GridSurfaceRenderer.SplitCards?) {
        ZonvieCore.renderTrace("flush=\(renderTraceFlushId) event=cards_stage surface=1 cards=\(cards?.cards.count ?? 0)")
        _ = beginMainFlushIfNeeded()
        terminalView?.renderer?.setPendingSplitCards(cards)
    }

    /// A surface's layer list was replaced. Runs on the core thread inside the
    /// flush bracket, so it stages the list; the surface promotes it when the
    /// flush commits.
    private func onSurfaceLayout(
        surfaceId: Int64,
        layers: [SurfaceLayer],
        surfaceRows: UInt32,
        surfaceCols: UInt32
    ) {
        ZonvieCore.renderTrace("flush=\(renderTraceFlushId) event=layout_stage surface=\(surfaceId) layers=\(layers.count) rows=\(surfaceRows) cols=\(surfaceCols)")
        externalGridViewsLock.lock()
        if pendingGridSurfaceOwners == nil { pendingGridSurfaceOwners = gridSurfaceOwners }
        surfaceOwnerRemovalScratch.removeAll(keepingCapacity: true)
        for (grid, owner) in pendingGridSurfaceOwners! where owner == surfaceId {
            surfaceOwnerRemovalScratch.append(grid)
        }
        // Finish iteration before mutation to avoid retaining an iterator's
        // dictionary snapshot across the first removal.
        for grid in surfaceOwnerRemovalScratch {
            pendingGridSurfaceOwners!.removeValue(forKey: grid)
        }
        for layer in layers { pendingGridSurfaceOwners![layer.gridId] = surfaceId }
        externalGridViewsLock.unlock()
        if surfaceId == 1 {
            if beginMainFlushIfNeeded() {
                terminalView?.renderer?.setPendingSurfaceLayers(layers)
            }
            return
        }
        externalGridViewsLock.lock()
        let view = externalGridViews[surfaceId]
        externalGridViewsLock.unlock()
        if let view, beginExternalFlushIfNeeded(view) {
            view.setPendingSurfaceLayers(layers)
        } else if view == nil {
            ZonvieCore.renderTrace("flush=\(renderTraceFlushId) event=layout_defer surface=\(surfaceId) reason=host_not_registered")
            // No receiver has accepted placement or rows. Preserve the core
            // transaction until registration schedules a full retry.
            if let core { zonvie_core_abort_flush(core) }
            externalFlushAborted = true
        }
    }

    /// Neovim destroyed the grid; release the vertex storage held for it.
    private func onGridDestroy(gridId: Int64) {
        guard gridId != 1 else { return }
        ZonvieCore.renderTrace("flush=\(renderTraceFlushId) event=destroy_release grid=\(gridId)")
        terminalView?.renderer?.gridBuffers.release(gridId: gridId)
        terminalView?.renderer?.releaseLayerDrawState(gridId: gridId)
        sharedResources?.dropGridFont(gridId)
        externalGridViewsLock.lock()
        gridSurfaceOwners.removeValue(forKey: gridId)
        let hosts = externalGridViews.filter { $0.key != gridId }.map { $0.value }
        externalGridViewsLock.unlock()
        // An external view's OWN grid is released by its teardown, which the
        // close dispatches asynchronously AFTER this callback: releasing it
        // here blanks a window that is still installed and drawing. Every
        // other view releases its copy: a float hosted in one window and later
        // given its own kept that copy until the host closed.
        for host in hosts { host.releaseGridBuffers(gridId: gridId) }
    }

    /// With ext_multigrid, grid_id=1 is just a container - actual content is on sub-grids.
    /// So we check if the grid is in externalWindows; if not, it's in the main window.
    private func onCursorGridChanged(gridId: Int64) {
        ZonvieCore.appLog("[cursor_grid_changed] gridId=\(gridId)")

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }

            let isGridChange = (self.coreReportedCursorGrid != gridId)

            self.coreReportedCursorGrid = gridId
            self.lastCursorGrid = gridId

            if !isGridChange {
                ZonvieCore.appLog("[cursor_grid_changed] cursor stayed on same gridId=\(gridId), no activation change")
                return
            }
            // The blink gate follows the window showing the cursor.
            self.refreshCursorBlinkGate()
            // A session in the background must not take the key window from
            // the one the user is typing into.
            guard SessionManager.shared.isFront(self) else {
                ZonvieCore.appLog("[cursor_grid_changed] session not in front; no activation")
                return
            }

            // Staged first (showingSurfaceId). A float opened on an external
            // surface is placed by the layout of the flush that creates it,
            // and the cursor moves onto it in that same flush — so the
            // committed map does not name its host yet. Measured: gridId=5
            // resolved committed=nil, pending=4; the committed read ordered
            // the MAIN window in front of the external one.
            let surfaceId = self.showingSurfaceId(for: gridId)
            self.externalGridViewsLock.lock()
            // Whichever window is ordered in front below, every OTHER external
            // surface may end up behind it, and the window server will not say
            // so for another frame or two. Told here because this is the only
            // place that knows it without waiting. The one being activated is
            // excluded: it is the window coming to the front, and holding its
            // frames back would freeze the surface that just took focus.
            let suspects = self.externalGridViews.filter { $0.key != surfaceId }.map { $0.value }
            self.externalGridViewsLock.unlock()
            if let extWindow = self.externalWindows[surfaceId] {
                self.terminalView?.markOcclusionSuspect(ifCoveredBy: extWindow)
                for view in suspects { view.markOcclusionSuspect(ifCoveredBy: extWindow) }
                extWindow.makeKeyAndOrderFront(nil)
                if let gridView = self.externalGridViews[surfaceId] {
                    extWindow.makeFirstResponder(gridView)
                }
                ZonvieCore.appLog("[cursor_grid_changed] activated external window for gridId=\(gridId) surface=\(surfaceId)")
            } else if self.classifyExternalGridKind(gridId) != .normal {
                // Cursor moved onto a synthetic decorated grid (cmdline /
                // popupmenu / message) whose host window is not registered yet:
                // its creation runs in a later main-queue block and makes itself
                // key on creation. Activating the main window here would steal
                // front ordering away from a focused external float while the
                // cmdline is being shown. activateExternalWindow marks suspects.
                ZonvieCore.appLog("[cursor_grid_changed] special grid \(gridId) not yet registered; skip main activation")
            } else {
                if let mainWindow = self.terminalView?.window {
                    for view in suspects { view.markOcclusionSuspect(ifCoveredBy: mainWindow) }
                    mainWindow.makeKeyAndOrderFront(nil)
                    ZonvieCore.appLog("[cursor_grid_changed] activated main window (cursor on gridId=\(gridId) surface=\(surfaceId))")
                }
            }
        }
    }

    // MARK: - Highlight helpers

    private func updateSpecialWindowBorder(containerView: NSView, borderColor: NSColor, lineWidth: CGFloat) {
        guard let layer = containerView.layer else { return }
        layer.mask = nil
        layer.borderWidth = 0.0
        layer.borderColor = nil

        let borderLayer: CAShapeLayer
        if let existing = layer.sublayers?.first(where: { $0.name == Self.specialWindowBorderLayerName }) as? CAShapeLayer {
            borderLayer = existing
        } else {
            let created = CAShapeLayer()
            created.name = Self.specialWindowBorderLayerName
            created.fillColor = NSColor.clear.cgColor
            layer.addSublayer(created)
            borderLayer = created
        }

        let inset = lineWidth / 2.0
        let borderRect = layer.bounds.insetBy(dx: inset, dy: inset)
        let borderRadius = max(0.0, Self.specialWindowCornerRadius - inset)
        borderLayer.frame = layer.bounds
        borderLayer.contentsScale = containerView.window?.backingScaleFactor ?? 2.0
        borderLayer.strokeColor = borderColor.cgColor
        borderLayer.lineWidth = lineWidth
        borderLayer.path = CGPath(
            roundedRect: borderRect,
            cornerWidth: borderRadius,
            cornerHeight: borderRadius,
            transform: nil
        )
    }

    /// A highlight group's foreground or background, `fallback` when the
    /// group is undefined.
    private func hlColor(_ name: String, foreground: Bool, fallback: NSColor) -> NSColor {
        guard let corePtr = self.core else { return fallback }
        var fg: UInt32 = 0
        var bg: UInt32 = 0
        guard zonvie_core_get_hl_by_name(corePtr, name, &fg, &bg) != 0 else { return fallback }
        return Self.rgbColor(foreground ? fg : bg)
    }

    /// Get the Search highlight color (background) for cmdline border.
    private func getSearchHighlightColor() -> NSColor {
        hlColor("Search", foreground: false, fallback: .yellow)
    }

    /// The published default_colors_set pair; 0xFFFFFFFF is the only "unset"
    /// value (0 is a black Normal colour). Main thread.
    private var defaultColors: (fg: UInt32, bg: UInt32) = (0xFFFF_FFFF, 0xFFFF_FFFF)

    private static func rgbColor(_ rgb: UInt32) -> NSColor {
        NSColor(red: CGFloat((rgb >> 16) & 0xFF) / 255.0,
                green: CGFloat((rgb >> 8) & 0xFF) / 255.0,
                blue: CGFloat(rgb & 0xFF) / 255.0, alpha: 1.0)
    }

    /// The Normal background for the message panels, from default_colors_set.
    private func getNormalBackgroundColor() -> NSColor {
        defaultColors.bg == 0xFFFF_FFFF
            ? NSColor(red: 0.1, green: 0.1, blue: 0.15, alpha: 1.0)
            : Self.rgbColor(defaultColors.bg)
    }

    /// The Normal foreground for the message panels, from default_colors_set.
    private func getNormalForegroundColor() -> NSColor {
        defaultColors.fg == 0xFFFF_FFFF ? NSColor.white : Self.rgbColor(defaultColors.fg)
    }

    /// Get the Comment highlight color (foreground) for cmdline icon.
    private func getCommentHighlightColor() -> NSColor {
        hlColor("Comment", foreground: true, fallback: .gray)
    }

    // MARK: - ext_cmdline callbacks

    private func onCmdlineShow(
        content: UnsafePointer<zonvie_cmdline_chunk>?,
        contentCount: Int,
        pos: UInt32,
        firstc: UInt8,
        prompt: UnsafePointer<UInt8>?,
        promptLen: Int,
        indent: UInt32,
        level: UInt32,
        promptHlId: UInt32
    ) {
        // Log strings only when logging: this runs per keystroke under grid_mu.
        if ZonvieCore.appLogEnabled {
            var contentStr = ""
            if let content = content, contentCount > 0 {
                for i in 0..<contentCount {
                    let chunk = content[i]
                    if let textPtr = chunk.text {
                        let text = String(bytes: UnsafeBufferPointer(start: textPtr, count: chunk.text_len), encoding: .utf8) ?? ""
                        contentStr += text
                    }
                }
            }

            let promptStr: String
            if let prompt = prompt, promptLen > 0 {
                promptStr = String(bytes: UnsafeBufferPointer(start: prompt, count: promptLen), encoding: .utf8) ?? ""
            } else {
                promptStr = ""
            }

            let firstcChar = firstc > 0 ? String(UnicodeScalar(firstc)) : ""
            ZonvieCore.appLog("[cmdline_show] level=\(level) firstc='\(firstcChar)'(\(firstc)) prompt='\(promptStr)' pos=\(pos) content='\(contentStr)'")
        }

        // Defer cmdlineFirstc write to main thread to avoid data race
        // (this callback runs on the Zig RPC thread).
        let capturedFirstc = firstc
        ZonvieCore.appLog("[cmdline_show] set cmdlineFirstc=\(firstc)")

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let changed = self.cmdlineFirstc != capturedFirstc
            self.cmdlineFirstc = capturedFirstc
            // Once per showing (hide resets firstc), not per keystroke: the
            // icon is an SF Symbol build and a grid_mu highlight lookup.
            if changed { self.updateCmdlineIcon(firstc: capturedFirstc) }
        }
    }

    private func onCmdlineHide(level: UInt32) {
        ZonvieCore.appLog("[cmdline_hide] level=\(level)")
        // Defer cmdlineFirstc write to main thread to avoid data race
        // (this callback runs on the Zig RPC thread).
        DispatchQueue.main.async { [weak self] in
            self?.cmdlineFirstc = 0
        }
    }

    /// Updates the cmdline icon based on firstc character
    /// - Parameter firstc: The firstc character (optional, uses self.cmdlineFirstc if nil)
    private func updateCmdlineIcon(firstc: UInt8? = nil) {
        guard let iconView = self.cmdlineIconView else {
            ZonvieCore.appLog("[cmdline_icon] iconView is nil, skipping")
            return
        }

        let fc = firstc ?? self.cmdlineFirstc
        let symbolName: String

        switch fc {
        case UInt8(ascii: "/"), UInt8(ascii: "?"):
            symbolName = "magnifyingglass"
        case UInt8(ascii: ":"):
            symbolName = "chevron.right"
        default:
            symbolName = "chevron.right"
        }

        let tintColor = self.getCommentHighlightColor()

        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) {
            let sizeConfig = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
            let colorConfig = NSImage.SymbolConfiguration(hierarchicalColor: tintColor)
            let combinedConfig = sizeConfig.applying(colorConfig)
            iconView.image = image.withSymbolConfiguration(combinedConfig)
        }

        ZonvieCore.appLog("[cmdline_icon] updated to '\(symbolName)' for firstc=\(fc)")
    }

    /// Whether the decorated surface of `kind` shows a copy-content button.
    private func copyButtonEnabled(for kind: ExternalGridKind) -> Bool {
        switch kind {
        case .cmdline:
            return ZonvieConfig.shared.cmdline.copyButton
        case .msgShow, .msgHistory:
            return ZonvieConfig.shared.messages.copyButton
        case .popupmenu, .normal:
            return false
        }
    }

    /// Width the copy button reserves on the trailing edge of the container.
    private func copyButtonReservedWidth(for kind: ExternalGridKind) -> CGFloat {
        copyButtonEnabled(for: kind) ? ZonvieConfig.copyButtonTotalWidth : 0.0
    }

    /// Width the close badge reserves on the leading edge: msg_show only.
    private func closeButtonReservedWidth(for kind: ExternalGridKind) -> CGFloat {
        kind == .msgShow ? CGFloat(zonvie_msg_close_badge_reserve_px(1)) : 0.0
    }

    /// The badge's frame in a container, from the shared top-left-origin rect
    /// flipped into AppKit's bottom-left origin. Nil when it does not fit.
    private func closeButtonFrame(containerWidth: CGFloat, containerHeight: CGFloat) -> NSRect? {
        var r = zonvie_rectf()
        guard zonvie_msg_close_badge_rect(Float(containerWidth), Float(containerHeight), 1, &r) else { return nil }
        return NSRect(x: CGFloat(r.left), y: containerHeight - CGFloat(r.bottom),
                      width: CGFloat(r.right - r.left), height: CGFloat(r.bottom - r.top))
    }

    private func makeCloseMessageButton() -> MsgCloseBadgeButton {
        let button = MsgCloseBadgeButton()
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleNone
        button.toolTip = "Close"
        button.target = self
        button.action = #selector(dismissMsgShowFloat(_:))
        button.onHoverChange = { [weak self] onBadge in
            guard let self else { return }
            // Entering the badge enters the window too (the shared invariant).
            // Leaving it says nothing about the window: AppKit may deliver
            // the window's exit first, and that must stand.
            self.updateMsgShowPointer(onSurface: onBadge || self.msgShowChrome.on_surface, onBadge: onBadge)
        }
        return button
    }

    /// Feed a pointer change to the shared chrome state, and repaint the badge
    /// only when its look changed. Main thread only.
    private func updateMsgShowPointer(onSurface: Bool, onBadge: Bool) {
        if zonvie_msg_show_chrome_pointer(&msgShowChrome, onSurface, onBadge) {
            applyMsgCloseBadgeLook()
        }
    }

    /// Draw the badge in its current look. The hidden look paints an empty
    /// image rather than hiding the view: AppKit does not fire the tracking
    /// area of a hidden view, so a badge unhidden later never saw the pointer
    /// arrive. Nothing can press it unseen: a pointer on the window makes the
    /// look at least resting.
    private func applyMsgCloseBadgeLook() {
        guard let button = msgShowCloseButton else { return }
        var paint = zonvie_msg_badge_paint()
        guard zonvie_msg_close_badge_paint(zonvie_msg_show_chrome_look(&msgShowChrome), 1, &paint) else { return }
        button.image = Self.makeCloseBadgeImage(size: button.frame.size, paint: paint, color: getCommentHighlightColor())
    }

    /// The disc and cross frontend_rules describes for one look.
    private static func makeCloseBadgeImage(size: NSSize, paint: zonvie_msg_badge_paint, color: NSColor) -> NSImage {
        NSImage(size: size, flipped: false) { rect in
            // AppKit strokes a zero lineWidth as a hairline, not as nothing.
            guard paint.cross_stroke_px > 0 else { return true }
            color.withAlphaComponent(CGFloat(paint.fill_alpha)).setFill()
            NSBezierPath(ovalIn: rect).fill()
            let inset = CGFloat(paint.cross_inset_px)
            let cross = NSBezierPath()
            cross.move(to: NSPoint(x: inset, y: inset))
            cross.line(to: NSPoint(x: rect.width - inset, y: rect.height - inset))
            cross.move(to: NSPoint(x: inset, y: rect.height - inset))
            cross.line(to: NSPoint(x: rect.width - inset, y: inset))
            cross.lineWidth = CGFloat(paint.cross_stroke_px)
            cross.lineCapStyle = .round
            color.setStroke()
            cross.stroke()
            return true
        }
    }

    /// The msg_show close badge. Async for the same reason as setMsgHover:
    /// the dismiss takes the grid lock and fires the close callbacks inside.
    @objc private func dismissMsgShowFloat(_ sender: MsgCloseBadgeButton) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let core = self.core else { return }
            zonvie_core_dismiss_msg_show(core)
            self.scheduleMsgTimer()
        }
    }

    /// A press on the msg_show window drags it until release. Tracked here
    /// rather than with performDrag, which returns before the drag happens and
    /// so cannot say whether it moved. The first real move pins the window:
    /// main-queue work still runs while this loop tracks, and a re-layout in
    /// it must not pull the window back. A press that moves nothing pins
    /// nothing. Main thread only.
    func beginMsgShowDrag(with event: NSEvent) {
        guard let window = externalWindows[ZonvieCore.messageGridId] else { return }
        let startPointer = NSEvent.mouseLocation
        let startOrigin = window.frame.origin
        window.trackEvents(matching: [.leftMouseDragged, .leftMouseUp], timeout: NSEvent.foreverDuration, mode: .eventTracking) { tracked, stop in
            guard let tracked, tracked.type == .leftMouseDragged else {
                stop.pointee = true
                return
            }
            let pointer = NSEvent.mouseLocation
            let origin = NSPoint(x: startOrigin.x + pointer.x - startPointer.x,
                                 y: startOrigin.y + pointer.y - startPointer.y)
            guard origin != window.frame.origin else { return }
            zonvie_msg_show_chrome_drag_ended(&self.msgShowChrome, true)
            window.setFrameOrigin(origin)
        }
    }

    private func makeCopyContentButton(gridId: Int64) -> CopyContentButton {
        let button = CopyContentButton(gridId: gridId)
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.imagePosition = .imageOnly
        // The icon is deliberately smaller than the button so the hover wash
        // has a margin; scaling up would fill that margin back in.
        button.imageScaling = .scaleNone
        button.toolTip = "Copy contents"
        button.target = self
        button.action = #selector(copyDecoratedGridContent(_:))
        applyCopyButtonImage(button, copied: false)
        return button
    }

    private func applyCopyButtonImage(_ button: CopyContentButton, copied: Bool) {
        let tint = self.getCommentHighlightColor()
        button.hoverBackgroundColor = tint.withAlphaComponent(0.22)
        guard copied else {
            button.image = Self.makeCopyIconImage(size: ZonvieConfig.copyButtonIconSize, color: tint)
            return
        }
        guard let image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "Copied") else { return }
        let sizeConfig = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        let colorConfig = NSImage.SymbolConfiguration(hierarchicalColor: tint)
        button.image = image.withSymbolConfiguration(sizeConfig.applying(colorConfig))
    }

    /// Two overlapping rounded squares: the back one up and to the right, the
    /// front one down and to the left, with the back outline clipped where the
    /// front covers it. Drawn rather than taken from SF Symbols because
    /// `square.on.square` stacks the other way round (back upper-LEFT), and the
    /// icon has to match the Windows shader glyph (addCopyIconVerts/ICON_COPY).
    private static func makeCopyIconImage(size: CGFloat, color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let stroke = max(1.0, rect.width / 12.0)
            // The two squares span the box together, so a larger side means a
            // smaller diagonal offset between them. At 18pt they need to share
            // roughly two thirds of a side to read as a stack rather than as
            // two squares touching at a corner.
            let side = rect.width * 0.75
            let radius = side * 0.24
            // Stroke straddles the path, so inset by half of it to keep the
            // outline inside the icon box.
            let backRect = NSRect(x: rect.maxX - side, y: rect.maxY - side, width: side, height: side)
                .insetBy(dx: stroke / 2, dy: stroke / 2)
            let frontRect = NSRect(x: rect.minX, y: rect.minY, width: side, height: side)
                .insetBy(dx: stroke / 2, dy: stroke / 2)

            color.setStroke()

            NSGraphicsContext.saveGraphicsState()
            let clip = NSBezierPath(rect: rect)
            clip.append(NSBezierPath(
                roundedRect: frontRect.insetBy(dx: -stroke, dy: -stroke),
                xRadius: radius,
                yRadius: radius
            ))
            clip.windingRule = .evenOdd
            clip.setClip()
            let back = NSBezierPath(roundedRect: backRect, xRadius: radius, yRadius: radius)
            back.lineWidth = stroke
            back.stroke()
            NSGraphicsContext.restoreGraphicsState()

            let front = NSBezierPath(roundedRect: frontRect, xRadius: radius, yRadius: radius)
            front.lineWidth = stroke
            front.stroke()
            return true
        }
    }

    /// Copy the grid's rendered text to the pasteboard.
    ///
    /// The text is read straight from the core's grid, so what lands on the
    /// pasteboard is exactly what the surface displays. The core lock is held
    /// for the whole of handleRedraw, so the read is a try-lock: on contention
    /// the click is retried a few times before being dropped rather than
    /// blocking (and possibly deadlocking) the main thread.
    @objc private func copyDecoratedGridContent(_ sender: CopyContentButton) {
        copyDecoratedGridContent(gridId: sender.gridId, button: sender, attemptsLeft: 5)
    }

    private func copyDecoratedGridContent(gridId: Int64, button: CopyContentButton, attemptsLeft: Int) {
        guard let corePtr = self.core else { return }

        // Sized for a cmdline / notification; a longer :messages history falls
        // back to a second call with the exact size the core reports.
        var buffer = [UInt8](repeating: 0, count: 4096)
        var needed = buffer.withUnsafeMutableBufferPointer {
            zonvie_core_try_get_grid_text(corePtr, gridId, $0.baseAddress, $0.count)
        }
        if needed > buffer.count {
            buffer = [UInt8](repeating: 0, count: needed)
            needed = buffer.withUnsafeMutableBufferPointer {
                zonvie_core_try_get_grid_text(corePtr, gridId, $0.baseAddress, $0.count)
            }
        }

        if needed < 0 {
            guard attemptsLeft > 1 else {
                ZonvieCore.appLog("[copy_button] gridId=\(gridId) gave up: core grid lock unavailable")
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self, weak button] in
                guard let self, let button else { return }
                self.copyDecoratedGridContent(gridId: gridId, button: button, attemptsLeft: attemptsLeft - 1)
            }
            return
        }

        // `needed` is the full text size, not the bytes written: the grid can
        // grow between the two calls (grid_mu is released in between).
        guard needed > 0 else {
            ZonvieCore.appLog("[copy_button] gridId=\(gridId) had no text to copy")
            return
        }
        let text = String(decoding: buffer[0..<min(Int(needed), buffer.count)], as: UTF8.self)

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        ZonvieCore.appLog("[copy_button] copied \(needed) bytes from gridId=\(gridId)")

        // Brief acknowledgement so the click has visible feedback even though
        // the window itself does not change.
        applyCopyButtonImage(button, copied: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self, weak button] in
            guard let self, let button else { return }
            self.applyCopyButtonImage(button, copied: false)
        }
    }

    // MARK: - ext_popupmenu callbacks

    private func onPopupmenuShow(
        items: UnsafePointer<zonvie_popupmenu_item>?,
        itemCount: Int,
        selected: Int32,
        row: Int32,
        col: Int32,
        gridId: Int64,
        colors: UnsafePointer<zonvie_popupmenu_colors>?
    ) {
        ZonvieCore.appLog("[popupmenu_show] items=\(itemCount) selected=\(selected) pos=(\(row),\(col)) grid=\(gridId)")

        // Capture Pmenu bg color from the core-resolved highlight.
        // This runs on the core thread; store it thread-safely so the
        // main-thread container bg update can read it.
        if let c = colors?.pointee {
            // The top byte is the blend ('pumblend', 0...100), not part of
            // the colour. It rides on the colour's alpha: the container fill
            // and the Pmenu cells both read it from there.
            let blend = min(c.pmenu_bg >> 24, 100)
            self.popupmenuBgColor = Self.rgbColor(c.pmenu_bg & 0xFFFFFF)
                .withAlphaComponent(1.0 - CGFloat(blend) / 100.0)
            ZonvieCore.appLog("[popupmenu] pmenu_bg=\(String(format: "#%06X", c.pmenu_bg & 0xFFFFFF)) pmenu_sel_bg=\(String(format: "#%06X", c.pmenu_sel_bg & 0xFFFFFF)) blend=\(blend)")
        }
    }

    private func onPopupmenuHide() {
        ZonvieCore.appLog("[popupmenu_hide]")
        self.popupmenuBgColor = nil
    }

    // MARK: - OS Notification (UserNotifications)

    /// Shared delegate instance for foreground notification display
    private static let notificationDelegate = NotificationDelegate()

    /// Request notification permission (call on app launch)
    static func requestNotificationPermission() {
        let center = UNUserNotificationCenter.current()
        // Set delegate to allow foreground notification display
        center.delegate = notificationDelegate
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error = error {
                ZonvieCore.appLog("[notification] permission error: \(error)")
            } else {
                ZonvieCore.appLog("[notification] permission granted: \(granted)")
            }
        }
    }

    private func showOSNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil  // Immediate delivery
        )

        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                ZonvieCore.appLog("[notification] failed to show: \(error)")
            } else {
                ZonvieCore.appLog("[notification] shown: title='\(title)' body='\(body)'")
            }
        }
    }

    // MARK: - ext_messages callbacks

    private func onMsgShow(
        view: zonvie_msg_view_type,
        kind: UnsafePointer<CChar>?,
        kindLen: Int,
        chunks: UnsafePointer<zonvie_msg_chunk>?,
        chunkCount: Int,
        replaceLast: Int32,
        history: Int32,
        append: Int32,
        msgId: Int64,
        timeoutMs: UInt32
    ) {
        let kindStr: String
        if let kind = kind, kindLen > 0 {
            let kindBytes = UnsafeBufferPointer(
                start: UnsafeRawPointer(kind).assumingMemoryBound(to: UInt8.self),
                count: kindLen
            )
            kindStr = String(decoding: kindBytes, as: UTF8.self)
        } else {
            kindStr = ""
        }

        let contentStr = ZonvieCore.concatMsgChunks(chunks, chunkCount)
        // Use first chunk's hl_id for color
        let primaryHlId: Int32 = (chunks != nil && chunkCount > 0) ? Int32(bitPattern: chunks![0].hl_id) : 0

        let timeoutSec = Double(timeoutMs) / 1000.0

        ZonvieCore.appLog("[msg_show] view=\(view.rawValue) kind='\(kindStr)' content='\(contentStr)' hl_id=\(primaryHlId) replaceLast=\(replaceLast) history=\(history) append=\(append) msgId=\(msgId) timeoutMs=\(timeoutMs)")

        let isConfirmView = view == ZONVIE_MSG_VIEW_CONFIRM
        let isMini = view == ZONVIE_MSG_VIEW_MINI
        let isNone = view == ZONVIE_MSG_VIEW_NONE
        let isNotification = view == ZONVIE_MSG_VIEW_NOTIFICATION

        ZonvieCore.appLog("[msg_show] view check: rawValue=\(view.rawValue) isNotification=\(isNotification) ZONVIE_MSG_VIEW_NOTIFICATION=\(ZONVIE_MSG_VIEW_NOTIFICATION.rawValue)")

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }

            if isNone {
                return
            }

            if isNotification {
                ZonvieCore.appLog("[msg_show] calling showOSNotification")
                self.showOSNotification(title: "Neovim", body: contentStr)
            } else if isConfirmView {
                // Confirm messages go to separate bottom-center window.
                // number_prompt asks the user to pick a numbered choice and
                // blocks Neovim exactly like the others, so it takes the same
                // geometry; excluding it gave a blocking prompt the narrower
                // non-confirm layout. The core pins every interactive prompt
                // to this view, so there is no configuration that avoids it.
                let isConfirm = kindStr.withCString { zonvie_core_msg_kind_is_interactive($0, strlen($0)) }
                self.showPromptWindow(content: contentStr, hlId: primaryHlId, isConfirm: isConfirm)
            } else if isMini {
                self.updateMini(.custom, content: contentStr, timeout: timeoutSec)
            } else {
                // The stack rule is the core's, shared with Windows.
                var evict = 0
                let action = zonvie_core_msg_stack_plan(self.pendingMessages.count, replaceLast, append, &evict)
                switch Int(action) {
                case Int(ZONVIE_MSG_STACK_REPLACE_LAST):
                    self.pendingMessages[self.pendingMessages.count - 1] = (kind: kindStr, content: contentStr, hlId: primaryHlId)
                case Int(ZONVIE_MSG_STACK_APPEND_TO_LAST):
                    let last = self.pendingMessages.removeLast()
                    self.pendingMessages.append((kind: last.kind, content: last.content + contentStr, hlId: last.hlId))
                default:
                    self.pendingMessages.append((kind: kindStr, content: contentStr, hlId: primaryHlId))
                }
                self.pendingMessages.removeFirst(min(evict, self.pendingMessages.count))
                self.armMessageAutoHide(timeoutMs: timeoutMs)
                self.showToastOrHide()
            }
        }
    }

    private func onMsgClear() {
        ZonvieCore.appLog("[msg_clear]")

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.pendingMessages.removeAll()
            // The core resends every status it still holds right after this
            // clear (sendMsgClear); a session reset holds none.
            self.extFloatStatus.removeAll()
            self.hideMessageWindow()
            self.hidePromptWindow()
        }
    }

    /// The latest non-empty text of each status routed to ext_float.
    private var extFloatStatus: [MiniWindowId: String] = [:]

    /// The toast, as on Windows: the msg_show stack, then the non-empty
    /// statuses. Statuses never enter or clear the stack; the window hides
    /// only when both are empty.
    private func showToastOrHide() {
        let channels = MiniWindowId.allCases.filter { extFloatStatus[$0] != nil }
        let lines = pendingMessages.map { $0.content } + channels.compactMap { extFloatStatus[$0] }
        guard !lines.isEmpty else {
            hideMessageWindow()
            return
        }
        let kind = pendingMessages.last?.kind ?? channels.last?.rawValue ?? ""
        showMessageWindow(kind: kind, content: lines.joined(separator: "\n"), hlId: pendingMessages.last?.hlId ?? 0)
    }

    /// timeout_ms=0 means no auto-hide (e.g. errors). The timer belongs to
    /// the stack: it empties it and leaves the statuses showing.
    private func armMessageAutoHide(timeoutMs: UInt32) {
        messageAutoHideWorkItem?.cancel()
        messageAutoHideWorkItem = nil
        guard timeoutMs > 0 else { return }
        let workItem = DispatchWorkItem { [weak self] in
            self?.pendingMessages.removeAll()
            self?.showToastOrHide()
        }
        messageAutoHideWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(timeoutMs) / 1000.0, execute: workItem)
    }

    /// showmode, showcmd and ruler are one status message under three
    /// labels: the same chunk concatenation, the same ZONVIE_MSG_VIEW_NONE
    /// early return and the same four-way view dispatch. All three are
    /// state-driven, so the ext_float arm hides on empty content rather than
    /// arming a timeout the way msg_show does.
    private func onMsgStatus(
        _ miniId: MiniWindowId,
        label: String,
        view: zonvie_msg_view_type,
        chunks: UnsafePointer<zonvie_msg_chunk>?,
        chunkCount: Int
    ) {
        let contentStr = ZonvieCore.concatMsgChunks(chunks, chunkCount)

        ZonvieCore.appLog("[msg_\(label)] content='\(contentStr)' view=\(view.rawValue)")

        if view == ZONVIE_MSG_VIEW_NONE {
            return
        }

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            switch view {
            case ZONVIE_MSG_VIEW_MINI:
                self.updateMini(miniId, content: contentStr)
            case ZONVIE_MSG_VIEW_EXT_FLOAT:
                // ext_float: state-driven (no timeout; each channel is cleared
                // when Neovim sends it empty), as Windows status_messages.
                self.extFloatStatus[miniId] = contentStr.isEmpty ? nil : contentStr
                self.showToastOrHide()
            case ZONVIE_MSG_VIEW_NOTIFICATION:
                self.showOSNotification(title: "Neovim", body: contentStr)
            default:
                self.updateMini(miniId, content: contentStr)
            }
        }
    }

    /// Concatenate a msg chunk array into one string. Chunks with a null
    /// pointer or zero length contribute nothing.
    private static func concatMsgChunks(_ chunks: UnsafePointer<zonvie_msg_chunk>?, _ chunkCount: Int) -> String {
        guard let chunks = chunks, chunkCount > 0 else { return "" }
        var out = ""
        for i in 0..<chunkCount {
            let chunk = chunks[i]
            if let textPtr = chunk.text, chunk.text_len > 0 {
                out += String(decoding: UnsafeBufferPointer(start: textPtr, count: chunk.text_len), as: UTF8.self)
            }
        }
        return out
    }

    // MARK: - Mini View Display

    /// Compute mini window size (width_pt, height_pt, line_count) for given content.
    /// Width is the max line width plus horizontal padding, clamped to [40, maxWidth].
    /// Height wraps tightly around the font's actual rendered line metrics so the
    /// popup looks visibly "mini". NSFont.pointSize is a typographic em (not a
    /// pixel height), so using cellHeightPt * 0.75 directly leaves enough vertical
    /// gap to make the popup look full-sized — derive the box height from the
    /// font's ascender/descender/leading instead.
    private func miniWindowSize(
        content: String,
        font: NSFont,
        maxWidth_pt: CGFloat
    ) -> (width_pt: CGFloat, height_pt: CGFloat, lineCount: Int) {
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        let lineCount = max(1, lines.count)
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        var maxLineWidth_pt: CGFloat = 0
        for line in lines {
            let w = (String(line) as NSString).size(withAttributes: attrs).width
            if w > maxLineWidth_pt { maxLineWidth_pt = w }
        }
        let textWidth_pt = maxLineWidth_pt + 12
        let width_pt = min(max(textWidth_pt, 40), maxWidth_pt)
        // Font's actual rendered line height + small vertical padding.
        let fontLineHeight_pt = ceil(font.ascender + abs(font.descender) + font.leading)
        let lineHeight_pt = fontLineHeight_pt + 2
        let height_pt = lineHeight_pt * CGFloat(lineCount)
        return (width_pt, height_pt, lineCount)
    }

    /// Configure an NSTextField label so explicit `\n` in stringValue produces
    /// multiple visible lines. Called after each stringValue change.
    private func configureMiniLabelForMultiline(_ label: NSTextField) {
        label.usesSingleLineMode = false
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byClipping
        label.cell?.wraps = true
        label.cell?.isScrollable = false
    }

    /// Mini content as shown (zonvie_core_clamp_mini_content): past ten lines,
    /// nine plus a summary. The mini is one NSTextField, so an unbounded
    /// `:history` dump laid out a window tens of thousands of points tall.
    private func clampMiniContent(_ content: String) -> String {
        guard !content.isEmpty else { return content }
        let len = content.utf8.count
        var out = [CChar](repeating: 0, count: len + 48)
        let cap = out.count
        let n = content.withCString { zonvie_core_clamp_mini_content($0, len, &out, cap) }
        return String(decoding: out[0..<n].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Update a mini window with new content
    /// - Parameters:
    ///   - miniId: The mini window identifier
    ///   - rawContent: The content to display, before the mini line bound
    ///   - timeout: Optional timeout in seconds (nil = use default, 0 = no auto-hide)
    private func updateMini(_ miniId: MiniWindowId, content rawContent: String, timeout: Double? = nil) {
        let content = clampMiniContent(rawContent)
        // Hiding needs no main window; showing is sized and placed by it.
        guard content.isEmpty || terminalView?.window != nil else { return }

        miniWindows[miniId]?.hideWorkItem?.cancel()
        miniWindows[miniId]?.hideWorkItem = nil

        if content.isEmpty {
            if let state = miniWindows[miniId] {
                state.window?.orderOut(nil)
            }
            miniWindows[miniId]?.content = ""
            updateMiniPositions()
            return
        }
        guard let mainWindow = terminalView?.window else { return }

        let normalFg = getNormalForegroundColor()
        let normalBg = getNormalBackgroundColor()

        if miniWindows[miniId]?.window == nil || miniWindows[miniId]?.label == nil {
            miniWindows[miniId] = createMiniWindow()
        }
        if let window = miniWindows[miniId]?.window, let label = miniWindows[miniId]?.label {
            miniWindows[miniId]?.content = content
            let font = miniFont(mainWindow: mainWindow)
            label.stringValue = content
            label.font = font
            label.textColor = normalFg
            window.contentView?.layer?.backgroundColor = Self.miniPanelBackground(normalBg)

            // Window box wraps tightly around the font's actual rendered metrics.
            let size = miniWindowSize(
                content: content,
                font: font,
                maxWidth_pt: mainWindow.frame.width
            )
            var frame = window.frame
            frame.size.width = size.width_pt
            frame.size.height = size.height_pt
            window.setFrame(frame, display: true)

            configureMiniLabelForMultiline(label)
            label.alignment = .left
        }

        updateMiniPositions()
        if let window = miniWindows[miniId]?.window {
            orderPanelFront(window)
        }
        // Name the window the way the OS window list does, so a harness that
        // observes windows from outside can tell a mini apart from the other
        // message windows the app puts on screen. `windowNumber` IS the
        // CGWindowID CGWindowListCopyWindowInfo reports.
        if ZonvieCore.appLogEnabled, let number = miniWindows[miniId]?.window?.windowNumber {
            ZonvieCore.appLog("[mini_window] mini=\(miniId) number=\(number)")
        }

        if let timeout = timeout, timeout > 0 {
            let workItem = DispatchWorkItem { [weak self] in
                self?.updateMini(miniId, content: "")
            }
            miniWindows[miniId]?.hideWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: workItem)
        }
    }

    /// Mini font is noticeably smaller than the editor font: ~60% of the
    /// editor cell height (NSFont.pointSize is a typographic em — a gentler
    /// ratio like 0.75 still renders close to the editor row).
    private func miniFont(mainWindow: NSWindow) -> NSFont {
        let scale = mainWindow.backingScaleFactor
        let cellHeightPt: CGFloat
        if let renderer = terminalView?.renderer {
            cellHeightPt = CGFloat(renderer.cellHeightPx) / scale
        } else {
            cellHeightPt = 18
        }
        return NSFont.monospacedSystemFont(ofSize: max(10, cellHeightPt * 0.6), weight: .regular)
    }

    /// An empty mini window; updateMini sets its content, colors and size.
    private func createMiniWindow() -> MiniWindowState {
        let windowRect = NSRect(x: 0, y: 0, width: 40, height: 20)

        let window = NSWindow(
            contentRect: windowRect,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.hasShadow = false
        window.level = .floating
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = true
        window.ignoresMouseEvents = true

        let containerView = NSView(frame: NSRect(origin: .zero, size: windowRect.size))
        containerView.wantsLayer = true

        let label = NSTextField(labelWithString: "")
        label.backgroundColor = .clear
        label.isBordered = false
        label.isEditable = false
        label.translatesAutoresizingMaskIntoConstraints = false
        containerView.addSubview(label)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: containerView.leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: containerView.trailingAnchor, constant: -8),
            label.topAnchor.constraint(equalTo: containerView.topAnchor),
            label.bottomAnchor.constraint(equalTo: containerView.bottomAnchor),
        ])

        window.contentView = containerView

        var state = MiniWindowState()
        state.window = window
        state.label = label
        return state
    }

    /// Update positions of all visible mini windows (stacking from bottom to top)
    private func updateMiniPositions() {
        // Bottom-right of the target area
        guard let target = msgTargetFrame(ZonvieConfig.shared.messages.miniPos) else { return }
        let anchorX = target.maxX
        let anchorY = target.minY

        let visibleMinis = MiniWindowId.allCases.filter { miniWindows[$0]?.isVisible == true }

        // Position each visible mini at bottom-right, stacking upward.
        // Use each window's actual height so multi-line minis don't overlap.
        var stackedHeight_pt: CGFloat = 0
        for miniId in visibleMinis {
            guard let window = miniWindows[miniId]?.window else { continue }

            let windowWidth = window.frame.width
            let windowHeight = window.frame.height
            let x = anchorX - windowWidth
            let y = anchorY + stackedHeight_pt

            let newFrame = NSRect(x: x, y: y, width: windowWidth, height: windowHeight)
            window.setFrame(newFrame, display: true)

            stackedHeight_pt += windowHeight
        }
    }

    /// Get color for message kind (error=red, warning=yellow, etc.)
    private func messageTone(_ kind: String) -> UInt32 {
        UInt32(kind.withCString { zonvie_core_msg_kind_tone($0, strlen($0)) })
    }

    private func getColorForMessageKind(_ kind: String, hlId: Int32) -> NSColor {
        switch messageTone(kind) {
        case ZONVIE_MSG_TONE_ERROR: return NSColor(red: 1.0, green: 0.4, blue: 0.4, alpha: 1.0)
        case ZONVIE_MSG_TONE_WARN: return NSColor(red: 1.0, green: 0.85, blue: 0.4, alpha: 1.0)
        case ZONVIE_MSG_TONE_PROMPT: return NSColor(red: 0.6, green: 0.8, blue: 1.0, alpha: 1.0)
        case ZONVIE_MSG_TONE_SEARCH: return NSColor(red: 0.6, green: 1.0, blue: 0.6, alpha: 1.0)
        default: return self.getNormalForegroundColor()
        }
    }

    /// Returns the terminal view's frame in screen coordinates.
    /// Uses the actual Auto Layout position, so tab bar, sidebar, and title bar
    /// offsets are automatically accounted for without style-specific branching.
    /// The screen rect a window's grid content occupies: the terminal view's
    /// for the main window, whose content view also holds the tab bar or
    /// sidebar; the content layout rect for an external window, whose content
    /// is the grid. Reading `contentLayoutRect` for the main window put a box
    /// anchored to a grid off by the chrome.
    private func gridContentScreenFrame(of window: NSWindow) -> NSRect {
        if window === terminalView?.window, let frame = terminalViewScreenFrame() { return frame }
        return window.convertToScreen(window.contentLayoutRect)
    }

    private func terminalViewScreenFrame() -> NSRect? {
        guard let mainView = terminalView, let window = mainView.window else { return nil }
        // Ensure Auto Layout has resolved before reading the frame.
        // Prevents stale coordinates after window resize or tabline toggle.
        mainView.layoutSubtreeIfNeeded()
        // The grid, not the drawable: a translucent sidebar covers the insets.
        var grid = mainView.bounds
        grid.origin.x += mainView.gridInsetsPt.left
        grid.size.width -= mainView.gridInsetsPt.left + mainView.gridInsetsPt.right
        // Unflipped: the bottom inset moves the origin up.
        grid.origin.y += mainView.gridInsetsPt.bottom
        grid.size.height -= mainView.gridInsetsPt.top + mainView.gridInsetsPt.bottom
        return window.convertToScreen(mainView.convert(grid, to: nil))
    }

    /// Cells `rows` x `cols` from (`row`, `col`) of a grid whose content
    /// occupies `content`, in AppKit screen points (Y up).
    private static func cellScreenRect(
        content: NSRect, row: Int32, col: Int32, rows: Int32, cols: Int32,
        cellWPt: CGFloat, cellHPt: CGFloat
    ) -> NSRect {
        let height = CGFloat(rows) * cellHPt
        return NSRect(x: content.minX + CGFloat(col) * cellWPt,
                      y: content.maxY - CGFloat(row) * cellHPt - height,
                      width: CGFloat(cols) * cellWPt, height: height)
    }

    /// cellScreenRect for grid 1 cells of the main surface, whose grid
    /// content occupies `content`: under split islands cell (`row`, `col`)
    /// is where the committed map draws it (GridInputView.splitCellPx), off
    /// the lattice by the cards' margins, paddings and gaps, and the cells
    /// run on from it in plain cells. `scale` is the main window's.
    private func mainSurfaceCellScreenRect(
        content: NSRect, row: Int32, col: Int32, rows: Int32, cols: Int32,
        cellWPt: CGFloat, cellHPt: CGFloat, scale: CGFloat
    ) -> NSRect {
        guard scale > 0, let px = terminalView?.splitCellPx(gridId: 1, row: row, col: col) else {
            return Self.cellScreenRect(content: content, row: row, col: col, rows: rows, cols: cols,
                                       cellWPt: cellWPt, cellHPt: cellHPt)
        }
        let height = CGFloat(rows) * cellHPt
        return NSRect(x: content.minX + px.x / scale, y: content.maxY - px.y / scale - height,
                      width: CGFloat(cols) * cellWPt, height: height)
    }

    /// Get target frame for ext-float positioning based on config
    private func getExtFloatTargetFrame() -> NSRect {
        return msgTargetFrame(ZonvieConfig.shared.messages.extFloatPos)
            ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
    }

    /// The screen rect minis and ext-float messages are placed against (the
    /// macOS side of Windows msgTargetRect). Nil without a main window.
    ///
    /// The core answers which surface and cells (zonvie_core_msg_anchor), from
    /// the flush that sent the message; this only maps a surface to its window.
    private func msgTargetFrame(_ mode: ZonvieConfig.MsgPosition) -> NSRect? {
        guard let mainView = self.terminalView, let mainWindow = mainView.window else { return nil }
        if mode == .display {
            return (mainWindow.screen ?? NSScreen.main)?.visibleFrame ?? mainWindow.frame
        }
        var anchor = zonvie_msg_anchor()
        guard let core, zonvie_core_msg_anchor(core, &anchor) else {
            return gridContentScreenFrame(of: mainWindow)
        }
        let surface = mode == .window ? anchor.cursor_surface : anchor.anchor_surface
        let window = externalWindows[surface] ?? mainWindow
        let content = gridContentScreenFrame(of: window)
        guard mode == .grid, let renderer = mainView.renderer else { return content }

        // The anchor window's own scale: an external window lays out its
        // cells with it, as resizeExternalWindows does.
        let scale = window.backingScaleFactor
        let cellWPt = CGFloat(renderer.cellWidthPx) / scale, cellHPt = CGFloat(renderer.cellHeightPx) / scale
        // The anchor's cells are its surface's: an external window's are on
        // its lattice, the main surface's where it draws them.
        guard window === mainWindow else {
            return Self.cellScreenRect(
                content: content, row: anchor.start_row, col: anchor.start_col, rows: anchor.rows, cols: anchor.cols,
                cellWPt: cellWPt, cellHPt: cellHPt)
        }
        return mainSurfaceCellScreenRect(
            content: content, row: anchor.start_row, col: anchor.start_col, rows: anchor.rows, cols: anchor.cols,
            cellWPt: cellWPt, cellHPt: cellHPt, scale: scale)
    }

    private func showMessageWindow(kind: String, content: String, hlId: Int32) {
        guard let mainView = self.terminalView,
              let renderer = mainView.renderer else {
            ZonvieCore.appLog("[msg_window] no terminalView or renderer")
            return
        }

        let font = Self.textPanelFont(cellHeightPx: renderer.cellHeightPx,
                                      scale: mainView.window?.backingScaleFactor ?? 1.0)

        let fgColor = getColorForMessageKind(kind, hlId: hlId)
        let normalBg = self.getNormalBackgroundColor()
        let adjustedBg = normalBg.adjustedForCmdlineBackground()
        let borderColor: NSColor

        switch messageTone(kind) {
        case ZONVIE_MSG_TONE_ERROR:
            borderColor = NSColor(red: 1.0, green: 0.3, blue: 0.3, alpha: 1.0)
        case ZONVIE_MSG_TONE_WARN:
            borderColor = NSColor(red: 1.0, green: 0.8, blue: 0.3, alpha: 1.0)
        case ZONVIE_MSG_TONE_PROMPT:
            borderColor = NSColor(red: 0.3, green: 0.6, blue: 1.0, alpha: 1.0)
        default:
            borderColor = self.getSearchHighlightColor()
        }

        let padding: CGFloat = 12.0
        let targetFrame = getExtFloatTargetFrame()
        ZonvieCore.appLog("[ext-float] showMessageWindow: targetFrame=\(targetFrame) extFloatPos=\(ZonvieConfig.shared.messages.extFloatPos)")

        // Prompts never get here: the core pins them to the confirm view
        // (showPromptWindow) or answers return_prompt itself.
        showShortMessageWindow(
            content: content,
            font: font,
            fgColor: fgColor,
            bgColor: adjustedBg,
            borderColor: borderColor,
            padding: padding,
            targetFrame: targetFrame
        )
    }

    private func showShortMessageWindow(
        content: String,
        font: NSFont,
        fgColor: NSColor,
        bgColor: NSColor,
        borderColor: NSColor,
        padding: CGFloat,
        targetFrame: NSRect
    ) {
        let size = Self.measureTextPanel(content, font: font,
                                         maxWidth: min(targetFrame.width * 0.8, 600.0), padding: padding)
        let windowHeight = max(30, size.textHeight + (padding * 2) + 4)

        // Top-right of the target frame, by the core rule msg_show uses
        let frame = messageFloatFrame(size: NSSize(width: size.width, height: windowHeight), below: nil)

        let existing = messagePanel
        let panel = Self.showTextPanel(
            existing: existing, frame: frame, content: content, font: font,
            fg: fgColor, bg: bgColor, border: borderColor, borderWidth: 1.0, padding: padding)
        orderPanelFront(panel.window)
        messagePanel = panel
        ZonvieCore.appLog("[msg_window] \(existing == nil ? "created" : "updated"): '\(content.prefix(50))...'")
    }

    /// Hides and cleans up the ext-float window (both external window and split view)
    private func hideMessageWindow() {
        messageAutoHideWorkItem?.cancel()
        messageAutoHideWorkItem = nil

        if let window = self.extFloatWindow {
            window.orderOut(nil)
            ZonvieCore.appLog("[msg_window] hidden")
        }

        // Note: Do NOT hide split view on msg_clear.
        // Split view should remain visible until user manually closes it (Esc/q/Enter/Space).
        // This matches noice.nvim's long_message_to_split behavior.
    }

    /// Shows prompt window centered in app window (for the confirm view)
    private func showPromptWindow(content: String, hlId: Int32, isConfirm: Bool) {
        guard let mainView = self.terminalView,
              let renderer = mainView.renderer,
              let mainWindow = mainView.window else {
            ZonvieCore.appLog("[prompt_window] no terminalView, renderer, or mainWindow")
            return
        }

        let font = Self.textPanelFont(cellHeightPx: renderer.cellHeightPx, scale: mainWindow.backingScaleFactor)

        let fgColor = getColorForMessageKind("return_prompt", hlId: hlId)
        let normalBg = self.getNormalBackgroundColor()
        let adjustedBg = normalBg.adjustedForCmdlineBackground()
        let borderColor = NSColor(red: 0.3, green: 0.6, blue: 1.0, alpha: 1.0)

        let padding: CGFloat = 12.0
        let appFrame = mainWindow.frame

        let maxWidth: CGFloat = isConfirm ? min(appFrame.width - 40, 800.0) : min(appFrame.width * 0.8, 600.0)

        let size = Self.measureTextPanel(content, font: font, maxWidth: maxWidth, padding: padding)
        let windowWidth = size.width
        let windowHeight = isConfirm ?
            max(200, min(size.textHeight + (padding * 2) + 4, appFrame.height - 100)) :
            max(30, size.textHeight + (padding * 2) + 4)

        let frame = NSRect(
            x: appFrame.midX - windowWidth / 2,
            y: appFrame.midY - windowHeight / 2,
            width: windowWidth,
            height: windowHeight
        )

        let existing = promptPanel
        let panel = Self.showTextPanel(
            existing: existing, frame: frame, content: content, font: font,
            fg: fgColor, bg: adjustedBg, border: borderColor, borderWidth: 2.0, padding: padding)
        orderPanelFront(panel.window)
        promptPanel = panel
        ZonvieCore.appLog("[prompt_window] \(existing == nil ? "created" : "updated"): '\(content.prefix(50))...' frame=\(frame)")
    }

    /// Hides the prompt window
    private func hidePromptWindow() {
        if let window = self.promptWindow {
            window.orderOut(nil)
            ZonvieCore.appLog("[prompt_window] hidden")
        }
    }

    // MARK: - Clipboard callbacks

    /// Handle clipboard get request from Neovim via RPC.
    /// Called on background thread from Zig core.
    nonisolated private func onClipboardGet(
        register: UnsafePointer<CChar>?,
        outBuf: UnsafeMutablePointer<UInt8>,
        outLen: UnsafeMutablePointer<Int>,
        maxLen: Int
    ) -> Int32 {
        // NSPasteboard must be accessed from main thread. A timeout is a real
        // callback failure (normally only possible while the main thread is
        // stopping and joining the RPC thread), not an empty clipboard. 5s, as
        // Windows waits: the 250ms default made a paste empty behind any
        // main-thread stall (a live resize, a font rebuild).
        guard let pasteboardResult: String? = performMainThreadCallback(timeout: Self.blockingMainThreadTimeout, {
            NSPasteboard.general.string(forType: .string)
        }) else {
            outLen.pointee = 0
            return 0
        }

        guard let text = pasteboardResult else {
            outLen.pointee = 0
            return 1  // Success with empty content
        }

        // Report the full size and write only what fits: the core uses the
        // difference to detect truncation and retry with a large enough
        // buffer, so a clipboard bigger than its staging buffer arrives whole.
        // Clamping outLen here would hide the shortfall and, for multi-byte
        // UTF-8, hand back a sequence cut in the middle.
        let utf8Count = text.utf8.count
        let copyLen = min(utf8Count, maxLen)

        if copyLen > 0 {
            var bytes = Array(text.utf8)
            memcpy(outBuf, &bytes, copyLen)
        }

        outLen.pointee = utf8Count
        return 1
    }

    /// Handle clipboard set request from Neovim via RPC.
    /// Called on background thread from Zig core.
    nonisolated private func onClipboardSet(
        register: UnsafePointer<CChar>?,
        data: UnsafePointer<UInt8>,
        len: Int
    ) -> Int32 {
        // An empty register (len 0, `:let @+ = ''`) still replaces the
        // clipboard: reporting success while keeping the old contents let
        // "+p paste them back.
        let content = String(decoding: UnsafeBufferPointer(start: data, count: len), as: UTF8.self)

        // Keep the synchronous set semantics in normal operation, but fail
        // instead of deadlocking core shutdown if main cannot service it.
        guard performMainThreadCallback(timeout: Self.blockingMainThreadTimeout, {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            return pasteboard.setString(content, forType: .string)
        }) == true else { return 0 }

        return 1
    }

    /// Handle SSH authentication prompt from Zig core.
    /// Shows a password dialog and sends the password to stdin.
    /// Called on background thread from Zig core.
    nonisolated private func onSSHAuthPrompt(prompt: String) {
        ZonvieCore.appLog("[SSH] Password prompt received: \(prompt)")

        // Sent by and observed for this core only: every session registers the
        // same name, and one prompt used to show an alert in each, cancelling
        // (stop()) or writing the password into sessions that never asked.
        NotificationCenter.default.post(
            name: ZonvieCore.sshAuthNotification,
            object: self,
            userInfo: ["prompt": prompt]
        )

        ZonvieCore.appLog("[SSH] Returning from callback (notification posted)")
    }

    // MARK: - ext_tabline callbacks

    nonisolated private func onTablineUpdate(
        curtab: Int64,
        tabs: UnsafePointer<zonvie_tab_entry>?,
        tabCount: Int,
        curbuf: Int64,
        buffers: UnsafePointer<zonvie_buffer_entry>?,
        bufferCount: Int
    ) {
        var parsedTabs: [(handle: Int64, name: String, chunks: [TabChunk])] = []
        if let tabs {
            for i in 0..<tabCount {
                let tab = tabs[i]
                let name: String
                if let namePtr = tab.name, tab.name_len > 0 {
                    name = String(decoding: UnsafeBufferPointer(start: namePtr, count: Int(tab.name_len)), as: UTF8.self)
                } else {
                    name = ""
                }
                // Chunk pointers live only for this callback: copy them out here.
                var chunks: [TabChunk] = []
                if let chunkPtr = tab.chunks {
                    chunks.reserveCapacity(Int(tab.chunk_count))
                    for c in 0..<Int(tab.chunk_count) {
                        let ch = chunkPtr[c]
                        let text = ch.text.map {
                            String(decoding: UnsafeBufferPointer(start: $0, count: Int(ch.text_len)), as: UTF8.self)
                        } ?? ""
                        func color(_ rgb: UInt32, _ bit: UInt32) -> NSColor? {
                            guard ch.flags & bit != 0 else { return nil }
                            return NSColor(srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255.0,
                                           green: CGFloat((rgb >> 8) & 0xFF) / 255.0,
                                           blue: CGFloat(rgb & 0xFF) / 255.0, alpha: 1.0)
                        }
                        chunks.append(TabChunk(
                            text: text,
                            fg: color(ch.fg_rgb, UInt32(ZONVIE_TAB_CHUNK_HAS_FG)),
                            bg: color(ch.bg_rgb, UInt32(ZONVIE_TAB_CHUNK_HAS_BG)),
                            bold: ch.flags & UInt32(ZONVIE_TAB_CHUNK_BOLD) != 0,
                            italic: ch.flags & UInt32(ZONVIE_TAB_CHUNK_ITALIC) != 0,
                            underline: ch.flags & UInt32(ZONVIE_TAB_CHUNK_UNDERLINE) != 0,
                            strikethrough: ch.flags & UInt32(ZONVIE_TAB_CHUNK_STRIKETHROUGH) != 0))
                    }
                }
                parsedTabs.append((handle: tab.tab_handle, name: name, chunks: chunks))
            }
        }

        ZonvieCore.appLog("[Tabline] update: curtab=\(curtab) tabs=\(parsedTabs.count)")

        // Dispatch to main thread via NotificationCenter.
        // Pass data as notification.object (reference type) to avoid Obj-C
        // bridging issues with named tuples in NSDictionary-backed userInfo.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.agentTabNames = Dictionary(parsedTabs.map { ($0.handle, $0.name) }, uniquingKeysWith: { a, _ in a })
            // Sent by this core, so each session's views observe only their own.
            NotificationCenter.default.post(
                name: ZonvieCore.tablineUpdateNotification,
                object: self,
                userInfo: [ZonvieCore.notificationInfoKey: TablineUpdateInfo(tabs: parsedTabs, currentTab: curtab)]
            )
        }
    }

    nonisolated private func onTablineHide() {
        ZonvieCore.appLog("[Tabline] hide")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            NotificationCenter.default.post(
                name: ZonvieCore.tablineHideNotification,
                object: self
            )
        }
    }

    // Fired on the core RPC thread when a tab's AI-agent state changes.
    // Main-thread-only: last-known name per tab handle, used for the
    // notification summary fallback (refreshed from onTablineUpdate).
    private var agentTabNames: [Int64: String] = [:]

    nonisolated private func onAgentStatus(tabHandle: Int64, state: UInt8, title: String) {
        // Low 7 bits = indicator state; bit 7 = "the reporter detected a
        // completion edge, fire the OS notification now". Edge detection
        // happens in the Lua reporter (per terminal buffer, which keeps its
        // identity while hidden) rather than here (per tab, which does not) --
        // see the on_agent_status doc comment in zonvie_core.h.
        let base = state & 0x7F
        let notifyFlag = (state & 0x80) != 0
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            // Completion = work just finished -> always notify. Window-level
            // focus suppression doesn't fit this app: the agent runs inside
            // zonvie's own :terminal, so the app is effectively always frontmost
            // and suppression would silence every notification. Include the tab
            // name to identify which agent finished.
            // base==1 (idle/done) means the agent finished; base==4 (waiting)
            // means it paused for a decision/input. done-vs-error can't be told
            // apart from an interactive terminal, so both land here as "finished".
            if ZonvieConfig.shared.tabline.agentNotification, notifyFlag {
                let summary: String
                if !title.isEmpty {
                    summary = title
                } else {
                    let raw = self.agentTabNames[tabHandle] ?? ""
                    summary = raw.isEmpty ? "" : (raw as NSString).lastPathComponent
                }
                let body: String
                if base == 4 {
                    body = summary.isEmpty ? "AI agent needs input" : "Needs input: \(summary)"
                } else if summary.hasPrefix("Failed: ") {
                    body = summary
                } else {
                    body = summary.isEmpty ? "AI agent finished" : "Finished: \(summary)"
                }
                self.showOSNotification(title: "Zonvie", body: body)
            }

            // Indicator rendering is driven by this notification; skip it (no icon)
            // when the indicator is disabled. The completion notification above
            // is independent of this gate. State 4 (waiting) renders a distinct
            // pause glyph in the views.
            if ZonvieConfig.shared.tabline.agentIndicator {
                NotificationCenter.default.post(
                    name: ZonvieCore.agentStatusNotification,
                    object: self,
                    userInfo: [ZonvieCore.notificationInfoKey: ZonvieCore.AgentStatusInfo(tabHandle: tabHandle, state: base)]
                )
            }
        }
    }

    // MARK: - Grid scroll callback

    nonisolated private func onGridScroll(gridId: Int64, rowsDelta: Int) {
        // Queue the distance the content moved for this grid (thread-safe).
        // The offset is reconciled against it in processPendingScrollClears(),
        // called from GridSurfaceRenderer.onPreDraw before each frame is
        // rendered, so the reduction and the vertices that moved the rows reach
        // the glass together instead of a frame apart.
        ZonvieCore.appLog("[on_grid_scroll] gridId=\(gridId) rowsDelta=\(rowsDelta)")
        // A grid the main surface draws has its retained row captured and its
        // distance released by that surface's bracket, so the scroll joins it.
        switch resolveGridRoute(gridId: gridId) {
        case .externalRoot, .externalLayer, .deferred, .unplaced: break
        case .mainRoot, .mainLayer: _ = beginMainFlushIfNeeded()
        }
        scrollModel.clearScrollOffsetForGrid(gridId, rowsDelta: rowsDelta)
    }

    // MARK: - IME Off

    /// Switch IME to ASCII-capable input source (turn off Japanese input, etc.)
    static func setIMEOff() {
        let filter: [String: Any] = [
            kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
            kTISPropertyInputSourceIsASCIICapable as String: true
        ]

        guard let listUnmanaged = TISCreateInputSourceList(filter as CFDictionary, false) else {
            ZonvieCore.appLog("[IME] Failed to create input source list")
            return
        }
        let list = listUnmanaged.takeRetainedValue()

        guard CFArrayGetCount(list) > 0 else {
            ZonvieCore.appLog("[IME] No ASCII-capable input source found")
            return
        }

        guard let src = CFArrayGetValueAtIndex(list, 0) else {
            ZonvieCore.appLog("[IME] Failed to get input source")
            return
        }

        let inputSource = Unmanaged<TISInputSource>.fromOpaque(src).takeUnretainedValue()
        let result = TISSelectInputSource(inputSource)
        if result == noErr {
            ZonvieCore.appLog("[IME] Switched to ASCII input source")
        } else {
            ZonvieCore.appLog("[IME] Failed to select input source, error=\(result)")
        }
    }

    // MARK: - Focus

    /// Notify Neovim of window focus change (triggers FocusGained/FocusLost autocmds).
    func setFocus(_ gained: Bool) {
        guard let core else { return }
        zonvie_core_set_focus(core, gained)
    }

    /// Container for tabline update data passed via NSNotification.object.
    /// Uses a reference type to avoid Obj-C bridging issues with named tuples in userInfo.
    final class TablineUpdateInfo {
        let tabs: [(handle: Int64, name: String, chunks: [TabChunk])]
        let currentTab: Int64
        init(tabs: [(handle: Int64, name: String, chunks: [TabChunk])], currentTab: Int64) {
            self.tabs = tabs
            self.currentTab = currentTab
        }
    }

    /// Container for an AI-agent status update passed via NSNotification.object.
    final class AgentStatusInfo {
        let tabHandle: Int64
        let state: UInt8  // 0=none, 1=idle, 2=working/claude, 3=working/braille
        init(tabHandle: Int64, state: UInt8) {
            self.tabHandle = tabHandle
            self.state = state
        }
    }

    static let agentStatusNotification = NSNotification.Name("ZonvieAgentStatus")
    /// userInfo key carrying the tabline / agent-status payload. The
    /// notification's object is the posting core, never the payload.
    static let notificationInfoKey = "info"

    static let tablineUpdateNotification = NSNotification.Name("ZonvieTablineUpdate")

    static let tablineHideNotification = NSNotification.Name("ZonvieTablineHide")

    static let sshAuthNotification = NSNotification.Name("ZonvieSSHAuthPrompt")

    private var sshNotificationObserver: Any?

    func setupSSHNotificationObserver() {
        sshNotificationObserver = NotificationCenter.default.addObserver(
            forName: ZonvieCore.sshAuthNotification,
            object: self,
            queue: .main
        ) { [weak self] notification in
            ZonvieCore.appLog("[SSH] Notification received on main thread")
            let prompt = notification.userInfo?["prompt"] as? String ?? "SSH Password:"
            self?.showSSHPasswordDialog(prompt: prompt)
        }
        ZonvieCore.appLog("[SSH] Notification observer setup complete")
    }

    private var messageFloatFollowObservers: [Any] = []
    private var messageFloatRepositionScheduled = false

    /// The message floats and minis are placed against the main window or the
    /// external window the cursor is in, so they follow those windows when
    /// they move or resize, as Windows does from WM_MOVE/WM_SIZE.
    private func setupMessageFloatFollowObservers() {
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            let observer = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                guard let self, let window = notification.object as? NSWindow,
                      self.isMessageFloatAnchorWindow(window),
                      !self.messageFloatRepositionScheduled else { return }
                // Coalesce a drag's burst of events into one placement.
                self.messageFloatRepositionScheduled = true
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.messageFloatRepositionScheduled = false
                    self.repositionMessageFloats()
                }
            }
            messageFloatFollowObservers.append(observer)
        }
    }

    /// The main window or an ext_windows grid window; never a message,
    /// cmdline or popupmenu window, which this placement moves itself.
    private func isMessageFloatAnchorWindow(_ window: NSWindow) -> Bool {
        if window === terminalView?.window { return true }
        guard let gridId = externalWindows.first(where: { $0.value === window })?.key else { return false }
        return classifyExternalGridKind(gridId) == .normal
    }

    /// Re-place msg_history, the msg_show below it, the ext-float toast and
    /// the minis against their current target (Windows updateExtFloatPositions
    /// plus updateMiniWindows).
    private func repositionMessageFloats() {
        var historyFrame: NSRect? = nil
        if let history = externalWindows[ZonvieCore.msgHistoryGridId], history.isVisible {
            history.setFrame(messageFloatFrame(size: history.frame.size, below: nil), display: false)
            historyFrame = history.frame
        }
        if let msgShow = externalWindows[ZonvieCore.messageGridId], msgShow.isVisible, zonvie_msg_show_chrome_follows_anchor(&msgShowChrome) {
            msgShow.setFrame(messageFloatFrame(size: msgShow.frame.size, below: historyFrame), display: false)
        }
        if let toast = extFloatWindow, toast.isVisible {
            toast.setFrame(messageFloatFrame(size: toast.frame.size, below: nil), display: false)
        }
        updateMiniPositions()
    }

    private func showSSHPasswordDialog(prompt: String) {
        ZonvieCore.appLog("[SSH] showSSHPasswordDialog called")

        NSApp.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.messageText = "SSH Authentication"
        alert.informativeText = prompt
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")

        let passwordField = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        passwordField.placeholderString = "Password"
        alert.accessoryView = passwordField
        alert.window.initialFirstResponder = passwordField

        ZonvieCore.appLog("[SSH] Showing alert...")
        let response = alert.runModal()
        ZonvieCore.appLog("[SSH] Alert response: \(response)")

        if response == .alertFirstButtonReturn {
            let password = passwordField.stringValue + "\n"
            ZonvieCore.appLog("[SSH] Password entered, sending to stdin...")

            if let data = password.data(using: .utf8), let core = self.core {
                data.withUnsafeBytes { raw in
                    guard let base = raw.bindMemory(to: UInt8.self).baseAddress else {
                        ZonvieCore.appLog("[SSH] Failed to get password data base address")
                        return
                    }
                    zonvie_core_send_stdin_data(core, base, Int32(data.count))
                }
            }
        } else {
            ZonvieCore.appLog("[SSH] Password dialog cancelled")
            endSession()
        }
    }
}

// MARK: - NSColor HSV Extension

extension NSColor {
    /// Adjusts brightness for cmdline background visibility.
    /// Dark colors become lighter, light colors become darker.
    func adjustedForCmdlineBackground() -> NSColor {
        guard let rgb = self.usingColorSpace(.sRGB) else { return self }
        var out: (Float, Float, Float) = (0, 0, 0)
        withUnsafeMutablePointer(to: &out) {
            $0.withMemoryRebound(to: Float.self, capacity: 3) {
                zonvie_core_panel_bg(Float(rgb.redComponent), Float(rgb.greenComponent), Float(rgb.blueComponent), $0)
            }
        }
        return NSColor(srgbRed: CGFloat(out.0), green: CGFloat(out.1), blue: CGFloat(out.2), alpha: rgb.alphaComponent)
    }
}

// MARK: - Font Picker (`:set guifont=*`)

/// Drives the shared NSFontPanel and writes the chosen font back to nvim's
/// `guifont`. NSObject so it can be the NSFontManager target/action receiver.
private final class FontPickerController: NSObject {
    weak var core: ZonvieCore?
    private var currentFont: NSFont

    init(core: ZonvieCore) {
        self.core = core
        self.currentFont = NSFont.userFixedPitchFont(ofSize: 14) ?? NSFont.systemFont(ofSize: 14)
        super.init()
    }

    func show(currentFont: NSFont) {
        self.currentFont = currentFont
        let fm = NSFontManager.shared
        fm.target = self
        fm.setSelectedFont(currentFont, isMultiple: false)
        // Bring the app forward so the panel becomes visible even if focus was
        // elsewhere when nvim broadcast the picker request.
        NSApp.activate(ignoringOtherApps: true)
        let panel = fm.fontPanel(true)
        // The main window may be in native fullscreen (its own Space); without
        // .fullScreenAuxiliary the panel opens on a different Space and looks
        // like nothing happened. This lets it float over the fullscreen window.
        panel?.collectionBehavior.insert(.fullScreenAuxiliary)
        // macOS restores windows that were open at quit. The shared font panel
        // would otherwise reappear at the next launch with no `:set guifont=*`
        // trigger (looks like the dialog opens on its own). Opt it out.
        panel?.isRestorable = false
        panel?.makeKeyAndOrderFront(nil)
    }

    /// NSFontManager action: fires as the user changes the selection in the
    /// panel (family, typeface/style, or size), applying it live. Uses the
    /// PostScript font name so weight/style changes (e.g. Regular -> Bold) are
    /// captured — familyName alone would drop them and nothing would change.
    @objc func changeFont(_ sender: NSFontManager?) {
        let fm = sender ?? NSFontManager.shared
        let font = fm.convert(currentFont)
        currentFont = font
        let size = Int(font.pointSize.rounded())
        core?.setGuifontFromPicker(name: font.fontName, pointSize: size)
    }
}

// MARK: - Notification Delegate for foreground display

/// Delegate to allow notifications to be shown when app is in foreground
private class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
}
