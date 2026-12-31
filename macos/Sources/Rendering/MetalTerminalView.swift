import Cocoa
import CoreVideo
import MetalKit

/// A view that can hold a key for repeat synthesis: this one, or an external
/// window's grid view. The synthesizer needs nothing from it but its window
/// and its IME state.
typealias KeyRepeatOwner = NSView & NSTextInputClient

/// Neovim's name for an AppKit "other" mouse button, or nil for one it has no
/// name for.
///
/// Both surfaces carried the same switch. It answers a question about the
/// Neovim protocol, not about either view, so it belongs to neither.
func surfaceOtherMouseButtonName(_ buttonNumber: Int) -> String? {
    switch buttonNumber {
    case 2: return "middle"
    case 3: return "x1"
    case 4: return "x2"
    default: return nil
    }
}

/// Neovim's modifier prefix for a mouse event ("S", "C", "A", "D").
func neovimModifierString(_ flags: NSEvent.ModifierFlags) -> String {
    var mods: UInt32 = 0
    if flags.contains(.shift) { mods |= UInt32(ZONVIE_MOD_SHIFT) }
    if flags.contains(.control) { mods |= UInt32(ZONVIE_MOD_CTRL) }
    if flags.contains(.option) { mods |= UInt32(ZONVIE_MOD_ALT) }
    if flags.contains(.command) { mods |= UInt32(ZONVIE_MOD_SUPER) }
    var buf = [CChar](repeating: 0, count: 5)
    _ = zonvie_core_mouse_modifiers(mods, &buf)
    return String(cString: buf)
}

/// The surface's scroller. A view at alpha 0 still takes hits, so outside
/// "always" mode it declines them while not drawn: a press or a
/// 'mousemoveevent' move over a hidden (or not yet faded-in) bar reaches the
/// grid. A knob drag runs in NSScroller's own tracking loop and is unaffected.
///
/// The knob is a layer holding AppKit's own drawing of it. For as long as an
/// NSScroller's value keeps changing, AppKit holds key events until the next
/// refresh; moving a layer does not. The scroller's value is brought up to
/// date when something reads it: a press.
final class SurfaceScroller: NSScroller {
    private let knob = CALayer()
    /// Where the knob is shown, while the scroller's own value is behind it.
    private var unapplied: (position: Double, proportion: CGFloat)?
    /// The length NSScroller gives its shortest knob.
    private static let shortestKnobPt: CGFloat = 20

    /// Show this scroller for `metrics`, or hide it when nothing scrolls.
    ///
    /// `alwaysVisible` is the config's "always" mode, which keeps the scroller
    /// on screen instead of hiding it. With nothing to scroll it is disabled,
    /// which draws the track and no knob, as a native scroll view's does.
    func show(_ metrics: zonvie_scrollbar_metrics, alwaysVisible: Bool) {
        let scrolls = metrics.is_scrollable != 0
        knob.isHidden = !scrolls
        guard scrolls else {
            unapplied = nil
            isHidden = !alwaysVisible
            if alwaysVisible {
                isEnabled = false
                doubleValue = 0
                knobProportion = 1.0
            }
            return
        }
        if isHidden { isHidden = false }
        if !isEnabled { isEnabled = true }
        unapplied = (metrics.scroll_position, CGFloat(metrics.knob_proportion))
        placeKnob()
    }

    /// Give the scroller itself the value its knob shows.
    func applyShownValue() {
        guard let shown = unapplied else { return }
        unapplied = nil
        doubleValue = shown.position
        knobProportion = shown.proportion
    }

    override func mouseDown(with event: NSEvent) {
        applyShownValue()
        super.mouseDown(with: event)
    }

    override func accessibilityValue() -> Any? {
        unapplied.map { NSNumber(value: $0.position) } ?? super.accessibilityValue()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        placeKnob()
    }

    /// Whether the knob travels left to right: the bar under the grid.
    /// NSScroller takes its own direction from the shape of its frame, so a
    /// horizontal one is made wider than high (init(horizontal:)).
    let isHorizontal: Bool

    init(horizontal: Bool) {
        isHorizontal = horizontal
        let thickness = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        super.init(frame: horizontal
            ? NSRect(x: 0, y: 0, width: 4 * thickness, height: thickness)
            : NSRect(x: 0, y: 0, width: thickness, height: 4 * thickness))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// The knob's place along a slot `slotLength` long, in points from the
    /// slot's start: NSScroller's own rule for a value it does not have yet.
    /// Pure. Post: 0 <= start, start + length <= slotLength.
    static func knobSpan(slotLength: CGFloat, position: Double, proportion: CGFloat) -> (start: CGFloat, length: CGFloat) {
        let length = min(slotLength, max(shortestKnobPt, (slotLength * proportion * 2).rounded(.down) / 2))
        return (((slotLength - length) * CGFloat(position)).rounded(), length)
    }

    /// `rect(for: .knob)` for a value the scroller does not have yet.
    private func knobRect(position: Double, proportion: CGFloat) -> NSRect {
        let slot = rect(for: .knobSlot)
        if isHorizontal {
            let span = Self.knobSpan(slotLength: slot.width, position: position, proportion: proportion)
            return NSRect(x: slot.minX + span.start, y: slot.minY, width: span.length, height: slot.height)
        }
        let span = Self.knobSpan(slotLength: slot.height, position: position, proportion: proportion)
        return NSRect(x: slot.minX, y: slot.minY + span.start, width: slot.width, height: span.length)
    }

    private func placeKnob() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        knob.frame = unapplied.map { knobRect(position: $0.position, proportion: $0.proportion) } ?? rect(for: .knob)
        CATransaction.commit()
    }

    /// Draws the knob's two ends into the layer, which stretches between them.
    /// Runs when AppKit redraws the scroller, not when the knob moves.
    override func drawKnob() {
        let native = rect(for: .knob)
        let scale = window?.backingScaleFactor ?? surfaceFallbackBackingScale
        let end = Self.shortestKnobPt / 2
        // The image holds the knob's two ends side by side along its travel.
        let across = isHorizontal ? native.height : native.width
        let along = isHorizontal ? native.width : native.height
        let imageSize = isHorizontal ? CGSize(width: 2 * end, height: across) : CGSize(width: across, height: 2 * end)
        guard let layer, across > 0, along >= 2 * end,
              let space = window?.colorSpace?.cgColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGContext(
                  data: nil, width: Int(imageSize.width * scale), height: Int(imageSize.height * scale),
                  bitsPerComponent: 8, bytesPerRow: 0, space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return }
        image.translateBy(x: 0, y: imageSize.height * scale)
        image.scaleBy(x: scale, y: -scale)
        let current = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: image, flipped: true)
        let nativeStart = isHorizontal ? native.minX : native.minY
        for (start, nativeEnd) in [(0, nativeStart), (end, nativeStart + along - end)] {
            image.saveGState()
            if isHorizontal {
                image.clip(to: CGRect(x: start, y: 0, width: end, height: across))
                image.translateBy(x: start - nativeEnd, y: -native.minY)
            } else {
                image.clip(to: CGRect(x: 0, y: start, width: across, height: end))
                image.translateBy(x: -native.minX, y: start - nativeEnd)
            }
            super.drawKnob()
            image.restoreGState()
        }
        NSGraphicsContext.current = current
        if knob.superlayer == nil { layer.addSublayer(knob) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        knob.contents = image.makeImage()
        knob.contentsScale = scale
        knob.contentsCenter = isHorizontal
            ? CGRect(x: 0.5, y: 0, width: 0, height: 1)
            : CGRect(x: 0, y: 0.5, width: 1, height: 0)
        CATransaction.commit()
        placeKnob()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if !ZonvieConfig.shared.scrollbar.isAlways, !isOnScreen { return nil }
        return super.hitTest(point)
    }

    /// Whether a frame showing the bar has reached the screen. The
    /// presentation opacity is computed in-process from the moment the fade
    /// was committed, so it is above zero before the window server has shown
    /// any frame of it; the first such frame lands one refresh after the
    /// commit. An uncommitted fade has no begin time yet: nothing is shown.
    private var isOnScreen: Bool {
        guard let layer else { return alphaValue > 0.001 }
        let presented = layer.presentation()?.opacity ?? Float(alphaValue)
        if presented <= 0.001 { return false }
        guard let fade = layer.animation(forKey: "opacity") else { return true }
        // A fade that starts from a visible bar (a fade-out, or a fade-in that
        // reverses one) finds it on screen already.
        if let from = (fade as? CABasicAnimation)?.fromValue as? NSNumber, from.floatValue > 0.001 { return true }
        if fade.beginTime <= 0 { return false }
        let refresh = window?.screen?.minimumRefreshInterval ?? (1.0 / 60.0)
        return layer.convertTime(CACurrentMediaTime(), from: nil) >= fade.beginTime + refresh
    }
}

/// One surface's scrollbar: which grid its knob shows, when the knob moves,
/// shows and hides, and what a click or drag on it asks the core for.
///
/// The main window and every external window carried a copy of this, about
/// 150 lines each, and they had drifted: the external one had no retry for a
/// busy core lock (so its knob stayed stale after the last flush of a scroll
/// burst), no first-show, no estimated knob after a page click, ignored the
/// knob slot's part on one side and not the other, and showed only in "scroll"
/// mode. Hover tracking is GridInputView's, one rule for both.
///
/// A knob drag is throttled to one scroll per interval with a trailing send
/// for the last position. The main window used to flush that last position
/// from its own mouseUp, which the scroller's tracking loop consumes, so the
/// final position of a quick drag could be sent on the next unrelated click.
final class SurfaceScrollbarController {
    private weak var scroller: SurfaceScroller?
    private let surfaceId: Int64
    private let core: () -> ZonvieCore?

    private var hideTimer: Timer?
    /// When the "scroll" mode delay expires; extended by every show().
    private var hideDeadline: CFTimeInterval = 0
    /// Whether the bar is faded in, so show() animates only on the edge.
    private var shown = false
    private var lastViewportTopline: Int64 = -1
    private var lastViewportLineCount: Int64 = -1
    private var lastViewportBotline: Int64 = -1
    /// The grid the knob is showing, kept across a busy lock.
    private var lastGrid: Int64
    /// Last grid `[scrollbar]` named, so the line is a transition.
    private var lastGridLogged: Int64 = 0
    private var retryScheduled = false
    /// When the horizontal bar reads its view once more, with no flush to
    /// prompt it: pushed back by every update that is not that re-read.
    private var settledRereadDeadline: CFTimeInterval = 0
    private var settledRereadScheduled = false
    private static let dragThrottleInterval: TimeInterval = 0.016
    private var lastDragSendTime: CFAbsoluteTime = 0
    /// The scroll a throttled drag still owes, for the grid it is given.
    private var pendingDrag: ((ZonvieCore, Int64) -> Void)?
    private var trailingDragScheduled = false
    /// The sideways view the horizontal bar's knob shows; nil before the
    /// first update.
    private var lastHorizontalView: ZonvieCore.HorizontalViewInfo?

    /// `surfaceId` is 1 for the main window, an external window's root grid
    /// id for its own. The scroller's direction is the bar's: a horizontal
    /// one shows and scrolls the window's sideways view.
    init(scroller: SurfaceScroller, surfaceId: Int64, core: @escaping () -> ZonvieCore?) {
        self.scroller = scroller
        self.horizontal = scroller.isHorizontal
        self.surfaceId = surfaceId
        self.lastGrid = surfaceId
        self.core = core
    }

    private let horizontal: Bool

