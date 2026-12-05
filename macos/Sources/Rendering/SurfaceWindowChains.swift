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
    /// iCurrentCursor / iPreviousCursor in this window's pixels, and whether
    /// the cursor was on this window in the last frame drawn. The rects keep
    /// their last values while it is elsewhere.
    var cursor: (current: SIMD4<Float>, previous: SIMD4<Float>, inside: Bool) = (.zero, .zero, false)
    var chainKey: (name: String, generation: UInt32)?
    /// The chain of `chainKey`, held so a frame looks nothing up.
    fileprivate(set) var chain = CompiledShaderChain.empty
    /// Set for each state a reconcile pass keeps.
    fileprivate var live = false

    fileprivate init(gridId: Int64) {
        self.gridId = gridId
    }

    /// This frame's cursor: `local` is the surface's cursor rect in this
    /// window's pixels, read only while `inside`.
    func updateCursor(inside: Bool, local: SIMD4<Float>) {
        guard inside else {
            cursor.inside = false
            return
        }
        if !cursor.inside {
            // No trail from the window the cursor came from.
            cursor = (local, local, true)
            return
        }
        // Sub-pixel movement is an ease sliding the cursor along, as for the
        // surface's rect.
        let d = local - cursor.current
        if abs(d.x) >= 0.5 || abs(d.y) >= 0.5 || abs(d.z) >= 0.5 || abs(d.w) >= 0.5 {
            cursor.previous = cursor.current
        }
        cursor.current = local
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
        u.iResolution = (Float(sizePx.width), Float(sizePx.height), 1)
        u.iWindowOffset = (0, 0)
        u.iWindowSize = (Float(sizePx.width), Float(sizePx.height))
        u.iGridOrigin = (0, 0)
        u.iCellSize = (cellPx.width, cellPx.height)
        u.iCursorCellSize = (cellPx.width, cellPx.height)
        u.iLayerCount = 0
        u.iRootRows = Int32(clamping: rootRows)
        u.iCursorVisible = cursor.inside ? surfaceUniforms.iCursorVisible : 0
        u.iCurrentCursor = (cursor.current.x, cursor.current.y, cursor.current.z, cursor.current.w)
        u.iPreviousCursor = (cursor.previous.x, cursor.previous.y, cursor.previous.z, cursor.previous.w)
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

    /// True when every texture `chain` needs exists.
    fileprivate func texturesReady(for chain: CompiledShaderChain, needsBelow: Bool) -> Bool {
        input != nil && output != nil && (chain.pipelines.count < 2 || pong.ready)
            && (!chain.usesPrevFrame || feedback.ready) && (!needsBelow || below != nil)
    }

    /// Makes the textures for a new size, the ping-pong pair once the chain
    /// has a second pass, the feedback pair while it reads iPrevFrame, and
    /// `below` while `needsBelow`. Returns whether it created any.
    fileprivate func ensureTextures(
        device: MTLDevice, width: Int, height: Int, pixelFormat: MTLPixelFormat,
        for chain: CompiledShaderChain, needsBelow: Bool
    ) -> Bool {
        var created = false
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
        }
        if !needsBelow {
            below = nil
        } else if below == nil {
            below = device.makeTexture(descriptor: makeSurfaceTextureDescriptor(
                size: size, pixelFormat: pixelFormat, usage: [.renderTarget, .shaderRead]))
            below?.label = "WindowChain.below"
            created = true
        }
        if chain.pipelines.count > 1, !pong.ready || pong.size != size {
            pong.ensure(device: device, size: size, pixelFormat: pixelFormat)
            created = true
        }
        if !chain.usesPrevFrame {
            feedback.invalidate()
        } else if !feedback.ready || feedback.size != size {
            feedback.ensure(device: device, size: size, pixelFormat: pixelFormat)
            created = true
        }
        return created
    }
}

