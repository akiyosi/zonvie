import CoreGraphics
import Foundation
import Metal
import simd

/// One window of a surface that draws through a shader chain of its own
/// (`zonvie.shader.use(name, { win })`): the textures the chain runs between
/// and the chain it runs. Draw thread only.
final class SurfaceWindowChainState {
    let gridId: Int64
    /// The window's draw size, which every texture here has exactly, so the
    /// chain samples with a UV scale of 1.
    private(set) var sizePx: (width: Int, height: Int) = (0, 0)
    /// The layer alone: over the surface's clear colour, or over nothing
    /// when the layer is translucent.
    private(set) var input: MTLTexture?
    /// The chain's last pass, unless the chain reads iPrevFrame (`result`).
    private(set) var output: MTLTexture?
    /// The frame under this window, cut to its rect: iBelowFloats of a
    /// float's chain, and what a translucent window's result is laid over.
    /// Held only by a state that needs one of the two.
    private(set) var below: MTLTexture?
    /// The texture this frame's chain run wrote, which is what a paste
    /// reads: `output`, or the feedback slot the run filled. Set by `run`;
    /// nil until the first one at this size.
    private(set) var result: MTLTexture?
    /// The root of an external surface: drawn from the surface's own rows,
    /// and its iCellAge store is the surface's, not this state's to drop.
    fileprivate(set) var isSurfaceRoot = false
    let pong = SurfacePingPongTextures()
    /// iPrevFrame: the chain's last pass writes the write slot, which is
    /// pasted and then becomes the next frame's read slot. Holds textures
    /// only while the chain reads iPrevFrame.
    let feedback = SurfaceFeedbackTextures()
    /// iRowOffset: this window's own cells, origin zero.
    let rowOffset = SurfaceRowOffsetTexture()
    /// iCurrentCursor / iPreviousCursor in this window's pixels
    /// (zonvie_shader_window_cursor_step).
    private(set) var cursor = zonvie_window_cursor()
    var chainKey: (name: String, generation: UInt32)?
    /// The chain of `chainKey`, held so a frame looks nothing up.
    fileprivate(set) var chain = CompiledShaderChain.empty
    /// Set for each state a reconcile pass keeps.
    fileprivate var live = false

    fileprivate init(gridId: Int64) {
        self.gridId = gridId
    }

    /// This frame's cursor: `rect` is the surface's cursor rect in the space
    /// `origin` (where this window's input starts) is in, read only while
    /// `inside`.
    func updateCursor(inside: Bool, rect: (Float, Float, Float, Float), origin: (Float, Float)) {
        cursor = zonvie_shader_window_cursor_step(
            &cursor, inside, rect.0, rect.1, rect.2, rect.3, origin.0, origin.1)
    }

    /// Run the chain on `input`, in the window's own coordinates, and leave
    /// what it wrote in `result`. Call after `updateCursor`.
    ///
    /// The uniforms are the surface's (`surfaceUniforms`, so time, frame and
    /// colours are shared) with the geometry and the cursor made the
    /// window's: the window is the whole resolution, its grid starts at the
    /// origin, it has no layers and `rootRows` rows of `cellPx` cells.
    /// Each input is this window's and none is bound unread: iCellAge and
    /// iRowOffset are `cols` x `rows` cells (`scrollOffset` is the offset the
    /// window's rows were drawn with, in the input's space), `cellText` is
    /// the plane the window's text is in, and `fillLayerTable` names its band
    /// there (it returns false when the window has none and reads the
    /// lattice). iBelowFloats is the frame under a float (`below`) and the
    /// default background under any other window. The last pass writes the
    /// feedback slot when the chain reads iPrevFrame: that slot is the result
    /// and the next frame's previous frame; its first frame reads the input.
    /// Returns false when a pass could not be encoded.
    func run(
        cmd: MTLCommandBuffer, shared: SharedRenderResources, surfaceUniforms: zonvie_shader_uniforms,
        cellPx: (width: Float, height: Float), cols: Int, rows: Int, rootRows: Int,
        scrollOffset: GridSurfaceRenderer.ScrollOffset?, cellText: MTLTexture?,
        isFloat: Bool, clearColor: MTLClearColor,
        fillLayerTable: (inout zonvie_shader_uniforms) -> Bool
    ) -> Bool {
        guard let input, let output, let copyVB = shared.copyVertexBuffer,
              let sampler = shared.bilinearSampler else { return false }
        let size = CGSize(width: sizePx.width, height: sizePx.height)
        var u = surfaceUniforms
        zonvie_shader_fill_window_uniforms(
            &u, UInt32(clamping: sizePx.width), UInt32(clamping: sizePx.height),
            cellPx.width, cellPx.height, UInt32(clamping: rootRows), &cursor)
        var cellAge: MTLTexture? = nil
        var rowOffsetTexture: MTLTexture? = nil
        if chain.usesEditInputs {
            if !fillLayerTable(&u) {
                u.iRootRows = Int32(clamping: rootRows)
            }
            cellAge = shared.cellAge.texture(grid: gridId, cols: cols, rows: rows, device: shared.device)
            u.iTimeLastEdit = shared.cellAge.lastEdit(grid: gridId)
            rowOffsetTexture = rowOffset.texture(
                cols: cols, rows: rows,
                cellWidthPx: cellPx.width, cellHeightPx: cellPx.height,
                gridOriginPx: simd_float2(0, 0),
                viewportHeightPx: Float(sizePx.height),
                offsets: [], rootOffset: scrollOffset,
                layerRect: { _ in (simd_float2(0, 0), cols, rows) },
                device: shared.device)
        } else {
            u.iTimeLastEdit = 0
        }
        let chainBelow = !chain.usesBelowFloats ? nil
            : isFloat ? below : shared.windowChainBackgroundTexture(clearColor: clearColor)
        let slot = chain.usesPrevFrame && feedback.ready ? feedback : nil
        let written = slot?.write ?? output
        guard encodeSurfaceCustomShaderChain(
            cmd: cmd, pipelines: chain.pipelines, input: input, output: written,
            pong: pong, pongSize: size, viewportSize: size,
            uvScale: SIMD2<Float>(1, 1), copyVertexBuffer: copyVB, sampler: sampler,
            uniforms: u,
            prevFrame: slot.map { $0.primed ? $0.read! : input },
            cellAge: cellAge,
            cellText: chain.usesCellText ? cellText : nil,
            rowOffset: rowOffsetTexture,
            belowFloats: chainBelow
        ) else { return false }
        slot?.rotate()
        result = written
        return true
    }