    /// One-shot retry after a busy grid lock: the value shown is the
    /// one-flush-stale cache, and the final flush of a scroll burst has no
    /// later flush to heal it (windows/ui/scrollbar.zig's
    /// TIMER_SCROLLBAR_RETRY, 16 ms).
    private func retryUpdate(ifBusy lockBusy: Bool) {
        guard lockBusy, !retryScheduled else { return }
        retryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
            self?.retryScheduled = false
            self?.update()
        }
    }

    /// The longest shown line is reported only once a scroll has stopped
    /// (ZONVIE_HSCROLL_SETTLE_MS), and no flush follows that report: read
    /// the view again ZONVIE_HSCROLL_REREAD_MS after the last update. One
    /// pending block at a time; a later deadline re-arms it when it fires.
    private func scheduleSettledReread() {
        settledRereadDeadline = CACurrentMediaTime() + Double(ZONVIE_HSCROLL_REREAD_MS) / 1000
        armSettledReread()
    }

    private func armSettledReread() {
        guard !settledRereadScheduled else { return }
        settledRereadScheduled = true
        let wait = max(0, settledRereadDeadline - CACurrentMediaTime())
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            self.settledRereadScheduled = false
            if CACurrentMediaTime() < self.settledRereadDeadline { return self.armSettledReread() }
            self.update(settledReread: true)
        }
    }

    /// update() for the horizontal bar: the knob follows `grid`'s sideways
    /// view, once per change. A grid with none (no window, 'wrap', not
    /// reported yet) scrolls nothing.
    private func updateHorizontal(core: ZonvieCore, grid: Int64) {
        let config = ZonvieConfig.shared.scrollbar
        var lockBusy = false
        let reported = core.getHorizontalViewNonBlocking(gridId: grid, lockBusy: &lockBusy)
        retryUpdate(ifBusy: lockBusy)
        let view = reported ?? ZonvieCore.HorizontalViewInfo(leftcol: 0, textCols: 0, contentCols: 0)
        if view == lastHorizontalView { return }
        if ZonvieCore.appLogEnabled {
            ZonvieCore.appLog("[hscrollbar] surface=\(surfaceId) grid=\(grid) leftcol=\(view.leftcol) textCols=\(view.textCols) contentCols=\(view.contentCols)")
        }
        // "scroll" mode shows the bar for a sideways scroll. The view also
        // changes with the longest shown line, which every vertical scroll
        // of a 'nowrap' buffer moves: that moves the knob without showing it.
        let scrolled = lastHorizontalView.map { $0.leftcol != view.leftcol } ?? true
        lastHorizontalView = view
        scroller?.show(view.scrollbarMetrics, alwaysVisible: config.isAlways)
        if (config.isScroll && scrolled) || config.isAlways {
            show()
        }
    }

    /// scrollerDidScroll for the horizontal bar.
    private func horizontalScrollerDidScroll(_ sender: NSScroller, core: ZonvieCore) {
        let target = interactionGrid
        guard let view = lastHorizontalView else { return }
        switch sender.hitPart {
        case .decrementPage, .incrementPage:
            let leftcol = view.pageLeftcol(forward: sender.hitPart == .incrementPage)
            core.scrollToLeftcol(gridId: target, leftcol)
            // The knob moves to where update() will put it; a press held on
            // the track pages until the knob reaches it.
            var estimate = view
            estimate.leftcol = leftcol
            lastHorizontalView = estimate
            scroller?.show(estimate.scrollbarMetrics, alwaysVisible: ZonvieConfig.shared.scrollbar.isAlways)
            scroller?.applyShownValue()
        case .knob, .knobSlot:
            let leftcol = view.dragLeftcol(ratio: sender.doubleValue)
            sendDrag(target: target) { core, grid in core.scrollToLeftcol(gridId: grid, leftcol) }
        default:
            break
        }
        show()
    }

    func invalidate() {
        hideTimer?.invalidate()
        hideTimer = nil
    }

    /// The grid this surface's scrollbar ACTS on, which has to be the one it
    /// shows — a float an external window hosts included.
    private var interactionGrid: Int64 {
        let g = core()?.scrollbarGridNonBlocking(surfaceId: surfaceId) ?? lastGrid
        // Rare — a page or a drag, not a frame — and the only trace of which
        // window a scrollbar acts on.
        ZonvieCore.appLog("[scrollbar_action] surface=\(surfaceId) grid=\(g)")
        return g
    }

    /// Move the knob to the viewport of the grid this surface shows, once per
    /// change. Called after each flush or drawn frame, and once more by the
    /// horizontal bar's own re-read (`settledReread`).
    func update(settledReread: Bool = false) {
        let config = ZonvieConfig.shared.scrollbar
        guard config.enabled, let core = core() else { return }
        // On a busy lock keep the grid the knob is already showing, so the
        // stale-viewport retry below still runs — returning here would skip it.
        let grid = core.scrollbarGridNonBlocking(surfaceId: surfaceId) ?? lastGrid
        lastGrid = grid
        if horizontal {
            if !settledReread { scheduleSettledReread() }
            return updateHorizontal(core: core, grid: grid)
        }
        var lockBusy = false
        let viewportOrStale = core.getViewportNonBlocking(gridId: grid, lockBusy: &lockBusy)
        retryUpdate(ifBusy: lockBusy)
        guard let viewport = viewportOrStale else { return }

        let changed = viewport.topline != lastViewportTopline ||
                      viewport.lineCount != lastViewportLineCount ||
                      viewport.botline != lastViewportBotline ||
                      lastViewportTopline == -1
        // A page click's estimated knob stands until this reports a change:
        // an unchanged viewport moves nothing.
        if !changed { return }
        // One line per change, not per flush: which grid a knob follows has
        // no other trace.
        if ZonvieCore.appLogEnabled, grid != lastGridLogged || viewport.topline != lastViewportTopline {
            lastGridLogged = grid
            ZonvieCore.appLog("[scrollbar] surface=\(surfaceId) grid=\(grid) topline=\(viewport.topline) lineCount=\(viewport.lineCount)")
        }
        lastViewportTopline = viewport.topline
        lastViewportLineCount = viewport.lineCount
        lastViewportBotline = viewport.botline
        scroller?.show(viewport.scrollbarMetrics, alwaysVisible: config.isAlways)
        if config.isScroll || config.isAlways {
            show()
        }
    }

    func show() {
        let config = ZonvieConfig.shared.scrollbar
        guard config.enabled, let scroller else { return }
        // A scroll calls this every frame, so a visible bar only moves its
        // deadline instead of re-running the fade-in and replacing the timer.
        if !shown {
            shown = true
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                scroller.animator().alphaValue = CGFloat(config.opacity)
            }
        }
        // Auto-hide after the delay, only in "scroll" mode.
        if config.isScroll && !config.isAlways {
            hideDeadline = CACurrentMediaTime() + config.delay
            if hideTimer == nil { scheduleHide(after: config.delay) }
        }
    }

    private func scheduleHide(after delay: TimeInterval) {
        hideTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.hideTimer = nil
            let remaining = self.hideDeadline - CACurrentMediaTime()
            if remaining > 0 {
                self.scheduleHide(after: remaining)
            } else {
                self.hide()
            }
        }
    }

    func hide() {
        let config = ZonvieConfig.shared.scrollbar
        if config.isAlways { return }
        guard let scroller else { return }
        shown = false
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.3
            scroller.animator().alphaValue = 0.0
        }
    }

    /// The scroller's action: a page click or a knob drag.
    func scrollerDidScroll(_ sender: NSScroller) {
        guard let core = core() else { return }
        if horizontal { return horizontalScrollerDidScroll(sender, core: core) }
        // Read and act on the same grid: the one the knob shows. Viewport may
        // be nil before Neovim reports one; paging does not need it.
        let target = interactionGrid
        let viewport = core.getViewportNonBlocking(gridId: target)

        switch sender.hitPart {
        case .decrementPage, .incrementPage:
            let forward = sender.hitPart == .incrementPage
            // Neovim's own page step (<C-f>/<C-b>), one RPC.
            core.pageScroll(gridId: target, forward: forward)
            // Move the knob to an estimate now; update() leaves it until the
            // viewport actually moves.
            // The topline is 0-based and the knob position is the core's
            // (scrollbar_metrics), so the estimate lands where update() will.
            if var estimate = viewport {
                let visible = estimate.botline - estimate.topline
                let step = max(1, visible - 2)
                let top = estimate.topline + (forward ? step : -step)
                estimate.topline = max(0, min(estimate.lineCount - visible, top))
                estimate.botline = estimate.topline + visible
                scroller?.show(estimate.scrollbarMetrics, alwaysVisible: ZonvieConfig.shared.scrollbar.isAlways)
                // A press held on the track pages until the knob reaches it.
                scroller?.applyShownValue()
            }

        case .knob, .knobSlot:
            guard let viewport else { break }
            // The core's rule, shared with Windows: the lower half of the
            // travel aligns to the bottom, the only way to reach the last line.
            let drag = viewport.dragTarget(ratio: sender.doubleValue)
            sendDrag(target: target) { core, grid in
                core.scrollToLine(gridId: grid, drag.line, useBottom: drag.use_bottom != 0)
            }

        default:
            break
        }
        // Keep the scrollbar visible while interacting.
        show()
    }

    /// Send a drag's scroll for grid `target` now, or, inside the throttle
    /// interval, keep it as the one sent when the interval ends.
    private func sendDrag(target: Int64, _ scroll: @escaping (ZonvieCore, Int64) -> Void) {
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastDragSendTime >= Self.dragThrottleInterval {
            if let core = core() { scroll(core, target) }
            lastDragSendTime = now
            pendingDrag = nil
            return
        }
        pendingDrag = scroll
        guard !trailingDragScheduled else { return }
        trailingDragScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.dragThrottleInterval) { [weak self] in
            guard let self else { return }
            self.trailingDragScheduled = false
            guard let pending = self.pendingDrag else { return }
            self.pendingDrag = nil
            self.lastDragSendTime = CFAbsoluteTimeGetCurrent()
            if let core = self.core() { pending(core, self.interactionGrid) }
        }
    }
}

final class MetalTerminalView: GridInputView {
    override func gridInsetsDidChange() {
        applyGridInsets()
        maybeResizeCoreGrid()
        requestRedraw()
    }

    private func applyGridInsets() {
        let leftPx = (gridInsetsPt.left * backingScale).rounded()
        let rightPx = (gridInsetsPt.right * backingScale).rounded()
        let topPx = (gridInsetsPt.top * backingScale).rounded()
        let bottomPx = (gridInsetsPt.bottom * backingScale).rounded()
        renderer.setGridInsets(leftPx: leftPx, rightPx: rightPx, topPx: topPx, bottomPx: bottomPx)
        // The grid's place in the view, in the field form the GUI driver parses.
        ZonvieCore.appLog("[grid_insets] left=\(leftPx) top=\(topPx) right=\(rightPx) bottom=\(bottomPx)")
        let island = islandInsetsPt.map { i in
            GridSurfaceRenderer.Island(
                leftPx: (i.left * backingScale).rounded(), rightPx: (i.right * backingScale).rounded(),
                topPx: (i.top * backingScale).rounded(), bottomPx: (i.bottom * backingScale).rounded(),
                radiusPx: (EditorCardLayout.radiusPt * backingScale).rounded())
        }
        renderer.setIsland(island)
        syncSplitIslands()
    }

    /// Split islands (ViewController.setGridArea): every split window gets
    /// its own card, laid out by the core from EditorCardLayout's sizes.
    var splitIslandsEnabled = false {
        didSet {
            guard splitIslandsEnabled != oldValue else { return }
            syncSplitIslands()
            requestRedraw()
        }
    }
    /// The metrics last handed to the core; nil while off. Main thread.
    private var appliedSplitIslandsPx: zonvie_split_islands_metrics?

    /// Hand the core the card sizes in device pixels, or turn the cards off.
    /// Only on a change: the core relayouts the main grid on every call.
    private func syncSplitIslands() {
        guard let core else { return }
        let wanted: zonvie_split_islands_metrics? = splitIslandsEnabled ? zonvie_split_islands_metrics(
            margin_px: Int32((EditorCardLayout.marginPt * backingScale).rounded()),
            padding_px: Int32((EditorCardLayout.paddingPt * backingScale).rounded()),
            gap_px: Int32((EditorCardLayout.splitGapPt * backingScale).rounded())) : nil
        let same: Bool
        switch (wanted, appliedSplitIslandsPx) {
        case (nil, nil): same = true
        case let (w?, a?): same = w.margin_px == a.margin_px && w.padding_px == a.padding_px && w.gap_px == a.gap_px
        default: same = false
        }
        if same { return }
        appliedSplitIslandsPx = wanted
        core.setSplitIslands(wanted)
    }

    /// The grid 1 size the core fits to a grid area of `wPx` x `hPx` under
    /// split islands: by the committed layout's map, and before the first
    /// layout by the editor card's. Nil while split islands are off.
    private func splitGridSize(wPx: Int, hPx: Int, cellW: Int, cellH: Int) -> (rows: UInt32, cols: UInt32)? {
        guard let metrics = appliedSplitIslandsPx else { return nil }
        if let split = renderer.committedSplitCardsSnapshot() {
            return split.gridSize(wPx: Int32(clamping: wPx), hPx: Int32(clamping: hPx))
        }
        return GridSurfaceRenderer.SplitCards.editorCardGridSize(
            metrics: metrics, cellWPx: Int32(clamping: cellW), cellHPx: Int32(clamping: cellH),
            wPx: Int32(clamping: wPx), hPx: Int32(clamping: hPx))
    }

    /// Insets of the rounded editor card from the drawable edges; nil draws
    /// no card. The grid sits inside it (gridInsetsPt), and the drawable
    /// outside it shows the ground colour the sidebar shares.
    var islandInsetsPt: (left: CGFloat, right: CGFloat, top: CGFloat, bottom: CGFloat)? {
        didSet {
            guard islandInsetsPt.map({ [$0.left, $0.right, $0.top, $0.bottom] })
                    != oldValue.map({ [$0.left, $0.right, $0.top, $0.bottom] }) else { return }
            applyGridInsets()
            requestRedraw()
        }
    }

    var renderer: GridSurfaceRenderer!

    override var sharedResources: SharedRenderResources { renderer.shared }
    override var isPictureSliding: Bool { renderer.hasActiveScrollOffset }

    override var dropInsertsPath: Bool { bufferDropInsertsPath }

    /// The size the grid is laid out in (the drawable minus the sidebar or
    /// titlebar-tab insets), without requiring MetalKit at the call site.
    var currentDrawableSize: CGSize { renderer.gridDrawableSize(self) }

    override weak var core: ZonvieCore? {
        didSet {
            appliedSplitIslandsPx = nil
            syncSplitIslands()
            core?.requestRedraw = { [weak self] in
                DispatchQueue.main.async {
                    self?.setNeedsDisplay(self?.bounds ?? .zero)
                }
            }
        }
    }

    private static var dirtyLogEnabled: Bool { ZonvieCore.appLogEnabled }

    // Persistent scratch buffers for updateScrollShaderOffset, reused via
    // removeAll(keepingCapacity: true) instead of building fresh arrays
    // (compactMap/etc.) every call — this runs in the pre-draw path on
    // every scrolled frame.
    private var scrollOffsetInfoScratch: [GridSurfaceRenderer.ScrollOffsetInfo] = []
    /// Set when the last offset update dropped the scroll transform (offset
    /// set overflowed), so the frame is cell-aligned. Main thread.
    private var drewWithoutScrollTransform = false
    private var gridInfoMapScratch: [Int64: ZonvieCore.GridInfo] = [:]
    /// Split islands: each split's committed layer top, px (updateScrollShaderOffset).
    private var splitLayerTopPxScratch: [Int64: Float] = [:]
    private var visibleGridIdsScratch: Set<Int64> = []
    // Tracks whether the previous updateScrollShaderOffset call had any
    // offsets, so the idle (empty) case can skip rebuilding the
    // Dictionary/Set/array below every frame while still running the one
    // "just went empty" transition call that clears the renderer's state.
    private var hadScrollOffsetsLastCall = false
    /// Bounds the frames that wait for a sliding grid to be listed.
    private var gridListWait = GridListWait()

    /// Upper bound on the total scroll-offset entry count (directly-scrolled
    /// windows + followed floats combined) passed to the renderer each
    /// frame. The vertex shader uses binary search, but CPU preparation and
    /// setVertexBytes'/GPU-buffer cost still grow with this count. This is
    /// comfortably above any realistic simultaneous scroll-source count.
    static let maxScrollOffsets = 128

    /// The anchor counters as the frame's offsets saw them. Main thread only,
    /// filled inside the hold that reads scrollOffsetPx.
    private var anchorLandedRowsUpScratch: [Int64: Int] = [:]

    private func dirtyLog(_ msg: @autoclosure () -> String) {
        if Self.dirtyLogEnabled {
            ZonvieCore.appLog(msg())
        }
    }

    /// Called after actual drawing runs in MTKViewDelegate.draw(in:)
    func didDrawFrame() {
        redrawScheduler.didDrawFrame()
        dirtyLog("didDrawFrame: redrawPending reset to false")
    }


    // MARK: - Active Draw Loop

    override func hadRecentCommit(withinNs: UInt64) -> Bool {
        renderer?.hadRecentCommit(withinNs: withinNs) == true
    }

    private func drawablePxRectToViewRect(_ rectPxTopOrigin: NSRect) -> NSRect {
        let geometry = currentRedrawGeometry()
        let scale = geometry.scale
        let bounds = geometry.bounds
    
        // drawable px (top-origin) -> points (top-origin)
        var r = NSRect(
            x: rectPxTopOrigin.origin.x / scale,
            y: rectPxTopOrigin.origin.y / scale,
            width: rectPxTopOrigin.size.width / scale,
            height: rectPxTopOrigin.size.height / scale
        )
    
        // Convert to NSView coordinates if the view is not flipped (bottom-left origin).
        if !geometry.flipped {
            r.origin.y = bounds.height - (r.origin.y + r.size.height)
        }
    
        return r.intersection(bounds)
    }
    
    private func requestRedrawDrawablePx(_ rectPxTopOrigin: NSRect) {
        let vr = drawablePxRectToViewRect(rectPxTopOrigin)
        if vr.isNull || vr.isEmpty { return }
        requestRedraw(vr)
    }

    override init(frame frameRect: NSRect, device: MTLDevice?) {
        let dev = device ?? MTLCreateSystemDefaultDevice()
        super.init(frame: frameRect, device: dev)
        commonInit()
    }

    required init(coder: NSCoder) {
        super.init(coder: coder)
        if self.device == nil { self.device = MTLCreateSystemDefaultDevice() }
        commonInit()
    }

    /// Test only: with ZONVIE_TEST_FULL_REDRAW=1, SIGUSR2 forces the next frame
    /// to redraw everything, so a gui-test can compare it with the partial
    /// frame before it.
    private var testFullRedrawSource: DispatchSourceSignal?

