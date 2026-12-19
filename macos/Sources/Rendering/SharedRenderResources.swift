import Metal
import MetalKit
import QuartzCore
import os

/// The GPU objects every surface in this app shares: one device, one set of
/// render pipelines, one sampler. A surface borrows them; none of them belongs
/// to a window.
///
/// Before this existed, an external surface reached them through
/// `mainTerminalView?.renderer`, so it could not draw unless the main window's
/// renderer object was alive — `ExternalGridView.draw` abandons the frame when
/// that reference is nil. Ownership lives here instead, which is what lets two
/// surfaces be peers rather than a host and its client.
///
/// **Construction is two-phase on purpose.** The device is available when the
/// first view is made, but the pipelines are deliberately NOT built until the
/// first draw: building several at once from separate instances trips Metal's
/// XPC shader compiler, so `ensurePipelineReady` below builds them lazily
/// with a backoff, and external window creation queues behind it.
/// Constructing this object eagerly at startup would not change that; it holds
/// the results, it does not schedule the work.
///
/// **Deliberately NOT here**, because they are per-surface rather than shared:
/// the command queue, the background-alpha buffer and the cursor-blink buffer.
/// Each external surface makes its own (see external window creation in
/// `ZonvieCore`), the alpha buffer carries an `isDecoratedSurface`-dependent
/// value, and a shared queue would serialise submission across surfaces.
///
/// The atlas upload transaction lives here too: `beginFlushTransaction` and
/// `endFlushTransaction`, opened and closed once per flush by
/// `ZonvieCore.on_flush_begin`/`on_flush_end`, whichever surfaces join it.
///
/// **Threading.** The pipelines are written once by whichever surface builds
/// them, on the thread that draws, and read by every surface's draw; every
/// macOS surface draws on the main thread, so they need no lock — the same
/// discipline they had as stored properties of the renderer. `linespace` is the
/// exception and carries `metricsLock`, which is a **leaf**: a surface may take
/// it while holding its own lock, and nothing under it calls back into a
/// surface. The atlas has locks of its own and documents them itself.
/// A grid's own font as on_grid_font reports it: the font, its cell, and the
/// pixel box the core clips the grid to.
struct GridFontPx {
    let fontId: UInt32
    let cellWidthPx: UInt32
    let cellHeightPx: UInt32
    let extentWidthPx: UInt32
    let extentHeightPx: UInt32
}

final class SharedRenderResources {
    let device: MTLDevice

    /// One glyph cache for every surface. It was the main renderer's private
    /// property, which is why an external surface had to reach through
    /// `mainTerminalView?.renderer` to sample it at all.
    let atlas: GlyphAtlas

    /// `linespace`, in drawable pixels. Global state — Neovim sends one value
    /// and `ZonvieCore.onLineSpace` applies it to one renderer — so it belongs
    /// beside the font metrics it adjusts rather than to a surface.
    private var linespacePx: Int32 = 0
    /// A **leaf** lock, in the sense of the lock rule: a surface may take it
    /// while holding its own, and nothing under it calls back into a surface.
    /// That is the point of moving `linespace` here. While it lived on the
    /// renderer under the renderer's lock, `cellHeightPx` could not be read
    /// inside a lock region on the same thread without deadlocking, and the
    /// call sites carried comments saying so.
    private let metricsLock = NSLock()

    /// End of the last commit guard band any surface ran
    /// (`GridSurfaceRenderer.waitCommitGuardBand`), so surfaces drawing on the
    /// same vsync share one wait instead of each spending their own. Main
    /// thread only (every surface draws there).
    var commitGuardBandLastEndNs: UInt64 = 0

    func setLineSpace(px: Int32) {
        metricsLock.lock()
        linespacePx = px
        metricsLock.unlock()
    }

    /// `linespace` in drawable pixels, as cellHeightPx folds it in.
    var lineSpacePx: Int32 {
        metricsLock.lock()
        defer { metricsLock.unlock() }
        return linespacePx
    }

    /// Grids drawn in their own font (on_grid_font). The core thread stages
    /// changes and publishes them with the flush that regenerates those
    /// grids' rows (commitGridFonts), so a frame never pairs rows of one font
    /// with the geometry of another. Read by draw, layout and input on the
    /// main thread; a leaf lock like `metricsLock`. Empty unless a window
    /// sets a per-grid font, so the common lookup is one lock and an empty
    /// probe.
    private var gridFontsLock = os_unfair_lock()
    private var gridFonts: [Int64: GridFontPx] = [:]
    /// Core thread only.
    private var stagedGridFonts: [Int64: GridFontPx] = [:]
    private var gridFontsStaged = false

    /// Core thread. `nil` = the grid is back on the global font, or gone.
    func setGridFont(_ gridId: Int64, _ font: GridFontPx?) {
        if let font { stagedGridFonts[gridId] = font } else { stagedGridFonts.removeValue(forKey: gridId) }
        gridFontsStaged = true
    }

    /// Core thread. A destroyed grid leaves both tables at once; other grids'
    /// staged changes still wait for their flush's commit.
    func dropGridFont(_ gridId: Int64) {
        stagedGridFonts.removeValue(forKey: gridId)
        os_unfair_lock_lock(&gridFontsLock)
        gridFonts.removeValue(forKey: gridId)
        os_unfair_lock_unlock(&gridFontsLock)
    }

    /// Core thread, at a committed flush end.
    func commitGridFonts() {
        guard gridFontsStaged else { return }
        gridFontsStaged = false
        os_unfair_lock_lock(&gridFontsLock)
        gridFonts = stagedGridFonts
        os_unfair_lock_unlock(&gridFontsLock)
    }

    /// The font the flush in progress draws `gridId` in, before
    /// commitGridFonts publishes it. Core thread only.
    func flushGridFont(_ gridId: Int64) -> GridFontPx? {
        stagedGridFonts[gridId]
    }

    /// Fill iRootRows and iLayers of `u` from the layers a surface draws
    /// this frame (zonvie_shader_fill_layers). Rects are in fragCoord
    /// space: `gridOrigin` (the surface's iGridOrigin) plus each layer's
    /// origin, which is relative to the root. Layers are placed in global
    /// cells (`cellWidthPx`/`cellHeightPx`) whatever the root's font; under a
    /// root in its own font every layer has a band of its own, as the core
    /// writes it, and so has a layer whose window has a shader chain.
    /// `scratch` is the surface's own, reused frame to frame.
    static func fillShaderLayers(
        _ u: inout zonvie_shader_uniforms,
        layers: [SurfaceLayerFrame],
        rootGridId: Int64,
        rootRows: Int,
        rootHasFont: Bool,
        gridOrigin: CGPoint,
        cellWidthPx: Float,
        cellHeightPx: Float,
        scratch: inout [zonvie_shader_layer]
    ) {
        scratch.removeAll(keepingCapacity: true)
        for entry in layers where entry.layer.gridId != rootGridId {
            let l = entry.layer
            let fontGrid = l.cellWidthPx > 0
            let surfaceCellBand = rootHasFont || l.hasShaderChain
            scratch.append(zonvie_shader_layer(
                grid_id: l.gridId,
                x_px: Float(gridOrigin.x) + l.originPx.x,
                y_px: Float(gridOrigin.y) + l.originPx.y,
                w_px: fontGrid ? Float(l.extentWidthPx) : Float(l.cols) * cellWidthPx,
                h_px: fontGrid ? Float(l.extentHeightPx) : Float(l.rows) * cellHeightPx,
                cell_w_px: fontGrid ? Float(l.cellWidthPx) : (surfaceCellBand ? cellWidthPx : 0),
                cell_h_px: fontGrid ? Float(l.cellHeightPx) : (surfaceCellBand ? cellHeightPx : 0),
                rows: UInt32(clamping: l.rows),
                cols: UInt32(clamping: l.cols),
                z: UInt32(clamping: l.z),
                flags: zonvie_shader_layer_flags(
                    (l.isFloat ? UInt32(ZONVIE_LAYER_FLOAT) : 0)
                    | (l.isMsg ? UInt32(ZONVIE_LAYER_MSG) : 0)
                    | (l.mouseEnabled ? UInt32(ZONVIE_LAYER_MOUSE_ENABLED) : 0))))
        }
        scratch.withUnsafeBufferPointer { buf in
            zonvie_shader_fill_layers(&u, buf.baseAddress, buf.count, UInt32(clamping: rootRows))
        }
    }

    func gridFont(_ gridId: Int64) -> GridFontPx? {
        os_unfair_lock_lock(&gridFontsLock)
        defer { os_unfair_lock_unlock(&gridFontsLock) }
        return gridFonts.isEmpty ? nil : gridFonts[gridId]
    }

    /// The row height `gridId` is drawn at: its own font's, else the global one.
    /// Scroll offsets and retained rows are measured in it.
    func rowHeightPx(_ gridId: Int64) -> Float {
        if let gf = gridFont(gridId) { return Float(gf.cellHeightPx) }
        return cellHeightPx
    }

    /// The whole table the flush in progress draws in. A surface commits it
    /// with its rows, under its own lock. Core thread only.
    func flushGridFonts() -> [Int64: GridFontPx] {
        stagedGridFonts
    }

    /// Fill a layer's per-grid font geometry from a surface's committed table.
    static func applyGridFont(from fonts: [Int64: GridFontPx], to layer: inout SurfaceLayer) {
        guard let gf = fonts[layer.gridId] else { return }
        layer.cellWidthPx = Int(gf.cellWidthPx)
        layer.cellHeightPx = Int(gf.cellHeightPx)
        layer.extentWidthPx = Int(gf.extentWidthPx)
        layer.extentHeightPx = Int(gf.extentHeightPx)
    }

    func setBackingScale(_ s: CGFloat) {
        // Eagerly, so cellWidthPx/cellHeightPx reflect the new scale before the
        // next draw: the grid is sized from them, and sizing it with @1x
        // metrics against an @2x drawable is a visible wrong row count.
        atlas.setBackingScale(s)
    }

    /// The font the atlas is currently rasterizing with. Chrome that must match
    /// the grid's text (the IME candidate window, tab labels) asks for it.
    var currentFontName: String { atlas.currentFontName }
    var currentPointSize: CGFloat { atlas.currentPointSize }

    /// Cell width in drawable pixels.
    var cellWidthPx: Float { atlas.fontMetricsSnapshot().width }

    /// Cell height in drawable pixels, `linespace` included.
    ///
    /// `fontMetricsSnapshot()` reads all four font metrics together under the
    /// atlas's own lock (the core/RPC thread writes them there); `linespace` is
    /// a separate field under `metricsLock`. Two snapshots, but neither field
    /// can be internally torn.
    var cellHeightPx: Float {
        metricsLock.lock()
        let ls = linespacePx
        metricsLock.unlock()
        // `linespace` may be negative (Neovim allows it to tighten rows under a
        // font that reserves too much room), so the sum has to stay positive:
        // the grid divides the drawable by this to get its row count, and rows
        // cannot be measured in zero pixels.
        return max(1, atlas.fontMetricsSnapshot().height + Float(ls))
    }

    /// The grid pipeline and its sampler. `ensurePipelineReady` treats these
    /// two being non-nil as "ready"; everything below is optional extra.
    var pipeline: MTLRenderPipelineState?
    var sampler: MTLSamplerState?

    /// The 2-pass blur pair, and the single-pass replacement that supersedes it
    /// when the device supports raster order groups. Nil falls back to the pair.
    var backgroundPipeline: MTLRenderPipelineState?
    var glyphPipeline: MTLRenderPipelineState?
    var unifiedBlurPipeline: MTLRenderPipelineState?

    /// back buffer -> drawable, as a render pass rather than a blit: a blit's
    /// internal shader cannot be cached in an MTLBinaryArchive, and there is no
    /// XPC compiler service after fork().
    var copyPipeline: MTLRenderPipelineState?
    var copyVertexBuffer: MTLBuffer?
    /// The main surface's rounded editor card (ps_island); nil leaves the
    /// card undrawn and the composite falls back to the plain inset pad.
    var islandPipeline: MTLRenderPipelineState?
    /// Split islands' cards (ps_split_islands); nil falls back to the plain inset pad.
    var splitIslandsPipeline: MTLRenderPipelineState?

    /// The bloom chain: extract, the Dual Kawase down/up pair, the composite,
    /// the occlusion pass that keeps glow off covered rows, and the bilinear
    /// sampler every one of them reads with.
    var glowExtractPipeline: MTLRenderPipelineState?
    var kawaseDownPipeline: MTLRenderPipelineState?
    var kawaseUpPipeline: MTLRenderPipelineState?
    var glowCompositePipeline: MTLRenderPipelineState?
    var glowOccludePipeline: MTLRenderPipelineState?
    var bilinearSampler: MTLSamplerState?

    /// User post-process chains. Two of them: a decorated surface (cmdline,
    /// message panels, popupmenu) takes the opaque chain, every editor surface
    /// takes the main one. When the config names no separate decorated shader
    /// the two are identical and the second just aliases the first.
    /// The Shadertoy clock every surface measures `iTime` from, so a shader's
    /// phase matches across windows. This was the main window's own timing
    /// state, which every other surface then inherited from.
    let shaderTimeBase = SurfaceShaderTiming()

    /// The cursor a shader draws against — one, because there is one cursor.
    /// See `SurfaceShaderCursor` for why it stopped living on a surface.
    lazy var shaderCursor = SurfaceShaderCursor(timeBase: shaderTimeBase)