    /// True when every texture `needs` names exists.
    fileprivate func texturesReady(needs: WindowChainNeeds) -> Bool {
        input != nil && output != nil && (!needs.pong || pong.ready)
            && (!needs.feedback || feedback.ready) && (!needs.below || below != nil)
    }

    /// Makes the textures for a new size, and what `needs` names: the
    /// ping-pong pair, the feedback pair, `below`. Returns whether it
    /// created any, and whether it made the input and output (`sized`: a
    /// new state, a new size or a new pixel format).
    fileprivate func ensureTextures(
        device: MTLDevice, width: Int, height: Int, pixelFormat: MTLPixelFormat,
        needs: WindowChainNeeds
    ) -> (created: Bool, sized: Bool) {
        var created = false
        var sized = false
        let size = CGSize(width: width, height: height)
        if input == nil || output == nil || sizePx.width != width || sizePx.height != height
            || input?.pixelFormat != pixelFormat {
            let desc = makeSurfaceTextureDescriptor(
                size: size, pixelFormat: pixelFormat, usage: [.renderTarget, .shaderRead])
            input = device.makeTexture(descriptor: desc)
            output = device.makeTexture(descriptor: desc)
            input?.label = "WindowChain.input"
            output?.label = "WindowChain.output"
            sizePx = (width, height)
            pong.invalidate()
            feedback.invalidate()
            below = nil
            result = nil
            created = true
            sized = true
        }
        if !needs.below {
            below = nil
        } else if below == nil {
            below = device.makeTexture(descriptor: makeSurfaceTextureDescriptor(
                size: size, pixelFormat: pixelFormat, usage: [.renderTarget, .shaderRead]))
            below?.label = "WindowChain.below"
            created = true
        }
        if needs.pong, !pong.ready || pong.size != size {
            pong.ensure(device: device, size: size, pixelFormat: pixelFormat)
            created = true
        }
        if !needs.feedback {
            feedback.invalidate()
        } else if !feedback.ready || feedback.size != size {
            feedback.ensure(device: device, size: size, pixelFormat: pixelFormat)
            created = true
        }
        return (created, sized)
    }
}

/// What a window-chain state holds besides its input and output
/// (zonvie_window_chain_needs, the rule every frontend applies). The cell
/// textures are made by their holders when a frame first binds them.
struct WindowChainNeeds {
    let bits: UInt32
    var pong: Bool { bits & UInt32(ZONVIE_WINDOW_CHAIN_NEED_PONG) != 0 }
    var feedback: Bool { bits & UInt32(ZONVIE_WINDOW_CHAIN_NEED_FEEDBACK) != 0 }
    var below: Bool { bits & UInt32(ZONVIE_WINDOW_CHAIN_NEED_BELOW) != 0 }
    var pasteOverBelow: Bool { bits & UInt32(ZONVIE_WINDOW_CHAIN_NEED_PASTE_OVER_BELOW) != 0 }

    /// `isFloat`: a win_float_pos float. A surface's root is neither a
    /// float nor translucent here: it is drawn over the surface's clear
    /// colour and has no frame under it.
    init(chain: CompiledShaderChain, isFloat: Bool, isTranslucent: Bool, cols: Int, rows: Int) {
        bits = zonvie_window_chain_needs(
            UInt32(clamping: chain.pipelines.count), chain.usesPrevFrame, chain.usesBelowFloats,
            chain.usesEditInputs || chain.usesCellText, isFloat, isTranslucent,
            UInt32(clamping: cols), UInt32(clamping: rows))
    }
}