    private func installTestFullRedrawHandler() {
        guard ProcessInfo.processInfo.environment["ZONVIE_TEST_FULL_REDRAW"] == "1" else { return }
        signal(SIGUSR2, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
        src.setEventHandler { [weak self] in
            guard let self, let renderer = self.renderer else { return }
            renderer.forceFullRedrawForTest()
            self.requestRedraw()
        }
        src.resume()
        testFullRedrawSource = src
    }

    /// test/perf's `hold` scenario: with tracing on and ZONVIE_TRACE_HOLD=1,
    /// SIGUSR2 holds `j` until the app exits.
    private var traceHoldSource: DispatchSourceSignal?
    private func installTraceHoldHandler() {
        guard FrameTracer.enabled, ProcessInfo.processInfo.environment["ZONVIE_TRACE_HOLD"] == "1" else { return }
        signal(SIGUSR2, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
        src.setEventHandler { [weak self] in
            guard let self else { return }
            self.core?.keyInput.beginTraceHold(owner: self)
        }
        src.resume()
        traceHoldSource = src
    }

    private func commonInit() {
        FrameTracer.installDumpHandler()
        FrameTracer.installMainRunLoopObserver()
        installTestFullRedrawHandler()
        installTraceHoldHandler()
        guard self.device != nil else {
            ZonvieCore.appLog("[View] Failed to create MTLDevice - Metal not available")
            return
        }

        // On-demand draw. Render only when new data arrives.
        autoResizeDrawable = false
        colorPixelFormat = .bgra8Unorm
        // Drawable is render-target-only across the renderer: copy / cursor /
        // custom-shader passes use it as colorAttachment, never as a sampled
        // texture or blit source. Keeping this true lets Apple Silicon apply
        // lossless framebuffer compression, reducing GPU memory bandwidth and
        // easing contention with WindowServer's blur compositor.
        framebufferOnly = true

        enableSetNeedsDisplay = true
        isPaused = true

        // Safe initial drawable size.
        drawableSize = CGSize(width: 1, height: 1)

        guard let newRenderer = GridSurfaceRenderer(view: self) else {
            ZonvieCore.appLog("[View] Failed to create GridSurfaceRenderer")
            return
        }
        renderer = newRenderer
        delegate = renderer

        renderer.onCellMetricsChanged = { [weak self] (newCellW: Float, newCellH: Float) in
            guard let self else { return }
            self.maybeResizeCoreGrid()
            // Resize external windows to match new cell metrics
            self.core?.resizeExternalWindows(cellWidthPx: CGFloat(newCellW), cellHeightPx: CGFloat(newCellH))
            // Do not request redraw here; Neovim will redraw on the next "flush" after resize.
        }

        renderer.shared.shaderCorePointer = { [weak self] in self?.core?.corePtr }
        renderer.shared.onActiveShaderChainChanged = { [weak self] presenceChanged in
            self?.core?.activeShaderChainChanged(presenceChanged: presenceChanged)
        }
        renderer.shared.onShaderConfigInputsChanged = { [weak self] in
            self?.core?.shaderConfigInputsChanged()
        }
        renderer.shared.onWindowShaderChainsChanged = { [weak self] in
            self?.core?.windowShaderChainsChanged()
        }

        renderer.onCommitPublished = { [weak self] in
            self?.scrollModel?.publishStagedScrollClears()
        }

        renderer.onBeforeCommittedSnapshot = { [weak self] in
            guard let self else { return true }
            // Drain seeds against the revision whose rows are snapshotted; a
            // commit landing after onPreDraw would otherwise draw its rows a
            // frame before their seed (ExternalGridView does the same).
            self.scrollModel?.serviceFrame()
            self.scrollModel?.processPendingScrollClears()
            return self.updateScrollShaderOffset()
        }

        renderer.hscrollClockNs = { [weak self] in
            self?.scrollModel?.frameEaseClockNs() ?? Int64(clamping: DispatchTime.now().uptimeNanoseconds)
        }

        renderer.onPreDraw = { [weak self] in
            self?.scrollModel?.serviceFrame()
            // Keep the draw loop alive while an edge bounce is held/animating,
            // so the bounce-back keeps ticking after input events stop.
            if let self, !self.drawLoopClock.isRunning, self.scrollModel?.isScrollEdgeBounceActive() == true {
                self.activateSurfaceDrawLoop()
            }
            // Update shader with current scroll offsets (safe to call here on main thread).
            self?.updateScrollShaderOffset()
            // Update cursor blink state for rendering
            if let core = self?.core {
                let state = core.cursorBlinkState
                self?.renderer.cursorBlinkState = state
            }
        }

        wantsLayer = true
        needsLayout = true

        // Configure layer transparency based on blur setting
        applyLayerTransparency()

        // The IME preedit overlay is added to this view lazily by IMEPreeditController.

        installScrollbar()

        registerFileDrops()
    }

    /// The layer's transparency, which follows the blur setting. Applied when
    /// the view is set up and again once it has a window: the second call is
    /// not a repeat of the first, it is the point at which AppKit has a layer
    /// to apply it to.
    private func applyLayerTransparency() {
        if ZonvieConfig.shared.blurEnabled {
            self.layer?.isOpaque = false
            self.layer?.backgroundColor = NSColor.clear.cgColor
        } else {
            self.layer?.isOpaque = true
            self.layer?.backgroundColor = NSColor.black.cgColor
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
        needsLayout = true

        if window != nil {
            window?.acceptsMouseMovedEvents = true

            // Ensure layer transparency settings are applied after window is available
            applyLayerTransparency()
        } else {
            core?.cancelMsgTimer()
        }
    }

    // MARK: - Mouse Input

    // This surface's committed frame, as the pointer reads it: the renderer
    // holds the layers, the follower map and the ease.

    override var frameDroppedScrollTransform: Bool {
        drewWithoutScrollTransform || renderer.drewWithoutScrollTransform
    }

    /// The renderer's follower map, skipped while nothing is displaced: the
    /// answer would be empty, and asking costs its lock and a Dictionary on
    /// every pointer move.
    override func drawnFollowerOffsetsPx(cellH: CGFloat) -> [Int64: CGFloat] {
        guard scrollModel?.hasOffsets == true, let renderer else { return [:] }
        return renderer.drawnFollowerOffsetsPx()
    }

    override func committedPaintRanks() -> [Int64: Int] { renderer?.paintRanks() ?? [:] }

    override func committedLayerOriginPx(_ gridId: Int64) -> CGPoint? {
        renderer?.committedLayerOriginPx(gridId).map { CGPoint(x: CGFloat($0.x), y: CGFloat($0.y)) }
    }

    override func committedLayerCells(_ gridId: Int64) -> (rows: Int32, cols: Int32)? {
        renderer?.committedLayerCells(gridId)
    }

    override var committedSplitCards: GridSurfaceRenderer.SplitCards? { renderer?.committedSplitCardsSnapshot() }

    override func layout() {
        super.layout()
        ZonvieCore.appLog("[DEBUG-LAYOUT] bounds=\(bounds) drawableSize=\(drawableSize)")
        updateDrawableSizeIfPossible()
    }

    private func updateDrawableSizeIfPossible() {
        let bw = bounds.size.width
        let bh = bounds.size.height
        guard bw.isFinite, bh.isFinite, bw > 0, bh > 0 else {
            if drawableSize.width != 1 || drawableSize.height != 1 {
                drawableSize = CGSize(width: 1, height: 1)
            }
            return
        }

        let scale = window?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? 2.0
        guard scale.isFinite, scale > 0 else { return }

        let generationBefore = renderer.glyphAtlas.fontGenerationSnapshot()
        renderer.setBackingScale(scale)
        applyGridInsets()
        // A backing-scale change rebuilds the font and clears the atlas caches,
        // bumping the same generation guifont bumps. The external surfaces gate
        // their committed rows on it, so without this fan-out they kept naming
        // the old generation and drew stale rows against the rebuilt atlas.
        let generationAfter = renderer.glyphAtlas.fontGenerationSnapshot()
        if generationAfter != generationBefore {
            core?.stageFontGenerationOnExternalSurfaces(generationAfter)
        }

        let pw = bw * scale
        let ph = bh * scale
        guard pw.isFinite, ph.isFinite, pw > 0, ph > 0 else { return }

        let w = max(1, Int(pw.rounded(.toNearestOrAwayFromZero)))
        let h = max(1, Int(ph.rounded(.toNearestOrAwayFromZero)))
        let newSize = CGSize(width: w, height: h)
        let oldSize = drawableSize
        if drawableSize != newSize {
            drawableSize = newSize
            // DEBUG: Track drawable size changes (triggers backBuffer resize)
            ZonvieCore.appLog("[DEBUG-DRAWABLE-RESIZE] oldSize=\(oldSize) newSize=\(newSize) scale=\(scale)")
        }

        maybeResizeCoreGrid()
    }

    /// One-shot retry pending for maybeResizeCoreGrid (main thread only).
    /// See its call site below: mirrors updateCursorBlinking's
    /// cursorBlinkRetryScheduled / TIMER_CURSOR_BLINK_RETRY pattern.
    private var layoutResizeRetryScheduled = false

    private func maybeResizeCoreGrid() {
        guard let core else { return }

        let (cellWi, cellHi) = renderer.coreCellPx

        let pxWi = max(1, Int(renderer.gridDrawableSize(self).width))
        let pxHi = max(1, Int(renderer.gridDrawableSize(self).height))

        // The cmdline's width budget in cells. Must match the contentWidth
        // constraint in buildDecoratedCmdlineLayout to keep NDC viewport ==
        // drawable size. Computed before the core call so it can ride the same
        // grid_mu acquisition instead of locking twice.
        let scale = window?.backingScaleFactor ?? 2.0
        // Chrome that sits beside the cmdline grid inside its own window.
        let copyButtonPt = ZonvieConfig.shared.cmdline.copyButton ? ZonvieConfig.copyButtonTotalWidth : 0.0
        let cmdlineChromePt = ZonvieConfig.cmdlinePadding * 2 + ZonvieConfig.cmdlineIconTotalWidth + copyButtonPt
        let workWidthPt = (window?.screen ?? NSScreen.main)?.visibleFrame.width ?? 0
        let mainWidthPt = window?.frame.width ?? 0
        var screenCols: UInt32 = 0
        var cmdlineDefaultCols: UInt32 = 0
        zonvie_core_cmdline_cols(
            UInt32(max(0, workWidthPt * scale)),
            UInt32(max(0, mainWidthPt * scale)),
            UInt32(cmdlineChromePt * scale),
            UInt32(ZonvieConfig.cmdlineScreenMargin * scale),
            UInt32(cellWi),
            &screenCols,
            &cmdlineDefaultCols
        )

        // Move rows/cols decision + suppression to Zig core (shared logic).
        // Non-blocking: a live-resize drag calls this many times per second
        // on the main thread, and the core thread may be mid-flush holding
        // grid_mu. Blocking here would stall the whole drag on that flush;
        // instead retry once shortly (~1 frame) with then-current geometry
        // rather than dropping this layout update (it's a write, not a
        // cacheable read, so it must eventually land).
        //
        // KNOWN TRADE: the caller already committed the new drawableSize
        // above. On a busy return the core's drawable_w_px/h_px stay stale
        // until the retry lands, so the in-flight flush can publish vertices
        // whose NDC was baked for the old drawable and draw() will present
        // them into the new one -- one visibly misregistered frame per lost
        // race, where the blocking call instead stalled and was never wrong
        // on screen. Accepted because the stall it replaces was unbounded
        // (a whole flush) and the retry re-reads live geometry so it
        // converges within ~16ms. If drag-time misregistration is ever
        // reported, hold the last good frame while the core layout disagrees
        // with drawableSize rather than reverting to the blocking call.
        let acquired = core.tryUpdateLayoutPx(
            drawableW: UInt32(pxWi),
            drawableH: UInt32(pxHi),
            cellW: UInt32(cellWi),
            cellH: UInt32(cellHi),
            screenCols: screenCols,
            cmdlineDefaultCols: cmdlineDefaultCols
        )
        if !acquired, !layoutResizeRetryScheduled {
            layoutResizeRetryScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
                self?.layoutResizeRetryScheduled = false
                self?.maybeResizeCoreGrid()
            }
        }

        // Unblock the RPC thread's layout-ready wait (ui_attach_cond in
        // rpc_session.zig) once we know real
        // dimensions, so nvim_ui_attach is sent with the correct rows/cols
        // on the first try (mirrors Windows' WM_SIZE → notify_layout_ready
        // path). The Zig core treats notifyLayoutReady as idempotent, so any
        // later drawable changes go through the normal resize path —
        // meaning a transient 1×N or N×1 drawable observed during initial
        // layout would otherwise lock nvim_ui_attach to a bogus rows=1 or
        // cols=1. Require BOTH axes to exceed the placeholder size and to
        // be at least one full cell wide before signalling.
        if pxWi >= cellWi && pxHi >= cellHi {
            // The grid the core just fitted to this grid area: whole cells,
            // or under split islands what the cards' margins, paddings and
            // gaps leave. Naming any other size here makes Neovim's first
            // grid differ from the one the core asks for next, which reads
            // as a resize of Neovim's own and moves the window.
            let fitted = splitGridSize(wPx: pxWi, hPx: pxHi, cellW: cellWi, cellH: cellHi)
            let cols = fitted?.cols ?? UInt32(max(1, pxWi / cellWi))
            let rows = fitted?.rows ?? UInt32(max(1, pxHi / cellHi))
            core.notifyInitialLayout(rows: rows, cols: cols)

            // Track the user's desired terminal size as the reference the main
            // window cell-snap operates on (see snapMainWindowContentToCell).
            // Update on every genuine resize — the restored frame at launch,
            // user drags, zoom, display changes — but skip the resize echo our
            // own snap setFrame produces: it matches the size the snap recorded
            // in lastSnappedTermPx. Gated on the >= 1 cell check above so the
            // transient 1×N / N×1 placeholder layout never becomes the
            // reference. A size seen during a live resize is the user's drag
            // even when it equals the last snap. Main-thread only, same as the snap.
            let curTermPt = CGSize(width: bounds.width - gridInsetsPt.left - gridInsetsPt.right,
                                   height: bounds.height - gridInsetsPt.top - gridInsetsPt.bottom)
            if !inLiveResize, let snapped = core.lastSnappedTermPx,
               abs(curTermPt.width - snapped.width) < 0.5,
               abs(curTermPt.height - snapped.height) < 0.5 {
                // Echo from our own snap; leave desiredTermPx untouched.
            } else {
                core.desiredTermPx = curTermPt
            }
        }

        // screenCols was applied above, inside tryUpdateLayoutPx's single
        // grid_mu acquisition (see its computation before that call).
    }




    func submitVerticesRowRaw(rowStart: Int, rowCount: Int, ptr: UnsafePointer<zonvie_vertex>?, count: Int, flags: UInt32, totalRows: Int, totalCols: Int) {
        scrollModel?.processPendingScrollClears()

        renderer.submitVerticesRowRaw(rowStart: rowStart, rowCount: rowCount, ptr: ptr, count: count, flags: flags, totalRows: totalRows, totalCols: totalCols)

        let update = VertexRowUpdate(flags: flags)
        // The core's rule for a root's row callback, shared with Windows.
        let isZeroCellLayout = zonvie_core_root_row_disposition(
            flags, UInt32(rowStart), UInt32(rowCount), count, UInt32(totalRows), UInt32(totalCols)
        ) == UInt8(ZONVIE_ROOT_ROW_LAYOUT_ONLY)
        if isZeroCellLayout {
            let fullDrawableRectPx = NSRect(
                x: 0,
                y: 0,
                width: CGFloat(drawableSize.width),
                height: CGFloat(drawableSize.height)
            )
            if fullDrawableRectPx.width > 0, fullDrawableRectPx.height > 0 {
                // A layout-only callback has no rows from which to derive
                // damage. Clear the previous wide frame only after this
                // bracket commits by staging full drawable damage.
                renderer.markDirtyRect(
                    rowStart: 0,
                    rowCount: 0,
                    rectPx: fullDrawableRectPx
                )
                requestRedrawDrawablePx(fullDrawableRectPx)
            } else {
                requestRedraw()
            }
            return
        }

        // Compute dirty rect in drawable pixel coordinates (TOP-ORIGIN to match VH.ndc in flush.zig).
        let cellHpx = CGFloat(renderer.cellHeightPx)
    
        let yFromTopPx = CGFloat(rowStart) * cellHpx
        let hPx = CGFloat(rowCount) * cellHpx
    
        let drawableWPx = CGFloat(self.drawableSize.width)
        let drawableHPx = CGFloat(self.drawableSize.height)
        guard drawableWPx > 0, drawableHPx > 0 else { return }

    
        let rectPx = NSRect(
            x: 0,
            y: max(0, yFromTopPx),
            width: drawableWPx,
            height: hPx
        )


    
        // A cursor-only callback marks no row damage: the renderer records the
        // commit as cursor-only and reuses the surface, exactly as
        // ExternalGridView does. A row marked here would instead band that row,
        // redraw it, and pull every layer crossing it into the frame. The
        // redraw request below still schedules the frame.
        if update != .cursorOnly {
            renderer.markDirtyRows(rowStart: rowStart, rowCount: rowCount)
        }
    

    
        requestRedrawDrawablePx(rectPx)
    }

    // MARK: - Smooth Scrolling

    private var scrollModel: SessionScrollModel? { core?.scrollModel }

    /// Whether the MAIN window composites this grid.
    ///
    /// The scroll offsets, the float debt ledger and the fixed-float mask this
    /// file builds are all the main renderer's, and none of them has any use
    /// for a grid an external window draws: such a grid reports its start row
    /// and column in THAT surface's space, so the numbers describe a region of
    /// the wrong window. `isExternal` is the adjacent question -- "is this a
    /// window of its own" -- and misses exactly the floats such a window hosts.
    private func mainSurfaceDraws(_ grid: ZonvieCore.GridInfo) -> Bool {
        grid.placedBySurface == 1
    }

    /// False: a displaced grid cannot be placed until the core is free to list
    /// it. Nothing is published then, and a frame must not draw.
    @discardableResult
    private func updateScrollShaderOffset() -> Bool {
        guard let core else { return true }

        let cellHeightPx = Float(renderer.cellHeightPx)
        guard cellHeightPx > 0 else { return true }

        // Idle fast path: nothing to do once the model has held no offset
        // for more than one call. appendFloatScrollOffsets() itself no-ops
        // when offsets is empty, so "no floats need servicing" is already
        // implied here -- skip building the Dictionary/Set/array below
        // entirely. The FIRST empty call after a non-empty one still falls
        // through, so the transition still propagates an empty state to the
        // renderer (clearing stale offsets).
        guard let scrollModel = scrollModel else { return true }
        let isEmptyNow = !scrollModel.hasOffsets
        if isEmptyNow && !hadScrollOffsetsLastCall {
            return true
        }

        // draw()'s vpHeight: the committed extent the vertices were baked
        // with, not the live drawable, which runs ahead of it after a resize.
        let cellHi = max(1, UInt32(cellHeightPx.rounded(.up)))
        let drawableHeight = Float(renderer.committedViewportHeightPx(
            liveHeight: max(1, UInt32(drawableSize.height)), cellHi: cellHi))
        guard drawableHeight > 0 else { return true }
        hadScrollOffsetsLastCall = !isEmptyNow

        // Get grid info to look up margins and positions (non-blocking).
        // Built into persistent scratch storage (removeAll(keepingCapacity:)
        // + manual insert loops) instead of grids.map + Dictionary(uniqueKeysWithValues:)
        // + Set(...) — this runs in the pre-draw path on every scrolled frame.
        let grids = core.getVisibleGridsCached()
        gridInfoMapScratch.removeAll(keepingCapacity: true)
        for g in grids { gridInfoMapScratch[g.gridId] = g }
        let gridInfoMap = gridInfoMapScratch

        visibleGridIdsScratch.removeAll(keepingCapacity: true)
        for key in gridInfoMap.keys { visibleGridIdsScratch.insert(key) }
        // collectFrameOffsets forgets the offset of any grid not listed.
        let missing = !core.visibleGridsAreCurrent && scrollModel.hasOffset(outside: visibleGridIdsScratch)
        if gridListWait.waits(missing: missing) { return false }

        let ndcScale: Float = 2.0 / drawableHeight

        // Taken before scrollOffsetLock: the renderer's lock is never nested
        // inside the scroll model's.
        let committedFonts = renderer.committedGridFontTable()
        // Under split islands a split sits in its card, below its lattice row
        // by the boundary steps, margin and padding above it: its content
        // bounds start at the committed layer's origin. Read here, outside
        // the scroll model's lock, as the fonts are. Empty, so the lattice
        // row, without a split layout.
        splitLayerTopPxScratch.removeAll(keepingCapacity: true)
        if hasSplitLayout {
            for g in grids {
                if let origin = renderer.committedLayerOriginPx(g.gridId) { splitLayerTopPxScratch[g.gridId] = origin.y }
            }
        }
        let splitLayerTopPx = splitLayerTopPxScratch

        scrollOffsetInfoScratch.removeAll(keepingCapacity: true)
        scrollModel.collectFrameOffsets(
            visible: visibleGridIdsScratch,
            cellHeightPx: CGFloat(cellHeightPx),
            anchors: &anchorLandedRowsUpScratch
        ) { gridId, clampedOffsetPx in
            // Pruned whatever surface draws it -- every surface reads its
            // offsets from the one model -- but only entered here when the
            // MAIN renderer is the one drawing it.
            guard let info = gridInfoMap[gridId], mainSurfaceDraws(info) else { return }

            let gridTopPx = splitLayerTopPx[gridId] ?? Float(info.startRow) * cellHeightPx
            let gridTopYNDC = 1.0 - gridTopPx * ndcScale

            let gridFont = committedFonts[gridId]
            scrollOffsetInfoScratch.append(GridSurfaceRenderer.ScrollOffsetInfo(
                grid: info,
                offsetYPx: Float(clampedOffsetPx),
                gridTopYNDC: gridTopYNDC,
                // The paint rank is written at draw (rankOffsets).
                zindex: 0,
                rowHeightPx: gridFont.map { Float($0.cellHeightPx) } ?? 0,
                extentHeightPx: gridFont.map { Float($0.extentHeightPx) } ?? 0
            ))
        }

        // Propagate the underlying window's sub-cell offset to float windows that
        // sit over it. Neovim repositions floats discretely (cell granularity) on
        // every committed line scroll, but during the sub-line smooth phase the
        // buffer is shifted by offsetYPx while the float stays put. Shifting the
        // float by the same amount keeps it glued to the buffer line it annotates.
        // Floats carry their own grid_id with DECO_SCROLLABLE already set by the
        // core, so adding a scroll-offset entry is sufficient — no vertex regen.
        // Mutates scrollOffsetInfoScratch directly (rather than a local copy)
        // so this append reuses its existing capacity instead of triggering
        // a copy-on-write allocation.
        let scrollOffsetsComplete = appendFloatScrollOffsets(
            into: &scrollOffsetInfoScratch,
            grids: grids,
            gridInfoMap: gridInfoMap,
            cellHeightPx: cellHeightPx,
            ndcScale: ndcScale
        )

        // A partial transform is visibly wrong: it can split related windows.
        // Fall back to the committed, cell-aligned frame when the offset
        // buffer would overflow instead of truncating semantic state. The
        // fixed-float mask is the renderer's, built in draw from its layers.
        drewWithoutScrollTransform = false
        if !scrollOffsetsComplete || scrollOffsetInfoScratch.count > Self.maxScrollOffsets {
            drewWithoutScrollTransform = true
            scrollOffsetInfoScratch.removeAll(keepingCapacity: true)
        }

        if FrameTracer.enabled {
            var maxOffsetPx: Float = 0
            for info in scrollOffsetInfoScratch {
                maxOffsetPx = max(maxOffsetPx, abs(info.offsetYPx))
            }
            FrameTracer.trace(
                .gestureScrollOffset,
                a: UInt64(Int64(round(Double(maxOffsetPx) * 1000))),
                b: UInt64(Int64(round(Double(cellHeightPx) * 1000)))
            )
        }

        renderer.updateScrollOffsets(scrollOffsetInfoScratch, drawableHeight: drawableHeight, cellHeightPx: cellHeightPx)

        if !scrollOffsetInfoScratch.isEmpty {
            renderer.markAllRowsDirty(contentChanged: false)
        }
        return true
    }

    /// Give float windows the sub-cell scroll offset of the window they sit over,
    /// so they stay glued to the buffer line during smooth scrolling. Floats are
    /// sub-grids with a non-zero zindex; each follows the scrolled window with the
    /// largest rectangle overlap (so a float whose border extends a row/column past
    /// the window edge still tracks it). The whole float — including its border
    /// (viewport-margin) rows — translates via move_all, so a scroll-offset entry
    /// is all that is needed; the float's vertices are not regenerated.
    private func appendFloatScrollOffsets(
        into offsets: inout [GridSurfaceRenderer.ScrollOffsetInfo],
        grids: [ZonvieCore.GridInfo],
        gridInfoMap: [Int64: ZonvieCore.GridInfo],
        cellHeightPx: Float,
        ndcScale: Float
    ) -> Bool {
        // Nothing to propagate unless a window is actively being scrolled.
        guard !offsets.isEmpty else { return true }
        guard offsets.count <= Self.maxScrollOffsets else { return false }

        // Only the window entries built before this call are scroll sources; the
        // float entries appended below must not be treated as sources. Capture the
        // count up front and scan offsets[0..<windowCount] in place — no per-frame
        // array allocation (this runs in the pre-draw path every scrolled frame).
        let windowCount = offsets.count

        for floatGrid in grids {
            guard floatGrid.zindex > 0, floatGrid.gridId != 1 else { continue }
            // Not covered by the filter on the offsets above: an
            // editor-anchored float takes the overlap branch below, and a
            // foreign float's start row and column are numbers in ANOTHER
            // surface's space, which can overlap a main-window source by
            // arithmetic alone.
            guard mainSurfaceDraws(floatGrid) else { continue }
            // Only buffer-tracking floats (repositioned on scroll) pixel-follow.
            // A fixed editor overlay never repositions and must stay put.
            guard floatGrid.followsScroll else { continue }
            // Skip floats that were scrolled directly (already have a window entry).
            var alreadyScrolled = false
            for i in 0..<windowCount where offsets[i].gridId == floatGrid.gridId {
                alreadyScrolled = true
                break
            }
            if alreadyScrolled { continue }

            // Choose which scroll offset to follow:
            //  - A window-anchored float (anchorGrid > 1) follows ONLY its anchor
            //    window's scroll, never another window it merely overlaps.
            //  - An editor/global-anchored float (anchorGrid == 1, e.g. a plugin
            //    that re-pins it to a buffer line on scroll) follows the scrolled
            //    window it sits over, by largest rectangle overlap. anchorGrid
            //    alone cannot tell a buffer-tracking editor float from a fixed one,
            //    so this case keeps the overlap heuristic.
            var followedOffsetYPx: Float?
            var followedGridId: Int64?
            if floatGrid.anchorGrid > 1 {
                for i in 0..<windowCount where offsets[i].gridId == floatGrid.anchorGrid {
                    // Only follow when the anchor is itself a scrolled window.
                    if let aw = gridInfoMap[offsets[i].gridId],
                       surfaceFloatFollowsAnchorScroll(
                           followsScroll: floatGrid.followsScroll,
                           scrolledInOwnRight: alreadyScrolled,
                           anchorIsScrolledWindow: aw.zindex <= 0) {
                        followedOffsetYPx = offsets[i].offsetYPx
                        followedGridId = offsets[i].gridId
                    }
                    break
                }
            } else {
                // Only windows (zindex <= 0) are valid overlap sources: a directly
                // scrolled float scrolls its own content and must not bodily-move
                // other floats.
                var bestOverlap: Int32 = 0
                for i in 0..<windowCount {
                    guard let w = gridInfoMap[offsets[i].gridId], w.zindex <= 0 else { continue }
                    let rowOverlap = min(floatGrid.startRow + floatGrid.rows, w.startRow + w.rows) - max(floatGrid.startRow, w.startRow)
                    let colOverlap = min(floatGrid.startCol + floatGrid.cols, w.startCol + w.cols) - max(floatGrid.startCol, w.startCol)
                    guard rowOverlap > 0, colOverlap > 0 else { continue }
                    let overlap = rowOverlap * colOverlap
                    if overlap > bestOverlap {
                        bestOverlap = overlap
                        followedOffsetYPx = offsets[i].offsetYPx
                        followedGridId = offsets[i].gridId
                    }
                }
            }
            guard let offsetYPx = followedOffsetYPx, let followedGridId else { continue }
            // The anchor half of the float debt, handed down raw. The other
            // half — how far this float's own placement has travelled — is only
            // consistent with the placement a frame draws inside the renderer's
            // own lock, so GridSurfaceRenderer.applyFloatScrollDebt does the
            // subtraction there rather than here.
            let debtAnchorRowsUp = Int32(clamping: anchorLandedRowsUpScratch[followedGridId] ?? 0)
            // A partial offset set can split a float from its anchor. Signal
            // overflow so the caller disables the whole transform for this
            // frame instead of silently truncating semantic state.
            guard offsets.count < Self.maxScrollOffsets else { return false }

            let gridTopPx = Float(floatGrid.startRow) * cellHeightPx
            let gridTopYNDC = 1.0 - gridTopPx * ndcScale
            offsets.append(GridSurfaceRenderer.ScrollOffsetInfo(
                gridId: floatGrid.gridId,
                offsetYPx: offsetYPx,
                gridTopYNDC: gridTopYNDC,
                gridRows: floatGrid.rows,
                marginTop: 0,
                marginBottom: 0,
                clipToContent: false,
                zindex: 0,
                debtAnchorRowsUp: debtAnchorRowsUp,
                debtAnchorGridId: followedGridId
            ))
        }
        return true
    }

}

// MARK: - NSTextInputClient (IME support)
/// The grids a scroll event drives, one per axis. A trackpad gesture locks
/// each axis on that axis's first delta and keeps it through its momentum, so
/// a pointer drifting across a float's edge mid-gesture cannot hand the rest
/// of the scroll to another grid; a wheel resolves per event. One per view.
///
/// Per axis because "can scroll" is a line-count test, a vertical rule: the
/// vertical axis must skip a float that shows all its lines and the
/// horizontal one must not. One lock for both either sent a diagonal swipe's
/// vertical part to a float that could not scroll, or moved its horizontal
/// part to the window below mid-gesture.
struct ScrollTargetLock {
    typealias Target = (gridId: Int64, row: Int32, col: Int32)
    private var vertical: Target?
    private var horizontal: Target?

    /// Call first for every event, delta or not: a gesture's .began carries
    /// no delta, and the previous gesture's targets must not survive into it.
    mutating func noteBegan(_ event: NSEvent) {
        if event.phase.contains(.began) {
            vertical = nil
            horizontal = nil
        }
    }

    /// The grid this event's `isVertical` axis drives. `resolve` takes
    /// whether the grid must be able to scroll.
    mutating func target(
        for event: NSEvent, isVertical: Bool,
        resolve: (_ requireScrollable: Bool) -> Target
    ) -> Target {
        let isGesture = !event.phase.isEmpty || !event.momentumPhase.isEmpty
        guard event.hasPreciseScrollingDeltas && isGesture else {
            // A wheel, or a phase-less precise event: never reuse a stale lock.
            vertical = nil
            horizontal = nil
            return resolve(isVertical)
        }
        if isVertical {
            if let vertical { return vertical }
            let resolved = resolve(true)
            vertical = resolved
            return resolved
        }
        if let horizontal { return horizontal }
        let resolved = resolve(false)
        horizontal = resolved
        return resolved
    }

    /// Release once the gesture and its inertia are done. The gesture's own
    /// .ended keeps the locks so momentum stays on the same grids. The events
    /// that end a gesture carry no delta, so the caller runs this before it
    /// returns on one.
    mutating func noteFinished(_ event: NSEvent) {
        if event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled)
            || event.phase.contains(.cancelled) {
            vertical = nil
            horizontal = nil
        }
    }
}

/// The input side the main grid view and every external grid view share: the
/// NSTextInputClient glue over the shared IME controller, the input context,
/// and first-responder acceptance. It is a class, not a protocol extension,
/// because the ObjC runtime never sees a Swift default implementation.
/// Subclasses supply the view-specific half as an IMEPreeditHost.
class GridInputView: MTKView, NSTextInputClient, SurfaceDrawLoopHost, IMEPreeditHost {
    /// The session this surface serves: input, scrollbar and IME all route
    /// through it. The views kept three names for it (core, scrollbarCore,
    /// imeCore).
    weak var core: ZonvieCore?