/// The result of `state`'s chain run of this frame, laid on `target` with the
/// window's corner at (`xPx`, `yPx`). Without `blend` it overwrites the
/// window's rect, alpha included. With it (a translucent window) the rect
/// becomes the frame under the window (`state.below`) with the result over
/// it: result.rgb + below * (1 - input alpha), with the input's alpha over
/// the frame's. So on a translucent window the alpha the chain wrote is
/// ignored, and the chain's colour is taken as premultiplied by the window's
/// alpha, as its input is. Encodes nothing when the state has not run. Returns false when the pass could not
/// be made.
func encodeWindowChainPaste(
    cmd: MTLCommandBuffer, target: MTLTexture, state: SurfaceWindowChainState,
    blend: (cover: MTLRenderPipelineState, add: MTLRenderPipelineState)?,
    xPx: Int, yPx: Int, shared: SharedRenderResources
) -> Bool {
    guard let copyPipe = shared.copyPipeline, let copyVB = shared.copyVertexBuffer,
          let samp = shared.sampler else { return false }
    guard let result = state.result else { return true }
    let rpd = MTLRenderPassDescriptor()
    rpd.colorAttachments[0].texture = target
    rpd.colorAttachments[0].loadAction = .load
    rpd.colorAttachments[0].storeAction = .store
    guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return false }
    enc.label = "WindowChain.paste"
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
    enc.endEncoding()
    return true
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

    /// True when the names must be read again for the last `reconcile`:
    /// once per distinct set of unnamed flagged layers
    /// (frontend_rules.windowChainUnnamedKey, as Linux and Windows apply
    /// it), so a window the core still lists no name for after that read
    /// does not cause a read on every reconcile.
    func takeUnnamedReread() -> Bool {
        guard unnamedKey != rereadUnnamedKey else { return false }
        rereadUnnamedKey = unnamedKey
        return unnamedKey != 0
    }

    /// zonvie_shader_window_plan input and output, reused frame to frame.
    var planLayers: [zonvie_window_chain_layer] = []
    var planSteps: [zonvie_window_chain_step] = []

    var isEmpty: Bool { states.isEmpty }

    /// True while a window this surface draws has a chain that animates.
    /// States exist only for layers of the committed layout, so a window in
    /// a tab that is not shown does not count.
    private(set) var needsAnimation = false

    /// Makes, resizes and drops states so that there is exactly one per layer
    /// that has hasShaderChain and a compiled chain. Creates textures only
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
        }
        // A surface with no assignment, before and now, does no more than
        // look at its layers' flags.
        if states.isEmpty, waiting.isEmpty, root?.layer.hasShaderChain != true,
           !layers.contains(where: { $0.layer.hasShaderChain }) {
            return false
        }
        var changed = false
        for state in states.values { state.live = false }
        var stillWaiting: [Int64] = []
        func visit(_ layer: SurfaceLayer, width: Int, height: Int, isSurfaceRoot: Bool) {
            let gridId = layer.gridId
            guard let assigned = shared.windowChain(forGrid: gridId) else {
                if let name = shared.windowChainNames[gridId] {
                    stillWaiting.append(gridId)
                    if waiting[gridId] != name {
                        waiting[gridId] = name
                        ZonvieCore.appLog("[WindowChain] grid=\(gridId) waiting for chain '\(name)'")
                    }
                } else {
                    unnamedGrids.append(gridId)
                }
                return
            }
            guard width > 0, height > 0 else { return }
            // A float's chain that reads iBelowFloats gets the frame under
            // the float; a translucent window's result is laid over it.
            let needsBelow = !isSurfaceRoot
                && (layer.isTranslucent || (layer.isFloat && !layer.isMsg && assigned.chain.usesBelowFloats))
            let state = states[gridId] ?? SurfaceWindowChainState(gridId: gridId)
            if state.ensureTextures(
                device: shared.device, width: width, height: height,
                pixelFormat: pixelFormat, for: assigned.chain, needsBelow: needsBelow
            ) {
                changed = true
                ZonvieCore.appLog("[WindowChain] grid=\(gridId) textures \(width)x\(height)")
            }
            if layer.isTranslucent { shared.ensureWindowChainBlendPipelines() }
            // Without its textures the window is drawn as it is without a chain.
            guard state.texturesReady(for: assigned.chain, needsBelow: needsBelow) else { return }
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
        if let root, root.layer.hasShaderChain {
            visit(root.layer, width: root.widthPx, height: root.heightPx, isSurfaceRoot: true)
        }
        for entry in layers where entry.layer.hasShaderChain {
            let layer = entry.layer
            visit(
                layer,
                width: layer.drawWidthPx(surfaceCellWidthPx: cellWidthPx),
                height: layer.drawHeightPx(rows: layer.rows, surfaceCellHeightPx: cellHeightPx),
                isSurfaceRoot: false)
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
}