/// The result of `state`'s chain run of this frame, laid on `target` with the
/// window's corner at (`xPx`, `yPx`). Without `blend` it overwrites the
/// window's rect, alpha included. With it (a translucent window) the rect
/// becomes the frame under the window (`state.below`) with the result over
/// it: result.rgb + below * (1 - input alpha), with the input's alpha over
/// the frame's. So on a translucent window the alpha the chain wrote is
/// ignored, and the chain's colour is taken as premultiplied by the window's
/// alpha, as its input is. Draws nothing when the state has not run.
///
/// `enc` is an open pass over `target` that keeps its contents; every piece
/// of state the draws read is set here, so layer draws may come before and
/// after in the same pass. Returns false when the copy pipeline is missing.
func drawWindowChainPaste(
    enc: MTLRenderCommandEncoder, target: MTLTexture, state: SurfaceWindowChainState,
    blend: (cover: MTLRenderPipelineState, add: MTLRenderPipelineState)?,
    xPx: Int, yPx: Int, shared: SharedRenderResources
) -> Bool {
    guard let copyPipe = shared.copyPipeline, let copyVB = shared.copyVertexBuffer,
          let samp = shared.sampler else { return false }
    guard let result = state.result else { return true }
    // A layer drawn earlier in the pass left its clip.
    enc.setScissorRect(MTLScissorRect(x: 0, y: 0, width: target.width, height: target.height))
    enc.setViewport(MTLViewport(
        originX: Double(xPx), originY: Double(yPx),
        width: Double(state.sizePx.width), height: Double(state.sizePx.height), znear: 0, zfar: 1))
    enc.setVertexBuffer(copyVB, offset: 0, index: 0)
    var scale = SIMD2<Float>(1, 1)
    enc.setVertexBytes(&scale, length: MemoryLayout<SIMD2<Float>>.size, index: 1)
    enc.setFragmentSamplerState(samp, index: 0)
    func draw(_ texture: MTLTexture, _ pipeline: MTLRenderPipelineState) {
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentTexture(texture, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
    }
    if let blend, let below = state.below, let input = state.input {
        draw(below, copyPipe)
        draw(input, blend.cover)
        draw(result, blend.add)
    } else {
        draw(result, copyPipe)
    }
    return true
}

/// One render pass over `target` that keeps its contents, for `body`'s
/// draws. False when the encoder could not be made or `body` says so.
func withWindowChainLoadPass(
    cmd: MTLCommandBuffer, target: MTLTexture, label: String, _ body: (MTLRenderCommandEncoder) -> Bool
) -> Bool {
    let rpd = MTLRenderPassDescriptor()
    rpd.colorAttachments[0].texture = target
    rpd.colorAttachments[0].loadAction = .load
    rpd.colorAttachments[0].storeAction = .store
    guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return false }
    enc.label = label
    let ok = body(enc)
    enc.endEncoding()
    return ok
}

/// The window chains of one surface. Draw thread only.
///
/// `reconcile` is the only place a render texture is made; a frame's encode
/// reads the states and the scratch arrays and allocates nothing. The cell
/// textures of a chain that reads them (iRowOffset here, iCellAge in the
/// shared stores) are made by their holders the first time a frame binds
/// them at a size, and not again until the window's cell grid changes.
final class SurfaceWindowChains {
    private var states: [Int64: SurfaceWindowChainState] = [:]
    /// Grids whose chain is assigned but not compiled, with the name the
    /// `waiting` line was logged for.
    private var waiting: [Int64: String] = [:]
    /// The flagged layers of the last `reconcile` whose grid the names read
    /// from the core do not list (the names are older than the layout), as
    /// zonvie_window_chain_unnamed_key keys them; 0 when there is none.
    private var unnamedKey: UInt64 = 0
    /// `unnamedKey` as of the last time `takeUnnamedReread` said yes.
    private var rereadUnnamedKey: UInt64 = 0
    /// Scratch for `unnamedKey`, reused across reconciles.
    private var unnamedGrids: [Int64] = []
    /// Scratch for `reconcile`'s call of zonvie_window_chain_wants, reused
    /// across reconciles: the flagged layers (`candidateLayers[i]` is the
    /// layer of `candidates[i]`), the grids the names list, and the picks.
    private var candidates: [zonvie_window_chain_candidate] = []
    private var candidateLayers: [SurfaceLayer] = []
    private var namedGrids: [Int64] = []
    private var wantIndices = [UInt32](repeating: 0, count: Int(ZONVIE_SHADER_WINDOW_CHAINS_MAX))
    /// zonvie_window_chain_limit_note's state for this surface.
    private var limitLogged: UInt32 = 0