    /// The surface this view draws: 1 for the main window, an external
    /// window's root grid for its own. Scrollbar and key traces name it.
    var surfaceId: Int64 { 1 }

    var imeCore: ZonvieCore? { core }

    /// The cell a grid-local pixel names, by the core's rule
    /// (zonvie_core_pointer_cell_in_grid): the sub-row ease the frame drew the
    /// grid with is undone only inside its scrolling band, and the layer's
    /// leftover margin names the last cell.
    func gridCellAt(
        localX: CGFloat, localY: CGFloat, scrollOffsetPx: CGFloat,
        cellW: UInt32, cellH: UInt32, extentW: UInt32, extentH: UInt32,
        rows: Int32, cols: Int32, marginTop: Int32, marginBottom: Int32
    ) -> (row: Int32, col: Int32) {
        var r: Int32 = 0
        var c: Int32 = 0
        zonvie_core_pointer_cell_in_grid(
            Float(localX), Float(localY), Float(scrollOffsetPx),
            cellW, cellH, extentW, extentH, rows, cols, marginTop, marginBottom, &r, &c)
        return (r, c)
    }

    /// A grid on the global font: its layer is exactly its rows x cols of
    /// the surface's cells, and GridInfo's size and margins are its own.
    func gridCellAt(
        localX: CGFloat, localY: CGFloat, scrollOffsetPx: CGFloat,
        cellW: CGFloat, cellH: CGFloat, grid: ZonvieCore.GridInfo
    ) -> (row: Int32, col: Int32) {
        let w = UInt32(max(0, cellW.rounded()))
        let h = UInt32(max(0, cellH.rounded()))
        return gridCellAt(
            localX: localX, localY: localY, scrollOffsetPx: scrollOffsetPx,
            cellW: w, cellH: h, extentW: w * UInt32(max(grid.cols, 0)), extentH: h * UInt32(max(grid.rows, 0)),
            rows: grid.rows, cols: grid.cols, marginTop: grid.marginTop, marginBottom: grid.marginBottom)
    }

