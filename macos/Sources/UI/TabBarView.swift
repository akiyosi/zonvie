/// The AI-agent indicator a tab view shows next to each tab: which handles
/// are idle, working or waiting, the spinner phase, and the timer that
/// advances it.
///
/// TabBarView and TabSidebarView each own one. Only one of the two views
/// exists at a time -- ViewController instantiates by tabline style -- so
/// there is never a second spinner running out of phase with this one.
final class AgentIndicator {
    // Per-tab state: 1=idle→🤖, 2=working/claude→star spinner,
    // 3=working/braille (codex), 4=waiting→⏸️.
    private var states: [Int64: UInt8] = [:]
    private var frame = 0
    private var timer: Timer?

    // Claude Code's official thinking-icon sequence (120ms/frame), per the
    // reverse-engineered default frames: · ✢ ✳ ✶ ✻ ✽.
    static let claudeFrames = ["·", "✢", "✳", "✶", "✻", "✽"]
    // Standard Braille spinner — Codex (and generic agents) animate this.
    static let brailleFrames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]

    // Fixed width reserved for the agent indicator, so that varying spinner
    // glyph widths don't shift the tab title left/right between frames.
    static let width: CGFloat = 18

    /// Record a handle's state, starting the spinner while any handle is
    /// working and stopping it once none is. `onTick` fires once per spinner
    /// frame; the owning view redraws from it.
    func set(handle: Int64, state: UInt8, onTick: @escaping () -> Void) {
        if state == 0 { states.removeValue(forKey: handle) } else { states[handle] = state }
        let anyWorking = states.values.contains { $0 == 2 || $0 == 3 }
        if anyWorking, timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
                self?.frame &+= 1
                onTick()
            }
        } else if !anyWorking, let t = timer {
            t.invalidate()
            timer = nil
        }
    }

    /// Single indicator glyph for a tab (no trailing space), or nil.
    func glyph(forHandle handle: Int64) -> String? {
        switch states[handle] {
        case 1: return "🤖"
        case 2: return Self.claudeFrames[frame % Self.claudeFrames.count]
        case 3: return Self.brailleFrames[frame % Self.brailleFrames.count]
        case 4: return "⏸️"
        default: return nil
        }
    }

    /// Draw the indicator centered in a fixed-width box at the left edge of
    /// `rect`, and return the x-offset the title should start at (0 if none).
    /// Centering in a fixed box keeps the title anchored across spinner frames.
    func draw(forHandle handle: Int64, in rect: NSRect, font: NSFont, color: NSColor) -> CGFloat {
        guard let glyph = glyph(forHandle: handle) else { return 0 }
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: color, .paragraphStyle: para,
        ]
        let box = NSRect(x: rect.minX, y: rect.minY, width: Self.width, height: rect.height)
        glyph.draw(in: box, withAttributes: attrs)
        return Self.width
    }

    func stop() { timer?.invalidate() }
}

import AppKit

/// Custom window that allows TabBarView to receive mouse events in titlebar area
/// The band under a transparent titlebar, the same in titlebar and sidebar
/// mode: the editor runs under it, the traffic lights sit at the same spot,
/// and the tabs or the sidebar toggle start after them.
enum TitlebarBand {
    static let heightPt: CGFloat = 40
    static let lightsLeftPt: CGFloat = 20
    static let controlsWidthPt: CGFloat = 90
    /// Tabs start further out than the sidebar toggle does.
    static let tabsLeftPt: CGFloat = 104
}

extension NSWindow {
    /// Move the traffic lights to `leftPt` and the vertical centre of the top
    /// `bandHeightPt`. AppKit lays them out for its own titlebar on every
    /// layout pass, so call this after `super.layoutIfNeeded()`.
    func placeTrafficLights(leftPt: CGFloat, bandHeightPt: CGFloat) {
        guard let first = standardWindowButton(.closeButton), let container = first.superview else { return }
        let dx = leftPt - first.frame.minX
        let y = container.bounds.height - (bandHeightPt + first.frame.height) / 2
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            guard let b = standardWindowButton(type) else { continue }
            b.setFrameOrigin(NSPoint(x: b.frame.minX + dx, y: y))
        }
    }
}

/// `[window] titlebar_style`; raw values match `zonvie_config_values.window_titlebar_style`.
/// What each value yields depends on the tabline: see `TitlebarLayout`.
enum TitlebarStyle: UInt8 {
    case native = 0
    case hidden = 1
    case unified = 2
}

/// The window chrome one titlebar style yields with one tabline placement.
/// Mirrors `Config.TitlebarLayout` in src/core/config.zig, whose test holds
/// the table; every main- and external-window titlebar decision derives
/// from here.
///
///                 native          hidden              unified
///   titlebar      tabs, card      tabs, editor bg     tabs on ground, card
///   sidebar       native, card    captionless         title band, card
///   other         native, card    captionless         title band, card
struct TitlebarLayout: Equatable {
    /// `other` is a menu, no ext_tabline, or an external window.
    enum Tabline { case titlebar, sidebar, other }
    enum WindowKind { case tabBar, captionless, standard }

    let style: TitlebarStyle
    let tabline: Tabline

    /// No caption band: the window buttons and a drag bar show once the
    /// pointer has rested in the top band.
    var captionless: Bool {
        switch style {
        case .native, .unified: return false
        case .hidden: return tabline != .titlebar
        }
    }

    /// A self-drawn band with the title in the editor's colours; the editor
    /// starts below it and a sidebar still reaches the top.
    var titleBand: Bool {
        switch style {
        case .native, .hidden: return false
        case .unified: return tabline != .titlebar
        }
    }