    /// Logs that this surface has `count` of what `limit` bounds, once each
    /// time the limit is passed; the line is the core's, the same on every
    /// frontend.
    private func noteLimit(_ limit: UInt32, count: Int) {
        var buf = (
            UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0),
            UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0))
        let line: String? = withUnsafeMutableBytes(of: &buf) { raw in
            let chars = raw.bindMemory(to: CChar.self)
            let len = zonvie_window_chain_limit_note(&limitLogged, limit, count, chars.baseAddress, chars.count)
            return len == 0 ? nil : String(decoding: UnsafeRawBufferPointer(rebasing: raw[..<len]), as: UTF8.self)
        }
        if let line { ZonvieCore.appLog(line) }
    }

    /// True when the names must be read again for the last `reconcile`:
    /// once per distinct set of unnamed flagged layers
    /// (frontend_rules.windowChainUnnamedKey, as Linux and Windows apply
    /// it), so a window the core still lists no name for after that read
    /// does not cause a read on every reconcile.
    private func takeUnnamedReread() -> Bool {
        guard unnamedKey != rereadUnnamedKey else { return false }
        rereadUnnamedKey = unnamedKey
        return unnamedKey != 0
    }

    /// zonvie_shader_window_plan input and output, reused frame to frame.
    /// `planLayers` is filled by `appendPlanLayer` between `beginPlan` and
    /// `endPlan`; the host maps index i back to its own layer.
    private(set) var planLayers: [zonvie_window_chain_layer] = []
    private var planSteps: [zonvie_window_chain_step] = []
    private var planSizeMismatch = false
    /// A size mismatch is logged once per run of frames that have one.
    private var sizeMismatchLogged = false

    var isEmpty: Bool { states.isEmpty }

    /// True while a window this surface draws has a chain that animates.
    /// States exist only for layers of the committed layout, so a window in
    /// a tab that is not shown does not count.
    private(set) var needsAnimation = false

    /// Makes, resizes and drops states so that there is exactly one per layer
    /// the core's rule picks (zonvie_window_chain_wants: flagged, named, not
    /// empty, within its limits) whose chain is compiled. Creates textures only
    /// for a new state, a changed size, or a chain that gained a second pass
    /// or began to read iPrevFrame.
    ///
    /// `root` is the root layer of an external surface (which is a Neovim
    /// window and can have a chain) with the size its rows are drawn at; the
    /// main surface's root is the container grid and passes none.
    /// Returns whether the set, a size or a chain changed.
    func reconcile(
        root: (layer: SurfaceLayer, widthPx: Int, heightPx: Int)? = nil,
        layers: [SurfaceLayerFrame], cellWidthPx: Int, cellHeightPx: Int,
        shared: SharedRenderResources, pixelFormat: MTLPixelFormat
    ) -> Bool {
        unnamedGrids.removeAll(keepingCapacity: true)
        defer {
            unnamedKey = unnamedGrids.withUnsafeBufferPointer {
                zonvie_window_chain_unnamed_key($0.baseAddress, $0.count)
            }
            if takeUnnamedReread() {
                // The layout flags a window the names read from the core do
                // not list yet; once per such set of windows. The read takes
                // the core's grid lock, so it is not made from a draw.
                DispatchQueue.main.async { [shared] in shared.syncShaderChainsFromCore() }
            }
        }
        // A surface with no assignment, before and now, does no more than
        // look at its layers' flags.
        if states.isEmpty, waiting.isEmpty, root?.layer.hasShaderChain != true,
           !layers.contains(where: { $0.layer.hasShaderChain }) {
            // Within every limit: the next time one is passed is logged.
            limitLogged = 0
            return false
        }
        var changed = false
        for state in states.values { state.live = false }
        var stillWaiting: [Int64] = []
        // A layer the rule picked: it is flagged, the names list its grid,
        // and its draw size is not empty.
        func visit(_ layer: SurfaceLayer, width: Int, height: Int, isSurfaceRoot: Bool) {
            let gridId = layer.gridId
            guard let assigned = shared.windowChain(forGrid: gridId) else {
                if let name = shared.windowChainNames[gridId] {
                    stillWaiting.append(gridId)
                    if waiting[gridId] != name {
                        waiting[gridId] = name
                        ZonvieCore.appLog("[WindowChain] grid=\(gridId) waiting for chain '\(name)'")
                    }
                }
                return
            }
            // A float's chain that reads iBelowFloats gets the frame under
            // the float; a translucent window's result is laid over it.
            let needs = WindowChainNeeds(
                chain: assigned.chain,
                isFloat: !isSurfaceRoot && layer.isFloat && !layer.isMsg,
                isTranslucent: !isSurfaceRoot && layer.isTranslucent,
                cols: layer.cols, rows: layer.rows)
            let state = states[gridId] ?? SurfaceWindowChainState(gridId: gridId)
            let made = state.ensureTextures(
                device: shared.device, width: width, height: height,
                pixelFormat: pixelFormat, needs: needs)
            if made.created { changed = true }
            // One line each time the window's input and output are made, on
            // every frontend; the textures a chain's needs add log nothing.
            if made.sized {
                ZonvieCore.appLog("[WindowChain] grid=\(gridId) textures \(width)x\(height)")
            }
            if needs.pasteOverBelow { shared.ensureWindowChainBlendPipelines() }
            // Without its textures the window is drawn as it is without a chain.
            guard state.texturesReady(needs: needs) else { return }
            state.live = true
            state.isSurfaceRoot = isSurfaceRoot
            states[gridId] = state
            state.chain = assigned.chain
            if state.chainKey?.name != assigned.name || state.chainKey?.generation != assigned.chain.generation {
                state.chainKey = (assigned.name, assigned.chain.generation)
                // Another chain's output is not this chain's previous frame.
                state.feedback.resetHistory()
                changed = true
                ZonvieCore.appLog("[WindowChain] grid=\(gridId) chain='\(assigned.name)' gen=\(assigned.chain.generation) attached")
            }
        }
        // The flagged layers, as the core's rule takes them.
        candidates.removeAll(keepingCapacity: true)
        candidateLayers.removeAll(keepingCapacity: true)
        var flagged = 0
        func offer(_ layer: SurfaceLayer, width: Int, height: Int) {
            flagged += 1
            guard candidates.count < Int(ZONVIE_WINDOW_CHAIN_FLAGGED_LAYERS_MAX) else { return }
            candidates.append(zonvie_window_chain_candidate(
                grid_id: layer.gridId, z: Int32(clamping: layer.z),
                w_px: UInt32(clamping: width), h_px: UInt32(clamping: height), flagged: true,
                cols: UInt32(clamping: layer.cols), rows: UInt32(clamping: layer.rows)))
            candidateLayers.append(layer)
        }
        var rootIndex: Int? = nil
        if let root, root.layer.hasShaderChain {
            offer(root.layer, width: root.widthPx, height: root.heightPx)
            if !candidates.isEmpty { rootIndex = 0 }
        }
        for entry in layers where entry.layer.hasShaderChain {
            let layer = entry.layer
            offer(
                layer,
                width: layer.drawWidthPx(surfaceCellWidthPx: cellWidthPx),
                height: layer.drawHeightPx(rows: layer.rows, surfaceCellHeightPx: cellHeightPx))
        }
        noteLimit(UInt32(ZONVIE_WINDOW_CHAIN_LIMIT_FLAGGED_LAYERS), count: flagged)
        namedGrids.removeAll(keepingCapacity: true)
        namedGrids.append(contentsOf: shared.windowChainNames.keys)
        for candidate in candidates where shared.windowChainNames[candidate.grid_id] == nil {
            unnamedGrids.append(candidate.grid_id)
        }
        // Which of them get a state (zonvie_window_chain_wants, the rule
        // Linux and Windows apply), in ascending z.
        let wantCount = candidates.withUnsafeBufferPointer { cands in
            namedGrids.withUnsafeBufferPointer { named in
                wantIndices.withUnsafeMutableBufferPointer { out in
                    zonvie_window_chain_wants(
                        cands.baseAddress, cands.count, named.baseAddress, named.count,
                        out.baseAddress, out.count)
                }
            }
        }
        for k in 0..<wantCount {
            let i = Int(wantIndices[k])
            visit(
                candidateLayers[i], width: Int(candidates[i].w_px), height: Int(candidates[i].h_px),
                isSurfaceRoot: i == rootIndex)
        }
        for (gridId, state) in states where !state.live {
            states.removeValue(forKey: gridId)
            // The window's iCellAge store goes with its chain, unless the
            // window is a surface of its own, which keeps one regardless.
            if !state.isSurfaceRoot { shared.cellAge.drop(grid: gridId) }
            changed = true
            ZonvieCore.appLog("[WindowChain] grid=\(gridId) detached")
        }
        for gridId in waiting.keys where !stillWaiting.contains(gridId) {
            waiting.removeValue(forKey: gridId)
        }
        needsAnimation = states.values.contains { $0.chain.needsAnimation }
        return changed
    }

    func state(gridId: Int64) -> SurfaceWindowChainState? {
        states[gridId]
    }

    // MARK: - The stage

    /// Starts this frame's plan input.
    func beginPlan() {
        planLayers.removeAll(keepingCapacity: true)
        planSizeMismatch = false
    }

    /// One layer of this frame, where it is drawn in the pad (`x_px` ..
    /// `h_px`, the scissor-padded rect) and at what size (`drawWidthPx` x
    /// `drawHeightPx`). It is chained when it has a state of exactly that
    /// size; a state of another size (its font changed under an unchanged
    /// layout) leaves it plain for this frame, and `endPlan` says so.
    func appendPlanLayer(
        gridId: Int64, xPx: Int, yPx: Int, wPx: Int, hPx: Int, z: Int,
        drawWidthPx: Int, drawHeightPx: Int
    ) {
        var chained = false
        if let state = states[gridId] {
            chained = state.sizePx.width == drawWidthPx && state.sizePx.height == drawHeightPx
            if !chained {
                planSizeMismatch = true
                if !sizeMismatchLogged {
                    sizeMismatchLogged = true
                    ZonvieCore.appLog("[WindowChain] grid=\(gridId) size mismatch: state \(state.sizePx.width)x\(state.sizePx.height), layer \(drawWidthPx)x\(drawHeightPx)")
                }
            }
        }
        planLayers.append(zonvie_window_chain_layer(
            grid_id: gridId,
            x_px: Int32(clamping: xPx), y_px: Int32(clamping: yPx),
            w_px: Int32(clamping: wPx), h_px: Int32(clamping: hPx),
            z: Int32(clamping: z), chained: chained ? 1 : 0))
    }

    /// Makes the plan of the layers appended since `beginPlan`. Returns true
    /// when a layer was left plain for a size mismatch: the caller then
    /// reconciles before the next frame and asks for it.
    ///
    /// A surface with more layers or plan steps than the stage's limits
    /// (ZONVIE_WINDOW_STAGE_LAYERS_MAX / _STEPS_MAX, the same on every
    /// frontend) gets an empty plan: that frame is drawn without its window
    /// chains, and the log says so once.
    func endPlan() -> Bool {
        if !planSizeMismatch { sizeMismatchLogged = false }
        planStepCount = 0
        noteLimit(UInt32(ZONVIE_WINDOW_CHAIN_LIMIT_STAGE_LAYERS), count: planLayers.count)
        guard planLayers.count <= Int(ZONVIE_WINDOW_STAGE_LAYERS_MAX) else { return planSizeMismatch }
        if planSteps.isEmpty {
            // Made once, at the most steps a plan may have.
            planSteps = [zonvie_window_chain_step](
                repeating: zonvie_window_chain_step(), count: Int(ZONVIE_WINDOW_STAGE_STEPS_MAX))
        }
        let stepCount = planLayers.withUnsafeBufferPointer { layers in
            planSteps.withUnsafeMutableBufferPointer { steps in
                zonvie_shader_window_plan(layers.baseAddress, layers.count, Int32.max, steps.baseAddress, steps.count)
            }
        }
        noteLimit(UInt32(ZONVIE_WINDOW_CHAIN_LIMIT_STAGE_STEPS), count: stepCount)
        if stepCount <= planSteps.count { planStepCount = stepCount }
        return planSizeMismatch
    }
    private var planStepCount = 0

    /// The pipelines a window's result is laid over its rect with: a
    /// translucent window that has the frame under it is blended over it;
    /// any other window, or one whose blend pipelines are not made, replaces
    /// its rect. The one rule for the input's clear colour and every paste of
    /// the window; the frame-under pass also runs for a float whose chain
    /// reads iBelowFloats.
    static func pasteBlend(
        layer: SurfaceLayer, state: SurfaceWindowChainState, shared: SharedRenderResources
    ) -> (cover: MTLRenderPipelineState, add: MTLRenderPipelineState)? {
        layer.isTranslucent && state.below != nil ? shared.windowChainBlendPipelines : nil
    }

    /// Where pad pixel (0, 0) lies in the space of the surface uniforms'
    /// cursor rect. The main surface's rect is in its drawable pixels (0);
    /// an external surface's is in the main drawable's (its iWindowOffset).
    /// A window's cursor origin is this plus its planned rect's corner,
    /// which is where its result is pasted.
    static func cursorOrigin(
        planned: zonvie_window_chain_layer, padOriginInCursorSpacePx: (Float, Float)
    ) -> (Float, Float) {
        (padOriginInCursorSpacePx.0 + Float(planned.x_px), padOriginInCursorSpacePx.1 + Float(planned.y_px))
    }

    /// Whether the native cursor goes into a window chain's input this frame
    /// and whether that chain then has the cursor (the caller draws it
    /// nowhere else): zonvie_window_chain_cursor, the rule every frontend
    /// applies. Pure.
    /// - `inside`: the uniforms' cursor rect is this window's.
    /// - `ownsVertices`: the surface's cursor vertices belong to this window.
    /// - `chainDrawsCursor`: the window's chain draws a cursor and the rect
    ///   has an area.
    static func cursorDecision(
        inside: Bool, ownsVertices: Bool, chainDrawsCursor: Bool, surfaceChainDrawsCursor: Bool
    ) -> (drawNative: Bool, taken: Bool) {
        let bits = zonvie_window_chain_cursor(inside, ownsVertices, chainDrawsCursor, surfaceChainDrawsCursor)
        return (
            bits & UInt32(ZONVIE_WINDOW_CHAIN_CURSOR_DRAW_NATIVE) != 0,
            bits & UInt32(ZONVIE_WINDOW_CHAIN_CURSOR_TAKEN) != 0)
    }

    /// The window chains of this frame, composed into `pad`, the copy of the
    /// frame that is presented or handed to the whole-surface chain, in the
    /// order of the plan `endPlan` made: a window with a chain is drawn alone
    /// into its own texture, its chain runs on that with the window's own
    /// coordinates, and the result replaces the window's rect in `pad`;
    /// every layer above it is then redrawn inside that rect. So no pixel of
    /// another window reaches a chain, and none is lost under a paste.
    /// `belowFloats` (iBelowFloats of the whole-surface chain, at the pad's
    /// extent) gets the same steps for the layers it holds.
    ///
    /// The cursor (`cursorDecision`): when it is on a window with a chain,
    /// the native cursor is drawn into that chain's input after the layer,
    /// unless that chain or the whole-surface chain draws it itself.
    ///
    /// Pre: `endPlan` was called this frame after the last `appendPlanLayer`.
    /// Returns false when a pass could not be encoded (no encoder, no copy
    /// pipeline, or a host pass called out of place); the caller abandons
    /// the frame.
    func encodeStage<Host: WindowChainStageHost>(
        _ f: inout Host.Frame, host: Host,
        cmd: MTLCommandBuffer, pad: MTLTexture, belowFloats: MTLTexture?,
        surfaceUniforms: zonvie_shader_uniforms, cursorGridId: Int64,
        padOriginInCursorSpacePx: (Float, Float),
        surfaceChainDrawsCursor: Bool, clearColor: MTLClearColor,
        shared: SharedRenderResources
    ) -> Bool {
        assert(planStepCount <= planSteps.count, "endPlan must run before encodeStage")
        // Every chain first: none reads the pad or iBelowFloats, only its
        // own textures and the results of the windows under it.
        for i in 0..<planStepCount {
            let step = planSteps[i]
            guard step.kind != UInt32(ZONVIE_WINDOW_CHAIN_STEP_REDRAW) else { continue }
            let index = Int(step.layer)
            let planned = planLayers[index]
            let layer = host.windowChainLayer(f, at: index)
            assert(layer.gridId == planned.grid_id, "the host's layer index must match planLayers")
            let isFloat = layer.isFloat && !layer.isMsg

            guard let state = states[layer.gridId], let input = state.input, state.output != nil else { continue }
            let chain = state.chain
            // A translucent window is drawn over nothing and its result is
            // laid over the frame under it; without the pipelines for that
            // it is treated as opaque.
            let blend = Self.pasteBlend(layer: layer, state: state, shared: shared)

            // 0) The frame under the window, for a float's chain that reads
            // it and for a translucent window's paste.
            if let under = state.below, blend != nil || (isFloat && chain.usesBelowFloats) {
                guard encodeUnder(
                    &f, host: host, cmd: cmd, target: under, stepsBefore: i, planned: planned,
                    layerIndex: index, clearColor: clearColor, shared: shared
                ) else { return false }
            }

            // 1) The layer alone, at the texture's origin.
            guard host.encodeWindowChainInput(
                &f, cmd: cmd, input: input, layerIndex: index,
                clearColor: blend != nil ? MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0) : clearColor
            ) else { return false }

            // The cursor, in this window's pixels.
            let inside = cursorGridId == layer.gridId
            state.updateCursor(
                inside: inside, rect: surfaceUniforms.iCurrentCursor,
                origin: Self.cursorOrigin(planned: planned, padOriginInCursorSpacePx: padOriginInCursorSpacePx))
            let decision = Self.cursorDecision(
                inside: inside, ownsVertices: host.windowChainOwnsCursorVertices(f, gridId: layer.gridId),
                chainDrawsCursor: chain.ownsCursor && state.cursor.current.2 > 0 && state.cursor.current.3 > 0,
                surfaceChainDrawsCursor: surfaceChainDrawsCursor)
            if decision.drawNative {
                // Part of the window's picture, so a layer redrawn above the
                // window covers it.
                guard host.encodeWindowChainCursor(&f, cmd: cmd, input: input, state: state, layerIndex: index)
                else { return false }
            }
            if decision.taken { host.windowChainTookCursor(&f) }

            // 2) Its chain, in the window's own coordinates.
            guard host.runWindowChain(
                &f, cmd: cmd, state: state, layerIndex: index,
                surfaceUniforms: surfaceUniforms, isFloat: isFloat, clearColor: clearColor
            ) else { return false }
        }

        // Then the plan on the pad, and on iBelowFloats for the layers it
        // holds, in one pass each: a load and a store of the target per
        // step would cost more than the steps' own draws.
        for targetIndex in 0..<2 {
            guard let target = targetIndex == 0 ? pad : belowFloats else { continue }
            let composed = withWindowChainLoadPass(cmd: cmd, target: target, label: "WindowChain.compose") { enc in
                for i in 0..<planStepCount {
                    let step = planSteps[i]
                    let index = Int(step.layer)
                    let planned = planLayers[index]
                    let layer = host.windowChainLayer(f, at: index)
                    // iBelowFloats holds the layers the below-floats pass draws.
                    if targetIndex == 1, layer.isFloat, !layer.isMsg { continue }
                    if step.kind == UInt32(ZONVIE_WINDOW_CHAIN_STEP_REDRAW) {
                        guard let clip = clampScissor(
                            x: Int(step.clip_x_px), y: Int(step.clip_y_px),
                            width: Int(step.clip_w_px), height: Int(step.clip_h_px),
                            targetWidth: target.width, targetHeight: target.height
                        ) else { continue }
                        guard host.encodeWindowChainRedraw(
                            &f, enc: enc, target: target, layerIndex: index, clip: clip,
                            into: targetIndex == 0 ? .pad : .belowFloats) else { return false }
                        continue
                    }
                    // 3) The result over the window's rect: an overwrite,
                    // alpha included, so nothing of the unshaded window
                    // shows through; a translucent window's over the frame
                    // under it.
                    guard let state = states[layer.gridId], state.input != nil, state.output != nil else { continue }
                    let blend = Self.pasteBlend(layer: layer, state: state, shared: shared)
                    guard drawWindowChainPaste(
                        enc: enc, target: target, state: state, blend: blend,
                        xPx: Int(planned.x_px), yPx: Int(planned.y_px), shared: shared
                    ) else { return false }
                }
                return true
            }
            guard composed else { return false }
        }
        return true
    }

    /// The frame under plan layer `layerIndex` into `target`, which has the
    /// layer's size and lies where `planned` puts it: the host's root rows
    /// and lower layers, then the plan steps that precede the layer's own
    /// (`stepsBefore`: the plan walks by ascending z, so they are the plan
    /// of the layers under it), with each lower window chain's result of
    /// this frame pasted instead of run again. No cursor, as in the
    /// whole-surface iBelowFloats.
    private func encodeUnder<Host: WindowChainStageHost>(
        _ f: inout Host.Frame, host: Host, cmd: MTLCommandBuffer, target: MTLTexture, stepsBefore: Int,
        planned: zonvie_window_chain_layer, layerIndex: Int, clearColor: MTLClearColor,
        shared: SharedRenderResources
    ) -> Bool {
        guard host.encodeWindowChainUnder(
            &f, cmd: cmd, target: target, planned: planned, layerIndex: layerIndex, clearColor: clearColor
        ) else { return false }
        // The lower steps in one pass, made at the first that reaches the
        // target.
        var enc: MTLRenderCommandEncoder? = nil
        defer { enc?.endEncoding() }
        func pass() -> MTLRenderCommandEncoder? {
            if let enc { return enc }
            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = target
            rpd.colorAttachments[0].loadAction = .load
            rpd.colorAttachments[0].storeAction = .store
            enc = cmd.makeRenderCommandEncoder(descriptor: rpd)
            enc?.label = "WindowChain.below.compose"
            return enc
        }
        for j in 0..<stepsBefore {
            let step = planSteps[j]
            let lowerIndex = Int(step.layer)
            let lowerPlanned = planLayers[lowerIndex]
            if step.kind == UInt32(ZONVIE_WINDOW_CHAIN_STEP_REDRAW) {
                guard let clip = clampScissor(
                    x: Int(step.clip_x_px) - Int(planned.x_px), y: Int(step.clip_y_px) - Int(planned.y_px),
                    width: Int(step.clip_w_px), height: Int(step.clip_h_px),
                    targetWidth: target.width, targetHeight: target.height
                ) else { continue }
                guard let enc = pass() else { return false }
                guard host.encodeWindowChainRedraw(
                    &f, enc: enc, target: target, layerIndex: lowerIndex, clip: clip, into: .under(planned)) else { return false }
                continue
            }
            let lower = host.windowChainLayer(f, at: lowerIndex)
            guard let lowerState = states[lower.gridId], lowerState.result != nil else { continue }
            let xPx = Int(lowerPlanned.x_px) - Int(planned.x_px)
            let yPx = Int(lowerPlanned.y_px) - Int(planned.y_px)
            guard xPx < target.width, yPx < target.height,
                  xPx + lowerState.sizePx.width > 0, yPx + lowerState.sizePx.height > 0 else { continue }
            guard let enc = pass() else { return false }
            guard drawWindowChainPaste(
                enc: enc, target: target, state: lowerState,
                blend: Self.pasteBlend(layer: lower, state: lowerState, shared: shared),
                xPx: xPx, yPx: yPx, shared: shared
            ) else { return false }
        }
        return true
    }
}