    var customShaderPipelines: [CustomShaderPipeline] = []
    var customShaderPipelinesDecorated: [CustomShaderPipeline] = []

    /// Which of the two a surface draws with. Asked of the object that owns
    /// both, so the surfaces differ by the argument rather than by shape: the
    /// main renderer used to name its chain directly and ExternalGridView had
    /// its own selector.
    func customShaderChain(decorated: Bool) -> [CustomShaderPipeline] {
        decorated ? customShaderPipelinesDecorated : customShaderPipelines
    }
    /// Where the user chain runs relative to bloom, and whether any shader in
    /// it animates (which keeps the draw loop alive). Both are properties of
    /// the loaded chain, so they belong with it.
    var customShaderPostProcess: ZonvieConfig.ShaderPostProcess = .afterBloom
    var anyCustomShaderNeedsAnimation: Bool = false
    /// True when the config.toml chain or any chain defined from Neovim reads
    /// the cell-age inputs: the union, because the core stamps for that union
    /// and a switch must find the stores already filled. Gates the cell-age
    /// stores on every surface.
    private(set) var shaderWantsEditInputs: Bool = false
    /// The same union for the cell text. Gates the cell-text stores' staging
    /// on every surface. Their row writes are not gated: the core sends rows
    /// only while this union reads cell text, and resends every row itself
    /// when it turns on.
    private(set) var shaderWantsCellText: Bool = false
    /// `!customShaderPipelines.isEmpty` published for the core thread
    /// (ZonvieCore prepareExternalVertexArray, run from on_vertices_row). The
    /// arrays are rewritten on the main thread by a switch, so the core
    /// thread must not read them; main-thread readers keep the arrays.
    let shaderChainActive = OSAllocatedUnfairLock(initialState: false)
    /// True when the active chain reads the cell-age inputs / the cell text:
    /// what a surface binds for the chain it draws.
    private(set) var activeChainUsesEditInputs: Bool = false
    private(set) var activeChainUsesCellText: Bool = false
    /// True when the active chain reads iPrevFrame. Gates the feedback pair
    /// and its copy pass, on every surface.
    private(set) var shaderWantsPrevFrame: Bool = false
    /// True when the active chain declared `@zonvie-owns-cursor`.
    private(set) var shaderOwnsCursor: Bool = false

    /// The core the chains are declared to and read from. Main thread only,
    /// never from inside a core callback.
    var shaderCorePointer: () -> OpaquePointer? = { nil }
    /// Fired on the main thread after the active chain changed, with whether
    /// "no chain" and "a chain" traded places. The owner of the surfaces
    /// invalidates each one's iPrevFrame history, redraws them, and on a
    /// presence change redoes the decorated surfaces' background, which
    /// depends on whether a chain is active.
    var onActiveShaderChainChanged: ((_ presenceChanged: Bool) -> Void)?
    /// Fired on the main thread after the core was told new config-chain
    /// input flags. The core fills an input that turned on at its next
    /// flush, but runs none for this call, and with nothing changing on
    /// screen Neovim sends none: the owner drives one. (An input a defined
    /// chain turns on is filled by the core itself.)
    var onShaderConfigInputsChanged: (() -> Void)?
    /// Fired on the main thread after `windowChainRevision` advanced. The
    /// owner redraws every surface and drives one flush, which is what
    /// carries a changed assignment into the surface layout.
    var onWindowShaderChainsChanged: (() -> Void)?

    /// Main thread. grid id -> chain name, as of the last syncShaderChainsFromCore.
    private(set) var windowChainNames: [Int64: String] = [:]
    /// Advances when `windowChainNames` changed, or when a chain was compiled
    /// or dropped while a window has one. A surface reconciles its window
    /// chains when this differs from the value it last saw.
    private(set) var windowChainRevision: UInt64 = 0

    /// iBelowFloats of a window chain whose window is not a float: one texel
    /// of the default background. One texture for every surface, made at
    /// first need and rewritten when the colour changes. Draw thread.
    private var windowChainBackground: (texture: MTLTexture, rgba: UInt32)?