    /// The main window draws its grid in a rounded card on a ground colour.
    /// A hidden titlebar keeps the editor edge to edge.
    var island: Bool {
        switch style {
        case .native, .unified: return true
        case .hidden: return false
        }
    }

    var drawsBand: Bool { captionless || titleBand }
    /// The native caption is gone: titlebar tabs or a drawn band hold it.
    var removesNativeCaption: Bool { tabline == .titlebar || drawsBand }
    /// The editor's grid starts below the top band (tabs or title band).
    var editorBelowBand: Bool { tabline == .titlebar || titleBand }

    /// The editor surface reaches the window top under the chrome: titlebar
    /// tabs float over it, or a captionless band lies over it. Its gaps take
    /// the editor's default bg.
    var editorRunsUnderBand: Bool {
        switch style {
        case .native: return false
        case .hidden: return true
        case .unified: return tabline == .titlebar
        }
    }

    /// The window class to create. `.captionless` means "the frontend draws
    /// the band" (`drawsBand`: captionless or title band), not the
    /// `captionless` predicate: a title band window is made the same way.
    var windowKind: WindowKind {
        if tabline == .titlebar { return .tabBar }
        return drawsBand ? .captionless : .standard
    }

    func styleMask(_ base: NSWindow.StyleMask) -> NSWindow.StyleMask {
        windowKind == .standard ? base : base.union(.fullSizeContentView)
    }

    /// Sets the titlebar flags of a window made with `styleMask(_:)`.
    /// Background paint and hover reveal are the caller's: they depend on
    /// blur and on lifetime.
    func apply(to window: NSWindow) {
        precondition(window.styleMask.contains(.titled), "titlebar layout needs a titled window")
        precondition(window.styleMask.contains(.fullSizeContentView) == (windowKind != .standard),
                     "window not made with TitlebarLayout.styleMask")
        window.titlebarAppearsTransparent = removesNativeCaption
        window.titleVisibility = removesNativeCaption ? .hidden : .visible
    }
}

/// Insets from a surface's edges, in points.
struct EdgeInsetsPt: Equatable {
    var left: CGFloat = 0
    var right: CGFloat = 0
    var top: CGFloat = 0
    var bottom: CGFloat = 0

    var horizontal: CGFloat { left + right }
    var vertical: CGFloat { top + bottom }
}

/// The editor card in what the chrome leaves of a surface (`TitlebarLayout.island`),
/// in points. The card rule mirrors `cardLayoutPx` in src/core/frontend_rules.zig;
/// the scrollbar's place inside the card is this frontend's. The main window
/// and normal external windows both take their card from here.
struct EditorCardLayout: Equatable {
    /// Ground between the card and the window edges or the sidebar.
    static let marginPt: CGFloat = 6
    /// Background between the card's edge and the grid; at least
    /// (1 - 1/√2) of the corner radius, so no cell reaches into a corner.
    static let paddingPt: CGFloat = 6
    static let radiusPt: CGFloat = 10
    /// Card background between the scrollbar and the card's right edge.
    static let scrollbarGapPt: CGFloat = 2
    /// Ground between two split islands' cards (window.island_mode = "split").
    static let splitGapPt: CGFloat = 8
    /// How far the border moves from the bg toward white (dark bg) or black
    /// (light bg): ISLAND_BORDER_MIX in Shaders.metal.
    static let borderMix: CGFloat = 0.12

    /// The card's insets from the surface edges.
    let card: EdgeInsetsPt
    /// The grid's insets from the surface edges.
    let grid: EdgeInsetsPt
    /// The scroller's insets from the surface edges (`left` unused): it runs
    /// along the card's right edge, level with the grid's top and bottom.
    let scrollbar: EdgeInsetsPt
    /// The horizontal scroller's insets from the surface edges (`top`
    /// unused): it runs along the card's bottom edge, as wide as the grid.
    let horizontalScrollbar: EdgeInsetsPt

    /// Pre: `area`, `columnPt` and `rowPt` are >= 0. A band above already
    /// holds the card off the top; a "column" scrollbar strip takes the right
    /// padding's place, a gap in from the card's edge, and the horizontal
    /// bar's strip (`rowPt`) the bottom padding's.
    init(area: EdgeInsetsPt, columnPt: CGFloat, rowPt: CGFloat) {
        precondition(area.left >= 0 && area.right >= 0 && area.top >= 0 && area.bottom >= 0 && columnPt >= 0 && rowPt >= 0)
        let m = Self.marginPt, p = Self.paddingPt, gap = Self.scrollbarGapPt
        card = EdgeInsetsPt(left: area.left + m, right: area.right + m,
                            top: max(area.top, m), bottom: area.bottom + m)
        grid = EdgeInsetsPt(left: card.left + p,
                            right: card.right + (columnPt > 0 ? gap + columnPt : p),
                            top: card.top + p,
                            bottom: card.bottom + (rowPt > 0 ? gap + rowPt : p))
        scrollbar = EdgeInsetsPt(right: card.right + gap, top: grid.top, bottom: grid.bottom)
        horizontalScrollbar = EdgeInsetsPt(left: grid.left, right: grid.right, bottom: card.bottom + gap)
    }

    /// The border from the card's bg (0xRRGGBB).
    static func borderRGB(bgRGB: UInt32) -> UInt32 {
        let r = CGFloat((bgRGB >> 16) & 0xFF), g = CGFloat((bgRGB >> 8) & 0xFF), b = CGFloat(bgRGB & 0xFF)
        let toward: CGFloat = (0.299 * r + 0.587 * g + 0.114 * b) / 255 < 0.5 ? 255 : 0
        func mix(_ c: CGFloat) -> UInt32 { UInt32((c + (toward - c) * borderMix).rounded()) }
        return mix(r) << 16 | mix(g) << 8 | mix(b)
    }
}