/// A per-row scroll offset of a surface whose viewport is `surfaceHeightPx`
/// high, restated for a target of `targetHeightPx` on which the viewport's
/// row y lies at y + `shiftYPx`.
func carriedSurfaceScrollOffset(
    _ offset: GridSurfaceRenderer.ScrollOffset, surfaceHeightPx: Float, shiftYPx: Float, targetHeightPx: Float
) -> GridSurfaceRenderer.ScrollOffset {
    var o = offset
    // NDC y runs +1 (top) to -1: px from the top is (1 - y) * h / 2.
    func carried(_ ndcY: Float) -> Float {
        1 - ((1 - ndcY) * surfaceHeightPx / 2 + shiftYPx) * 2 / targetHeightPx
    }
    o.offset_y *= surfaceHeightPx / targetHeightPx
    o.content_top_y = carried(o.content_top_y)
    o.content_bottom_y = carried(o.content_bottom_y)
    return o
}

/// The target of a window-chain REDRAW step.
enum WindowChainRedrawTarget {
    /// The pad, in the surface's pixels.
    case pad
    /// The whole-surface chain's iBelowFloats, at the pad's extent.
    case belowFloats
    /// A window's `below` texture, whose corner is at the planned layer's
    /// corner in the pad.
    case under(zonvie_window_chain_layer)
}