    func windowChainBackgroundTexture(clearColor: MTLClearColor) -> MTLTexture? {
        func byte(_ v: Double) -> UInt32 { UInt32((max(0, min(1, v)) * 255).rounded()) }
        // rgba8Unorm in memory order: r, g, b, a.
        var rgba = byte(clearColor.red) | byte(clearColor.green) << 8
            | byte(clearColor.blue) << 16 | byte(clearColor.alpha) << 24
        if let held = windowChainBackground, held.rgba == rgba { return held.texture }
        let texture: MTLTexture
        if let held = windowChainBackground {
            texture = held.texture
        } else {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
            desc.usage = .shaderRead
            guard let made = device.makeTexture(descriptor: desc) else { return nil }
            made.label = "WindowChain.background"
            texture = made
        }
        texture.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &rgba, bytesPerRow: 4)
        windowChainBackground = (texture, rgba)
        return texture
    }

    /// The two draws that lay a translucent window's chain result over the
    /// frame under it: `cover` scales the destination by one minus the
    /// alpha of what it draws (the window's own picture) and raises the
    /// destination's alpha by it; `add` then adds the colour of what it draws
    /// (the chain's result, premultiplied like its input) and leaves alpha.
    /// Together: result + below * (1 - window alpha). The window's coverage
    /// is its own, whatever alpha the chain wrote, so a chain that does not
    /// keep alpha still leaves the window translucent.
    /// Made at the first translucent window with a chain, from a reconcile.
    private(set) var windowChainBlendPipelines: (cover: MTLRenderPipelineState, add: MTLRenderPipelineState)?

    func ensureWindowChainBlendPipelines() {
        guard windowChainBlendPipelines == nil, let ctx = shaderCompileContext,
              let vs = ctx.library.makeFunction(name: "vs_copy"),
              let fs = ctx.library.makeFunction(name: "ps_copy") else { return }
        func make(_ configure: (MTLRenderPipelineColorAttachmentDescriptor) -> Void) -> MTLRenderPipelineState? {
            let d = Self.makeCopyPipelineDescriptor(
                vsCopy: vs, fsCopy: fs, vertexDescriptor: ctx.copyVertexDesc, pixelFormat: ctx.pixelFormat)
            let a = d.colorAttachments[0]!
            a.isBlendingEnabled = true
            a.rgbBlendOperation = .add
            a.alphaBlendOperation = .add
            configure(a)
            return try? device.makeRenderPipelineState(descriptor: d)
        }
        guard let cover = make({
            $0.sourceRGBBlendFactor = .zero
            $0.destinationRGBBlendFactor = .oneMinusSourceAlpha
            $0.sourceAlphaBlendFactor = .one
            $0.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }), let add = make({
            $0.sourceRGBBlendFactor = .one
            $0.destinationRGBBlendFactor = .one
            $0.sourceAlphaBlendFactor = .zero
            $0.destinationAlphaBlendFactor = .one
        }) else {
            ZonvieCore.appLog("[WindowChain] ERROR: blend pipelines could not be made; a translucent window's chain result overwrites")
            return
        }
        windowChainBlendPipelines = (cover, add)
    }

    /// The compiled chain a window draws with; nil while it has none compiled.
    func windowChain(forGrid gridId: Int64) -> (name: String, chain: CompiledShaderChain)? {
        guard let name = windowChainNames[gridId], let chain = namedShaderChains[name],
              !chain.pipelines.isEmpty else { return nil }
        return (name, chain)
    }

    /// The config.toml chain, compiled once per pipeline build.
    private(set) var defaultShaderChain = CompiledShaderChain.empty
    /// Chains defined from Neovim, by name, at the generation compiled.
    private var namedShaderChains: [String: CompiledShaderChain] = [:]
    /// What chain compiles need; nil until the pipelines are built.
    private var shaderCompileContext: ShaderCompileContext?
    /// Set by buildCustomShaderPipelines: before it a chain notification
    /// has nothing to compile against and is ignored.
    private var shaderPipelinesBuilt = false
    /// The core's active selection as of the last sync.
    private var activeShaderSelection: ActiveShaderSelection = .defaultChain
    /// Which chain the arrays point at (label and generation); nil before
    /// the first apply after a pipeline build.
    private var appliedShaderChain: (label: String, generation: UInt32)?
    /// The config chain's flags as of the last zonvie_core_set_shader_inputs_enabled.
    private var shaderConfigInputFlagsSent: UInt32 = 0
    /// The iCellAge state of every surface, keyed the way the core stamps it.
    let cellAge = SurfaceCellAgeStores()
    /// The iCellText state of every surface, keyed the same way.
    let cellText = SurfaceCellTextStores()

    /// True when a shader declared @zonvie-owns-cursor and can draw it now.
    /// Every surface that draws a native cursor or its glow consults this, or
    /// the shader and the native pass both draw (or neither does).
    ///
    /// `guicursor` still decides the SHAPE — it reaches the shader as
    /// iCurrentCursorStyle. What the marker overrides is only WHO draws: a
    /// shader that opts into the cursor owns every shape, block included, and
    /// takes on inverting the glyph under a block itself.
    func shaderDrawsCursorNow() -> Bool {
        guard shaderOwnsCursor else { return false }
        // The shader can only draw from iCurrentCursor. Until a cursor rect has
        // been published the native pass stays in charge, or nothing draws the
        // cursor at all.
        let cur = shaderCursor.snapshot().current
        return cur.2 > 0 && cur.3 > 0
    }

    /// Seconds on the shared shader clock, the base iTime and iTimeLastEdit
    /// are measured in. Zero before any surface drew with a shader, which
    /// reads as "never edited".
    func shaderTimeNow() -> Float {
        let start = shaderTimeBase.startTimeSec
        return start == 0 ? 0 : Float(CACurrentMediaTime() - start)
    }

    /// Why the last pipeline build failed, for the draw that skips on it.
    private(set) var initializationError: String?
    private var pipelineNeedsBuilding = true
    private var pipelineRetryDelaySeconds: TimeInterval = 0.1
    private var pipelineRetryNotBefore: CFAbsoluteTime = 0
    /// Every surface a missing pipeline turned away since the last wake, so
    /// the retry (or another surface's successful build) wakes all of them,
    /// not only the one that attempted the build. Main thread.
    private let viewsAwaitingPipeline = NSHashTable<MTKView>.weakObjects()
    /// The archive compiled pipelines are cached in, so later launches skip
    /// the XPC compiler service.
    private var binaryArchive: MTLBinaryArchive?
    /// Path to the binary archive file for caching pipeline states
    static var binaryArchivePath: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let zonvieDir = appSupport.appendingPathComponent("zonvie", isDirectory: true)
        try? FileManager.default.createDirectory(at: zonvieDir, withIntermediateDirectories: true)
        return zonvieDir.appendingPathComponent("pipeline_cache.metallib")
    }

    init(device: MTLDevice, atlas: GlyphAtlas) {
        self.device = device
        self.atlas = atlas
    }

    // MARK: - The atlas upload transaction

    /// What opening the transaction produced. All six were locals of the
    /// surface's `beginFlush`; they are results of the transaction, not state
    /// of any surface.
    struct FlushTransactionOpened {
        var needsCoreInvalidation = false
        var didCpuSync = false
        var syncedWasRecreate = false
        var didBlit = false
        var prepareUs: Double = 0
        var commitUs: Double = 0
    }

    enum FlushTransactionBegin {
        case opened(FlushTransactionOpened)
        /// The flush must be dropped. The caller owns tearing down its own
        /// bracket; the string says why, for its log line.
        case drop(String)
    }

    /// Open the atlas upload transaction for this flush: prepare the back
    /// texture and, when it was rebuilt, encode the blit that carries the old
    /// contents forward.
    ///
    /// **`queue` must be the queue the main surface draws on.** That is what
    /// lets the main surface sample the atlas with no reader admission: one
    /// queue already orders blit-before-sample by submission. Every other
    /// surface has its own queue and pays `beginExternalRead`, which encodes an
    /// explicit wait for the blit's completion event. Handing this a different
    /// queue would remove the main surface's guarantee silently, and the only
    /// symptom would be sampling a half-written atlas.
    func beginFlushTransaction(queue: MTLCommandQueue, perfEnabled: Bool) -> FlushTransactionBegin {
        var out = FlushTransactionOpened()

        // Phase 1: handle non-GPU cases (rebuild, CPU sync, no-op).
        // Phase 2: only create a Metal command buffer if a GPU blit is needed.
        // This avoids leaking IOAccelerator GPU memory regions from uncommitted
        // command buffers (observed: ~70 leaked regions/sec without this).
        let tPrepare = perfEnabled ? CFAbsoluteTimeGetCurrent() : 0
        let prepResult = atlas.prepareBackTexture()
        if perfEnabled {
            out.prepareUs = (CFAbsoluteTimeGetCurrent() - tPrepare) * 1_000_000
        }
        out.needsCoreInvalidation = prepResult.needsCoreInvalidation
        out.didCpuSync = prepResult.didCpuSync
        out.syncedWasRecreate = prepResult.syncedWasRecreate
        if prepResult.shouldAbort {
            return .drop("atlas prepare failed, dropping flush")
        }
        guard prepResult.needsGpuBlit else { return .opened(out) }

        // Commit the blit without waiting on the surface's own in-flight work:
        // waiting blocked the core thread (grid_mu held) on a full-texture
        // round-trip per flush under atlas-full churn. A later back-texture
        // consumer polls the command and retries if it is still in flight; no
        // redraw callback may wait for it while grid_mu is held.
        //
        // beginAtlasWrite()/endAtlasWrite() is a separate, much cheaper gate
        // against another surface's queue reading the texture this blit
        // overwrites, and returns immediately when no external read is
        // outstanding. Held across cmd.commit() (as on every exit path below)
        // so no new external read is admitted before submission.
        guard atlas.beginAtlasWrite() else {
            // Fail-closed (see beginAtlasWrite's doc comment): drop this
            // flush's atlas blit rather than mutate a texture an external read
            // has not finished with. atlas_reset/back-sync state is untouched,
            // so the next flush attempt retries it.
            atlas.endAtlasWrite()
            return .drop("atlas write blocked by in-flight external reads, dropping flush")
        }
        guard let cmd = queue.makeCommandBuffer() else {
            atlas.endAtlasWrite()
            atlas.cancelPendingBackTextureBlit()
            return .drop("commandBuffer creation failed for atlas blit, dropping flush")
        }
        guard atlas.encodeBackTextureBlit(commandBuffer: cmd) else {
            // cmd was already created (driver-side resources reserved at
            // creation, per the IOAccelerator leak note in CLAUDE.md); nothing
            // was encoded into it, but it must still be committed — an
            // uncommitted MTLCommandBuffer left to ARC deallocation does not
            // reliably release those resources, and this path can repeat on
            // every flush attempt while the driver stays under pressure.
            cmd.commit()
            atlas.endAtlasWrite()
            return .drop("atlas blit encode failed, dropping flush")
        }
        // Signal on this SAME command buffer, before commit, so the event only
        // reaches this generation once the GPU has actually finished the blit —
        // endAtlasWrite() below reopens the CPU-side admission gate immediately
        // (no waiting), but readers' beginAtlasExternalRead() wait-encode still
        // orders their GPU work strictly after this blit via the event,
        // independent of when endAtlasWrite() runs.
        let blitGen = atlas.encodeBlitCompletionSignal(into: cmd)
        // If the GPU stops executing this buffer before reaching the signal
        // command above (device loss, driver error), the event never reaches
        // blitGen and any reader already waiting on it would hang forever —
        // see recoverFailedBlit's doc comment.
        let atlasForBlitCompletion = atlas
        cmd.addCompletedHandler { completedCmd in
            if completedCmd.status != .completed {
                atlasForBlitCompletion.recoverFailedBlit(generation: blitGen)
            }
        }
        let tCommit = perfEnabled ? CFAbsoluteTimeGetCurrent() : 0
        cmd.commit()
        atlas.endAtlasWrite()
        if perfEnabled {
            out.commitUs = (CFAbsoluteTimeGetCurrent() - tCommit) * 1_000_000
        }
        atlas.setPendingBackBlit(cmd)
        out.didBlit = true
        return .opened(out)
    }

    enum FlushTransactionClose {
        /// The atlas published. The texture is the front one this flush's UVs
        /// address, for the surface to freeze into its committed set.
        case published(texture: MTLTexture?)
        /// A reader or a prior blit is still active. Staging is preserved and
        /// the caller retries the frame without publishing its UVs. The string
        /// says which half deferred, for the caller's log line.
        case deferred(String)
    }

    // Shadertoy iDate cache: Calendar(identifier:) construction plus
    // dateComponents() ran every frame (up to 60Hz while an animated custom
    // shader is active) purely to fill a uniform that effects use at
    // wall-clock, not frame, granularity. Reuse the Calendar and recompute the
    // components at most once per second. Shared because it is a wall clock:
    // every surface would have computed the same value.
    private let shaderDateCalendar = Calendar(identifier: .gregorian)
    private var shaderDateCacheSecond: Int = -1
    private var shaderDateCache: (year: Float, month: Float, day: Float, secsInDay: Float) = (0, 0, 0, 0)

    /// line up seamlessly across ext-cmdline / ext-popupmenu / extra OS
    /// windows. `windowOffset` is the current view's top-left corner in
    /// the main window's drawable pixels (top-left origin); `windowSize`
    /// is the current view's own drawable size.
    ///
    /// Each caller passes the result inline via `setFragmentBytes`, so
    /// multiple MTKViews animating at 60fps never race on a shared
    /// buffer.
    ///
    /// `cursorVisible` says whether the cursor is drawn on the surface being
    /// shaded this frame. iCurrentCursor is one global rect handed to every
    /// surface, so without it a shader that owns the cursor paints it on every
    /// window whose drawable covers that screen position. `cmdlineCursorVisible`
    /// also counts the cursor as on this surface while it sits on the
    /// ext-cmdline: that window always lies over the main window, so the
    /// cursor's light spills past its edge while the body it would paint
    /// stays under the cmdline's own. `gridOrigin` and
    /// `cellAgeGrid` place this surface's iCellAge texture: the main window's
    /// (grid 1) starts at its drawable's top-left; an external window's is
    /// indexed by its own grid.
    func makeShaderUniforms(
        screenResolution: CGSize,
        windowOffset: CGPoint,
        windowSize: CGSize,
        backingScale: CGFloat,
        timing: SurfaceShaderTiming? = nil,
        cursorVisible: Bool,
        cmdlineCursorVisible: Bool = false,
        gridOrigin: CGPoint = .zero,
        rootCellPx: (Float, Float)? = nil,
        cellAgeGrid: Int64 = 1,
        /// False for a surface whose own chain will not read these uniforms
        /// (they are made for its window chains): the rect is then not
        /// logged as handed to that surface's shader.
        logCursor: Bool = true,
        lastLoggedCursor: inout (Float, Float, Float, Float)
    ) -> zonvie_shader_uniforms {
        let state = timing ?? shaderTimeBase
        let now = CACurrentMediaTime()
        // One iTime origin for every surface, set by whichever draws first:
        // iTimeCursorChange is measured against shaderTimeBase, so a surface
        // with an origin of its own would see cursor changes shifted in time.
        if shaderTimeBase.startTimeSec == 0 {
            shaderTimeBase.startTimeSec = now
        }
        if state.lastTimeSec == 0 {
            state.startTimeSec = shaderTimeBase.startTimeSec
            state.lastTimeSec = now
        }
        let iTime = Float(now - state.startTimeSec)
        let dt = Float(max(0, now - state.lastTimeSec))
        state.lastTimeSec = now
        if dt > 0 {
            let instant = 1.0 / dt
            state.emaFrameRate = state.emaFrameRate * 0.9 + instant * 0.1
        }

        var uniforms = zonvie_shader_uniforms()
        uniforms.iResolution.0 = Float(screenResolution.width)
        uniforms.iResolution.1 = Float(screenResolution.height)
        uniforms.iResolution.2 = 1.0
        uniforms.iTime = iTime
        uniforms.iTimeDelta = dt
        uniforms.iFrame = state.frameIndex
        uniforms.iSampleRate = 44100.0
        uniforms.iFrameRate = state.emaFrameRate
        uniforms.iWindowOffset.0 = Float(windowOffset.x)
        uniforms.iWindowOffset.1 = Float(windowOffset.y)
        uniforms.iWindowSize.0 = Float(windowSize.width)
        uniforms.iWindowSize.1 = Float(windowSize.height)
        // Ghostty 1.1+ cursor uniforms. Taken as one snapshot: the submit
        // thread writes those fields as a unit, so reading them individually
        // could mix a new rect with a stale colour or timestamp for one frame.
        // Already in screen space — `evaluate` folded each endpoint's
        // displacement in when it accepted that endpoint.
        let cursor = shaderCursor.snapshot()
        let cursorCur = cursor.current
        // Log the value the shader actually receives, not the one some
        // upstream stage computed — the two came apart once already, when a
        // re-projected rect stayed in the staging slot. Emitted only when it
        // changes, so this stays off the per-frame cost.
        if logCursor, ZonvieCore.appLogEnabled, cursorCur != lastLoggedCursor {
            lastLoggedCursor = cursorCur
            // `scale` is this window's, because the rect is in ITS drawable
            // pixels whatever grid published it — an external surface converts
            // into this space before forwarding. It rides on the rect rather
            // than on a resize line: resizeExternalWindows stopped carrying a
            // shared one when each window started converting with its own, and
            // the cmdline's window is skipped by that loop entirely.
            ZonvieCore.appLog(
                "[shader_cursor] x=\(cursorCur.0) y=\(cursorCur.1) w=\(cursorCur.2) h=\(cursorCur.3) grid=\(cursor.gridId) scale=\(backingScale)"
            )
        }
        uniforms.iCurrentCursor = cursorCur
        uniforms.iPreviousCursor = cursor.previous
        uniforms.iCurrentCursorColor = cursor.currentColor
        uniforms.iPreviousCursorColor = cursor.previousColor
        uniforms.iTimeCursorChange = cursor.changeTimeSec
        // Zonvie edit-effect uniforms; cellHeightPx is the row height,
        // 'linespace' included. Decided from the same snapshot as the rect so
        // the two cannot disagree for a frame.
        let visible = cursorVisible ||
            (cmdlineCursorVisible && cursor.gridId == ZonvieCore.cmdlineGridId)
        // iCellSize is the surface root's cell (`rootCellPx` for a root in
        // its own font); the cursor grid's own cell classifies bar/block
        // against the cell the cursor is drawn in.
        let rootCell = rootCellPx ?? (cellWidthPx, cellHeightPx)
        let cursorFont = gridFont(cursor.gridId)
        zonvie_shader_fill_edit_uniforms(
            &uniforms, rootCell.0, rootCell.1,
            cursorFont.map { Float($0.cellWidthPx) } ?? rootCell.0,
            cursorFont.map { Float($0.cellHeightPx) } ?? rootCell.1,
            Float(gridOrigin.x), Float(gridOrigin.y),
            cellAge.lastEdit(grid: cellAgeGrid), visible, activeChainUsesEditInputs)
        // Shadertoy iDate: (year, month [1..12], day, seconds-in-day).
        // Shadertoy's howto lists the fields as "Year, month, day,
        // time in seconds" without specifying month indexing. Forward
        // Calendar's .month component verbatim (already 1..12), which
        // matches the most common interpretation.
        // The components are recomputed at most once per wall-clock second
        // (see shaderDateCache doc above); the sub-second part of .w is added
        // every frame, so it runs continuously as on Windows rather than in
        // 1s steps.
        let wallDate = Date()
        let wallTime = wallDate.timeIntervalSince1970
        let wallSecond = Int(wallTime)
        if wallSecond != shaderDateCacheSecond {
            shaderDateCacheSecond = wallSecond
            let comp = shaderDateCalendar.dateComponents(
                [.year, .month, .day, .hour, .minute, .second],
                from: wallDate
            )
            let secsInDay: Float =
                Float(comp.hour ?? 0) * 3600.0 +
                Float(comp.minute ?? 0) * 60.0 +
                Float(comp.second ?? 0)
            shaderDateCache = (Float(comp.year ?? 0), Float(comp.month ?? 1), Float(comp.day ?? 0), secsInDay)
        }
        uniforms.iDate.0 = shaderDateCache.year
        uniforms.iDate.1 = shaderDateCache.month
        uniforms.iDate.2 = shaderDateCache.day
        uniforms.iDate.3 = shaderDateCache.secsInDay + Float(wallTime - Double(wallSecond))
        // iMouse unimplemented on macOS — stays zero.

        state.frameIndex &+= 1
        return uniforms
    }

    /// Close the transaction: publish this flush's staged CPU pixels, then swap
    /// the front texture the UVs address. Both halves, because a caller that
    /// did the first and skipped the second would publish UVs into a texture
    /// that had not been replaced.
    func endFlushTransaction() -> FlushTransactionClose {
        guard atlas.endFlushUploadTransaction() else {
            return .deferred("atlas upload writer unavailable")
        }
        let commit = atlas.commitAndSnapshotFrontTexture()
        guard commit.committed else {
            return .deferred("atlas back-sync still pending or failed")
        }
        return .published(texture: commit.texture)
    }

    /// Register a read of the atlas from a queue other than the one the blit
    /// rides, snapshot what the caller needs, and encode a GPU wait for the
    /// latest blit — all as one step under the atlas's gate lock. Returns nil
    /// when a writer's intent blocks admission; the caller abandons the frame.
    ///
    /// Non-blocking, because every surface draws on the main thread.
    func beginExternalRead<T>(commandBuffer cmd: MTLCommandBuffer, snapshot: () -> T?) -> T? {
        atlas.beginExternalRead(commandBuffer: cmd, snapshot: snapshot)
    }

    /// Leave the reader group. Called from the completion handler of the
    /// command buffer whose render pass the matching `beginExternalRead`
    /// covered — never skipped, or the atlas's writer gate wedges.
    func endExternalRead() {
        atlas.endExternalRead()
    }

    /// Close the transaction of a bracket that will not publish.
    func abortFlushTransaction() {
        _ = atlas.endFlushUploadTransaction()
    }
}

/// Encode one row-scroll blit through a scratch texture, making the encoder on
/// first use.
///
/// The encoder is `inout` so a surface with several layers to move batches them
/// into ONE blit encoder — which is what GridSurfaceRenderer does across its
/// layer loop. ExternalGridView moves one region and ends the encoder straight
/// after; it passes a local that starts nil.
///
/// Returns false when the scratch texture or the encoder could not be made. The
/// caller then redraws those rows instead of moving them.
func encodeSurfaceRowScrollBlit(
    plan: RowScrollBlitPlan,
    backTexture: MTLTexture,
    scratch: SurfaceScrollScratchTexture,
    device: MTLDevice,
    commandBuffer: MTLCommandBuffer,
    encoder: inout MTLBlitCommandEncoder?
) -> Bool {
    if encoder == nil {
        scratch.ensure(
            device: device,
            drawableSize: CGSize(width: backTexture.width, height: backTexture.height),
            pixelFormat: backTexture.pixelFormat
        )
        encoder = commandBuffer.makeBlitCommandEncoder()
    }
    guard let blit = encoder, let scratchTexture = scratch.texture else { return false }
    encodeRowScrollBlit(blit, backTexture: backTexture, scratch: scratchTexture, plan: plan)
    return true
}