/// Where a normal external window puts its grid view and grid, in points from
/// its content edges, given its chrome: the title band, the "column"
/// scrollbar strip and, with `TitlebarLayout.island`, the editor card. The
/// one source the window's size, its grid size, the view's frame and the
/// grid's place in the view all derive from.
struct ExternalWindowChrome: Equatable {
    /// The grid view's insets: the card's with an island, else the band's.
    let view: EdgeInsetsPt
    /// The grid's insets, the scrollbar strip included on the right.
    let grid: EdgeInsetsPt
    /// The scroller's insets from the view edges (`left` unused).
    let scrollbarInView: EdgeInsetsPt
    /// The horizontal scroller's insets from the view edges (`top` unused).
    let horizontalScrollbarInView: EdgeInsetsPt
    let hasCard: Bool

    /// `rowPt`: the horizontal bar's strip under the grid, 0 without it.
    init(layout: TitlebarLayout, bandPt: CGFloat, columnPt: CGFloat, rowPt: CGFloat) {
        if layout.island {
            let c = EditorCardLayout(area: EdgeInsetsPt(top: bandPt), columnPt: columnPt, rowPt: rowPt)
            view = c.card
            grid = c.grid
            scrollbarInView = EdgeInsetsPt(right: c.scrollbar.right - c.card.right,
                                           top: c.scrollbar.top - c.card.top,
                                           bottom: c.scrollbar.bottom - c.card.bottom)
            horizontalScrollbarInView = EdgeInsetsPt(left: c.horizontalScrollbar.left - c.card.left,
                                                     right: c.horizontalScrollbar.right - c.card.right,
                                                     bottom: c.horizontalScrollbar.bottom - c.card.bottom)
        } else {
            view = EdgeInsetsPt(top: bandPt)
            grid = EdgeInsetsPt(right: columnPt, top: bandPt, bottom: rowPt)
            // The vertical bar ends where the horizontal one's strip begins.
            scrollbarInView = EdgeInsetsPt(bottom: rowPt)
            horizontalScrollbarInView = EdgeInsetsPt(right: columnPt)
        }
        hasCard = layout.island
    }

    /// The grid's top-left in the view (`ExternalGridView.viewportOriginPt`).
    var gridOriginInView: CGPoint { CGPoint(x: grid.left - view.left, y: grid.top - view.top) }

    func contentSize(gridSize: CGSize) -> CGSize {
        CGSize(width: gridSize.width + grid.horizontal, height: gridSize.height + grid.vertical)
    }

    /// Inverse of contentSize(gridSize:), clamped at zero.
    func gridSize(contentSize: CGSize) -> CGSize {
        CGSize(width: max(0, contentSize.width - grid.horizontal),
               height: max(0, contentSize.height - grid.vertical))
    }

    /// The view's frame in a bottom-origin content view of `contentSize`.
    func viewFrame(contentSize: CGSize) -> NSRect {
        NSRect(x: view.left, y: view.bottom,
               width: max(0, contentSize.width - view.horizontal),
               height: max(0, contentSize.height - view.vertical))
    }
}

/// Keeps a window's standard buttons, and an optional companion control in
/// the band (the sidebar toggle), hidden until the pointer is over the
/// titlebar, unless pinned shown. Lives as long as its owner holds it; the
/// controls stay as last shown after that.
final class WindowButtonHoverReveal: NSObject {
    private static let buttonTypes: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
    private weak var window: NSWindow?
    private weak var companion: NSView?
    /// The titlebar view holding the buttons; its visible rect is the hover zone.
    private weak var trackedView: NSView?
    private var trackingArea: NSTrackingArea?
    private var revealed = false
    private var revealWork: DispatchWorkItem?

    /// Shown regardless of the pointer (a left sidebar open under the lights).
    var pinned = false {
        didSet { if pinned != oldValue { apply(animated: true) } }
    }

    /// nil when the window has no standard buttons to reveal.
    init?(window: NSWindow, companion: NSView? = nil) {
        guard let container = window.standardWindowButton(.closeButton)?.superview else { return nil }
        self.window = window
        self.companion = companion
        self.trackedView = container
        super.init()
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        container.addTrackingArea(area)
        trackingArea = area
        apply(animated: false)
    }

    deinit {
        if let trackingArea { trackedView?.removeTrackingArea(trackingArea) }
    }

    // A plain NSObject owner: the selectors must be AppKit's `mouseEntered:`,
    // not the Swift-derived `mouseEnteredWith:`.
    // The buttons show once the pointer has rested in the band, with the drag
    // bar (TitlebarDragBar.revealDelay), as on every frontend.
    @objc(mouseEntered:) func mouseEntered(with event: NSEvent) {
        revealWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.revealed = true
            self.apply(animated: true)
        }
        revealWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + TitlebarDragBar.revealDelay, execute: work)
    }

    @objc(mouseExited:) func mouseExited(with event: NSEvent) {
        revealWork?.cancel()
        revealWork = nil
        revealed = false
        apply(animated: true)
    }

    private var shown: Bool { pinned || revealed }

    private func apply(animated: Bool) {
        guard let window else { return }
        let shown = self.shown
        let views = Self.buttonTypes.compactMap { window.standardWindowButton($0) } + [companion].compactMap { $0 }
        // Hidden, not only transparent: a button at alpha 0 still takes the
        // click, and before the reveal there is nothing there to click. The
        // tracking area is the titlebar view's, so hiding the buttons keeps it.
        if shown { for view in views { view.isHidden = false } }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = animated ? 0.15 : 0
            for view in views { (animated ? view.animator() : view).alphaValue = shown ? 1 : 0 }
        } completionHandler: { [weak self] in
            guard let self, !self.shown else { return }
            for view in views { view.isHidden = true }
        }
    }
}