    /// A grid drawn in its own font. `cells` is the grid's own size, the
    /// committed layer's: GridInfo carries the footprint in global cells.
    func fontGridCellAt(
        localX: CGFloat, localY: CGFloat, scrollOffsetPx: CGFloat, font gf: GridFontPx,
        cells: (rows: Int32, cols: Int32)?, margins: (top: Int32, bottom: Int32)
    ) -> (row: Int32, col: Int32) {
        gridCellAt(
            localX: localX, localY: localY, scrollOffsetPx: scrollOffsetPx,
            cellW: gf.cellWidthPx, cellH: gf.cellHeightPx, extentW: gf.extentWidthPx, extentH: gf.extentHeightPx,
            rows: cells?.rows ?? 0, cols: cells?.cols ?? 0, marginTop: margins.top, marginBottom: margins.bottom)
    }

    // What a pointer hit test reads from the surface that draws the grids.
    // Every lookup is the COMMITTED frame -- the ease a grid was drawn with,
    // where a follower float is drawn, where a layer sits -- never the core's
    // current state, so the pointer lands where the rows are on the glass.
    // The two surfaces keep those facts in different places and answer the
    // four hooks below; the rule that reads them follows, once.

    /// The last frame drew every grid cell-aligned, with no ease at all:
    /// more fixed floats than the mask holds, or more offsets than the
    /// shader takes.
    var frameDroppedScrollTransform: Bool { false }

    /// Followers drawn displaced bodily this frame, with no ease of their own.
    func drawnFollowerOffsetsPx(cellH: CGFloat) -> [Int64: CGFloat] { [:] }

    /// Every committed layer's paint rank.
    func committedPaintRanks() -> [Int64: Int] { [:] }

    func committedLayerOriginPx(_ gridId: Int64) -> CGPoint? { nil }

    /// Split islands: the committed layout's cards and map, which every
    /// hook below reads; nil without a split layout.
    var committedSplitCards: GridSurfaceRenderer.SplitCards? { nil }

    /// Split islands: the grid 1 cell `event` reports at `pointPx`
    /// (grid-area pixels) by the committed pointer map; nil without a split
    /// layout.
    func splitRootCellAt(_ pointPx: CGPoint, event: PointerCellEvent) -> (row: Int32, col: Int32)? {
        committedSplitCards?.cellAt(xPx: Int32(pointPx.x.rounded(.down)), yPx: Int32(pointPx.y.rounded(.down)),
                                    rule: event.splitCellRule)
    }

    /// Split islands: where the committed map draws cell (`row`, `col`) of
    /// `gridId` (a split window, or grid 1), in grid-area pixels: the
    /// inverse of splitRootCellAt by either rule. Nil without a split
    /// layout, and for a grid the map does not place (a float, the message
    /// grid), whose cells run on in plain cells from its layer's origin.
    func splitCellPx(gridId: Int64, row: Int32, col: Int32) -> CGPoint? {
        committedSplitCards?.cellPx(gridId: gridId, row: row, col: col)
            .map { CGPoint(x: CGFloat($0.x), y: CGFloat($0.y)) }
    }

    /// Split islands: the drag a press at `pointPx` (grid-area pixels) that
    /// chose grid 1 begins, by the committed map; all zero without a split
    /// layout.
    func splitRootDragBegin(_ pointPx: CGPoint) -> zonvie_split_drag {
        committedSplitCards?.dragBegin(xPx: Int32(pointPx.x.rounded(.down)), yPx: Int32(pointPx.y.rounded(.down)))
            ?? zonvie_split_drag()
    }

    /// Whether a split layout is committed (splitRootCellAt answers).
    var hasSplitLayout: Bool { committedSplitCards != nil }

    /// The layer's rows and columns in its own cells, as the hit test clamps by.
    func committedLayerCells(_ gridId: Int64) -> (rows: Int32, cols: Int32)? { nil }

    /// The ease offset the last frame drew `grid` with, in its own row height.
    func drawnScrollOffsetPx(_ grid: Int64, cellH: CGFloat) -> CGFloat {
        if frameDroppedScrollTransform { return 0 }
        guard let scroll = core?.scrollModel else { return 0 }
        return scroll.visualScrollOffsetPx(
            gridId: grid, cellHeightPx: sharedResources.gridFont(grid).map { CGFloat($0.cellHeightPx) } ?? cellH)
    }

    /// The grid a pointer at `pointPx` (surface pixels, top-origin) names and
    /// the cell inside it: the core's answer (zonvie_core_resolve_pointer_grid)
    /// with two corrections. A follower is found where it is DRAWN
    /// (resolveDisplacedFollowerHit), and the cell is measured in the grid's
    /// own cells with its ease undone (gridCellAt). `requireScrollable` is the
    /// wheel's rule: a non-scrollable float is transparent to it.
    ///
    /// Pre: `event` asks what the pointer is on (a press, the wheel, a
    /// hover); a drag and a release stay on the pressed grid
    /// (rebasePointerTarget). Post under split islands: the cell lies inside
    /// the named grid, for every pixel.
    func resolvePointerTarget(
        pointPx: CGPoint, cellW: CGFloat, cellH: CGFloat, requireScrollable: Bool,
        event: PointerCellEvent
    ) -> (gridId: Int64, row: Int32, col: Int32) {
        assert(event.splitCellRule == .hit)
        guard let core, cellW > 0, cellH > 0 else { return (surfaceId, 0, 0) }
        // Under split islands grid 1's cells are not a plain lattice: the map
        // names the cell, by the rule the core picks the grid with below, so
        // the grid and the cell cannot disagree. A card's pixels are its own
        // window's and the gap between two cards is the separator or
        // statusline that parts them, so a press there resizes windows. One
        // snapshot of the map serves the whole resolution.
        let split = committedSplitCards
        let splitCell = split?.cellAt(xPx: Int32(pointPx.x.rounded(.down)), yPx: Int32(pointPx.y.rounded(.down)),
                                      rule: event.splitCellRule)
        let latticeRow = splitCell?.row ?? Int32((pointPx.y / cellH).rounded(.down))
        let latticeCol = splitCell?.col ?? Int32((pointPx.x / cellW).rounded(.down))
        // Refreshes the snapshot resolvePointerGrid reads.
        let grids = core.getVisibleGridsCached()
        // Under split islands the core resolves from the pixel: a float is
        // drawn in plain cells from where its anchor puts it, on no cell of
        // the map, and is hit by its drawn rect.
        var hit = split.map {
            core.resolvePointerPx(surfaceId: surfaceId, split: $0, pointPx: pointPx, cellW: cellW, cellH: cellH,
                                  requireScrollable: requireScrollable)
        } ?? core.resolvePointerGrid(surfaceId: surfaceId, row: latticeRow, col: latticeCol,
                                     requireScrollable: requireScrollable)
        let followers = drawnFollowerOffsetsPx(cellH: cellH)
        let ranks = followers.isEmpty ? [:] : committedPaintRanks()
        switch resolveDisplacedFollowerHit(
            pointPxY: pointPx.y, cellHeightPx: cellH, globalCol: latticeCol,
            staticGridId: hit?.gridId ?? surfaceId, followers: followers,
            paintRankOf: { ranks[$0] },
            resolveAtY: split.map { split in
                { y, excluded in
                    core.resolvePointerPx(surfaceId: self.surfaceId, split: split,
                                          pointPx: CGPoint(x: pointPx.x, y: y), cellW: cellW, cellH: cellH,
                                          requireScrollable: requireScrollable, excluding: excluded)
                }
            },
            resolveExcluding: { row, col, excluded in
                core.resolvePointerGrid(surfaceId: self.surfaceId, row: row, col: col,
                                        requireScrollable: requireScrollable, excluding: excluded)
            }
        ) {
        case let .follower(gridId, row, col)?:
            ZonvieCore.appLog("[hitTest] surface=\(surfaceId) displaced follower gridId=\(gridId) row=\(row) col=\(col)")
            return (gridId, row, col)
        case let .uncovered(under)?:
            hit = under
        case nil:
            break
        }
        let target = hit?.gridId ?? surfaceId
        if let splitCell, target == surfaceId {
            ZonvieCore.appLog("[hitTest] surface=\(surfaceId) split root row=\(splitCell.row) col=\(splitCell.col) px=(\(Int(pointPx.x.rounded(.down))),\(Int(pointPx.y.rounded(.down))))")
            return (target, splitCell.row, splitCell.col)
        }
        guard let info = grids.first(where: { $0.gridId == target }) else {
            return hit.map { ($0.gridId, $0.row, $0.col) } ?? (surfaceId, latticeRow, latticeCol)
        }
        // A window named for a pixel in its card's padding: its edge cell.
        let cell = pointerCell(pointPx: splitWindowPointerPx(pointPx, gridId: target, event: event, split: split),
                               cellW: cellW, cellH: cellH, grid: info,
                               scrollOffsetPx: drawnScrollOffsetPx(target, cellH: cellH))
        ZonvieCore.appLog("[hitTest] surface=\(surfaceId) gridId=\(target) row=\(cell.row) col=\(cell.col) px=(\(Int(pointPx.x.rounded(.down))),\(Int(pointPx.y.rounded(.down))))")
        return (target, cell.row, cell.col)
    }

    /// The pinned grid at its CURRENT drawn placement, for the drag and
    /// release after a press, so a float that moves mid-drag keeps receiving
    /// the cells under the pointer. A follower is drawn displaced bodily and
    /// has no ease of its own to undo. A grid that has gone falls back to this
    /// surface's root in surface cells, never the window under the pointer.
    ///
    /// Pre: `event` reports where the pointer has gone (a drag, a release).
    /// `rootDrag` is the press's when it chose grid 1 under split islands
    /// (splitRootDragBegin), all zero otherwise.
    func rebasePointerTarget(
        pointPx: CGPoint, cellW: CGFloat, cellH: CGFloat, pinned: Int64, event: PointerCellEvent,
        rootDrag: zonvie_split_drag
    ) -> (gridId: Int64, row: Int32, col: Int32) {
        assert(event.splitCellRule == .position)
        guard let core, cellW > 0, cellH > 0 else { return (surfaceId, 0, 0) }
        // A drag pinned to grid 1 under split islands: a pressed separator
        // or statusline moves a cell per cell the pointer has travelled
        // since the press, whatever the layout has become (the core's rule,
        // zonvie_split_map_drag_cell_at); any other cell is the pixel's
        // position on the map.
        if pinned == surfaceId, let split = committedSplitCards {
            let cell = split.dragCellAt(rootDrag, xPx: Int32(pointPx.x.rounded(.down)), yPx: Int32(pointPx.y.rounded(.down)))
            return (surfaceId, cell.row, cell.col)
        }
        guard let info = core.getVisibleGridsCached().first(where: { $0.gridId == pinned }) else {
            if let splitCell = splitRootCellAt(pointPx, event: event) { return (surfaceId, splitCell.row, splitCell.col) }
            return (surfaceId, Int32((pointPx.y / cellH).rounded(.down)), Int32((pointPx.x / cellW).rounded(.down)))
        }
        let displacedPx = drawnFollowerOffsetsPx(cellH: cellH)[pinned] ?? 0
        // A split window's cell runs on past its layer, so Neovim scrolls a
        // drag that leaves the window. The padding and the slack of the
        // window's own card are not past it: a press there named the edge
        // cell, and a drag resting there or its release must name it too.
        let at = splitWindowPointerPx(pointPx, gridId: pinned, event: event, split: committedSplitCards)
        let cell = pointerCell(pointPx: CGPoint(x: at.x, y: at.y - displacedPx), cellW: cellW, cellH: cellH,
                               grid: info, scrollOffsetPx: displacedPx != 0 ? 0 : drawnScrollOffsetPx(pinned, cellH: cellH))
        return (pinned, cell.row, cell.col)
    }

    /// Split islands: the pixel to read split window `gridId`'s cell at for
    /// `event` at `pointPx`, by the core's rule (SplitCards.windowPointerPx).
    /// `pointPx` itself without a split layout and for a grid that is no
    /// split window (a float, grid 1).
    private func splitWindowPointerPx(
        _ pointPx: CGPoint, gridId: Int64, event: PointerCellEvent, split: GridSurfaceRenderer.SplitCards?
    ) -> CGPoint {
        guard let at = split?.windowPointerPx(
            gridId: gridId, xPx: Int32(pointPx.x.rounded(.down)), yPx: Int32(pointPx.y.rounded(.down)),
            rule: event.splitCellRule) else { return pointPx }
        return CGPoint(x: CGFloat(at.x), y: CGFloat(at.y))
    }

    /// The cell `pointPx` names in `grid`. In its own font it is measured from
    /// the committed layer's origin (a scale_view float may sit off the global
    /// lattice); on the global font, from the cell position the core reports.
    private func pointerCell(
        pointPx: CGPoint, cellW: CGFloat, cellH: CGFloat, grid: ZonvieCore.GridInfo,
        scrollOffsetPx: CGFloat
    ) -> (row: Int32, col: Int32) {
        // Under split islands a split sits in its card, off the lattice: its
        // cells count from the committed layer's origin.
        let lattice = (hasSplitLayout ? committedLayerOriginPx(grid.gridId) : nil)
            ?? CGPoint(x: CGFloat(grid.startCol) * cellW, y: CGFloat(grid.startRow) * cellH)
        if let gf = core?.gridCellPx(grid.gridId) {
            let origin = committedLayerOriginPx(grid.gridId) ?? lattice
            return fontGridCellAt(localX: pointPx.x - origin.x, localY: pointPx.y - origin.y,
                                  scrollOffsetPx: scrollOffsetPx, font: gf, cells: committedLayerCells(grid.gridId),
                                  margins: (grid.marginTop, grid.marginBottom))
        }
        return gridCellAt(localX: pointPx.x - lattice.x, localY: pointPx.y - lattice.y,
                          scrollOffsetPx: scrollOffsetPx, cellW: cellW, cellH: cellH, grid: grid)
    }

    /// The GPU objects and font every surface shares.
    var sharedResources: SharedRenderResources {
        preconditionFailure("GridInputView subclasses provide their shared resources")
    }

    var backingScale: CGFloat { window?.backingScaleFactor ?? surfaceFallbackBackingScale }

    /// The cursor grid's own font, when it has one: the preedit is drawn over
    /// that grid's cells and must match them.
    private var imeCursorGridFont: GridFontPx? {
        guard let core else { return nil }
        return core.gridCellPx(core.getCursorPositionNonBlocking().gridId)
    }

    var imePreeditFont: NSFont {
        let shared = sharedResources
        if let gf = imeCursorGridFont, let font = shared.atlas.slotFont(fontId: gf.fontId) {
            return font as NSFont
        }
        return NSFont(name: shared.currentFontName, size: shared.currentPointSize)
            ?? NSFont.monospacedSystemFont(ofSize: shared.currentPointSize, weight: .regular)
    }

    var imePreeditCellSize: CGSize {
        let shared = sharedResources
        let scale = backingScale
        let gf = imeCursorGridFont
        return CGSize(width: (gf.map { CGFloat($0.cellWidthPx) } ?? CGFloat(shared.cellWidthPx)) / scale,
                      height: (gf.map { CGFloat($0.cellHeightPx) } ?? CGFloat(shared.cellHeightPx)) / scale)
    }

    var imePreeditContainer: NSView { self }