/// One surface's Shadertoy clock. Each surface counts its own frames, but they
/// all measure `iTime` from the same start so a shader's phase matches across
/// windows; `SharedRenderResources.shaderTimeBase` holds that start.
///
/// This was nested inside GridSurfaceRenderer, so ExternalGridView had to name
/// `GridSurfaceRenderer.ShaderViewTimingState` for a value that is not the main
/// window's.
final class SurfaceShaderTiming {
    var frameIndex: Int32 = 0
    var startTimeSec: CFTimeInterval = 0
    var lastTimeSec: CFTimeInterval = 0
    var emaFrameRate: Float = 60.0
    init() {}
}

/// The cursor a shader draws against: one across the main window and every
/// external one, because there is one cursor.
///
/// Held in SCREEN space — the smooth-scroll displacement already folded in —
/// because that is what a cursor shader draws against and what "the cursor
/// moved" has to mean. The rect the core measures is in vertex space, which
/// shifts by a whole row on every scroll step while the displacement cancels it
/// and the cursor stays put on the glass. Rotating on that would restart the
/// trail every step, so it never plays out.
///
/// This lived on GridSurfaceRenderer under that surface's lock, so every other
/// surface asked the main renderer for permission before touching it and
/// published through it — the last place an external surface reached into the
/// main one for something that is not the main window's own. It has its own
/// lock now, taken as a leaf: a surface may hold its own lock across a call
/// here, and nothing here calls back out.
final class SurfaceShaderCursor {
    typealias Rect = (Float, Float, Float, Float)
    typealias Color = (Float, Float, Float, Float)

    /// What the shader is handed, and where it came from.
    struct Snapshot {
        var current: Rect
        var previous: Rect
        var currentColor: Color
        var previousColor: Color
        var changeTimeSec: Float
        var gridId: Int64
    }

    private let lock = NSLock()
    /// Read inside this type's lock, but NOT protected by it: the time base is
    /// written by whichever surface draws first, once, as it goes from 0 to a
    /// fixed origin. A pre-existing unsynchronised transition, named here so
    /// the lock below is not read as covering it.
    private let timeBase: SurfaceShaderTiming

    /// Sub-pixel movement is not a cursor move; it is the ease sliding the
    /// cursor along. Rotating on it would restart the trail every frame.
    private static let moveEpsilonPx: Float = 0.5

    private var current: Rect = (0, 0, 0, 0)
    private var previous: Rect = (0, 0, 0, 0)
    private var currentColor: Color = (0, 0, 0, 0)
    private var previousColor: Color = (0, 0, 0, 0)
    private var changeTimeSec: Float = 0

    /// The rect as the core measured it, and the grid it belongs to. Turned
    /// into the screen-space state above by `evaluate`, once the frame's
    /// displacement for that grid is known.
    private var rawRect: Rect = (0, 0, 0, 0)
    private var rawColor: Color = (0, 0, 0, 0)
    private var gridId: Int64 = 0

    /// Cursor state measured during a flush, held until that flush commits.
    ///
    /// The rect describes the cursor vertices of the flush that measured it,
    /// and those only reach the screen at commit. Publishing at submit put the
    /// NEXT flush's cursor position into the uniforms while the screen still
    /// showed the previous one — a row apart mid-scroll, which is a cursor
    /// shader firing off the cursor for that frame. Only the staging surface's
    /// own commit publishes it: the main surface commits first when it joins
    /// a flush, and publishing an external window's cursor there paired it
    /// with that window's previous rows for any frame drawn before its commit.
    private var staged = SurfaceCommitStaged<(rect: Rect, color: Color, gridId: Int64)>()

    init(timeBase: SurfaceShaderTiming) {
        self.timeBase = timeBase
    }

    /// What the uniforms need, read in one critical section so a frame never
    /// sees a rect from one update beside a colour from another.
    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(
            current: current,
            previous: previous,
            currentColor: currentColor,
            previousColor: previousColor,
            changeTimeSec: changeTimeSec,
            gridId: gridId
        )
    }

    /// Stage the cursor state a flush just measured. Published by `publish()`
    /// when that flush commits — see `staged` for why it cannot go straight
    /// out. Called from the vertex-submit path (core/RPC thread) while a draw
    /// reads the published fields on the main thread.
    func stage(rect: Rect, color: Color, gridId grid: Int64, by surface: AnyObject) {
        lock.lock()
        staged.stage((rect: rect, color: color, gridId: grid), by: ObjectIdentifier(surface))
        lock.unlock()
    }

    /// What every surface's commit publishes last, in one order: the cursor
    /// rect this bracket measured, then the scroll compensation for the rows
    /// it landed, then the revision a draw settles against. Called under the
    /// surface's own lock, so a draw's settle-and-hold sees all three as one
    /// generation. The main surface used to release its compensation after
    /// its lock, and the external surface's was released by the main
    /// surface's commit.
    /// `bumpRevision` is false for a bracket that landed nothing: a new
    /// revision is a frame the surface cannot skip.
    func publishCommitTail(
        committedBy surface: AnyObject,
        publishScrollClears: () -> Void,
        commitRevision: inout UInt64,
        bumpRevision: Bool = true
    ) {
        publish(committedBy: surface)
        publishScrollClears()
        if bumpRevision { commitRevision &+= 1 }
    }

    /// Drop a measurement whose flush never committed.
    func dropStaged() {
        lock.lock()
        staged.drop()
        lock.unlock()
    }

    /// Hand the staged state to the shader uniforms, together with the vertices
    /// it describes. Called from every surface's commit.
    func publish(committedBy surface: AnyObject) {
        lock.lock()
        defer { lock.unlock() }
        guard let s = staged.take(committedBy: ObjectIdentifier(surface)) else { return }
        rawRect = s.rect
        rawColor = s.color
        gridId = s.gridId
    }

    /// Re-anchor after the WINDOW that owns the cursor moved.
    ///
    /// Writes through rather than staging: `stage` only reaches the uniforms at
    /// a commit, and a window drag produces none, so the shader would keep
    /// burning at the pre-move position.
    ///
    /// Translates rather than replaces: the cursor did not move relative to its
    /// text, so rotating previous/current would fire the cursor-move animation
    /// and drag a trail from where the window used to be. Both endpoints shift
    /// by the same delta and the change time is left alone.
    ///
    /// Ignored unless `grid` still owns the cursor, so a window that no longer
    /// has it cannot hijack it by being dragged.
    func reanchor(rect: Rect, gridId grid: Int64) {
        lock.lock()
        defer { lock.unlock() }
        guard gridId == grid else { return }
        let dx = rect.0 - rawRect.0
        let dy = rect.1 - rawRect.1
        guard dx != 0 || dy != 0 else { return }
        rawRect = rect
        current = (current.0 + dx, current.1 + dy, current.2, current.3)
        previous = (previous.0 + dx, previous.1 + dy, previous.2, previous.3)
        // A cursor update that arrived during the drag is still waiting for a
        // commit; move it by the same distance, or the commit would undo this
        // re-anchor. Shifted, not replaced: it may name a newer position than
        // the committed one `rect` projects.
        staged.update { s in
            if s.gridId == grid { s.rect = (s.rect.0 + dx, s.rect.1 + dy, s.rect.2, s.rect.3) }
        }
    }

    /// Fold this frame's displacement of the cursor's grid into the endpoints,
    /// rotating them only when the cursor actually moved ON SCREEN.
    ///
    /// Called from each surface's pre-draw, where the displacement it is about
    /// to render with is known. The measured rect alone cannot answer "did the
    /// cursor move": a scroll step shifts it a whole row while the compensating
    /// offset holds it still on the glass, and rotating there restarts the trail
    /// every step so it never plays out.
    ///
    /// - Parameter scrollOffsetPx: displacement of the cursor's grid for this
    ///   frame, or nil when the caller does not own that grid's cursor.
    /// Returns true when the endpoints moved, so the caller's draw gate can
    /// treat it as work: the rect is a whole-surface fragment input.
    /// The measured rect as one value, for a surface that must evaluate the
    /// cursor the frame it snapshotted draws. A surface takes it under its own
    /// lock beside its committed set, so a commit landing later in the frame
    /// (which publishes a newer rect here) cannot reach that frame's uniforms.
    struct Raw {
        var rect: Rect
        var color: Color
        var gridId: Int64
    }

    func rawSnapshot() -> Raw {
        lock.lock()
        defer { lock.unlock() }
        return Raw(rect: rawRect, color: rawColor, gridId: gridId)
    }

    @discardableResult
    func evaluate(scrollOffsetPx: Float?, raw: Raw? = nil) -> Bool {
        guard let scrollOffsetPx else { return false }
        lock.lock()
        defer { lock.unlock() }
        let base = raw ?? Raw(rect: rawRect, color: rawColor, gridId: gridId)
        let rect = (base.rect.0, base.rect.1 + scrollOffsetPx, base.rect.2, base.rect.3)
        let color = base.color
        let eps = Self.moveEpsilonPx
        let sameRect =
            abs(rect.0 - current.0) < eps &&
            abs(rect.1 - current.1) < eps &&
            abs(rect.2 - current.2) < eps &&
            abs(rect.3 - current.3) < eps
        let sameColor =
            color.0 == currentColor.0 &&
            color.1 == currentColor.1 &&
            color.2 == currentColor.2 &&
            color.3 == currentColor.3
        if sameRect && sameColor {
            // Keep the endpoint exact even when the move was below the
            // threshold, so a slow ease does not accumulate drift.
            current = rect
            return false
        }

        previous = current
        previousColor = currentColor
        current = rect
        currentColor = color
        // Reported in the same time base as every surface's iTime, which is why
        // that base is shared rather than the main window's.
        changeTimeSec = timeBase.startTimeSec != 0
            ? Float(CACurrentMediaTime() - timeBase.startTimeSec)
            : 0
        return true
    }
}

/// The iCellAge textures of every surface, over the core's shared store set
/// (zonvie_cell_age_*), which owns the CPU mirrors, their stamp rules and
/// their lock. Keyed the way the core stamps (`zonvie_cell_stamp.grid`): 1
/// for the main window's screen-space cells, otherwise the grid id of an
/// external window, indexed by that window's own grid.
///
/// The core thread applies stamps; each surface's draw syncs its store and
/// uploads it. Textures and upload scratch are touched only by the drawing
/// thread of the surface that owns the grid.
final class SurfaceCellAgeStores {
    private final class Texture {
        var texture: MTLTexture?
        var uploadScratch: [Float] = []
        var cache = zonvie_cell_age_cache()
    }

    private let stores: OpaquePointer
    private let textureLock = NSLock()
    private var textures: [Int64: Texture] = [:]  // Protected by textureLock

    init() {
        stores = zonvie_cell_age_create()!
    }

    deinit {
        zonvie_cell_age_destroy(stores)
    }

    /// Apply one flush's stamps, in the order the ABI documents. Core thread.
    func apply(_ stamps: UnsafeBufferPointer<zonvie_cell_stamp>, clear: Bool, now: Float) {
        zonvie_cell_age_apply(stores, stamps.baseAddress, stamps.count, clear, now)
    }

    /// Size `grid`'s store and return its texture with the mirror uploaded.
    /// Drawing thread. The texture is made only when the size changes.
    func texture(grid: Int64, cols: Int, rows: Int, device: MTLDevice) -> MTLTexture? {
        guard cols > 0, rows > 0 else { return nil }
        textureLock.lock()
        let t = textures[grid] ?? {
            let t = Texture()
            textures[grid] = t
            return t
        }()
        textureLock.unlock()

        var created = false
        if t.texture == nil || t.texture?.width != cols || t.texture?.height != rows {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .r32Float, width: cols, height: rows, mipmapped: false)
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            guard let tex = device.makeTexture(descriptor: desc) else { return nil }
            t.texture = tex
            created = true
        }
        let n = cols * rows
        if t.uploadScratch.count != n {
            t.uploadScratch = [Float](repeating: 0, count: n)
        }
        // Copy out under the store's lock, upload outside it: replace() on a
        // shared texture is a memcpy, but holding the core thread's peer lock
        // across it would put that thread behind a GPU-facing call. A fresh
        // texture holds garbage, so it forces the upload.
        var values: UnsafePointer<Float>?
        switch zonvie_cell_age_sync(stores, grid, UInt32(cols), UInt32(rows), created, &t.cache, &values) {
        case 0:
            return nil
        case 2:
            t.uploadScratch.withUnsafeMutableBufferPointer { dst in
                _ = memcpy(dst.baseAddress!, values!, n * MemoryLayout<Float>.size)
            }
            zonvie_cell_age_end_upload(stores)
        default:
            return t.texture
        }
        // Safe to rewrite in place: only the owning surface's draw samples it, after taking that surface's inflightSemaphore (value 1), which its last command buffer's completion signals.
        t.uploadScratch.withUnsafeBytes { raw in
            t.texture?.replace(
                region: MTLRegionMake2D(0, 0, cols, rows),
                mipmapLevel: 0,
                withBytes: raw.baseAddress!,
                bytesPerRow: cols * MemoryLayout<Float>.size
            )
        }
        return t.texture
    }

    /// iTimeLastEdit for one texture as of its last sync, so each surface
    /// gates its effect on its own edits.
    func lastEdit(grid: Int64) -> Float {
        textureLock.lock()
        defer { textureLock.unlock() }
        return textures[grid]?.cache.last_edit ?? 0
    }

    /// Forget an external window's store when that window goes away. Main
    /// thread, which is also where external windows draw, so no draw of
    /// `grid` can sit between its lookup and its sync and re-create the store.
    func drop(grid: Int64) {
        zonvie_cell_age_drop(stores, grid)
        textureLock.lock()
        textures.removeValue(forKey: grid)
        textureLock.unlock()
    }

    func removeAll() {
        zonvie_cell_age_remove_all(stores)
        textureLock.lock()
        textures.removeAll()
        textureLock.unlock()
    }
}