final class TabBarWindow: NSWindow {
    override func layoutIfNeeded() {
        super.layoutIfNeeded()
        guard ZonvieConfig.shared.titlebarLayout.editorRunsUnderBand else { return }
        placeTrafficLights(leftPt: TitlebarBand.lightsLeftPt, bandHeightPt: TitlebarBand.heightPt)
    }

    override func sendEvent(_ event: NSEvent) {
        // For mouse down events in the titlebar area, check if TabBarView should handle it
        if event.type == .leftMouseDown {
            let contentPoint = contentView?.convert(event.locationInWindow, from: nil) ?? .zero

            // Find TabBarView and check if click is in tab area
            if let tabBarView = contentView?.subviews.first(where: { $0 is TabBarView }) as? TabBarView {
                let tabBarPoint = tabBarView.convert(event.locationInWindow, from: nil)
                if tabBarView.bounds.contains(tabBarPoint) {
                    // Check if it's on a tab (not empty area)
                    if tabBarView.isPointOnTab(tabBarPoint) {
                        // Let TabBarView handle it directly
                        tabBarView.mouseDown(with: event)
                        return
                    }
                }
            }
        }
        super.sendEvent(event)
    }
}

/// Chrome-style tab bar that renders in the titlebar area
final class TabBarView: NSView {

    struct Tab {
        let handle: Int64
        let name: String
        var isSelected: Bool
        /// The label's lines from 'guitablabel' chunks, at most
        /// `TabCardLayout.titlebarMaxLines`; empty without chunks.
        var lines: [[TabChunk]]
    }

    private var tabs: [Tab] = []
    /// The lines the bar is tall enough for (`TabCardLayout.titlebarLineCount`).
    private(set) var labelLineCount = 1
    /// Called when `labelLineCount` changes, never for a label whose content
    /// changes at the same line count: the owner resizes the bar.
    var onLabelLineCountChange: ((Int) -> Void)?
    private var currentTab: Int64 = 0
    private var hoveredTabIndex: Int? = nil
    private var hoveredCloseButton: Int? = nil
    private var hoveredNewTabButton: Bool = false

    // Drag state
    private var draggingTabIndex: Int? = nil
    private var dragStartX: CGFloat = 0
    private var dragOffsetX: CGFloat = 0  // Offset from tab left edge to mouse
    private var dragCurrentX: CGFloat = 0
    private var dropTargetIndex: Int? = nil
    private let dragThreshold: CGFloat = 5

    // External drag state (for tab externalization)
    private var isExternalDrag: Bool = false
    private let dragPreviewHelper = TabDragPreviewHelper()
    private let externalDragThreshold: CGFloat = 50  // pixels outside window to trigger external drag

    // Tab appearance constants
    private let tabMaxHeightPt: CGFloat = 26
    /// The least bar above and below a one-line tab.
    private let tabMinMarginPt: CGFloat = 6
    /// The tab shape at one line, centred in the bar's one-line band so the
    /// bar above and below it is equal. Extra label lines extend it
    /// downward, so the first line stays where a single-line label sits.
    private var tabRectBaseHeight: CGFloat {
        min(tabMaxHeightPt, bounds.height - extraLinesHeight - tabMinMarginPt * 2)
    }
    private var extraLinesHeight: CGFloat {
        TabCardLayout.titlebarBarHeight_pt(base_pt: 0, lineCount: labelLineCount)
    }
    private var tabRectHeight: CGFloat { tabRectBaseHeight + extraLinesHeight }
    /// Tabs are centred in the bar's one-line band, level with the traffic lights.
    private var tabTop: CGFloat { (bounds.height - extraLinesHeight - tabRectBaseHeight) / 2 }
    private let tabMinWidth: CGFloat = 100
    private let tabMaxWidth: CGFloat = 200
    private let tabSpacing: CGFloat = 1
    private let tabCornerRadius: CGFloat = 8
    private let tabCloseButtonSize: CGFloat = 14
    private let tabPadding: CGFloat = 12
    private var windowControlsWidth: CGFloat {
        transparentBackground ? TitlebarBand.tabsLeftPt : 78
    }