/// What a surface draws for `SurfaceWindowChains.encodeStage`: the
/// surface-specific passes. The stage owns the order, the cursor decision
/// and the pastes. Index `layerIndex` is into `planLayers` as the host
/// appended them. Each encode returns false when it could not encode its pass.
protocol WindowChainStageHost: AnyObject {
    associatedtype Frame
    /// The layer of plan entry `index`.
    func windowChainLayer(_ f: Frame, at index: Int) -> SurfaceLayer
    /// True when the surface's cursor vertices belong to `gridId`.
    func windowChainOwnsCursorVertices(_ f: Frame, gridId: Int64) -> Bool
    /// The layer redrawn whole into `target`, inside `clip` (target pixels),
    /// with `enc`, an open pass over `target` that other draws share: every
    /// piece of encoder state the layer reads is set here. False when it was
    /// called outside encodeStage or for a layer it cannot redraw: the caller
    /// abandons the frame.
    func encodeWindowChainRedraw(
        _ f: inout Frame, enc: MTLRenderCommandEncoder, target: MTLTexture, layerIndex: Int,
        clip: MTLScissorRect, into: WindowChainRedrawTarget) -> Bool
    /// The layer alone into `input`, at its origin, over `clearColor`.
    func encodeWindowChainInput(
        _ f: inout Frame, cmd: MTLCommandBuffer, input: MTLTexture, layerIndex: Int,
        clearColor: MTLClearColor) -> Bool
    /// The root's rows and every layer under the layer, over `clearColor`,
    /// into `target` whose corner is at `planned`'s.
    func encodeWindowChainUnder(
        _ f: inout Frame, cmd: MTLCommandBuffer, target: MTLTexture,
        planned: zonvie_window_chain_layer, layerIndex: Int, clearColor: MTLClearColor) -> Bool
    /// The native cursor into `input`, in the window's pixels.
    func encodeWindowChainCursor(
        _ f: inout Frame, cmd: MTLCommandBuffer, input: MTLTexture,
        state: SurfaceWindowChainState, layerIndex: Int) -> Bool
    /// Records that a window chain has the cursor this frame.
    func windowChainTookCursor(_ f: inout Frame)
    /// `state.run` with the layer's cells and inputs.
    func runWindowChain(
        _ f: inout Frame, cmd: MTLCommandBuffer, state: SurfaceWindowChainState, layerIndex: Int,
        surfaceUniforms: zonvie_shader_uniforms, isFloat: Bool, clearColor: MTLClearColor) -> Bool
}