    /// The cursor's cell in view points, or nil when this surface does not
    /// draw the cursor. The overlay and the candidate window both come from
    /// here, so they cannot disagree about whose cursor it is.
    ///
    /// Measured as the pointer measures a cell (pointerCell): from the
    /// committed layer's origin in the grid's own font, else the lattice cell
    /// the core reports, displaced by what the frame drew the grid with. The
    /// candidate window then sits on the row the pointer would name.
    func imeCursorRectInView() -> NSRect? {
        guard let core else { return nil }
        let cursor = core.getCursorPositionNonBlocking()
        guard cursor.row >= 0, cursor.col >= 0, core.showingSurfaceId(for: cursor.gridId) == surfaceId,
              let g = pointerGeometry(at: .zero) else { return nil }
        let grid = cursor.gridId
        let gf = core.gridCellPx(grid)
        let cellW = gf.map { CGFloat($0.cellWidthPx) } ?? g.cellW
        let cellH = gf.map { CGFloat($0.cellHeightPx) } ?? g.cellH
        // Under split islands the map places a cell of a split window or of
        // grid 1 (the cmdline, off the lattice by the cards above it). A
        // grid in its own font is laid out in that font's cells.
        var topLeft = gf == nil ? splitCellPx(gridId: grid, row: cursor.row, col: cursor.col) : nil
        if topLeft == nil {
            var origin = committedLayerOriginPx(grid)
            if origin == nil, let info = core.getVisibleGridsCached().first(where: { $0.gridId == grid }) {
                origin = CGPoint(x: CGFloat(info.startCol) * g.cellW, y: CGFloat(info.startRow) * g.cellH)
            }
            topLeft = origin.map {
                CGPoint(x: $0.x + CGFloat(cursor.col) * cellW, y: $0.y + CGFloat(cursor.row) * cellH)
            }
        }
        guard let topLeft else { return nil }
        // A follower is drawn displaced bodily and has no ease of its own.
        let drawnDy = drawnFollowerOffsetsPx(cellH: g.cellH)[grid] ?? drawnScrollOffsetPx(grid, cellH: g.cellH)
        return viewRect(
            contentTopLeftPx: CGPoint(x: topLeft.x, y: topLeft.y + drawnDy),
            cellW: cellW, cellH: cellH)
    }

    /// The candidate-window cell when the cursor is not on this surface: the
    /// content's top-left cell.
    func imeFallbackRectInView() -> NSRect {
        guard let g = pointerGeometry(at: .zero) else { return .zero }
        return viewRect(contentTopLeftPx: .zero, cellW: g.cellW, cellH: g.cellH)
    }

    func imePreeditOrigin(preeditHeight: CGFloat) -> CGPoint {
        if let rect = imeCursorRectInView() { return rect.origin }
        let cell = imePreeditCellSize
        return CGPoint(x: contentOriginPt.x + cell.width, y: bounds.height - cell.height - preeditHeight)
    }

    /// A grid another surface shows is placed by that surface, in its own
    /// coordinates, hosted float included: ask it. An external window made key
    /// by Cmd-` does not move Neovim's cursor, so the answer may be the main
    /// window's. The candidate window and the preedit overlay both go there.
    var imeShowingHost: IMEPreeditHost {
        guard let core else { return self }
        let cursor = core.getCursorPositionNonBlocking()
        let showing: GridInputView? = core.externalViewShowing(gridId: cursor.gridId) ?? core.terminalView
        guard cursor.row >= 0, cursor.col >= 0, let showing else { return self }
        return showing
    }

    func imeFirstRect() -> NSRect {
        guard let win = window else { return .zero }
        if let showing = imeShowingHost as? GridInputView, showing !== self {
            return showing.imeFirstRect()
        }
        return win.convertToScreen(convert(imeCursorRectInView() ?? imeFallbackRectInView(), to: nil))
    }

    func imeSendCommitted(_ text: String) { core?.keyInput.sendInput(text, owner: self) }

    // MARK: - Redraw

    /// Until this moment, `occlusionState` may still describe this window as
    /// it stood BEFORE the app ordered another window in front of it.
    private var occlusionSuspectUntil: CFAbsoluteTime = 0

    /// The app just ordered some window in front; this one may now be covered
    /// and does not know it yet. `occlusionState` is published asynchronously
    /// (measured 25-36ms), and meanwhile `currentDrawable` on a covered window
    /// burns its one-second timeout on the MAIN thread
    /// (extfloat_resize_shader_stall). Frames in the next 100ms are skipped
    /// rather than guessed at; a window still visible loses at most that much
    /// animation on a focus change.
    func markOcclusionSuspect() {
        occlusionSuspectUntil = CFAbsoluteTimeGetCurrent() + 0.1
        ZonvieCore.appLog("[occlusion_suspect] \(drawLoopTraceName)")
        // The frames skipped are frames the animation still owes.
        requestRedraw()
    }

    /// Only a window covering all of this one can hide it; holding the frames
    /// on every activation stalled the surface at each `:`. A higher-level
    /// window (a .floating panel) or a child of `front` stays above it.
    func markOcclusionSuspect(ifCoveredBy front: NSWindow) {
        guard let win = window, win.parent !== front, front.level >= win.level else { return }
        if front.frame.contains(win.frame) { markOcclusionSuspect() }
    }

    enum VisibilityGate { case draw, unsettled, hidden }

    /// Whether this surface may draw now. `.unsettled` is checked first: during
    /// it the state `.hidden` reads is the stale one. `unpresentedMayDraw`: a
    /// surface with nothing on screen yet draws unless miniaturized, since
    /// occlusionState lags a window just ordered in.
    func visibilityGate(unpresentedMayDraw: Bool) -> VisibilityGate {
        if unpresentedMayDraw, window?.isMiniaturized != true { return .draw }
        if CFAbsoluteTimeGetCurrent() < occlusionSuspectUntil { return .unsettled }
        if let win = window, win.isMiniaturized || !win.occlusionState.contains(.visible) { return .hidden }
        return .draw
    }

    /// DrawLoopIdleCounter counts idle frames, SurfaceDrawLoopHost switches
    /// the mode; each surface decides when a frame was idle.
    var drawLoopIdleCounter = DrawLoopIdleCounter()
    let drawLoopClock = SurfaceDrawLoopClock()
    var drawLoopTraceName: String { "main" }
    var isPictureSliding: Bool { false }

    /// Whether this surface committed content within `withinNs`.
    func hadRecentCommit(withinNs: UInt64) -> Bool { false }

    /// Called from draw() early-return paths when no rendering was needed.
    func notifyDrawIdle() {
        // `heldActive`: while a synthesized key repeat is armed, the draw loop
        // is its clock and must never stop, even on frames with nothing to
        // render (holding j at the end of the buffer).
        if drawLoopIdleCounter.noteIdle(
            hadRecentCommit: hadRecentCommit(withinNs: 50_000_000),
            heldActive: core?.keyInput.synthesisHeld(by: self) == true,
            framePeriod: drawLoopClock.framePeriod
        ) {
            deactivateSurfaceDrawLoop()
        }
    }

    /// A hidden frame parks the loop, except while a synthesized key repeat is
    /// armed: its safety tick runs at the top of draw(). Showing the window
    /// repaints it, which re-activates the loop.
    func parkDrawLoopWhenHidden() {
        if core?.keyInput.synthesisHeld(by: self) != true {
            deactivateSurfaceDrawLoop()
        }
    }

    /// Called from draw() when actual rendering proceeds.
    func notifyDrawActive() {
        drawLoopIdleCounter.noteActive()
    }

    /// Coalesces setNeedsDisplay to once per runloop tick, unioning rects.
    let redrawScheduler = SurfaceRedrawScheduler()

    func requestRedraw(_ rect: NSRect? = nil) {
        // The input trace's request_redraw stage is the main window's (a
        // one-shot per keystroke): an external view taking it misattributed
        // the latency of every input the main window then drew.
        if ZonvieCore.appLogEnabled, surfaceId == 1, let inputTrace = core?.currentInputTraceSnapshot(),
           inputTrace.seq != 0, inputTrace.sentNs != 0,
           inputTrace.lastRequestRedrawLoggedSeq != inputTrace.seq
        {
            let nowNs = zonvie_core_perf_now_ns()
            let deltaUs = max(Int64(0), (nowNs - inputTrace.sentNs) / 1_000)
            ZonvieCore.appLogPerf("[perf_input] seq=\(inputTrace.seq) stage=request_redraw delta_us=\(deltaUs)")
            core?.markInputTraceRequestRedrawLogged(seq: inputTrace.seq)
        }
        let geometry = currentRedrawGeometry()
        redrawScheduler.requestRedraw(rect: rect, bounds: geometry.bounds, window: geometry.window) { [weak self] redrawRect in
            guard let self else { return }
            // The running loop draws every refresh without being asked, and a
            // view marked every frame has AppKit hold key events until the next
            // refresh.
            guard !self.drawLoopClock.isRunning else {
                self.redrawScheduler.didDrawFrame()
                return
            }
            if ZonvieCore.appLogEnabled {
                ZonvieCore.appLog("setNeedsDisplay(out): surface=\(self.surfaceId) r=\(String(describing: redrawRect)) bounds=\(self.bounds)")
            }
            self.setNeedsDisplay(redrawRect)
        }
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        if core?.terminalView === self { core?.snapMainWindowAfterLiveResize() }
        activateSurfaceDrawLoop()
        requestRedraw()
    }

    // A view leaving its window (tab or window closed, maybe with a key still
    // held) stops the repeat-pacing display link, which releases its extra
    // retain, and parks its draw loop; the main view used to leave the loop
    // running.
    /// The AppKit geometry the redraw path reads. Row callbacks request
    /// redraws on the core thread, where AppKit must not be touched, so the
    /// main thread snapshots it here whenever it can change.
    struct RedrawGeometry {
        var scale: CGFloat = surfaceFallbackBackingScale
        var flipped = false
        var bounds: NSRect = .zero
        weak var window: NSWindow?
    }
    /// Protected by `redrawGeometryLock`; written on the main thread only.
    private var redrawGeometry = RedrawGeometry()
    private let redrawGeometryLock = NSLock()

    private func refreshRedrawGeometry() {
        dispatchPrecondition(condition: .onQueue(.main))
        let measured = RedrawGeometry(
            scale: window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? surfaceFallbackBackingScale,
            flipped: isFlipped,
            bounds: bounds,
            window: window
        )
        redrawGeometryLock.lock()
        redrawGeometry = measured
        redrawGeometryLock.unlock()
    }

    func currentRedrawGeometry() -> RedrawGeometry {
        redrawGeometryLock.lock()
        defer { redrawGeometryLock.unlock() }
        return redrawGeometry
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refreshRedrawGeometry()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshRedrawGeometry()
        applyAlwaysScrollbarVisibility()
        guard window == nil else { return }
        deactivateSurfaceDrawLoop()
        drawLoopClock.invalidate()
        core?.keyInput.disarmIfHeld(by: self, reason: "view detached from window")
    }

    override func layout() {
        super.layout()
        refreshRedrawGeometry()
        layoutScrollbar()
    }

    // MARK: - Pointer

    /// Where this surface's grid content begins, in view points from the
    /// top-left: a decorated surface's inset (the cmdline icon and padding),
    /// zero otherwise. The draw maps content through
    /// MTLViewport(origin: this * scale); the pointer and the IME measure
    /// from the same point, so they name the same cell.
    var contentOriginPt: CGPoint { CGPoint(x: gridInsetsPt.left, y: gridInsetsPt.top) }

    /// Points of the drawable left of, right of, above and below the grid,
    /// covered by a translucent sidebar, titlebar tabs or the island margin.
    /// The drawable (and the custom shader) spans the whole view; Neovim's
    /// grid gets the rest.
    var gridInsetsPt: (left: CGFloat, right: CGFloat, top: CGFloat, bottom: CGFloat) = (0, 0, 0, 0) {
        didSet {
            guard gridInsetsPt != oldValue else { return }
            gridInsetsDidChange()
        }
    }

    /// Points the sidebar covers at the right edge: the scrollbar stays beside
    /// the visible sidebar, not the grid, which keeps a fixed width mid-slide.
    var scrollbarInsetRightPt: CGFloat = 0 {
        didSet { if scrollbarInsetRightPt != oldValue { layoutScrollbarFrame() } }
    }

    /// Points an editor card keeps the scrollbar in from the view's edges,
    /// on top of `scrollbarInsetRightPt`: the scroller runs along the card's
    /// right edge, inside it. Zero without a card.
    var scrollbarCardInsetsPt: (right: CGFloat, top: CGFloat, bottom: CGFloat) = (0, 0, 0) {
        didSet { if scrollbarCardInsetsPt != oldValue { layoutScrollbarFrame() } }
    }

    /// The main surface relays the insets to its renderer and Neovim.
    func gridInsetsDidChange() {}

    /// The drawable's height from the current bounds, the same formula the
    /// drawable is sized with: the stored drawableSize can lag behind bounds
    /// during a resize.
    private var drawableHeightPx: CGFloat {
        CGFloat(max(1, Int((bounds.height * backingScale).rounded(.toNearestOrAwayFromZero))))
    }

    /// A view point's position in content pixels from the top-left.
    func surfacePointPx(atViewPoint location: CGPoint) -> CGPoint {
        let scale = backingScale
        let origin = contentOriginPt
        // NSView is bottom-origin; the drawable is top-origin.
        return CGPoint(x: (location.x - origin.x) * scale,
                       y: drawableHeightPx - (location.y + origin.y) * scale)
    }

    /// The inverse of surfacePointPx for a cell: the view rect of the cell
    /// whose top-left is `topLeftPx` in content pixels.
    func viewRect(contentTopLeftPx topLeftPx: CGPoint, cellW: CGFloat, cellH: CGFloat) -> NSRect {
        let scale = backingScale
        let origin = contentOriginPt
        return NSRect(x: origin.x + topLeftPx.x / scale,
                      y: (drawableHeightPx - topLeftPx.y - cellH) / scale - origin.y,
                      width: cellW / scale, height: cellH / scale)
    }

    /// A view point in the drawable's pixel space, with the cell grid it is
    /// read against.
    struct PointerGeometry {
        var pointPx: CGPoint
        var cellW: CGFloat
        var cellH: CGFloat
    }

    /// Where a view point lands in the core's cell grid: the integer cell size
    /// the core lays out with, so every surface divides the same pixel by the
    /// same cell. Shared by the hit test and the drag, so a press and the drag
    /// that follows it agree about the column. nil before the font has metrics.
    func pointerGeometry(at point: CGPoint) -> PointerGeometry? {
        let shared = sharedResources
        let cw = shared.cellWidthPx
        let ch = shared.cellHeightPx
        guard cw > 0, ch > 0 else { return nil }
        return PointerGeometry(
            pointPx: surfacePointPx(atViewPoint: point),
            cellW: CGFloat(max(1, Int(cw.rounded(.toNearestOrAwayFromZero)))),
            cellH: CGFloat(max(1, Int(ch.rounded(.toNearestOrAwayFromZero)))))
    }

    /// The cell a click at `location` (view points) would name, ease undone:
    /// hovering read the drawn row, so mid-ease the hand showed over a row a
    /// click missed.
    func urlHoverCell(at location: CGPoint) -> (gridId: Int64, row: Int32, col: Int32)? {
        hitTestGrid(at: location, event: .hover)
    }

    /// One area over the bounds serves the URL hand and the scrollbar hover;
    /// AppKit asks for it on geometry changes, so it is not rebuilt per layout.
    private var urlTrackingArea: NSTrackingArea?
    /// The shape last set over this surface; the cursor is set only when it
    /// changes.
    private var pointerShape = PointerShape.arrow

    private func setPointerShape(_ shape: PointerShape) {
        guard shape != pointerShape else { return }
        if shape.divider != pointerShape.divider {
            ZonvieCore.appLog("[cursor] split divider: \(shape.divider)")
        }
        pointerShape = shape
        shape.cursor.set()
    }

    /// The divider `drag` moves, by the core's rule (zonvie_split_drag_divider).
    private static func splitDivider(of drag: zonvie_split_drag) -> SplitDivider {
        withUnsafePointer(to: drag) { SplitDivider(rawValue: zonvie_split_drag_divider($0)) ?? .none }
    }

    /// The divider the press this surface holds drags, until its release;
    /// none with no press held and for a press that moves none.
    private var heldDivider: SplitDivider {
        pressGridId == surfaceId ? Self.splitDivider(of: pressRootDrag) : .none
    }

    /// The shape of the pointer resting at `event`'s location, by what a
    /// press there would do (PointerShape.resting): under split islands the
    /// resize arrow where it would drag a divider, by the press's own steps
    /// (the hit test, then the drag it begins on grid 1; include/zonvie_core.h,
    /// zonvie_split_drag_divider), else the hand over a URL, else the arrow.
    /// The hit test is the one the URL hover makes; no map, no divider.
    /// Returns the cell the pointer rests on, the one a press there names.
    @discardableResult
    private func updateRestingPointerShape(with event: NSEvent) -> (gridId: Int64, row: Int32, col: Int32)? {
        guard let core else { return nil }
        let location = convert(event.locationInWindow, from: nil)
        guard let cell = urlHoverCell(at: location) else { return nil }
        var divider = SplitDivider.none
        if cell.gridId == surfaceId, hasSplitLayout, let g = pointerGeometry(at: location) {
            divider = Self.splitDivider(of: splitRootDragBegin(g.pointPx))
            // A press here may be another view's (the scroller, the sidebar,
            // the title bar over this one): asked only over a divider, where
            // the answer matters.
            if divider != .none, !pressReachesSelf(event) { divider = .none }
        }
        setPointerShape(.resting(divider: divider,
                                 hasURL: core.cellHasURL(gridId: cell.gridId, row: cell.row, col: cell.col)))
        return cell
    }