    // Colors - Chrome-style appearance with dark mode support
    private var isDarkMode: Bool {
        if #available(macOS 10.14, *) {
            return effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }
        return false
    }

    /// The bar floats over the editor surface (transparent titlebar): no bar
    /// fill, and tab states are tints over whatever the surface draws.
    var transparentBackground = false

    // Bar background: slightly blue-tinted gray
    private var barBackgroundColor: NSColor {
        if transparentBackground { return .clear }
        if isDarkMode {
            return NSColor(calibratedRed: 0.176, green: 0.180, blue: 0.192, alpha: 1.0)  // #2D2E31
        }
        return NSColor(calibratedRed: 0.87, green: 0.88, blue: 0.90, alpha: 1.0)  // #DEE1E6
    }

    // Unselected tab: same as bar background (tabs blend in)
    private var tabBackgroundColor: NSColor { barBackgroundColor }

    // Selected tab: white in light mode, darker gray in dark mode
    private var tabSelectedColor: NSColor {
        if transparentBackground { return tabTextColor.withAlphaComponent(0.12) }
        if isDarkMode {
            return NSColor(calibratedRed: 0.235, green: 0.247, blue: 0.275, alpha: 1.0)  // #3C3F46
        }
        return NSColor.white
    }

    // Hover tab: slightly lighter than bar background
    private var tabHoverColor: NSColor {
        if transparentBackground { return tabTextColor.withAlphaComponent(0.06) }
        if isDarkMode {
            return NSColor(calibratedRed: 0.251, green: 0.267, blue: 0.282, alpha: 1.0)  // #404448
        }
        return NSColor(calibratedRed: 0.92, green: 0.93, blue: 0.94, alpha: 1.0)  // #EBEDEF
    }

    // Text colors
    private var tabTextColor: NSColor {
        if isDarkMode {
            return NSColor(calibratedRed: 0.91, green: 0.91, blue: 0.922, alpha: 1.0)  // #E8E8EB
        }
        return NSColor(calibratedRed: 0.35, green: 0.37, blue: 0.40, alpha: 1.0)  // #595E66
    }

    private var tabTextSelectedColor: NSColor {
        if isDarkMode {
            return NSColor.white
        }
        return NSColor(calibratedRed: 0.12, green: 0.13, blue: 0.14, alpha: 1.0)  // #1F2124
    }

    // Callbacks
    var onTabSelected: ((Int64) -> Void)?
    var onTabClosed: ((Int64) -> Void)?
    var onNewTabRequested: (() -> Void)?
    var onTabMoved: ((Int, Int) -> Void)?  // (fromIndex, toIndex)
    var onTabExternalized: ((Int64, NSPoint) -> Void)?  // (tabHandle, dropScreenPoint)

    // Tracking area for mouse hover
    private var trackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupTrackingArea()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupTrackingArea()
    }

    private func setupTrackingArea() {
        let options: NSTrackingArea.Options = [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow]
        trackingArea = NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil)
        addTrackingArea(trackingArea!)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea = trackingArea {
            removeTrackingArea(trackingArea)
        }
        let options: NSTrackingArea.Options = [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow]
        trackingArea = NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil)
        addTrackingArea(trackingArea!)
    }

    // Redraw when system appearance changes (light/dark mode)
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    // Prevent window dragging when clicking on tabs
    override var mouseDownCanMoveWindow: Bool { false }

    // Accept first mouse click even if window is not focused
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // Override hit test to ensure this view receives mouse events in titlebar area
    override func hitTest(_ point: NSPoint) -> NSView? {
        // If point is within our bounds, we handle it
        if bounds.contains(convert(point, from: superview)) {
            return self
        }
        return super.hitTest(point)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        // Draw bar background
        barBackgroundColor.setFill()
        bounds.fill()

        guard !tabs.isEmpty else { return }

        let isDragging = draggingTabIndex != nil
        var x = windowControlsWidth

        for (index, tab) in tabs.enumerated() {
            let isSelected = tab.handle == currentTab
            let isHovered = hoveredTabIndex == index && !isSelected
            let isBeingDragged = isDragging && draggingTabIndex == index

            let tabRect = NSRect(x: x, y: tabTop, width: tabWidth, height: tabRectHeight)
            drawTab(tab, in: tabRect, isSelected: isSelected, isHovered: isHovered, isBeingDragged: isBeingDragged, index: index)

            x += tabWidth + tabSpacing
        }

        // Draw new tab button (+)
        drawNewTabButton()

        // Draw drop indicator when dragging
        if isDragging, let targetIdx = dropTargetIndex, let dragIdx = draggingTabIndex {
            // Only show indicator if target is different from current position
            if targetIdx != dragIdx && targetIdx != dragIdx + 1 {
                let indicatorX = tabX(targetIdx)
                NSColor.controlAccentColor.setFill()
                NSRect(x: indicatorX - 1, y: tabTop - 2, width: 2, height: tabRectHeight).fill()
            }

            // Draw floating tab at cursor position. A tabline_update can
            // shrink `tabs` mid-drag (the tracking loop drains the main queue).
            guard dragIdx < tabs.count else { return }
            let tab = tabs[dragIdx]
            let floatX = dragCurrentX - dragOffsetX
            let floatRect = NSRect(x: floatX, y: tabTop, width: tabWidth, height: tabRectHeight)
            let floatPath = NSBezierPath(roundedRect: floatRect, xRadius: tabCornerRadius, yRadius: tabCornerRadius)

            // Light blue background with border
            NSColor.controlAccentColor.withAlphaComponent(0.3).setFill()
            floatPath.fill()
            NSColor.controlAccentColor.setStroke()
            floatPath.lineWidth = 1.0
            floatPath.stroke()

            // Draw tab name
            let font = NSFont.systemFont(ofSize: 12, weight: .medium)
            let attributes: [NSAttributedString.Key: Any] = [
                .foregroundColor: NSColor.labelColor,
                .font: font
            ]
            let textRect = NSRect(
                x: floatX + tabPadding,
                y: tabTop + (tabRectBaseHeight - 16) / 2,
                width: tabWidth - tabPadding * 2,
                height: 16
            )
            let indicatorW = drawAgentIndicator(forHandle: tab.handle, in: textRect, font: font, color: NSColor.labelColor)
            let labelRect = NSRect(x: textRect.minX + indicatorW, y: textRect.minY,
                                   width: textRect.width - indicatorW, height: textRect.height)
            Self.baseLabel(tab.name).draw(in: labelRect, withAttributes: attributes)
        }
    }

    let agentIndicator = AgentIndicator()

    /// Beautified tab label (basename of the term:// or file path), single
    /// line: a multi-line 'guitablabel' shows only its first line.
    static func baseLabel(_ name: String) -> String {
        let line = TabCardLayout.firstLine(name)
        return line.isEmpty ? "[No Name]" : (line as NSString).lastPathComponent
    }

    /// Update one tab's agent state; drives the animation timer + repaint.
    func setAgentState(handle: Int64, state: UInt8) {
        agentIndicator.set(handle: handle, state: state) { [weak self] in
            self?.needsDisplay = true
        }
        needsDisplay = true
    }

    func drawAgentIndicator(forHandle handle: Int64, in rect: NSRect, font: NSFont, color: NSColor) -> CGFloat {
        agentIndicator.draw(forHandle: handle, in: rect, font: font, color: color)
    }

    deinit { agentIndicator.stop() }

    // Tab border color for subtle shadow effect
    private var tabBorderColor: NSColor {
        if isDarkMode {
            return NSColor(calibratedWhite: 0.0, alpha: 0.15)  // Dark shadow in dark mode
        }
        return NSColor(calibratedWhite: 0.0, alpha: 0.05)  // Light shadow in light mode
    }

    private func drawTab(_ tab: Tab, in rect: NSRect, isSelected: Bool, isHovered: Bool, isBeingDragged: Bool, index: Int) {
        let path = NSBezierPath(roundedRect: rect, xRadius: tabCornerRadius, yRadius: tabCornerRadius)

        // Background
        if isBeingDragged {
            NSColor.controlAccentColor.withAlphaComponent(0.2).setFill()
        } else if isSelected {
            tabSelectedColor.setFill()
        } else if isHovered {
            tabHoverColor.setFill()
        } else {
            tabBackgroundColor.setFill()
        }
        path.fill()

        // 1px border/shadow for better tab visibility
        if isSelected || isHovered {
            tabBorderColor.setStroke()
            path.lineWidth = 1.0
            path.stroke()
        }

        // Tab title
        let textColor = isSelected ? tabTextSelectedColor : tabTextColor
        let font = NSFont.systemFont(ofSize: 12, weight: isSelected ? .medium : .regular)

        let closeButtonWidth: CGFloat = isSelected || isHovered ? tabCloseButtonSize + 8 : 0
        let titleRect = NSRect(
            x: rect.minX + tabPadding,
            y: rect.minY + (tabRectBaseHeight - 16) / 2,
            width: rect.width - tabPadding * 2 - closeButtonWidth,
            height: 16
        )

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineBreakMode = .byTruncatingTail

        let attributes: [NSAttributedString.Key: Any] = [
            .foregroundColor: textColor,
            .font: font,
            .paragraphStyle: paragraphStyle
        ]

        let indicatorW = drawAgentIndicator(forHandle: tab.handle, in: titleRect, font: font, color: textColor)
        if tab.lines.isEmpty {
            let labelRect = NSRect(x: titleRect.minX + indicatorW, y: titleRect.minY,
                                   width: titleRect.width - indicatorW, height: titleRect.height)
            Self.baseLabel(tab.name).draw(in: labelRect, withAttributes: attributes)
        } else {
            // Verbatim, no basename. Regular base: weight comes only from the
            // chunks' highlight, as in the sidebar cards.
            for (lineIdx, line) in tab.lines.enumerated() {
                let lineFont = NSFont.systemFont(ofSize: lineIdx == 0 ? 12 : 11, weight: .regular)
                var lineRect = titleRect.offsetBy(dx: 0, dy: CGFloat(lineIdx) * TabCardLayout.lineHeight_pt)
                if lineIdx == 0 {
                    lineRect.origin.x += indicatorW
                    lineRect.size.width -= indicatorW
                } else {
                    // The close button sits beside the first line only.
                    lineRect.size.width += closeButtonWidth
                }
                TabCardLayout.attributedLine(line, font: lineFont, defaultColor: textColor, paragraphStyle: paragraphStyle)
                    .draw(with: lineRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            }
        }

        // Close button (X) - show on selected or hovered tabs
        if isSelected || isHovered {
            drawCloseButton(in: closeButtonRect(inTab: rect), highlighted: hoveredCloseButton == index)
        }
    }

    /// Beside the first line; drawing and hit testing both use it.
    private func closeButtonRect(inTab rect: NSRect) -> NSRect {
        NSRect(
            x: rect.maxX - tabCloseButtonSize - 8,
            y: rect.minY + (tabRectBaseHeight - tabCloseButtonSize) / 2,
            width: tabCloseButtonSize,
            height: tabCloseButtonSize
        )
    }

    private func drawCloseButton(in rect: NSRect, highlighted: Bool) {
        if highlighted {
            NSColor.secondaryLabelColor.withAlphaComponent(0.3).setFill()
            NSBezierPath(ovalIn: rect).fill()
        }

        (highlighted ? NSColor.labelColor : NSColor.tertiaryLabelColor).setStroke()
        let path = NSBezierPath()
        let inset: CGFloat = 4
        path.move(to: NSPoint(x: rect.minX + inset, y: rect.minY + inset))
        path.line(to: NSPoint(x: rect.maxX - inset, y: rect.maxY - inset))
        path.move(to: NSPoint(x: rect.maxX - inset, y: rect.minY + inset))
        path.line(to: NSPoint(x: rect.minX + inset, y: rect.maxY - inset))
        path.lineWidth = 1.5
        path.stroke()
    }

    /// The + button: a 20pt circle at one label line, stretched downward by
    /// the extra label lines so it spans the tabs' height. Drawing and hit
    /// testing both use this rect.
    private var newTabButtonRect: NSRect {
        NSRect(x: tabX(tabs.count) + 8, y: tabTop + (tabRectBaseHeight - 20) / 2, width: 20, height: 20 + extraLinesHeight)
    }

    private func drawNewTabButton() {
        let rect = newTabButtonRect

        // Background on hover: a circle at one line, a rounded rect when stretched.
        if hoveredNewTabButton {
            NSColor.secondaryLabelColor.withAlphaComponent(0.3).setFill()
            let radius: CGFloat = extraLinesHeight > 0 ? 6 : rect.width / 2
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        }

        NSColor.secondaryLabelColor.setStroke()
        let path = NSBezierPath()
        let arm: CGFloat = 5
        path.move(to: NSPoint(x: rect.midX, y: rect.midY - arm))
        path.line(to: NSPoint(x: rect.midX, y: rect.midY + arm))
        path.move(to: NSPoint(x: rect.midX - arm, y: rect.midY))
        path.line(to: NSPoint(x: rect.midX + arm, y: rect.midY))
        path.lineWidth = 1.5
        path.stroke()
    }

    /// Width of one tab, and the left edge of the tab at `index`. Every drawing
    /// and hit-testing path has to agree on these; they used to be spelled out
    /// at each of five sites, one of which named its own local `tabCountF`.
    private var tabWidth: CGFloat {
        guard !tabs.isEmpty else { return tabMaxWidth }
        let availableWidth = bounds.width - windowControlsWidth - 40  // 40 for the new tab button
        let tabCount = CGFloat(tabs.count)
        let idealTabWidth = (availableWidth - tabSpacing * (tabCount - 1)) / tabCount
        return min(tabMaxWidth, max(tabMinWidth, idealTabWidth))
    }

    private func tabX(_ index: Int) -> CGFloat {
        windowControlsWidth + CGFloat(index) * (tabWidth + tabSpacing)
    }

    // MARK: - Hit Testing

    private func tabIndex(at point: NSPoint) -> Int? {
        guard !tabs.isEmpty else { return nil }

        var x = windowControlsWidth

        for index in 0..<tabs.count {
            let tabRect = NSRect(x: x, y: tabTop, width: tabWidth, height: tabRectHeight)
            if tabRect.contains(point) {
                return index
            }
            x += tabWidth + tabSpacing
        }

        return nil
    }

    /// Public method for TabBarWindow to check if point is on a tab
    func isPointOnTab(_ point: NSPoint) -> Bool {
        return tabIndex(at: point) != nil
    }

    private func isCloseButton(at point: NSPoint, tabIndex: Int) -> Bool {
        guard tabIndex < tabs.count else { return false }

        let tabRect = NSRect(x: tabX(tabIndex), y: tabTop, width: tabWidth, height: tabRectHeight)
        return closeButtonRect(inTab: tabRect).contains(point)
    }

    private func isNewTabButton(at point: NSPoint) -> Bool {
        newTabButtonRect.contains(point)
    }

    // MARK: - Mouse Events

    override func mouseDown(with event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)

        if let index = tabIndex(at: location) {
            // Only where drawTab shows the X: a selected or hovered tab.
            let closeShown = tabs[index].handle == currentTab || hoveredTabIndex == index
            if closeShown && isCloseButton(at: location, tabIndex: index) {
                // Close button pressed - track until mouse up
                trackCloseButtonClick(initialEvent: event, tabIndex: index)
            } else {
                // Start tab drag - use event tracking loop to prevent window drag
                draggingTabIndex = index
                dragStartX = location.x
                dragOffsetX = location.x - tabX(index)
                dragCurrentX = location.x
                dropTargetIndex = index

                // Event tracking loop - handle drag ourselves
                trackTabDrag(initialEvent: event, tabIndex: index)
            }
        } else if isNewTabButton(at: location) {
            // New tab button pressed - track until mouse up
            trackNewTabButtonClick(initialEvent: event)
        } else {
            // Empty area in titlebar
            if event.clickCount == 2 {
                // Double-click: the system "double-click a window's title bar"
                // setting (global domain); AppKit's handling is bypassed here.
                switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
                case "Minimize": window?.miniaturize(nil)
                case "None": break
                default: window?.zoom(nil)
                }
            } else {
                // Single click: allow window dragging
                window?.performDrag(with: event)
            }
        }
    }

    /// Track tab drag using event loop to prevent window dragging
    private func trackTabDrag(initialEvent: NSEvent, tabIndex: Int) {
        ZonvieCore.appLog("[TAB-DRAG] trackTabDrag started for tab \(tabIndex)")
        guard let window = self.window else {
            ZonvieCore.appLog("[TAB-DRAG] window is nil, aborting")
            return
        }

        var isDragging = true
        isExternalDrag = false
        // The loop drains the main queue, so a tabline_update can replace
        // `tabs` mid-drag: the dragged tab is followed by its handle.
        let draggedTab = tabs[tabIndex]

        while isDragging {
            guard let event = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) else {
                continue
            }

            let location = convert(event.locationInWindow, from: nil)
            let screenLocation = window.convertPoint(toScreen: event.locationInWindow)

            let isOutsideTabBar = TabDragPreviewHelper.isOutsideBounds(
                of: self, screenPoint: screenLocation, threshold: externalDragThreshold
            )

            switch event.type {
            case .leftMouseDragged:
                // DEBUG: Log drag position
                if isOutsideTabBar {
                    ZonvieCore.appLog("[TAB-DRAG] screenLocation=\(screenLocation) isOutside=\(isOutsideTabBar)")
                }

                if isOutsideTabBar && !isExternalDrag {
                    // Entering external drag mode
                    isExternalDrag = true
                    ZonvieCore.appLog("[TAB-DRAG] Entering external drag mode for tab \(tabIndex)")
                    dragPreviewHelper.create(tabName: TabCardLayout.firstLine(draggedTab.name), at: screenLocation)
                } else if !isOutsideTabBar && isExternalDrag {
                    // Returning to normal drag mode
                    isExternalDrag = false
                    ZonvieCore.appLog("[TAB-DRAG] Returning to normal drag mode")
                    dragPreviewHelper.destroy()
                }

                if isExternalDrag {
                    // Update preview window position
                    dragPreviewHelper.updatePosition(screenLocation)
                } else {
                    // Normal in-window drag
                    dragCurrentX = location.x

                    dropTargetIndex = Int(zonvie_core_tab_drop_index(
                        Double(location.x), UInt32(tabs.count), Double(tabX(0)),
                        Double(tabWidth + tabSpacing), Double(tabWidth)))
                }
                needsDisplay = true

            case .leftMouseUp:
                isDragging = false
                ZonvieCore.appLog("[TAB-DRAG] mouseUp isExternalDrag=\(isExternalDrag) screenLocation=\(screenLocation)")

                let currentIndex = tabs.firstIndex { $0.handle == draggedTab.handle }
                if isExternalDrag {
                    dragPreviewHelper.destroy()
                    if currentIndex != nil {
                        ZonvieCore.appLog("[TAB-DRAG] Externalizing tab handle=\(draggedTab.handle) name=\(draggedTab.name)")
                        onTabExternalized?(draggedTab.handle, screenLocation)
                    }
                } else if let currentIndex {
                    let movedDistance = abs(location.x - dragStartX)

                    if movedDistance < dragThreshold {
                        // Didn't move enough - treat as click (select tab)
                        onTabSelected?(draggedTab.handle)
                    } else if let targetIdx = dropTargetIndex.map({ min($0, tabs.count) }) {
                        // Actually moved - reorder tab
                        if targetIdx != currentIndex && targetIdx != currentIndex + 1 {
                            onTabMoved?(currentIndex, targetIdx)
                        }
                    }
                }

                // Reset drag state
                draggingTabIndex = nil
                dropTargetIndex = nil
                isExternalDrag = false
                needsDisplay = true

            default:
                break
            }
        }
    }

    /// Track close button click until mouse up - only close if still over button
    private func trackCloseButtonClick(initialEvent: NSEvent, tabIndex: Int) {
        guard let window = self.window else { return }
        guard tabIndex < tabs.count else { return }

        let tab = tabs[tabIndex]
        var isTracking = true

        // Visual feedback - highlight close button as pressed
        hoveredCloseButton = tabIndex
        needsDisplay = true

        while isTracking {
            guard let event = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) else {
                continue
            }

            let location = convert(event.locationInWindow, from: nil)

            switch event.type {
            case .leftMouseDragged:
                // Update hover state based on whether mouse is still over close button
                let isStillOverClose = isCloseButton(at: location, tabIndex: tabIndex)
                if isStillOverClose != (hoveredCloseButton == tabIndex) {
                    hoveredCloseButton = isStillOverClose ? tabIndex : nil
                    needsDisplay = true
                }

            case .leftMouseUp:
                isTracking = false
                // Only close if mouse is still over the close button
                if isCloseButton(at: location, tabIndex: tabIndex) {
                    onTabClosed?(tab.handle)
                }
                hoveredCloseButton = nil
                needsDisplay = true

            default:
                break
            }
        }
    }

    /// Track new tab button click until mouse up - only create tab if still over button
    private func trackNewTabButtonClick(initialEvent: NSEvent) {
        guard let window = self.window else { return }

        var isTracking = true

        while isTracking {
            guard let event = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) else {
                continue
            }

            let location = convert(event.locationInWindow, from: nil)

            switch event.type {
            case .leftMouseDragged:
                // Could add visual feedback here if needed
                break

            case .leftMouseUp:
                isTracking = false
                // Only create new tab if mouse is still over the button
                if isNewTabButton(at: location) {
                    onNewTabRequested?()
                }

            default:
                break
            }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        // Tab dragging is handled by trackTabDrag event loop
        // This method is kept for potential future use
    }

    override func mouseUp(with event: NSEvent) {
        // Tab dragging is handled by trackTabDrag event loop
        // This method is kept for potential future use
    }

    override func mouseMoved(with event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)

        let newHoveredIndex = tabIndex(at: location)
        let newHoveredClose: Int?
        if let index = newHoveredIndex, isCloseButton(at: location, tabIndex: index) {
            newHoveredClose = index
        } else {
            newHoveredClose = nil
        }
        let newHoveredNewTab = isNewTabButton(at: location)

        if newHoveredIndex != hoveredTabIndex || newHoveredClose != hoveredCloseButton || newHoveredNewTab != hoveredNewTabButton {
            hoveredTabIndex = newHoveredIndex
            hoveredCloseButton = newHoveredClose
            hoveredNewTabButton = newHoveredNewTab
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredTabIndex != nil || hoveredCloseButton != nil || hoveredNewTabButton {
            hoveredTabIndex = nil
            hoveredCloseButton = nil
            hoveredNewTabButton = false
            needsDisplay = true
        }
    }

    // MARK: - Public API

    func updateTabs(_ newTabs: [(handle: Int64, name: String, chunks: [TabChunk])], currentTab: Int64) {
        self.tabs = newTabs.map {
            Tab(handle: $0.handle, name: $0.name, isSelected: $0.handle == currentTab,
                lines: TabCardLayout.titlebarLines($0.chunks))
        }
        self.currentTab = currentTab
        if let lineCount = TabCardLayout.titlebarLineCountChange(from: labelLineCount, tabLines: tabs.map(\.lines)) {
            labelLineCount = lineCount
            onLabelLineCountChange?(lineCount)
        }
        needsDisplay = true
    }

    var tabCount: Int {
        tabs.count
    }
}