/// The iCellText textures of every surface, over the core's shared store set
/// (zonvie_cell_text_*). Keyed like SurfaceCellAgeStores. The core thread
/// writes rows; each surface's draw syncs its store and uploads it. A
/// texture's size follows the rows delivered to its store, not the surface.
final class SurfaceCellTextStores {
    private final class Texture {
        var texture: MTLTexture?
        var uploadScratch: [UInt32] = []
        var cache = zonvie_cell_text_cache()
        /// `uploadScratch` holds a copy the texture has not seen.
        var pendingUpload = false
    }

    private let stores: OpaquePointer
    private let textureLock = NSLock()
    private var textures: [Int64: Texture] = [:]  // Protected by textureLock

    init() {
        stores = zonvie_cell_text_create()!
    }

    deinit {
        zonvie_cell_text_destroy(stores)
    }

    /// Stage one row. Core thread.
    func apply(_ row: UnsafePointer<zonvie_cell_text_row>) {
        zonvie_cell_text_apply_row(stores, row)
    }

    /// Publish `grid`'s staged rows. Core thread, from the surface's commit
    /// under the lock its draw snapshots with.
    func commit(grid: Int64) {
        zonvie_cell_text_commit(stores, grid)
    }

    /// Drop the rows staged by a refused flush. Core thread.
    func discard() {
        zonvie_cell_text_discard(stores)
    }

    private func entry(grid: Int64) -> Texture {
        textureLock.lock()
        defer { textureLock.unlock() }
        if let t = textures[grid] { return t }
        let t = Texture()
        textures[grid] = t
        return t
    }

    /// Copy `grid`'s mirror out of the store when it changed. Drawing
    /// thread, under the surface's renderer lock so the copy pairs with the
    /// rows that lock snapshots; only a memcpy happens there, the GPU work
    /// is `texture`'s after the lock is released. False when no row has
    /// arrived yet.
    func stage(grid: Int64) -> Bool {
        let t = entry(grid: grid)
        var values: UnsafePointer<UInt32>?
        switch zonvie_cell_text_sync(stores, grid, t.texture == nil, &t.cache, &values) {
        case 0:
            return false
        case 2:
            let n = Int(t.cache.cols) * Int(t.cache.rows) * Int(ZONVIE_CELL_TEXEL_STRIDE)
            if t.uploadScratch.count != n {
                t.uploadScratch = [UInt32](repeating: 0, count: n)
            }
            t.uploadScratch.withUnsafeMutableBufferPointer { dst in
                _ = memcpy(dst.baseAddress!, values!, n * MemoryLayout<UInt32>.size)
            }
            zonvie_cell_text_end_upload(stores)
            t.pendingUpload = true
        default:
            break
        }
        return true
    }

    /// Return `grid`'s texture with the staged copy uploaded. Drawing
    /// thread, after `stage`, outside every lock. The texture is (re)made
    /// only when the store's cell grid changes.
    func texture(grid: Int64, device: MTLDevice) -> MTLTexture? {
        let t = entry(grid: grid)
        guard t.pendingUpload else { return t.texture }
        let cols = Int(t.cache.cols), rows = Int(t.cache.rows)
        if t.texture == nil || t.texture?.width != cols || t.texture?.height != rows {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba32Uint, width: cols, height: rows, mipmapped: false)
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            guard let tex = device.makeTexture(descriptor: desc) else { return nil }
            t.texture = tex
        }
        // Safe to rewrite in place: only the owning surface's draw samples it, after taking that surface's inflightSemaphore (value 1), which its last command buffer's completion signals.
        t.uploadScratch.withUnsafeBytes { raw in
            t.texture?.replace(
                region: MTLRegionMake2D(0, 0, cols, rows),
                mipmapLevel: 0,
                withBytes: raw.baseAddress!,
                bytesPerRow: cols * Int(ZONVIE_CELL_TEXEL_STRIDE) * MemoryLayout<UInt32>.size
            )
        }
        t.pendingUpload = false
        return t.texture
    }

    /// Forget an external window's store when that window goes away; see
    /// SurfaceCellAgeStores.drop for the threading.
    func drop(grid: Int64) {
        zonvie_cell_text_drop(stores, grid)
        textureLock.lock()
        textures.removeValue(forKey: grid)
        textureLock.unlock()
    }

    func removeAll() {
        zonvie_cell_text_remove_all(stores)
        textureLock.lock()
        textures.removeAll()
        textureLock.unlock()
    }
}

/// One compiled shader chain and the flags its passes aggregate to. The
/// arrays are what a switch repoints the surfaces at, so a switch costs no
/// compile.
struct CompiledShaderChain {
    let generation: UInt32
    let pipelines: [CustomShaderPipeline]
    let decorated: [CustomShaderPipeline]   // always-opaque variant; aliases `pipelines` when already opaque
    let needsAnimation: Bool
    let usesEditInputs: Bool
    let usesCellText: Bool
    let usesPrevFrame: Bool
    let ownsCursor: Bool
    let usesBelowFloats: Bool

    init(generation: UInt32, pipelines: [CustomShaderPipeline], decorated: [CustomShaderPipeline]) {
        self.generation = generation
        self.pipelines = pipelines
        self.decorated = decorated
        needsAnimation = pipelines.contains(where: \.needsAnimation)
        usesEditInputs = pipelines.contains(where: \.usesEditInputs)
        usesCellText = pipelines.contains(where: \.usesCellText)
        usesPrevFrame = pipelines.contains(where: \.usesPrevFrame)
        ownsCursor = pipelines.contains(where: \.ownsCursor)
        usesBelowFloats = pipelines.contains(where: \.usesBelowFloats)
    }

    static let empty = CompiledShaderChain(generation: 0, pipelines: [], decorated: [])
}

/// What compiling a chain pass needs from the pipeline build.
struct ShaderCompileContext {
    let library: MTLLibrary
    let vsCustomPost: MTLFunction
    let copyVertexDesc: MTLVertexDescriptor
    let pixelFormat: MTLPixelFormat
}

/// The core's active chain, as the frontend last read it.
enum ActiveShaderSelection {
    case defaultChain
    case noChain
    case named(String)
}

// MARK: - Pipeline construction

/// Building the shared pipelines. This was `GridSurfaceRenderer`'s, which
/// meant only the main surface could build what every surface draws with:
/// an external surface that found `pipeline == nil` could only bail and wait
/// for the main window's next draw. The build is lazy with a backoff (see
/// `ensurePipelineReady`) because building several pipelines at once from
/// separate instances trips Metal's XPC shader compiler; that policy moved
/// with it. The stored state is the one piece of mutable state here that a
/// surface's draw writes, and it is written from the drawing thread only.
extension SharedRenderResources {
    /// Compile one pass. Run twice per pass when the surface set keeps alpha:
    /// the decorated variant is always opaque, and only `preserveAlpha`
    /// differs between them.
    private func compileShaderPass(
        _ source: String,
        label: String,
        context ctx: ShaderCompileContext,
        preserveAlpha: Bool,
        hlShift: UInt8,
        hlCount: UInt8
    ) -> Result<CustomShaderPipeline, CustomShaderPipeline.CompileError> {
        CustomShaderPipeline.make(
            device: device,
            library: ctx.library,
            vsCustomPost: ctx.vsCustomPost,
            copyVertexDescriptor: ctx.copyVertexDesc,
            glslSource: source,
            label: label,
            pixelFormat: ctx.pixelFormat,
            preserveAlpha: preserveAlpha,
            hlShift: hlShift,
            hlCount: hlCount
        )
    }

    /// Main thread. Compiles every (name, generation) not cached yet, reports
    /// each result to the core, then applies the active chain.
    func syncShaderChainsFromCore() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard shaderPipelinesBuilt, let core = shaderCorePointer() else { return }
        var state = zonvie_shader_state()
        zonvie_core_shader_state(core, &state)