    /// The shape after a divider drag's release at `event`'s location: what
    /// the pointer rests on inside the view, the arrow outside it.
    private func restorePointerShapeAfterDrag(_ event: NSEvent) {
        if tracksURLHover, bounds.contains(convert(event.locationInWindow, from: nil)) {
            updateRestingPointerShape(with: event)
        } else {
            setPointerShape(.arrow)
        }
    }

    /// Whether a press at `event`'s location is this view's own mouseDown.
    private func pressReachesSelf(_ event: NSEvent) -> Bool {
        guard let frameView = window?.contentView?.superview else { return true }
        return frameView.hitTest(event.locationInWindow) === self
    }

    // Entered/exited too: a hand set over a URL stayed when the pointer left
    // for another window, which sets no cursor of its own there.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = urlTrackingArea { removeTrackingArea(existing) }
        urlTrackingArea = nil
        guard tracksURLHover || hoverScrollbarEnabled else { return }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        urlTrackingArea = area
    }

    /// Whether this surface shows the hand over a URL.
    var tracksURLHover: Bool { true }

    override func mouseEntered(with event: NSEvent) {
        if event.trackingArea === urlTrackingArea, hoverScrollbarEnabled {
            updateScrollbarHover(overStrip: pointerIsOverScrollbarStrip(event))
            updateHorizontalScrollbarHover(with: event)
        }
        super.mouseEntered(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        if hoverScrollbarEnabled {
            updateScrollbarHover(overStrip: pointerIsOverScrollbarStrip(event))
            updateHorizontalScrollbarHover(with: event)
        }
        guard tracksURLHover else { return }
        let cell = updateRestingPointerShape(with: event)
        // 'mousemoveevent': motion with no button held, on the cell a press
        // would name. Not over chrome lying on this view (the scroller, the
        // sidebar, the title bar); the core drops it while the option is off
        // and for a cell it already sent.
        if let core, let cell, pressGridId == nil, pressReachesSelf(event) {
            core.sendMouseMove(modifier: neovimModifierString(event.modifierFlags),
                               gridId: cell.gridId, row: cell.row, col: cell.col)
        }
    }

    override func mouseExited(with event: NSEvent) {
        if event.trackingArea === urlTrackingArea {
            if hoverScrollbarEnabled {
                updateScrollbarHover(overStrip: false)
                updateHorizontalScrollbarHover(with: nil)
            }
            // A divider being dragged keeps its resize arrow past the view's
            // edge, until the release.
            if heldDivider == .none { setPointerShape(.arrow) }
        }
        super.mouseExited(with: event)
    }

    // MARK: - File drops

    /// Whether this surface takes file drops at all.
    var acceptsFileDrops: Bool { true }

    /// Whether a drop inserts the paths at the cursor rather than opening
    /// the files. Each surface decides; the rest of a drop is the same.
    var dropInsertsPath: Bool { false }

    /// A buffer surface's rule: when the command line is a separate window
    /// that window is the drop target for it, so a drop here opens. Only when
    /// it is drawn in the main window ([cmdline] external = false) does a drop
    /// while it is up insert.
    final var bufferDropInsertsPath: Bool {
        guard let core else { return false }
        return core.getCurrentMode().withCString {
            zonvie_core_drop_inserts_path($0, strlen($0), core.hasExternalCmdlineWindow, false)
        }
    }

    func registerFileDrops() {
        if acceptsFileDrops { registerForDraggedTypes([.fileURL]) }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard acceptsFileDrops,
              sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self],
                                                      options: [.urlReadingFileURLsOnly: true])
        else { return [] }
        // The dragged item predicts what the drop does. Set on every entry,
        // which also restores the file icon after the external cmdline window
        // swapped the item to text on its way past.
        if dropInsertsPath {
            FileDragFeedback.showPathText(sender, in: self)
        } else {
            FileDragFeedback.showFileIcon(sender, in: self)
        }
        return .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard acceptsFileDrops,
              let urls = sender.draggingPasteboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]
              ) as? [URL],
              !urls.isEmpty,
              let core
        else { return false }
        if dropInsertsPath {
            core.sendInput(urls.map { ZonvieCore.escapePathForCmdline($0.path) }.joined(separator: " "))
        } else {
            core.dropPaths(urls.map { $0.path }, tabPerFile: false)
        }
        return true
    }

    private lazy var ime = IMEPreeditController(host: self)
    private var _inputContext: NSTextInputContext?

    // Nonisolated so the subclasses' nonisolated deinits have one to
    // override; the implicit one here would be main-actor isolated. The
    // scrollbar's hide timer is invalidated to break its run-loop retain.
    nonisolated deinit {
        createdScrollbarController?.invalidate()
        createdHorizontalScrollbarController?.invalidate()
    }

    override var inputContext: NSTextInputContext? {
        if _inputContext == nil {
            _inputContext = NSTextInputContext(client: self)
        }
        return _inputContext
    }

    override var acceptsFirstResponder: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        surfaceCycleInputContextForAppearance(_inputContext, hasMarkedText: hasMarkedText())
    }

    // MARK: - Keys

    // The session's keyDown: keys reach Neovim through the shared repeat
    // synthesis, with this view as the owner whose window and IME state
    // decide when a repeat stops.
    override func keyDown(with event: NSEvent) {
        core?.keyInput.handleGridKeyDown(event, owner: self, traceSurface: surfaceId)
    }

    override func keyUp(with event: NSEvent) {
        core?.keyInput.disarmKeyRepeat(ifHeld: event.keyCode, reason: "keyUp")
        super.keyUp(with: event)
    }

    override func flagsChanged(with event: NSEvent) {
        // Any modifier change invalidates the recorded input (e.g. j -> C-j),
        // which is what a nil `ifHeld` means.
        core?.keyInput.disarmKeyRepeat(ifHeld: nil, reason: "flagsChanged")
        super.flagsChanged(with: event)
    }

    // MARK: - Mouse buttons

    /// The grid a press claimed, kept for its drag and release: Neovim keeps a
    /// drag on the window the press chose, so re-resolving mid-drag switches
    /// coordinate spaces, and a release re-resolved under the pointer ended a
    /// selection dragged out of a float in the window behind it. Windows pins
    /// the same way (app.mouse_press_grid_id). Which presses were sent and
    /// when the claim ends is the core's rule (zonvie_press_claim).
    private var pressClaim = zonvie_press_claim()
    private var pressGridId: Int64?
    /// Split islands: the drag the claiming press began when it chose grid 1
    /// (a separator, a statusline), all zero for any other press.
    private var pressRootDrag = zonvie_split_drag()

    private static func pressButtonCode(_ button: String) -> UInt8 {
        switch button {
        case "left": return 1
        case "right": return 2
        case "middle": return 3
        case "x1": return 4
        default: return 5
        }
    }

    /// The grid and cell a view point names. A float this surface hosts is
    /// drawn above the root, so a press inside it has to name that grid;
    /// naming the root applies the press to the window underneath instead.
    /// `requireScrollable`: a non-scrollable float is transparent to a wheel,
    /// which falls through to the scrollable grid beneath it.
    /// `event` is what asks (a press, the wheel, a hover).
    func hitTestGrid(
        at location: CGPoint, event: PointerCellEvent, requireScrollable: Bool = false
    ) -> (gridId: Int64, row: Int32, col: Int32) {
        guard let g = pointerGeometry(at: location) else { return (surfaceId, 0, 0) }
        return resolvePointerTarget(pointPx: g.pointPx, cellW: g.cellW, cellH: g.cellH,
                                    requireScrollable: requireScrollable, event: event)
    }

    /// The pinned grid at its CURRENT placement, so a grid that moves
    /// mid-drag keeps receiving the cells under the pointer; nil sends nothing.
    /// `cellEvent` is the drag or the release.
    func rebaseToPinnedGrid(
        _ event: NSEvent, pinned: Int64, cellEvent: PointerCellEvent
    ) -> (gridId: Int64, row: Int32, col: Int32)? {
        guard let g = pointerGeometry(at: convert(event.locationInWindow, from: nil)) else { return nil }
        return rebasePointerTarget(pointPx: g.pointPx, cellW: g.cellW, cellH: g.cellH, pinned: pinned,
                                   event: cellEvent, rootDrag: pressRootDrag)
    }

    private var scrollTargetLock = ScrollTargetLock()

    override func scrollWheel(with event: NSEvent) {
        guard let scroll = core?.scrollModel else { return }
        let location = convert(event.locationInWindow, from: nil)
        scroll.handleGridScrollWheel(
            event, lock: &scrollTargetLock, scale: backingScale, logTag: "scroll surface=\(surfaceId)",
            resolve: { hitTestGrid(at: location, event: .wheel, requireScrollable: $0) },
            // The draw propagates the shader uniforms (updateScrollShaderOffset
            // runs before every draw), and handleScrollInput wakes the draw
            // loop of the view showing the target grid.
            afterPrecise: { _ in requestRedraw() })
    }

    /// Send one button event to Neovim: a press resolves and pins its grid,
    /// the drag and release that follow stay on it.
    func sendGridMouseEvent(button: String, action: String, event: NSEvent) {
        guard let core else { return }
        let target: (gridId: Int64, row: Int32, col: Int32)
        let code = Self.pressButtonCode(button)
        if action == "press" {
            let location = convert(event.locationInWindow, from: nil)
            let hit = hitTestGrid(at: location, event: .press)
            if zonvie_core_press_claim_press(&pressClaim, code) {
                pressGridId = hit.gridId
                pressRootDrag = hit.gridId == surfaceId
                    ? pointerGeometry(at: location).map { splitRootDragBegin($0.pointPx) } ?? zonvie_split_drag()
                    : zonvie_split_drag()
                // The drag this press began decides the shape until its
                // release: its divider's arrow, and none left from a layout
                // that has changed under the resting pointer.
                if let shape = PointerShape.dragging(heldDivider) {
                    setPointerShape(shape)
                } else if pointerShape.divider != .none {
                    setPointerShape(.arrow)
                }
            }
            target = hit
        } else {
            var pinned = pressGridId
            if action == "release" {
                let dragged = heldDivider
                let r = UInt32(zonvie_core_press_claim_release(&pressClaim, code))
                if r & ZONVIE_PRESS_RELEASE_ENDS != 0 {
                    pressGridId = nil
                    // A divider drag has ended: the shape is again that of
                    // what the pointer rests on, without waiting for a move.
                    if dragged != .none { restorePointerShapeAfterDrag(event) }
                }
                // Its press never reached Neovim.
                if r & ZONVIE_PRESS_RELEASE_SEND == 0 { pinned = nil }
            }
            guard let pinned,
                  let rebased = rebaseToPinnedGrid(event, pinned: pinned,
                                                   cellEvent: action == "release" ? .release : .drag)
            else { return }
            target = rebased
        }
        core.sendMouseInput(button: button, action: action, modifier: neovimModifierString(event.modifierFlags),
                            gridId: target.gridId, row: target.row, col: target.col)
    }

    // Every press takes first responder, so keys follow the grid clicked;
    // the main surface used to take it on the left button only.
    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        window?.makeFirstResponder(self)
        sendGridMouseEvent(button: "left", action: "press", event: event)
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        sendGridMouseEvent(button: "left", action: "release", event: event)
    }

    override func mouseDragged(with event: NSEvent) {
        super.mouseDragged(with: event)
        sendGridMouseEvent(button: "left", action: "drag", event: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        super.rightMouseDown(with: event)
        window?.makeFirstResponder(self)
        sendGridMouseEvent(button: "right", action: "press", event: event)
    }

    override func rightMouseUp(with event: NSEvent) {
        super.rightMouseUp(with: event)
        sendGridMouseEvent(button: "right", action: "release", event: event)
    }

    override func rightMouseDragged(with event: NSEvent) {
        super.rightMouseDragged(with: event)
        sendGridMouseEvent(button: "right", action: "drag", event: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        super.otherMouseDown(with: event)
        window?.makeFirstResponder(self)
        if let btn = surfaceOtherMouseButtonName(event.buttonNumber) {
            sendGridMouseEvent(button: btn, action: "press", event: event)
        }
    }

    override func otherMouseUp(with event: NSEvent) {
        super.otherMouseUp(with: event)
        if let btn = surfaceOtherMouseButtonName(event.buttonNumber) {
            sendGridMouseEvent(button: btn, action: "release", event: event)
        }
    }

    override func otherMouseDragged(with event: NSEvent) {
        super.otherMouseDragged(with: event)
        if let btn = surfaceOtherMouseButtonName(event.buttonNumber) {
            sendGridMouseEvent(button: btn, action: "drag", event: event)
        }
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        ime.insertText(string)
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        ime.setMarkedText(string, selectedRange: selectedRange)
    }

    func unmarkText() {
        ime.unmarkText()
    }

    func markedRange() -> NSRange { ime.markedRange }

    func selectedRange() -> NSRange { ime.selectedRange }

    func hasMarkedText() -> Bool { ime.hasMarkedText }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] { ime.validAttributes }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        return nil
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        return ime.firstRect()
    }

    func characterIndex(for point: NSPoint) -> Int {
        return 0
    }

    /// Unbound key commands from interpretKeyEvents are swallowed. Passing
    /// them up the responder chain beeps.
    override func doCommand(by selector: Selector) {}

    // --- Scrollbar ---


    private func makeScroller(horizontal: Bool) -> SurfaceScroller {
        let scroller = SurfaceScroller(horizontal: horizontal)
        scroller.scrollerStyle = .legacy
        scroller.controlSize = .regular
        scroller.knobProportion = 0.2  // Initial value
        scroller.isEnabled = true
        scroller.alphaValue = 0.0  // Hidden initially
        scroller.target = self
        scroller.action = #selector(scrollerDidScroll(_:))
        return scroller
    }

    lazy var verticalScroller: SurfaceScroller = makeScroller(horizontal: false)
    /// The bar under the grid ([scrollbar] horizontal), for the sideways
    /// view of a 'nowrap' window.
    lazy var horizontalScroller: SurfaceScroller = makeScroller(horizontal: true)
    private var createdHorizontalScrollbarController: SurfaceScrollbarController?
    var horizontalScrollbarController: SurfaceScrollbarController {
        if let controller = createdHorizontalScrollbarController { return controller }
        let controller = SurfaceScrollbarController(
            scroller: horizontalScroller, surfaceId: surfaceId, core: { [weak self] in self?.core })
        createdHorizontalScrollbarController = controller
        return controller
    }

    /// Whether this surface has the horizontal bar and its strip.
    var hostsHorizontalScrollbar: Bool {
        hostsScrollbar && ZonvieConfig.shared.scrollbar.horizontal
    }

    /// Points the horizontal scroller keeps in from the view's left, right
    /// and bottom edges: it lies in the strip under the grid, as wide as the
    /// grid. Set by whoever lays the grid out.
    var horizontalScrollbarInsetsPt: (left: CGFloat, right: CGFloat, bottom: CGFloat) = (0, 0, 0) {
        didSet { if horizontalScrollbarInsetsPt != oldValue { layoutScrollbarFrame() } }
    }

    /// The horizontal scroller's frame in a view of `bounds` (bottom-origin).
    /// Pure. Post: inside `bounds`, `thickness` high, never negative wide.
    static func horizontalScrollerFrame(
        bounds: CGSize, insets: (left: CGFloat, right: CGFloat, bottom: CGFloat), thickness: CGFloat
    ) -> NSRect {
        NSRect(x: insets.left, y: insets.bottom,
               width: max(0, bounds.width - insets.left - insets.right), height: thickness)
    }
    // Created on first use, never from deinit: forming `[weak self]` while
    // self is deallocating traps.
    private var createdScrollbarController: SurfaceScrollbarController?
    var scrollbarController: SurfaceScrollbarController {
        if let controller = createdScrollbarController { return controller }
        let controller = SurfaceScrollbarController(
            scroller: verticalScroller, surfaceId: surfaceId, core: { [weak self] in self?.core })
        createdScrollbarController = controller
        return controller
    }

    /// Whether this surface has a scrollbar at all.
    var hostsScrollbar: Bool { true }

    /// Add the scroller, hidden until a viewport shows there is something to
    /// scroll -- or shown at once in "always" mode. The views answered this
    /// differently: one added it even when disabled and left it hit-testable
    /// at alpha 0 until the first update.
    func installScrollbar() {
        let config = ZonvieConfig.shared.scrollbar
        guard config.enabled, hostsScrollbar else { return }
        for scroller in installedScrollers {
            addSubview(scroller)
            scroller.isHidden = !config.isAlways
            scroller.alphaValue = config.isAlways ? CGFloat(config.opacity) : 0.0
        }
    }

    /// The scrollers this surface shows: the vertical one, and the
    /// horizontal one when configured.
    private var installedScrollers: [SurfaceScroller] {
        hostsHorizontalScrollbar ? [verticalScroller, horizontalScroller] : [verticalScroller]
    }

    /// Re-apply "always" visibility when the view (re)joins a window.
    func applyAlwaysScrollbarVisibility() {
        let config = ZonvieConfig.shared.scrollbar
        guard config.enabled, hostsScrollbar, config.isAlways else { return }
        for scroller in installedScrollers {
            scroller.isHidden = false
            scroller.alphaValue = CGFloat(config.opacity)
        }
    }

    /// Lay the scroller out, only where there is one: the main surface used
    /// to create and place it with the scrollbar turned off.
    func layoutScrollbar() {
        guard ZonvieConfig.shared.scrollbar.enabled, hostsScrollbar else { return }
        layoutScrollbarFrame()
    }

    /// Move the knob after a drawn frame.
    func updateScrollbarIfNeeded() {
        guard hostsScrollbar else { return }
        scrollbarController.update()
        if hostsHorizontalScrollbar { horizontalScrollbarController.update() }
    }

    /// The scrollbar strip's right edge, in view points from the left.
    private var scrollbarStripRightPt: CGFloat {
        bounds.width - scrollbarInsetRightPt - scrollbarCardInsetsPt.right
    }

    /// Pin the scroller to the right edge, full height; inside an editor
    /// card, to the card's.
    func layoutScrollbarFrame() {
        let scrollerWidth = ZonvieConfig.ScrollbarConfig.scrollerWidthPt
        let card = scrollbarCardInsetsPt
        verticalScroller.frame = NSRect(
            x: scrollbarStripRightPt - scrollerWidth,
            y: card.bottom,
            width: scrollerWidth,
            height: max(0, bounds.height - card.top - card.bottom)
        )
        guard hostsHorizontalScrollbar else { return }
        horizontalScroller.frame = Self.horizontalScrollerFrame(
            bounds: bounds.size, insets: horizontalScrollbarInsetsPt, thickness: scrollerWidth)
    }

    func showScrollbar() {
        scrollbarController.show()
    }

    func hideScrollbar() {
        scrollbarController.hide()
    }

    /// Whether the pointer was last seen over the scrollbar strip.
    private var pointerOverScrollbarStrip = false
    /// Whether the pointer was last seen over the horizontal bar's strip.
    private var pointerOverHorizontalScrollbarStrip = false

    /// The vertical bar's hover rule (updateScrollbarHover) for the
    /// horizontal one, over its own strip.
    private func updateHorizontalScrollbarHover(with event: NSEvent?) {
        guard hostsHorizontalScrollbar else { return }
        let over = event.map { horizontalScroller.frame.contains(convert($0.locationInWindow, from: nil)) } ?? false
        if over {
            pointerOverHorizontalScrollbarStrip = true
            horizontalScrollbarController.show()
            return
        }
        guard pointerOverHorizontalScrollbarStrip else { return }
        pointerOverHorizontalScrollbarStrip = false
        if !ZonvieConfig.shared.scrollbar.isScroll {
            horizontalScrollbarController.hide()
        }
    }

    /// Whether this surface shows its scrollbar on hover.
    var hoverScrollbarEnabled: Bool {
        let config = ZonvieConfig.shared.scrollbar
        return config.enabled && config.isHover && hostsScrollbar
    }

    /// Whether the pointer is over the strip the scrollbar occupies.
    private func pointerIsOverScrollbarStrip(_ event: NSEvent) -> Bool {
        let locationInView = convert(event.locationInWindow, from: nil)
        let scrollerWidth = ZonvieConfig.ScrollbarConfig.scrollerWidthPt
        let right = scrollbarStripRightPt
        return locationInView.x >= right - scrollerWidth && locationInView.x < right
    }

    /// Show and hide only on the pointer crossing the strip, and never hide a
    /// bar "scroll" mode showed: its own delay hides it. Windows'
    /// scrollbar.hover/leave rule. Every move over the strip re-shows, or a
    /// "scroll" mode delay would fade the bar under a pointer resting on it.
    private func updateScrollbarHover(overStrip: Bool) {
        if overStrip {
            pointerOverScrollbarStrip = true
            showScrollbar()
            return
        }
        guard pointerOverScrollbarStrip else { return }
        pointerOverScrollbarStrip = false
        if !ZonvieConfig.shared.scrollbar.isScroll {
            hideScrollbar()
        }
    }

    @objc func scrollerDidScroll(_ sender: NSScroller) {
        if sender === horizontalScroller {
            horizontalScrollbarController.scrollerDidScroll(sender)
        } else {
            scrollbarController.scrollerDidScroll(sender)
        }
    }
}

