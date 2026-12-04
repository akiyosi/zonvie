import CoreGraphics
import Foundation
import Metal

/// One window of a surface that draws through a shader chain of its own
/// (`zonvie.shader.use(name, { win })`): the textures the chain runs between
/// and the chain it runs. Draw thread only.
final class SurfaceWindowChainState {
    let gridId: Int64
    /// The window's draw size, which every texture here has exactly, so the
    /// chain samples with a UV scale of 1.
    private(set) var sizePx: (width: Int, height: Int) = (0, 0)
    /// The layer alone, over the surface's clear colour.
    private(set) var input: MTLTexture?
    /// The chain's last pass, unless the chain reads iPrevFrame (`result`).
    private(set) var output: MTLTexture?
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

    /// What this frame's chain run left for the frame: valid after the run.
    var result: MTLTexture? { chain.usesPrevFrame ? feedback.read : output }

    /// True when every texture `chain` needs exists.
    fileprivate func texturesReady(for chain: CompiledShaderChain) -> Bool {
        input != nil && output != nil && (chain.pipelines.count < 2 || pong.ready)
            && (!chain.usesPrevFrame || feedback.ready)
    }

    /// Makes the textures for a new size, the ping-pong pair once the chain
    /// has a second pass, and the feedback pair while it reads iPrevFrame.
    /// Returns whether it created any.
    fileprivate func ensureTextures(
        device: MTLDevice, width: Int, height: Int, pixelFormat: MTLPixelFormat, for chain: CompiledShaderChain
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
    /// Set by `reconcile` when a layer is flagged and the names read from
    /// the core do not list its grid: the names are older than the layout.
    private(set) var hasUnnamedLayer = false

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
    /// Returns whether the set, a size or a chain changed.
    func reconcile(
        layers: [SurfaceLayerFrame], cellWidthPx: Int, cellHeightPx: Int,
        shared: SharedRenderResources, pixelFormat: MTLPixelFormat
    ) -> Bool {
        hasUnnamedLayer = false
        // A surface with no assignment, before and now, does no more than
        // look at its layers' flags.
        if states.isEmpty, waiting.isEmpty, !layers.contains(where: { $0.layer.hasShaderChain }) {
            return false
        }
        var changed = false
        for state in states.values { state.live = false }
        var stillWaiting: [Int64] = []
        for entry in layers where entry.layer.hasShaderChain {
            let layer = entry.layer
            let gridId = layer.gridId
            guard let assigned = shared.windowChain(forGrid: gridId) else {
                if let name = shared.windowChainNames[gridId] {
                    stillWaiting.append(gridId)
                    if waiting[gridId] != name {
                        waiting[gridId] = name
                        ZonvieCore.appLog("[WindowChain] grid=\(gridId) waiting for chain '\(name)'")
                    }
                } else {
                    hasUnnamedLayer = true
                }
                continue
            }
            let width = layer.drawWidthPx(surfaceCellWidthPx: cellWidthPx)
            let height = layer.drawHeightPx(rows: layer.rows, surfaceCellHeightPx: cellHeightPx)
            guard width > 0, height > 0 else { continue }
            let state = states[gridId] ?? SurfaceWindowChainState(gridId: gridId)
            if state.ensureTextures(
                device: shared.device, width: width, height: height,
                pixelFormat: pixelFormat, for: assigned.chain
            ) {
                changed = true
                ZonvieCore.appLog("[WindowChain] grid=\(gridId) textures \(width)x\(height)")
            }
            // Without its textures the window is drawn as it is without a chain.
            guard state.texturesReady(for: assigned.chain) else { continue }
            state.live = true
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
        for (gridId, state) in states where !state.live {
            states.removeValue(forKey: gridId)
            // The window's iCellAge store goes with its chain.
            shared.cellAge.drop(grid: gridId)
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

    func removeAll() {
        states.removeAll()
        waiting.removeAll()
        hasUnnamedLayer = false
        needsAnimation = false
    }
}