        var listed = Set<String>()
        var listedComplete = true
        var compiledOrDropped = false
        for index in 0..<state.chain_count {
            var info = zonvie_shader_chain_info()
            guard zonvie_core_shader_chain_info(core, index, &info) else {
                // The registry shrank under us: the list is partial, so
                // nothing may be pruned against it.
                listedComplete = false
                break
            }
            let name = withUnsafePointer(to: &info.name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(ZONVIE_SHADER_NAME_MAX) + 1) { String(cString: $0) }
            }
            listed.insert(name)
            guard let ctx = shaderCompileContext else { continue }
            let cached = namedShaderChains[name]?.generation
            // The latest definition is compiled once and reported; a failure
            // leaves the cached generation in place. A good generation the
            // cache lost (a pipeline rebuild) is compiled again, unreported.
            let target: UInt32
            let report: Bool
            if info.state == 0, cached != info.generation {
                target = info.generation
                report = true
            } else if info.good_generation != 0, cached != info.good_generation, cached != info.generation {
                target = info.good_generation
                report = false
            } else {
                continue
            }
            let t0 = CFAbsoluteTimeGetCurrent()
            let result = compileNamedShaderChain(
                core: core, name: name, generation: target, context: ctx,
                hlShift: info.hl_shift, hlCount: info.hl_count)
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            ZonvieCore.appLog(String(format: "[CustomShader] chain '%@' gen %u compile took %.1f ms", name, target, ms))
            switch result {
            case .none:
                // That generation is gone; the next notification names the new one.
                continue
            case .success(let chain):
                namedShaderChains[name] = chain
                compiledOrDropped = true
                ZonvieCore.appLog("[CustomShader] chain '\(name)' gen \(target) compiled (\(chain.pipelines.count) passes)")
                if report {
                    name.withCString { zonvie_core_shader_chain_result(core, $0, strlen($0), target, true, nil, 0) }
                }
            case .failure(let error):
                ZonvieCore.appLog("[CustomShader] chain '\(name)' gen \(target) failed: \(error.message)")
                if report {
                    var msg = error.message
                    name.withCString { namePtr in
                        msg.withUTF8 { m in
                            m.withMemoryRebound(to: CChar.self) {
                                zonvie_core_shader_chain_result(core, namePtr, strlen(namePtr), target, false, $0.baseAddress, $0.count)
                            }
                        }
                    }
                }
            }
        }
        // A name the core no longer lists (undefine, session reset) is not
        // drawn again; with it active the core has already fallen back. A
        // revision that moved during the listing leaves it unpruned
        // (frontend_rules.shaderChainsPrunable): the change's
        // on_shader_chains_changed queues another sync on the main queue.
        var after = zonvie_shader_state()
        zonvie_core_shader_state(core, &after)
        let prunable = listedComplete && after.revision == state.revision
        for name in namedShaderChains.keys where prunable && !listed.contains(name) {
            namedShaderChains.removeValue(forKey: name)
            compiledOrDropped = true
            ZonvieCore.appLog("[CustomShader] chain '\(name)' dropped")
        }
        // Read after the compiles above, so a surface that reconciles on the
        // new revision finds each window's chain already compiled.
        let windowNamesChanged = readWindowChainNames(core: core)
        if windowNamesChanged || (compiledOrDropped && !windowChainNames.isEmpty) {
            windowChainRevision &+= 1
            onWindowShaderChainsChanged?()
        }

        // Read again, after the window names: the compiles above take long
        // enough for a first use() to land in between, and the core turns a
        // chain's inputs on in the same step that assigns it. Flags older
        // than the names would draw the newly assigned window without the
        // rows the core has already sent for it, and nothing redraws it.
        var latest = zonvie_shader_state()
        zonvie_core_shader_state(core, &latest)
        updateShaderInputStores(registryFlags: latest.registry_input_flags)
        switch state.active_kind {
        case UInt32(ZONVIE_SHADER_ACTIVE_NONE):
            activeShaderSelection = .noChain
        case UInt32(ZONVIE_SHADER_ACTIVE_NAMED):
            let name = withUnsafePointer(to: &state.active_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(ZONVIE_SHADER_NAME_MAX) + 1) { String(cString: $0) }
            }
            activeShaderSelection = .named(name)
        default:
            activeShaderSelection = .defaultChain
        }
        applyActiveShaderChain()
    }

    /// Main thread, never from inside a core callback: the read takes the
    /// core's grid lock. Replaces `windowChainNames` with the core's window
    /// assignments and returns whether they changed. With no assignment
    /// before or after, it allocates nothing.
    private func readWindowChainNames(core: OpaquePointer) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        let cap = Int(ZONVIE_SHADER_WINDOW_CHAINS_MAX)
        return withUnsafeTemporaryAllocation(of: zonvie_shader_window_chain.self, capacity: cap) { buf in
            buf.initialize(repeating: zonvie_shader_window_chain())
            let count = Int(zonvie_core_shader_window_chains(core, buf.baseAddress, UInt32(cap)))
            if count == 0 && windowChainNames.isEmpty { return false }
            var names: [Int64: String] = [:]
            for i in 0..<min(count, cap) {
                names[buf[i].grid_id] = withUnsafePointer(to: &buf[i].name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(ZONVIE_SHADER_NAME_MAX) + 1) { String(cString: $0) }
                }
            }
            if names == windowChainNames { return false }
            windowChainNames = names
            return true
        }
    }

    /// Nil when the core no longer holds that generation.
    private func compileNamedShaderChain(
        core: OpaquePointer,
        name: String,
        generation: UInt32,
        context ctx: ShaderCompileContext,
        hlShift: UInt8,
        hlCount: UInt8
    ) -> Result<CompiledShaderChain, CustomShaderPipeline.CompileError>? {
        let handle = name.withCString { zonvie_core_shader_chain_sources(core, $0, strlen($0), generation) }
        guard let handle else { return nil }
        defer { zonvie_shader_sources_destroy(handle) }
        let preserveAlpha: Bool
        switch zonvie_shader_sources_preserve_alpha(handle) {
        case 0: preserveAlpha = false
        case 1: preserveAlpha = true
        default: preserveAlpha = ZonvieConfig.shared.shaders.preserveAlpha
        }
        var pipelines: [CustomShaderPipeline] = []
        var decorated: [CustomShaderPipeline] = []
        for pass in 0..<zonvie_shader_sources_count(handle) {
            var len = 0
            let ptr = zonvie_shader_sources_get(handle, pass, &len)
            let source = ptr.map { String(decoding: UnsafeRawBufferPointer(start: $0, count: len), as: UTF8.self) } ?? ""
            let label = "chain '\(name)' gen \(generation) pass \(pass + 1)"
            // A chain defined from Neovim is all or nothing: one failed pass
            // fails the chain, unlike config.toml's, which skips the pass.
            switch compileShaderPass(source, label: label, context: ctx, preserveAlpha: preserveAlpha, hlShift: hlShift, hlCount: hlCount) {
            case .success(let p): pipelines.append(p)
            case .failure(let e): return .failure(.init(message: "pass \(pass + 1): \(e.message)"))
            }
            if preserveAlpha {
                switch compileShaderPass(source, label: label, context: ctx, preserveAlpha: false, hlShift: hlShift, hlCount: hlCount) {
                case .success(let p): decorated.append(p)
                case .failure(let e): return .failure(.init(message: "pass \(pass + 1): \(e.message)"))
                }
            }
        }
        return .success(CompiledShaderChain(
            generation: generation, pipelines: pipelines,
            decorated: preserveAlpha ? decorated : pipelines))
    }

    /// Main thread. Points customShaderPipelines / customShaderPipelinesDecorated
    /// and the aggregate flags at the active chain. No compile, no core call.
    func applyActiveShaderChain() {
        dispatchPrecondition(condition: .onQueue(.main))
        let chain: CompiledShaderChain
        let label: String
        switch activeShaderSelection {
        case .defaultChain:
            chain = defaultShaderChain
            label = "default"
        case .noChain:
            chain = .empty
            label = "none"
        case .named(let name):
            if let named = namedShaderChains[name] {
                chain = named
                label = "'\(name)'"
            } else if appliedShaderChain == nil {
                // Nothing drawn yet: draw the default chain until this one compiles.
                chain = defaultShaderChain
                label = "default"
            } else {
                // Not compiled yet, or it failed: keep drawing the current chain.
                return
            }
        }
        if let applied = appliedShaderChain, applied.label == label, applied.generation == chain.generation {
            return
        }
        let hadChain = !customShaderPipelines.isEmpty
        let isFirstApply = appliedShaderChain == nil
        appliedShaderChain = (label, chain.generation)
        customShaderPipelines = chain.pipelines
        customShaderPipelinesDecorated = chain.decorated
        let active = !chain.pipelines.isEmpty
        shaderChainActive.withLock { $0 = active }
        anyCustomShaderNeedsAnimation = chain.needsAnimation
        shaderWantsPrevFrame = chain.usesPrevFrame
        shaderOwnsCursor = chain.ownsCursor
        activeChainUsesEditInputs = chain.usesEditInputs
        activeChainUsesCellText = chain.usesCellText
        ZonvieCore.appLog("[CustomShader] active chain -> \(label)")
        // The pipeline build that ran first already set every surface up for
        // its chain; only a later switch has surfaces to bring along.
        if !isFirstApply {
            onActiveShaderChainChanged?(hadChain != !chain.pipelines.isEmpty)
        }
    }

    /// The config chain's own ZONVIE_SHADER_INPUT_* flags.
    private var defaultShaderInputFlags: UInt32 {
        var flags: UInt32 = 0
        if defaultShaderChain.usesEditInputs { flags |= UInt32(ZONVIE_SHADER_INPUT_CELL_AGE) }
        if defaultShaderChain.usesCellText { flags |= UInt32(ZONVIE_SHADER_INPUT_CELL_TEXT) }
        return flags
    }

    /// Keep the cell-age / cell-text stores for the union of the config
    /// chain's inputs and the registry's, which is what the core produces.
    /// The core is told the config chain's flags and ORs in the registry's
    /// itself, resending every row when the registry turns an input on.
    /// Telling it again makes it resend every row's inputs, so it is told
    /// only when the config chain's flags changed, never on a switch.
    /// The cell-text stores are kept when the union drops cell text: rows
    /// the core resent for an input turned on again between the core's
    /// change and this main-thread read must not be wiped, and that resend
    /// overwrites every row the stores hold.
    private func updateShaderInputStores(registryFlags: UInt32) {
        let union = defaultShaderInputFlags | registryFlags
        shaderWantsEditInputs = union & UInt32(ZONVIE_SHADER_INPUT_CELL_AGE) != 0
        shaderWantsCellText = union & UInt32(ZONVIE_SHADER_INPUT_CELL_TEXT) != 0
        if !shaderWantsEditInputs { cellAge.removeAll() }
        if defaultShaderInputFlags != shaderConfigInputFlagsSent, let core = shaderCorePointer() {
            shaderConfigInputFlagsSent = defaultShaderInputFlags
            zonvie_core_set_shader_inputs_enabled(core, Int32(defaultShaderInputFlags))
            onShaderConfigInputsChanged?()
        }
    }

    /// The blend every glyph-drawing pipeline uses: straight `over`, leaving
    /// the destination's own alpha. Three pipelines set it — the main one on
    /// each of the two creation paths, and the 2-pass glyph pass — and they
    /// have to agree, because they draw the same vertices into the same
    /// texture. The other blends in this file are deliberately different modes.
    private static func applyGlyphOverBlend(_ a: MTLRenderPipelineColorAttachmentDescriptor) {
        a.isBlendingEnabled = true
        a.rgbBlendOperation = .add
        a.sourceRGBBlendFactor = .sourceAlpha
        a.destinationRGBBlendFactor = .oneMinusSourceAlpha
        a.alphaBlendOperation = .add
        a.sourceAlphaBlendFactor = .one
        a.destinationAlphaBlendFactor = .oneMinusSourceAlpha
    }

    /// The main glyph pipeline. Built on both creation paths — through the XPC
    /// compiler and from the binary archive — and blending is on so glyph
    /// coverage composites over the background it is drawn onto.
    private static func makeGlyphPipelineDescriptor(
        vs: MTLFunction?,
        fs: MTLFunction?,
        vertexDescriptor: MTLVertexDescriptor,
        pixelFormat: MTLPixelFormat
    ) -> MTLRenderPipelineDescriptor {
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = vs
        d.fragmentFunction = fs
        d.vertexDescriptor = vertexDescriptor
        d.colorAttachments[0].pixelFormat = pixelFormat
        if let a = d.colorAttachments[0] { applyGlyphOverBlend(a) }
        return d
    }

    /// The copy pipeline (what replaced the blit). Built on both creation
    /// paths — through the XPC compiler and from the binary archive — and it
    /// never blends: it overwrites.
    private static func makeCopyPipelineDescriptor(
        vsCopy: MTLFunction?,
        fsCopy: MTLFunction?,
        vertexDescriptor: MTLVertexDescriptor,
        pixelFormat: MTLPixelFormat
    ) -> MTLRenderPipelineDescriptor {
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = vsCopy
        d.fragmentFunction = fsCopy
        d.vertexDescriptor = vertexDescriptor
        d.colorAttachments[0].pixelFormat = pixelFormat
        d.colorAttachments[0]?.isBlendingEnabled = false
        return d
    }

    /// Built on both creation paths, like the copy pipeline it shares a
    /// vertex stage with. Failure only leaves the editor card undrawn.
    private func buildIslandPipeline(lib: MTLLibrary, vsCopy: MTLFunction, copyVertexDesc: MTLVertexDescriptor, pixelFormat: MTLPixelFormat) {
        guard let fs = lib.makeFunction(name: "ps_island") else {
            ZonvieCore.appLog("WARNING: Missing ps_island shader (editor card disabled)")
            return
        }
        let desc = Self.makeCopyPipelineDescriptor(
            vsCopy: vsCopy, fsCopy: fs, vertexDescriptor: copyVertexDesc, pixelFormat: pixelFormat)
        do {
            islandPipeline = try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            ZonvieCore.appLog("WARNING: Failed to make island pipeline: \(error)")
        }
        guard let splitFs = lib.makeFunction(name: "ps_split_islands") else {
            ZonvieCore.appLog("WARNING: Missing ps_split_islands shader (split cards disabled)")
            return
        }
        let splitDesc = Self.makeCopyPipelineDescriptor(
            vsCopy: vsCopy, fsCopy: splitFs, vertexDescriptor: copyVertexDesc, pixelFormat: pixelFormat)
        do {
            splitIslandsPipeline = try device.makeRenderPipelineState(descriptor: splitDesc)
        } catch {
            ZonvieCore.appLog("WARNING: Failed to make split islands pipeline: \(error)")
        }
    }

    /// Ensure pipeline is ready for use by external grid views.
    /// Called before creating ExternalGridView to guarantee shared pipeline availability.
    /// This builds the pipeline synchronously if not already done.
    @discardableResult
    func ensurePipelineReady(view: MTKView) -> Bool {
        if pipeline != nil && sampler != nil {
            pipelineRetryDelaySeconds = 0.1
            pipelineRetryNotBefore = 0
            wakeViewsAwaitingPipeline()
            return true
        }

        let now = CFAbsoluteTimeGetCurrent()
        viewsAwaitingPipeline.add(view)
        guard pipelineNeedsBuilding, now >= pipelineRetryNotBefore else { return false }

        pipelineNeedsBuilding = false
        if sampler == nil { buildSampler() }
        buildPipeline(view: view)
        if pipeline != nil && sampler != nil {
            initializationError = nil
            pipelineRetryDelaySeconds = 0.1
            pipelineRetryNotBefore = 0
            ZonvieCore.appLog("[Renderer] Pipeline built on demand")
            viewsAwaitingPipeline.remove(view)
            wakeViewsAwaitingPipeline()
            return true
        }

        // Shader compiler/XPC failures can be transient. Keep the renderer
        // retryable, but cap attempts so a permanent failure cannot spin the
        // draw loop or external-window lifecycle at 10 Hz.
        let retryDelay = pipelineRetryDelaySeconds
        pipelineNeedsBuilding = true
        pipelineRetryNotBefore = now + retryDelay
        pipelineRetryDelaySeconds = min(pipelineRetryDelaySeconds * 2, 5.0)
        DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay) { [weak self] in
            guard let self,
                  self.pipeline == nil,
                  CFAbsoluteTimeGetCurrent() >= self.pipelineRetryNotBefore else { return }
            self.wakeViewsAwaitingPipeline()
        }
        return false
    }

    /// Wake every surface turned away since the last wake; each asks again
    /// and re-registers if it is turned away again.
    private func wakeViewsAwaitingPipeline() {
        guard viewsAwaitingPipeline.count > 0 else { return }
        let views = viewsAwaitingPipeline.allObjects
        viewsAwaitingPipeline.removeAllObjects()
        for view in views {
            if let surface = view as? GridInputView {
                surface.requestRedraw()
            } else {
                view.setNeedsDisplay(view.bounds)
            }
        }
    }

    func pipelineRetryDelay() -> TimeInterval {
        max(0.1, pipelineRetryNotBefore - CFAbsoluteTimeGetCurrent())
    }

    private func buildPipeline(view: MTKView) {
        guard let lib = device.makeDefaultLibrary() else {
            initializationError = "Failed to make default library"
            ZonvieCore.appLog("ERROR: \(initializationError!)")
            return
        }
        guard let vs = lib.makeFunction(name: "vs_main") else {
            initializationError = "Missing vs_main shader function"
            ZonvieCore.appLog("ERROR: \(initializationError!)")
            return
        }

        // IMPORTANT: Shaders.metal defines fragment function as "ps_main".
        guard let fs = lib.makeFunction(name: "ps_main") else {
            initializationError = "Missing ps_main shader function"
            ZonvieCore.appLog("ERROR: \(initializationError!)")
            return
        }

        // Copy shaders for backBuffer -> drawable copy (replaces Blit)
        guard let vsCopy = lib.makeFunction(name: "vs_copy") else {
            initializationError = "Missing vs_copy shader function"
            ZonvieCore.appLog("ERROR: \(initializationError!)")
            return
        }
        guard let fsCopy = lib.makeFunction(name: "ps_copy") else {
            initializationError = "Missing ps_copy shader function"
            ZonvieCore.appLog("ERROR: \(initializationError!)")
            return
        }

        guard let vertexDesc = Self.makeVertexDescriptor() else {
            initializationError = "Failed to create vertex descriptor"
            ZonvieCore.appLog("ERROR: \(initializationError!)")
            return
        }

        guard let copyVertexDesc = Self.makeCopyVertexDescriptor() else {
            initializationError = "Failed to create copy vertex descriptor"
            ZonvieCore.appLog("ERROR: \(initializationError!)")
            return
        }

        let pixelFormat = view.colorPixelFormat
        let blurEnabled = ZonvieConfig.shared.blurEnabled

        // Try to load from binary archive first (avoids XPC compiler service)
        if loadPipelineFromArchive(lib: lib, vs: vs, fs: fs, vsCopy: vsCopy, fsCopy: fsCopy, vertexDesc: vertexDesc, copyVertexDesc: copyVertexDesc, pixelFormat: pixelFormat) {
            ZonvieCore.appLog("[Renderer] Pipeline loaded from binary archive")
            // Build 2-pass pipelines for blur support (also from archive)
            if blurEnabled {
                _ = build2PassPipelinesAndGetDescriptors(lib: lib, vs: vs, vertexDesc: vertexDesc, pixelFormat: pixelFormat)
            }
            // Build bloom pipelines for neon glow
            buildBloomPipelines(lib: lib, vs: vs, vertexDesc: vertexDesc, copyVertexDesc: copyVertexDesc, pixelFormat: pixelFormat)
            buildCustomShaderPipelines(lib: lib, copyVertexDesc: copyVertexDesc, pixelFormat: pixelFormat)
            buildIslandPipeline(lib: lib, vsCopy: vsCopy, copyVertexDesc: copyVertexDesc, pixelFormat: pixelFormat)
            buildCopyVertexBuffer()
            return
        }

        // Binary archive miss - need to compile pipeline
        ZonvieCore.appLog("[Renderer] Binary archive miss, compiling pipeline...")

        let desc = Self.makeGlyphPipelineDescriptor(
            vs: vs, fs: fs, vertexDescriptor: vertexDesc, pixelFormat: pixelFormat
        )

        // Create main pipeline state (this requires XPC compiler service)
        do {
            ZonvieCore.appLog("[Renderer] Creating pipeline state via XPC compiler...")
            pipeline = try device.makeRenderPipelineState(descriptor: desc)
            ZonvieCore.appLog("[Renderer] Pipeline created successfully!")
        } catch {
            initializationError = "Failed to make pipeline state: \(error)"
            ZonvieCore.appLog("[Renderer] ERROR: \(initializationError!)")
            return
        }

        // Create copy pipeline (replaces Blit)
        let copyDesc = Self.makeCopyPipelineDescriptor(
            vsCopy: vsCopy, fsCopy: fsCopy,
            vertexDescriptor: copyVertexDesc, pixelFormat: pixelFormat
        )

        do {
            copyPipeline = try device.makeRenderPipelineState(descriptor: copyDesc)
            ZonvieCore.appLog("[Renderer] Copy pipeline created successfully!")
        } catch {
            ZonvieCore.appLog("[Renderer] ERROR: Failed to make copy pipeline: \(error)")
            // Non-fatal: we can still render, just might have issues
        }

        buildIslandPipeline(lib: lib, vsCopy: vsCopy, copyVertexDesc: copyVertexDesc, pixelFormat: pixelFormat)
        buildCopyVertexBuffer()

        // Build 2-pass pipelines for blur support
        var bgDesc: MTLRenderPipelineDescriptor? = nil
        var glyphDesc: MTLRenderPipelineDescriptor? = nil
        if blurEnabled {
            (bgDesc, glyphDesc) = build2PassPipelinesAndGetDescriptors(lib: lib, vs: vs, vertexDesc: vertexDesc, pixelFormat: pixelFormat)
        }

        // Build bloom pipelines for neon glow (always, glow check is at draw time)
        buildBloomPipelines(lib: lib, vs: vs, vertexDesc: vertexDesc, copyVertexDesc: copyVertexDesc, pixelFormat: pixelFormat)
        buildCustomShaderPipelines(lib: lib, copyVertexDesc: copyVertexDesc, pixelFormat: pixelFormat)

        // Cache all pipelines to binary archive for future use
        cacheToArchive(mainDesc: desc, bgDesc: bgDesc, glyphDesc: glyphDesc, copyDesc: copyDesc)
    }

    private func build2PassPipelinesAndGetDescriptors(lib: MTLLibrary, vs: MTLFunction, vertexDesc: MTLVertexDescriptor, pixelFormat: MTLPixelFormat) -> (MTLRenderPipelineDescriptor?, MTLRenderPipelineDescriptor?) {
        guard let fsBg = lib.makeFunction(name: "ps_background") else {
            ZonvieCore.appLog("ERROR: Missing ps_background shader function")
            return (nil, nil)
        }
        guard let fsGlyph = lib.makeFunction(name: "ps_glyph") else {
            ZonvieCore.appLog("ERROR: Missing ps_glyph shader function")
            return (nil, nil)
        }

        let bgDesc = MTLRenderPipelineDescriptor()
        bgDesc.vertexFunction = vs
        bgDesc.fragmentFunction = fsBg
        bgDesc.vertexDescriptor = vertexDesc
        bgDesc.colorAttachments[0].pixelFormat = pixelFormat
        if let a = bgDesc.colorAttachments[0] {
            a.isBlendingEnabled = true
            a.rgbBlendOperation = .add
            a.alphaBlendOperation = .add
            a.sourceRGBBlendFactor = .one
            a.destinationRGBBlendFactor = .zero
            a.sourceAlphaBlendFactor = .one
            a.destinationAlphaBlendFactor = .zero
        }

        let glyphDesc = MTLRenderPipelineDescriptor()
        glyphDesc.vertexFunction = vs
        glyphDesc.fragmentFunction = fsGlyph
        glyphDesc.vertexDescriptor = vertexDesc
        glyphDesc.colorAttachments[0].pixelFormat = pixelFormat
        if let a = glyphDesc.colorAttachments[0] {
            Self.applyGlyphOverBlend(a)
        }

        do {
            backgroundPipeline = try device.makeRenderPipelineState(descriptor: bgDesc)
            glyphPipeline = try device.makeRenderPipelineState(descriptor: glyphDesc)
            ZonvieCore.appLog("[Renderer] 2-pass pipelines created for blur support")
        } catch {
            ZonvieCore.appLog("[Renderer] ERROR: Failed to make 2-pass pipeline states: \(error)")
            return (nil, nil)
        }

        // Unified single-pass pipeline that supersedes 2-pass when available.
        // Pipeline blend disabled — ps_unified_blur reads tile via
        // raster_order_group and writes the final composited pixel directly.
        if let fsUnified = lib.makeFunction(name: "ps_unified_blur") {
            let uDesc = MTLRenderPipelineDescriptor()
            uDesc.vertexFunction = vs
            uDesc.fragmentFunction = fsUnified
            uDesc.vertexDescriptor = vertexDesc
            uDesc.colorAttachments[0].pixelFormat = pixelFormat
            if let a = uDesc.colorAttachments[0] {
                a.isBlendingEnabled = false  // shader does manual alpha blend via tile read
            }
            do {
                unifiedBlurPipeline = try device.makeRenderPipelineState(descriptor: uDesc)
                ZonvieCore.appLog("[Renderer] unified blur pipeline created (1-pass programmable blending)")
            } catch {
                ZonvieCore.appLog("[Renderer] WARNING: unified blur pipeline build failed; 2-pass fallback in use: \(error)")
                unifiedBlurPipeline = nil
            }
        } else {
            ZonvieCore.appLog("[Renderer] WARNING: ps_unified_blur shader not found; 2-pass fallback in use")
        }

        return (bgDesc, glyphDesc)
    }

    /// Build bloom pipelines for post-process neon glow.
    /// Called once during pipeline initialization and also from archive path.
    private func buildBloomPipelines(lib: MTLLibrary, vs: MTLFunction, vertexDesc: MTLVertexDescriptor, copyVertexDesc: MTLVertexDescriptor, pixelFormat: MTLPixelFormat) {
        guard let fsExtract = lib.makeFunction(name: "ps_glow_extract") else {
            ZonvieCore.appLog("WARNING: Missing ps_glow_extract shader (bloom disabled)")
            return
        }
        guard let fsOcclude = lib.makeFunction(name: "ps_glow_occlude") else {
            ZonvieCore.appLog("WARNING: Missing ps_glow_occlude shader (bloom disabled)")
            return
        }
        guard let fsKawaseDown = lib.makeFunction(name: "ps_kawase_down") else {
            ZonvieCore.appLog("WARNING: Missing ps_kawase_down shader (bloom disabled)")
            return
        }
        guard let fsKawaseUp = lib.makeFunction(name: "ps_kawase_up") else {
            ZonvieCore.appLog("WARNING: Missing ps_kawase_up shader (bloom disabled)")
            return
        }
        guard let fsComposite = lib.makeFunction(name: "ps_glow_composite") else {
            ZonvieCore.appLog("WARNING: Missing ps_glow_composite shader (bloom disabled)")
            return
        }
        guard let vsCopy = lib.makeFunction(name: "vs_copy") else {
            ZonvieCore.appLog("WARNING: Missing vs_copy shader for bloom (bloom disabled)")
            return
        }

        // Glow extract: same vertex layout as main, sourceAlpha blend, render to 1/4 res
        let extractDesc = MTLRenderPipelineDescriptor()
        extractDesc.vertexFunction = vs
        extractDesc.fragmentFunction = fsExtract
        extractDesc.vertexDescriptor = vertexDesc
        extractDesc.colorAttachments[0].pixelFormat = pixelFormat
        if let a = extractDesc.colorAttachments[0] {
            a.isBlendingEnabled = true
            a.rgbBlendOperation = .add
            a.alphaBlendOperation = .add
            a.sourceRGBBlendFactor = .one
            a.destinationRGBBlendFactor = .oneMinusSourceAlpha
            a.sourceAlphaBlendFactor = .one
            a.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }

        // Glow occlude: same vertex layout as extract, and the destination is
        // scaled by the background's alpha instead of adding to it.
        let occludeDesc = MTLRenderPipelineDescriptor()
        occludeDesc.vertexFunction = vs
        occludeDesc.fragmentFunction = fsOcclude
        occludeDesc.vertexDescriptor = vertexDesc
        occludeDesc.colorAttachments[0].pixelFormat = pixelFormat
        if let a = occludeDesc.colorAttachments[0] {
            a.isBlendingEnabled = true
            a.rgbBlendOperation = .add
            a.alphaBlendOperation = .add
            a.sourceRGBBlendFactor = .zero
            a.destinationRGBBlendFactor = .oneMinusSourceAlpha
            a.sourceAlphaBlendFactor = .zero
            a.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }

        // Kawase down/up: fullscreen quad, no blending
        let kawaseDownDesc = MTLRenderPipelineDescriptor()
        kawaseDownDesc.vertexFunction = vsCopy
        kawaseDownDesc.fragmentFunction = fsKawaseDown
        kawaseDownDesc.vertexDescriptor = copyVertexDesc
        kawaseDownDesc.colorAttachments[0].pixelFormat = pixelFormat
        if let a = kawaseDownDesc.colorAttachments[0] {
            a.isBlendingEnabled = false
        }

        let kawaseUpDesc = MTLRenderPipelineDescriptor()
        kawaseUpDesc.vertexFunction = vsCopy
        kawaseUpDesc.fragmentFunction = fsKawaseUp
        kawaseUpDesc.vertexDescriptor = copyVertexDesc
        kawaseUpDesc.colorAttachments[0].pixelFormat = pixelFormat
        if let a = kawaseUpDesc.colorAttachments[0] {
            a.isBlendingEnabled = false
        }

        // Composite: additive blend (ONE, ONE)
        let compositeDesc = MTLRenderPipelineDescriptor()
        compositeDesc.vertexFunction = vsCopy
        compositeDesc.fragmentFunction = fsComposite
        compositeDesc.vertexDescriptor = copyVertexDesc
        compositeDesc.colorAttachments[0].pixelFormat = pixelFormat
        if let a = compositeDesc.colorAttachments[0] {
            a.isBlendingEnabled = true
            a.rgbBlendOperation = .add
            a.alphaBlendOperation = .add
            a.sourceRGBBlendFactor = .one
            a.destinationRGBBlendFactor = .one
            a.sourceAlphaBlendFactor = .one
            a.destinationAlphaBlendFactor = .one
        }

        do {
            glowExtractPipeline = try device.makeRenderPipelineState(descriptor: extractDesc)
            glowOccludePipeline = try device.makeRenderPipelineState(descriptor: occludeDesc)
            kawaseDownPipeline = try device.makeRenderPipelineState(descriptor: kawaseDownDesc)
            kawaseUpPipeline = try device.makeRenderPipelineState(descriptor: kawaseUpDesc)
            glowCompositePipeline = try device.makeRenderPipelineState(descriptor: compositeDesc)
            ZonvieCore.appLog("[Renderer] Bloom pipelines created successfully")
        } catch {
            ZonvieCore.appLog("[Renderer] ERROR: Failed to create bloom pipelines: \(error)")
        }

        // Bilinear sampler for blur passes
        if bilinearSampler == nil {
            let samplerDesc = MTLSamplerDescriptor()
            samplerDesc.minFilter = .linear
            samplerDesc.magFilter = .linear
            samplerDesc.mipFilter = .notMipmapped
            samplerDesc.sAddressMode = .clampToEdge
            samplerDesc.tAddressMode = .clampToEdge
            bilinearSampler = device.makeSamplerState(descriptor: samplerDesc)
        }

        // Intensity buffer is now managed by SurfaceGlowTextures.ensureIntensityBuffer()
    }

    /// Ghostty 1.1+ cursor uniform update. rect is (x, y, w, h) in
    /// drawable pixels within the shader "screen" universe (main
    /// window's drawable). color is straight RGBA in [0, 1]. No-op
    /// when incoming state matches the current state, so shaders keep
    /// seeing the last real change's iTimeCursorChange.
    /// Load user-supplied custom post-process shaders listed in config.toml's
    /// `[shaders].paths`, cross-compile them to MSL, and create one pipeline
    /// state per entry. Called once alongside the bloom-pipeline construction.
    private func buildCustomShaderPipelines(
        lib: MTLLibrary,
        copyVertexDesc: MTLVertexDescriptor,
        pixelFormat: MTLPixelFormat
    ) {
        let config = ZonvieConfig.shared.shaders
        customShaderPostProcess = config.postProcess
        let core = shaderCorePointer()
        // Pipelines from an earlier build are not reused: every chain is
        // compiled again against this one, the named ones by the sync below.
        defaultShaderChain = .empty
        namedShaderChains.removeAll()
        shaderCompileContext = nil
        appliedShaderChain = nil
        shaderPipelinesBuilt = true
        defer {
            // Only ask the core to build stamp lists for the config chain when
            // it reads them; the core adds what the registry's chains read.
            if let core {
                zonvie_core_set_shader_inputs_enabled(core, Int32(defaultShaderInputFlags))
                shaderConfigInputFlagsSent = defaultShaderInputFlags
                onShaderConfigInputsChanged?()
            }
            // Compiles what init.lua defined, so it reaches the first frame,
            // and applies the active chain (the config chain by default).
            syncShaderChainsFromCore()
            if core == nil {
                updateShaderInputStores(registryFlags: 0)
                applyActiveShaderChain()
            }
        }

        // Read before compiling: the highlight declaration decides the bit
        // range the config chain is compiled with.
        var sources: [(path: String, text: String)] = []
        if config.enabled {
            for path in config.paths {
                let expanded = (path as NSString).expandingTildeInPath
                if let text = CustomShaderPipeline.readSource(path: expanded) { sources.append((expanded, text)) }
            }
        }
        var hlShift: UInt8 = 0
        var hlCount: UInt8 = 32
        if let core {
            var declaration = sources.map(\.text).joined(separator: "\n")
            declaration.withUTF8 { zonvie_core_set_shader_hl_groups(core, $0.baseAddress, $0.count) }
            var state = zonvie_shader_state()
            zonvie_core_shader_state(core, &state)
            hlShift = state.default_hl_shift
            hlCount = state.default_hl_count
        }

        guard let vsCustomPost = lib.makeFunction(name: "vs_custom_post") else {
            ZonvieCore.appLog("[Renderer] WARNING: Missing vs_custom_post shader (custom shaders disabled)")
            return
        }
        let ctx = ShaderCompileContext(library: lib, vsCustomPost: vsCustomPost, copyVertexDesc: copyVertexDesc, pixelFormat: pixelFormat)
        shaderCompileContext = ctx
        // Made for the context's pixel format.
        windowChainBlendPipelines = nil
        if !config.enabled || config.paths.isEmpty {
            return
        }
        // A pass that fails is skipped; the rest of the config chain runs.
        var pipelines: [CustomShaderPipeline] = []
        var decorated: [CustomShaderPipeline] = []
        for source in sources {
            if case .success(let p) = compileShaderPass(source.text, label: source.path, context: ctx, preserveAlpha: config.preserveAlpha, hlShift: hlShift, hlCount: hlCount) {
                pipelines.append(p)
            }
            // Decorated variant: always opaque (preserve_alpha OFF). Only a
            // separate compile is needed when the main set is NOT already
            // opaque; otherwise it aliases the main set.
            if config.preserveAlpha,
               case .success(let p) = compileShaderPass(source.text, label: source.path, context: ctx, preserveAlpha: false, hlShift: hlShift, hlCount: hlCount) {
                decorated.append(p)
            }
        }
        let chain = CompiledShaderChain(generation: 0, pipelines: pipelines, decorated: config.preserveAlpha ? decorated : pipelines)
        defaultShaderChain = chain
        ZonvieCore.appLog("[Renderer] Loaded \(chain.pipelines.count)/\(config.paths.count) custom shaders (decorated=\(chain.decorated.count)), anyNeedsAnimation=\(chain.needsAnimation), editInputs=\(chain.usesEditInputs), ownsCursor=\(chain.ownsCursor)")
    }

    private func loadPipelineFromArchive(lib: MTLLibrary, vs: MTLFunction, fs: MTLFunction, vsCopy: MTLFunction, fsCopy: MTLFunction, vertexDesc: MTLVertexDescriptor, copyVertexDesc: MTLVertexDescriptor, pixelFormat: MTLPixelFormat) -> Bool {
        let archivePath = Self.binaryArchivePath
        ZonvieCore.appLog("[Renderer] loadPipelineFromArchive: checking \(archivePath.path)")

        guard FileManager.default.fileExists(atPath: archivePath.path) else {
            ZonvieCore.appLog("[Renderer] loadPipelineFromArchive: archive NOT FOUND")
            return false
        }
        ZonvieCore.appLog("[Renderer] loadPipelineFromArchive: archive EXISTS, loading...")

        let archiveDesc = MTLBinaryArchiveDescriptor()
        archiveDesc.url = archivePath

        do {
            binaryArchive = try device.makeBinaryArchive(descriptor: archiveDesc)
            ZonvieCore.appLog("[Renderer] Loaded binary archive from \(archivePath.path)")
        } catch {
            ZonvieCore.appLog("[Renderer] Failed to load binary archive: \(error)")
            // Delete corrupted archive
            try? FileManager.default.removeItem(at: archivePath)
            return false
        }

        guard let archive = binaryArchive else { return false }

        // Create main pipeline descriptor
        let desc = Self.makeGlyphPipelineDescriptor(
            vs: vs, fs: fs, vertexDescriptor: vertexDesc, pixelFormat: pixelFormat
        )

        let copyDesc = Self.makeCopyPipelineDescriptor(
            vsCopy: vsCopy, fsCopy: fsCopy,
            vertexDescriptor: copyVertexDesc, pixelFormat: pixelFormat
        )

        // Try to create pipelines from archive
        desc.binaryArchives = [archive]
        copyDesc.binaryArchives = [archive]

        do {
            pipeline = try device.makeRenderPipelineState(descriptor: desc)
            copyPipeline = try device.makeRenderPipelineState(descriptor: copyDesc)
            ZonvieCore.appLog("[Renderer] All pipelines loaded from archive successfully")
            return true
        } catch {
            ZonvieCore.appLog("[Renderer] Failed to create pipeline from archive: \(error)")
            // Archive might be stale, delete it
            try? FileManager.default.removeItem(at: archivePath)
            binaryArchive = nil
            return false
        }
    }

    /// Cache successfully created pipelines to binary archive for future use
    /// This avoids XPC compiler service calls on subsequent launches
    private func cacheToArchive(mainDesc: MTLRenderPipelineDescriptor?, bgDesc: MTLRenderPipelineDescriptor?, glyphDesc: MTLRenderPipelineDescriptor?, copyDesc: MTLRenderPipelineDescriptor?) {
        let archivePath = Self.binaryArchivePath
        ZonvieCore.appLog("[Renderer] cacheToArchive: starting, path=\(archivePath.path)")

        // Create new empty archive
        let archiveDesc = MTLBinaryArchiveDescriptor()
        do {
            let archive = try device.makeBinaryArchive(descriptor: archiveDesc)
            ZonvieCore.appLog("[Renderer] cacheToArchive: created empty archive")

            // Add successfully compiled pipeline descriptors
            if let desc = mainDesc {
                try archive.addRenderPipelineFunctions(descriptor: desc)
                ZonvieCore.appLog("[Renderer] cacheToArchive: added main pipeline")
            }
            if let desc = bgDesc {
                try archive.addRenderPipelineFunctions(descriptor: desc)
                ZonvieCore.appLog("[Renderer] cacheToArchive: added background pipeline")
            }
            if let desc = glyphDesc {
                try archive.addRenderPipelineFunctions(descriptor: desc)
                ZonvieCore.appLog("[Renderer] cacheToArchive: added glyph pipeline")
            }
            if let desc = copyDesc {
                try archive.addRenderPipelineFunctions(descriptor: desc)
                ZonvieCore.appLog("[Renderer] cacheToArchive: added copy pipeline")
            }

            // Serialize to disk
            try archive.serialize(to: archivePath)
            ZonvieCore.appLog("[Renderer] cacheToArchive: SUCCESS - saved to \(archivePath.path)")
        } catch {
            ZonvieCore.appLog("[Renderer] cacheToArchive: FAILED - \(error)")
        }
    }

    private static func makeVertexDescriptor() -> MTLVertexDescriptor? {
        let vd = MTLVertexDescriptor()
        let stride = MemoryLayout<Vertex>.stride

        guard
            let offPos = MemoryLayout<Vertex>.offset(of: \.position),
            let offUV  = MemoryLayout<Vertex>.offset(of: \.texCoord),
            let offCol = MemoryLayout<Vertex>.offset(of: \.color),
            let offGridId = MemoryLayout<Vertex>.offset(of: \.grid_id),
            let offDecoFlags = MemoryLayout<Vertex>.offset(of: \.deco_flags),
            let offDecoPhase = MemoryLayout<Vertex>.offset(of: \.deco_phase)
        else {
            ZonvieCore.appLog("[Renderer] Vertex layout mismatch. Expected fields: position/texCoord/color/grid_id/deco_flags/deco_phase")
            return nil
        }

        vd.attributes[0].format = .float2
        vd.attributes[0].offset = offPos
        vd.attributes[0].bufferIndex = 0

        vd.attributes[1].format = .float2
        vd.attributes[1].offset = offUV
        vd.attributes[1].bufferIndex = 0

        vd.attributes[2].format = .float4
        vd.attributes[2].offset = offCol
        vd.attributes[2].bufferIndex = 0

        // grid_id: Int64 in struct, but shader uses lower 32 bits -> use .int
        vd.attributes[3].format = .int
        vd.attributes[3].offset = offGridId
        vd.attributes[3].bufferIndex = 0

        // deco_flags: UInt32 -> .uint
        vd.attributes[4].format = .uint
        vd.attributes[4].offset = offDecoFlags
        vd.attributes[4].bufferIndex = 0

        // deco_phase: Float -> .float
        vd.attributes[5].format = .float
        vd.attributes[5].offset = offDecoPhase
        vd.attributes[5].bufferIndex = 0

        vd.layouts[0].stride = stride
        vd.layouts[0].stepFunction = .perVertex
        vd.layouts[0].stepRate = 1

        return vd
    }

    /// Vertex descriptor for copy pipeline (simple position + texcoord)
    private static func makeCopyVertexDescriptor() -> MTLVertexDescriptor? {
        let vd = MTLVertexDescriptor()
        // CopyVertex: float2 position + float2 texCoord = 16 bytes
        let stride = MemoryLayout<SIMD2<Float>>.stride * 2  // 16 bytes

        // position: float2 at offset 0
        vd.attributes[0].format = .float2
        vd.attributes[0].offset = 0
        vd.attributes[0].bufferIndex = 0

        // texCoord: float2 at offset 8
        vd.attributes[1].format = .float2
        vd.attributes[1].offset = MemoryLayout<SIMD2<Float>>.stride
        vd.attributes[1].bufferIndex = 0

        vd.layouts[0].stride = stride
        vd.layouts[0].stepFunction = .perVertex
        vd.layouts[0].stepRate = 1

        return vd
    }

    func buildSampler() {
        let s = MTLSamplerDescriptor()
        s.minFilter = .nearest
        s.magFilter = .nearest
        s.mipFilter = .notMipmapped
        s.sAddressMode = .clampToEdge
        s.tAddressMode = .clampToEdge
        sampler = device.makeSamplerState(descriptor: s)
    }

    /// Build vertex buffer for fullscreen quad copy (replaces Blit)
    /// Quad covers NDC space (-1,-1) to (1,1) with UV (0,0) to (1,1)
    private func buildCopyVertexBuffer() {
        // Fullscreen quad: 2 triangles, 6 vertices
        // Each vertex: position (float2) + texCoord (float2) = 16 bytes
        // Note: UV.y is flipped (1-v) because Metal texture origin is top-left
        var vertices: [Float] = [
            // Triangle 1
            -1.0, -1.0,  0.0, 1.0,  // bottom-left
             1.0, -1.0,  1.0, 1.0,  // bottom-right
             1.0,  1.0,  1.0, 0.0,  // top-right
            // Triangle 2
            -1.0, -1.0,  0.0, 1.0,  // bottom-left
             1.0,  1.0,  1.0, 0.0,  // top-right
            -1.0,  1.0,  0.0, 0.0,  // top-left
        ]
        let size = vertices.count * MemoryLayout<Float>.stride
        copyVertexBuffer = device.makeBuffer(bytes: &vertices, length: size, options: .storageModeShared)
    }
}