extension PointerShape {
    /// The system cursor for the shape. Pure.
    var cursor: NSCursor {
        switch self {
        case .arrow: return .arrow
        case .hand: return .pointingHand
        case .columnResize: return .resizeLeftRight
        case .rowResize: return .resizeUpDown
        }
    }
}

// MARK: - Shared IME preedit handling

/// View-specific bits the shared IME controller needs. Implemented by the main
/// terminal view and each external-window grid view so both share one
/// NSTextInputClient implementation.
protocol IMEPreeditHost: AnyObject {
    /// Core handle used to route preedit/commit through the inline-extmark path.
    var imeCore: ZonvieCore? { get }
    /// Font used to draw the fallback preedit overlay.
    var imePreeditFont: NSFont { get }
    /// Cell size in points (width, height) for overlay layout.
    var imePreeditCellSize: CGSize { get }
    /// View the preedit overlay is added to as a subview.
    var imePreeditContainer: NSView { get }
    /// Overlay frame origin (container-local). `preeditHeight` is the overlay's
    /// own height, for the top-left fallback when no cursor position is known.
    func imePreeditOrigin(preeditHeight: CGFloat) -> CGPoint
    /// The host whose surface shows Neovim's cursor; the overlay is placed there.
    var imeShowingHost: IMEPreeditHost { get }
    /// Candidate-window rect in screen coordinates.
    func imeFirstRect() -> NSRect
    /// Send committed (final) IME text to Neovim.
    func imeSendCommitted(_ text: String)
}

/// Shared IME composition handling for the main grid and external windows.
/// Prefers the core's inline-extmark preedit (which shifts following buffer
/// text); falls back to a floating overlay when the core declines (e.g. cmdline).
final class IMEPreeditController {
    private weak var host: IMEPreeditHost?

    private var markedText = NSMutableAttributedString()
    private var markedRange_ = NSRange(location: NSNotFound, length: 0)
    private var selectedRange_ = NSRange(location: 0, length: 0)

    private lazy var preeditView: PreeditOverlayView = {
        let view = PreeditOverlayView()
        view.isHidden = true
        host?.imePreeditContainer.addSubview(view)
        return view
    }()

    init(host: IMEPreeditHost) { self.host = host }

    // MARK: NSTextInputClient-backing logic

    func insertText(_ string: Any) {
        guard let text = IMEPreeditController.text(from: string) else { return }
        ZonvieCore.appLog("[IME] insertText: \"\(text)\"")
        // Clear marked state, the inline extmark, and the overlay before commit.
        markedText = NSMutableAttributedString()
        markedRange_ = NSRange(location: NSNotFound, length: 0)
        host?.imeCore?.clearPreedit()
        hideOverlay()
        host?.imeSendCommitted(text)
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange) {
        markedText = IMEPreeditController.attributed(from: string)
        ZonvieCore.appLog("[IME] setMarkedText: \"\(markedText.string)\" selectedRange=\(selectedRange)")
        if markedText.length > 0 {
            markedRange_ = NSRange(location: 0, length: markedText.length)
            // Prefer the core's inline-extmark preedit; fall back to the overlay
            // when the core declines (extmark mode off, or no buffer to anchor).
            if host?.imeCore?.setPreedit(markedText, selectedRange: selectedRange) == true {
                hideOverlay()
            } else {
                showOverlay(selectedRange: selectedRange)
            }
        } else {
            markedRange_ = NSRange(location: NSNotFound, length: 0)
            host?.imeCore?.clearPreedit()
            hideOverlay()
        }
        selectedRange_ = selectedRange
    }

    func unmarkText() {
        markedText = NSMutableAttributedString()
        markedRange_ = NSRange(location: NSNotFound, length: 0)
        host?.imeCore?.clearPreedit()
        hideOverlay()
    }

    var markedRange: NSRange { markedRange_ }
    var selectedRange: NSRange { selectedRange_ }
    var hasMarkedText: Bool { markedRange_.location != NSNotFound && markedRange_.length > 0 }
    var validAttributes: [NSAttributedString.Key] { [.underlineStyle, .foregroundColor, .backgroundColor] }
    func firstRect() -> NSRect { host?.imeFirstRect() ?? .zero }

    // MARK: Overlay

    private func showOverlay(selectedRange: NSRange) {
        guard let host = host?.imeShowingHost else { return }
        // Moving the overlay to the showing view takes it off the key view.
        if preeditView.superview !== host.imePreeditContainer {
            host.imePreeditContainer.addSubview(preeditView)
        }
        let cell = host.imePreeditCellSize
        preeditView.configure(
            attributedText: markedText,
            selectedRange: selectedRange,
            font: host.imePreeditFont,
            cellWidth: cell.width,
            cellHeight: cell.height
        )
        preeditView.frame.origin = host.imePreeditOrigin(preeditHeight: preeditView.frame.height)
        preeditView.isHidden = false
    }

    private func hideOverlay() {
        preeditView.isHidden = true
        preeditView.clear()
        // A foreign view would keep it past this controller's lifetime.
        if let superview = preeditView.superview, superview !== host?.imePreeditContainer {
            preeditView.removeFromSuperview()
        }
    }

    // MARK: Helpers

    private static func text(from string: Any) -> String? {
        if let s = string as? String { return s }
        if let a = string as? NSAttributedString { return a.string }
        return nil
    }

    private static func attributed(from string: Any) -> NSMutableAttributedString {
        if let s = string as? String { return NSMutableAttributedString(string: s) }
        if let a = string as? NSAttributedString { return NSMutableAttributedString(attributedString: a) }
        return NSMutableAttributedString()
    }
}

// MARK: - Preedit Overlay View

/// Custom view for drawing preedit (IME composition) text with exact cell-width alignment.
final class PreeditOverlayView: NSView {
    private var text: String = ""
    private var attributedText: NSAttributedString?
    private var selectedRange: NSRange = NSRange(location: NSNotFound, length: 0)
    private var font: NSFont?
    private var cellWidth: CGFloat = 0
    private var cellHeight: CGFloat = 0

    /// Underline segment info (character range -> isThick)
    private var underlineSegments: [(range: NSRange, isThick: Bool)] = []
    /// X of each UTF-16 offset of `text`, plus the end: the IME's ranges are
    /// UTF-16.
    private var utf16XOffsets: [CGFloat] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.95).cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        // Re-resolve the dynamic NSColor for the current Light/Dark appearance.
        layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.95).cgColor
        needsDisplay = true
    }

    /// Clear the preedit overlay content.
    func clear() {
        text = ""
        attributedText = nil
        selectedRange = NSRange(location: NSNotFound, length: 0)
        underlineSegments.removeAll()
        utf16XOffsets.removeAll()
        needsDisplay = true
    }

    func configure(
        attributedText: NSAttributedString,
        selectedRange: NSRange,
        font: NSFont?,
        cellWidth: CGFloat,
        cellHeight: CGFloat
    ) {
        self.text = attributedText.string
        self.attributedText = attributedText
        self.selectedRange = selectedRange
        self.font = font
        self.cellWidth = cellWidth
        self.cellHeight = cellHeight

        parseUnderlineSegments(attributedText: attributedText, selectedRange: selectedRange)

        // Each character takes the cells the core lays it out in, so the text
        // lines up with the grid beneath.
        utf16XOffsets.removeAll(keepingCapacity: true)
        var x: CGFloat = 0
        for char in text {
            let width = String(char).withCString { zonvie_core_display_width($0, strlen($0)) }
            let cells = CGFloat(min(2, max(1, width)))
            for _ in 0..<char.utf16.count { utf16XOffsets.append(x) }
            x += cellWidth * cells
        }
        utf16XOffsets.append(x)

        frame.size = NSSize(width: max(1, x), height: max(1, cellHeight))
        needsDisplay = true
    }

    /// Parse IME attributes to determine underline segments.
    /// Selected/converting portion gets thick underline, others get thin underline.
    private func parseUnderlineSegments(attributedText: NSAttributedString, selectedRange: NSRange) {
        underlineSegments.removeAll()

        let fullRange = NSRange(location: 0, length: attributedText.length)
        guard fullRange.length > 0 else { return }

        var clauseRanges: [NSRange] = []
        attributedText.enumerateAttribute(
            NSAttributedString.Key.markedClauseSegment,
            in: fullRange,
            options: []
        ) { value, range, _ in
            if value != nil {
                clauseRanges.append(range)
            }
        }

        if clauseRanges.isEmpty {
            // No clause info: use selectedRange for thick, rest for thin
            if selectedRange.location != NSNotFound && selectedRange.length > 0 {
                // Before selected
                if selectedRange.location > 0 {
                    underlineSegments.append((
                        range: NSRange(location: 0, length: selectedRange.location),
                        isThick: false
                    ))
                }
                // Selected portion (thick)
                underlineSegments.append((range: selectedRange, isThick: true))
                // After selected
                let afterStart = selectedRange.location + selectedRange.length
                if afterStart < fullRange.length {
                    underlineSegments.append((
                        range: NSRange(location: afterStart, length: fullRange.length - afterStart),
                        isThick: false
                    ))
                }
            } else {
                // No selection info: entire text gets thin underline
                underlineSegments.append((range: fullRange, isThick: false))
            }
        } else {
            // Use clause boundaries; the clause containing selectedRange.location is thick
            for clauseRange in clauseRanges {
                let containsSelection = selectedRange.location != NSNotFound &&
                    clauseRange.location <= selectedRange.location &&
                    selectedRange.location < clauseRange.location + clauseRange.length
                underlineSegments.append((range: clauseRange, isThick: containsSelection))
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let font = font, cellWidth > 0, cellHeight > 0 else { return }

        NSColor.windowBackgroundColor.withAlphaComponent(0.95).setFill()
        NSBezierPath.fill(bounds)

        // Text attributes without underline (we draw underline separately)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.textColor
        ]

        guard utf16XOffsets.count == text.utf16.count + 1 else { return }
        var u16 = 0
        for char in text {
            String(char).draw(at: NSPoint(x: utf16XOffsets[u16], y: 0), withAttributes: attrs)
            u16 += char.utf16.count
        }

        NSColor.textColor.setStroke()
        for segment in underlineSegments {
            let startIndex = segment.range.location
            let endIndex = min(segment.range.location + segment.range.length, utf16XOffsets.count - 1)

            guard startIndex < utf16XOffsets.count else { continue }

            let startX = utf16XOffsets[startIndex]
            let endX = utf16XOffsets[endIndex]

            let underlinePath = NSBezierPath()
            underlinePath.lineWidth = segment.isThick ? 2.0 : 1.0
            let yPos: CGFloat = segment.isThick ? 2.0 : 1.5
            underlinePath.move(to: NSPoint(x: startX, y: yPos))
            underlinePath.line(to: NSPoint(x: endX, y: yPos))
            underlinePath.stroke()
        }
    }
}
