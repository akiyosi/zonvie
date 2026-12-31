import AppKit
import Metal
import MetalKit
import simd

// MARK: - Surface Render Helpers Shared With ExternalGridView
//
// File-scope because both surfaces call them and neither owns them. They live
// here rather than in MetalTypes.swift because they reach ZonvieCore's logging
// and the shader C ABI, and MetalTypes.swift is compiled standalone by the
// `zig build test` Swift targets, which have neither.

/// Ask the core for the bloom chain's geometry and carry it into the shape
/// MetalTypes.swift can hold. That file is compiled on its own by `zig build
/// test`, so the translation has to happen somewhere that can see the C ABI.
func surfaceGlowChain(surfaceWidthPx: Int, surfaceHeightPx: Int, radiusScale: Float) -> SurfaceGlowChain {
    var c = zonvie_glow_chain()
    zonvie_core_glow_chain_plan(UInt32(max(0, surfaceWidthPx)), UInt32(max(0, surfaceHeightPx)), radiusScale, &c)
    // The plan fills both arrays and says how many entries are the ladder; drop
    // the padding here so the encoder just walks what it is given.
    let levels = min(Int(c.level_count), SurfaceGlowChain.mipCount)
    func passes(_ tuple: (zonvie_glow_pass, zonvie_glow_pass, zonvie_glow_pass)) -> [SurfaceGlowChain.Pass] {
        [tuple.0, tuple.1, tuple.2].prefix(levels).map {
            .init(src: Int($0.src), dst: Int($0.dst),
                  dstWidthPx: Int($0.dst_w_px), dstHeightPx: Int($0.dst_h_px))
        }
    }
    return .init(
        halfWidthPx: Int(c.half_w_px),
        halfHeightPx: Int(c.half_h_px),
        mipWidthPx: [Int(c.mip_w_px.0), Int(c.mip_w_px.1), Int(c.mip_w_px.2)],
        mipHeightPx: [Int(c.mip_h_px.0), Int(c.mip_h_px.1), Int(c.mip_h_px.2)],
        down: passes(c.down),
        up: passes(c.up)
    )
}

extension RowScrollBlitPlan {
    /// Ask the core where this scroll's blit reads and writes. Nil means no
    /// blit is worth encoding and the caller redraws the region instead.
    ///
    /// The arithmetic is `src/core/row_scroll.zig`, which the Windows frontend
    /// calls as Zig; this is the same answer through the C ABI. The Swift
    /// struct stays a separate shape so the draw code keeps reading
    /// `dirtyRows` as a Range.
    static func make(
        rowStart: Int,
        rowEnd: Int,
        rowsDelta: Int,
        originXPx: Int = 0,
        originYPx: Int = 0,
        widthPx: Int,
        textureWidthPx: Int,
        textureHeightPx: Int,
        rowHeightPx: Int
    ) -> RowScrollBlitPlan? {
        var c = zonvie_row_scroll_plan()
        guard zonvie_core_row_scroll_plan_make(
            UInt32(max(0, rowStart)),
            UInt32(max(0, rowEnd)),
            Int32(clamping: rowsDelta),
            Int32(clamping: originXPx),
            Int32(clamping: originYPx),
            Int32(clamping: widthPx),
            Int32(clamping: textureWidthPx),
            Int32(clamping: textureHeightPx),
            Int32(clamping: rowHeightPx),
            &c
        ) else { return nil }
        return RowScrollBlitPlan(
            srcYPx: Int(c.src_y_px),
            dstYPx: Int(c.dst_y_px),
            copyWidthPx: Int(c.copy_w_px),
            copyHeightPx: Int(c.copy_h_px),
            clearTopPx: Int(c.clear_top_px),
            clearBottomPx: Int(c.clear_bottom_px),
            clampedRowEnd: Int(c.clamped_row_end),
            dirtyRows: Int(c.dirty_row_start)..<Int(c.dirty_row_end),
            originXPx: Int(c.origin_x_px),
            originYPx: Int(c.origin_y_px)
        )
    }

    /// The rows to redraw when the blit never ran. Nil when nothing of the
    /// region is inside the texture.
    static func dirtyRowsWithoutBlit(
        rowStart: Int,
        rowEnd: Int,
        originYPx: Int = 0,
        textureHeightPx: Int,
        rowHeightPx: Int
    ) -> Range<Int>? {
        var start: UInt32 = 0
        var end: UInt32 = 0
        guard zonvie_core_row_scroll_dirty_rows_without_blit(
            UInt32(max(0, rowStart)),
            UInt32(max(0, rowEnd)),
            Int32(clamping: originYPx),
            Int32(clamping: textureHeightPx),
            Int32(clamping: rowHeightPx),
            &start,
            &end
        ) else { return nil }
        return Int(start)..<Int(end)
    }

    /// The plan in the core's own shape, for the calls that take one back.
    var cValue: zonvie_row_scroll_plan {
        zonvie_row_scroll_plan(
            origin_x_px: Int32(clamping: originXPx),
            origin_y_px: Int32(clamping: originYPx),
            src_y_px: Int32(clamping: srcYPx),
            dst_y_px: Int32(clamping: dstYPx),
            copy_w_px: Int32(clamping: copyWidthPx),
            copy_h_px: Int32(clamping: copyHeightPx),
            clear_top_px: Int32(clamping: clearTopPx),
            clear_bottom_px: Int32(clamping: clearBottomPx),
            clamped_row_end: UInt32(clamping: clampedRowEnd),
            dirty_row_start: UInt32(clamping: dirtyRows.lowerBound),
            dirty_row_end: UInt32(clamping: dirtyRows.upperBound)
        )
    }
}

/// What a scroll blit under `plan` did to `layer`, drawn over the blitted
/// region: the core's `overBlitRows` (`src/core/row_scroll.zig`) through the
/// C ABI. nil when the layer is empty or the blit does not reach it.
func layerOverBlitRows(
    plan: RowScrollBlitPlan,
    rowsDelta: Int,
    layer: SurfaceLayer,
    cellWidthPx: Int,
    rowHeightPx: Int
) -> zonvie_over_blit_rows? {
    guard rowHeightPx > 0, layer.rows > 0, layer.cols > 0 else { return nil }
    var cPlan = plan.cValue
    var over = zonvie_over_blit_rows()
    guard zonvie_core_row_scroll_over_blit_rows(
        &cPlan,
        Int32(clamping: rowsDelta),
        Int32(clamping: Int(layer.originPx.x.rounded(.down))),
        Int32(clamping: Int(layer.originPx.y.rounded(.down))),
        UInt32(clamping: layer.rows),
        UInt32(clamping: layer.cols),
        Int32(clamping: layer.cellWidthPx > 0 ? layer.cellWidthPx : cellWidthPx),
        Int32(clamping: layer.rowHeightPx(surfaceCellHeightPx: rowHeightPx)),
        &over
    ) else { return nil }
    return over
}

extension GridSurfaceRenderer.ScrollOffsetInfo {
    /// One grid's entry, with its rows and margins from the core's grid info.
    init(grid: ZonvieCore.GridInfo, offsetYPx: Float, gridTopYNDC: Float, zindex: Int32,
         rowHeightPx: Float = 0, extentHeightPx: Float = 0) {
        self.init(
            gridId: grid.gridId,
            offsetYPx: offsetYPx,
            gridTopYNDC: gridTopYNDC,
            gridRows: grid.rows,
            marginTop: grid.marginTop,
            marginBottom: grid.marginBottom,
            zindex: zindex,
            rowHeightPx: rowHeightPx,
            extentHeightPx: extentHeightPx
        )
    }
}

/// Append the rows the blit dragged the layer's pixels into (`under`) and
/// the rows they came from (`shifted`).
func appendOverBlitUnderAndShiftedRows(_ over: zonvie_over_blit_rows, into rows: inout [Int]) {
    if over.has_under != 0 {
        rows.append(contentsOf: Int(over.under_first)...Int(over.under_last))
    }
    if over.has_shifted != 0 {
        rows.append(contentsOf: Int(over.shifted_first)...Int(over.shifted_last))
    }
}

/// Record what a row callback found missing, so the provisioner can supply it
/// after the bracket closes. Returns false when the row cannot be written this
/// flush; the caller owns `flushFailed`, which is the only part of this
/// decision that is not shared.
///
/// `lockHeld` is for the call sites that already hold the surface's lock. The
/// main surface has none and passes false; an external surface has several.
func requireSurfaceRowCapacity(
    bufferSets: [SurfaceBufferSet],
    ledger: SurfaceRowCapacityLedger,
    lock: NSLock,
    lockHeld: Bool,
    row: Int,
    vertexCount: Int,
    totalRows: Int,
    maxRowBuffers: Int,
    mappingSetIndex: Int,
    rowIsPhysical: Bool,
    logLabel: String
) -> Bool {
    switch surfaceRowCapacityVerdict(
        bufferSets: bufferSets,
        row: row,
        vertexCount: vertexCount,
        totalRows: totalRows,
        maxRowBuffers: maxRowBuffers,
        mappingSetIndex: mappingSetIndex,
        rowIsPhysical: rowIsPhysical
    ) {
    case .ready:
        return true

    case .invalid:
        return false

    case .needsProvisioning(let capacityRow, let requiredRows, let neededVertexCount):
        if !lockHeld { lock.lock() }
        ledger.require(rows: requiredRows, row: capacityRow, vertexCount: neededVertexCount)
        let newRequiredRows = ledger.requiredRows
        if !lockHeld { lock.unlock() }
        ZonvieCore.appLogScrollMode(
            "[scroll_debug] row_capacity_required surface=\(logLabel) row=\(row) " +
            "capacityRow=\(capacityRow) vertexCount=\(vertexCount) " +
            "totalRows=\(totalRows) requiredRowsNow=\(newRequiredRows)"
        )
        return false
    }
}

/// One content row into a bracket's write set: the body both surfaces' row
/// callbacks ran. Allocation is synchronous (an async pre-provisioning gate
/// did not converge under sustained scroll). Nil when the row could not be
/// written, with the capacity it owes recorded for the provisioner and the
/// flush the caller's to fail; otherwise whether it changed the row structure
/// (the first row-mode row, or a new grid size), which the sets' sparse
/// history cannot carry.
func submitSurfaceWriteSetRow(
    bufferSets: [SurfaceBufferSet],
    writeSetIndex: Int,
    sourceSetIndex: Int,
    device: MTLDevice,
    ledger: SurfaceRowCapacityLedger,
    lock: NSLock,
    rowStart: Int,
    ptr: UnsafeRawPointer?,
    count: Int,
    maxRowBuffers: Int,
    totalRows: Int,
    totalCols: Int,
    logLabel: @autoclosure () -> String,
    inflightRowBuffers: (Int) -> (MTLBuffer?, MTLBuffer?)
) -> Bool? {
    let sourceSet = bufferSets[sourceSetIndex]
    let structural = !sourceSet.rowState.usingRowBuffers
        || totalRows != sourceSet.knownTotalRows
        || totalCols != sourceSet.knownTotalCols
    if submitSurfaceRowVertices(
        target: bufferSets[writeSetIndex],
        sourceSet: sourceSet,
        device: device,
        rowStart: rowStart,
        ptr: ptr,
        count: count,
        maxRowBuffers: maxRowBuffers,
        totalRows: totalRows,
        totalCols: totalCols,
        inflightRowBuffers: inflightRowBuffers
    ) {
        return structural
    }
    _ = requireSurfaceRowCapacity(
        bufferSets: bufferSets,
        ledger: ledger,
        lock: lock,
        lockHeld: false,
        row: rowStart,
        vertexCount: count,
        totalRows: totalRows,
        maxRowBuffers: maxRowBuffers,
        mappingSetIndex: writeSetIndex,
        rowIsPhysical: false,
        logLabel: logLabel()
    )
    return nil
}

/// Provision the row capacity `ledger` owes, outside any flush bracket.
///
/// `isBusyLocked` is evaluated while the lock is held and reports whatever else
/// the surface has in flight; the two surfaces track their flush bracket under
/// different flags, which is the only part of this decision they do not share.
/// `busyLogDetailLocked` is likewise read under the lock, and only when the
/// scroll-mode log tier is on.
func provisionSurfaceRowCapacity(
    ledger: SurfaceRowCapacityLedger,
    lock: NSLock,
    bufferSets: [SurfaceBufferSet],
    device: MTLDevice,
    maxRowBuffers: Int,
    logLabel: String,
    isBusyLocked: () -> Bool,
    busyLogDetailLocked: () -> String
) -> SurfaceRowProvisionStatus {
    lock.lock()
    if ledger.hardFailure {
        lock.unlock()
        return .hardFailure
    }
    // Nothing owed: answer ready regardless of what this surface is currently
    // doing. Asked before the busy check because a surface presenting at
    // refresh rate almost always has a frame in flight, and the caller folds
    // any one surface's .retry into an app-wide verdict — an idle ledger would
    // otherwise keep the whole retry re-arming.
    guard ledger.requiredRows > 0 else {
        lock.unlock()
        return .ready
    }
    if ledger.provisioning || isBusyLocked() {
        let detail = ZonvieCore.appLogEnabled ? busyLogDetailLocked() : ""
        let provisioning = ledger.provisioning
        lock.unlock()
        ZonvieCore.appLogScrollMode(
            "[scroll_debug] row_capacity_retry_blocked surface=\(logLabel) " +
            "\(detail) provisioning=\(provisioning)"
        )
        return .retry
    }
    ledger.provisioning = true
    let requiredRows = ledger.requiredRows
    let requiredVertexCounts = Array(ledger.requiredVertexCounts[0..<requiredRows])
    for row in 0..<requiredRows {
        ledger.requiredVertexCounts[row] = 0
    }
    ledger.requiredRows = 0
    lock.unlock()

    let planResult = makeSurfaceRowProvisionPlan(
        bufferSets: bufferSets,
        device: device,
        requiredRowCount: requiredRows,
        requiredVertexCounts: requiredVertexCounts,
        maxRowBuffers: maxRowBuffers
    )

    lock.lock()
    defer {
        ledger.provisioning = false
        lock.unlock()
    }
    switch planResult {
    case .overBudget:
        ledger.hardFailure = true
        return .hardFailure
    case .allocationFailed(let partialPlan):
        let metrics = partialPlan.metrics
        ZonvieCore.appLog(
            "[\(logLabel)] row provisioning allocation failed " +
            "attempt=\(metrics.allocationAttemptCount) created=\(metrics.createdBufferCount) " +
            "createdBytes=\(metrics.createdBufferBytes) planned=\(metrics.plannedReplacementCount) " +
            "plannedBytes=\(metrics.plannedReplacementBytes) live=\(metrics.liveBufferCount) " +
            "liveBytes=\(metrics.liveBufferBytes)"
        )
        // Private pool publication is independent of committed rowState.
        // Retaining the successful prefix makes every retry monotonic without
        // exposing a partially rendered frame.
        applySurfaceRowProvisionPlan(
            partialPlan,
            to: bufferSets,
            maxRowBuffers: maxRowBuffers
        )
        ledger.require(rows: requiredRows, vertexCounts: requiredVertexCounts)
        return .retry
    case .ready(let plan):
        if ZonvieCore.appLogEnabled && plan.metrics.createdBufferCount > 0 {
            ZonvieCore.appLogPerf(
                "[perf] row_provision surface=\(logLabel) created=\(plan.metrics.createdBufferCount) " +
                "createdBytes=\(plan.metrics.createdBufferBytes) attempts=\(plan.metrics.allocationAttemptCount) " +
                "peakBytes=\(plan.metrics.liveBufferBytes + plan.metrics.plannedReplacementBytes)"
            )
        }
        applySurfaceRowProvisionPlan(plan, to: bufferSets, maxRowBuffers: maxRowBuffers)
    }
    return ledger.requiredRows == 0 ? .ready : .retry
}

/// Encode the user's custom post-process chain, sampling `input` and writing
/// the last pass into `output`.
///
/// Intermediate passes ping-pong through `pong`, which is sized here because
/// only a chain longer than one pass needs it. Returns false when the chain
/// could not be fully encoded; `output` is then still untouched — every
/// partial pass wrote into `pong` — so the caller falls back to its own copy.
///
/// `pongSize` is the caller's drawable size rather than `output`'s dimensions:
/// the two surfaces each derive it from their own view, and reading it off the
/// texture would change which value the pair is keyed on.
/// Which route put the back buffer on the drawable, or that none did.
enum SurfaceDrawablePresentation {
    case customShaderChain
    case plainCopy
    case notEncoded

    var encoded: Bool { self != .notEncoded }
    var tookCustomShaderChain: Bool { self == .customShaderChain }
}

/// The Zonvie edit-effect inputs one surface hands its chain: its own
/// feedback pair (iPrevFrame, nil unless a shader reads it), its cell-age
/// texture (iCellAge, nil until its store is sized or when no shader reads
/// it), its cell-text texture (iCellText, likewise) and its row-offset
/// texture (iRowOffset, with the cell-age one). Nil as a whole when no
/// loaded shader reads any of them.
struct SurfaceEditInputs {
    let feedback: SurfaceFeedbackTextures?
    let cellAge: MTLTexture?
    let cellText: MTLTexture?
    let rowOffset: MTLTexture?

    /// Nil when the loaded chain reads none of the inputs.
    static func make(
        shared: SharedRenderResources,
        feedback: SurfaceFeedbackTextures,
        cellAge: () -> MTLTexture?,
        cellText: () -> MTLTexture?,
        rowOffset: () -> MTLTexture?
    ) -> SurfaceEditInputs? {
        guard shared.activeChainUsesEditInputs || shared.shaderWantsPrevFrame else { return nil }
        return SurfaceEditInputs(
            feedback: shared.shaderWantsPrevFrame ? feedback : nil,
            cellAge: shared.activeChainUsesEditInputs ? cellAge() : nil,
            cellText: shared.activeChainUsesCellText ? cellText() : nil,
            rowOffset: shared.activeChainUsesEditInputs ? rowOffset() : nil)
    }
}

/// A surface's iRowOffset texture: per screen cell, how many pixels down
/// that cell's content is drawn from its grid rect this frame. Rebuilt from
/// the frame's scroll offsets on every shaded draw; the texture is remade
/// only when the cell grid changes, and a frame at rest after another at
/// rest uploads nothing.
final class SurfaceRowOffsetTexture {
    private var texture: MTLTexture?
    private var scratch: [Float] = []
    private var uploadedAtRest = false

    /// `cols` x `rows` cells of `cellWidthPx` x `cellHeightPx` from
    /// `gridOriginPx` down the drawable. A grid's offset covers its layer's
    /// rect when `layerRect` knows the grid (a layer's origin is already
    /// relative to the grid origin), else its content rows across every
    /// column. The content rows (NDC bounds over `viewportHeightPx`) also
    /// clip a scrolling layer's rect: the vertex pass leaves its margin rows
    /// (winbar, border) in place. Bodily-moved floats are written after the
    /// others so they win where they overlap.
    func texture(
        cols: Int, rows: Int, cellWidthPx: Float, cellHeightPx: Float,
        gridOriginPx: simd_float2, viewportHeightPx: Float,
        offsets: [GridSurfaceRenderer.ScrollOffset],
        rootOffset: GridSurfaceRenderer.ScrollOffset? = nil,
        layerRect: (Int64) -> (originPx: simd_float2, cols: Int, rows: Int)?,
        device: MTLDevice
    ) -> MTLTexture? {
        guard cols > 0, rows > 0, cellWidthPx > 0, cellHeightPx > 0, viewportHeightPx > 0 else { return nil }
        let n = cols * rows
        if scratch.count != n {
            scratch = [Float](repeating: 0, count: n)
            uploadedAtRest = false
        } else {
            for i in scratch.indices { scratch[i] = 0 }
        }
        var moving = false
        // `rootOffset` is a surface that keeps its root's offset apart from
        // its hosted ones; folded in here so the caller allocates no list.
        for pass in 0..<2 {
            for k in 0...offsets.count {
                guard let o = k < offsets.count ? offsets[k] : rootOffset else { continue }
                guard (o.move_all != 0) == (pass == 1) else { continue }
                guard o.offset_y.isFinite, o.offset_y != 0 else { continue }
                let px = -o.offset_y * viewportHeightPx / 2
                var r0 = 0, r1 = rows, c0 = 0, c1 = cols
                let layer = layerRect(Int64(o.grid_id))
                if let layer {
                    r0 = Int((layer.originPx.y / cellHeightPx).rounded())
                    r1 = r0 + layer.rows
                    c0 = Int((layer.originPx.x / cellWidthPx).rounded())
                    c1 = c0 + layer.cols
                } else if o.move_all != 0 {
                    continue
                }
                if o.move_all == 0 {
                    // NDC y runs +1 (top) to -1: px from the top is (1 - y) * h / 2.
                    r0 = max(r0, Int((((1 - o.content_top_y) * viewportHeightPx / 2 - gridOriginPx.y) / cellHeightPx).rounded()))
                    r1 = min(r1, Int((((1 - o.content_bottom_y) * viewportHeightPx / 2 - gridOriginPx.y) / cellHeightPx).rounded()))
                }
                r0 = max(0, r0)
                r1 = min(rows, r1)
                c0 = max(0, c0)
                c1 = min(cols, c1)
                guard r0 < r1, c0 < c1 else { continue }
                for r in r0..<r1 {
                    let base = r * cols
                    for c in c0..<c1 { scratch[base + c] = px }
                }
                moving = true
            }
        }
        if texture == nil || texture!.width != cols || texture!.height != rows {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .r32Float, width: cols, height: rows, mipmapped: false)
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            guard let tex = device.makeTexture(descriptor: desc) else { return nil }
            texture = tex
            uploadedAtRest = false
        }
        if !moving && uploadedAtRest { return texture }
        scratch.withUnsafeBytes { raw in
            texture?.replace(
                region: MTLRegionMake2D(0, 0, cols, rows), mipmapLevel: 0,
                withBytes: raw.baseAddress!, bytesPerRow: cols * MemoryLayout<Float>.size)
        }
        uploadedAtRest = !moving
        return texture
    }
}

@discardableResult
func encodeSurfaceBackBufferToDrawable(
    cmd: MTLCommandBuffer,
    backTex: MTLTexture,
    drawableTexture: MTLTexture,
    customShaderPipelines: [CustomShaderPipeline],
    runsCustomShaderChain: Bool,
    customShaderPong: SurfacePingPongTextures,
    pongSize: CGSize,
    copyPipeline: MTLRenderPipelineState?,
    copyVertexBuffer: MTLBuffer?,
    sampler: MTLSamplerState?,
    bilinearSampler: MTLSamplerState?,
    editInputs: SurfaceEditInputs? = nil,
    belowFloats: MTLTexture? = nil,
    makeUniforms: () -> zonvie_shader_uniforms,
    prepareCopy: (MTLRenderPassDescriptor) -> Void = { _ in }
) -> SurfaceDrawablePresentation {
    if runsCustomShaderChain,
       !customShaderPipelines.isEmpty,
       let copyVB = copyVertexBuffer,
       let bilinSamp = bilinearSampler
    {
        // With edit inputs the last pass writes into the feedback slot, so
        // the NEXT frame can sample it as iPrevFrame, and a copy then moves it
        // onto the drawable. Frame 0 has nothing in the read slot yet; the
        // shader gets the current composite instead of uninitialized memory.
        // Every texture the chain samples shares the back buffer's allocated
        // extent, of which `pongSize` (the drawable) is the defined region.
        let capacitySize = CGSize(width: backTex.width, height: backTex.height)
        let uvScale = surfaceUVScale(logicalSize: pongSize, capacity: backTex)
        let feedback = editInputs?.feedback
        feedback?.ensure(device: drawableTexture.device, size: capacitySize, pixelFormat: drawableTexture.pixelFormat)
        let feedbackWrite = feedback?.write
        let prevFrame = feedbackWrite == nil ? nil : (feedback!.primed ? feedback!.read : backTex)
        if encodeSurfaceCustomShaderChain(
            cmd: cmd,
            pipelines: customShaderPipelines,
            input: backTex,
            output: feedbackWrite ?? drawableTexture,
            pong: customShaderPong,
            pongSize: capacitySize,
            viewportSize: pongSize,
            uvScale: uvScale,
            copyVertexBuffer: copyVB,
            sampler: bilinSamp,
            uniforms: scaledWindowSize(makeUniforms(), by: uvScale),
            prevFrame: prevFrame,
            cellAge: editInputs?.cellAge,
            cellText: editInputs?.cellText,
            rowOffset: editInputs?.rowOffset,
            belowFloats: belowFloats
        ) {
            guard let feedbackWrite else { return .customShaderChain }
            // Rotate only once the slot reached the drawable: a failed copy
            // falls back to the plain copy below and must not consume it.
            if let copyPipe = copyPipeline, let samp = sampler,
               encodeSurfaceDrawableCopy(
                   cmd: cmd, input: feedbackWrite, output: drawableTexture,
                   pipeline: copyPipe, copyVertexBuffer: copyVB, sampler: samp,
                   uvScale: uvScale,
                   prepare: { _ in }
               )
            {
                feedback!.rotate()
                return .customShaderChain
            }
        }
    }
    guard let copyPipe = copyPipeline,
          let copyVB = copyVertexBuffer,
          let samp = sampler else { return .notEncoded }
    let copied = encodeSurfaceDrawableCopy(
        cmd: cmd,
        input: backTex,
        output: drawableTexture,
        pipeline: copyPipe,
        copyVertexBuffer: copyVB,
        sampler: samp,
        uvScale: surfaceUVScale(logicalSize: pongSize, capacity: backTex),
        prepare: prepareCopy
    )
    return copied ? .plainCopy : .notEncoded
}

/// The preamble derives fragCoord as `iWindowOffset + vUV * iWindowSize` and
/// samples at `local_px / iWindowSize`. With vUV scaled into the textures'
/// defined region, iWindowSize must be their allocated extent for fragCoord to
/// stay in logical pixels and the samples to land on it.
private func scaledWindowSize(_ uniforms: zonvie_shader_uniforms, by uvScale: SIMD2<Float>) -> zonvie_shader_uniforms {
    var u = uniforms
    u.iWindowSize.0 /= uvScale.x
    u.iWindowSize.1 /= uvScale.y
    return u
}

/// The bloom pass, taking its resources from where they live rather than from
/// seven `let`s the caller unpacks by hand.
///
/// Five pipelines, the copy vertex buffer and the bilinear sampler are on
/// SharedRenderResources; the textures, viewport and layer transform belong to
/// the surface. Both surfaces wrote out the same seven-binding `if let` ladder
/// and the same fifteen-argument call, differing only in where they read the
/// intensity and radius from.
///
/// Returns false only when the pass was wanted and could not be encoded — a
/// missing resource, or textures that would not allocate — which both callers
/// treat as a frame to abandon. Glow being off is `true`: nothing to encode is
/// not a failure.
func encodeSurfaceBloom(
    enabled: Bool,
    shared: SharedRenderResources,
    cmd: MTLCommandBuffer,
    backTex: MTLTexture,
    pixelFormat: MTLPixelFormat,
    viewportMetrics: SurfaceViewportMetrics,
    drawableSize: CGSize,
    /// A decorated surface's viewport does not start at the drawable's origin.
    viewportOrigin: CGPoint = .zero,
    glowTextures: SurfaceGlowTextures,
    intensity: Float,
    radiusScale: Float,
    /// See encodeSurfaceBloomPasses.
    compositeIntoBackTex: Bool = true,
    /// The extract pass's own pipeline is handed back, because the vertices a
    /// surface extracts are drawn with it and both callers need it inside.
    encodeExtractVertices: (MTLRenderCommandEncoder, MTLRenderPipelineState) -> Void
) -> Bool {
    guard enabled else { return true }
    guard let extractPipe = shared.glowExtractPipeline,
          let downPipe = shared.kawaseDownPipeline,
          let upPipe = shared.kawaseUpPipeline,
          let compositePipe = shared.glowCompositePipeline,
          let copyVB = shared.copyVertexBuffer,
          let bilinSamp = shared.bilinearSampler else { return false }
    // Planned over the back buffer's allocated extent rather than the
    // drawable, so the glow textures follow its capacity and the composite's
    // full-target quad lines up with it (surfaceTextureCapacity).
    let key = (widthPx: backTex.width, heightPx: backTex.height, radiusScale: radiusScale)
    let chain: SurfaceGlowChain
    if let cached = glowTextures.chain, glowTextures.chainKey == key {
        chain = cached
    } else {
        chain = surfaceGlowChain(surfaceWidthPx: key.widthPx, surfaceHeightPx: key.heightPx, radiusScale: radiusScale)
        glowTextures.chain = chain
        glowTextures.chainKey = key
    }
    guard glowTextures.ensure(device: shared.device, chain: chain, pixelFormat: pixelFormat),
          glowTextures.ensureIntensityBuffer(device: shared.device) else { return false }
    return encodeSurfaceBloomPasses(
        cmd: cmd,
        backTex: backTex,
        viewportSize: CGSize(
            width: viewportMetrics.viewportWidth,
            height: viewportMetrics.viewportHeight
        ),
        drawableSize: drawableSize,
        viewportOrigin: viewportOrigin,
        layerTransform: viewportMetrics.layerTransform,
        glowTextures: glowTextures,
        extractPipeline: extractPipe,
        kawaseDownPipeline: downPipe,
        kawaseUpPipeline: upPipe,
        compositePipeline: compositePipe,
        copyVertexBuffer: copyVB,
        bilinearSampler: bilinSamp,
        intensity: intensity,
        chain: chain,
        radiusScale: radiusScale,
        compositeIntoBackTex: compositeIntoBackTex,
        encodeExtractVertices: { enc in encodeExtractVertices(enc, extractPipe) }
    )
}

/// Stage a row scroll on the WRITE set, merging it into one already staged for
/// the same region.
///
/// Staging on the write set rather than straight onto a per-grid accumulator is
/// what stops a draw() interleaving before commitFlush from consuming a delta
/// whose vertices are not committed yet — and, if the bracket is then
/// cancelled, from keeping that mis-shifted frame permanently.
///
/// When the region changes inside one bracket the older shift can no longer be
/// represented, but its row slots were already remapped, so the rows it covered
/// are handed to `dirtySupersededRows` to redraw post-remap. Each caller keeps
/// its own guard on when staging is allowed at all.
///
/// The merge itself is the core's (`src/core/row_scroll.zig` `mergeStaged`),
/// beside the blit plan it feeds. Three implementations of this rule were
/// found and they did not agree — see that function's comment. Nothing is left
/// here to drift: this reads the answer and writes it down.
///
/// Lives here rather than in MetalTypes.swift because that file is compiled
/// standalone by the Swift test steps and cannot see the core's header.
func stageSurfaceRowScroll(
    on set: SurfaceBufferSet,
    rowStart: Int,
    rowEnd: Int,
    colStart: Int,
    colEnd: Int,
    rowsDelta: Int,
    totalRows: Int,
    totalCols: Int,
    dirtySupersededRows: (_ rowStart: Int, _ rowEnd: Int) -> Void
) {
    var incoming = zonvie_row_scroll(
        row_start: Int32(clamping: rowStart),
        row_end: Int32(clamping: rowEnd),
        col_start: Int32(clamping: colStart),
        col_end: Int32(clamping: colEnd),
        rows_delta: Int32(clamping: rowsDelta),
        total_rows: Int32(clamping: totalRows),
        total_cols: Int32(clamping: totalCols)
    )
    var out = zonvie_row_scroll_merge()
    let answered: Bool
    if let staged = set.pendingScroll {
        var existing = zonvie_row_scroll(
            row_start: Int32(clamping: staged.rowStart),
            row_end: Int32(clamping: staged.rowEnd),
            col_start: Int32(clamping: staged.colStart),
            col_end: Int32(clamping: staged.colEnd),
            rows_delta: Int32(clamping: staged.rowsDelta),
            total_rows: Int32(clamping: staged.totalRows),
            total_cols: Int32(clamping: staged.totalCols)
        )
        answered = zonvie_core_row_scroll_merge(&existing, &incoming, &out)
    } else {
        answered = zonvie_core_row_scroll_merge(nil, &incoming, &out)
    }
    // The core refuses only a null argument, which cannot happen here.
    guard answered else { return }

    if out.has_superseded != 0 {
        dirtySupersededRows(Int(out.superseded.row_start), Int(out.superseded.row_end))
    }
    set.pendingScroll = SurfaceRowScroll(
        rowStart: Int(out.staged.row_start),
        rowEnd: Int(out.staged.row_end),
        colStart: Int(out.staged.col_start),
        colEnd: Int(out.staged.col_end),
        rowsDelta: Int(out.staged.rows_delta),
        totalRows: Int(out.staged.total_rows),
        totalCols: Int(out.staged.total_cols)
    )
}

/// Begin one smooth-scroll retention step for a layer, capture the rows it
/// pushes past the edge, and seed the sub-row ease.
///
/// The rule, not the capture: `bracketStagedGrids` is what stops one grid being
/// stepped twice inside a bracket, and `abs(rowsDelta) == 1` is what limits the
/// seed to a step small enough to ease. Both surfaces carried both conditions,
/// and scroll retention is where this project's scroll defects have repeatedly
/// come from — so the two conditions live together, once.
///
/// `cellHeightPx` is the height the rows are captured at. `lock` is the
/// calling surface's own. `viewMoved` is the core's report for this shift
/// (`ZonvieCore.gridViewMovedInFlush`).
///
/// Returns true when a step was staged or was already staged for this grid in
/// this bracket, which is what the seed below is gated on.
@discardableResult
func captureSurfaceLayerScrollStep(
    gridId: Int64,
    sets: [SurfaceBufferSet],
    flushSourceSetIndex: Int,
    rowStart: Int,
    rowEnd: Int,
    rowsDelta: Int,
    viewMoved: Bool,
    retention: ScrollRetention,
    lock: NSLock,
    bracketStagedGrids: inout Set<Int64>,
    stagedSmoothScrollSeeds: inout [(gridId: Int64, rowsDelta: Int)],
    cellHeightPx: Float
) -> Bool {
    lock.lock()
    var stepped = bracketStagedGrids.contains(gridId)
    lock.unlock()

    let cs = sets[flushSourceSetIndex]
    if !stepped, cs.rowState.usingRowBuffers,
       let plan = ScrollRetention.plan(
           rowStart: rowStart,
           rowEnd: rowEnd,
           rowsDelta: rowsDelta,
           depth: retention.depthRows
       )
    {
        retention.beginStep(gridId: gridId, rowsDelta: rowsDelta, pivotTargetRow: plan.pivotTargetRow)
        // Claim the step so the row-shift capture stands down for this grid.
        lock.lock()
        bracketStagedGrids.insert(gridId)
        lock.unlock()
        for i in 0..<plan.count {
            let row = ScrollRetention.planRow(plan, i, rowsDelta: rowsDelta)
            captureSurfaceRetainedRow(
                from: cs, gridId: gridId, readRow: row, targetRow: row - rowsDelta,
                cellHeightPx: cellHeightPx, retention: retention,
                scrollableMask: ZONVIE_DECO_SCROLLABLE)
        }
        stepped = true
    }

    if stepped {
        stageSurfaceEaseSeed(gridId: gridId, rowsDelta: rowsDelta, viewMoved: viewMoved,
                             mousescrollVer: retention.mousescrollVer, lock: lock,
                             stagedSmoothScrollSeeds: &stagedSmoothScrollSeeds)
    }
    return stepped
}

/// Stage the sub-row ease seed for a retention step that was taken. A step of
/// up to one wheel event's worth of rows ('mousescroll' ver) is eased; a
/// larger one (page motion) lands whole, and so does one the view did not
/// make (`viewMoved` false: a line deleted or opened) — the core's rule,
/// shared with Windows. Every surface that seeds goes through here.
func stageSurfaceEaseSeed(
    gridId: Int64,
    rowsDelta: Int,
    viewMoved: Bool,
    mousescrollVer: Int,
    lock: NSLock,
    stagedSmoothScrollSeeds: inout [(gridId: Int64, rowsDelta: Int)]
) {
    guard ZonvieConfig.shared.scroll.animation,
          zonvie_scroll_ease_admits(viewMoved, Int32(clamping: rowsDelta), Int32(clamping: mousescrollVer),
                                    ZonvieConfig.shared.scroll.largeJump) else { return }
    lock.lock()
    stagedSmoothScrollSeeds.append((gridId: gridId, rowsDelta: rowsDelta))
    lock.unlock()
    // `continuous_j_scroll_matches_jump` counts these to tell an eased scroll
    // from one that jumped, so the marker is part of the contract. An external
    // root used to seed through its own copy without it.
    if ZonvieCore.appLogEnabled {
        ZonvieCore.appLog("[smooth_scroll_seed] gridId=\(gridId) rowsDelta=\(rowsDelta)")
    }
}

/// What a flush's commit hands every surface for the sideways ease
/// (zonvie_hscroll_ease). Built once per flush on the core thread.
struct SurfaceHScrollCommitInputs {
    /// Asked for a grid's shift and its vertical ease. Unowned: the value
    /// lives for one on_flush_end call, which the core itself is running.
    unowned let core: ZonvieCore
    /// The monotonic clock the frames tick the ease on.
    let nowNs: Int64
    let mousescrollHor: Int32
    let animationEnabled: Bool
    let largeJump: UInt8

    /// The shift the flush being committed carries for a grid: core thread,
    /// inside the flush only.
    func shift(_ gridId: Int64) -> zonvie_hscroll_shift? {
        core.gridHorizontalShiftInFlush(gridId)
    }

    func verticalEaseMoving(_ gridId: Int64) -> Bool {
        core.scrollModel.isSmoothScrollActive(gridId: gridId)
    }
}

/// The sideways eases of the grids one surface draws: per grid, the core's
/// ease and the frames it asked to keep.
///
/// `stageShifts` runs on the core thread before the surface takes its lock;
/// every other call is made under that lock, which is what lets a frame read
/// an ease and the rows it belongs to as one state.
final class SurfaceHScrollEases {
    private final class Entry {
        var ease = zonvie_hscroll_ease()
        let kept = HScrollKeptFrames()
        var cellHeightPx = 0
    }

    /// One easing grid as a frame draws it.
    struct Draw {
        let gridId: Int64
        let passes: HScrollPasses
        let region: HScrollRegion
        /// The cell the ease was seeded in. A grid drawn in another cell
        /// since is drawn at rest.
        let cellWidthPx: Int
        let cellHeightPx: Int
        let kept: HScrollKeptFrame?
    }

    private struct StagedShift {
        let gridId: Int64
        var shift: zonvie_hscroll_shift
        let verticalEaseMoving: Bool
    }

    private var entries: [Int64: Entry] = [:]
    /// Core thread only.
    private var staged: [StagedShift] = []

    private static func moving(_ ease: zonvie_hscroll_ease) -> Bool {
        ease.spring.offset_px != 0 || ease.spring.velocity_px_s != 0
    }

    private static func reset(_ entry: Entry) {
        entry.ease = zonvie_hscroll_ease()
        entry.kept.releaseAll()
    }

    /// Read the shifts the flush being committed carries for `gridIds`.
    /// Outside the surface's lock: the vertical ease is asked under a lock of
    /// its own.
    func stageShifts<Grids: Sequence>(_ inputs: SurfaceHScrollCommitInputs, gridIds: Grids) where Grids.Element == Int64 {
        staged.removeAll(keepingCapacity: true)
        guard inputs.animationEnabled, GridSurfaceRenderer.smoothScrollEnabled else { return }
        for gridId in gridIds {
            guard let shift = inputs.shift(gridId) else { continue }
            staged.append(StagedShift(
                gridId: gridId, shift: shift, verticalEaseMoving: inputs.verticalEaseMoving(gridId)))
        }
    }

    /// Apply a commit that published rows, before a frame can draw them:
    /// void the eases a vertical move or a resize invalidated, seed the
    /// staged shifts, and keep the outgoing rows the core asks for.
    /// `sourceSetIndex` names the sets the flush replaced, `writeSetIndex`
    /// the ones it wrote. `rowsShifted` is whether the flush moved a grid's
    /// rows vertically; `cellPx` is the cell the flush drew a grid in.
    func commit(
        _ inputs: SurfaceHScrollCommitInputs,
        gridBuffers: GridBufferRegistry,
        sourceSetIndex: Int,
        writeSetIndex: Int,
        rowsShifted: (Int64) -> Bool,
        cellPx: (Int64) -> (width: Int, height: Int),
        device: MTLDevice,
        surfaceId: Int64
    ) {
        func sets(_ gridId: Int64) -> (source: SurfaceBufferSet, written: SurfaceBufferSet)? {
            guard let all = gridBuffers.existingSets(for: gridId),
                  sourceSetIndex >= 0, sourceSetIndex < all.count,
                  writeSetIndex >= 0, writeSetIndex < all.count else { return nil }
            return (all[sourceSetIndex], all[writeSetIndex])
        }
        func invalidated(_ gridId: Int64, _ s: (source: SurfaceBufferSet, written: SurfaceBufferSet)) -> (rowsShifted: Bool, sizeChanged: Bool) {
            (rowsShifted(gridId) || s.written.pendingScroll != nil,
             s.source.knownTotalRows != s.written.knownTotalRows
                || s.source.knownTotalCols != s.written.knownTotalCols)
        }
        // An ease at rest holds no offset and no kept frame to void.
        for (gridId, entry) in entries where Self.moving(entry.ease) {
            guard let s = sets(gridId) else {
                Self.reset(entry)
                continue
            }
            let why = invalidated(gridId, s)
            if hscrollCommitAction(
                rowsShifted: why.rowsShifted, sizeChanged: why.sizeChanged, hasShift: false,
                animationEnabled: inputs.animationEnabled, verticalEaseMoving: false) == .reset {
                Self.reset(entry)
            }
        }
        for item in staged {
            guard let s = sets(item.gridId) else { continue }
            let why = invalidated(item.gridId, s)
            switch hscrollCommitAction(
                rowsShifted: why.rowsShifted, sizeChanged: why.sizeChanged, hasShift: true,
                animationEnabled: inputs.animationEnabled, verticalEaseMoving: item.verticalEaseMoving) {
            case .leave:
                break
            case .reset:
                if let entry = entries[item.gridId] { Self.reset(entry) }
            case .seed:
                let cell = cellPx(item.gridId)
                guard cell.width > 0, cell.height > 0 else { continue }
                let entry: Entry
                if let existing = entries[item.gridId] {
                    entry = existing
                } else {
                    entry = Entry()
                    entries[item.gridId] = entry
                }
                var shift = item.shift
                let slot = Int(zonvie_hscroll_ease_seed(
                    &entry.ease, inputs.nowNs, &shift, Int32(clamping: cell.width),
                    inputs.mousescrollHor, inputs.largeJump))
                entry.cellHeightPx = cell.height
                let captureStart = ZonvieCore.appLogEnabled && slot >= 0 ? CFAbsoluteTimeGetCurrent() : 0
                if slot >= 0 {
                    let first = Int(shift.region.row)
                    let end = min(first + Int(shift.region.rows), s.source.rowLogicalToSlot.count)
                    let frame = entry.kept.take(slot: slot)
                    if end <= first || !frame.capture(
                        from: s.source, rows: first..<end, cellHeightPx: Float(cell.height), device: device) {
                        entry.kept.release(slot: slot)
                    }
                }
                // hscroll_keys_ease reads the sign of offsetPx against the
                // sign of colsDelta, so the line is part of its contract.
                if ZonvieCore.appLogEnabled {
                    // What keeping the outgoing rows cost this commit, under the surface's lock.
                    let captureUs = slot >= 0 ? (CFAbsoluteTimeGetCurrent() - captureStart) * 1_000_000 : 0
                    ZonvieCore.appLog("[hscroll_seed] surface=\(surfaceId) grid=\(item.gridId) colsDelta=\(shift.cols_delta) slot=\(slot) offsetPx=\(String(format: "%.1f", entry.ease.spring.offset_px)) cellW=\(cell.width) captureUs=\(String(format: "%.1f", captureUs))")
                }
            }
        }
        staged.removeAll(keepingCapacity: true)
    }

    /// Advance every ease to `nowNs` and refill `draws` with the grids still
    /// moving. Returns whether any is, which is how long frames must keep
    /// coming. An ease this brings to rest releases its kept frames and is
    /// left out, so the frame draws its grid at offset zero.
    func tick(nowNs: Int64, into draws: inout [Draw], surfaceId: Int64) -> Bool {
        draws.removeAll(keepingCapacity: true)
        for (gridId, entry) in entries where Self.moving(entry.ease) {
            zonvie_hscroll_ease_tick(&entry.ease, nowNs)
            guard Self.moving(entry.ease) else {
                entry.kept.releaseAll()
                if ZonvieCore.appLogEnabled {
                    ZonvieCore.appLog("[hscroll_rest] surface=\(surfaceId) grid=\(gridId)")
                }
                continue
            }
            var p = zonvie_hscroll_passes()
            zonvie_hscroll_ease_passes(&entry.ease, &p)
            let r = entry.ease.region
            draws.append(Draw(
                gridId: gridId,
                passes: HScrollPasses(
                    newDxPx: Int(p.new_dx_px), newClipX0Px: Int(p.new_clip_x0_px), newClipX1Px: Int(p.new_clip_x1_px),
                    oldSlot: Int(p.old_slot), oldDxPx: Int(p.old_dx_px),
                    oldClipX0Px: Int(p.old_clip_x0_px), oldClipX1Px: Int(p.old_clip_x1_px)),
                region: HScrollRegion(row: Int(r.row), rows: Int(r.rows), col: Int(r.col), cols: Int(r.cols)),
                cellWidthPx: Int(entry.ease.cell_w_px),
                cellHeightPx: entry.cellHeightPx,
                kept: entry.kept.frame(slot: Int(p.old_slot))))
        }
        return !draws.isEmpty
    }

    /// Forget a grid the surface no longer draws.
    func remove(gridId: Int64) {
        entries.removeValue(forKey: gridId)
    }
}

/// How a frame draws `gridId`, when its text area is easing sideways and
/// the grid is still `rowCount` rows of the cell the ease was seeded in;
/// nil draws it as always.
func surfaceHScrollPlan(
    _ draws: [SurfaceHScrollEases.Draw],
    gridId: Int64,
    rowCount: Int,
    cellWidthPx: Int,
    cellHeightPx: Int,
    widthPx: Int,
    heightPx: Int
) -> (plan: HScrollDrawPlan, kept: HScrollKeptFrame?)? {
    guard let draw = draws.first(where: { $0.gridId == gridId }),
          draw.cellWidthPx == cellWidthPx, draw.cellHeightPx == cellHeightPx,
          let plan = HScrollDrawPlan.make(
              passes: draw.passes, region: draw.region, rowCount: rowCount,
              cellHeightPx: cellHeightPx, widthPx: widthPx, heightPx: heightPx)
    else { return nil }
    return (plan, draw.kept)
}

/// A cursor's place in its grid: the centre of its vertices' bounds, in the
/// grid's pixels. nil without vertices.
func surfaceCursorCentrePx(_ buffer: MTLBuffer, count: Int) -> (xPx: Float, yPx: Float)? {
    guard count > 0, buffer.length >= count * MemoryLayout<Vertex>.stride else { return nil }
    let v = buffer.contents().bindMemory(to: Vertex.self, capacity: count)
    var lo = v[0].position
    var hi = v[0].position
    for i in 1..<count {
        lo = simd_min(lo, v[i].position)
        hi = simd_max(hi, v[i].position)
    }
    return ((lo.x + hi.x) / 2, (lo.y + hi.y) / 2)
}

/// Where a cursor on a grid easing sideways is drawn: moved with the text
/// and clipped to it, when its cell is in the text area. `plan` is the
/// grid's plan this frame and (`gridOriginXPx`, `gridOriginYPx`) the grid's
/// top-left on the cursor's render target, `targetWidth` by `targetHeight`.
/// nil draws the cursor where its vertices put it.
func surfaceHScrollCursor(
    plan: HScrollDrawPlan,
    cursor: MTLBuffer,
    count: Int,
    gridOriginXPx: Int,
    gridOriginYPx: Int,
    targetWidth: Int,
    targetHeight: Int
) -> (dxPx: Float, scissor: MTLScissorRect)? {
    guard let centre = surfaceCursorCentrePx(cursor, count: count),
          plan.carriesCursor(xPx: centre.xPx, yPx: centre.yPx),
          targetWidth > 0, targetHeight > 0,
          let scissor = hscrollScissor(
              plan.newClip, originXPx: gridOriginXPx, originYPx: gridOriginYPx,
              within: MTLScissorRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
    else { return nil }
    return (Float(plan.newDxPx), scissor)
}

/// Begin one retention step for a grid_scroll the row-shift fast path does not
/// see, and capture the rows it pushes out of `bounds` — the grid's scrollable
/// span, margins excluded. A bordered float or a vertical split scrolls less
/// than its full width, so the core repaints it instead of shifting it, and
/// this is the only capture it gets.
///
/// The main renderer runs it from the grid_scroll callback; an external
/// surface runs it when its bracket opens, for every grid it draws, root or
/// hosted layer. Claiming the grid in `bracketStagedGrids` is what makes the
/// fast path stand down if it does fire for the same step. No ease seed: the
/// gesture that drives these scrolls holds its own compensation.
///
/// `sourceShift` is how far the source set lags the content this step
/// describes (see the main renderer's replay). `cellHeightPx` is the height
/// the rows are captured at.
///
/// Returns false when nothing could be planned.
@discardableResult
func captureSurfaceGridScrollStep(
    gridId: Int64,
    cs: SurfaceBufferSet,
    bounds: (top: Int, bottomEx: Int),
    rowsDelta: Int,
    sourceShift: Int,
    retention: ScrollRetention,
    lock: NSLock,
    bracketStagedGrids: inout Set<Int64>,
    cellHeightPx: Float
) -> Bool {
    guard cs.rowState.usingRowBuffers else { return false }
    // Clamped to the rows the grid actually has: spans are armed per gesture
    // and never disarmed, so a grid that has shrunk since would plan rows past
    // its end, open the band empty, and let `beginStep` prune the previous
    // step's good rows against a pivot derived from the stale span. `counts`
    // never shrinks (a shrink only zeroes its tail), so the set's own row
    // count is the bound that follows a shrink.
    guard let plan = ScrollRetention.plan(
        rowStart: bounds.top,
        rowEnd: min(bounds.bottomEx, cs.rowState.counts.count, cs.knownTotalRows),
        rowsDelta: rowsDelta,
        depth: retention.depthRows
    ) else { return false }
    retention.beginStep(gridId: gridId, rowsDelta: rowsDelta, pivotTargetRow: plan.pivotTargetRow)
    lock.lock()
    bracketStagedGrids.insert(gridId)
    lock.unlock()
    for i in 0..<plan.count {
        let row = ScrollRetention.planRow(plan, i, rowsDelta: rowsDelta)
        captureSurfaceRetainedRow(
            from: cs, gridId: gridId, readRow: row + sourceShift, targetRow: row - rowsDelta,
            cellHeightPx: cellHeightPx, retention: retention,
            scrollableMask: ZONVIE_DECO_SCROLLABLE)
    }
    return true
}

/// Force the window's shadow to be recalculated after a surface's first
/// present when blur is enabled. Transparent windows (isOpaque=false,
/// backgroundColor=.clear) need this to show a shadow once the first frame is
/// rendered. Every surface owes it; only the main one used to do it.
func recalculateSurfaceShadowAfterFirstPresent(_ view: NSView?) {
    guard ZonvieConfig.shared.blurEnabled else { return }
    // Delay so the window is fully rendered first.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak view] in
        guard let window = view?.window else {
            ZonvieCore.appLog("[Shadow] window is nil, skipping shadow recalculation")
            return
        }
        ZonvieCore.appLog("[Shadow] Recalculating shadow for window \(window.windowNumber)")
        window.display()
        window.hasShadow = false
        window.hasShadow = true
        window.invalidateShadow()
    }
}

func encodeSurfaceCustomShaderChain(
    cmd: MTLCommandBuffer,
    pipelines: [CustomShaderPipeline],
    input: MTLTexture,
    output: MTLTexture,
    pong: SurfacePingPongTextures,
    pongSize: CGSize,
    /// The logical region every pass renders and samples (surfaceUVScale).
    viewportSize: CGSize,
    uvScale: SIMD2<Float>,
    copyVertexBuffer: MTLBuffer,
    sampler: MTLSamplerState,
    uniforms: zonvie_shader_uniforms,
    prevFrame: MTLTexture? = nil,
    cellAge: MTLTexture? = nil,
    cellText: MTLTexture? = nil,
    rowOffset: MTLTexture? = nil,
    belowFloats: MTLTexture? = nil
) -> Bool {
    guard !pipelines.isEmpty else { return false }
    if pipelines.count > 1 {
        pong.ensure(device: output.device, size: pongSize, pixelFormat: output.pixelFormat)
        guard pong.ready else { return false }
    }
    for (i, pipeline) in pipelines.enumerated() {
        let isLast = (i == pipelines.count - 1)
        let inputTex: MTLTexture = (i == 0) ? input : pong[(i - 1) % 2]!
        let outputTex: MTLTexture = isLast ? output : pong[i % 2]!
        if !pipeline.encode(
            cmd: cmd,
            input: inputTex,
            output: outputTex,
            viewportSize: viewportSize,
            uvScale: uvScale,
            copyVertexBuffer: copyVertexBuffer,
            sampler: sampler,
            uniforms: uniforms,
            prevFrame: prevFrame,
            cellAge: cellAge,
            cellText: cellText,
            rowOffset: rowOffset,
            belowFloats: belowFloats
        ) {
            return false
        }
    }
    return true
}

/// The root grid's row pass, one arm per SurfaceRowPassPlan. Both surfaces
/// decide WHICH rows with the plan and HOW with `useTwoPass`; this is the one
/// place that turns the two into draws.
///
/// Under .load a dirty row that does not repaint every pixel it owns keeps
/// the previous frame's, and the core drops the root's default-background
/// runs while the surface has layers (flush.zig `skip_default_bg`): an empty
/// row is skipped entirely, and a row that still carries a glyph emits no
/// background quad under it and creeps toward opaque. So the two-pass
/// dirty-row arms band every dirty row with backgroundPipeline first; the
/// row's own background quads then overwrite the band where it has any.
func encodeSurfaceRootRowPass(
    encoder enc: MTLRenderCommandEncoder,
    plan: SurfaceRowPassPlan,
    useTwoPass: Bool,
    dirtyRows: [Int],
    rowCount: Int,
    smoothRows: Range<Int>,
    resolveRow: (Int) -> (vc: Int, vb: MTLBuffer, translationY: Float)?,
    resolveSmoothRow: (Int) -> (vc: Int, vb: MTLBuffer, translationY: Float)?,
    geometry: SurfaceRowGeometry,
    scrollClearBand: (clearTopPx: Int, clearBottomPx: Int)?,
    pipeline: MTLRenderPipelineState,
    shared: SharedRenderResources,
    bgRGB: UInt32,
    gridId: Int64,
    /// The frame's damage bands, when the surface draws its dirty rows by
    /// band (SurfaceDamageBands); empty for one scissor per row.
    damageBands: [zonvie_damage_band] = []
) {
    /// The dirty rows one band at a time, under the band's clip: the
    /// background bands are cut to it, so a row it reaches only through its
    /// extra row clears nothing outside the band.
    func drawDirtyRowsByBand(twoPass: Bool) {
        let cellHeightPx = geometry.cellHeightPx
        for band in damageBands {
            guard let rows = SurfaceDamageBands.rows(
                in: band, originYPx: 0, rowCount: rowCount, rowHeightPx: cellHeightPx
            ) else { continue }
            guard let sr = clampScissor(
                x: 0, y: Int(band.top_px), width: geometry.drawableWidthPx,
                height: Int(band.bottom_px - band.top_px),
                targetWidth: geometry.renderTargetWidthPx, targetHeight: geometry.renderTargetHeightPx
            ) else { continue }
            enc.setScissorRect(sr)
            encodeSurfaceDirtyRowBands(
                encoder: enc,
                rows: rows,
                pipeline: twoPass ? (shared.backgroundPipeline ?? pipeline) : pipeline,
                cellHeightPx: cellHeightPx,
                widthPx: geometry.bandWidthPx,
                heightPx: geometry.bandHeightPx,
                bgRGB: bgRGB,
                gridId: gridId
            )
            _ = encodeSurfaceRowDraws(
                encoder: enc,
                rows: rows,
                resolve: resolveRow,
                pipeline: pipeline,
                backgroundPipeline: twoPass ? shared.backgroundPipeline : nil,
                glyphPipeline: twoPass ? shared.glyphPipeline : nil,
                useTwoPass: twoPass,
                unifiedBlurPipeline: twoPass ? shared.unifiedBlurPipeline : nil
            )
        }
    }
    func drawScissoredDirtyRows() {
        if !damageBands.isEmpty {
            drawDirtyRowsByBand(twoPass: false)
            return
        }
        encodeSurfaceScissoredDirtyRows(
            encoder: enc,
            rows: dirtyRows,
            pipeline: pipeline,
            resolve: resolveRow,
            geometry: geometry,
            bgRGB: bgRGB,
            gridId: gridId
        )
    }
    func drawScissoredDirtyRowsTwoPass() {
        if !damageBands.isEmpty {
            drawDirtyRowsByBand(twoPass: true)
            return
        }
        if let backgroundPipeline = shared.backgroundPipeline {
            encodeSurfaceDirtyRowBands(
                encoder: enc,
                rows: dirtyRows,
                pipeline: backgroundPipeline,
                cellHeightPx: geometry.cellHeightPx,
                widthPx: geometry.bandWidthPx,
                heightPx: geometry.bandHeightPx,
                bgRGB: bgRGB,
                gridId: gridId
            )
        }
        _ = encodeSurfaceRowDraws(
            encoder: enc,
            rows: dirtyRows,
            resolve: resolveRow,
            scissor: { row in
                makeRowScissorRect(
                    row: row,
                    cellHeight_px: geometry.cellHeightPx,
                    drawableWidth_px: geometry.drawableWidthPx,
                    renderTargetWidth_px: geometry.renderTargetWidthPx,
                    renderTargetHeight_px: geometry.renderTargetHeightPx
                )
            },
            pipeline: pipeline,
            backgroundPipeline: shared.backgroundPipeline,
            glyphPipeline: shared.glyphPipeline,
            useTwoPass: true,
            unifiedBlurPipeline: shared.unifiedBlurPipeline
        )
    }
    func drawClearBand() {
        guard let scrollClearBand else { return }
        drawSurfaceBackgroundClearBand(
            enc,
            clearBand: scrollClearBand,
            xRangePx: (leftPx: 0, rightPx: geometry.bandWidthPx),
            drawableHeight: geometry.bandHeightPx,
            bgRGB: bgRGB,
            gridId: gridId
        )
    }

    switch plan {
    case .dirtyRowsAfterScrollBlit where useTwoPass:
        // The back texture is loaded after the pixel shift, so all clears
        // must overwrite it. The regular blur pipeline uses alpha blending
        // and would leave stale glyph pixels behind.
        enc.setRenderPipelineState(shared.backgroundPipeline!)
        drawClearBand()
        // The dirty rows themselves, banded then redrawn: rows without
        // vertices need the overwrite this pass's .load would otherwise
        // skip, including dirty rows outside the vacated scroll band.
        drawScissoredDirtyRowsTwoPass()
    case .dirtyRowsAfterScrollBlit:
        drawClearBand()
        drawScissoredDirtyRows()
    case .dirtyRowsOnly where useTwoPass:
        // Only when the pass actually preserved the clean rows.
        drawScissoredDirtyRowsTwoPass()
    case .dirtyRowsOnly:
        // Scissor per dirty row (prevents a giant scissor from accumulated
        // unions). Only when the pass preserved the clean rows: a cleared
        // pass would leave every row this frame does not draw blank.
        drawScissoredDirtyRows()
    case .allRowsWithRetained where useTwoPass:
        // 2-pass full redraw, including the rows retained across a scroll
        // step: backgrounds first, then glyphs, so semi-transparent
        // backgrounds cannot ghost.
        _ = encodeSurfaceRowDraws(
            encoder: enc,
            rows: smoothRows,
            resolve: resolveSmoothRow,
            pipeline: pipeline,
            backgroundPipeline: shared.backgroundPipeline,
            glyphPipeline: shared.glyphPipeline,
            useTwoPass: true,
            unifiedBlurPipeline: shared.unifiedBlurPipeline
        )
    case .allRowsWithRetained:
        // Smooth scroll without blur: draw all rows without scissor.
        _ = encodeSurfaceRowDraws(
            encoder: enc,
            rows: smoothRows,
            resolve: resolveSmoothRow,
            pipeline: pipeline,
            backgroundPipeline: nil,
            glyphPipeline: nil,
            useTwoPass: false
        )
    case .allRows:
        // Full redraw fallback (first frame, cleared pass).
        _ = encodeSurfaceRowDraws(
            encoder: enc,
            rows: 0..<rowCount,
            resolve: resolveRow,
            pipeline: pipeline,
            backgroundPipeline: nil,
            glyphPipeline: nil,
            useTwoPass: false
        )
    }
}

/// Per-pass GPU measurement for one surface: stage-boundary timestamps on
/// attachment slot 0 and fragment-invocation counters on slot 1.
///
/// One sample buffer of each kind is reused across frames; safe because
/// inflightSemaphore bounds in-flight frames to 1, so the previous frame's
/// completion handler resolves the buffers before the next draw assigns slots.
/// The two kinds gate independently: a device that exposes `timestamp` but not
/// `statistic` still reports pass timings.
struct GpuPassSampler {
    struct Slot { let label: String; let startIdx: Int; let endIdx: Int }
    /// Full 4-stage sampling for one pass (vertex start/end + fragment
    /// start/end). Used to investigate why the copy pass measures ~2.9ms even
    /// though it's a single 6-vert blit (~0.7ms theoretical bandwidth limit) —
    /// the fragment-only number doesn't show vertex stage cost or the gap
    /// waiting for the previous pass's tile store.
    struct FullSlot {
        let label: String
        let startVIdx: Int
        let endVIdx: Int
        let startFIdx: Int
        let endFIdx: Int
    }

    /// What one frame hands its completion handler. A value copy, so the
    /// renderer is free to reset the live slot arrays on the next draw.
    struct Frame {
        var timestampBuffer: MTLCounterSampleBuffer?
        var sampleCount: Int = 0
        var tickPeriodNs: Double = 1.0
        var slots: [Slot] = []
        var fullSlots: [FullSlot] = []
        var statsBuffer: MTLCounterSampleBuffer?
        var statsSlots: [Slot] = []
    }

    private var timestampBuffer: MTLCounterSampleBuffer?
    private var timestampsEnabled = false
    private var tickPeriodNs: Double = 1.0
    private var slots: [Slot] = []        // Render thread only; reset per draw
    private var fullSlots: [FullSlot] = []  // ditto, full-stage sampling
    private var nextIdx = 0               // shared sample-buffer cursor; reset per draw
    private var statsBuffer: MTLCounterSampleBuffer?
    private var statsEnabled = false
    private var statsSlots: [Slot] = []   // Render thread only; reset per draw

    private var didSetUp = false

    /// `setUp` once, the first time a frame is drawn with perf logging on.
    /// Nothing here is used with logging off, and the setup allocates two
    /// counter buffers and sleeps 2 ms to calibrate the GPU's clock: a
    /// renderer that never logs pays for none of it.
    mutating func setUpOnce(device: MTLDevice) {
        if didSetUp { return }
        didSetUp = true
        setUp(device: device)
    }

    /// Probe device support for stage-boundary counters and allocate the
    /// reusable sample buffers. On unsupported devices the gates stay false and
    /// the per-pass logs are silently skipped (gpu_execution still emits).
    private mutating func setUp(device: MTLDevice) {
        // Diagnostic dump of what the device actually exposes. M-series Macs
        // typically only show "timestamp" via runtime API; statistic and
        // stageutilization are restricted to Xcode GPU Capture on macOS.
        let exposedSets = (device.counterSets ?? []).map { $0.name }.joined(separator: ",")
        let supportsStage = device.supportsCounterSampling(.atStageBoundary)
        let supportsDraw = device.supportsCounterSampling(.atDrawBoundary)
        let supportsBlit = device.supportsCounterSampling(.atBlitBoundary)
        ZonvieCore.appLogPerf("[perf] gpu_counters: sets=[\(exposedSets)] stage=\(supportsStage) draw=\(supportsDraw) blit=\(supportsBlit)")

        guard supportsStage else {
            ZonvieCore.appLogPerf("[perf] gpu_passes: device does not support .atStageBoundary; skipping per-pass GPU timing")
            return
        }
        let timestampSet = device.counterSets?.first { cs in
            // MTLCommonCounterSet is a RawRepresentable wrapper around String;
            // MTLCounterSet.name returns a Swift String, so compare via rawValue.
            cs.name == MTLCommonCounterSet.timestamp.rawValue
        }
        guard let cs = timestampSet else {
            ZonvieCore.appLogPerf("[perf] gpu_passes: no timestamp counter set available; skipping per-pass GPU timing")
            return
        }
        let desc = MTLCounterSampleBufferDescriptor()
        desc.counterSet = cs
        desc.label = "ZonvieGpuPerfTimestamps"
        desc.storageMode = .shared
        // Capacity 16 = up to 8 passes per frame (start+end each). Today we attach
        // 3 (main, copy, cursor); headroom for future custom-shader chain entries.
        desc.sampleCount = 16
        do {
            timestampBuffer = try device.makeCounterSampleBuffer(descriptor: desc)
        } catch {
            ZonvieCore.appLogPerf("[perf] gpu_passes: makeCounterSampleBuffer failed: \(error)")
            return
        }
        // Calibrate GPU tick → ns. On Apple Silicon timestamps already arrive in
        // nanoseconds, but compute the ratio so other backends (Intel discrete
        // GPUs, future hw) report correctly. Newer SDKs expose this as a
        // tuple-returning method instead of inout pointers.
        let (cpu0, gpu0) = device.sampleTimestamps()
        Thread.sleep(forTimeInterval: 0.002)
        let (cpu1, gpu1) = device.sampleTimestamps()
        let cpuDelta = Double(cpu1 &- cpu0)
        let gpuDelta = Double(gpu1 &- gpu0)
        if cpuDelta > 0, gpuDelta > 0 {
            // sampleTimestamps' cpuTimestamp is in nanoseconds (mach_absolute_time
            // converted via timebase, per Apple docs); gpuTimestamp is in GPU ticks.
            tickPeriodNs = cpuDelta / gpuDelta
        }
        timestampsEnabled = true
        ZonvieCore.appLogPerf("[perf] gpu_passes: enabled (tick_period_ns=\(String(format: "%.4f", tickPeriodNs)))")

        // ── Statistic counter set: fragment invocations for overdraw measurement.
        let statisticSet = device.counterSets?.first { cs in
            cs.name == MTLCommonCounterSet.statistic.rawValue
        }
        guard let stCs = statisticSet else {
            ZonvieCore.appLogPerf("[perf] gpu_overdraw: no statistic counter set; skipping")
            return
        }
        let stDesc = MTLCounterSampleBufferDescriptor()
        stDesc.counterSet = stCs
        stDesc.label = "ZonvieGpuStatsBuffer"
        stDesc.storageMode = .shared
        stDesc.sampleCount = 16
        do {
            statsBuffer = try device.makeCounterSampleBuffer(descriptor: stDesc)
            statsEnabled = true
            ZonvieCore.appLogPerf("[perf] gpu_overdraw: enabled")
        } catch {
            ZonvieCore.appLogPerf("[perf] gpu_overdraw: makeCounterSampleBuffer(statistic) failed: \(error)")
        }
    }

    /// Drop the previous frame's slot assignments. The caller gates this on
    /// perf logging so the hot path pays nothing when logging is off (the
    /// attach calls bail out internally, but these removeAlls would not).
    mutating func beginFrame() {
        slots.removeAll(keepingCapacity: true)
        fullSlots.removeAll(keepingCapacity: true)
        nextIdx = 0
        statsSlots.removeAll(keepingCapacity: true)
    }

    // Attach fragment-stage timestamp samples to a render pass descriptor so the
    // GPU records start-of-fragment / end-of-fragment timestamps. The duration
    // (end - start) is scaled by tickPeriodNs when the frame resolves.
    //
    // Why fragment-stage only (not start_v..end_f): on Apple Silicon TBDR, the
    // vertex stage of pass N+1 runs in parallel with the fragment stage of pass
    // N, so start_v..end_f intervals overlap heavily and don't yield meaningful
    // per-pass cost (sum was ~1.6x exec_us when measured that way). Adjacent
    // passes that share textures are serialized at the fragment boundary
    // (read-after-write), so fragment-only sampling produces costs that roughly
    // sum to gpu_exec_us. Vertex cost is small for text rendering and acceptable
    // to elide.
    //
    // No-op when perf logging is off or the device lacks counter sampling.
    // Must be called BEFORE makeRenderCommandEncoder(rpd).
    mutating func attach(to rpd: MTLRenderPassDescriptor, label: String) {
        guard timestampsEnabled, ZonvieCore.appLogEnabled, let buf = timestampBuffer else { return }
        let startIdx = nextIdx
        let endIdx = startIdx + 1
        guard endIdx < buf.sampleCount else { return }
        nextIdx += 2
        let attach = rpd.sampleBufferAttachments[0]!
        attach.sampleBuffer = buf
        attach.startOfVertexSampleIndex = MTLCounterDontSample
        attach.endOfVertexSampleIndex = MTLCounterDontSample
        attach.startOfFragmentSampleIndex = startIdx
        attach.endOfFragmentSampleIndex = endIdx
        slots.append(Slot(label: label, startIdx: startIdx, endIdx: endIdx))
    }

    // Same as attach(to:label:) but also samples the vertex-stage boundary
    // so we get start_v / end_v / start_f / end_f for one pass. Lets us split:
    //   vertex_us  = end_v - start_v   (vertex shader + binning)
    //   vfgap_us   = start_f - end_v   (idle waiting for tile binning to settle
    //                                   or for previous pass's tile store)
    //   fragment_us = end_f - start_f  (= existing copy_us field)
    //   total_us   = end_f - start_v   (whole pass wall time)
    //
    // Used only for the copy pass today, where the 2.9ms p50 measurement is
    // 4x the bandwidth-limited theoretical minimum and we need the breakdown
    // to know whether the cost is in vertex/binning, in cross-pass scheduling,
    // or actually in fragment shading.
    mutating func attachFull(to rpd: MTLRenderPassDescriptor, label: String) {
        guard timestampsEnabled, ZonvieCore.appLogEnabled, let buf = timestampBuffer else { return }
        let baseIdx = nextIdx
        let endFIdx = baseIdx + 3
        guard endFIdx < buf.sampleCount else { return }
        nextIdx += 4
        let attach = rpd.sampleBufferAttachments[0]!
        attach.sampleBuffer = buf
        attach.startOfVertexSampleIndex = baseIdx
        attach.endOfVertexSampleIndex = baseIdx + 1
        attach.startOfFragmentSampleIndex = baseIdx + 2
        attach.endOfFragmentSampleIndex = baseIdx + 3
        fullSlots.append(FullSlot(
            label: label,
            startVIdx: baseIdx,
            endVIdx: baseIdx + 1,
            startFIdx: baseIdx + 2,
            endFIdx: baseIdx + 3
        ))
    }

    // Attach fragment-invocation counter samples on attachment slot 1 (slot 0 is
    // taken by timestamps). Uses the same fragment-stage boundaries so the
    // invocation count covers the same work the timestamp duration does.
    // Resolved as fragmentInvocations(end - start); overdraw ratio is computed
    // against actual visible pixel area.
    mutating func attachStats(to rpd: MTLRenderPassDescriptor, label: String) {
        guard statsEnabled, ZonvieCore.appLogEnabled, let buf = statsBuffer else { return }
        let startIdx = statsSlots.count * 2
        let endIdx = startIdx + 1
        guard endIdx < buf.sampleCount else { return }
        let attach = rpd.sampleBufferAttachments[1]!
        attach.sampleBuffer = buf
        attach.startOfVertexSampleIndex = MTLCounterDontSample
        attach.endOfVertexSampleIndex = MTLCounterDontSample
        attach.startOfFragmentSampleIndex = startIdx
        attach.endOfFragmentSampleIndex = endIdx
        statsSlots.append(Slot(label: label, startIdx: startIdx, endIdx: endIdx))
    }

    /// Snapshot this frame's slots for the completion handler. `logging` is the
    /// caller's one read of `appLogEnabled`: when it is false the copy is empty
    /// constants rather than array copies / ref bumps.
    func frameSnapshot(logging: Bool) -> Frame {
        guard logging else { return Frame(tickPeriodNs: tickPeriodNs) }
        return Frame(
            timestampBuffer: timestampBuffer,
            sampleCount: nextIdx,
            tickPeriodNs: tickPeriodNs,
            slots: slots,
            fullSlots: fullSlots,
            statsBuffer: statsBuffer,
            statsSlots: statsSlots
        )
    }
}

extension GpuPassSampler.Frame {
    /// Resolve this frame's counter samples into the `[perf] gpu_passes`,
    /// `gpu_pass_detail` and `gpu_overdraw` lines. Completion handler only.
    func logResolvedPasses() {
        // Per-pass GPU breakdown via stage-boundary timestamps.
        // Pairs with gpu_execution: per-pass durations should sum to
        // ≤ exec_us (the gap is tile-binning / submit overhead).
        // sampleCount covers both fragment-only slots and full
        // (vertex+fragment) slots, allocated contiguously in the
        // shared sample buffer by the sampler.
        if let buf = timestampBuffer, sampleCount > 0,
           (!slots.isEmpty || !fullSlots.isEmpty)
        {
            if let data = try? buf.resolveCounterRange(0..<sampleCount) {
                data.withUnsafeBytes { raw in
                    let ts = raw.bindMemory(to: MTLCounterResultTimestamp.self)
                    guard ts.count >= sampleCount else { return }
                    var msg = "[perf] gpu_passes"
                    for slot in slots {
                        let s = ts[slot.startIdx].timestamp
                        let e = ts[slot.endIdx].timestamp
                        let ticks = (e >= s) ? Double(e &- s) : 0
                        let us = ticks * tickPeriodNs / 1000.0
                        msg += " \(slot.label)_us=\(String(format: "%.1f", us))"
                    }
                    // Full-stage slots: report fragment_us under
                    // the same `<label>_us=` field so the existing
                    // analyzer keeps working, then emit a separate
                    // [perf] gpu_pass_detail line with the full
                    // vertex/gap/fragment/total breakdown.
                    for slot in fullSlots {
                        let sF = ts[slot.startFIdx].timestamp
                        let eF = ts[slot.endFIdx].timestamp
                        let fragTicks = (eF >= sF) ? Double(eF &- sF) : 0
                        let fragUs = fragTicks * tickPeriodNs / 1000.0
                        msg += " \(slot.label)_us=\(String(format: "%.1f", fragUs))"
                    }
                    ZonvieCore.appLogPerf(msg)

                    // Detail for full-stage slots: vertex / vfgap /
                    // fragment / total. vfgap is start_f - end_v —
                    // idle between stages, often dominated by
                    // waiting for the previous pass's tile store.
                    for slot in fullSlots {
                        let sV = ts[slot.startVIdx].timestamp
                        let eV = ts[slot.endVIdx].timestamp
                        let sF = ts[slot.startFIdx].timestamp
                        let eF = ts[slot.endFIdx].timestamp
                        func usOf(_ a: UInt64, _ b: UInt64) -> Double {
                            let t = (b >= a) ? Double(b &- a) : 0
                            return t * tickPeriodNs / 1000.0
                        }
                        let vUs = usOf(sV, eV)
                        let gapUs = usOf(eV, sF)
                        let fUs = usOf(sF, eF)
                        let totalUs = usOf(sV, eF)
                        ZonvieCore.appLogPerf(
                            "[perf] gpu_pass_detail \(slot.label) " +
                            "vertex_us=\(String(format: "%.1f", vUs)) " +
                            "vfgap_us=\(String(format: "%.1f", gapUs)) " +
                            "fragment_us=\(String(format: "%.1f", fUs)) " +
                            "total_us=\(String(format: "%.1f", totalUs))"
                        )
                    }
                }
            }
        }

        // Per-pass fragment invocations (overdraw numerator). Pairs
        // with copy_opportunity dirty_h_px / drawable info to
        // compute true overdraw per pass. Validates whether the
        // 2-pass-for-blur path actually doubles fragment work.
        if let buf = statsBuffer, !statsSlots.isEmpty {
            let total = statsSlots.count * 2
            if let data = try? buf.resolveCounterRange(0..<total) {
                data.withUnsafeBytes { raw in
                    let st = raw.bindMemory(to: MTLCounterResultStatistic.self)
                    guard st.count >= total else { return }
                    var msg = "[perf] gpu_overdraw"
                    for slot in statsSlots {
                        let s = st[slot.startIdx].fragmentInvocations
                        let e = st[slot.endIdx].fragmentInvocations
                        let inv = (e >= s) ? (e &- s) : 0
                        msg += " \(slot.label)_frags=\(inv)"
                    }
                    ZonvieCore.appLogPerf(msg)
                }
            }
        }
    }
}

// MTLCommandBuffer rule: any command buffer created via queue.makeCommandBuffer()
// MUST be committed before being dropped. Uncommitted command buffers leak
// IOAccelerator GPU memory regions that the kernel never reclaims (observable
// as growing phys_footprint under flush bursts).
final class GridSurfaceRenderer: NSObject, MTKViewDelegate {
    /// Neovim's root grid, which this surface hosts and whose id is its
    /// surface id.
    static let rootGridId: Int64 = 1

    /// The GPU objects this surface shares with every other one. Created here
    /// because the main window's renderer is the first surface to exist; every
    /// other surface is handed this same instance.
    let shared: SharedRenderResources
    private let queue: MTLCommandQueue

    /// Expose device for external grid views (shared Metal device).
    var metalDevice: MTLDevice { shared.device }

    /// The queue this surface draws on. The atlas blit rides the MAIN
    /// surface's queue so that surface needs no reader admission — see
    /// SharedRenderResources.beginFlushTransaction.
    var commandQueue: MTLCommandQueue { queue }

    /// Whether this surface allocates GPU counter sample buffers and reports
    /// `[perf] gpu_passes`. A property rather than "this is the main renderer",
    /// so the surface kind stops being implied by the type. Defaults on
    /// because the only surface built from this type today is the main one;
    /// a surface that comes and goes with a float must pass false, since
    /// GpuPassSampler.setUp allocates an MTLCounterSampleBuffer per instance.
    private let collectsGpuPerfSamples: Bool

    /// Expose atlas for external grid views (shared glyph cache).
    var glyphAtlas: GlyphAtlas { shared.atlas }

    // Forwarders onto `shared`, so the ~170 uses below read as they always did
    // while the objects themselves belong to no surface. Read-only on purpose:
    // the build sites write `shared.x` directly, which keeps "who writes these"
    // answerable by searching for `shared.`.
    /// Also read by ExternalGridView for the shared back-buffer copy.
    private weak var viewForPipeline: MTKView?

    // 2-pass rendering pipelines for blur support
    // Background pipeline uses overwrite blending (one, zero) to avoid ghosting
    // Glyph pipeline uses standard alpha blending for correct antialiasing
    // Single-pass replacement for the (backgroundPipeline + glyphPipeline) 2-pass.
    // Uses ps_unified_blur which reads tile memory via raster_order_group and
    // composites bg + glyph + decorations in a single fragment shader. Halves
    // fragment-shader invocations vs the 2-pass discard pattern when enabled.
    // nil → fall back to 2-pass for safety.

    // Copy pipeline for backBuffer -> drawable (replaces MTLBlitCommandEncoder)
    // Using render pipeline instead of blit avoids XPC compiler issues after fork()



    /// Everything this surface publishes across threads: the buffer sets and
    /// their GPU in-flight counts, the commit revision, pending dirty rows and
    /// rect, scroll offsets and retention, the committed layer list, the
    /// shader cursor state, and `hasPresentedOnce`.
    ///
    /// One lock, as ExternalGridView has: measured under a sustained 30 Hz
    /// scroll it was taken 19,764 times and found already held 49 — 0.248%.
    ///
    /// Cell metrics and `linespace` are NOT here: they live on
    /// SharedRenderResources behind a leaf lock, because reading cell height
    /// while holding this one used to be a self-deadlock hazard callers had to
    /// route around.
    private let lock = NSLock()

    // MARK: - Triple Buffering

    /// Vertex storage for every grid this renderer draws, keyed by grid id.
    let gridBuffers = GridBufferRegistry()
    /// Grid 1's sets. SurfaceBufferSet is a class, so mutating through this
    /// computed property mutates the registry's own objects.
    private var bufferSets: [SurfaceBufferSet] { gridBuffers.sets(for: Self.rootGridId) }

    /// Stage a surface's layer list. Called on the core thread inside the flush
    /// bracket; `commitFlush` promotes it so layers and vertices become visible
    /// in the same transaction.
    func setPendingSurfaceLayers(_ layers: [SurfaceLayer]) {
        // Under `lock`, as abortFlush and commitFlush write it and as the
        // external surface writes its own: every reader today is on the core
        // thread, but the external one already has a main-thread reader, and
        // one discipline means adding a reader here cannot race.
        lock.lock()
        pendingSurfaceLayers = layers
        let stagedOwner = cursorOwner.staged ?? 1
        lock.unlock()
        // Removing or migrating the owner also removes its surface overlay.
        // Stage this with placement so abort preserves the old complete frame.
        if !layers.contains(where: { $0.gridId == stagedOwner }) {
            submitLayerCursor(gridId: stagedOwner, ptr: nil, count: 0)
            lock.lock()
            cursorOwner.stage(Self.rootGridId)
            lock.unlock()
        }
    }


    private var layerGridsPreparedThisFlush = false

    /// Scratch for prepareLayerGridsForWrite; reused so the per-flush walk
    /// does not allocate.
    private var layerGridIdScratch: [Int64] = []

    /// Carry every non-root grid's rows from the committed set into this
    /// bracket's write set. The write set is two rotations old, so a grid the
    /// core does not resend this flush would otherwise draw stale rows.
    func prepareLayerGridsForWrite() {
        guard isInFlush, !layerGridsPreparedThisFlush else { return }
        layerGridsPreparedThisFlush = true
        gridBuffers.carryLayerRows(skipping: Self.rootGridId, from: flushSourceSetIndex, to: writeSetIndex, scratch: &layerGridIdScratch)
    }

    /// Which layer the committed cursor belongs to. The surface draws one
    /// cursor, and it has to be placed with its own layer's transform.
    /// Shared with ExternalGridView. This surface's root is grid 1, so that is
    /// what "no particular layer" means here and the owner is never nil.
    /// Every access, staged and committed, is under `lock`: the core thread
    /// stages while the draw thread reads the committed half.
    private var cursorOwner = SurfaceCursorOwner(initial: GridSurfaceRenderer.rootGridId)
    var renderTraceFlushId: UInt64 = 0 // Core callback thread only.

    /// Where the committed cursor's own grid sits on this surface.
    private var committedCursorPlacement: SurfaceCursorPlacement {
        resolveSurfaceCursorPlacement(
            ownerGridId: cursorOwner.committed ?? 1,
            rootGridId: Self.rootGridId,
            layers: committedSurfaceLayers
        )
    }

    /// Publish the cursor layer for a grid on this surface. The vertices are
    /// in that grid's own pixel space. `rootRow` is the root grid's cursor row.
    func submitLayerCursor(gridId: Int64, ptr: UnsafePointer<zonvie_vertex>?, count: Int, rootRow: Int = -1) {
        // Outside a bracket there is nothing to stage into, and staging the
        // owner anyway moves it for a cursor no commit will publish. The
        // external surface has always refused here; the root path warns.
        guard isInFlush else { return }
        // Cursor clears are grid-local even though the surface has one overlay.
        lock.lock()
        let admitted = cursorOwner.admit(gridId, count: count, rootRow: rootRow)
        let stagedOwner = cursorOwner.staged ?? 1
        lock.unlock()
        guard admitted else {
            ZonvieCore.renderTrace("flush=\(renderTraceFlushId) event=cursor_ignore surface=1 grid=\(gridId) owner=\(stagedOwner) reason=empty_nonowner")
            return
        }
        ZonvieCore.renderTrace("flush=\(renderTraceFlushId) event=cursor_route surface=1 grid=\(gridId) vertices=\(count)")
        guard prepareCursorWriteState() else { return }
        if !cursorSlots[cursorWriteSetIndex].write(device: shared.device, ptr: ptr.map { UnsafeRawPointer($0) }, count: count) {
            flushFailed = true
        } else if count > 0, let ptr {
            updateCursorShaderStateFromVerts(cursorPtr: UnsafeRawPointer(ptr), cursorCount: count)
        }
    }

    /// Apply a row-shift hint to a grid the surface draws as a layer. The
    /// core sends only the vacated rows afterwards, so the surviving rows are
    /// carried by remapping this grid's own row slots.
    func applyLayerRowScroll(
        gridId: Int64,
        rowStart: Int,
        rowEnd: Int,
        colStart: Int,
        colEnd: Int,
        rowsDelta: Int,
        viewMoved: Bool,
        totalRows: Int,
        totalCols: Int
    ) {
        guard isInFlush, gridId != Self.rootGridId, rowsDelta != 0 else { return }
        guard prepareMainWriteState() else { return }
        guard let sets = gridBuffers.existingSets(for: gridId) else {
            // The core sends only the rows it vacated, so a grid whose buffer
            // sets do not exist yet cannot be left unshifted. No route here is
            // known — ids register on the first submitLayerRow — but failing
            // the flush makes on_flush_end abort and retry, which resends
            // every row.
            flushFailed = true
            return
        }
        // The core only shifts on full grid-local width
        // (gridScrollFastPathRegion in src/core/flush.zig). A narrower shift
        // cannot be carried by whole-row slot remaps, so fail the flush and
        // let the retry resend every row.
        guard colStart == 0, colEnd == totalCols else {
            flushFailed = true
            return
        }
        // Must run before the remap: it reuses the outgoing row's slot for the
        // incoming row within this same flush.
        captureLayerScrollStep(
            gridId: gridId,
            sets: sets,
            rowStart: rowStart,
            rowEnd: rowEnd,
            rowsDelta: rowsDelta,
            viewMoved: viewMoved
        )
        // The marks have to travel with the rows they describe. The remap below
        // moves a row's vertices to another logical row; a mark left at the
        // pre-shift index names content that is no longer there, and with the
        // blit accepted the row it moved to is never repainted.
        // Only this bracket's marks here: pendingDirtyRows carries marks a
        // cancelled bracket must keep as they are, so commitFlush shifts those
        // instead, against the shift it actually publishes.
        shiftSurfaceRowIndices(
            &layerDrawState(gridId: gridId).flushDirtyRows,
            rowStart: rowStart,
            rowEnd: rowEnd,
            rowsDelta: rowsDelta
        )
        remapSurfaceRowSlots(
            bufferSet: sets[writeSetIndex],
            rowStart: rowStart,
            rowEnd: rowEnd,
            rowsDelta: rowsDelta,
            totalRows: totalRows,
            totalCols: totalCols,
            maxRowBuffers: maxRowBuffers
        )
        let regionRows = rowEnd - rowStart
        // Stage on the WRITE set, never straight onto the per-grid accumulator:
        // commitFlush merges it under `lock` after committedSetIndex is
        // published, so an interleaving draw() cannot consume a delta whose
        // vertices are not committed yet. Must run AFTER prepareMainWriteState()
        // above: the prepareLayerGridsForWrite() inside it resets the
        // destination's pendingScroll.
        let ws = sets[writeSetIndex]
        if regionRows > 0 {
            stageSurfaceRowScroll(
                on: ws,
                rowStart: rowStart, rowEnd: rowEnd,
                colStart: colStart, colEnd: colEnd,
                rowsDelta: rowsDelta,
                totalRows: totalRows, totalCols: totalCols,
                dirtySupersededRows: { start, end in
                    markLayerRowsDirty(gridId: gridId, rowStart: start, rowCount: end - start)
                }
            )
            // Only the band the shift vacated needs new content; the surviving
            // rows are carried by the remapped slots. A draw that refuses the
            // blit dirties the whole region itself.
            let shiftRows = min(abs(rowsDelta), regionRows)
            let vacatedStart = rowsDelta > 0 ? rowEnd - shiftRows : rowStart
            markLayerRowsDirty(gridId: gridId, rowStart: vacatedStart, rowCount: shiftRows)
        }
        // Once per hint, not per row: the scroll scenarios assert the fast
        // path actually ran, since regenerating everything looks identical on
        // screen and would let them pass with the shift broken.
        if ZonvieCore.appLogEnabled {
            ZonvieCore.appLog(
                "[layer_row_scroll] gridId=\(gridId) rowStart=\(rowStart) rowEnd=\(rowEnd) rowsDelta=\(rowsDelta)"
            )
        }
    }

    /// This grid's draw state, created on first use — grid creation time, not a
    /// per-frame path. Must not be called while holding `lock`.
    private func layerDrawState(gridId: Int64) -> SurfaceLayerDrawState {
        lock.lock()
        defer { lock.unlock() }
        if let existing = layerDrawStates[gridId] { return existing }
        let created = SurfaceLayerDrawState()
        layerDrawStates[gridId] = created
        return created
    }

    /// Drop a destroyed grid's draw state, alongside its buffer sets.
    func releaseLayerDrawState(gridId: Int64) {
        lock.lock()
        defer { lock.unlock() }
        layerDrawStates.removeValue(forKey: gridId)
        hscrollEases.remove(gridId: gridId)
    }

    /// Mark the rows a layer's change lands on, in that grid's own row space.
    /// The draw loop deactivates after a few frames with nothing to render and
    /// a layer change leaves the root grid clean, so without this mark held-key
    /// scrolling drops to on-demand redraws. Recorded whether or not the grid is
    /// in the layer list yet: the layout placing a new grid may not be staged.
    private func markLayerRowsDirty(gridId: Int64, rowStart: Int, rowCount: Int) {
        guard rowCount > 0, rowStart >= 0 else { return }
        layerDrawState(gridId: gridId).flushDirtyRows
            .insert(integersIn: rowStart..<(rowStart + rowCount))
        flushHadLayerWork = true
    }

    /// Store one row for a non-root layer, in that grid's own buffer sets.
    func submitLayerRow(
        gridId: Int64,
        rowStart: Int,
        ptr: UnsafePointer<zonvie_vertex>?,
        count: Int,
        totalRows: Int,
        totalCols: Int
    ) {
        guard isInFlush, gridId != Self.rootGridId else { return }
        // Also selects this bracket's write set, which every grid shares, and
        // carries every layer's rows into it.
        guard prepareMainWriteState() else { return }
        let sets = gridBuffers.sets(for: gridId)
        // Match root rows: reuse buffers, then grow synchronously if needed.
        // Deferring ordinary growth aborts the whole flush into retry backoff.
        let submitted = submitSurfaceRowVertices(
            target: sets[writeSetIndex],
            sourceSet: sets[flushSourceSetIndex],
            device: shared.device,
            rowStart: rowStart,
            ptr: ptr,
            count: count,
            maxRowBuffers: maxRowBuffers,
            totalRows: totalRows,
            totalCols: totalCols,
            inflightRowBuffers: { self.inflightRowBuffers(gridId: gridId, atSlot: $0) },
            // Layer rows register no capacity requirement, so the retry's
            // provisioner would never see the refusal; latch it here.
            onBudgetRefused: {
                self.lock.lock()
                self.rowCapacity.hardFailure = true
                self.lock.unlock()
            }
        )
        if !submitted {
            // Same contract as the root grid's submitVerticesRowRaw: a row that
            // could not be stored must abort the flush, or the core clears its
            // dirty state and never resends it.
            flushFailed = true
        }
        markLayerRowsDirty(gridId: gridId, rowStart: rowStart, rowCount: 1)
    }

    /// Committed layer list for the main surface, back-to-front. Replaced
    /// wholesale by on_surface_layout and promoted at commitFlush.
    private var pendingSurfaceLayers: [SurfaceLayer]?   // Written under lock; read on the core thread
    /// The per-grid fonts the committed rows were drawn in, published with
    /// them under `lock`: the shared table moves before this commit does.
    private var committedGridFonts: [Int64: GridFontPx] = [:]
    private var committedSurfaceLayers: [SurfaceLayer] = [
        SurfaceLayer(gridId: GridSurfaceRenderer.rootGridId, anchorGrid: GridSurfaceRenderer.rootGridId, originPx: simd_float2(0, 0), rows: 0, cols: 0, z: 0, followsScroll: false)
    ]                                                    // Protected by lock
    /// A commit changed the placement; the next frame owes what it exposed.
    private var layoutDamagePending = false              // Protected by lock
    private var bgClearPending = false                   // Protected by lock
    private var writeSetIndex: Int = 0       // Core thread only
    private var mainWritePrepared = false    // Core thread only
    /// Whether this bracket dirtied any layer grid's rows. The root grid's own
    /// dirty marks no longer stand in for layer work, so commitFlush reads this
    /// to decide whether the commit carried a visual change.
    private var flushHadLayerWork = false    // Core thread only
    // Valid only while isInFlush == true. Tracks the committed set we are detaching from.
    private var flushSourceSetIndex: Int = 0 // Core thread only
    private var committedSetIndex: Int = 0   // Protected by lock
    private var cursorWriteSetIndex: Int = 0 // Core thread only
    private var cursorWritePrepared = false  // Core thread only
    /// The cursor triple, shared with ExternalGridView; see `SurfaceCursorSlot`
    /// for why it is not on the row sets. Guarded by `lock`.
    private var cursorSlots: [SurfaceCursorSlot] = [
        SurfaceCursorSlot(), SurfaceCursorSlot(), SurfaceCursorSlot()
    ]
    private var committedCursorSetIndex: Int = 0 // Protected by lock
    private var isInFlush: Bool = false       // Core thread only
    private let mainRowSync = SurfaceRowSyncLedger()
    private let flushChangedMainRows = SparseRowSet(rowLimit: surfaceMaxRowBuffers, preparedRows: surfaceMaxRowBuffers)
    private var flushHasStructuralMainChange = false
    // Set (core thread) when a buffer allocation fails or a mandatory row shift
    // cannot be applied: an empty/undersized/unshifted set must not become the
    // committed state. ZonvieCore's on_flush_end consumes it, cancels the
    // bracket, calls zonvie_core_abort_flush and retries when retryable.
    private(set) var flushFailed: Bool = false // Core thread only
    // ExternalGridView carries a deliberately parallel ledger and provisioning
    // pass. The pure parts are already shared free functions in
    // MetalTypes.swift, which take the lock and a `lockHeld` flag so two
    // surfaces can share code without sharing a lock; what is left is each
    // class's adapter. This class keeps one lock: splitting it would make
    // commitFlush hold two at once, because the retention publish there has
    // to be atomic with the vertex publish.
    // Fixed-size capacity ledger. Row callbacks only raise scalar entries;
    // the retry worker provisions Swift metadata and Metal buffers after the
    // flush bracket closes and before it reacquires the core grid lock.
    private let rowCapacity = SurfaceRowCapacityLedger(maxRowBuffers: surfaceMaxRowBuffers)
    // True while a core-thread flush bracket is open on this surface. Unlike
    // `isInFlush` (core-thread-owned, unsafe to read from main), this is
    // written and read ONLY under `lock`, so the provisioning worker can
    // consult it. ExternalGridView keeps the same pair under the same names.
    private var bracketOpen = false

    /// Read and clear flushFailed. Called once per flush from on_flush_end.
    func consumeFlushFailed() -> Bool {
        let v = flushFailed
        flushFailed = false
        return v
    }

    private func closeBracketFlag() {
        lock.lock()
        bracketOpen = false
        lock.unlock()
    }

    /// True while this surface still owes a provisioning pass, or is in the
    /// middle of one. The scheduled flush retry is that pass's only driver, so
    /// a commit elsewhere must not disarm the retry while this holds.
    /// `rowCapacity.provisioning` has to count: the provisioner zeroes the
    /// ledger before it allocates outside the lock, and a commit landing in
    /// that window would otherwise see nothing owed and cancel the very retry
    /// that is doing the work — after which an allocation failure restores the
    /// ledger with no driver left to act on it.
    var hasPendingRowCapacityWork: Bool {
        lock.lock()
        defer { lock.unlock() }
        return rowCapacity.requiredRows > 0 || rowCapacity.provisioning
    }

    /// Called on the retry queue before it acquires core grid_mu. Flush
    /// admission is gated while the plan is allocated and published, so row
    /// callbacks never race these metadata mutations.
    func provisionPendingRowCapacity() -> SurfaceRowProvisionStatus {
        provisionSurfaceRowCapacity(
            ledger: rowCapacity,
            lock: lock,
            bufferSets: bufferSets,
            device: shared.device,
            maxRowBuffers: maxRowBuffers,
            logLabel: "Renderer",
            isBusyLocked: { bracketOpen || gpuInFlightCount.contains(where: { $0 != 0 }) },
            busyLogDetailLocked: { "bracketOpen=\(bracketOpen) gpuInFlight=\(gpuInFlightCount)" }
        )
    }
    // Per-flush row submit accumulators. Reset in beginFlush, summed in
    // submitVerticesRowRaw, dumped in commitFlush as [perf] row_submit. Surfaces
    // the Swift-side cost inside Zig-measured row_cb_us (memcpy + slot remap).
    private var perfRowSubmitNs: Int64 = 0    // Core thread only
    private var perfRowSubmitCalls: Int = 0   // Core thread only
    private var perfRowSubmitVerts: Int = 0   // Core thread only

    // Per-pass GPU measurement (stage-boundary timestamps + fragment
    // invocation counters). Render thread only; reset at the top of each draw.
    private var gpuSampler = GpuPassSampler()

    private let inflightSemaphore = DispatchSemaphore(value: 1)  // Max 1 GPU in-flight
    /// How long a frame may wait for an in-flight commit before giving up and
    /// dropping itself. Traced waits during a held-key scroll ran 364us at the
    /// median and 1.2ms at the worst, so 2ms clears the measured distribution
    /// while staying far inside the 16.67ms frame budget.
    /// `ZONVIE_COMMIT_GUARD_US` overrides it; 0 disables the wait entirely.
    static let commitGuardBandNs: UInt64 = {
        guard let s = ProcessInfo.processInfo.environment["ZONVIE_COMMIT_GUARD_US"],
              let us = UInt64(s) else { return 2_000_000 }
        // Clamped: this is a main-thread wait, and the budget is shared by
        // every surface drawing on the same vsync.
        return min(us, 2_000) * 1_000
    }()
    static let commitGuardBandSpacingNs: UInt64 = 4_000_000
    /// A commit this recent means the producer is streaming: Neovim's 16ms
    /// timers land 17-18ms apart, so one vsync period alone is too tight.
    static let commitGuardBandStreamWindowNs: UInt64 = 20_000_000

    /// Continuous-scroll guard band, shared by both surfaces' draws.
    ///
    /// Traced measurement (Release, held-key scroll): every dropped frame was
    /// a near miss. The commit landed 0.07-1.1ms (median ~0.2ms) after the
    /// draw had already concluded "nothing changed" and bailed, so the content
    /// sat until the next vsync — the 33ms on-glass gap that reads as a
    /// stutter. A draw spends ~0.3ms of the 16.67ms budget, so the slack to
    /// absorb this is already there.
    ///
    /// Only a frame that would otherwise be dropped can wait, and only on a
    /// surface whose producer is streaming -- it is smooth scrolling, or its
    /// last commit is within `commitGuardBandStreamWindowNs` (the caller
    /// passes both as `isSmoothScrolling`) -- so any other screen bails
    /// immediately. At most one surface waits per vsync: a wait that ended
    /// within `commitGuardBandSpacingNs` blocks the rest, which keeps the total
    /// main-thread cost per vsync under `commitGuardBandNs`. The wait ends the
    /// moment the commit lands; the bound only caps a genuinely late producer.
    /// `lock` is held only for each revision read, never across the sleep.
    /// Main thread only.
    static func waitCommitGuardBand(
        shared: SharedRenderResources,
        lock: NSLock,
        commitRevision: () -> UInt64,
        lastDrawnRevision: UInt64,
        isSmoothScrolling: Bool,
        timedOutRevision: inout UInt64,
        seq: UInt32 = 0
    ) {
        guard commitGuardBandNs > 0, isSmoothScrolling else { return }
        lock.lock()
        var revision = commitRevision()
        lock.unlock()
        guard revision == lastDrawnRevision, revision != timedOutRevision else { return }
        let start = FrameTracer.nowNs()
        // Surfaces on one vsync draw back to back, well inside this; the next
        // vsync's draws start >= 6ms after a band ends even at 120Hz.
        guard start >= shared.commitGuardBandLastEndNs + commitGuardBandSpacingNs else { return }
        defer { shared.commitGuardBandLastEndNs = FrameTracer.nowNs() }
        let deadline = start + commitGuardBandNs
        while FrameTracer.nowNs() < deadline {
            // Short enough to catch a ~200us miss, long enough not to spin
            // the main thread hot.
            usleep(100)
            lock.lock()
            revision = commitRevision()
            lock.unlock()
            if revision != lastDrawnRevision { break }
        }
        if revision == lastDrawnRevision {
            // The band ran out with no commit, so the producer is not merely
            // a few hundred microseconds late; without this every frame of
            // the scroll's settle would burn the full band for nothing.
            timedOutRevision = revision
        }
        if FrameTracer.enabled {
            FrameTracer.trace(
                .commitGuardBand,
                a: revision != lastDrawnRevision ? 1 : 0,
                b: FrameTracer.nowNs() - start,
                seq: seq
            )
        }
    }

    private var commitRevision: UInt64 = 0   // Protected by lock
    private var lastCommitTime: UInt64 = 0   // Protected by lock — mach_absolute_time() of last commit
    private var lastDrawnRevision: UInt64 = 0 // Render thread only
    /// Revision whose guard band already ran to its deadline without a commit
    /// arriving. Render thread only.
    private var guardBandTimedOutRevision: UInt64 = .max
    // Whether the most-recently-rendered frame had an active scroll offset,
    // which extends smoothScrolling for one frame past the offset reaching zero
    // (as ExternalGridView's wasScrollOffsetActiveInLastPresentedFrame does).
    // Without it a frame that both clears the offset and carries a grid_scroll
    // blits pixels already rendered with a shader offset: a 1-row jitter.
    private var gpuInFlightCount: [Int] = [0, 0, 0]  // Protected by lock
    private var rowStorageRetirement = SurfaceRowStorageRetirementState() // Protected by lock
    private var cursorGpuInFlightCount: [Int] = [0, 0, 0] // Protected by lock
    /// This surface's background: the 8-bit colour the row bands paint with.
    /// The clear colour is built from it where it is used, as on
    /// ExternalGridView, which additionally stores the alpha the app hands it —
    /// this surface derives that from `blurEnabled` instead. Protected by `lock`.
    private var surfaceBgRGB: UInt32 = 0

    /// Complete one protected GPU read and immediately service any contraction
    /// that had to skip this set while it was in flight. Caller holds `lock`.
    private func completeSurfaceGpuReadLocked(_ setIndex: Int) {
        completeSurfaceGpuRead(
            setIndex: setIndex,
            gpuInFlightCount: &gpuInFlightCount,
            bufferSets: bufferSets,
            committedSetIndex: committedSetIndex,
            retirement: &rowStorageRetirement
        )
    }

    /// Release both halves of one frame's protected reads: the row set it
    /// drew and the cursor slot it drew over it, the latter guarded as the
    /// external surface's is. Caller holds `lock`.
    private func completeSurfaceFrameReadLocked(rowSet: Int, cursorSlot: Int) {
        completeSurfaceGpuReadLocked(rowSet)
        assert(cursorSlot >= 0 && cursorSlot < cursorGpuInFlightCount.count && cursorGpuInFlightCount[cursorSlot] > 0,
               "cursor slot released without a matching in-flight mark")
        guard cursorSlot >= 0, cursorSlot < cursorGpuInFlightCount.count,
              cursorGpuInFlightCount[cursorSlot] > 0 else { return }
        cursorGpuInFlightCount[cursorSlot] -= 1
    }

    /// `gridId`'s buffers at physical `slot` in the sets a GPU frame is still
    /// reading (surfaceInflightRowBuffers). Every grid rotates through the
    /// same set indices, so `gpuInFlightCount` selects them for any grid.
    /// Core thread during flush: the in-flight set is never the write set,
    /// so its rowState is stable while it is read.
    private func inflightRowBuffers(gridId: Int64, atSlot slot: Int) -> (MTLBuffer?, MTLBuffer?) {
        lock.lock()
        defer { lock.unlock() }
        guard let sets = gridBuffers.existingSets(for: gridId) else { return (nil, nil) }
        return surfaceInflightRowBuffers(sets: sets, gpuInFlightCount: gpuInFlightCount, slot: slot)
    }

    // Drawable size from the most recent committed flush.
    // Set by commitFlush() (core thread, grid_mu held) by reading the core's
    // layout directly — this guarantees the values match the NDC coordinates
    // baked into the committed vertices.
    // draw() uses these to set the Metal viewport, preventing stretching when
    // drawableSize changes between flushes.
    /// Shared with ExternalGridView. This surface measures in DRAWABLE PIXELS:
    /// its grid is the window, so the viewport comes from the drawable size.
    /// Protected by `lock`.
    private var committedExtent = SurfaceCommittedExtent()
    // Layout associated with the last committed MAIN state. Cursor-only
    // commits also refresh committedDrawable*, so they cannot be used to
    // decide whether sparse row metadata crossed a layout transition.
    private var mainRowStateDrawableW: UInt32 = 0 // Core thread only
    private var mainRowStateDrawableH: UInt32 = 0 // Core thread only

    private var committedAtlasTexture: MTLTexture?  // Protected by lock

    private var backingScale: CGFloat = surfaceFallbackBackingScale

    var onCellMetricsChanged: ((Float, Float) -> Void)?

    /// Called at the beginning of each draw call, before rendering.
    /// Used to process pending scroll clears from grid_scroll events.
    var onPreDraw: (() -> Void)?

    /// Called immediately before the committed vertex set is latched for this
    /// frame, after the guard band has had its chance to catch a commit that
    /// was still arriving. onPreDraw runs too early to see such a commit: the
    /// scroll reconciliation it carries would land a frame after the rows it
    /// pays for. A no-op on a frame where nothing was published in between.
    /// False: the frame's scroll offsets cannot be known yet, so it must not draw.
    var onBeforeCommittedSnapshot: (() -> Bool)?

    /// Called at the end of a successful commitFlush, on the core thread with
    /// no renderer lock held. A scroll reconciliation is staged while the flush
    /// runs and released here, so it reaches the first drawn frame that shows
    /// the rows it accounts for — not an earlier one, which moves the picture
    /// back for a frame, and not a later one, which overshoots by a row.
    var onCommitPublished: (() -> Void)?

    private var lastCellWidthPx: Float = 0
    private var lastCellHeightPx: Float = 0

    /// Fan a cell-metric change out to every surface, at most once per change.
    ///
    /// Both `draw(in:)` and the callbacks that change the metrics (guifont,
    /// linespace) call this; whichever observes the change first does the work.
    /// It used to live inline in `draw(in:)` alone, past the occlusion
    /// early-return, so a minimized or covered main window left every external
    /// window at the old size while the core had already regenerated their rows
    /// at the new one.
    ///
    /// `shared.cellWidthPx` / `shared.cellHeightPx` take leaf locks inside
    /// `shared`, so they are read before `lock` is taken here.
    func notifyCellMetricsIfChanged() {
        let cw = shared.cellWidthPx
        let ch = shared.cellHeightPx
        lock.lock()
        let changed = cw != lastCellWidthPx || ch != lastCellHeightPx
        if changed {
            lastCellWidthPx = cw
            lastCellHeightPx = ch
            // The back texture now holds pixels laid out at the OLD cell size,
            // and a metrics change does not resize the drawable — so
            // `ensureBackBuffer` does not fire and nothing else drops this
            // latch. Every row the new layout covers is redrawn, but a layout
            // that got SHORTER leaves a strip below it that no row reaches, and
            // `.load` would keep the old pixels there. ExternalGridView has
            // always cleared this from `notifyFontChanged`; the main surface
            // was only ever told to redraw.
            invalidatePresentedLocked()
        }
        lock.unlock()
        guard changed, let cb = onCellMetricsChanged else { return }
        DispatchQueue.main.async { cb(cw, ch) }
    }

    func setBackingScale(_ s: CGFloat) {
        lock.lock()
        backingScale = s
        lock.unlock()
        shared.setBackingScale(s)
    }

    /// Cell width in drawable pixel coordinates.
    var cellWidthPx: Float { shared.cellWidthPx }

    /// Cell height in drawable pixel coordinates, `linespace` included.
    var cellHeightPx: Float { shared.cellHeightPx }

    /// `gridId`'s row height: its own font's, else `cellHeightPx`.
    func rowHeightPx(_ gridId: Int64) -> Float { shared.rowHeightPx(gridId) }

    /// The integer cell size the core lays out with and the window snaps to.
    var coreCellPx: (w: Int, h: Int) {
        (max(1, Int(cellWidthPx.rounded(.toNearestOrAwayFromZero))),
         max(1, Int(cellHeightPx.rounded(.toNearestOrAwayFromZero))))
    }


    var currentFontName: String { shared.atlas.currentFontName }

    var currentPointSize: CGFloat { shared.atlas.currentPointSize }

    /// Cursor blink phase and what the last frame drew with. Shared with
    /// ExternalGridView; see `SurfaceBlinkState`.
    private var blink = SurfaceBlinkState()
    var cursorBlinkState: Bool {
        get { blink.isVisible(lock: lock) }
        set { blink.setVisible(newValue, lock: lock) }
    }

    // --- Scroll offset for smooth scrolling ---
    // Stored as value-type array under lock; passed to GPU via setVertexBytes
    // to avoid shared MTLBuffer GPU/CPU race during smooth scrolling.
    private var scrollOffsetData: [ScrollOffset] = []
    /// Shared with ExternalGridView. This surface latches the previous frame
    /// when it commits to drawing one (and rolls the latch back if that frame
    /// is then abandoned); an external surface latches when it presents.
    /// Protected by `lock` for the live half, render thread only for the latch.
    private var scrollOffsetLatch = SurfaceScrollOffsetLatch()
    var hasActiveScrollOffset: Bool { lock.withLock { scrollOffsetLatch.isActive } }
    /// The sideways eases of the layers' grids. Guarded by `lock`.
    private let hscrollEases = SurfaceHScrollEases()
    /// A sideways ease is moving, latched as `scrollOffsetLatch` is: the
    /// frame after the last moving one still redraws whole, over a back
    /// buffer that holds translated rows.
    private var hscrollLatch = SurfaceScrollOffsetLatch()
    /// The grids easing sideways this frame. Refilled under `lock` by
    /// snapshotCommittedFrame and read by that draw's encoders.
    private var hscrollDraws: [SurfaceHScrollEases.Draw] = []
    /// The plans this frame's layer pass drew with, for its cursor overlay.
    private var hscrollLayerPlans: [(gridId: Int64, plan: HScrollDrawPlan)] = []
    /// The clock the eases tick on, one value per frame. Main thread.
    var hscrollClockNs: (() -> Int64)?
    // Exact union of fixed, non-following float rects, represented as disjoint
    // horizontal intervals inside disjoint vertical bands. The fragment shader
    // binary-searches both levels instead of scanning every float per pixel.
    /// This surface's fixed-float mask, rebuilt in draw from the committed
    /// layer snapshot as the external surfaces rebuild theirs; see
    /// SurfaceFixedFloatMask. Draw thread only.
    private let fixedFloatMask = SurfaceFixedFloatMask()
    private var fixedFloatRectsScratch: [FixedFloatRect] = []
    /// The last frame dropped the scroll transform: more fixed floats than
    /// the mask can hold. Draw thread only; the view reads it for hit tests.
    private(set) var drewWithoutScrollTransform = false

    /// On by default, with `ZONVIE_SMOOTH_SCROLL=0` as the way back out without
    /// a rebuild. Two earlier attempts at hiding the row quantisation measured
    /// well and looked wrong, so the escape hatch stays.
    ///
    /// The band that made the third attempt wrong on the glass is fixed: the
    /// shader used to pin the edge row's background quad across the gap the
    /// offset opens, painting it over the retained row's own, so the band showed
    /// one row's glyphs on its neighbour's background colour. The stretch is now
    /// suppressed (`pin_edges`) for a grid whose whole band is retained.
    static let smoothScrollEnabled: Bool =
        ProcessInfo.processInfo.environment["ZONVIE_SMOOTH_SCROLL"] != "0"
    /// Rows kept alive across a smooth-scroll step, shared with every external
    /// grid window through `ScrollRetention` (see MetalTypes.swift).
    private var retention: ScrollRetention!
    private var stagedSmoothScrollSeeds: [(gridId: Int64, rowsDelta: Int)] = []
    private var smoothScrollSeeds: [(gridId: Int64, rowsDelta: Int)] = []
    /// Capture spans for captureRetainedRowForGridScroll, armed on the main
    /// thread as each gesture scroll is sent and read on the core thread when
    /// the resulting grid_scroll arrives. Armed at send time, not at draw
    /// time: Neovim's response can land within a millisecond, before any
    /// frame is drawn, which left every gesture's first row uncaptured.
    /// Never disarmed wholesale: a span survives a layout change and is only
    /// re-armed by the next precise scroll, so a keyboard scroll between a
    /// window MOVING and that gesture captures against the old span, and a
    /// grid id another window reuses inherits the old window's span until
    /// its own next precise scroll re-arms it.
    private var gridScrollCaptureBounds: [Int64: (top: Int, bottomEx: Int)] = [:]
    /// grid_scroll steps consumed by a bracket that has not committed yet.
    /// Cleared by commitFlush; replayed by beginFlush when a bracket aborted
    /// instead. Guarded by `lock`.
    ///
    /// A run of aborting brackets must not accumulate steps without bound. One
    /// beginFlush replays every pending step, each taking up to `depthRows` ring
    /// buffers, and the ring has no in-flight counter to stop a wrap from
    /// re-handing a buffer a frame is still reading: `maxDepthRows` steps x
    /// `maxDepthRows` rows stays well inside `ringSize`.
    private var pendingRetentionReplay = RetentionReplayLedger(maxCapturable: ScrollRetention.maxDepthRows)

    /// Per-grid distance the source set is behind the steps staged so far in
    /// this bracket. Reset every beginFlush. Guarded by `lock`.
    private var bracketSourceShift: [Int64: Int] = [:]

    /// Grids that have opened a retention step in this bracket. Both captures
    /// can see the same movement, and a second beginStep would shift the rows
    /// the first staged twice. Reset every beginFlush. Guarded by `lock`.
    private var bracketStagedGrids: Set<Int64> = []

    // ScrollOffset struct matching Shaders.metal
    struct ScrollOffset {
        var grid_id: Int32
        var offset_y: Float         // Y offset in NDC
        var content_top_y: Float    // Top Y of scrollable content (below margin top), in NDC
        var content_bottom_y: Float // Bottom Y of scrollable content (above margin bottom), in NDC
        var move_all: Int32 = 0     // 1 = translate every vertex of this grid (float bodily move)
        // 1 = stretch the edge row's background across the gap the offset opens.
        // Cleared for a grid whose vacated band is covered by a retained row: the
        // stretch paints the edge row's background over the retained row's own,
        // so the band shows one row's glyphs on its neighbour's background.
        var pin_edges: Int32 = 1
        // The scrolled grid's paint rank on the surface's layer list (0 =
        // root). The fragment guard only discards scrolled content under a
        // STRICTLY higher-ranked fixed float — see Shaders.metal
        // insideFixedFloatAbove.
        var zindex: Int32 = 0
    }

    // Fixed-float rect in drawable pixel edges, carrying the float's zindex
    // for the z-aware mask (see Shaders.metal insideFixedFloatAbove).
    struct FixedFloatRect: Equatable {
        var x0: Float
        var x1: Float
        var top: Float
        var bottom: Float
        var zindex: Int32
    }

    // Matches Shaders.metal. Bands are sorted from top to bottom; intervals
    // belonging to each band are sorted left to right and do not overlap.
    struct FixedFloatBand {
        var top: Float
        var bottom: Float
        var intervalStart: UInt32
        var intervalCount: UInt32
    }

    struct FixedFloatInterval {
        var x0: Float
        var x1: Float
        // Max zindex of the fixed floats covering this segment; overlapping
        // rects are split at their x edges so one value is always exact.
        var z: Float = 0
    }

    // (rowVertexBuffers/rowVertexCounts/usingRowBuffers moved into BufferSet for triple buffering)

    private let maxRowBuffers: Int = surfaceMaxRowBuffers

    // --- Dirty region tracking (drawable pixel coordinates) ---
    private var pendingDirtyRectPx: NSRect? = nil
    private var pendingDirtyRows: IndexSet = IndexSet()
    /// The subset of pendingDirtyRows whose cells changed (not only redrawn
    /// for a scroll offset over them): what split panes redraw grid 1 rows
    /// for. Under `lock`.
    private var pendingRootContentRows: IndexSet = IndexSet()
    /// The last commit carried a cursor and nothing else, and left no earlier
    /// damage undrawn. `ExternalGridView` reuses its surface for the same state
    /// (`reuseRootContents`) instead of clearing it; this is that state on the
    /// main surface, so neither surface has to spend a dirty row to
    /// say "the cursor moved". Cleared by any commit that writes content, and by
    /// a cursor commit that finds rows a draw has not consumed yet — those rows
    /// are the frame's real work and must not be reused over.
    private var pendingCursorOnlyCommit = false
    // Render-thread scratch. Ownership is swapped into draw() for the frame
    // and returned by defer, so appending/scroll expansion reuses capacity
    // without a live property alias that would trigger Array COW detaches.
    private var dirtyRowsScratch: [Int] = []
    /// Per-frame snapshot taken under `lock`, reused across frames. Entry 0 is
    /// this surface's root grid, which every draw loop below skips.
    private var layerSnapshot: [SurfaceLayerFrame] = []
    /// zonvie_shader_fill_layers input, reused frame to frame.
    private var shaderLayerScratch: [zonvie_shader_layer] = []
    /// This frame's damage bands. Draw thread only.
    private let damageBands = SurfaceDamageBands()
    /// Per-grid dirty/scroll bookkeeping for the surface's non-root layers.
    /// Protected by `lock`; an entry is created when a grid first submits a row
    /// or a scroll and released when the grid is destroyed.
    private var layerDrawStates: [Int64: SurfaceLayerDrawState] = [:]
    /// Rows each layer's committed placement has travelled upwards since the
    /// surface began, in the same units and direction as on_grid_scroll's
    /// rowsDelta. Only commitFlush writes it; floatDebtRows reads it.
    /// Protected by `lock`.
    private var layerPlacementRowsUp: [Int64: Int] = [:]
    /// The float-debt ledger's anchor half, published with the offsets it
    /// belongs to, and the zero the two halves are compared against. Both are
    /// protected by `lock` and consumed in `applyFloatScrollDebt`.
    private var scrollDebtAnchorRowsUp: [Int32: Int32] = [:]
    private var scrollDebtAnchorGridId: [Int32: Int64] = [:]
    private var floatDebtLedger = SurfaceFloatDebtLedger()
    /// A cell's height in the NDC the offsets above were built in, so the
    /// debt, which is counted in rows, can be paid in them.
    private var scrollDebtCellHeightNDC: Float = 0
    /// Each follower anchor's row height in the same NDC: the debt counts the
    /// ANCHOR's rows, and a font grid's rows are not the global cell height.
    private var scrollDebtRowHeightNDC: [Int32: Float] = [:]
    /// The viewport height those NDC were built against. Written under `lock`
    /// with them; draw recovers the shader cursor's pixels from it.
    private var scrollOffsetViewportHeight: Float = 0
    /// Last value `[main_visibility]` reported, so the line is a transition.
    private var lastWindowHiddenLogged = false

    /// Withhold the part of a following float's compensation that stands for
    /// scroll steps its own placement has not performed — or lend it the part
    /// its placement has already performed and the anchor has not landed yet.
    ///
    /// Called with `lock` held, from the frame's committed snapshot, because
    /// that is the only point where the placement this frame DRAWS and the
    /// counter describing it are the same commit. Built with the offsets
    /// instead, the counter is copied before the flush that publishes the
    /// placement and the snapshot is taken after it, so a float whose
    /// `win_float_pos` arrives a frame ahead of its anchor's `grid_scroll` is
    /// drawn with the debt reading zero — a whole 'mousescroll' step of jump,
    /// then the same jump back when the compensation lands.
    ///
    /// Both counters run from whenever their grid appeared, so the first frame
    /// a float is seen following fixes the zero they are compared against.
    ///
    /// The shader cursor is evaluated from the offsets this leaves, so the
    /// debt withheld from the cursor's grid reaches its effect too.
    private func applyFloatScrollDebt(to snapshot: inout [ScrollOffset]) {
        guard !scrollDebtAnchorRowsUp.isEmpty, scrollDebtCellHeightNDC > 0 else { return }
        for i in snapshot.indices {
            let debtRows = floatDebtRows(for: snapshot[i].grid_id, seeding: true)
            guard debtRows != 0 else { continue }
            // offset_y is NDC and negated against the pixel offset the view
            // built (see computeScrollOffset), so withholding pixels adds here.
            snapshot[i].offset_y += Float(debtRows) * (scrollDebtRowHeightNDC[snapshot[i].grid_id] ?? scrollDebtCellHeightNDC)
        }
    }

    /// The float debt of `gid` in rows. Caller holds `lock`. Only the draw
    /// seeds a baseline: the frame that first shows a float following defines
    /// its zero, and a reader arriving before it must not.
    private func floatDebtRows(for gid: Int32, seeding: Bool) -> Int32 {
        guard let anchorRowsUp = scrollDebtAnchorRowsUp[gid] else { return 0 }
        return Int32(clamping: floatDebtLedger.rows(
            gridId: Int64(gid),
            anchorGridId: scrollDebtAnchorGridId[gid] ?? 0,
            anchorRowsUp: Int(anchorRowsUp),
            placementRowsUp: layerPlacementRowsUp[Int64(gid)] ?? 0,
            seeding: seeding,
            surfaceId: Self.rootGridId,
            log: ZonvieCore.appLogEnabled ? { ZonvieCore.appLog($0) } : nil
        ))
    }

    /// How far each float that moves bodily with a scroll is drawn from its
    /// placement, in pixels, +y down: the followed offset plus its debt, the
    /// same two terms the draw applies. The pointer reads this so a press lands
    /// where the float is drawn; `hitTestGrid` knew only a grid's own offset,
    /// which a follower does not have. Not per frame: allocated per call.
    func drawnFollowerOffsetsPx() -> [Int64: CGFloat] {
        lock.lock()
        defer { lock.unlock() }
        guard scrollOffsetViewportHeight > 0 else { return [:] }
        var result: [Int64: CGFloat] = [:]
        for entry in scrollOffsetData where entry.move_all != 0 {
            let debtNDC = Float(floatDebtRows(for: entry.grid_id, seeding: false)) * (scrollDebtRowHeightNDC[entry.grid_id] ?? scrollDebtCellHeightNDC)
            let px = -(entry.offset_y + debtNDC) * scrollOffsetViewportHeight / 2
            if px.isFinite { result[Int64(entry.grid_id)] = CGFloat(px) }
        }
        return result
    }

    /// Every committed layer's paint rank, for the pointer, under one lock.
    func paintRanks() -> [Int64: Int] {
        lock.lock()
        defer { lock.unlock() }
        var ranks: [Int64: Int] = [:]
        for layer in committedSurfaceLayers where ranks[layer.gridId] == nil { ranks[layer.gridId] = layer.z }
        return ranks
    }

    /// Where the committed layout places `gridId`, for the pointer.
    func committedLayerOriginPx(_ gridId: Int64) -> simd_float2? {
        lock.lock()
        defer { lock.unlock() }
        return committedSurfaceLayers.first { $0.gridId == gridId }?.originPx
    }

    /// The per-grid fonts committed with the rows this surface draws, not
    /// the table the core thread publishes ahead of that commit. One lock
    /// hold per frame; the copy is COW, so it allocates nothing.
    func committedGridFontTable() -> [Int64: GridFontPx] {
        lock.lock()
        defer { lock.unlock() }
        return committedGridFonts
    }

    /// The layer's rows and columns in its own cells, as the hit test clamps by.
    func committedLayerCells(_ gridId: Int64) -> (rows: Int32, cols: Int32)? {
        lock.lock()
        defer { lock.unlock() }
        return committedSurfaceLayers.first { $0.gridId == gridId }.map { (Int32($0.rows), Int32($0.cols)) }
    }

    /// Scratch for commitFlush's per-layer merge; reused so the per-flush walk
    /// does not allocate.
    private var commitGridIdScratch: [Int64] = []
    /// Indices into `retainedSnapshot` belonging to the layer being drawn.
    private var retainedIndexScratch: [Int] = []
    /// The blit rectangles this frame's per-layer scroll copies were accepted
    /// for, in the shared back texture's pixel space. Filled back-to-front so a
    /// layer above one of them can refuse its own shift; kept for its capacity.
    private var acceptedBlitRectsPx: [(leftPx: Int, topPx: Int, rightPx: Int, bottomPx: Int)] = []
    // Dirty marks staged during the current flush bracket (guarded by `lock`;
    // written only on the core thread while isInFlush). A draw() interleaving
    // with a flush consumes pendingDirtyRows BEFORE commitFlush publishes the
    // matching vertices, redrawing them from the OLD committed set and losing
    // the marks; commitFlush re-publishes these so the next draw() picks up the
    // new content. Without an interleave the re-publish is an idempotent union.
    private var flushDirtyRows: IndexSet = IndexSet()
    private var flushDirtyRectPx: NSRect? = nil
    /// Two questions wear this one name, and the merged draw has to keep them
    /// apart.
    ///
    /// **"The back texture holds a frame worth loading"** — what the load-action
    /// and idle gates ask. That becomes true at *submit*, because command
    /// buffers on one queue are ordered and the next frame's `.load` sees this
    /// frame's output. ExternalGridView answers exactly that, and sets its own
    /// flag at submit.
    ///
    /// **"The window is on screen"** — what the deferred guifont flush and the
    /// blur shadow recalculation below ask. That is the GPU completion handler,
    /// which is where this one is set.
    ///
    /// Measured cost of answering the first question with the second: one extra
    /// `.clear` per app launch (one `presented=0` decision in a 50 s capture),
    /// so the conservative answer stays. Noted because the two are not the same
    /// question, and because `hasPresentedOnce` is also cleared on every back
    /// buffer resize — which re-arms the "first present" side effects below
    /// after a window resize. `markFirstPresentDone` has its own latch and is
    /// unaffected; the shadow recalculation does not.
    private var hasPresentedOnce: Bool = false
    /// Bumped by every reset of `hasPresentedOnce` that no clearing frame of
    /// this draw thread follows (a cell-metrics change, a submitted-but-not-
    /// presented bail). A completion only marks the surface presented when no
    /// such reset happened since its frame took its snapshot, so an in-flight
    /// frame cannot undo the reset. Protected by `lock`.
    private var presentedResetEpoch: UInt64 = 0

    /// Drop the presented latch so the next frame clears. Caller holds `lock`.
    private func invalidatePresentedLocked() {
        hasPresentedOnce = false
        presentedResetEpoch &+= 1
    }

    /// Previous on-glass presentation time (MTLDrawable.presentedTime, seconds).
    /// Written from presented handlers (Metal internal thread) under `lock`;
    /// only touched when logging is enabled, to measure true present cadence.
    private var lastPresentedTime: CFTimeInterval = 0

    // --- Persistent back buffer (for correct partial redraw) ---
    private var backBuffer: MTLTexture? = nil
    private var backBufferSize: CGSize = .zero

    /// Pixels between the drawable's left/right edges and the grid's (a
    /// translucent sidebar over the drawable). The grid and every pass up to
    /// the back buffer use the drawable minus both; only the final composite,
    /// and so the custom shader chain, spans the whole drawable. Under `lock`:
    /// the core thread reads the left one to place the shader cursor.
    private var gridInsetLeftPx: CGFloat = 0
    private var gridInsetRightPx: CGFloat = 0
    private var gridInsetTopPx: CGFloat = 0
    private var gridInsetBottomPx: CGFloat = 0
    /// Full-drawable texture the back buffer is composited into at the inset.
    private var insetPadTexture: MTLTexture?

    /// A rounded card the grid sits in, on a ground colour derived from the
    /// default background. Insets are from the drawable edges, in px.
    struct Island: Equatable {
        var leftPx: CGFloat, rightPx: CGFloat, topPx: CGFloat, bottomPx: CGFloat
        var radiusPx: CGFloat
    }
    /// Main thread only, like draw.
    private var island: Island?
    /// Ground colour cache keyed by the bg it was derived from: the OKLab
    /// shift is too costly to redo every frame.
    private var islandGroundForBg: (bg: UInt32, ground: UInt32)?

    /// Split islands' cards and pointer map as on_surface_cards gave them,
    /// grid-area pixels. Immutable, so a reader holds a reference past `lock`.
    final class SplitCards {
        let cards: [zonvie_card]
        let extentWPx: Int32
        let extentHPx: Int32
        let map: zonvie_split_map
        init(cards: [zonvie_card], extentWPx: Int32, extentHPx: Int32, map: zonvie_split_map) {
            self.cards = cards
            self.extentWPx = extentWPx
            self.extentHPx = extentHPx
            self.map = map
        }

        // The layout's conversions, each the core's own rule over `map`
        // (zonvie_split_map_*). Pure; any thread. Every pixel <-> cell and
        // drawable <-> grid size conversion of the main surface goes through
        // these, never through cell-size arithmetic.

        /// The grid 1 cell of grid-area pixel (`xPx`, `yPx`) by `rule`: the
        /// one place a pointer pixel picks between the core's two rules.
        /// They agree inside a window's grid, a statusline's or a full-width
        /// row's cells, and in the gap between two cards (the separator).
        func cellAt(xPx: Int32, yPx: Int32, rule: SplitCellRule) -> (row: Int32, col: Int32) {
            var row: Int32 = 0, col: Int32 = 0
            withUnsafePointer(to: map) {
                switch rule {
                case .hit: zonvie_split_map_hit_cell_at($0, xPx, yPx, &row, &col)
                case .position: zonvie_split_map_cell_at($0, xPx, yPx, &row, &col)
                }
            }
            return (row, col)
        }

        /// The drag a grid 1 press at grid-area pixel (`xPx`, `yPx`) begins
        /// (zonvie_split_map_drag_begin): kept until the release, it tells
        /// dragCellAt whether the press is on a divider.
        func dragBegin(xPx: Int32, yPx: Int32) -> zonvie_split_drag {
            var drag = zonvie_split_drag()
            withUnsafePointer(to: map) { zonvie_split_map_drag_begin($0, xPx, yPx, &drag) }
            return drag
        }

        /// The grid 1 cell a drag in progress, or its release, reports at
        /// grid-area pixel (`xPx`, `yPx`) (zonvie_split_map_drag_cell_at):
        /// a pressed divider moved by the pointer's travel in whole cells,
        /// any other cell the pixel's position.
        func dragCellAt(_ drag: zonvie_split_drag, xPx: Int32, yPx: Int32) -> (row: Int32, col: Int32) {
            var row: Int32 = 0, col: Int32 = 0
            withUnsafePointer(to: map) { map in
                withUnsafePointer(to: drag) { zonvie_split_map_drag_cell_at(map, $0, xPx, yPx, &row, &col) }
            }
            return (row, col)
        }

        /// The grid-area pixel to read split window `gridId`'s cell at for a
        /// pointer at (`xPx`, `yPx`), by the core's one rule
        /// (zonvie_split_map_window_pointer_px). `.hit` (a press, the wheel,
        /// a hover the hit test gave to the window): the pixel clamped into
        /// the window's grid. `.position` (a drag in the pressed window and
        /// its release): on the card's padding or stretched slack the grid's
        /// edge pixel, anywhere else the pixel itself, so past the card the
        /// rows and columns run on. Nil for a grid that is no window of the
        /// map (a float, grid 1): its cell is read at the pixel itself.
        func windowPointerPx(gridId: Int64, xPx: Int32, yPx: Int32, rule: SplitCellRule) -> (x: Int32, y: Int32)? {
            var x: Int32 = 0, y: Int32 = 0
            let coreRule: Int32
            switch rule {
            case .hit: coreRule = ZONVIE_SPLIT_POINTER_OWNED
            case .position: coreRule = ZONVIE_SPLIT_POINTER_DRAG
            }
            let ok = withUnsafePointer(to: map) { map in
                cards.withUnsafeBufferPointer {
                    zonvie_split_map_window_pointer_px(map, $0.baseAddress, $0.count, gridId, coreRule, xPx, yPx, &x, &y)
                }
            }
            return ok != 0 ? (x, y) : nil
        }

        /// Where cell (`row`, `col`) of `gridId` is drawn, grid-area pixels:
        /// a split window's own cell, or a grid 1 cell. Nil for any other
        /// grid (a float, the message grid), whose cells run on in plain
        /// cells from its layer's origin.
        func cellPx(gridId: Int64, row: Int32, col: Int32) -> (x: Int32, y: Int32)? {
            var x: Int32 = 0, y: Int32 = 0
            let ok = withUnsafePointer(to: map) { zonvie_split_map_cell_px($0, gridId, row, col, &x, &y) }
            return ok != 0 ? (x, y) : nil
        }

        /// The grid area (the size passed to zonvie_core_update_layout_px)
        /// to resize to for a grid 1 of `rows` x `cols` Neovim chose, from
        /// the area `wPx` x `hPx` it has now: an axis that already gives its
        /// count keeps its pixels, any other gets the smallest size for it
        /// (zonvie_split_map_resize_px). Nil for a map with no cell size.
        func resizePx(wPx: Int32, hPx: Int32, rows: UInt32, cols: UInt32) -> (w: Int32, h: Int32)? {
            var w: Int32 = 0, h: Int32 = 0
            let ok = withUnsafePointer(to: map) { zonvie_split_map_resize_px($0, wPx, hPx, rows, cols, &w, &h) }
            return ok != 0 ? (w, h) : nil
        }

        /// The grid 1 size the core asks for in a grid area of `wPx` x
        /// `hPx`; nil for a map with no cell size.
        func gridSize(wPx: Int32, hPx: Int32) -> (rows: UInt32, cols: UInt32)? {
            var rows: UInt32 = 0, cols: UInt32 = 0
            let ok = withUnsafePointer(to: map) { zonvie_split_map_grid_size($0, wPx, hPx, &rows, &cols) }
            return ok != 0 ? (rows, cols) : nil
        }

        /// The grid 1 size the core fits to a grid area of `wPx` x `hPx`
        /// before its first layout, when there is no map to ask: the editor
        /// card's, the margin and the padding on every side and no boundary
        /// (zonvie_core.h on_surface_cards, "no window yet"). The attach
        /// names this size, so Neovim's first grid is the one the core
        /// already fitted. Nil for a cell size that is not positive. Pure.
        static func editorCardGridSize(
            metrics: zonvie_split_islands_metrics, cellWPx: Int32, cellHPx: Int32, wPx: Int32, hPx: Int32
        ) -> (rows: UInt32, cols: UInt32)? {
            var map = zonvie_split_map()
            let side = metrics.margin_px + metrics.padding_px
            map.x.origin_px = side
            map.x.cell_px = cellWPx
            map.y.origin_px = side
            map.y.cell_px = cellHPx
            map.end_w_px = side
            map.end_h_px = side
            var rows: UInt32 = 0, cols: UInt32 = 0
            return zonvie_split_map_grid_size(&map, wPx, hPx, &rows, &cols) != 0 ? (rows, cols) : nil
        }
    }
    /// Staged by on_surface_cards; `.some(nil)` stages "no split layout".
    /// Kept through an aborted bracket: the core sends cards only when they
    /// change, so dropping them would lose them for good. Under `lock`.
    private var pendingSplitCards: SplitCards??
    /// The cards the committed frame is laid out by; nil without a split
    /// layout. Under `lock`.
    private var committedSplitCards: SplitCards?

    /// Stage the main surface's cards (core thread, inside the flush
    /// bracket); commitFlush promotes them with the layout they belong to.
    func setPendingSplitCards(_ cards: SplitCards?) {
        lock.lock()
        pendingSplitCards = .some(cards)
        lock.unlock()
    }

    /// The committed pointer map; nil without a split layout. Any thread.
    func committedSplitCardsSnapshot() -> SplitCards? {
        lock.lock()
        defer { lock.unlock() }
        return committedSplitCards
    }

    func setIsland(_ newIsland: Island?) {
        guard newIsland != island else { return }
        island = newIsland
        lock.lock()
        invalidatePresentedLocked()
        lock.unlock()
    }

    func setGridInsets(leftPx: CGFloat, rightPx: CGFloat, topPx: CGFloat, bottomPx: CGFloat) {
        lock.lock()
        let changed = gridInsetLeftPx != leftPx || gridInsetRightPx != rightPx || gridInsetTopPx != topPx
            || gridInsetBottomPx != bottomPx
        gridInsetLeftPx = leftPx
        gridInsetRightPx = rightPx
        gridInsetTopPx = topPx
        gridInsetBottomPx = bottomPx
        // A moved grid is a whole new composite: a frame with no dirty row
        // would present nothing and leave the grid at its old place.
        if changed { invalidatePresentedLocked() }
        lock.unlock()
        if changed {
            markAllRowsDirty()
            markAllLayersDirty()
        }
    }

    /// Height of the window chrome over the grid's top edge, in drawable px:
    /// window separators fade in across it. Main thread only, like draw.
    var separatorFadePx: Float = 0 {
        didSet {
            // The fade is baked into backTex rows; redraw them all.
            if separatorFadePx != oldValue { markAllRowsDirty() }
        }
    }

    var gridInsetsPx: (left: CGFloat, right: CGFloat, top: CGFloat) {
        lock.lock()
        defer { lock.unlock() }
        return (gridInsetLeftPx, gridInsetRightPx, gridInsetTopPx)
    }

    private var gridInsetsBottomPx: CGFloat {
        lock.lock()
        defer { lock.unlock() }
        return gridInsetBottomPx
    }

    /// The drawable minus the grid insets: the size the grid is laid out in.
    func gridDrawableSize(_ view: MTKView) -> CGSize {
        let inset = gridInsetsPx
        return CGSize(width: max(1, view.drawableSize.width - inset.left - inset.right),
                      height: max(1, view.drawableSize.height - inset.top - gridInsetsBottomPx))
    }
    private let scrollScratch = SurfaceScrollScratchTexture()

    // --- Blur transparency support ---
    private let blurEnabled: Bool

    // --- Post-process bloom (neon glow, Dual Kawase) ---
    // Pipelines and sampler are internal so ExternalGridView can share them.
    /// Attenuates extracted glow by a layer's background coverage, so a glyph
    /// behind an opaque layer does not bloom through it.
    let glowTextures = SurfaceGlowTextures()

    // Shadertoy-style uniforms block (160 bytes, std140). Populated per
    // draw into a local `zonvie_shader_uniforms` value and handed to the
    // pipeline via `setFragmentBytes(_:length:index:)`, so each MTKView
    // (main window, external grids, cmdline, popupmenu) gets its own
    // independent copy with no shared-buffer write race.
    /// Per-view shader timing state. Owned by each MTKView (main +
    /// each ExternalGridView), so iFrame / iTimeDelta / iFrameRate
    /// don't ping-pong with draw order across views that share the
    /// renderer. Cursor state stays on the renderer because it
    /// reflects "the cursor", which is global across views.
    /// Ping-pong render targets for multi-pass shader chains. Allocated
    /// only when pipelines.count > 1. Size matches backBufferSize.
    private let customShaderPong = SurfacePingPongTextures()
    /// iPrevFrame for this surface; allocated only while a loaded shader
    /// reads the edit inputs.
    private let customShaderFeedback = SurfaceFeedbackTextures()
    /// Main thread, between frames, when the active chain changed: the new
    /// chain's first frame must not read the old chain's output as iPrevFrame,
    /// and a frame with no dirty row must still present through the new chain.
    func activeShaderChainChanged() {
        customShaderFeedback.invalidate()
        lock.lock()
        invalidatePresentedLocked()
        lock.unlock()
    }
    private let customShaderRowOffset = SurfaceRowOffsetTexture()
    /// iBelowFloats for this surface, at the back buffer's extent, and its
    /// copy at the grid inset when the drawable is padded. Nil while no
    /// loaded shader reads it; remade only when the extent changes.
    private var belowFloatsTexture: MTLTexture?
    private var belowFloatsPadTexture: MTLTexture?
    /// The windows of this surface that draw through a chain of their own.
    /// Empty unless a window was assigned one. Draw thread only.
    private let windowChains = SurfaceWindowChains()
    /// What `windowChains` was last reconciled against: the committed
    /// layout, the shared chains and the surface cell. Draw thread only.
    private var windowChainSignature: (layout: UInt64, chains: UInt64, cellWidthPx: Int, cellHeightPx: Int) =
        (.max, .max, 0, 0)
    /// What the window-chain stage's passes of this frame draw with; set
    /// only while `windowChains.encodeStage` runs. Draw thread only.
    private var windowChainContext: (
        padOriginPx: simd_float2, padExtentPx: simd_float2, view: MTKView,
        cursorVertexBuffer: MTLBuffer?, surfaceRootRows: UInt32
    )?
    /// Advances with every replacement of `committedSurfaceLayers`. Under `lock`.
    private var committedLayoutRevision: UInt64 = 0
    /// Last cursor rect handed to a shader, so the log fires on change only.
    /// Per-surface, because each logs the rect IT hands its own shader.
    private var lastLoggedShaderCursor: (Float, Float, Float, Float) = (0, 0, 0, 0)
    /// Set by the pre-draw when the shader's cursor rect moved; consumed by
    /// this frame's idle gate. Draw thread only.
    private var shaderCursorMovedThisFrame = false

    /// `backBufferSize` is the LOGICAL size (the drawable's); the texture may
    /// be larger during a live resize (surfaceTextureCapacity).
    ///
    /// Returns true when the back buffer no longer holds a previous frame: a
    /// new texture is undefined, and a reused one is stale outside the old
    /// logical region. The frame that called owes a clear and every row, and
    /// has to be told, because the presented latch it snapshotted predates
    /// this call. A texture can be remade at an unchanged logical size (the
    /// spare capacity of a live resize given back), so the drawable's size
    /// changing is not the same question.
    private func ensureBackBuffer(drawableSize: CGSize, pixelFormat: MTLPixelFormat, inLiveResize: Bool) -> Bool {
        let capacity = surfaceTextureCapacity(current: backBuffer, logicalSize: drawableSize, inLiveResize: inLiveResize)
        let reallocate = backBuffer?.width != capacity.widthPx || backBuffer?.height != capacity.heightPx
        if !reallocate, backBufferSize == drawableSize { return false }

        let oldSize = backBufferSize
        let wasPresented = hasPresentedOnce

        if reallocate {
            let desc = makeSurfaceTextureDescriptor(
                size: CGSize(width: capacity.widthPx, height: capacity.heightPx),
                pixelFormat: pixelFormat,
                usage: [.renderTarget, .shaderRead]
            )
            backBuffer = shared.device.makeTexture(descriptor: desc)
        }
        // backBufferSize is read from updateCursorShaderStateFromVerts() on
        // the core/RPC thread (to convert cursor NDC coords to pixels) —
        // guard the write with `lock` so that read never sees a stale size
        // paired with a shader-cursor rect computed against a texture that
        // no longer matches it.
        lock.lock()
        backBufferSize = drawableSize
        // After resize, we must clear once: a new texture is undefined, and
        // a reused one is stale outside the old logical region.
        hasPresentedOnce = false
        lock.unlock()

        // DEBUG: Track backBuffer resize and hasPresentedOnce reset
        ZonvieCore.appLog("[DEBUG-RESIZE] ensureBackBuffer: oldSize=\(oldSize) newSize=\(drawableSize) capacity=\(capacity.widthPx)x\(capacity.heightPx) reallocated=\(reallocate) wasPresented=\(wasPresented) -> hasPresentedOnce=false")
        return true
    }

    init?(view: MTKView, collectsGpuPerfSamples: Bool = true) {
        self.collectsGpuPerfSamples = collectsGpuPerfSamples
        guard let dev = view.device else {
            ZonvieCore.appLog("[Renderer] init failed: MTKView.device is nil")
            return nil
        }
        self.retention = ScrollRetention(device: dev)
        guard let q = dev.makeCommandQueue() else {
            ZonvieCore.appLog("[Renderer] init failed: Failed to create command queue")
            return nil
        }
        self.queue = q
        // Sized once so a new layer grid's first submit never rehashes the
        // dictionary while a frame holds references into it.
        layerDrawStates.reserveCapacity(64)

        // Initial font: walk the config's candidate list (parsed from
        // [font] family using guifont syntax) and pick the first family
        // available on the system. Falls back to Menlo if nothing in
        // the list resolves. The actual `setFont` we run here only
        // primes the atlas; if nvim later sends a `guifont` payload,
        // onGuiFont takes over with its own fallback walk.
        let configSize = ZonvieConfig.shared.font.size > 0 ? ZonvieConfig.shared.font.size : 14.0
        let configCandidates = ZonvieConfig.shared.font.candidates
        let sizeExplicit = ZonvieConfig.shared.font.sizeExplicit
        var pickedName: String
        var pickedSize: Double
        if let picked = ZonvieConfig.pickFirstAvailable(from: configCandidates, skipLogPrefix: "[Renderer] init:") {
            pickedName = picked.name
            pickedSize = sizeExplicit ? configSize : picked.size
        } else {
            // Reached only when the core formatter failed (OOM) and the
            // candidate list is empty, OR none of the listed families
            // are installed. Fall back to whatever single name the
            // back-compat `family` field still carries (Menlo by
            // default), at the configured size.
            pickedName = ZonvieConfig.shared.font.family.isEmpty ? "Menlo" : ZonvieConfig.shared.font.family
            pickedSize = configSize
        }
        let initialFont = pickedName
        let initialSize = pickedSize
        ZonvieCore.appLog("[Renderer] init: initial font='\(initialFont)' size=\(initialSize) (from \(configCandidates.count) candidate(s))")

        // Pull the configured atlas size up-front so GlyphAtlas allocates at the
        // right dimensions immediately, instead of recreating when
        // zonvie_core_set_atlas_size lands during nvim bring-up. The 1024 lower
        // bound matches Config validation.
        let configuredAtlasSize = max(1024, ZonvieConfig.shared.performance.atlasSize)
        guard let builtAtlas = GlyphAtlas(device: dev, fontName: initialFont, pointSize: CGFloat(initialSize), atlasSize: configuredAtlasSize) else {
            ZonvieCore.appLog("[Renderer] init failed: GlyphAtlas init failed")
            return nil
        }
        self.shared = SharedRenderResources(device: dev, atlas: builtAtlas)
        self.blurEnabled = ZonvieConfig.shared.blurEnabled

        super.init()

        ZonvieCore.appLog("[Renderer] init: blurEnabled=\(blurEnabled) ZonvieConfig.shared.blurEnabled=\(ZonvieConfig.shared.blurEnabled) backgroundAlpha=\(ZonvieConfig.shared.backgroundAlpha)")

        // Defer pipeline building to first draw to avoid XPC errors during init
        // when multiple instances start simultaneously
        self.viewForPipeline = view
        shared.buildSampler()
    }

    // MARK: - Triple Buffer Flush Bracket

    /// Called from ZonvieCore.beginMainFlushIfNeeded (core thread).
    ///
    /// The flush bracket, stage by stage, against `ExternalGridView`'s. The
    /// two are not one implementation on purpose: the shared parts
    /// (`pickFreeBufferSetIndex`, `syncSurfaceWriteSetRowState`, the atlas
    /// transaction on `shared`) already are, and what is left differs in
    /// what each surface's root grid IS (see `prepareLayerGridsForWrite`).
    ///
    /// | stage | this surface | ExternalGridView |
    /// |---|---|---|
    /// | begin | drop while row capacity provisions; `retention.beginFlush`; drop the staged shader cursor; reseed the cursor owner | same drop; font generation; `bracketStagedGrids` |
    /// | first row write | `prepareMainWriteState`: pick set, sync rows, `prepareLayerGridsForWrite` | `prepareRowWriteState`: pick set, copy each layer grid's row state, `retention.beginFlush`, capture retained rows, sync rows |
    /// | abort | `endBracketWithoutPublishing`, from `abortFlush` | `cancelFlush` |
    /// | commit | retained rows published; `pendingCursorOnlyCommit` | font generation verdict; `layoutContracted` |
    ///
    /// `retention.beginFlush` sits at begin here and at the first row write
    /// there because of where each surface CAPTURES: this surface captures on
    /// the grid_scroll callback, which can arrive before any row write, so the
    /// discard has to precede the whole bracket; the external surface captures
    /// in `prepareRowWriteState`, right before the sync overwrites the rows it
    /// copies from, and discards just ahead of that. A cursor-only bracket
    /// therefore discards here and not there.
    ///
    /// The bracket opens lazily, on the surface's first write of a flush, as
    /// the external one does (`ZonvieCore.beginMainFlushIfNeeded`); a flush
    /// that touches only external windows leaves this surface alone. The atlas
    /// transaction is the flush's, opened by `beginAtlasTransaction` before
    /// any surface joins. Returns false when the bracket is refused.
    func beginFlush() -> Bool {
        lock.lock()
        if rowCapacity.blocksDraw {
            lock.unlock()
            ZonvieCore.appLog("[Renderer] beginFlush: waiting for row capacity provisioning")
            return false
        }
        bracketOpen = true
        lock.unlock()
        isInFlush = true
        mainWritePrepared = false
        cursorWritePrepared = false
        // Discard any retention staged by a bracket that aborted instead of
        // committing; publication only ever happens from this bracket's own
        // commitFlush.
        if Self.smoothScrollEnabled {
            retention.beginFlush()
            lock.lock()
            stagedSmoothScrollSeeds.removeAll(keepingCapacity: true)
            lock.unlock()
        }
        flushChangedMainRows.removeAll()
        flushHasStructuralMainChange = false
        layerGridsPreparedThisFlush = false
        // Begin owns this, not the terminators: a bracket that ended without
        // publishing once leaked a stale `true` into the next one and gave it
        // a `lastCommitTime` it had not earned. ExternalGridView clears its
        // `flushHadContent` at begin for the same reason.
        flushHadLayerWork = false
        if ZonvieCore.appLogEnabled {
            perfRowSubmitNs = 0
            perfRowSubmitCalls = 0
            perfRowSubmitVerts = 0
        }

        // Snapshot the row source, but defer all O(rows) COW preparation until
        // the first main/row/scroll mutation. Cursor-only and no-op flushes do
        // not touch the large row metadata arrays.
        lock.lock()
        flushDirtyRows.removeAll()
        flushDirtyRectPx = nil
        flushSourceSetIndex = committedSetIndex
        // Re-seed the pending cursor owner from the committed one, as
        // ExternalGridView.beginFlush does. abortFlush restores it too; this
        // keeps any bracket that did not publish from carrying a stale owner
        // into the retry, where the `count != 0 || pending == id` guards would
        // drop the true owner's cursor clear and leave a cursor drawn where it
        // no longer is.
        cursorOwner.restoreStagedFromCommitted()
        // Steps no longer replayed still moved their grids' content.
        bracketSourceShift.removeAll(keepingCapacity: true)
        for (id, rows) in pendingRetentionReplay.leadShift { bracketSourceShift[id] = rows }
        bracketStagedGrids.removeAll(keepingCapacity: true)
        let retentionReplay = Self.smoothScrollEnabled ? pendingRetentionReplay.steps : []
        lock.unlock()

        // Re-stage the steps of any bracket that aborted after the core had
        // already handed over its grid_scroll. The source set is the same one
        // those captures read, because an aborted bracket does not commit.
        for step in retentionReplay {
            captureRetainedRowForGridScroll(
                gridId: step.gridId,
                rowsDelta: step.rowsDelta,
                replaying: true,
                shiftOnly: !step.capturable
            )
        }

        return true
    }

    /// Whether this surface joined the current flush.
    var isFlushOpen: Bool { isInFlush }

    /// Open the flush's atlas upload transaction, once per flush and before
    /// any surface joins. It belongs to the flush, not to this surface, but
    /// it must ride this surface's queue: see `beginFlushTransaction`.
    func beginAtlasTransaction() -> SharedRenderResources.FlushTransactionBegin {
        let perfEnabled = ZonvieCore.appLogEnabled
        let result = shared.beginFlushTransaction(queue: queue, perfEnabled: perfEnabled)
        if perfEnabled, case .opened(let opened) = result {
            ZonvieCore.appLogPerf(
                "[perf] begin_flush_prepare lazyRows=true atlasDidBlit=\(opened.didBlit) atlasDidCpuSync=\(opened.didCpuSync) atlasNeedsCoreInvalidation=\(opened.needsCoreInvalidation) atlasSyncedWasRecreate=\(opened.syncedWasRecreate) atlasPrepareUs=\(String(format: "%.1f", opened.prepareUs)) atlasCommitUs=\(String(format: "%.1f", opened.commitUs))"
            )
        }
        return result
    }

    /// A flush this surface did not join still published the atlas texture:
    /// draw from it, as a joined commit would. The texture swapped out becomes
    /// the back one, which the next flush writes.
    func adoptPublishedAtlas(_ texture: MTLTexture?) {
        lock.lock()
        committedAtlasTexture = texture
        lock.unlock()
    }

    /// Lazily prepare the large row/main state on the first mutation in a
    /// flush. Cursor-only, atlas-only, and no-op flushes never call this.
    @discardableResult
    private func prepareMainWriteState() -> Bool {
        if mainWritePrepared { return true }
        guard isInFlush else { return false }

        lock.lock()
        let picked = pickFreeBufferSetIndex(
            count: 3,
            committedIndex: flushSourceSetIndex,
            gpuInFlightCount: gpuInFlightCount
        )
        if picked == -1 {
            let inf = gpuInFlightCount
            lock.unlock()
            flushFailed = true
            ZonvieCore.appLog("[WARNING] prepareMainWriteState: no free row set committed=\(flushSourceSetIndex) gpuInFlight=[\(inf[0]),\(inf[1]),\(inf[2])]")
            return false
        }
        writeSetIndex = picked
        lock.unlock()

        let started = ZonvieCore.appLogEnabled ? CFAbsoluteTimeGetCurrent() : 0
        let src = bufferSets[flushSourceSetIndex]
        let dst = bufferSets[picked]
        let sync = mainRowSync.sync(from: src, to: dst, index: picked, maxRowBuffers: maxRowBuffers)

        mainWritePrepared = true
        // The write set is two rotations old for every grid, so carry each
        // layer's rows forward: a flush that rewrites only the root must not
        // publish a set whose layers are stale or empty.
        prepareLayerGridsForWrite()

        if ZonvieCore.appLogEnabled {
            let elapsedUs = (CFAbsoluteTimeGetCurrent() - started) * 1_000_000
            ZonvieCore.appLogPerf("[perf] lazy_main_prepare src=\(flushSourceSetIndex) dst=\(picked) mode=\(sync.mode) syncedRows=\(sync.syncedRows) totalRows=\(src.rowState.buffers.count) us=\(String(format: "%.1f", elapsedUs))")
        }
        return true
    }

    /// Reserve a small cursor slot independently from the row triple. Cursor
    /// callbacks fully replace cursor content, so no committed-state copy is
    /// needed before writing the chosen non-in-flight slot.
    @discardableResult
    private func prepareCursorWriteState() -> Bool {
        if cursorWritePrepared { return true }
        guard isInFlush else { return false }

        lock.lock()
        let picked = pickFreeBufferSetIndex(
            count: 3,
            committedIndex: committedCursorSetIndex,
            gpuInFlightCount: cursorGpuInFlightCount
        )
        if picked == -1 {
            let inf = cursorGpuInFlightCount
            lock.unlock()
            flushFailed = true
            ZonvieCore.appLog("[WARNING] prepareCursorWriteState: no free cursor set committed=\(committedCursorSetIndex) gpuInFlight=[\(inf[0]),\(inf[1]),\(inf[2])]")
            return false
        }
        cursorWriteSetIndex = picked
        lock.unlock()
        cursorWritePrepared = true
        return true
    }

    /// Called when the flush this surface joined is cancelled. Clears
    /// isInFlush so commitFlush becomes a no-op, preventing stale vertices
    /// from being published. No-op for a surface that did not join.
    /// Put this surface's bracket back without publishing. The atlas
    /// transaction is NOT closed here: it belongs to the flush, not to a
    /// surface, and `ZonvieCore` closes it once for every surface.
    func abortFlush() {
        guard isInFlush else { return }
        endBracketWithoutPublishing()
    }

    /// Put the surface back as an unpublished bracket found it. Reached only
    /// through `abortFlush`, which is also how `ZonvieCore` ends a bracket
    /// whose atlas transaction could not close.
    private func endBracketWithoutPublishing() {
        if mainWritePrepared { mainRowSync.abandon(writeSetIndex) }
        flushChangedMainRows.removeAll()
        flushHasStructuralMainChange = false
        // Drop every layer's staged dirty marks: the core re-dirties the grid
        // and resends its rows on the retry. The write sets' stale pendingScroll
        // needs no cleanup here — the next bracket's prepareLayerGridsForWrite
        // copies fresh row state over each layer set, and that copy resets it.
        lock.lock()
        for state in layerDrawStates.values {
            state.flushDirtyRows.removeAll()
        }
        pendingSurfaceLayers = nil
        cursorOwner.restoreStagedFromCommitted()
        lock.unlock()
        flushHadLayerWork = false
        mainWritePrepared = false
        cursorWritePrepared = false
        isInFlush = false
        closeBracketFlag()
    }

    /// Called from on_flush_end callback (core thread, grid_mu held).
    /// Atomically makes the write set the new committed set for draw().
    /// drawableW/drawableH are the core's layout at flush time, read via
    /// zonvie_core_get_layout while grid_mu is still held — this guarantees
    /// the values match the NDC coordinates in the committed vertices.
    @discardableResult
    /// Publish this bracket. `publishedAtlasTexture` is the front texture the
    /// flush's transaction swapped in — the caller closed the transaction
    /// before calling this, for every surface at once, because a surface that
    /// published UVs against an unswapped texture would sample the wrong
    /// glyphs.
    func commitFlush(
        drawableW: UInt32,
        drawableH: UInt32,
        publishedAtlasTexture: MTLTexture?,
        defaultBgRGB: UInt32,
        hscroll: SurfaceHScrollCommitInputs? = nil
    ) -> Bool {
        guard isInFlush else { return false }  // Flush was dropped or aborted
        FrameTracer.trace(.commitFlush)

        // Atomically commit atlas (swap if modified) and snapshot front texture.
        // An in-flight back-sync is polled, never waited on under grid_mu.
        let didMainWrite = mainWritePrepared
        let didCursorWrite = cursorWritePrepared
        let ws = writeSetIndex
        let mainLayoutContracted = didMainWrite
            && (bufferSets[flushSourceSetIndex].knownTotalRows > bufferSets[ws].knownTotalRows
                || bufferSets[flushSourceSetIndex].knownTotalCols > bufferSets[ws].knownTotalCols)
        // Grid ids for the per-layer merge below, taken before `lock`: the
        // registry has its own lock and the established order is
        // lock -> registryLock, so read the list outside that nesting.
        gridBuffers.copyGridIds(into: &commitGridIdScratch)
        if didMainWrite, let hscroll {
            hscrollEases.stageShifts(hscroll, gridIds: commitGridIdScratch)
        }
        lock.lock()
        // The text the published rows show, under the lock a draw snapshots
        // rows and syncs the text texture with, so no frame pairs this
        // flush's rows with the previous flush's text or the reverse.
        shared.cellText.commit(grid: 1)
        let mainLayoutChanged = didMainWrite
            && (mainRowStateDrawableW != drawableW || mainRowStateDrawableH != drawableH)
        // The background the viewport edges and scroll gaps clear to lands
        // with the rows it belongs to. Set after the commit, a draw in between
        // took the new rows with the old colour and kept it, the commit's
        // revision already spent.
        let bgChanged = surfaceBgRGB != defaultBgRGB
        surfaceBgRGB = defaultBgRGB
        // A `.load` would keep the old colour at the viewport edges; force
        // the clear, as the external surface does.
        if bgChanged { bgClearPending = true }
        // A bracket that joined for a layout or scroll callback may still
        // have landed nothing, and a new revision would be a frame this
        // surface cannot skip. An atlas swap is not a landing either: the new
        // texture keeps every glyph the committed UVs name, and the next frame
        // that has work reads it.
        let bracketLanded = didMainWrite || didCursorWrite || flushHadLayerWork
            || pendingSurfaceLayers != nil
            || pendingSplitCards != nil
            || !flushDirtyRows.isEmpty || flushDirtyRectPx != nil
            || bgChanged
        if didMainWrite {
            // draw() marks only the committed set, so a write set that differs
            // from it was never read by the GPU while this flush filled it.
            assert(writeSetIndex != committedSetIndex, "flush wrote into the committed row set")
            assert(gpuInFlightCount[writeSetIndex] == 0, "flush wrote into a row set the GPU is reading")
            // The sideways eases take the outgoing rows from the source
            // set, which this flush left as it was drawn.
            if let hscroll {
                let fonts = shared.flushGridFonts()
                let surfaceCell = (width: Int(max(1, shared.cellWidthPx.rounded(.up))),
                                   height: Int(max(1, shared.cellHeightPx.rounded(.up))))
                hscrollEases.commit(
                    hscroll,
                    gridBuffers: gridBuffers,
                    sourceSetIndex: flushSourceSetIndex,
                    writeSetIndex: ws,
                    rowsShifted: { (self.bracketSourceShift[$0] ?? 0) != 0 || self.bracketStagedGrids.contains($0) },
                    cellPx: { id in
                        fonts[id].map { (width: Int($0.cellWidthPx), height: Int($0.cellHeightPx)) } ?? surfaceCell
                    },
                    device: shared.device,
                    surfaceId: Self.rootGridId
                )
            }
            committedSetIndex = writeSetIndex
        }
        if didCursorWrite {
            assert(cursorWriteSetIndex != committedCursorSetIndex, "flush wrote into the committed cursor slot")
            assert(cursorGpuInFlightCount[cursorWriteSetIndex] == 0, "flush wrote into a cursor slot the GPU is reading")
            committedCursorSetIndex = cursorWriteSetIndex
        }
        // Layers and the vertices they place become visible together.
        committedGridFonts = shared.flushGridFonts()
        if let staged = pendingSurfaceLayers {
            // A layer that is new, or that moved or changed size, cannot reuse
            // anything the back texture holds for it: its rows are somewhere
            // else now, and a shift computed for the old rectangle would move
            // the wrong pixels.
            accumulateSurfaceLayerPlacementTravel(
                staged: staged,
                committed: committedSurfaceLayers,
                rootGridId: Self.rootGridId,
                rowHeightPx: { shared.rowHeightPx($0) },
                into: &layerPlacementRowsUp
            )
            // The pixels a move, resize, restack or removal exposes are this
            // surface's to repaint (SurfaceDamageBands.addPlacementChanges),
            // so a placement change alone is work for the next frame.
            if surfaceLayerPlacementChanged(staged: staged, committed: committedSurfaceLayers) {
                layoutDamagePending = true
            }
            for layer in staged where layer.gridId != Self.rootGridId {
                let previous = committedSurfaceLayers.first { $0.gridId == layer.gridId }
                guard let state = layerDrawStates[layer.gridId] else { continue }
                let unchanged = previous.map {
                    $0.originPx == layer.originPx && $0.rows == layer.rows && $0.cols == layer.cols
                } ?? false
                if !unchanged {
                    state.needsFullRedraw = true
                    state.pendingScrollAccum = nil
                }
            }
            committedSurfaceLayers = staged
            committedLayoutRevision &+= 1
            pendingSurfaceLayers = nil
            pruneSurfaceLayerLedger(&layerPlacementRowsUp, to: staged)
            floatDebtLedger.prune(to: staged)
        }
        if let staged = pendingSplitCards {
            // New cards move what is drawn where in the back texture and
            // leave pixels no pass rewrites: the next frame clears and
            // redraws everything.
            committedSplitCards = staged
            pendingSplitCards = nil
            bgClearPending = true
        }
        if didCursorWrite {
            cursorOwner.commit()
        }
        committedExtent.commit(width: drawableW, height: drawableH)
        committedAtlasTexture = publishedAtlasTexture  // same lock as vertex state
        // Publish this bracket's smooth-scroll retention together with the
        // vertices it belongs to: a retained row shown against pre-scroll
        // content would draw the same line twice.
        let retentionLanded = retention.commit()
        if retentionLanded {
            smoothScrollSeeds.append(contentsOf: stagedSmoothScrollSeeds)
            stagedSmoothScrollSeeds.removeAll(keepingCapacity: true)
        }
        // These steps reached the screen, so there is nothing left to replay.
        pendingRetentionReplay.removeAll()
        shared.shaderCursor.publishCommitTail(
            committedBy: self,
            publishScrollClears: { onCommitPublished?() },
            commitRevision: &commitRevision,
            bumpRevision: bracketLanded || retentionLanded
        )
        let rev = commitRevision
        serviceSurfaceRowStorageRetirement(
            bufferSets: bufferSets,
            gpuInFlightCount: gpuInFlightCount,
            committedSetIndex: committedSetIndex,
            layoutContracted: mainLayoutContracted,
            state: &rowStorageRetirement
        )
        // Merge each layer grid's staged shift into its own accumulator and
        // publish this bracket's dirty marks. Under `lock` and after
        // committedSetIndex was updated, so draw() never sees a scroll delta
        // that precedes its vertices, and an interleaving draw that already
        // consumed pendingDirtyRows gets those rows back.
        for gridId in commitGridIdScratch where gridId != Self.rootGridId {
            guard let state = layerDrawStates[gridId] else { continue }
            // Before flushDirtyRows is merged in: those were shifted as they
            // were made.
            if didMainWrite, let sets = gridBuffers.existingSets(for: gridId) {
                publishStagedSurfaceScroll(sets[ws], into: &state.pendingScrollAccum,
                                           dirtyRows: &state.pendingDirtyRows)
            }
            if !state.flushDirtyRows.isEmpty {
                state.pendingDirtyRows.formUnion(state.flushDirtyRows)
                state.flushDirtyRows.removeAll()
            }
        }
        // Re-publish dirty marks staged during this flush. A draw() that
        // interleaved with the flush consumed pendingDirtyRows and redrew
        // those rows from the PREVIOUS committed set; without this the rows
        // committed here would never be drawn (and lastCommitTime below
        // would not be updated). Idempotent when no draw() interleaved.
        pendingDirtyRows.formUnion(flushDirtyRows)
        pendingRootContentRows.formUnion(flushDirtyRows)
        if let staged = flushDirtyRectPx {
            pendingDirtyRectPx = pendingDirtyRectPx?.union(staged) ?? staged
        }
        flushDirtyRows.removeAll()
        flushDirtyRectPx = nil
        // Read the pending sets AFTER this bracket folded into them: a cursor
        // commit that arrives while a content commit still waits for a draw is
        // not a cursor-only frame, and treating it as one loses those rows.
        // A bracket that landed nothing leaves the verdict to the one that did:
        // an external-only flush between a cursor move and the draw turned the
        // cursor-only frame into a full main pass. A background change repaints
        // every edge the main pass clears.
        if bracketLanded || retentionLanded {
            pendingCursorOnlyCommit = didCursorWrite
                && !didMainWrite
                && !flushHadLayerWork
                && !bgChanged
                && pendingDirtyRows.isEmpty
                && pendingDirtyRectPx == nil
        }
        // Only update lastCommitTime when there are pending visual changes
        // (dirty rows, dirty rect, or a layer's rows/shift). Empty flushes
        // should not prevent the draw loop from deactivating.
        if !pendingDirtyRows.isEmpty || pendingDirtyRectPx != nil || flushHadLayerWork {
            lastCommitTime = mach_absolute_time()
        }
        lock.unlock()
        flushHadLayerWork = false

        if didMainWrite {
            mainRowSync.recordCommit(
                committedIndex: ws,
                rows: flushChangedMainRows.rows.lazy.map(Int.init),
                structural: flushHasStructuralMainChange || mainLayoutChanged
            )
            mainRowStateDrawableW = drawableW
            mainRowStateDrawableH = drawableH
        }
        flushChangedMainRows.removeAll()
        flushHasStructuralMainChange = false
        mainWritePrepared = false
        cursorWritePrepared = false
        isInFlush = false
        closeBracketFlag()
        if ZonvieCore.appLogEnabled, didMainWrite {
            let bs = bufferSets[ws]
            let rowCount = bs.rowState.buffers.count
            var totalVerts = 0
            for i in 0..<rowCount {
                totalVerts += bs.rowState.counts[i]
            }
            ZonvieCore.appLogScrollMode("[scroll_debug] commitFlush set=\(ws) rows=\(rowCount) totalVerts=\(totalVerts) rev=\(rev)")
            // Aggregate Swift-side row submit cost (memcpy + slot remap) for this flush.
            ZonvieCore.appLogPerf("[perf] row_submit calls=\(perfRowSubmitCalls) verts=\(perfRowSubmitVerts) ns=\(perfRowSubmitNs)")
        }
        return true
    }

    /// Returns true if a flush was committed within the given time window.
    /// Used by the draw loop idle detector to avoid premature deactivation
    /// when flushes complete between vsync intervals.
    func hadRecentCommit(withinNs: UInt64) -> Bool {
        lock.lock()
        let t = lastCommitTime
        lock.unlock()
        return surfaceHadRecentCommit(lastCommitTime: t, withinNs: withinNs)
    }


    /// Compute the cursor bounding rectangle and color from its raw
    /// vertex data (grid-local pixels + straight RGBA) and forward the
    /// result into the Ghostty cursor uniform state. Cheap — scans at
    /// most ~12 vertices. Called from the vertex-submit path so the
    /// next shader draw picks up the new iCurrentCursor /
    /// iTimeCursorChange immediately.
    private func updateCursorShaderStateFromVerts(cursorPtr: UnsafeRawPointer, cursorCount: Int) {
        guard cursorCount > 0 else { return }
        let verts = cursorPtr.bindMemory(to: Vertex.self, capacity: cursorCount)
        // Positions are grid-local pixels with y down, but the cursor uniforms
        // the shader reads are screen space, so every layer but the root needs
        // its origin added — otherwise the effect stays at the top-left window
        // whichever split the cursor is in.
        // The same resolve the cursor body is placed with; this used to be a
        // third scan of the layer list, with its own fallback.
        let cursorGridId = verts[0].grid_id
        let layerOriginPx = resolveSurfaceCursorPlacement(
            ownerGridId: cursorGridId,
            rootGridId: Self.rootGridId,
            layers: pendingSurfaceLayers ?? committedSurfaceLayers
        ).originPx
        // backBufferSize is written under `lock` by ensureBackBuffer() (main
        // thread); read it under the same lock here since this runs on the
        // core/RPC thread and a resize can race with this cursor update.
        let (bufW, bufH, insetPx, insetTopPx): (CGFloat, CGFloat, CGFloat, CGFloat) = {
            lock.lock()
            defer { lock.unlock() }
            return (backBufferSize.width, backBufferSize.height, gridInsetLeftPx, gridInsetTopPx)
        }()
        // Before the first ensureBackBuffer() call, backBufferSize is still
        // .zero — skip computing nonsensical (0,0,0,0) cursor-shader uniforms;
        // the next call (once a real size is known) will compute correctly.
        guard bufW > 0, bufH > 0 else { return }
        // The core's bounds, with the origin folded in: the same rectangle
        // the Windows driver hands its shader and its damage from.
        var rect = zonvie_cursor_rect()
        guard zonvie_core_cursor_rect(
            cursorPtr.assumingMemoryBound(to: zonvie_vertex.self),
            cursorCount,
            layerOriginPx.x,
            layerOriginPx.y,
            &rect
        ) else { return }
        // Ghostty's cursor shaders treat iCurrentCursor.y as the BOTTOM
        // edge of the cursor rect (center = y - h/2, rect = y-h..y).
        // Pass bottom-edge so the SDF renders over the actual cursor.
        let c0 = verts[0].color
        // The shader runs over the whole drawable, the grid starts at the inset.
        let shaderLeft = rect.left + Float(insetPx)
        shared.shaderCursor.stage(
            rect: (shaderLeft, rect.bottom + Float(insetTopPx), rect.right - rect.left, rect.bottom - rect.top),
            color: (c0.x, c0.y, c0.z, c0.w),
            gridId: verts[0].grid_id,
            by: self
        )
    }

    func setLineSpace(px: Int32) {
        // Kept signed: cellHeightPx floors the row height that results.
        shared.setLineSpace(px: px)
    }


    /// Update scroll offsets for smooth scrolling.
    /// Scroll offset info for a grid (includes margin info)
    struct ScrollOffsetInfo {
        var gridId: Int64
        var offsetYPx: Float       // Pixel offset (scroll delta)
        var gridTopYNDC: Float     // Grid's top Y in NDC
        var gridRows: Int32        // Total rows in grid
        var marginTop: Int32       // Margin rows at top (not scrollable)
        var marginBottom: Int32    // Margin rows at bottom (not scrollable)
        // When false, the fragment shader does not clip scrolled content to the
        // grid's own bounds. Used for float windows that must translate bodily
        // (frame + content) by the underlying window's sub-cell scroll offset,
        // rather than scroll their content within a fixed frame.
        var clipToContent: Bool = true
        // The scrolled grid's paint rank on the surface's layer list (0 =
        // root). The fixed-float guard only discards this grid's scrolled
        // content under fixed floats ranked STRICTLY higher, so a float
        // scrolling above its own backdrop keeps drawing. The main surface
        // writes it at draw (rankOffsets).
        var zindex: Int32 = 0
        // Rows the anchor this float follows has landed, for the float debt
        // (see applyFloatScrollDebt). Non-nil only for a following float, and
        // raw rather than differenced: the other half of the subtraction is
        // only readable under this renderer's lock, so the subtraction itself
        // has to happen there.
        var debtAnchorRowsUp: Int32? = nil
        // The grid those rows were counted on, which can change from frame to
        // frame for an editor-anchored float (see floatDebtBaselineFollowing).
        var debtAnchorGridId: Int64 = 0
        // The grid's own row height when it is drawn in its own font; 0 =
        // the surface cell height. The content clip and the band coverage
        // are measured in it.
        var rowHeightPx: Float = 0
        // That grid's clip box height (on_grid_font extent_h_px). gridRows is
        // its footprint in SURFACE cells, so the content bottom comes from
        // here, not from gridRows x rowHeightPx.
        var extentHeightPx: Float = 0
    }

    /// draw()'s cell-snapped viewport height: the committed extent, else the
    /// live drawable height.
    func committedViewportHeightPx(liveHeight: UInt32, cellHi: UInt32) -> UInt32 {
        lock.lock()
        let height = committedExtent.resolved(liveWidth: 1, liveHeight: liveHeight).height
        lock.unlock()
        return (height / cellHi) * cellHi
    }

    /// - Parameters:
    ///   - offsets: Array of ScrollOffsetInfo with margin data
    ///   - drawableHeight: Viewport height for NDC conversion (committedViewportHeightPx)
    ///   - cellHeightPx: Cell height in pixels
    func updateScrollOffsets(_ offsets: [ScrollOffsetInfo], drawableHeight: Float, cellHeightPx: Float) {
        // Convert pixel offsets to NDC
        // NDC Y: -1 (bottom) to +1 (top), so 2.0 units = drawableHeight pixels
        // Scrolling down (positive pixel offset) should move content up (negative NDC offset)
        let scale: Float = drawableHeight > 0 ? 2.0 / drawableHeight : 0
        let cellHeightNDC: Float = cellHeightPx * scale

        let count = offsets.count
        ZonvieCore.appLog("[renderer] updateScrollOffsets: count=\(count) drawableHeight=\(drawableHeight)")

        lock.lock()
        defer { lock.unlock() }

        // Reuse scrollOffsetData's own storage (removeAll + append) instead
        // of building a fresh array via offsets.map and assigning it: this
        // only allocates when draw(in:)'s scrollSnapshot from an in-flight
        // frame still holds this buffer's previous storage (a genuine,
        // unavoidable thread-safety copy), not unconditionally on every
        // scrolled frame.
        scrollOffsetData.removeAll(keepingCapacity: true)
        scrollOffsetData.reserveCapacity(offsets.count)
        scrollDebtAnchorRowsUp.removeAll(keepingCapacity: true)
        scrollDebtAnchorGridId.removeAll(keepingCapacity: true)
        scrollDebtRowHeightNDC.removeAll(keepingCapacity: true)
        scrollDebtCellHeightNDC = cellHeightNDC
        scrollOffsetViewportHeight = drawableHeight
        for info in offsets {
            if let anchorRowsUp = info.debtAnchorRowsUp {
                scrollDebtAnchorRowsUp[Int32(clamping: info.gridId)] = anchorRowsUp
                scrollDebtAnchorGridId[Int32(clamping: info.gridId)] = info.debtAnchorGridId
                scrollDebtRowHeightNDC[Int32(clamping: info.gridId)] = shared.rowHeightPx(info.debtAnchorGridId) * scale
            }
            scrollOffsetData.append(Self.computeScrollOffset(
                info: info,
                viewportHeight: drawableHeight,
                cellHeightPx: cellHeightPx
            ))
        }
        // Shaders.metal uses binary search for the per-vertex grid lookup.
        // Sort the renderer-owned buffer after conversion so every draw pass
        // (main, extract, and cursor) observes the same ordering contract.
        scrollOffsetData.sort { $0.grid_id < $1.grid_id }

        // Prune before the pin decision below, so `coversBand` is asked about
        // rows this frame will actually draw. `draw(in:)` applies the same rule
        // again on the frames this function does not run at all — which is
        // every frame once nothing is easing.
        retention.pruneUndisplaced(offsets: scrollOffsetData, seedGrids: smoothScrollSeeds)
        retention.releaseCoveredPins(&scrollOffsetData) { gid in
            for info in offsets where info.gridId == Int64(gid) && info.rowHeightPx > 0 {
                return info.rowHeightPx * scale
            }
            return cellHeightNDC
        }
        for i in scrollOffsetData.indices {
            let gid = Int64(scrollOffsetData[i].grid_id)
            // Logged AFTER the pin decision so pin/retained carry the values
            // a frame actually renders with — the GUI harness derives the
            // margin band and asserts retained-row band coverage from these
            // fields, mirroring the [ExternalGridView] scroll offset line.
            let info = offsets.first { $0.gridId == gid }
            ZonvieCore.appLog("[renderer] scroll offset: gridId=\(gid) offsetYPx=\(info?.offsetYPx ?? 0) marginTop=\(info?.marginTop ?? 0) marginBottom=\(info?.marginBottom ?? 0) ndc=\(scrollOffsetData[i].offset_y) top=\(scrollOffsetData[i].content_top_y) bot=\(scrollOffsetData[i].content_bottom_y) pin=\(scrollOffsetData[i].pin_edges) retained=\(retention.publishedCount(gridId: gid)) gridTop=\(info?.gridTopYNDC ?? 0) cellNDC=\(cellHeightNDC) vpH=\(drawableHeight)")
        }

        // Store as value-type array; draw() will snapshot and pass via setVertexBytes.
        // This eliminates the GPU/CPU race on shared MTLBuffers.
        scrollOffsetLatch.setActive(count > 0)
    }

    /// Arm (or, with a nil span, disarm) the retention capture for a grid.
    /// See gridScrollCaptureBounds.
    func setGridScrollCaptureBounds(gridId: Int64, bounds: (top: Int, bottomEx: Int)?) {
        lock.lock()
        defer { lock.unlock() }
        if let bounds, bounds.bottomEx > bounds.top {
            gridScrollCaptureBounds[gridId] = bounds
        } else {
            gridScrollCaptureBounds.removeValue(forKey: gridId)
        }
    }

    /// Compute ScrollOffset from ScrollOffsetInfo (shared logic for main window and external grids).
    /// - Parameters:
    ///   - info: Scroll offset info with margin data
    ///   - viewportHeight: Height used for NDC calculation (in pixels)
    ///   - cellHeightPx: Cell height in pixels
    /// - Returns: ScrollOffset struct ready for shader
    static func computeScrollOffset(info: ScrollOffsetInfo, viewportHeight: Float, cellHeightPx: Float) -> ScrollOffset {
        let scale: Float = viewportHeight > 0 ? 2.0 / viewportHeight : 0
        let cellHeightNDC: Float = (info.rowHeightPx > 0 ? info.rowHeightPx : cellHeightPx) * scale
        let ndc = -info.offsetYPx * scale

        // Content bounds in NDC, used only for fragment-level clipping of
        // scrolled content that lands in a margin; the scroll decision itself
        // is flag-based (DECO_SCROLLABLE in the vertex data). A float
        // (clipToContent == false) translates bodily, so widen the bounds past
        // the screen and clip nothing.
        let contentTopY = info.clipToContent ? (info.gridTopYNDC - Float(info.marginTop) * cellHeightNDC) : 2.0
        let contentBottomY: Float
        if !info.clipToContent {
            contentBottomY = -2.0
        } else if info.rowHeightPx > 0 {
            contentBottomY = info.gridTopYNDC - info.extentHeightPx * scale + Float(info.marginBottom) * cellHeightNDC
        } else {
            contentBottomY = info.gridTopYNDC - Float(info.gridRows - info.marginBottom) * cellHeightNDC
        }

        return ScrollOffset(
            grid_id: Int32(truncatingIfNeeded: info.gridId),
            offset_y: ndc,
            content_top_y: contentTopY,
            content_bottom_y: contentBottomY,
            move_all: info.clipToContent ? 0 : 1,
            zindex: info.zindex
        )
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        // Frame-timing trace. Covers every exit path via defer so early
        // returns (semaphore busy, no drawable, row-capacity gate) still show
        // up as a bounded draw in the timeline.
        if FrameTracer.enabled {
            FrameTracer.trace(.drawBegin)
        }
        defer {
            if FrameTracer.enabled {
                FrameTracer.trace(.drawEnd)
            }
        }
        let host = view as? MetalTerminalView
        // Key-repeat synthesis' safety check, once per draw (main thread): a
        // lost keyUp or an IME taking over must not leave a key repeating.
        // The repeats themselves are sent from the display link's own thread.
        // No-op unless armed.
        host?.core?.keyInput.tickKeyRepeatSynthesis()
        if ZonvieCore.appLogEnabled,
           let inputTrace = host?.core?.currentInputTraceSnapshot(),
           inputTrace.seq != 0,
           inputTrace.sentNs != 0,
           inputTrace.lastDrawStartLoggedSeq != inputTrace.seq
        {
            let nowNs = zonvie_core_perf_now_ns()
            let deltaUs = max(Int64(0), (nowNs - inputTrace.sentNs) / 1_000)
            ZonvieCore.appLogPerf("[perf_input] seq=\(inputTrace.seq) stage=draw_start delta_us=\(deltaUs)")
            host?.core?.markInputTraceDrawStartLogged(seq: inputTrace.seq)
        }
        // Skip all rendering while this window is not on screen.
        // Metal's currentDrawable blocks/crashes when the window is in the
        // Dock, and onPreDraw accesses the Zig core (unnecessary CPU work).
        // A fully covered window has the same problem for the same reason —
        // it stops being composited, so its layer never recovers the
        // drawables it presented — and an animating custom shader keeps
        // asking for a frame every vsync regardless of visibility.
        // ExternalGridView.draw carries the same gate, where the block was
        // first measured at ~1s per attempt. Unlike it, not exempt before the
        // first present.
        let gate = (view as? GridInputView)?.visibilityGate(unpresentedMayDraw: false) ?? .draw
        if gate == .unsettled, let terminalView = host {
            ZonvieCore.drawTrace("surface=1 gate=occlusion_unsettled")
            terminalView.didDrawFrame()
            terminalView.requestRedraw()
            return
        }
        let windowIsHidden = gate == .hidden
        if windowIsHidden != lastWindowHiddenLogged {
            lastWindowHiddenLogged = windowIsHidden
            // A transition, not a frame: this path returns before
            // `[draw] draw(in:) called`, so a window the server calls hidden
            // leaves a gap in the draw series that is indistinguishable from a
            // main thread blocked in `currentDrawable`. Both are ~1s in the
            // field, and only this line tells them apart.
            ZonvieCore.appLog("[main_visibility] hidden=\(windowIsHidden) miniaturized=\(view.window?.isMiniaturized ?? false)")
        }
        if windowIsHidden {
            ZonvieCore.drawTrace("surface=1 gate=hidden")
            // Drain the scroll clears anyway: they are appended from the core
            // thread and drained ONLY inside draw(), so a window left covered
            // for an hour with a background :terminal scrolling would leave an
            // unbounded array and an O(external x N) scan for the first frame
            // back. Lock and dictionary work, not GPU work.
            host?.core?.scrollModel.processPendingScrollClears()
            host?.didDrawFrame()
            // Park the loop: this path skips the idle count, and every flush
            // from any surface re-activates it, so a hidden main woke at vsync
            // until it was shown again.
            host?.parkDrawLoopWhenHidden()
            return
        }

        // Process pending scroll clears before rendering
        onPreDraw?()

        ZonvieCore.appLog("[draw] draw(in:) called")
        autoreleasepool {
            // === PERF LOG: draw開始 ===
            var t_draw_start: CFAbsoluteTime = 0
            if ZonvieCore.appLogEnabled {
                t_draw_start = CFAbsoluteTimeGetCurrent()
            }

            // Deferred pipeline initialization: build pipeline on first draw
            // This avoids XPC errors when multiple instances start simultaneously
            _ = shared.ensurePipelineReady(view: view)

            // Graceful degradation: if GPU initialization failed, skip rendering
            guard shared.pipeline != nil, shared.sampler != nil else {
                if let error = shared.initializationError {
                    ZonvieCore.appLog("[draw] Skipping render due to initialization error: \(error)")
                }
                host?.notifyDrawIdle()
                host?.didDrawFrame()
                return
            }

            // Keep the vsync draw loop alive while any custom shader references
            // animation-driving uniforms (iTime etc.). A missing pipeline must
            // not reset the idle counter every frame.
            if shared.anyCustomShaderNeedsAnimation || windowChains.needsAnimation {
                host?.activateSurfaceDrawLoop()
            }

            if view.drawableSize.width <= 0 || view.drawableSize.height <= 0 {
                host?.didDrawFrame()
                return
            }

            lock.lock()
            let guardBandSmoothScrolling = scrollOffsetLatch.isSmoothScrolling
            lock.unlock()
            // A scroll's first ~0.6s streams one commit per vsync with no
            // offset yet, and its near misses drop frames the same way.
            let guardBandStreaming = guardBandSmoothScrolling
                || hadRecentCommit(withinNs: Self.commitGuardBandStreamWindowNs)
            Self.waitCommitGuardBand(
                shared: shared,
                lock: lock,
                commitRevision: { self.commitRevision },
                lastDrawnRevision: lastDrawnRevision,
                isSmoothScrolling: guardBandStreaming,
                timedOutRevision: &guardBandTimedOutRevision
            )

            // Acquire the GPU slot BEFORE marking gpuInFlightCount, or a
            // slot-blocked draw() inflates it and beginFlush() sees every set as
            // in-flight. Non-blocking because draw(in:) runs on the MAIN thread
            // and waiting here stalls input for the duration (measured up to
            // ~6.7ms under blur); a busy slot skips the tick and re-requests a
            // redraw, having consumed nothing. This does NOT remove the
            // acquire-drawable wait below — CAMetalLayer has no non-blocking
            // nextDrawable.
            if inflightSemaphore.wait(timeout: .now()) != .success {
                FrameTracer.trace(.drawSkipSemaphore)
                ZonvieCore.appLogPerf("[perf] draw_semaphore_busy skip=true")
                host?.didDrawFrame()
                host?.requestRedraw()
                return
            }

            // === PERF LOG: lock取得開始 ===
            var t_lock_start: CFAbsoluteTime = 0
            if ZonvieCore.appLogEnabled {
                t_lock_start = CFAbsoluteTimeGetCurrent()
            }

            // --- Single lock: read committed index + pending state + mark GPU in-flight ---
            // This prevents beginFlush() from picking our committed set as its write target.
            var f = MainSurfaceFrame()
            guard snapshotCommittedFrame(&f, host: host) else { return }
            // A sideways ease settles on frames no flush asks for.
            if f.hscrollMoving { host?.activateSurfaceDrawLoop() }

            defer {
                f.dirtyRows.removeAll(keepingCapacity: true)
                swap(&f.dirtyRows, &dirtyRowsScratch)
            }

            // Safety defer: decrement gpuInFlight + signal semaphore on early return.
            // On normal GPU submission, the completion handler handles cleanup instead.
            var gpuSubmitted = false

            // What this frame owes back whether it reaches the screen or not:
            // the buffer set it read, the cursor slot it read, and the in-flight
            // slot it took. Stated once and used by every path that gives up —
            // the defer below when nothing was submitted, and
            // `submitSurfaceFrameWithoutPresenting` when encoded work has to be
            // committed anyway. It used to be written out at each of six sites.
            //
            // `self` weakly so an abandoned frame does not keep the renderer
            // alive; the lock and semaphore strongly so the release still runs
            // when it is already gone.
            let csi = f.csi
            let cci = f.cci
            let sem = inflightSemaphore
            let lk = lock
            let releaseFrameState: () -> Void = { [weak self] in
                lk.lock()
                self?.completeSurfaceFrameReadLocked(rowSet: csi, cursorSlot: cci)
                lk.unlock()
                sem.signal()
            }
            defer {
                if !gpuSubmitted { releaseFrameState() }
            }

            // Now safe to read from committed set (protected by gpuInFlight)
            let committed = bufferSets[csi]
            let committedCursor = cursorSlots[cci]
            f.rowBuffers = committed.rowState.buffers
            f.rowCounts = committed.rowState.counts
            f.rowMode = committed.rowState.usingRowBuffers
            f.cursorCount = committedCursor.vertexCount

            if FrameTracer.enabled {
                FrameTracer.trace(
                    .frameContent,
                    a: UInt64(f.dirtyRows.count),
                    b: f.rowMode ? 1 : 0
                )
            }

            // All values in `f` were taken under lock above, so they form a
            // consistent set. committed.* fields are safe because
            // gpuInFlightCount protects the buffer set.
            if f.smoothScrolling && ZonvieCore.appLogEnabled {
                let scrollDesc = f.scrollOffsets.map { "g\($0.grid_id):ndc=\(String(format: "%.4f", $0.offset_y))" }.joined(separator: ",")
                ZonvieCore.appLogScrollMode("[scroll_debug] draw set=\(csi) rev=\(f.commitRevision) rowMode=\(f.rowMode) dirtyRows=\(f.dirtyRows.count) scroll=[\(scrollDesc)]")
            }

            // === PERF LOG: lock取得終了 ===
            if ZonvieCore.appLogEnabled {
                let t_lock_end = CFAbsoluteTimeGetCurrent()
                let lock_us = (t_lock_end - t_lock_start) * 1_000_000
                ZonvieCore.appLogPerf("[perf] draw_lock_fetch us=\(String(format: "%.1f", lock_us))")
            }

            ZonvieCore.appLog("draw(fetch): rowMode=\(f.rowMode) cursorCount=\(f.cursorCount) dirtyRectPxOpt=\(String(describing: f.dirtyRectPx)) dirtyRowsCount=\(f.dirtyRows.count) hasPresentedOnce=\(hasPresentedOnce) drawableSize=\(view.drawableSize)")

            // Single locked snapshot of hasPresentedOnce for this entire draw
            // call. hasPresentedOnce is also written from the GPU completion-
            // handler thread (unlocked previously); reading it once here
            // (instead of per-branch) keeps all control-flow decisions in this
            // frame consistent even if a completion handler races concurrently.
            // A metrics change found here resets the latch first, so this frame
            // is the one that clears.
            notifyCellMetricsIfChanged()
            let renderStateSnapshot: (hasPresented: Bool, cursorBlink: Bool, resetEpoch: UInt64) = {
                lock.lock()
                defer { lock.unlock() }
                return (hasPresentedOnce, blink.visibleLocked, presentedResetEpoch)
            }()
            f.hasPresentedOnce = renderStateSnapshot.hasPresented
            f.cursorBlink = renderStateSnapshot.cursorBlink
            let frameResetEpoch = renderStateSnapshot.resetEpoch

            let cw = shared.cellWidthPx
            let ch = shared.cellHeightPx
            // Split islands move grid 1 by segment: a cursor there (cmdline,
            // statusline) moves with its segment.
            if let split = f.splitCards, f.cursorOwnerGridId == Self.rootGridId,
               f.cursorCount > 0, let cvb = committedCursor.vertexBuffer {
                f.cursorLayerOrigin = Self.splitRootCursorOriginPx(
                    split, vertices: cvb, count: f.cursorCount, rootOriginPx: f.cursorLayerOrigin,
                    cellWPx: Int(max(1, cw.rounded(.up))), cellHPx: Int(max(1, ch.rounded(.up))))
            }

            f.blinkStateChanged = f.cursorBlink != blink.lastRendered

            // Check if committed data changed since last draw
            f.hasNewCommit = f.commitRevision != lastDrawnRevision

            // Check if drawable size changed since last render (window resize).
            // Must re-render with current viewport even if vertices haven't changed,
            // otherwise macOS stretches the old frame to the new window size.
            f.drawableSizeChanged = surfaceDrawableSizeChanged(
                backBufferSize: backBuffer == nil ? nil : backBufferSize,
                drawableSize: gridDrawableSize(view)
            )

            // If nothing changed, do not encode/present a new frame.
            // MTKView may call draw(in:) for reasons other than Neovim "flush" (e.g. window expose).
            //
            // Exception: when a loaded custom shader references time-varying
            // uniforms (iTime etc.), we MUST proceed every frame so the
            // shader pass sees an advancing clock. Otherwise the shader only
            // runs on Neovim flushes and the animation appears frozen
            // between keystrokes.
            // Shared with ExternalGridView: SurfaceIdleTerms holds every term
            // either surface has, and the ones this surface does not have
            // (a staged scroll, a scroll-offset latch, an unpublished cursor
            // flag) stay at defaults that cannot block a skip. `rowMode` is
            // settled by the whole-grid gate above, so it passes true.
            let idleTerms = SurfaceIdleTerms(
                hasPresentedOnce: f.hasPresentedOnce,
                hasNewCommit: f.hasNewCommit,
                hasDirtyRows: !f.dirtyRows.isEmpty,
                hasDirtyRect: f.dirtyRectPx != nil,
                hasLayerWork: f.anyLayerWork,
                isSmoothScrolling: f.smoothScrolling,
                blinkStateChanged: f.blinkStateChanged,
                drawableSizeChanged: f.drawableSizeChanged,
                shaderAnimates: shared.anyCustomShaderNeedsAnimation || windowChains.needsAnimation,
                shaderCursorMoved: shaderCursorMovedThisFrame
            )
            let idleGateSkips = idleTerms.skipsFrame
            // "Blink-only frame" = blinkStateChanged is the ONLY change this
            // draw. Used both for skipMainPass later and for the no-cursor
            // skip below.
            f.isBlinkOnlyFrame = idleTerms.isBlinkOnly
            // The defect this gate term exists for, stated as a check: a frame
            // skipped while the shader is still showing an older cursor rect
            // means nothing will ask for the new one again. It fired fifteen
            // times in a row on a failing run and zero times after the fix, so
            // it is the signal to look for if the effect ever sticks again.
            // Costs one comparison on an already-skipped frame.
            if idleGateSkips, ZonvieCore.appLogEnabled,
               shared.shaderCursor.snapshot().current.0 != lastLoggedShaderCursor.0 {
                ZonvieCore.appLog("[shader_cursor_stale] " + idleTerms.traceLine(surface: Self.rootGridId))
            }
            ZonvieCore.drawTrace(idleTerms.traceLine(surface: Self.rootGridId))
            if idleGateSkips {
                // Still reset redrawPending so future redraws are not blocked.
                FrameTracer.trace(.drawSkipNoChange, a: 2)
                host?.notifyDrawIdle()
                host?.didDrawFrame()
                return
            }

            // Blink toggled with no cursor to draw (shared with
            // ExternalGridView). Skip and acknowledge the toggle so
            // blinkStateChanged stops firing. Common when the cursor is hidden
            // (t_vi, long-running commands).
            if f.rowMode && idleTerms.skipsBlinkWithNoCursor(cursorVertexCount: f.cursorCount) {
                blink.lastRendered = f.cursorBlink
                FrameTracer.trace(.drawSkipNoChange, a: 4)
                ZonvieCore.appLog("[draw] skipFrame=true (blink toggle with no cursor; draw cycle skipped)")
                host?.notifyDrawIdle()
                host?.didDrawFrame()
                return
            }

            // Drawable resized but no new commit yet — draw anyway. The snapped
            // viewport (drawableWi/drawableHi below) renders the last committed
            // vertices at their true pixel size in the upper-left and .clear
            // fills the rest. Skipping instead lets the compositor stretch the
            // previously-presented frame, which is what the user stares at when
            // nvim is busy (lazy.nvim blocking the main loop for 1-2 seconds).
            // Safe because the snapped viewport matches the dw/dh the core used
            // for those vertices — both compute (drawable / cell) * cell.

            // Rendering will proceed — reset active draw loop idle counter.
            host?.notifyDrawActive()

            // Snapshot pre-frame skip-gate state so an acquisition failure
            // below (bailWithoutSubmit) can un-consume it for retry.
            f.prevDrawnRevision = lastDrawnRevision
            f.prevRenderedBlinkState = blink.lastRendered

            // Track that we've consumed this revision
            lastDrawnRevision = f.commitRevision
            // Latch the raw active flag, NOT the combined
            // smoothScrolling: the combined value would latch true forever.
            f.prevDrawnHadActiveScrollOffset = scrollOffsetLatch.latch(f.hadActiveScrollOffset)
            f.prevDrawnHScrollMoving = hscrollLatch.latch(f.hscrollMoving)

            // Update last rendered blink state since we're proceeding with render
            blink.lastRendered = f.cursorBlink


            // --- Step 2: Pre-compute shared values for loadAction gate and draw branching ---
            f.cellWi = max(1, UInt32(cw.rounded(.up)))
            f.cellHi = max(1, UInt32(ch.rounded(.up)))
            let (drawableWi, drawableHi) = f.committedExtent.resolved(
                liveWidth: max(1, UInt32(gridDrawableSize(view).width)),
                liveHeight: max(1, UInt32(gridDrawableSize(view).height))
            )
            f.drawableHi = drawableHi
            let vpWidth = Double((drawableWi / f.cellWi) * f.cellWi)
            let vpHeight = Double((drawableHi / f.cellHi) * f.cellHi)
            // The root layer drives the pixel space core vertices arrive in.
            f.rootLayerOrigin = layerSnapshot.first?.layer.originPx ?? simd_float2(0, 0)
            f.viewportMetrics = SurfaceViewportMetrics(
                viewportWidth: vpWidth,
                viewportHeight: vpHeight,
                drawableSize: gridDrawableSize(view),
                layerOriginPx: f.rootLayerOrigin
            )

            f.use2Pass = blurEnabled && shared.backgroundPipeline != nil && shared.glyphPipeline != nil

            // Logical rows, as on the external surface: the slot a row maps to
            // is bounds-checked per row in resolveRow, which is the one
            // place a row's buffers are read.
            f.safeRowCount = f.rowMode ? f.rowLogicalToSlot.count : 0
            // Glow must be checked early — it disables partial-redraw
            // optimizations, because additive bloom accumulates brightness when
            // the back buffer preserves previous glow.
            let configuredGlowEnabled = host?.core?.isGlowEnabled() ?? false
            f.glowEnabled = SurfaceFixedFloatMask.permitsGlow(
                configured: configuredGlowEnabled, smoothScrolling: f.smoothScrolling,
                bands: f.fixedFloatBands)

            // Rows retained across a smooth-scroll step are drawn as virtual
            // rows past the end of the grid, so the existing two-pass row
            // encoder covers them without a separate encode path. Each is
            // translated back to the edge it left through; the shader then
            // applies its grid's scroll offset like any other row, and the
            // existing content clip discards the part outside the window.
            // Gated on this frame's raw offset, not on smoothScrolling. Both
            // the offset shift and the content clip come from the grid's
            // ScrollOffset entry, matched by grid_id in the vertex shader. On
            // the settle's final frame the offset is gone while smoothScrolling
            // stays true for one more frame (the extension the back-buffer blit
            // needs), so a retained row drawn then matches no entry and lands
            // unshifted and UNCLIPPED at its targetRow, in the margin rows above
            // the edge it left through. `pruneUndisplaced` is not a defence:
            // it deliberately keeps a band whose grid still has an unspent seed.
            // The external surface has always used this predicate.
            f.retainedRows = f.hadActiveScrollOffset ? f.retained : []
            f.smoothRowRange = 0..<(f.safeRowCount + f.retainedRows.count)

            // Ensure persistent back buffer matches current drawable size.
            var t_backbuf_start: CFAbsoluteTime = 0
            if ZonvieCore.appLogEnabled {
                t_backbuf_start = CFAbsoluteTimeGetCurrent()
            }
            if ensureBackBuffer(drawableSize: gridDrawableSize(view), pixelFormat: view.colorPixelFormat, inLiveResize: view.inLiveResize) {
                // Every decision below reads the frame's snapshot, which was
                // taken while the old texture still held a presented frame.
                f.hasPresentedOnce = false
            }
            if ZonvieCore.appLogEnabled {
                let backbuf_us = (CFAbsoluteTimeGetCurrent() - t_backbuf_start) * 1_000_000
                ZonvieCore.appLogPerf("[perf] draw_ensure_backbuffer us=\(String(format: "%.1f", backbuf_us))")
            }
            guard let backTex = backBuffer else {
                bailWithoutSubmit("no backbuffer", &f, host: host)
                return
            }

            guard let cmd = queue.makeCommandBuffer() else {
                bailWithoutSubmit("command buffer creation failed", &f, host: host)
                return
            }
            // Per-pass GPU timing: reset slot list at frame start; attach calls
            // below append entries that the completion handler resolves into a
            // single [perf] gpu_passes line. Gated so the hot path pays zero
            // cost when perf logging is off (the attach helpers also bail out
            // internally, but beginFrame's removeAlls would otherwise run
            // unconditionally).
            if ZonvieCore.appLogEnabled {
                if collectsGpuPerfSamples { gpuSampler.setUpOnce(device: shared.device) }
                gpuSampler.beginFrame()
            }

            // Under split islands a window scrolls in its own pane, redrawn
            // whole; the back buffer has no window rows to shift.
            if f.splitCards == nil {
                encodeLayerScrollBlits(&f, cmd: cmd, backTex: backTex)
            }
            collectDamageBands(&f, backTex: backTex)

            // --- 1) Render into back buffer (partial redraw is valid here) ---
            // Shared with ExternalGridView: every per-frame decision below —
            // skip, load action, row-pass plan, background alpha — comes from
            // one term set. This surface has no font gate, no staged root
            // scroll and is never decorated, so those stay at defaults; its
            // layout-damage term is a background change. `rowModeSatisfied` is true because the
            // whole-grid gate above already returned when there was nothing
            // to draw. `hostsLayersOutsideDirtySet` stays false on purpose:
            // the layers this surface hosts are drawn from this same pass and
            // travel in `hasLayerWork`. `rootScrollBlitVacatedBand` is false
            // because its root is the ext_multigrid container, which never
            // scrolls; the blit above was a LAYER's, so it only keeps the back
            // texture loaded.
            //
            // `commitChangesNoPixels`: a commit that moved only the cursor
            // changes no backTex pixel either; without it this surface would
            // need a dirty row to keep the frame alive, and that row drags a
            // background band and every layer under it into the redraw.
            // Under split islands the back buffer holds grid 1 alone: layer
            // work and smooth scroll are the panes', and a commit that dirties
            // no grid 1 row changes none of its pixels.
            let rootOnly = f.splitCards != nil
            let frameDecision = SurfaceFrameDecision.make(terms: SurfaceFrameTerms(
                rowMode: f.rowMode,
                hasPresentedOnce: f.hasPresentedOnce,
                drawableSizeChanged: f.drawableSizeChanged,
                isSmoothScrolling: f.smoothScrolling && !rootOnly,
                blurEnabled: blurEnabled,
                useTwoPass: f.use2Pass,
                // The term means the halos land in the back buffer, which then
                // cannot be reused. Under split islands they go over the
                // composited frame instead (glowOnPad), so grid 1's back
                // buffer keeps its partial redraw.
                glowEnabled: f.glowEnabled && !rootOnly,
                configuredBlurAlpha: ZonvieConfig.shared.backgroundAlpha,
                // A layout change (a 'laststatus' switch, a split) remaps grid
                // 1's rows under the cards to new rows outside them without
                // naming each one: the back buffer redraws whole then.
                hasLayoutDamage: f.bgClear || (rootOnly && f.layerPlacementChanged),
                hasDirtyRect: f.dirtyRectPx != nil,
                hasDirtyRows: !f.dirtyRows.isEmpty,
                hasLayerWork: f.anyLayerWork && !rootOnly,
                commitChangesNoPixels: !f.hasNewCommit || f.cursorOnlyCommit || (rootOnly && f.dirtyRows.isEmpty),
                scrollBlitKeptBackTexture: f.useGpuScrollCopy
            ))
            f.backgroundAlpha = frameDecision.backgroundAlpha
            // A frame that changes no backTex pixel — blink-only or noop —
            // encodes no surface pass. The cursor lives on the drawable, not
            // backTex, so the copy + cursor passes alone reproduce the right
            // pixel. Avoids the ~5.7ms .clear cost (alpha=0.8 backgrounds
            // disable Apple's fast-clear path). Glow is excluded: bloom samples
            // backTex through its own intermediate pass.
            let plan = SurfaceFramePlan.main(
                decision: frameDecision, rowMode: f.rowMode, layerCount: layerSnapshot.count)
            ZonvieCore.drawTrace(frameDecision.traceLine(surface: Self.rootGridId))
            let rpd = makeBackBufferPassDescriptor(&f, plan: plan, backTex: backTex)

            // === PERF LOG: Metalエンコード開始 ===
            var t_encode_start: CFAbsoluteTime = 0
            if ZonvieCore.appLogEnabled {
                t_encode_start = CFAbsoluteTimeGetCurrent()
            }

            if !plan.encodesSurfacePass {
                let reason = f.isBlinkOnlyFrame ? "blink-only" : "noop"
                ZonvieCore.appLog("[draw] skipMainPass=true (\(reason); backTex preserved, copy+cursor only)")
            } else if !encodeBackBufferPass(
                &f, plan: plan, rpd: rpd, cmd: cmd, backTex: backTex, view: view, encodeStart: t_encode_start
            ) {
                // Encoder creation failed (rare). Commit the empty cmd anyway so
                // the IOAccelerator region attached to it is reclaimed; otherwise
                // an uncommitted MTLCommandBuffer leaks GPU memory permanently.
                // Submitted, but the drawable was never populated and backTex
                // may hold a half-drawn frame. Refuse to `.load` it next time,
                // as ExternalGridView does at each of its matching bails.
                // `markAllRowsDirty` below bands every cell-aligned row, which
                // is not the same statement: this one also stops the idle gates
                // skipping past the repair. Deliberately NOT set on the
                // "no drawable" bail below — there backTex is complete and only
                // the present is missing, which is why the external surface
                // leaves its own copy of that one alone too.
                //
                // Under the lock: the GPU completion handler writes this flag
                // from its own thread, and an earlier frame's can still be in
                // flight behind the semaphore.
                abandonSubmittedFrame("render encoder creation failed", cmd: cmd, release: releaseFrameState, &f, host: host)
                gpuSubmitted = true
                return
            }

            // --- Post-process bloom (neon glow) ---
            // Shared with ExternalGridView; only where the intensity and the
            // radius are read from differs.
            // Split islands: each window's pane that owes pixels, redrawn
            // whole. A frame drawn as one pane leaves the split panes'
            // pixels behind.
            if f.splitCards == nil { splitPanesStale = true }
            if f.splitCards != nil { recordSplitHScrollPlans(f) }
            if let split = f.splitCards,
               !encodeSplitPanes(&f, split, cmd: cmd, pixelFormat: view.colorPixelFormat) {
                abandonSubmittedFrame("split pane encoder creation failed", cmd: cmd, release: releaseFrameState, &f, host: host)
                gpuSubmitted = true
                return
            }
            // Split islands: the panes hold the windows' pixels, so the
            // halos go over the composited frame (encodeBackBufferToDrawable),
            // not into the back buffer; the extract covers the whole grid
            // area, which the cards run past whole cells into.
            f.glowOnPad = f.glowEnabled && f.splitCards != nil
            let glowPassSucceeded = encodeSurfaceBloom(
                enabled: f.glowEnabled,
                shared: shared,
                cmd: cmd,
                backTex: backTex,
                pixelFormat: view.colorPixelFormat,
                viewportMetrics: f.splitCards == nil ? f.viewportMetrics : splitGridAreaMetrics(f),
                drawableSize: gridDrawableSize(view),
                glowTextures: glowTextures,
                intensity: host?.core?.getGlowIntensity() ?? 0.8,
                // One read, for both the chain's depth and the taps' reach.
                radiusScale: host?.core?.getGlowRadiusScale() ?? 1.0,
                compositeIntoBackTex: !f.glowOnPad
            ) { enc, extractPipe in
                self.encodeGlowExtract(&f, enc: enc, extractPipe: extractPipe, committedCursor: committedCursor)
            }

            guard glowPassSucceeded else {
                abandonSubmittedFrame("glow resource/encoder creation failed", cmd: cmd, release: releaseFrameState, &f, host: host)
                gpuSubmitted = true
                return
            }

            // Delay CAMetalLayer acquisition until the final drawable copy.
            // All earlier work targets persistent textures, so acquiring here
            // shortens drawable ownership and reduces pool-starvation risk.
            var t_drawable_start: CFAbsoluteTime = 0
            if ZonvieCore.appLogEnabled {
                t_drawable_start = CFAbsoluteTimeGetCurrent()
            }
            FrameTracer.trace(.drawableAcquireBegin)
            let acquired = view.currentDrawable
            // Emitted whether or not a drawable came back: the acquire that
            // returns nil after ~1s is the stall analyze.py pairs Begin/End for.
            FrameTracer.trace(.drawableAcquireEnd)
            guard let drawable = acquired else {
                FrameTracer.trace(.drawSkipNoDrawable)
                // Commit the already-encoded persistent-texture work so Metal
                // can reclaim the command buffer. A full dirty retry heals the
                // consumed scroll state before the next presentation.
                submitSurfaceFrameWithoutPresenting(cmd: cmd, release: releaseFrameState)
                gpuSubmitted = true
                bailWithoutSubmit("no drawable after back-buffer encode", &f, host: host)
                return
            }
            if ZonvieCore.appLogEnabled {
                let drawable_us = (CFAbsoluteTimeGetCurrent() - t_drawable_start) * 1_000_000
                ZonvieCore.appLogPerf("[perf] draw_acquire_drawable us=\(String(format: "%.1f", drawable_us))")
            }

            // === PERF LOG: Copy開始 ===
            var t_copy_start: CFAbsoluteTime = 0
            if ZonvieCore.appLogEnabled {
                t_copy_start = CFAbsoluteTimeGetCurrent()
            }

            let presentation = encodeBackBufferToDrawable(
                &f, cmd: cmd, backTex: backTex, drawable: drawable, view: view, committedCursor: committedCursor)

            guard presentation.encoded else {
                // Submit the already-encoded back-buffer work so Metal can
                // reclaim this command buffer, but do not present an
                // untouched drawable or consume the frame's dirty state.
                abandonSubmittedFrame("final copy encoder creation failed", cmd: cmd, release: releaseFrameState, &f, host: host)
                gpuSubmitted = true
                return
            }

            // === PERF LOG: Copy終了 ===
            if ZonvieCore.appLogEnabled {
                let t_copy_end = CFAbsoluteTimeGetCurrent()
                let copy_us = (t_copy_end - t_copy_start) * 1_000_000
                ZonvieCore.appLogPerf("[perf] draw_copy us=\(String(format: "%.1f", copy_us))")
                logCopyOpportunity(&f, presentation: presentation)
            }

            // Without a shader the cursor is composited on the final
            // drawable. The persistent back buffer is cursor-free either
            // way, so GPU scroll-region copies move no stale cursor pixels.
            // A shader that declared @zonvie-owns-cursor draws the cursor
            // itself, but only on a frame its chain actually ran; any other
            // shader found the cursor in the frame it read.
            let shaderDrawsCursor = presentation.tookCustomShaderChain && shared.shaderDrawsCursorNow()
            ZonvieCore.appLog("[cursor-draw] cursorBlinkState=\(f.cursorBlink) cursorCount=\(f.cursorCount) shaderDrawsCursor=\(shaderDrawsCursor) inShaderInput=\(f.cursorInShaderInput)")
            if !shaderDrawsCursor, !f.cursorInShaderInput,
               !encodeCursorOverlay(&f, cmd: cmd, target: drawable.texture, committedCursor: committedCursor) {
                // The drawable copy was encoded, but presenting it without
                // the requested cursor would consume cursor_rev and leave a
                // visibly incomplete transaction. Submit the already-
                // encoded back-buffer work only to release driver resources,
                // then roll the frame state back for a complete retry.
                abandonSubmittedFrame("cursor encoder creation failed", cmd: cmd, release: releaseFrameState, &f, host: host)
                gpuSubmitted = true
                return
            }

            presentAndCommit(
                cmd: cmd, drawable: drawable, view: view,
                rowSet: csi, cursorSlot: cci, frameResetEpoch: frameResetEpoch,
                hasPresentedOnce: f.hasPresentedOnce
            )
            gpuSubmitted = true  // Completion handler handles cleanup; prevent defer

            // === PERF LOG: draw終了 ===
            if ZonvieCore.appLogEnabled {
                let t_draw_end = CFAbsoluteTimeGetCurrent()
                let draw_ms = (t_draw_end - t_draw_start) * 1000.0
                ZonvieCore.appLogPerf("[perf] draw_total rowMode=\(f.rowMode) dirtyRows=\(f.dirtyRows.count) ms=\(String(format: "%.2f", draw_ms))")
                if let inputTrace = host?.core?.currentInputTraceSnapshot(),
                   inputTrace.seq != 0,
                   inputTrace.sentNs != 0,
                   inputTrace.lastDrawLoggedSeq != inputTrace.seq
                {
                    let nowNs = zonvie_core_perf_now_ns()
                    let deltaUs = max(Int64(0), (nowNs - inputTrace.sentNs) / 1_000)
                    ZonvieCore.appLogPerf("[perf_input] seq=\(inputTrace.seq) stage=draw_end delta_us=\(deltaUs) rowMode=\(f.rowMode) dirtyRows=\(f.dirtyRows.count)")
                    host?.core?.markInputTraceDrawLogged(seq: inputTrace.seq)
                }
            }

            host?.didDrawFrame()
        }
    }

    // MARK: - draw(in:) phases
    //
    // Each takes the frame `inout`, so no phase captures another's locals and
    // no closure context is made for them; GPU commands are encoded in the
    // order draw(in:) calls these.

    /// Phase 1: everything the frame reads from state the core thread
    /// writes, taken under one hold of `lock`, plus the fixed-float mask built
    /// from it. Returns false, having released what it took, when the frame
    /// must not draw.
    private func snapshotCommittedFrame(_ f: inout MainSurfaceFrame, host: MetalTerminalView?) -> Bool {
        // Take in any reconciliation published since onPreDraw ran — most
        // of all the one the guard band just waited for. Its rows are in
        // the set latched below, so it belongs to this frame. Shared with
        // ExternalGridView; returns with `lock` held.
        var offsetsKnown = true
        let settled = settleSurfaceAgainstOwnCommit(
            lock: lock,
            commitRevision: { self.commitRevision },
            service: { offsetsKnown = self.onBeforeCommittedSnapshot?() ?? true }
        )
        if !settled || !offsetsKnown || rowCapacity.blocksDraw {
            let terminal = rowCapacity.hardFailure
            lock.unlock()
            FrameTracer.trace(settled && !rowCapacity.blocksDraw ? .drawSkipOffsetsUnknown : .drawSkipRowCapacity)
            inflightSemaphore.signal()
            host?.didDrawFrame()
            // A hard failure is terminal and never cleared, so re-requesting
            // a draw only spins the display link without ever presenting.
            if !terminal {
                host?.requestRedraw()
            }
            return false
        }
        // Before the first row lands there is only the cursor to draw, and
        // with no cursor either there is nothing. Checked before the
        // snapshot below, which consumes pending dirty state.
        if !bufferSets[committedSetIndex].rowState.usingRowBuffers,
           cursorSlots[committedCursorSetIndex].vertexCount <= 0 {
            lock.unlock()
            inflightSemaphore.signal()
            notifyCellMetricsIfChanged()
            FrameTracer.trace(.drawSkipNoChange, a: 1)
            host?.didDrawFrame()
            return false
        }
        f.csi = committedSetIndex
        f.cci = committedCursorSetIndex
        f.commitRevision = commitRevision
        f.splitCards = committedSplitCards
        gpuInFlightCount[f.csi] += 1  // Prevent beginFlush from using this set
        cursorGpuInFlightCount[f.cci] += 1
        // surfaceInflightRowBuffers reports at most two in-flight sets; a
        // third would escape the row-buffer alias guard.
        assert(gpuInFlightCount.reduce(0) { $0 + ($1 > 0 ? 1 : 0) } <= 2, "more than two row sets in flight")

        f.atlasTex = committedAtlasTexture  // same lock scope as vertex snapshot
        f.dirtyRectPx = pendingDirtyRectPx
        swap(&f.dirtyRows, &dirtyRowsScratch)
        f.dirtyRows.removeAll(keepingCapacity: true)
        f.dirtyRows.append(contentsOf: pendingDirtyRows)
        f.cursorOnlyCommit = pendingCursorOnlyCommit
        swap(&f.rootContentRows, &pendingRootContentRows)
        pendingRootContentRows.removeAll()
        pendingDirtyRectPx = nil
        pendingDirtyRows.removeAll()
        pendingCursorOnlyCommit = false
        // Extend smoothScrolling one frame past the offset reaching zero:
        // the back buffer still holds pixels rendered with a non-zero shader
        // offset, and blitting those again is a 1-row jitter.
        // More fixed floats than the mask can hold drops the whole scroll
        // transform for the frame, as the external surface does: a partial
        // mask lets shifted content bleed through an omitted float. Only
        // the layers the core flagged as floats count; under ext_multigrid
        // every split is a hosted layer too.
        let fixedFloatOverflow = SurfaceFixedFloatMask.overflows(
            layers: committedSurfaceLayers, rootGridId: Self.rootGridId)
        drewWithoutScrollTransform = fixedFloatOverflow
        f.hadActiveScrollOffset = scrollOffsetLatch.isActive && !fixedFloatOverflow
        // Ticked under the lock the rows are latched with, so the offsets
        // drawn belong to these rows.
        hscrollLayerPlans.removeAll(keepingCapacity: true)
        f.hscrollMoving = hscrollEases.tick(
            nowNs: hscrollClockNs?() ?? Int64(clamping: DispatchTime.now().uptimeNanoseconds),
            into: &hscrollDraws, surfaceId: Self.rootGridId)
        hscrollLatch.setActive(f.hscrollMoving)
        f.smoothScrolling = scrollOffsetLatch.isSmoothScrolling || hscrollLatch.isSmoothScrolling
        // Ranked in place (the mask below is built from these layers):
        // writing the frame's copy instead would copy it every frame.
        SurfaceFixedFloatMask.rankOffsets(&scrollOffsetData, layers: committedSurfaceLayers)
        // Value-type copy (safe across frames). `var` for the float debt
        // below, which is COW-free until a float actually owes one — the
        // common frame copies nothing.
        f.scrollOffsets = fixedFloatOverflow ? [] : scrollOffsetData
        // The shader cursor's measured rect as of this commit, taken under
        // the same hold as the rows: commitFlush publishes it under `lock`.
        let cursorShaderRawSnapshot = shared.shaderCursor.rawSnapshot()
        applyFloatScrollDebt(to: &f.scrollOffsets)
        // The one evaluation of the shader cursor this frame, against the
        // rect and the displacement of the commit it draws — the same
        // point, and the same rule, as the external surface. The cursor's
        // grid is displaced by whichever entry names it: cursor vertices
        // always carry DECO_SCROLLABLE (flush.zig), and a bodily-moved
        // float (move_all) translates every vertex it owns. A moved rect
        // is whole-surface fragment work, latched for the idle gate below.
        let cursorShaderOffsetPx = surfaceShaderCursorOffsetPx(
            rawGridId: cursorShaderRawSnapshot.gridId,
            ownerGridId: cursorOwner.committed ?? 1,
            offset: f.scrollOffsets.first { Int64($0.grid_id) == cursorShaderRawSnapshot.gridId },
            viewportHeightPx: scrollOffsetViewportHeight
        )
        if shared.shaderCursor.evaluate(scrollOffsetPx: cursorShaderOffsetPx, raw: cursorShaderRawSnapshot) {
            shaderCursorMovedThisFrame = true
        }
        // Retire retained rows whose grid is no longer displaced. Also here,
        // not only in updateScrollOffsets: the view skips that function once
        // nothing is easing, so a grid that scrolled without ever being
        // displaced (a page jump, a repaint that seeded nothing) kept its
        // rows for the session and forced its layer to redraw every row.
        // `smoothScrollSeeds` is read under the lock that published them, so
        // an ease that has committed but not been spent keeps its band.
        retention.pruneUndisplaced(offsets: scrollOffsetData, seedGrids: smoothScrollSeeds)
        f.retained = retention.snapshotPublished()
        f.rowLogicalToSlot = bufferSets[f.csi].rowLogicalToSlot
        f.rowSlotSourceRows = bufferSets[f.csi].rowSlotSourceRows
        layerSnapshot.removeAll(keepingCapacity: true)
        f.layerPlacementChanged = layoutDamagePending
        if layoutDamagePending {
            layoutDamagePending = false
            f.anyLayerWork = true
        }
        swap(&f.bgClear, &bgClearPending)
        for var layer in committedSurfaceLayers {
            SharedRenderResources.applyGridFont(from: committedGridFonts, to: &layer)
            // Only a grid the committed layout places is consumed. Work
            // staged for one not on screen yet waits for the layout that
            // places it, which marks it fully dirty (see commitFlush).
            let state = layer.gridId == Self.rootGridId ? nil : layerDrawStates[layer.gridId]
            if let state {
                state.drawRows.removeAll(keepingCapacity: true)
                state.drawRows.append(contentsOf: state.pendingDirtyRows)
                state.pendingDirtyRows.removeAll()
                state.drawScroll = state.pendingScrollAccum
                state.pendingScrollAccum = nil
                state.drawBlitClearBand = nil
                state.drawAllRows = state.needsFullRedraw
                state.needsFullRedraw = false
                state.drawOwnWork = !state.drawRows.isEmpty || state.drawScroll != nil || state.drawAllRows
                state.drawOwnRows.removeAll(keepingCapacity: true)
                state.drawOwnRows.append(contentsOf: state.drawRows)
                if state.drawOwnWork {
                    f.anyLayerWork = true
                }
            }
            let layerSets = gridBuffers.existingSets(for: layer.gridId)
            layerSnapshot.append(SurfaceLayerFrame(
                layer: layer,
                set: layerSets?.count == 3 ? layerSets?[f.csi] : nil,
                state: state
            ))
        }
        // Taken under `lock` with the layer list and per-layer buffer sets:
        // the core thread replaces both while this frame is being encoded.
        f.cursorLayerOrigin = committedCursorPlacement.originPx
        f.cursorOwnerGridId = cursorOwner.committed ?? Self.rootGridId
        f.bgRGB = surfaceBgRGB
        f.committedExtent = committedExtent
        // Staged under the same hold as the rows it describes (see
        // commitFlush): a memcpy only when the text changed. The GPU upload
        // waits for the lock to drop, as the cell-age one does.
        let cellTextStaged = shared.shaderWantsCellText && shared.cellText.stage(grid: 1)
        let layoutRevision = committedLayoutRevision
        lock.unlock()
        f.cellTextTexture = cellTextStaged
            ? shared.cellText.texture(grid: 1, device: shared.device) : nil

        // Window chains follow the committed layout and the chains compiled
        // for it. A frame that changes neither compares four integers.
        let chainSignature = (
            layout: layoutRevision, chains: shared.windowChainRevision,
            cellWidthPx: max(1, Int(shared.cellWidthPx.rounded(.up))),
            cellHeightPx: max(1, Int(shared.cellHeightPx.rounded(.up))))
        if chainSignature != windowChainSignature {
            windowChainSignature = chainSignature
            if reconcileWindowChains(cellWidthPx: chainSignature.cellWidthPx,
                                     cellHeightPx: chainSignature.cellHeightPx, host: host) {
                // A window gained, lost or changed its chain: the frame is
                // owed even when no row is dirty.
                f.anyLayerWork = true
            }
            // The check at the top of this draw read the flag as it was
            // before this reconcile; a chain that animates from this frame
            // on needs the frames after it.
            if windowChains.needsAnimation {
                host?.activateSurfaceDrawLoop()
            }
        }

        // The union scrolled content must not bleed over, from the same
        // layer snapshot this frame draws, so placement and mask cannot
        // skew by a commit.
        fixedFloatMask.rebuild(
            layers: layerSnapshot, rootGridId: Self.rootGridId, smoothScrolling: f.smoothScrolling,
            offsets: f.scrollOffsets,
            cellW: cellWidthPx, cellH: cellHeightPx, scratch: &fixedFloatRectsScratch
        )
        f.fixedFloatBands = fixedFloatMask.bands  // Value-type copies (safe across frames)
        f.fixedFloatIntervals = fixedFloatMask.intervals
        return true
    }

    /// Bail path for acquisition failures (drawable exhaustion,
    /// command-buffer failure). Dirty rows/rect, the scroll accumulator
    /// and the skip-gate state were consumed under the lock, so
    /// returning without restoring them leaves stale rows until the next
    /// full update and wedges the redraw scheduler (didDrawFrame() never
    /// fires). Restore a superset — all rows dirty, which also heals the
    /// unapplied blit since committed vertices are already post-scroll.
    ///
    /// ExternalGridView restores EXACTLY what its draw consumed: its
    /// submitted rows, its layout-damage and cursor flags, its scroll
    /// accumulator. Two policies for one job, unmeasured against each
    /// other because the path runs only when a draw gives up, which no
    /// scenario provokes.
    private func bailWithoutSubmit(_ reason: String, _ f: inout MainSurfaceFrame, host: MetalTerminalView?) {
        ZonvieCore.appLog("[WARNING] draw bailed (\(reason)); restoring dirty state for retry")
        markAllRowsDirty()
        markAllLayersDirty()
        splitPanesStale = true
        if let r = f.dirtyRectPx {
            lock.lock()
            pendingDirtyRectPx = pendingDirtyRectPx?.union(r) ?? r
            lock.unlock()
        }
        if f.bgClear {
            lock.lock()
            bgClearPending = true
            lock.unlock()
        }
        lastDrawnRevision = f.prevDrawnRevision
        scrollOffsetLatch.restore(previousFrameWasActive: f.prevDrawnHadActiveScrollOffset)
        hscrollLatch.restore(previousFrameWasActive: f.prevDrawnHScrollMoving)
        blink.lastRendered = f.prevRenderedBlinkState
        host?.didDrawFrame()
        host?.requestRedraw()
    }

    /// A bail after encoding began but before the drawable was
    /// populated; see "render encoder creation failed" for the lock
    /// and the invalidation. The caller marks the frame submitted.
    private func abandonSubmittedFrame(
        _ reason: String, cmd: MTLCommandBuffer, release: @escaping () -> Void,
        _ f: inout MainSurfaceFrame, host: MetalTerminalView?
    ) {
        submitSurfaceFrameWithoutPresenting(cmd: cmd, release: release)
        lock.lock()
        invalidatePresentedLocked()
        lock.unlock()
        bailWithoutSubmit(reason, &f, host: host)
    }

    /// Retained rows of this layer at the current cell height, collected
    /// into `retainedIndexScratch`; the draw loop refills it per layer.
    private func collectLayerRetainedRows(_ layer: SurfaceLayer, _ f: inout MainSurfaceFrame) -> Int {
        collectSurfaceLayerRetainedRows(
            gridId: layer.gridId,
            retained: f.retained,
            hasScrollOffset: surfaceScrollOffset(gridId: layer.gridId, offsets: f.scrollOffsets) != nil,
            cellHeightPx: Float(layer.rowHeightPx(surfaceCellHeightPx: Int(f.cellHi))),
            into: &retainedIndexScratch
        )
    }

    /// Repaint both sides of the damage an accepted per-layer blit does
    /// to the layers drawn on top of it. The rule and its arithmetic are
    /// the core's (`src/core/row_scroll.zig`), which the Windows driver
    /// calls as Zig; this is the same answer through the C ABI.
    private func markLayersOverBlit(
        _ li: Int,
        _ state: SurfaceLayerDrawState,
        _ p: RowScrollBlitPlan,
        _ rowsDelta: Int,
        cellWidthPx: Int,
        rowHeightPx: Int
    ) {
        for mi in (li + 1)..<layerSnapshot.count {
            guard let over = layerOverBlitRows(
                plan: p, rowsDelta: rowsDelta, layer: layerSnapshot[mi].layer,
                cellWidthPx: cellWidthPx, rowHeightPx: rowHeightPx
            ) else { continue }

            // The covering layer puts itself back. A layer with no draw
            // state redraws every row anyway, so there is nothing to
            // mark for it.
            if over.has_above != 0, let aboveState = layerSnapshot[mi].state {
                aboveState.drawRows.append(
                    contentsOf: Int(over.above_first)...Int(over.above_last))
            }

            // This layer puts back the rows the covering layer's pixels
            // were dragged into, plus the rows they came from.
            appendOverBlitUnderAndShiftedRows(over, into: &state.drawRows)
        }
    }

    /// Per-layer row-scroll copy. Each layer owns a rectangle of the
    /// shared back texture, so its shift is a blit of that rectangle only
    /// — `RowScrollBlitPlan` carries the origin that stops the copy at
    /// the layer's own columns. Clearing the ladder below shifts on the
    /// GPU and redraws only the vacated band plus the rows earlier steps
    /// left stale; failing any rung redraws the whole shifted region from
    /// the row slots the core already remapped.
    private func encodeLayerScrollBlits(_ f: inout MainSurfaceFrame, cmd: MTLCommandBuffer, backTex: MTLTexture) {
        let cellWi = Int(f.cellWi)
        let cellHi = Int(f.cellHi)
        var scrollBlitEncoder: MTLBlitCommandEncoder? = nil
        acceptedBlitRectsPx.removeAll(keepingCapacity: true)
        let surfaceBlitRefusal = SurfaceScrollBlitGate(
            hasPresentedOnce: f.hasPresentedOnce,
            smoothScrolling: f.smoothScrolling,
            drawableSizeChanged: f.drawableSizeChanged,
            hasNewCommit: f.hasNewCommit,
            glowEnabled: f.glowEnabled,
            blurEnabled: blurEnabled,
            useTwoPass: f.use2Pass
        ).refusal
        for (li, entry) in layerSnapshot.enumerated().dropFirst() {
            let layer = entry.layer
            guard let state = entry.state, let scroll = state.drawScroll else { continue }
            state.drawScroll = nil

            let originXPx = Int(layer.originPx.x.rounded(.down))
            let originYPx = Int(layer.originPx.y.rounded(.down))
            var refusalReason: String? = nil
            var plan: RowScrollBlitPlan? = nil

            // Surface-wide rungs first: none of them depends on the layer.
            // (The one-frame extension at the `smoothScrolling` definition
            // covers the frame after an ease returns to zero.)
            if let surfaceRefusal = surfaceBlitRefusal {
                refusalReason = surfaceRefusal
            } else if layer.rows <= 0 || layer.cols <= 0 {
                // A layer the layout has not sized yet owns no rectangle.
                refusalReason = "layout"
            } else if scroll.totalRows != layer.rows || scroll.totalCols != layer.cols {
                // Staged against a grid size the committed layout no longer
                // places, so its rows do not name this rectangle's rows.
                refusalReason = "size"
            } else if layer.cellHeightPx > 0 {
                // A grid in its own font: its rows and margin are not on the
                // surface's row lattice the blit and its overlap rules assume.
                refusalReason = "font"
            } else if layer.isTranslucent {
                // Its pixels hold the layers beneath as well, which did not
                // scroll with it.
                refusalReason = "translucent"
            } else {
                plan = RowScrollBlitPlan.make(
                    rowStart: scroll.rowStart,
                    rowEnd: scroll.rowEnd,
                    rowsDelta: scroll.rowsDelta,
                    originXPx: originXPx,
                    originYPx: originYPx,
                    widthPx: layer.cols * cellWi,
                    textureWidthPx: Int(backBufferSize.width),
                    textureHeightPx: Int(backBufferSize.height),
                    rowHeightPx: cellHi
                )
                if plan == nil {
                    // Nothing of the region survives the texture clamp, or
                    // the shift covers it entirely.
                    refusalReason = "plan"
                }
            }

            if plan != nil, refusalReason == nil {
                // The one overlap case that still refuses, now that
                // markLayersOverBlit repaints the rest. Accepted blits share
                // one encoder in snapshot order, so a layer above an accepted
                // one would copy pixels the lower shift just moved and carry
                // the smear into its own rows; repainting cannot fix that
                // without undoing the other shift. Refusing also keeps the
                // marking one-directional.
                let layerLeftPx = originXPx
                let layerRightPx = originXPx + layer.cols * cellWi
                let layerTopPx = originYPx
                let layerBottomPx = originYPx + layer.rows * cellHi
                for r in acceptedBlitRectsPx
                where layerLeftPx < r.rightPx && layerRightPx > r.leftPx
                    && layerTopPx < r.bottomPx && layerBottomPx > r.topPx {
                    refusalReason = "overlap"
                    break
                }
            }

            if refusalReason == nil {
                // A layer that redraws every row overwrites whatever the blit
                // moved. `loadActionIsClear: false` is exact even though the
                // frame has not chosen yet: accepting a plan sets
                // `useGpuScrollCopy` → `forceReusePreviousContents`, and with
                // the rungs above already passed
                // SurfaceFrameDecision answers .load.
                let rowCount = f.layerResolvableRowCount(entry)
                let retainedRowCount = collectLayerRetainedRows(layer, &f)
                if f.layerNeedsAllRows(
                    state: state,
                    rowCount: rowCount,
                    retainedRowCount: retainedRowCount,
                    loadActionIsClear: false
                ) {
                    refusalReason = "drawall"
                }
            }

            if refusalReason == nil, let p = plan {
                let t0 = ZonvieCore.appLogEnabled ? CFAbsoluteTimeGetCurrent() : 0
                // One encoder across every layer this frame moves, which is
                // why it is passed in rather than made here.
                if encodeSurfaceRowScrollBlit(
                    plan: p,
                    backTexture: backTex,
                    scratch: scrollScratch,
                    device: shared.device,
                    commandBuffer: cmd,
                    encoder: &scrollBlitEncoder
                ) {
                    f.useGpuScrollCopy = true
                    state.drawRows.append(contentsOf: p.dirtyRows)
                    state.drawBlitClearBand = p.localClearBand()
                    markLayersOverBlit(li, state, p, scroll.rowsDelta, cellWidthPx: cellWi, rowHeightPx: cellHi)
                    acceptedBlitRectsPx.append((
                        leftPx: p.originXPx,
                        topPx: min(min(p.srcYPx, p.dstYPx), p.clearTopPx),
                        rightPx: p.originXPx + p.copyWidthPx,
                        bottomPx: max(max(p.srcYPx, p.dstYPx) + p.copyHeightPx, p.clearBottomPx)
                    ))
                    if ZonvieCore.appLogEnabled {
                        let us = (CFAbsoluteTimeGetCurrent() - t0) * 1_000_000
                        ZonvieCore.appLog("[layer_blit] gridId=\(layer.gridId) rowStart=\(scroll.rowStart) rowEnd=\(p.clampedRowEnd) rowsDelta=\(scroll.rowsDelta) us=\(String(format: "%.1f", us))")
                    }
                    continue
                }
                // The scratch texture or the encoder could not be made.
                refusalReason = "plan"
            }

            if ZonvieCore.appLogEnabled, let reason = refusalReason {
                ZonvieCore.appLog("[layer_blit_refused] gridId=\(layer.gridId) reason=\(reason)")
            }
            guard let refusedRows = RowScrollBlitPlan.dirtyRowsWithoutBlit(
                rowStart: scroll.rowStart,
                rowEnd: scroll.rowEnd,
                originYPx: originYPx,
                textureHeightPx: Int(backBufferSize.height),
                rowHeightPx: layer.rowHeightPx(surfaceCellHeightPx: cellHi)
            ) else { continue }
            state.drawRows.append(contentsOf: refusedRows)
        }
        scrollBlitEncoder?.endEncoding()
    }

    /// What this frame owes, as the core's damage bands: the root's
    /// dirty rows and each layer's own rows, or the whole layer when it
    /// redraws whole. Every root row is overpainted with a background
    /// band spanning the drawable, which .load makes mandatory (the core
    /// drops default-background runs from the root's rows while the
    /// surface has layers, flush.zig `skip_default_bg`), and that band
    /// erases the layers' pixels. Every layer therefore redraws the rows
    /// the bands reach, clipped to the band each belongs to: inside a
    /// band the frame equals a full redraw, ink that crosses a row
    /// boundary included, and a lower layer's repaint reaches the layers
    /// over it with no propagation of its own.
    private func collectDamageBands(_ f: inout MainSurfaceFrame, backTex: MTLTexture) {
        let bandRowHeightPx = Int(f.cellHi)
        f.drawsBands = SurfaceFramePlan.mainDrawsDamageBands(
            layerCount: layerSnapshot.count, rowHeightPx: bandRowHeightPx)
        damageBands.reset()
        guard f.drawsBands else { return }
        let rootOriginYPx = Int(f.rootLayerOrigin.y.rounded(.down))
        // Under split islands the back buffer holds grid 1 alone: the layers
        // are drawn in panes and the overlay, so none of them damages its
        // rows, and its rows damage none of them.
        let rootOnly = f.splitCards != nil
        if !rootOnly { damageBands.addPlacementChanges(layerSnapshot, rowHeightPx: bandRowHeightPx) }
        damageBands.addRows(f.dirtyRows, originYPx: rootOriginYPx, rowHeightPx: bandRowHeightPx)
        for entry in layerSnapshot.dropFirst() where !rootOnly {
            let layer = entry.layer
            let rowCount = f.layerResolvableRowCount(entry)
            guard rowCount > 0 else { continue }
            let topPx = Int(layer.originPx.y.rounded(.down))
            // `loadActionIsClear: false` for the same reason the blit
            // ladder passes it: a frame that does clear redraws every
            // layer whole anyway, so the disagreement cannot lose a row.
            if let state = entry.state {
                let retainedRowCount = collectLayerRetainedRows(layer, &f)
                if !f.layerNeedsAllRows(
                    state: state,
                    rowCount: rowCount,
                    retainedRowCount: retainedRowCount,
                    loadActionIsClear: false
                ) {
                    let layerRowHeightPx = layer.rowHeightPx(surfaceCellHeightPx: bandRowHeightPx)
                    damageBands.addRows(state.drawRows, originYPx: topPx, rowHeightPx: layerRowHeightPx)
                    // The core emits a font grid's bottom margin with its last row.
                    let rowsBottomPx = topPx + rowCount * layerRowHeightPx
                    let layerBottomPx = topPx + layer.drawHeightPx(rows: rowCount, surfaceCellHeightPx: bandRowHeightPx)
                    if layerBottomPx > rowsBottomPx, state.drawRows.contains(rowCount - 1) {
                        damageBands.addSpan(topPx: rowsBottomPx, bottomPx: layerBottomPx)
                    }
                    continue
                }
            }
            damageBands.addSpan(topPx: topPx, bottomPx: topPx + layer.drawHeightPx(rows: rowCount, surfaceCellHeightPx: bandRowHeightPx))
        }
        damageBands.resolve(rowHeightPx: bandRowHeightPx, surfaceHeightPx: Int(backBufferSize.height))
        if f.rowMode {
            damageBands.layerRows(
                originYPx: rootOriginYPx, rowCount: f.safeRowCount,
                rowHeightPx: bandRowHeightPx, into: &f.dirtyRows)
        }
        for entry in layerSnapshot.dropFirst() where !rootOnly {
            guard let state = entry.state else { continue }
            damageBands.layerRows(
                entry.layer,
                originYPx: Int(entry.layer.originPx.y.rounded(.down)),
                rowCount: f.layerResolvableRowCount(entry),
                surfaceCellHeightPx: bandRowHeightPx, into: &state.drawRows)
        }
    }

    /// The back-texture pass descriptor with the plan's load action.
    private func makeBackBufferPassDescriptor(
        _ f: inout MainSurfaceFrame, plan: SurfaceFramePlan, backTex: MTLTexture
    ) -> MTLRenderPassDescriptor {
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = backTex
        rpd.colorAttachments[0].storeAction = .store
        if plan.loadsPreviousContents {
            rpd.colorAttachments[0].loadAction = .load
            if f.useGpuScrollCopy {
                ZonvieCore.appLog("[draw] loadAction=.load (layerScrollCopy)")
            } else {
                ZonvieCore.appLog("[draw] loadAction=.load (blur=\(blurEnabled) hasPresentedOnce=\(hasPresentedOnce))")
            }
        } else {
            rpd.colorAttachments[0].loadAction = .clear
            // Use Neovim default background as clear color so viewport edges
            // and smooth-scroll gaps between rows blend in naturally.
            rpd.colorAttachments[0].clearColor = makeSurfaceClearColor(
                bgRGB: f.bgRGB,
                blurEnabled: blurEnabled
            )
            ZonvieCore.appLog("[draw] loadAction=.clear bg=\(String(format: "0x%06X", f.bgRGB)) alpha=\(rpd.colorAttachments[0].clearColor.alpha)")
        }
        return rpd
    }

    /// The render pass into the back texture: the root's rows, then the
    /// layers over them. Returns false when the encoder could not be made,
    /// having encoded nothing; the caller abandons the frame.
    private func encodeBackBufferPass(
        _ f: inout MainSurfaceFrame,
        plan: SurfaceFramePlan,
        rpd: MTLRenderPassDescriptor,
        cmd: MTLCommandBuffer,
        backTex: MTLTexture,
        view: MTKView,
        encodeStart t_encode_start: CFAbsoluteTime
    ) -> Bool {
        gpuSampler.attach(to: rpd, label: "main")
        gpuSampler.attachStats(to: rpd, label: "main")
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return false }

        // Viewport at exact grid pixel dimensions (see Step 2 in draw).
        // Safe to force unwrap: guard at top of draw() ensures pipeline/sampler are non-nil
        beginSurfaceRowPass(
            encoder: enc,
            viewportMetrics: f.viewportMetrics,
            pipeline: shared.pipeline!,
            atlasTexture: f.atlasTex,
            sampler: shared.sampler!,
            backgroundAlpha: f.backgroundAlpha,
            fixedFloatBands: f.fixedFloatBands,
            fixedFloatIntervals: f.fixedFloatIntervals,
            separatorFadePx: separatorFadePx,
            bindScrollOffsets: { bindSurfaceScrollOffsets(encoder: $0, offsets: f.scrollOffsets) }
        )

        // === PERF LOG: encode_setup → encode_rows boundary ===
        let t_encode_rows_start: CFAbsoluteTime = ZonvieCore.appLogEnabled ? CFAbsoluteTimeGetCurrent() : 0
        let encode_setup_us: Double = ZonvieCore.appLogEnabled ? (t_encode_rows_start - t_encode_start) * 1_000_000 : 0

        if plan.encodesRootRows {
            encodeRootRows(&f, enc: enc, rowPassPlan: plan.rowPassPlan, backTex: backTex, view: view)
        }
        // Under split islands the windows and floats are drawn into their
        // panes (encodeSplitPanes); the back buffer holds grid 1 alone.
        if plan.encodesHostedLayers, f.splitCards == nil {
            encodeLayerPass(&f, enc: enc, backTex: backTex, loadActionIsClear: !plan.loadsPreviousContents)
        }

        // === PERF LOG: encode_rows → encode_finalize boundary ===
        let t_encode_finalize_start: CFAbsoluteTime = ZonvieCore.appLogEnabled ? CFAbsoluteTimeGetCurrent() : 0
        let encode_rows_us: Double = ZonvieCore.appLogEnabled ? (t_encode_finalize_start - t_encode_rows_start) * 1_000_000 : 0

        enc.endEncoding()

        // === PERF LOG: Metalエンコード終了 ===
        if ZonvieCore.appLogEnabled {
            let t_encode_end = CFAbsoluteTimeGetCurrent()
            let encode_us = (t_encode_end - t_encode_start) * 1_000_000
            let encode_finalize_us = (t_encode_end - t_encode_finalize_start) * 1_000_000
            let dirtyRowCount = f.dirtyRows.count
            ZonvieCore.appLogPerf("[perf] draw_encode rowMode=\(f.rowMode) us=\(String(format: "%.1f", encode_us)) setup_us=\(String(format: "%.1f", encode_setup_us)) rows_us=\(String(format: "%.1f", encode_rows_us)) finalize_us=\(String(format: "%.1f", encode_finalize_us)) dirtyRows=\(dirtyRowCount)")
        }
        return true
    }

    /// The root grid's rows. WHICH rows is the frame decision's row-pass
    /// plan, shared with ExternalGridView; `use2Pass` says HOW.
    private func encodeRootRows(
        _ f: inout MainSurfaceFrame,
        enc: MTLRenderCommandEncoder,
        rowPassPlan: SurfaceRowPassPlan,
        backTex: MTLTexture,
        view: MTKView
    ) {
        // `.dirtyRowsAfterScrollBlit` is unreachable here: this surface
        // passes `rootScrollBlitVacatedBand: false`, its root being the
        // container grid.
        assert(rowPassPlan != .dirtyRowsAfterScrollBlit, "main surface has no root scroll blit")
        // Shared with ExternalGridView: the geometry every row below is
        // placed with, resolved once instead of at each call site.
        let rowGeometry = SurfaceRowGeometry(
            cellHeightPx: Int(f.cellHi),
            renderTarget: backTex,
            viewportMetrics: f.viewportMetrics,
            drawableSize: gridDrawableSize(view)
        )
        // Shared with ExternalGridView; this surface's root is grid 1.
        func resolvedSmoothRowState(_ logicalRow: Int) -> (vc: Int, vb: MTLBuffer, translationY: Float)? {
            resolveSurfaceSmoothRow(
                logicalRow: logicalRow,
                retainedRowBase: f.safeRowCount,
                retainedRows: f.retainedRows,
                rootGridId: Self.rootGridId,
                cellHeightPx: Int(f.cellHi),
                resolveRow: { f.resolveRow($0) }
            )
        }
        encodeSurfaceRootRowPass(
            encoder: enc,
            plan: rowPassPlan,
            useTwoPass: f.use2Pass,
            dirtyRows: f.dirtyRows,
            rowCount: f.safeRowCount,
            smoothRows: f.smoothRowRange,
            resolveRow: { f.resolveRow($0) },
            resolveSmoothRow: resolvedSmoothRowState,
            geometry: rowGeometry,
            scrollClearBand: nil,
            pipeline: shared.pipeline!,
            shared: shared,
            bgRGB: f.bgRGB,
            gridId: Self.rootGridId,
            damageBands: f.drawsBands ? damageBands.bands : []
        )
    }

    /// Non-root layers, back-to-front, on top of the root grid. Each
    /// gets its own pixel space and is clipped to its own rect. A layer
    /// whose grid has no rows yet draws nothing, which is what the
    /// core's layout contract requires.
    private func encodeLayerPass(
        _ f: inout MainSurfaceFrame,
        enc: MTLRenderCommandEncoder,
        backTex: MTLTexture,
        loadActionIsClear: Bool,
        /// Which layers, and how; see SurfaceLayerSelection.
        select: SurfaceLayerSelection = .frame,
        /// `.redraw` and `.under`: the target's logical extent, and where
        /// the surface's origin sits in it.
        redrawTarget: (originPx: simd_float2, extentPx: simd_float2)? = nil
    ) {
        // iBelowFloats: leave out FLOAT layers and draw the rest whole,
        // without touching the layers' draw state.
        var belowFloats = false
        // A window-chain pass: this one layer, whole, draw state untouched.
        var single: Int64? = nil
        var redrawClip: MTLScissorRect? = nil
        // A window-chain pass: the layers under this z, the same way.
        var zCut: Int? = nil
        switch select {
        case .frame: break
        case .belowFloats: belowFloats = true
        case .only(let gridId): single = gridId
        case .redraw(let gridId, let clip):
            single = gridId
            redrawClip = clip
        case .under(let z): zCut = z
        }
        let alone = single != nil || zCut != nil
        let whole = belowFloats || alone
        let surfaceCellHi = Int(f.cellHi)
        let use2Pass = f.use2Pass
        enc.setRenderPipelineState(shared.pipeline!)
        for entry in layerSnapshot.dropFirst() {
            let layer = entry.layer
            if belowFloats && layer.isFloat && !layer.isMsg { continue }
            if let single, layer.gridId != single { continue }
            if let zCut, layer.z >= zCut { continue }
            let cellHi = layer.rowHeightPx(surfaceCellHeightPx: surfaceCellHi)
            guard let set = entry.set else { continue }
            let rowCount = f.layerResolvableRowCount(entry)
            guard rowCount > 0 else { continue }
            // What this layer owes the frame; nil for a grid with no
            // draw state, which is treated as owing everything.
            let st = entry.state

            // Widening the scissor instead of moving a bodily displaced
            // layer would reach into the neighbouring float — they
            // stack edge to edge, an ease runs to more than two cells,
            // and a layer's background pass overwrites under blur.
            guard let placed = !alone
                ? f.placeLayer(
                    enc, layer, rows: rowCount,
                    scale: 1, targetWidth: backTex.width, targetHeight: backTex.height)
                : f.placeLayerAlone(
                    enc, layer, clip: redrawClip,
                    targetOriginPx: redrawTarget?.originPx,
                    targetExtentPx: redrawTarget?.extentPx
                        ?? simd_float2(Float(backTex.width), Float(backTex.height)))
            else { continue }
            let drawOriginPx = placed.drawOriginPx
            let bodilyMoved = placed.bodilyMoved
            let originX = Int(drawOriginPx.x.rounded(.down))
            let originY = Int(drawOriginPx.y.rounded(.down))
            let widthPx = layer.drawWidthPx(surfaceCellWidthPx: Int(f.cellWi))
            let scissorPadY = surfaceLayerScissorPadY(topPx: drawOriginPx.y)

            // This layer's rows, then the rows its own smooth scroll
            // retained; both in its grid-local space. The index list is
            // reused so a layer costs no allocation per frame.
            let retainedForLayerCount = collectLayerRetainedRows(layer, &f)

            // What one row of this layer owes the encoder. Shared by both
            // arms below so the gated path resolves rows the same way.
            /// Paint one empty layer row with the surface background.
            func clearEmptyLayerRow(_ enc: MTLRenderCommandEncoder, _ row: Int) {
                let topPx = row * cellHi
                drawSurfaceBackgroundClearBand(
                    enc,
                    clearBand: (clearTopPx: topPx, clearBottomPx: topPx + cellHi),
                    xRangePx: (leftPx: 0, rightPx: Float(widthPx)),
                    drawableHeight: Float(rowCount * cellHi),
                    bgRGB: f.bgRGB,
                    gridId: layer.gridId
                )
            }

            func resolveLayerRow(_ row: Int) -> (vc: Int, vb: MTLBuffer, translationY: Float)? {
                // Only the full-redraw arm asks for retained rows; on
                // the gated arm there are none by construction.
                resolveSurfaceLayerRow(
                    row,
                    set: set,
                    rowCount: rowCount,
                    retained: f.retained,
                    retainedIndices: self.retainedIndexScratch,
                    cellHeightPx: Float(cellHi)
                )
            }

            /// Overwrite every row in `rows` the core emptied, which
            /// encodeSurfaceRowDraws skips in every pass, so .load would
            /// keep its old glyphs — on the blur arm too. Returns the
            /// number of rows overwritten.
            ///
            /// A translucent layer overwrites nothing: its blended
            /// backgrounds composite over the layers beneath, which the
            /// bands redrew before it (collectDamageBands damages this
            /// layer's rows, or all of it when it redraws whole), so its
            /// old glyphs are already gone and a clear would erase what
            /// shows through.
            func clearEmptyLayerRows<S: Sequence>(_ rows: S) -> Int where S.Element == Int {
                if layer.isTranslucent { return 0 }
                var cleared = 0
                enc.setRenderPipelineState(use2Pass ? (shared.backgroundPipeline ?? shared.pipeline!) : shared.pipeline!)
                for row in rows where row >= 0 && row < rowCount && resolveLayerRow(row) == nil {
                    clearEmptyLayerRow(enc, row)
                    cleared += 1
                }
                return cleared
            }

            // Why this layer cannot be drawn from its dirty rows alone is
            // SurfaceFramePlan.layerNeedsAllRows.
            //
            // A dirty ROOT row is deliberately not a reason. Its
            // full-width background band does erase this layer's pixels,
            // but the band marks the layer rows it crosses where the
            // damage is produced, so they are already in drawRows.
            let drawAll = whole || f.layerNeedsAllRows(
                state: st,
                rowCount: rowCount,
                retainedRowCount: retainedForLayerCount,
                loadActionIsClear: loadActionIsClear
            )

            var encodedRows = 0
            if drawAll {
                // backTex may be loaded, not cleared, on this path.
                encodedRows += clearEmptyLayerRows(0..<rowCount)

                // Same pipeline choice as the root grid: under blur the
                // background pass overwrites rather than blending, so a
                // single-pass layer would darken its own background
                // against whatever it covers.
                if let eased = surfaceHScrollPlan(
                    hscrollDraws, gridId: layer.gridId, rowCount: rowCount,
                    cellWidthPx: layer.cellWidthPx > 0 ? layer.cellWidthPx : Int(f.cellWi),
                    cellHeightPx: cellHi, widthPx: widthPx,
                    heightPx: layer.drawHeightPx(rows: rowCount, surfaceCellHeightPx: surfaceCellHi)
                ) {
                    // A sideways ease and a vertical one never run together,
                    // so the rows a vertical step retained are not drawn.
                    encodedRows += encodeSurfaceHScrollRows(
                        encoder: enc,
                        plan: eased.plan,
                        kept: eased.kept,
                        rowCount: rowCount,
                        resolve: resolveLayerRow,
                        baseScissor: placed.scissor,
                        originXPx: originX,
                        originYPx: originY,
                        bindTransform: { dxPx in
                            bindLayerTransform(encoder: enc, LayerTransform(
                                originPx: drawOriginPx + simd_float2(dxPx, 0), extentPx: placed.extentPx))
                        },
                        pipeline: shared.pipeline!,
                        backgroundPipeline: shared.backgroundPipeline,
                        glyphPipeline: shared.glyphPipeline,
                        useTwoPass: use2Pass,
                        unifiedBlurPipeline: shared.unifiedBlurPipeline
                    )
                    if !whole {
                        hscrollLayerPlans.append((layer.gridId, eased.plan))
                        // hscroll_keys_ease reads dxPx to see the offset
                        // drawn decay, so the line is part of its contract.
                        ZonvieCore.appLog("[hscroll_draw] surface=\(Self.rootGridId) grid=\(layer.gridId) dxPx=\(eased.plan.newDxPx) oldSlot=\(eased.kept == nil ? -1 : eased.plan.oldSlot) oldDxPx=\(eased.plan.oldDxPx)")
                    }
                } else {
                    encodedRows += encodeSurfaceRowDraws(
                        encoder: enc,
                        rows: 0..<(rowCount + retainedForLayerCount),
                        resolve: resolveLayerRow,
                        pipeline: shared.pipeline!,
                        backgroundPipeline: shared.backgroundPipeline,
                        glyphPipeline: shared.glyphPipeline,
                        useTwoPass: use2Pass,
                        unifiedBlurPipeline: shared.unifiedBlurPipeline
                    )
                }
            } else {
                // The band this layer's GPU scroll copy vacated, in the
                // layer's own pixel space. Drawn before the rows: the
                // plan's dirty rows cover the band and must land on top.
                if let band = st!.drawBlitClearBand {
                    enc.setRenderPipelineState(use2Pass ? (shared.backgroundPipeline ?? shared.pipeline!) : shared.pipeline!)
                    drawSurfaceBackgroundClearBand(
                        enc,
                        clearBand: band,
                        xRangePx: (leftPx: 0, rightPx: Float(widthPx)),
                        drawableHeight: Float(rowCount * cellHi),
                        bgRGB: f.bgRGB,
                        gridId: layer.gridId
                    )
                }
                // One damage band at a time, clipped to the band and to
                // the layer the way a full redraw clips it, so a row's
                // ink reaches its neighbours here exactly as it does
                // there. A row the band only reaches through its extra
                // row is cleared and drawn under the same clip: outside
                // the band nothing of it lands.
                let layerBottomPx = originY + layer.drawHeightPx(rows: rowCount, surfaceCellHeightPx: surfaceCellHi) + scissorPadY
                for band in damageBands.bands {
                    guard let rows = SurfaceDamageBands.rows(
                        in: band, layer: layer, originYPx: originY, rowCount: rowCount,
                        surfaceCellHeightPx: surfaceCellHi
                    ) else { continue }
                    let top = max(Int(band.top_px), originY)
                    let bottom = min(Int(band.bottom_px), layerBottomPx)
                    guard let sr = clampScissor(
                        x: originX, y: top, width: widthPx, height: bottom - top,
                        targetWidth: backTex.width, targetHeight: backTex.height
                    ) else { continue }
                    enc.setScissorRect(sr)
                    encodedRows += clearEmptyLayerRows(rows)
                    encodedRows += encodeSurfaceRowDraws(
                        encoder: enc,
                        rows: rows,
                        resolve: resolveLayerRow,
                        pipeline: shared.pipeline!,
                        backgroundPipeline: shared.backgroundPipeline,
                        glyphPipeline: shared.glyphPipeline,
                        useTwoPass: use2Pass,
                        unifiedBlurPipeline: shared.unifiedBlurPipeline
                    )
                }
            }
            if whole { continue }
            st?.lastDrawnRowCount = rowCount
            // rows= counts the row draws encoded (drawn rows plus
            // overwritten empty ones); a quiet layer encodes none.
            // blit=1 means a GPU scroll copy shifted this layer, so
            // rows= counts only what the shift left stale.
            // committedY is where the core placed this layer; drawY is
            // where this frame puts it. Logged for the GUI harness, the
            // way [renderer] scroll offset carries the margin band:
            // float_stack_scroll_continuity asserts drawY never jumps a
            // whole cell between frames, which is the only way a float
            // teleporting for one frame can be caught without a person
            // watching it.
            ZonvieCore.appLog("[layer_draw] gridId=\(layer.gridId) rows=\(encodedRows) of=\(rowCount) blit=\(st?.drawBlitClearBand != nil ? 1 : 0) committedY=\(layer.originPx.y) drawY=\(drawOriginPx.y) moved=\(bodilyMoved ? 1 : 0)")
        }
        // Restore the surface's own pixel space and the full offset set
        // for the cursor pass: the loop above narrowed both to whatever
        // the last layer needed.
        bindLayerTransform(encoder: enc, f.viewportMetrics.layerTransform)
        bindSurfaceScrollOffsets(encoder: enc, offsets: f.scrollOffsets)
    }

    /// The bloom extract's vertices: the root's rows, every layer's rows,
    /// and the cursor.
    private func encodeGlowExtract(
        _ f: inout MainSurfaceFrame,
        enc: MTLRenderCommandEncoder,
        extractPipe: MTLRenderPipelineState,
        committedCursor: SurfaceCursorSlot
    ) {
        // Extract vertices: atlas + scroll offsets + row/main + cursor
        bindSurfaceGlowExtractState(
            encoder: enc,
            atlasTexture: f.atlasTex,
            sampler: shared.sampler!,
            backgroundAlpha: f.backgroundAlpha,
            bindScrollOffsets: { bindSurfaceScrollOffsets(encoder: $0, offsets: f.scrollOffsets) }
        )
        // The extract target's own size, which every scissor must stay inside.
        let glowTargetW = glowTextures.extractTex?.width ?? 1
        let glowTargetH = glowTextures.extractTex?.height ?? 1
        // Split islands: the pass maps the whole grid area (splitGridAreaMetrics),
        // so every placement below is restated for that extent.
        let split = f.splitCards
        let splitExtentPx = simd_float2(Float(backBufferSize.width), Float(backBufferSize.height))
        let splitRootBottomPx = split.map { Int($0.map.root_bottom_px) } ?? 0

        if let split, f.rowMode {
            // Grid 1's glyphs light where the composite shows them: each
            // segment moved to its place (a card's statusline, a full-width
            // row), never the lattice rows under the cards.
            let frame = f
            forEachPlacedRootSegment(
                split, enc: enc, surfaceOriginPx: f.rootLayerOrigin, extentPx: splitExtentPx, scale: 0.5,
                targetWidth: glowTargetW, targetHeight: glowTargetH
            ) { rows in
                encodeSurfaceResolvedRows(encoder: enc, rows: rows, resolve: { frame.resolveRow($0) })
            }
            enc.setScissorRect(MTLScissorRect(x: 0, y: 0, width: glowTargetW, height: glowTargetH))
        } else if f.rowMode {
            func resolvedSmoothRowState(_ logicalRow: Int) -> (vc: Int, vb: MTLBuffer, translationY: Float)? {
                resolveSurfaceSmoothRow(
                    logicalRow: logicalRow,
                    retainedRowBase: f.safeRowCount,
                    retainedRows: f.retainedRows,
                    rootGridId: Self.rootGridId,
                    cellHeightPx: Int(f.cellHi),
                    resolveRow: { f.resolveRow($0) }
                )
            }
            encodeSurfaceResolvedRows(encoder: enc, rows: f.smoothRowRange, resolve: resolvedSmoothRowState)
        }

        // Non-root layers glow too: under ext_multigrid every
        // editor row is one of these, so extracting only the root
        // grid leaves the whole screen unlit.
        if layerSnapshot.count > 1 {
            for entry in layerSnapshot.dropFirst() {
                let layer = entry.layer
                guard let set = entry.set else { continue }
                let rowCount = min(set.rowLogicalToSlot.count, layer.rows)
                guard rowCount > 0 else { continue }
                // Placed and clipped as the layer pass places it
                // (and as the external surface's glow does): a
                // shifted edge row or a retained row must neither
                // light nor occlude outside the layer's rect.
                guard let placed = f.placeLayer(
                    enc, layer, rows: rowCount,
                    scale: 0.5, targetWidth: glowTargetW, targetHeight: glowTargetH
                ) else { continue }
                // Split islands: the core already put each window at its
                // card, so only the pass's extent differs; a per-row offset
                // is carried onto it. A float or the message grid stops at
                // grid 1's mapped bottom, as the overlay cuts it.
                if split != nil {
                    bindLayerTransform(encoder: enc, LayerTransform(originPx: placed.drawOriginPx, extentPx: splitExtentPx))
                    bindSingleSurfaceScrollOffset(
                        encoder: enc,
                        offset: placed.bodilyMoved ? nil : surfaceScrollOffset(gridId: layer.gridId, offsets: f.scrollOffsets).map {
                            f.carriedScrollOffset($0, shiftYPx: 0, targetHeightPx: splitExtentPx.y)
                        })
                    if layer.isFloat || layer.isMsg {
                        guard let cut = makeSurfaceLayerScissor(
                            originPx: placed.drawOriginPx,
                            widthPx: layer.drawWidthPx(surfaceCellWidthPx: Int(f.cellWi)),
                            heightPx: min(layer.drawHeightPx(rows: rowCount, surfaceCellHeightPx: Int(f.cellHi)),
                                          splitRootBottomPx - Int(placed.drawOriginPx.y.rounded(.down))),
                            scale: 0.5, targetWidth: glowTargetW, targetHeight: glowTargetH) else { continue }
                        enc.setScissorRect(cut)
                    }
                }
                // Pass 0 attenuates what the layers below already
                // extracted by this layer's background coverage,
                // pass 1 adds this layer's own light. Back to front
                // over the layer list, which is the screen order the
                // extract pass otherwise has no way to honour.
                // The rows this layer's own smooth scroll retained
                // are drawn with its others (see resolveLayerRow),
                // so they light the same way. Glow forces .clear, so
                // a row missing here has no previous frame and no
                // root-side extraction to fall back on: the root
                // pass takes only gridId == 1 retained rows.
                let retainedForGlowCount = collectLayerRetainedRows(layer, &f)
                let cellHi = Float(layer.rowHeightPx(surfaceCellHeightPx: Int(f.cellHi)))
                encodeSurfaceLayerGlowRows(
                    encoder: enc,
                    rows: 0..<(rowCount + retainedForGlowCount),
                    resolve: { row in
                        resolveSurfaceLayerRow(
                            row,
                            set: set,
                            rowCount: rowCount,
                            retained: f.retained,
                            retainedIndices: self.retainedIndexScratch,
                            cellHeightPx: cellHi
                        )
                    },
                    occludePipeline: shared.glowOccludePipeline,
                    extractPipeline: extractPipe
                )
            }
            enc.setScissorRect(MTLScissorRect(x: 0, y: 0,
                width: glowTargetW, height: glowTargetH))
            bindSurfaceScrollOffsets(encoder: enc, offsets: f.scrollOffsets)
        }

        // Cursor glow
        // The surface's whole offset array stays bound. Skipped when a shader
        // owns the cursor: this pass runs before the chain, so ownership is
        // the only predicate available, and a halo baked here at the
        // undeformed native rect would show through the shader's own cursor.
        if !shared.shaderDrawsCursorNow(), f.cursorBlink, f.cursorCount > 0, let cvb = committedCursor.vertexBuffer {
            encodeSurfaceCursorGlowExtract(
                encoder: enc,
                vertexBuffer: cvb,
                vertexCount: f.cursorCount,
                layerOriginPx: f.cursorLayerOrigin,
                viewportMetrics: split == nil ? f.viewportMetrics : splitGridAreaMetrics(f),
                bindScrollOffsets: { _ in }
            )
        }
    }

    /// --- 2) Copy back buffer to drawable using render pass (replaces Blit) ---
    /// currentDrawable.texture can be a fresh texture each frame, so a
    /// dirty-region-only copy leaves the rest undefined: copy it whole.
    /// A render pass, not MTLBlitCommandEncoder, because blit shaders
    /// cannot be cached in MTLBinaryArchive and the XPC compiler service
    /// is unavailable after fork().
    ///
    /// User-supplied custom post-process shaders take over the
    /// backTex -> drawable step when configured in `.afterBloom`
    /// mode. See ExternalGridView.draw for the external-grid path,
    /// which drives the same chain through the same helper.
    /// Shared with ExternalGridView: the chain-or-copy ladder is one
    /// function now, and the two closures are the only places the
    /// surfaces differ.
    private func encodeBackBufferToDrawable(
        _ f: inout MainSurfaceFrame,
        cmd: MTLCommandBuffer, backTex: MTLTexture, drawable: CAMetalDrawable, view: MTKView,
        committedCursor: SurfaceCursorSlot
    ) -> SurfaceDrawablePresentation {
        // Cleared HERE, not at the gate: between the two this frame can
        // still give up (no drawable, semaphore busy, no back buffer), and
        // clearing early stranded the signal — `evaluate` reports a move
        // once, so a frame that consumed it and then bailed left every
        // later frame with nothing to say and the effect at its old place.
        shaderCursorMovedThisFrame = false
        f.cursorInShaderInput = false
        // False on a surface no window of which has a chain: every use below
        // is a term that is then false, or a branch that is then not taken.
        // Under split islands too: the core puts each window at its card, so
        // its plan rect in the pad is its grid area there.
        let hasWindowChains = !windowChains.isEmpty
        let runsChain = shared.customShaderPostProcess == .afterBloom
        // The main window's iCellAge is screen-space cells covering the
        // drawable, indexed with the shader's own formula
        // ((fragCoord - iGridOrigin) / iCellSize), so it only has to cover the
        // window, not agree with Neovim's grid size.
        let editInputs: SurfaceEditInputs? = !runsChain ? nil : SurfaceEditInputs.make(
            shared: shared, feedback: customShaderFeedback
        ) {
            var cols: UInt32 = 0, rows: UInt32 = 0
            zonvie_cell_age_surface_grid(
                Float(view.drawableSize.width), Float(view.drawableSize.height),
                cellWidthPx, cellHeightPx, &cols, &rows)
            return shared.cellAge.texture(
                grid: 1, cols: Int(cols), rows: Int(rows), device: shared.device)
        } cellText: {
            f.cellTextTexture
        } rowOffset: {
            // Rows the way the shader indexes them: from the drawable's top,
            // the same mapping iCellAge is sized with.
            customShaderRowOffset.texture(
                cols: Int((Float(view.drawableSize.width) / cellWidthPx).rounded(.up)),
                rows: Int((Float(view.drawableSize.height) / cellHeightPx).rounded(.up)),
                cellWidthPx: cellWidthPx, cellHeightPx: cellHeightPx,
                gridOriginPx: simd_float2(0, 0),
                viewportHeightPx: f.viewportMetrics.fragmentHeight,
                offsets: f.scrollOffsets,
                layerRect: { gid in
                    guard let e = layerSnapshot.first(where: { $0.layer.gridId == gid }) else { return nil }
                    return (e.layer.originPx, e.layer.cols, e.layer.rows)
                },
                device: shared.device)
        }
        let cursorVisible = f.cursorBlink && f.cursorCount > 0
        var belowFloats = encodeBelowFloats(&f, wanted: runsChain, cmd: cmd, backTex: backTex, view: view)
        var source = backTex
        let inset = gridInsetsPx
        let chain = shared.customShaderChain(decorated: false)
        // The native cursor is part of the frame a shader reads, as on the
        // other frontends and in Ghostty: a shader that bends or repaints
        // the page meets the cursor in it. The back buffer stays
        // cursor-free (a GPU scroll copy would drag the cursor's pixels
        // along), so the chain reads the pad texture, with the cursor drawn
        // into it. Taken on every shaded frame, cursor shown or not, so the
        // chain's input and the textures sized from it do not alternate
        // with the blink.
        let cursorInInput = surfaceCursorGoesInShaderInput(
            runsChain: runsChain, chainIsEmpty: chain.isEmpty, shaderDrawsCursor: shared.shaderDrawsCursorNow())
        // Split islands: the floats no single pane holds go to the retained
        // overlay, which the composite shows over the panes.
        if let split = f.splitCards {
            guard updateSplitOverlay(&f, split, cmd: cmd, view: view, inset: inset) else { return .notEncoded }
        } else {
            splitOverlayActive = false
        }
        if gridDrawableSize(view) != view.drawableSize || cursorInInput || hasWindowChains || f.splitCards != nil {
            guard let padded = encodeGridInsetPad(f, cmd: cmd, backTex: backTex, view: view, inset: inset) else {
                return .notEncoded
            }
            source = padded
            // Before the window chains, as the halos are in the back buffer
            // without split islands: a chained window's paste covers them.
            if f.glowOnPad {
                guard encodePadGlowComposite(f, cmd: cmd, target: padded, backTex: backTex, inset: inset) else {
                    return .notEncoded
                }
            }
            if let below = belowFloats {
                belowFloats = padBelowFloats(f, cmd: cmd, below: below, view: view, inset: inset)
            }
        }
        // Built once per frame: makeShaderUniforms advances iFrame and
        // iTimeDelta on every call, and the window chains derive theirs from
        // the value the whole-surface chain gets.
        func makeSurfaceUniforms(logCursor: Bool = true) -> zonvie_shader_uniforms {
            var u = shared.makeShaderUniforms(
                screenResolution: view.drawableSize,
                windowOffset: .zero,
                windowSize: view.drawableSize,
                backingScale: backingScale,
                cursorVisible: cursorVisible,
                cmdlineCursorVisible: f.cursorBlink,
                gridOrigin: CGPoint(x: inset.left, y: inset.top),
                logCursor: logCursor,
                lastLoggedCursor: &lastLoggedShaderCursor
            )
            (view as? MetalTerminalView)?.core?.fillShaderColors(&u)
            SharedRenderResources.fillShaderLayers(
                &u, layers: layerSnapshot, rootGridId: Self.rootGridId,
                rootRows: layerSnapshot.first(where: { $0.layer.gridId == Self.rootGridId })?.layer.rows ?? 0,
                rootHasFont: false,
                gridOrigin: .zero, cellWidthPx: cellWidthPx, cellHeightPx: cellHeightPx,
                scratch: &shaderLayerScratch)
            return u
        }
        var windowStageUniforms: zonvie_shader_uniforms? = nil
        if hasWindowChains {
            // The pad is the copy of the frame the whole-surface chain reads
            // (or the plain copy presents); the back buffer is retained
            // across frames, so nothing is pasted into it.
            // The cursor rect is logged as handed to a shader only on a
            // surface whose own chain reads these uniforms.
            let surfaceChainRuns = runsChain && !chain.isEmpty
            let surfaceUniforms = makeSurfaceUniforms(logCursor: surfaceChainRuns)
            windowStageUniforms = surfaceUniforms
            guard encodeWindowChainStage(
                &f, cmd: cmd, pad: source, belowFloats: belowFloats,
                surfaceUniforms: surfaceUniforms, view: view, inset: inset,
                committedCursor: committedCursor,
                surfaceChainDrawsCursor: surfaceChainRuns && shared.shaderDrawsCursorNow()
            ) else {
                return .notEncoded
            }
        }
        // The window stage sets cursorInShaderInput when the cursor is on a
        // window with a chain: it is then in that chain's input, or that
        // chain draws it, and it goes into the pad in neither case.
        if cursorInInput, !f.cursorInShaderInput {
            guard encodeCursorOverlay(&f, cmd: cmd, target: source, committedCursor: committedCursor) else {
                return .notEncoded
            }
            f.cursorInShaderInput = true
        }
        return encodeSurfaceBackBufferToDrawable(
            cmd: cmd,
            backTex: source,
            drawableTexture: drawable.texture,
            customShaderPipelines: chain,
            runsCustomShaderChain: runsChain,
            customShaderPong: customShaderPong,
            pongSize: view.drawableSize,
            copyPipeline: shared.copyPipeline,
            copyVertexBuffer: shared.copyVertexBuffer,
            sampler: shared.sampler,
            bilinearSampler: shared.bilinearSampler,
            editInputs: editInputs,
            belowFloats: belowFloats,
            makeUniforms: { windowStageUniforms ?? makeSurfaceUniforms() },
            prepareCopy: { copyRPD in
                // Full 4-stage sampling (vertex + fragment) on the copy
                // pass to investigate why it measures ~2.9ms vs ~0.7ms
                // theoretical.
                gpuSampler.attachFull(to: copyRPD, label: "copy")
                gpuSampler.attachStats(to: copyRPD, label: "copy")
            }
        )
    }

    /// Draw thread, from the committed snapshot. Brings `windowChains` in
    /// line with the layers this frame draws and the chains compiled for
    /// them; the one place their textures are made. Returns whether a window
    /// gained, lost or changed its chain or its textures.
    private func reconcileWindowChains(cellWidthPx: Int, cellHeightPx: Int, host: MetalTerminalView?) -> Bool {
        guard let pixelFormat = host?.colorPixelFormat ?? backBuffer?.pixelFormat else {
            // Nothing to size the textures by yet; the next frame asks again.
            windowChainSignature.layout = .max
            return false
        }
        return windowChains.reconcile(
            layers: layerSnapshot, cellWidthPx: cellWidthPx, cellHeightPx: cellHeightPx,
            shared: shared, pixelFormat: pixelFormat)
    }

    /// The window chains of this frame, composed into `pad`, the copy of the
    /// frame that is presented or handed to the whole-surface chain
    /// (SurfaceWindowChains.encodeStage). Every layer but the root takes a
    /// plan entry at its draw rect in the pad; the root has no chain and lies
    /// under every layer. `f.cursorInShaderInput` is set when a window's
    /// chain has the cursor, so the caller draws it nowhere else.
    ///
    /// Returns false when a pass could not be encoded; the caller abandons
    /// the frame.
    private func encodeWindowChainStage(
        _ f: inout MainSurfaceFrame,
        cmd: MTLCommandBuffer, pad: MTLTexture, belowFloats: MTLTexture?,
        surfaceUniforms: zonvie_shader_uniforms, view: MTKView,
        inset: (left: CGFloat, right: CGFloat, top: CGFloat),
        committedCursor: SurfaceCursorSlot,
        surfaceChainDrawsCursor: Bool
    ) -> Bool {
        let surfaceCellWi = Int(f.cellWi)
        let surfaceCellHi = Int(f.cellHi)
        let padOriginPx = simd_float2(Float(inset.left), Float(inset.top))

        // planLayers[i] is layerSnapshot[i + 1] (windowChainLayer).
        assert(layerSnapshot.first?.layer.gridId == Self.rootGridId,
               "layerSnapshot must start with the root for planLayers[i] == layerSnapshot[i + 1]")
        windowChains.beginPlan()
        for entry in layerSnapshot.dropFirst() {
            let layer = entry.layer
            let layerOffset = surfaceScrollOffset(gridId: layer.gridId, offsets: f.scrollOffsets)
            let originPx = (layerOffset?.move_all ?? 0) != 0
                ? displacedLayerOriginPx(
                    originPx: layer.originPx, offset: layerOffset!,
                    viewportHeightPx: f.viewportMetrics.fragmentHeight)
                : layer.originPx
            let widthPx = layer.drawWidthPx(surfaceCellWidthPx: surfaceCellWi)
            let heightPx = layer.drawHeightPx(rows: layer.rows, surfaceCellHeightPx: surfaceCellHi)
            windowChains.appendPlanLayer(
                gridId: layer.gridId,
                xPx: Int((originPx.x + padOriginPx.x).rounded(.down)),
                yPx: Int((originPx.y + padOriginPx.y).rounded(.down)),
                wPx: widthPx,
                hPx: heightPx + surfaceLayerScissorPadY(topPx: originPx.y + padOriginPx.y),
                z: layer.z, drawWidthPx: widthPx, drawHeightPx: heightPx)
        }
        if windowChains.endPlan() {
            // Drawn plain for this frame and reconciled before the next.
            windowChainSignature.layout = .max
            (view as? MetalTerminalView)?.requestRedraw()
        }

        windowChainContext = (
            padOriginPx: padOriginPx,
            padExtentPx: simd_float2(Float(view.drawableSize.width), Float(view.drawableSize.height)),
            view: view, cursorVertexBuffer: committedCursor.vertexBuffer,
            surfaceRootRows: UInt32(clamping:
                layerSnapshot.first(where: { $0.layer.gridId == Self.rootGridId })?.layer.rows ?? 0))
        defer { windowChainContext = nil }
        return windowChains.encodeStage(
            &f, host: self, cmd: cmd, pad: pad, belowFloats: belowFloats,
            surfaceUniforms: surfaceUniforms,
            // The grid the cursor rect of `surfaceUniforms` belongs to.
            cursorGridId: shared.shaderCursor.snapshot().gridId,
            // The rect is in drawable pixels, which the pad's are.
            padOriginInCursorSpacePx: (0, 0),
            surfaceChainDrawsCursor: surfaceChainDrawsCursor,
            clearColor: makeSurfaceClearColor(bgRGB: f.bgRGB, blurEnabled: blurEnabled),
            shared: shared)
    }

    /// The row-pass state of a window-chain pass: one layer on a target of
    /// `extentPx` whose viewport starts at its origin. No fixed-float mask:
    /// the layers above are redrawn over this one where they cover it.
    private func beginWindowChainLayerPass(
        _ f: MainSurfaceFrame, enc: MTLRenderCommandEncoder, extentPx: simd_float2, separatorFadePx: Float
    ) {
        beginSurfaceRowPass(
            encoder: enc,
            viewportMetrics: SurfaceViewportMetrics(
                viewportWidth: Double(extentPx.x), viewportHeight: Double(extentPx.y),
                drawableSize: CGSize(width: Double(extentPx.x), height: Double(extentPx.y))),
            pipeline: shared.pipeline!,
            atlasTexture: f.atlasTex,
            sampler: shared.sampler!,
            backgroundAlpha: f.backgroundAlpha,
            fixedFloatBands: [],
            fixedFloatIntervals: [],
            separatorFadePx: separatorFadePx,
            bindScrollOffsets: { bindSingleSurfaceScrollOffset(encoder: $0, offset: nil) }
        )
    }

    /// iBelowFloats: the root's rows and every non-FLOAT layer, redrawn whole
    /// over the default background, without the cursor. The back buffer
    /// cannot serve: its retained rows have the floats baked in. Encodes
    /// nothing and drops the textures unless a loaded shader reads it.
    private func encodeBelowFloats(
        _ f: inout MainSurfaceFrame, wanted: Bool, cmd: MTLCommandBuffer, backTex: MTLTexture, view: MTKView
    ) -> MTLTexture? {
        // The chain this surface runs, not the aggregate: the decorated
        // chain is compiled separately and can differ.
        guard wanted, shared.customShaderChain(decorated: false).contains(where: \.usesBelowFloats) else {
            belowFloatsTexture = nil
            belowFloatsPadTexture = nil
            return nil
        }
        // The back buffer's extent, so the chain's uvScale maps both.
        if belowFloatsTexture?.width != backTex.width || belowFloatsTexture?.height != backTex.height {
            belowFloatsTexture = shared.device.makeTexture(descriptor: makeSurfaceTextureDescriptor(
                size: CGSize(width: backTex.width, height: backTex.height),
                pixelFormat: backTex.pixelFormat,
                usage: [.renderTarget, .shaderRead]))
        }
        guard let below = belowFloatsTexture else { return nil }
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = below
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].clearColor = makeSurfaceClearColor(bgRGB: f.bgRGB, blurEnabled: blurEnabled)
        rpd.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return nil }
        enc.label = "BelowFloats"
        beginSurfaceRowPass(
            encoder: enc,
            viewportMetrics: f.viewportMetrics,
            pipeline: shared.pipeline!,
            atlasTexture: f.atlasTex,
            sampler: shared.sampler!,
            backgroundAlpha: f.backgroundAlpha,
            fixedFloatBands: f.fixedFloatBands,
            fixedFloatIntervals: f.fixedFloatIntervals,
            separatorFadePx: separatorFadePx,
            bindScrollOffsets: { bindSurfaceScrollOffsets(encoder: $0, offsets: f.scrollOffsets) }
        )
        if f.rowMode {
            encodeRootRows(&f, enc: enc, rowPassPlan: .allRowsWithRetained, backTex: below, view: view)
        }
        if layerSnapshot.count > 1 {
            encodeLayerPass(&f, enc: enc, backTex: below, loadActionIsClear: true, select: .belowFloats)
        }
        enc.endEncoding()
        return below
    }

    /// `below` placed at the grid inset the way encodeGridInsetPad places the
    /// back buffer, so iBelowFloats shares iChannel0's space and surround.
    private func padBelowFloats(
        _ f: MainSurfaceFrame, cmd: MTLCommandBuffer, below: MTLTexture, view: MTKView,
        inset: (left: CGFloat, right: CGFloat, top: CGFloat)
    ) -> MTLTexture? {
        guard let copyPipe = shared.copyPipeline, let copyVB = shared.copyVertexBuffer,
              let samp = shared.sampler else { return nil }
        // Exactly iChannel0's pad extent: the chain maps every input with
        // one uvScale, taken from that pad.
        guard let channel0Pad = insetPadTexture else { return nil }
        if belowFloatsPadTexture?.width != channel0Pad.width || belowFloatsPadTexture?.height != channel0Pad.height {
            belowFloatsPadTexture = shared.device.makeTexture(descriptor: makeSurfaceTextureDescriptor(
                size: CGSize(width: channel0Pad.width, height: channel0Pad.height),
                pixelFormat: view.colorPixelFormat,
                usage: [.renderTarget, .shaderRead]))
        }
        guard let padded = belowFloatsPadTexture else { return nil }
        // Composited exactly as iChannel0 is (encodePanes), the ground round
        // a card included. The copy below only stands in when the panes
        // pipeline could not be built.
        if shared.panesPipeline != nil {
            fillPanes(f, content: below, view: view, inset: inset)
            return encodePanes(f, cmd: cmd, padded: padded, view: view)
        }
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = padded
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].clearColor = makeSurfaceClearColor(bgRGB: f.bgRGB, blurEnabled: blurEnabled)
        rpd.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return nil }
        let grid = gridDrawableSize(view)
        enc.setViewport(MTLViewport(originX: Double(inset.left), originY: Double(inset.top),
                                    width: Double(grid.width), height: Double(grid.height), znear: 0, zfar: 1))
        enc.setRenderPipelineState(copyPipe)
        enc.setVertexBuffer(copyVB, offset: 0, index: 0)
        var scale = surfaceUVScale(logicalSize: grid, capacity: below)
        enc.setVertexBytes(&scale, length: MemoryLayout<SIMD2<Float>>.size, index: 1)
        enc.setFragmentTexture(below, index: 0)
        enc.setFragmentSamplerState(samp, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        enc.endEncoding()
        return padded
    }

    /// The back buffer placed at the left/top insets of a full-drawable
    /// texture whose remainder is the default background. Persistent texture,
    /// reallocated only when its capacity changes.
    private func encodeGridInsetPad(
        _ f: MainSurfaceFrame, cmd: MTLCommandBuffer, backTex: MTLTexture, view: MTKView, inset: (left: CGFloat, right: CGFloat, top: CGFloat)
    ) -> MTLTexture? {
        guard let copyPipe = shared.copyPipeline, let copyVB = shared.copyVertexBuffer,
              let samp = shared.sampler else { return nil }
        let full = view.drawableSize
        let capacity = surfaceTextureCapacity(current: insetPadTexture, logicalSize: full, inLiveResize: view.inLiveResize)
        if insetPadTexture?.width != capacity.widthPx || insetPadTexture?.height != capacity.heightPx {
            insetPadTexture = shared.device.makeTexture(descriptor: makeSurfaceTextureDescriptor(
                size: CGSize(width: capacity.widthPx, height: capacity.heightPx),
                pixelFormat: view.colorPixelFormat,
                usage: [.renderTarget, .shaderRead]))
        }
        guard let padded = insetPadTexture else { return nil }
        // Without the panes pipeline the card is left undrawn: the plain pad
        // below still puts the grid at its inset.
        if shared.panesPipeline != nil {
            fillPanes(f, content: backTex, view: view, inset: inset)
            return encodePanes(f, cmd: cmd, padded: padded, view: view)
        }
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = padded
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].clearColor = makeSurfaceClearColor(bgRGB: f.bgRGB, blurEnabled: blurEnabled)
        rpd.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return nil }
        let grid = gridDrawableSize(view)
        enc.setViewport(MTLViewport(originX: Double(inset.left), originY: Double(inset.top),
                                    width: Double(grid.width), height: Double(grid.height), znear: 0, zfar: 1))
        enc.setRenderPipelineState(copyPipe)
        enc.setVertexBuffer(copyVB, offset: 0, index: 0)
        var scale = surfaceUVScale(logicalSize: grid, capacity: backTex)
        enc.setVertexBytes(&scale, length: MemoryLayout<SIMD2<Float>>.size, index: 1)
        enc.setFragmentTexture(backTex, index: 0)
        enc.setFragmentSamplerState(samp, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        enc.endEncoding()
        return padded
    }

    /// A rectangle of the surface drawn from one texture, the unit the
    /// composite works in (DESIGN.md 8.8). Without split islands a surface
    /// has one: the back buffer at the grid inset, frameless, or inside the
    /// editor card when the titlebar layout is an island. With split islands
    /// each split window is a card pane with a texture of its own, and each
    /// full-width grid 1 block outside the cards (tabline, cmdline) a
    /// frameless pane cut from the back buffer.
    struct SurfacePane {
        var texture: MTLTexture
        /// Where the texture shows, drawable px (minX, minY, maxX, maxY).
        var contentRectPx: SIMD4<Float>
        /// Where the texture's logical (0, 0) lands (x, y) and its logical
        /// size (z, w), drawable px.
        var texRectPx: SIMD4<Float>
        /// A rounded, bordered card, drawable px; nil draws the pane frameless.
        var cardRectPx: SIMD4<Float>?
        var radiusPx: Float
        /// A frameless pane whose cells span only this x range (minX, maxX):
        /// past it, to the content rect's edges, the edge cells' background
        /// colours (`edgeBg`) run on.
        var cellSpanPx: SIMD2<Float>? = nil
        /// The left and right edge cells' backgrounds, RGBA8; 0 is the
        /// default background.
        var edgeBg: SIMD2<UInt32> = .zero
    }
    /// The panes of the frame being composited, reused so a frame does not
    /// allocate. Draw thread only.
    private var panes: [SurfacePane] = []
    private var paneEntriesScratch = [PaneEntry](
        repeating: PaneEntry(card: .zero, content: .zero, texRect: .zero, uvScale: .zero, framed: 0, texIndex: 0),
        count: surfacePanesMax + 1)
    private var paneTexturesScratch: [MTLTexture] = []

    /// This frame's panes. `content` is the back buffer, or a texture placed
    /// like it (iBelowFloats): the one pane without split islands, the
    /// source of the full-width rows with them.
    private func fillPanes(_ f: MainSurfaceFrame, content: MTLTexture, view: MTKView, inset: (left: CGFloat, right: CGFloat, top: CGFloat)) {
        let full = view.drawableSize
        let grid = gridDrawableSize(view)
        let ox = Float(inset.left), oy = Float(inset.top)
        panes.removeAll(keepingCapacity: true)
        guard let split = f.splitCards else {
            let rect = SIMD4(ox, oy, ox + Float(grid.width), oy + Float(grid.height))
            panes.append(SurfacePane(
                texture: content, contentRectPx: rect,
                texRectPx: SIMD4(ox, oy, Float(grid.width), Float(grid.height)),
                cardRectPx: island.map {
                    SIMD4(Float($0.leftPx), Float($0.topPx), Float(full.width - $0.rightPx), Float(full.height - $0.bottomPx))
                },
                radiusPx: Float(island?.radiusPx ?? 0)))
            return
        }
        let radius = Float((EditorCardLayout.radiusPt * backingScale).rounded())
        for c in split.cards where panes.count < Int(ZONVIE_SPLIT_MAX) {
            guard let tex = splitPaneTextures[c.grid_id] else { continue }
            let rect = SIMD4(ox + Float(c.x_px), oy + Float(c.y_px),
                             ox + Float(c.x_px + c.w_px), oy + Float(c.y_px + c.h_px))
            panes.append(SurfacePane(
                texture: tex, contentRectPx: rect,
                texRectPx: SIMD4(rect.x, rect.y, Float(c.w_px), Float(c.h_px)),
                cardRectPx: rect, radiusPx: radius))
        }
        // The full-width rows: grid 1 runs on in plain cells from the
        // segment's cell, which the back buffer holds at its lattice place.
        // Each row spans the cards' outer edges, so it lines up with them on
        // both sides; past its cells it shows the default background.
        let cw = Int(f.cellWi), ch = Int(f.cellHi)
        var spanLeft = Int32.max, spanRight = Int32.min
        var cardsTop = Int32.max, cardsBottom = Int32.min
        for c in split.cards {
            spanLeft = min(spanLeft, c.x_px)
            spanRight = max(spanRight, c.x_px + c.w_px)
            cardsTop = min(cardsTop, c.y_px)
            cardsBottom = max(cardsBottom, c.y_px + c.h_px)
        }
        forEachRootSegment(split) { s, inCard in
            guard inCard == nil, panes.count < surfacePanesMax else { return }
            let texX = Int(s.x_px) - Int(s.col) * cw
            // Rows above or below every card span the cards' outer edges; a
            // statusline in a gap spans the card above it. Past its cells the
            // row's edge cells run on (cellSpanPx), so a highlighted row
            // reaches those edges.
            let cellsRight = Int(s.x_px) + Int(s.cols) * cw
            let fullWidth = s.y_px < cardsTop || s.y_px >= cardsBottom
            var left = Int(s.x_px), right = cellsRight
            if fullWidth {
                left = min(Int(spanLeft), left)
                right = max(Int(spanRight), right)
            } else {
                var above: zonvie_card? = nil
                for c in split.cards where c.x_px <= s.x_px && s.x_px < c.x_px + c.w_px && c.y_px + c.h_px <= s.y_px {
                    if above == nil || c.y_px + c.h_px > above!.y_px + above!.h_px { above = c }
                }
                if let above {
                    left = min(Int(above.x_px), left)
                    right = max(Int(above.x_px + above.w_px), right)
                }
            }
            // One pane per row: each row runs on in its own edge cells'
            // background colours (never their glyph ink).
            for r in 0..<Int(s.rows) where panes.count < surfacePanesMax {
                let row = Int(s.row) + r
                let top = Int(s.y_px) + r * ch
                panes.append(SurfacePane(
                    texture: content,
                    contentRectPx: SIMD4(ox + Float(left), oy + Float(top), ox + Float(right), oy + Float(top + ch)),
                    texRectPx: SIMD4(ox + Float(texX), oy + Float(Int(s.y_px) - Int(s.row) * ch),
                                     Float(Int(s.col + s.cols) * cw), Float(grid.height)),
                    cardRectPx: nil, radiusPx: 0,
                    cellSpanPx: SIMD2(ox + Float(s.x_px), ox + Float(cellsRight)),
                    edgeBg: SIMD2(rootCellBgPacked(f, row: row, col: Int(s.col), cellW: cw),
                                  rootCellBgPacked(f, row: row, col: Int(s.col + s.cols) - 1, cellW: cw))))
            }
        }
    }

    /// DECO_VISUAL_MASK in Shaders.metal: ZONVIE_DECO_UNDERCURL..CURSOR (bits
    /// 0-6), OVERLINE (8), SOLID_GLYPH (11). A quad with none of them and
    /// uv.x < 0 is a plain background.
    private static let decoVisualMask: UInt32 = 0x7F | (1 << 8) | (1 << 11)

    /// Grid 1 cell (row, col)'s background colour as RGB8 (top byte 1), from
    /// the row's plain background quad over the cell's centre; 0 when the row
    /// has none there (the default background is drawn by the clear).
    private func rootCellBgPacked(_ f: MainSurfaceFrame, row: Int, col: Int, cellW: Int) -> UInt32 {
        guard col >= 0, let r = f.resolveRow(row) else { return 0 }
        let cx = (Float(col) + 0.5) * Float(cellW)
        let v = r.vb.contents().bindMemory(to: Vertex.self, capacity: max(1, r.vc))
        var i = 0
        var found: SIMD4<Float>? = nil
        while i + 2 < r.vc {
            let a = v[i], b = v[i + 1], c = v[i + 2]
            i += 3
            guard a.texCoord.x < 0, a.deco_flags & Self.decoVisualMask == 0 else { continue }
            if min(a.position.x, b.position.x, c.position.x) <= cx && cx < max(a.position.x, b.position.x, c.position.x) {
                found = a.color   // a later quad over the same cell wins, as it draws later
            }
        }
        guard let col4 = found else { return 0 }
        func byte(_ x: Float) -> UInt32 { UInt32(max(0, min(255, (x * 255).rounded()))) }
        // Top byte 1 marks a colour: it keeps the word from reading as 0
        // and, carried as a float's bits, from a NaN pattern.
        return byte(col4.x) | byte(col4.y) << 8 | byte(col4.z) << 16 | 1 << 24
    }

    /// Each grid 1 segment of `split` with the card that holds it (a
    /// window's statusline), or nil for a full-width row outside the cards.
    private func forEachRootSegment(_ split: SplitCards, _ body: (zonvie_root_segment, zonvie_card?) -> Void) {
        let cw = Int32(max(1, cellWidthPx.rounded(.up))), ch = Int32(max(1, cellHeightPx.rounded(.up)))
        withUnsafeBytes(of: split.map.segments) { raw in
            let segs = raw.bindMemory(to: zonvie_root_segment.self)
            for i in 0..<min(Int(split.map.segment_count), segs.count) {
                let s = segs[i]
                let right = s.x_px + Int32(s.cols) * cw, bottom = s.y_px + Int32(s.rows) * ch
                let card = split.cards.first {
                    s.x_px >= $0.x_px && s.y_px >= $0.y_px && right <= $0.x_px + $0.w_px && bottom <= $0.y_px + $0.h_px
                }
                body(s, card)
            }
        }
    }

    /// The composite (vs_panes / ps_panes): the pass clears to the ground,
    /// then draws one quad per pane, last pane first so where quads meet the
    /// first pane decides, and the overlay last. The ground is the default
    /// background unless a pane is a card.
    private func encodePanes(
        _ f: MainSurfaceFrame, cmd: MTLCommandBuffer, padded: MTLTexture, view: MTKView
    ) -> MTLTexture? {
        guard let pipe = shared.panesPipeline, let samp = shared.sampler else { return nil }
        let full = view.drawableSize
        let alpha = Float(resolveSurfaceClearAlpha(blurEnabled: blurEnabled, decoratedSurface: false))
        func rgba(_ c: UInt32) -> SIMD4<Float> {
            SIMD4(Float((c >> 16) & 0xFF) / 255, Float((c >> 8) & 0xFF) / 255, Float(c & 0xFF) / 255, alpha)
        }
        let framed = panes.contains { $0.cardRectPx != nil }
        let ground: UInt32
        if !framed {
            ground = f.bgRGB
        } else if let cached = islandGroundForBg, cached.bg == f.bgRGB {
            ground = cached.ground
        } else {
            ground = TabSidebarView.islandGroundRGB(bgRGB: f.bgRGB)
            islandGroundForBg = (f.bgRGB, ground)
        }
        paneTexturesScratch.removeAll(keepingCapacity: true)
        let count = min(panes.count, surfacePanesMax)
        func slot(_ t: MTLTexture) -> Float {
            if let i = paneTexturesScratch.firstIndex(where: { $0 === t }) { return Float(i) }
            paneTexturesScratch.append(t)
            return Float(paneTexturesScratch.count - 1)
        }
        // Last pane first: a quad drawn later replaces an earlier one, and
        // the first pane is to win where two quads meet.
        for i in 0..<count {
            let pane = panes[count - 1 - i]
            let span = pane.cellSpanPx
            paneEntriesScratch[i] = PaneEntry(
                card: pane.cardRectPx ?? span.map {
                    SIMD4($0.x, Float(bitPattern: pane.edgeBg.x), $0.y, Float(bitPattern: pane.edgeBg.y))
                } ?? pane.contentRectPx,
                content: pane.contentRectPx,
                texRect: pane.texRectPx,
                uvScale: surfaceUVScale(logicalSize: CGSize(width: CGFloat(pane.texRectPx.z), height: CGFloat(pane.texRectPx.w)),
                                        capacity: pane.texture),
                framed: pane.cardRectPx != nil ? 1 : span != nil ? 3 : 0,
                texIndex: slot(pane.texture))
        }
        var instances = count
        if f.splitCards != nil, splitOverlayActive, let overlay = splitOverlayTexture {
            let r = splitOverlayRect
            paneEntriesScratch[instances] = PaneEntry(
                card: r, content: r, texRect: SIMD4(r.x, r.y, 1, 1),
                uvScale: SIMD2(1 / Float(overlay.width), 1 / Float(overlay.height)),
                framed: 2, texIndex: slot(overlay))
            instances += 1
        }
        let groundRGBA = rgba(ground)
        var header = PanesHeader(
            bg: rgba(f.bgRGB), ground: groundRGBA,
            radius: panes.first(where: { $0.cardRectPx != nil })?.radiusPx ?? 0,
            drawableSize: SIMD2(Float(full.width), Float(full.height)))
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = padded
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].clearColor = MTLClearColor(
            red: Double(groundRGBA.x), green: Double(groundRGBA.y), blue: Double(groundRGBA.z), alpha: Double(groundRGBA.w))
        rpd.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return nil }
        enc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(full.width), height: Double(full.height), znear: 0, zfar: 1))
        enc.setRenderPipelineState(pipe)
        for (i, tex) in paneTexturesScratch.enumerated() { enc.setFragmentTexture(tex, index: i) }
        enc.setFragmentSamplerState(samp, index: 0)
        enc.setVertexBytes(&header, length: MemoryLayout<PanesHeader>.stride, index: 0)
        enc.setFragmentBytes(&header, length: MemoryLayout<PanesHeader>.stride, index: 0)
        paneEntriesScratch.withUnsafeBytes { raw in
            let len = max(1, instances) * MemoryLayout<PaneEntry>.stride
            enc.setVertexBytes(raw.baseAddress!, length: len, index: 1)
            enc.setFragmentBytes(raw.baseAddress!, length: len, index: 1)
        }
        if instances > 0 {
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: instances)
        }
        enc.endEncoding()
        return padded
    }

    /// Split panes' textures by window grid id, card-sized. Draw thread only.
    private var splitPaneTextures: [Int64: MTLTexture] = [:]
    private var splitPaneGoneScratch: [Int64] = []
    /// Textures of closed or outgrown panes, kept for the next pane they fit.
    private var splitTexturePool: [MTLTexture] = []
    private static let splitTexturePoolMax = 6
    /// How far past a pane's size its texture may run: live resize reuses one
    /// texture over steps within it, and a new one is made this much larger.
    /// Small: every pass over a pane loads or clears and stores its whole
    /// texture, slack included.
    private static let splitTextureSlackPx = 32

    private static func splitTexture(_ t: MTLTexture, fits w: Int, _ h: Int, _ format: MTLPixelFormat) -> Bool {
        t.pixelFormat == format && t.width >= w && t.height >= h
            && t.width <= w + 2 * splitTextureSlackPx && t.height <= h + 2 * splitTextureSlackPx
    }

    /// A texture for a split pane or the overlay of at least `width` x
    /// `height`: `held` when it fits, else one from the pool, else a new one
    /// rounded up by the slack. A `held` that no longer fits goes to the pool.
    /// The composite and the passes read only the logical size from it.
    private func splitTexture(
        replacing held: MTLTexture?, width w: Int, height h: Int, pixelFormat: MTLPixelFormat, label: String
    ) -> MTLTexture? {
        if let held, Self.splitTexture(held, fits: w, h, pixelFormat) { return held }
        if let held { poolSplitTexture(held) }
        if let i = splitTexturePool.firstIndex(where: { Self.splitTexture($0, fits: w, h, pixelFormat) }) {
            let t = splitTexturePool.remove(at: i)
            t.label = label
            return t
        }
        let slack = Self.splitTextureSlackPx
        let cw = (w + slack - 1) / slack * slack, ch = (h + slack - 1) / slack * slack
        let t = shared.device.makeTexture(descriptor: makeSurfaceTextureDescriptor(
            size: CGSize(width: cw, height: ch), pixelFormat: pixelFormat, usage: [.renderTarget, .shaderRead]))
        t?.label = label
        ZonvieCore.appLog("[split_islands] texture made \(label) \(cw)x\(ch) for \(w)x\(h)")
        return t
    }

    private func poolSplitTexture(_ t: MTLTexture) {
        if splitTexturePool.count == Self.splitTexturePoolMax { splitTexturePool.removeFirst() }
        splitTexturePool.append(t)
    }

    /// Each pane's placement terms as of its last redraw (splitPaneSignature).
    private var splitPaneSignatures: [Int64: Int] = [:]
    /// Set when a frame is given up: its panes may have been encoded but
    /// never ran, so every pane is redrawn next frame.
    private var splitPanesStale = false

    /// The placement terms of what card `c`'s pane draws: the card, the
    /// window layer and the floats it holds (in draw order), the colours and
    /// cell size. A change in any of them moves pixels no dirty row names.
    private func splitPaneSignature(_ f: MainSurfaceFrame, _ c: zonvie_card, cardIndex: Int, cellW: Int, cellH: Int) -> Int {
        var h = Hasher()
        h.combine(c.x_px); h.combine(c.y_px); h.combine(c.w_px); h.combine(c.h_px)
        h.combine(f.bgRGB); h.combine(f.use2Pass); h.combine(cellW); h.combine(cellH)
        for i in layerSnapshot.indices.dropFirst() where splitPane(cardIndex, of: c, drawsLayerAt: i) {
            let entry = layerSnapshot[i]
            let layer = entry.layer
            let rows = f.layerResolvableRowCount(entry)
            guard rows > 0 else { continue }
            h.combine(layer.gridId); h.combine(rows); h.combine(layer.cols)
            h.combine(layer.originPx.x); h.combine(layer.originPx.y)
            combineScrollTerms(&h, f, gridId: layer.gridId)
        }
        return h.finalize()
    }

    /// A grid's smooth-scroll state as it moves pixels: its shader offset and
    /// its retained rows. Easing changes the offset every frame; the offset
    /// leaving, or the rows being retired, changes the terms once more, so the
    /// pane holding the grid is redrawn at rest. Other panes keep theirs.
    private func combineScrollTerms(_ h: inout Hasher, _ f: MainSurfaceFrame, gridId: Int64) {
        if let o = surfaceScrollOffset(gridId: gridId, offsets: f.scrollOffsets) {
            h.combine(o.offset_y); h.combine(o.content_top_y); h.combine(o.content_bottom_y)
            h.combine(o.move_all); h.combine(o.pin_edges)
        } else {
            h.combine(0 as UInt8)
        }
        var retained = 0
        for r in f.retained where r.gridId == gridId { retained += 1 }
        h.combine(retained)
        // A sideways ease moves the text area each frame, and leaves once.
        if let d = hscrollDraws.first(where: { $0.gridId == gridId }) {
            h.combine(d.passes.newDxPx); h.combine(d.passes.oldDxPx); h.combine(d.passes.oldSlot)
        } else {
            h.combine(0 as UInt8)
        }
    }

    /// Split islands: the sideways plan of every layer easing this frame, for
    /// the cursor. The panes draw from the same plan (encodeLayerPass), but a
    /// pane whose terms did not change is not redrawn, and the cursor is
    /// composited every frame.
    private func recordSplitHScrollPlans(_ f: MainSurfaceFrame) {
        guard !hscrollDraws.isEmpty else { return }
        for entry in layerSnapshot.dropFirst() {
            let layer = entry.layer
            let rows = f.layerResolvableRowCount(entry)
            let cellH = layer.rowHeightPx(surfaceCellHeightPx: Int(f.cellHi))
            guard rows > 0, let eased = surfaceHScrollPlan(
                hscrollDraws, gridId: layer.gridId, rowCount: rows,
                cellWidthPx: layer.cellWidthPx > 0 ? layer.cellWidthPx : Int(f.cellWi),
                cellHeightPx: cellH, widthPx: layer.drawWidthPx(surfaceCellWidthPx: Int(f.cellWi)),
                heightPx: layer.drawHeightPx(rows: rows, surfaceCellHeightPx: Int(f.cellHi))
            ) else { continue }
            hscrollLayerPlans.append((layer.gridId, eased.plan))
            if ZonvieCore.appLogEnabled {
                ZonvieCore.appLog("[hscroll_draw] surface=\(Self.rootGridId) grid=\(layer.gridId) dxPx=\(eased.plan.newDxPx) oldSlot=\(eased.kept == nil ? -1 : eased.plan.oldSlot) oldDxPx=\(eased.plan.oldDxPx)")
            }
        }
    }

    /// Why a pane owes rows this frame (logged as the redraw reason).
    enum SplitPaneOwe: Equatable, CustomStringConvertible {
        case none
        case noState(Int64), all(Int64), scroll(Int64), rows(Int64)
        case statusline
        var description: String {
            switch self {
            case .none: return "none"
            case .noState(let g): return "g\(g)-nostate"
            case .all(let g): return "g\(g)-all"
            case .scroll(let g): return "g\(g)-scroll"
            case .rows(let g): return "g\(g)-rows"
            case .statusline: return "statusline"
            }
        }
    }
    /// The reasons of this frame's redrawn panes; built only while logging.
    private var splitPaneReasons = ""

    /// Whether card `c`'s pane owes rows this frame: its window or a float
    /// it holds has dirty rows, a scroll or a full redraw, or a grid 1 row
    /// of its statusline changed.
    private func splitPaneOwesWork(_ f: MainSurfaceFrame, _ split: SplitCards, _ c: zonvie_card, cardIndex: Int, cellW: Int, cellH: Int) -> SplitPaneOwe {
        for i in layerSnapshot.indices.dropFirst() where splitPane(cardIndex, of: c, drawsLayerAt: i) {
            let entry = layerSnapshot[i]
            let layer = entry.layer
            let rows = f.layerResolvableRowCount(entry)
            guard rows > 0 else { continue }
            guard let state = entry.state else { return .noState(layer.gridId) }
            // Its own work only: drawRows by now also holds rows the surface
            // damage bands add for other layers, which share no pane pixels.
            guard state.drawOwnWork else { continue }
            if state.drawAllRows { return .all(layer.gridId) }
            if state.drawScroll != nil { return .scroll(layer.gridId) }
            return .rows(layer.gridId)
        }
        if f.rootContentRows.isEmpty { return .none }
        // Grid 1 dirt is per row, and side-by-side statuslines share one:
        // a changed row counts for this pane only when its cells in this
        // statusline's columns differ from what the pane last drew.
        var owes = false
        forEachRootSegment(split) { s, card in
            guard !owes, card?.grid_id == c.grid_id else { return }
            for row in Int(s.row)..<Int(s.row + s.rows) where f.rootContentRows.contains(row) {
                let key = Self.segmentKey(row: row, col: Int(s.col))
                if splitSegmentSignatures[key] != rootCellsSignature(f, row: row, col: Int(s.col), cols: Int(s.cols), cellW: cellW) {
                    owes = true
                    return
                }
            }
        }
        return owes ? .statusline : .none
    }

    /// The window rows a partial pane redraw draws (splitPanePartial); reused.
    private var splitPartialRows: [Int] = []
    /// The band a pane's scroll copy vacated, in the window's own px.
    private var splitPartialClearBand: (clearTopPx: Int, clearBottomPx: Int)?
    /// Scroll copies inside pane textures go through this; it only grows.
    private let splitScrollScratch = SurfaceScrollScratchTexture()

    /// Whether card `c`'s pane can be brought up to date over the pixels it
    /// holds, its placement terms unchanged: the window owes rows or a scroll
    /// and nothing else (no full redraw, no float in the card, no smooth
    /// scroll, the surface font). Fills splitPartialRows with the window rows
    /// to draw, and encodes the window's scroll as a copy inside `tex` when
    /// the blit gate allows it (else the scrolled rows join the redraw).
    /// The statusline is redrawn by the caller either way.
    private func splitPanePartial(
        _ f: inout MainSurfaceFrame, _ c: zonvie_card, cardIndex: Int, tex: MTLTexture, cmd: MTLCommandBuffer,
        cellW: Int, cellH: Int
    ) -> Bool {
        splitPartialRows.removeAll(keepingCapacity: true)
        splitPartialClearBand = nil
        var window: SurfaceLayerFrame? = nil
        for i in layerSnapshot.indices.dropFirst() where splitPane(cardIndex, of: c, drawsLayerAt: i) {
            let entry = layerSnapshot[i]
            let layer = entry.layer
            let rows = f.layerResolvableRowCount(entry)
            guard rows > 0 else { continue }
            if layer.gridId == c.grid_id {
                window = entry
            } else {
                // A float's pixels lie over the window's; redraw both whole.
                return false
            }
        }
        guard let window, let state = window.state, window.set != nil else { return window == nil }
        let layer = window.layer
        if state.drawAllRows || layer.cellHeightPx > 0 || layer.isTranslucent { return false }
        if surfaceScrollOffset(gridId: layer.gridId, offsets: f.scrollOffsets) != nil { return false }
        if f.retained.contains(where: { $0.gridId == layer.gridId }) { return false }
        // Rows drawn over the pane would land at rest among eased ones.
        if hscrollDraws.contains(where: { $0.gridId == layer.gridId }) { return false }
        let gridX = Int(layer.originPx.x.rounded(.down)) - Int(c.x_px)
        let gridY = Int(layer.originPx.y.rounded(.down)) - Int(c.y_px)
        if let scroll = state.drawScroll {
            guard scroll.totalRows == layer.rows, scroll.totalCols == layer.cols else { return false }
            let refusal = SurfaceScrollBlitGate(
                hasPresentedOnce: f.hasPresentedOnce, smoothScrolling: f.smoothScrolling,
                drawableSizeChanged: f.drawableSizeChanged, hasNewCommit: f.hasNewCommit,
                glowEnabled: false, blurEnabled: blurEnabled, useTwoPass: f.use2Pass).refusal
            let plan = refusal != nil ? nil : RowScrollBlitPlan.make(
                rowStart: scroll.rowStart, rowEnd: scroll.rowEnd, rowsDelta: scroll.rowsDelta,
                originXPx: gridX, originYPx: gridY, widthPx: layer.cols * cellW,
                textureWidthPx: Int(c.w_px), textureHeightPx: Int(c.h_px), rowHeightPx: cellH)
            var blitted = false
            if let plan {
                splitScrollScratch.ensure(
                    device: shared.device,
                    drawableSize: CGSize(width: max(tex.width, Int(splitScrollScratch.size.width)),
                                         height: max(tex.height, Int(splitScrollScratch.size.height))),
                    pixelFormat: tex.pixelFormat)
                if let scratch = splitScrollScratch.texture, let blit = cmd.makeBlitCommandEncoder() {
                    blit.label = "SplitPaneScroll"
                    encodeRowScrollBlit(blit, backTexture: tex, scratch: scratch, plan: plan)
                    blit.endEncoding()
                    splitPartialRows.append(contentsOf: plan.dirtyRows)
                    splitPartialClearBand = plan.localClearBand()
                    blitted = true
                }
            }
            if !blitted {
                guard let rows = RowScrollBlitPlan.dirtyRowsWithoutBlit(
                    rowStart: scroll.rowStart, rowEnd: scroll.rowEnd, originYPx: gridY,
                    textureHeightPx: Int(c.h_px), rowHeightPx: cellH) else { return false }
                splitPartialRows.append(contentsOf: rows)
            }
        }
        splitPartialRows.append(contentsOf: state.drawOwnRows)
        return true
    }

    /// Draw splitPartialRows of card `c`'s window over the pane's pixels:
    /// each row under its own scissor, with its neighbours drawn under the
    /// same clip so their ink that reaches into it comes back, the way the
    /// back buffer draws a damage band and its extra rows.
    private func encodeSplitPaneRows(
        _ f: MainSurfaceFrame, enc: MTLRenderCommandEncoder, _ c: zonvie_card,
        origin: simd_float2, extent: simd_float2, cellW: Int
    ) {
        guard !splitPartialRows.isEmpty || splitPartialClearBand != nil,
              let window = layerSnapshot.first(where: { $0.layer.gridId == c.grid_id }),
              let set = window.set else { return }
        let layer = window.layer
        let rowCount = f.layerResolvableRowCount(window)
        let rowH = layer.rowHeightPx(surfaceCellHeightPx: Int(f.cellHi))
        let widthPx = layer.drawWidthPx(surfaceCellWidthPx: cellW)
        guard let placed = f.placeLayerAlone(enc, layer, clip: nil, targetOriginPx: origin, targetExtentPx: extent)
        else { return }
        let gridX = Int(placed.drawOriginPx.x.rounded(.down)), gridY = Int(placed.drawOriginPx.y.rounded(.down))
        let bgPipe = f.use2Pass ? (shared.backgroundPipeline ?? shared.pipeline!) : shared.pipeline!
        let resolve: (Int) -> (vc: Int, vb: MTLBuffer, translationY: Float)? = { row in
            resolveSurfaceLayerRow(row, set: set, rowCount: rowCount, retained: [], retainedIndices: [],
                                   cellHeightPx: Float(rowH))
        }
        func clearRow(_ top: Int, _ bottom: Int) {
            enc.setRenderPipelineState(bgPipe)
            drawSurfaceBackgroundClearBand(
                enc, clearBand: (clearTopPx: top, clearBottomPx: bottom),
                xRangePx: (leftPx: 0, rightPx: Float(widthPx)),
                drawableHeight: Float(rowCount * rowH), bgRGB: f.bgRGB, gridId: layer.gridId)
        }
        if let band = splitPartialClearBand,
           let sr = clampScissor(x: gridX, y: gridY + band.clearTopPx, width: widthPx,
                                 height: band.clearBottomPx - band.clearTopPx,
                                 targetWidth: Int(extent.x), targetHeight: Int(extent.y)) {
            enc.setScissorRect(sr)
            clearRow(band.clearTopPx, band.clearBottomPx)
        }
        for row in splitPartialRows where row >= 0 && row < rowCount {
            guard let sr = clampScissor(x: gridX, y: gridY + row * rowH, width: widthPx, height: rowH,
                                        targetWidth: Int(extent.x), targetHeight: Int(extent.y)) else { continue }
            enc.setScissorRect(sr)
            // A row with no vertices (the core emptied it) leaves its old
            // pixels under .load: paint the background first.
            clearRow(row * rowH, (row + 1) * rowH)
            _ = encodeSurfaceRowDraws(
                encoder: enc, rows: max(0, row - 1)..<min(rowCount, row + 2), resolve: resolve,
                pipeline: shared.pipeline!, backgroundPipeline: shared.backgroundPipeline,
                glyphPipeline: shared.glyphPipeline, useTwoPass: f.use2Pass,
                unifiedBlurPipeline: shared.unifiedBlurPipeline)
        }
    }

    /// What each pane last drew of its statusline cells, by segmentKey.
    private var splitSegmentSignatures: [Int: Int] = [:]

    private static func segmentKey(row: Int, col: Int) -> Int { row << 20 | col }

    /// A digest of the triangles of grid 1 row `row` that overlap columns
    /// `col..<col+cols` (x in grid px; a background run wider than the span
    /// counts too). Equal digests draw equal pixels there.
    private func rootCellsSignature(_ f: MainSurfaceFrame, row: Int, col: Int, cols: Int, cellW: Int) -> Int {
        var h = Hasher()
        guard let r = f.resolveRow(row) else { return h.finalize() }
        let left = Float(col * cellW), right = Float((col + cols) * cellW)
        let v = r.vb.contents().bindMemory(to: Vertex.self, capacity: r.vc)
        var i = 0
        while i + 2 < r.vc {
            let a = v[i].position.x, b = v[i + 1].position.x, c = v[i + 2].position.x
            if max(a, b, c) > left && min(a, b, c) < right {
                withUnsafeBytes(of: v[i]) { h.combine(bytes: $0) }
                withUnsafeBytes(of: v[i + 1]) { h.combine(bytes: $0) }
                withUnsafeBytes(of: v[i + 2]) { h.combine(bytes: $0) }
            }
            i += 3
        }
        return h.finalize()
    }

    /// Record card `c`'s statusline cells as the pane now draws them.
    private func recordSplitSegments(_ f: MainSurfaceFrame, _ split: SplitCards, _ c: zonvie_card, cellW: Int) {
        forEachRootSegment(split) { s, card in
            guard card?.grid_id == c.grid_id else { return }
            for row in Int(s.row)..<Int(s.row + s.rows) {
                splitSegmentSignatures[Self.segmentKey(row: row, col: Int(s.col))] =
                    rootCellsSignature(f, row: row, col: Int(s.col), cols: Int(s.cols), cellW: cellW)
            }
        }
    }

    /// Where each layer of this frame's layerSnapshot is drawn as a float
    /// (SplitFloatPlacement.assign), by snapshot index; `.pane` indexes
    /// split.cards. Set by planSplitFloats before the panes and the overlay
    /// read it. Draw thread only.
    private var splitFloatHomes: [SplitFloatPlacement.Home] = []
    /// planSplitFloats' inputs; reused, so a frame allocates nothing.
    private var splitFloatRectsScratch: [SplitFloatPlacement.Rect?] = []
    private var splitCardRectsScratch: [SplitFloatPlacement.Rect] = []

    /// Decide this frame's float homes from the layers' and the cards' rects
    /// (surface px). A float's rect is the one its pass is clipped to.
    private func planSplitFloats(_ f: MainSurfaceFrame, _ split: SplitCards, cellW: Int, cellH: Int) {
        splitCardRectsScratch.removeAll(keepingCapacity: true)
        for c in split.cards {
            splitCardRectsScratch.append(.init(x: Int(c.x_px), y: Int(c.y_px), w: Int(c.w_px), h: Int(c.h_px)))
        }
        splitFloatRectsScratch.removeAll(keepingCapacity: true)
        for i in layerSnapshot.indices {
            let layer = layerSnapshot[i].layer
            let rows = i == 0 || !(layer.isFloat || layer.isMsg) ? 0 : f.layerResolvableRowCount(layerSnapshot[i])
            splitFloatRectsScratch.append(rows <= 0 ? nil : .init(
                x: Int(layer.originPx.x.rounded(.down)), y: Int(layer.originPx.y.rounded(.down)),
                w: layer.drawWidthPx(surfaceCellWidthPx: cellW),
                h: layer.drawHeightPx(rows: rows, surfaceCellHeightPx: cellH)))
        }
        SplitFloatPlacement.assign(floats: splitFloatRectsScratch, cards: splitCardRectsScratch, into: &splitFloatHomes)
    }

    /// Whether card `cardIndex`'s pane draws layer `i` of layerSnapshot
    /// (`i` > 0: grid 1 itself is drawn by segment): the card's window, or a
    /// float whose home is this pane. The editor card (grid id 1, the only
    /// card of its layout) holds every split window, so it draws every layer
    /// but the overlay's floats.
    private func splitPane(_ cardIndex: Int, of c: zonvie_card, drawsLayerAt i: Int) -> Bool {
        if c.grid_id == Self.rootGridId { return splitFloatHomes[i] != .overlay }
        return layerSnapshot[i].layer.gridId == c.grid_id || splitFloatHomes[i] == .pane(cardIndex)
    }

    /// Split islands: every split window's pane texture, drawn whole in the
    /// card's own, gap-free coordinates (the card's top-left at 0, 0): the
    /// window's layer, its statusline rows of grid 1, and the floats that lie
    /// wholly inside the card. A pane is redrawn only when it owes pixels
    /// (splitPaneOwesWork, a changed splitPaneSignature, or a whole-surface
    /// change); otherwise its texture is composited as it stands. Each
    /// texture is made only when its card's size or the pixel format
    /// changes. Returns false when a pass could not be encoded.
    private func encodeSplitPanes(
        _ f: inout MainSurfaceFrame, _ split: SplitCards, cmd: MTLCommandBuffer, pixelFormat: MTLPixelFormat
    ) -> Bool {
        splitPaneGoneScratch.removeAll(keepingCapacity: true)
        for id in splitPaneTextures.keys where !split.cards.contains(where: { $0.grid_id == id }) {
            splitPaneGoneScratch.append(id)
        }
        for id in splitPaneGoneScratch {
            if let t = splitPaneTextures.removeValue(forKey: id) { poolSplitTexture(t) }
            splitPaneSignatures.removeValue(forKey: id)
        }
        let cw = Int(f.cellWi), ch = Int(f.cellHi)
        planSplitFloats(f, split, cellW: cw, cellH: ch)
        let bgPipe = f.use2Pass ? (shared.backgroundPipeline ?? shared.pipeline!) : shared.pipeline!
        // What every pane draws from at once: a whole-surface change, or a
        // frame given up after its panes were encoded. A smooth scroll is per
        // grid and lives in the pane terms (combineScrollTerms).
        let forceAll = splitPanesStale || f.bgClear || f.drawableSizeChanged || !f.hasPresentedOnce
        splitPanesStale = false
        splitFrameForceAll = forceAll
        var redrawn = 0
        defer {
            if ZonvieCore.appLogEnabled {
                ZonvieCore.appLog("[split_islands] panes redrawn=\(redrawn)/\(split.cards.count) force=\(forceAll) reasons=\(splitPaneReasons)")
                splitPaneReasons.removeAll(keepingCapacity: true)
            }
        }
        for (ci, c) in split.cards.enumerated() {
            let w = Int(c.w_px), h = Int(c.h_px)
            guard w > 0, h > 0 else { continue }
            let held = splitPaneTextures[c.grid_id]
            guard let tex = splitTexture(replacing: held, width: w, height: h, pixelFormat: pixelFormat, label: "SplitPane")
            else { return false }
            if tex !== held {
                splitPaneTextures[c.grid_id] = tex
                splitPaneSignatures.removeValue(forKey: c.grid_id)
            }
            // A pane keeps its pixels until something drawn in it changes.
            let signature = splitPaneSignature(f, c, cardIndex: ci, cellW: cw, cellH: ch)
            let previous = splitPaneSignatures[c.grid_id]
            let owe = splitPaneOwesWork(f, split, c, cardIndex: ci, cellW: cw, cellH: ch)
            if !forceAll, previous == signature, owe == .none { continue }
            splitPaneSignatures[c.grid_id] = signature
            recordSplitSegments(f, split, c, cellW: cw)
            redrawn += 1
            if ZonvieCore.appLogEnabled {
                let why = forceAll ? "force" : previous == nil ? "new" : owe != .none ? "\(owe)" : "hash"
                splitPaneReasons += "\(splitPaneReasons.isEmpty ? "" : ",")g\(c.grid_id):\(why)"
            }
            let extent = simd_float2(Float(w), Float(h))
            // The surface's origin in the card's coordinates.
            let origin = simd_float2(-Float(c.x_px), -Float(c.y_px))
            // Same placement as the pixels the texture holds: only the rows
            // that changed are drawn over them (splitPanePartial).
            let partial = !forceAll && previous == signature
                && splitPanePartial(&f, c, cardIndex: ci, tex: tex, cmd: cmd, cellW: cw, cellH: ch)
            if ZonvieCore.appLogEnabled {
                splitPaneReasons += partial ? "/part\(splitPartialRows.count)" : "/full"
            }
            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = tex
            rpd.colorAttachments[0].loadAction = partial ? .load : .clear
            rpd.colorAttachments[0].clearColor = makeSurfaceClearColor(bgRGB: f.bgRGB, blurEnabled: blurEnabled)
            rpd.colorAttachments[0].storeAction = .store
            guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return false }
            enc.label = "SplitPane"
            beginWindowChainLayerPass(f, enc: enc, extentPx: extent, separatorFadePx: 0)
            if partial {
                encodeSplitPaneRows(f, enc: enc, c, origin: origin, extent: extent, cellW: cw)
            }
            // The card's grid 1 cells first, as the surface is drawn (grid 1,
            // then the layers over it): a window's statusline, or all of
            // grid 1 in the editor card, its rows moved so cell (row, col)
            // lands at the segment's place in the card.
            let frame = f
            forEachRootSegment(split) { s, card in
                guard card?.grid_id == c.grid_id else { return }
                let x = Int(s.x_px - c.x_px), y = Int(s.y_px - c.y_px)
                guard let sr = clampScissor(x: x, y: y, width: Int(s.cols) * cw, height: Int(s.rows) * ch,
                                            targetWidth: w, targetHeight: h) else { return }
                enc.setScissorRect(sr)
                bindLayerTransform(encoder: enc, LayerTransform(
                    originPx: simd_float2(Float(x - Int(s.col) * cw), Float(y - Int(s.row) * ch)), extentPx: extent))
                bindSingleSurfaceScrollOffset(encoder: enc, offset: nil)
                let rows = Int(s.row)..<Int(s.row + s.rows)
                enc.setRenderPipelineState(bgPipe)
                drawSurfaceBackgroundClearBand(
                    enc, clearBand: (clearTopPx: rows.lowerBound * ch, clearBottomPx: rows.upperBound * ch),
                    xRangePx: (leftPx: Float(Int(s.col) * cw), rightPx: Float(Int(s.col + s.cols) * cw)),
                    drawableHeight: extent.y, bgRGB: frame.bgRGB, gridId: Self.rootGridId)
                _ = encodeSurfaceRowDraws(
                    encoder: enc, rows: rows, resolve: { frame.resolveRow($0) },
                    pipeline: shared.pipeline!, backgroundPipeline: shared.backgroundPipeline,
                    glyphPipeline: shared.glyphPipeline, useTwoPass: frame.use2Pass,
                    unifiedBlurPipeline: shared.unifiedBlurPipeline)
            }
            // Then the card's layers back to front, each whole and clipped
            // to its own rect: the window (every split window in the editor
            // card), and the floats whose home is this pane.
            for i in layerSnapshot.indices.dropFirst() where !partial && splitPane(ci, of: c, drawsLayerAt: i) {
                let entry = layerSnapshot[i]
                let layer = entry.layer
                let rows = f.layerResolvableRowCount(entry)
                guard rows > 0 else { continue }
                guard let clip = clampScissor(
                    x: Int(layer.originPx.x.rounded(.down)) - Int(c.x_px),
                    y: Int(layer.originPx.y.rounded(.down)) - Int(c.y_px),
                    width: layer.drawWidthPx(surfaceCellWidthPx: cw),
                    height: layer.drawHeightPx(rows: rows, surfaceCellHeightPx: ch),
                    targetWidth: w, targetHeight: h) else { continue }
                encodeLayerPass(&f, enc: enc, backTex: tex, loadActionIsClear: true,
                                select: .redraw(gridId: layer.gridId, clip: clip),
                                redrawTarget: (originPx: origin, extentPx: extent))
            }
            enc.endEncoding()
        }
        return true
    }

    /// The retained overlay of split islands: the floats no single card holds,
    /// in drawable px over a transparent clear. ps_panes shows a texel of it
    /// wherever it is covered (alpha > 0). Draw thread only.
    private var splitOverlayTexture: MTLTexture?
    /// The overlay floats' placement terms as of the last overlay redraw;
    /// nil when the overlay holds nothing.
    private var splitOverlaySignature: Int?
    /// The overlay holds a float this frame (ps_panes samples it).
    private var splitOverlayActive = false
    /// The overlay floats' union in drawable px (minX, minY, maxX, maxY):
    /// ps_panes reads the overlay only inside it.
    private var splitOverlayRect = SIMD4<Float>(0, 0, 0, 0)
    /// splitPanes' whole-surface term of this frame, for the overlay after it.
    private var splitFrameForceAll = false

    /// Split islands: bring the retained overlay up to date. It holds the
    /// floats whose home is the overlay (splitFloatHomes, as the frame's
    /// panes were drawn from). It is redrawn
    /// only when an overlay float owes rows, the set or the placement of the
    /// overlay floats changed, or the whole surface changed; otherwise the
    /// texture stands. Sets splitOverlayActive. Returns false when a pass
    /// could not be encoded.
    private func updateSplitOverlay(
        _ f: inout MainSurfaceFrame, _ split: SplitCards, cmd: MTLCommandBuffer,
        view: MTKView, inset: (left: CGFloat, right: CGFloat, top: CGFloat)
    ) -> Bool {
        let cw = Int(f.cellWi), ch = Int(f.cellHi)
        let full = view.drawableSize
        var h = Hasher()
        var any = false, owes = false, anyTranslucent = false
        assert(splitFloatHomes.count == layerSnapshot.count, "encodeSplitPanes plans this frame's float homes first")
        var bounds = SIMD4<Float>(.greatestFiniteMagnitude, .greatestFiniteMagnitude, -.greatestFiniteMagnitude, -.greatestFiniteMagnitude)
        for i in layerSnapshot.indices where splitFloatHomes[i] == .overlay {
            let entry = layerSnapshot[i]
            let layer = entry.layer
            any = true
            if layer.isTranslucent { anyTranslucent = true }
            let x = layer.originPx.x.rounded(.down) + Float(inset.left)
            let y = layer.originPx.y.rounded(.down) + Float(inset.top)
            bounds = SIMD4(min(bounds.x, x), min(bounds.y, y),
                           max(bounds.z, x + Float(layer.drawWidthPx(surfaceCellWidthPx: cw))),
                           max(bounds.w, y + Float(layer.drawHeightPx(rows: f.layerResolvableRowCount(entry), surfaceCellHeightPx: ch))))
            // A float the scroll moves bodily is drawn away from its origin.
            if surfaceScrollOffset(gridId: layer.gridId, offsets: f.scrollOffsets) != nil {
                bounds = SIMD4(-.greatestFiniteMagnitude, -.greatestFiniteMagnitude, .greatestFiniteMagnitude, .greatestFiniteMagnitude)
            }
            h.combine(layer.gridId); h.combine(f.layerResolvableRowCount(entry)); h.combine(layer.cols)
            h.combine(layer.originPx.x); h.combine(layer.originPx.y)
            combineScrollTerms(&h, f, gridId: layer.gridId)
            if let s = entry.state {
                if s.drawOwnWork { owes = true }
            } else {
                owes = true
            }
        }
        // Nothing of a float shows past grid 1's mapped bottom (the map's
        // root_bottom_px): a layer taller than the rows left under it (the
        // message grid, sized to all of grid 1 and placed at the cmdline
        // row) is cut there, as the grid's own edge cuts it without cards.
        let rootBottom = Int(split.map.root_bottom_px)
        bounds.w = min(bounds.w, Float(rootBottom) + Float(inset.top))
        h.combine(rootBottom)
        // The overlay texture covers the floats' union on the drawable only:
        // a pass over it loads and stores just that much.
        // Clamped on both sides before the conversion: with no float the
        // union is still its +-greatestFiniteMagnitude seed, past Int's range.
        let fw = Float(full.width), fh = Float(full.height)
        let rx0 = Int(min(fw, max(0, bounds.x)).rounded(.down)), ry0 = Int(min(fh, max(0, bounds.y)).rounded(.down))
        let rx1 = Int(min(fw, max(0, bounds.z)).rounded(.up)), ry1 = Int(min(fh, max(0, bounds.w)).rounded(.up))
        splitOverlayActive = any && rx1 > rx0 && ry1 > ry0
        guard splitOverlayActive else {
            splitOverlaySignature = nil
            return true
        }
        splitOverlayRect = SIMD4(Float(rx0), Float(ry0), Float(rx1), Float(ry1))
        h.combine(Int(full.width)); h.combine(Int(full.height)); h.combine(Int(inset.left)); h.combine(Int(inset.top))
        h.combine(rx0); h.combine(ry0); h.combine(rx1); h.combine(ry1)
        h.combine(f.bgRGB); h.combine(cw); h.combine(ch)
        let signature = h.finalize()
        let held = splitOverlayTexture
        guard let target = splitTexture(replacing: held, width: rx1 - rx0, height: ry1 - ry0,
                                        pixelFormat: view.colorPixelFormat, label: "SplitOverlay")
        else { return false }
        splitOverlayTexture = target
        let recreated = target !== held
        if !recreated, !splitFrameForceAll, !owes, splitOverlaySignature == signature { return true }
        if ZonvieCore.appLogEnabled {
            let why = recreated ? "new" : splitFrameForceAll ? "force" : owes ? "rows" : "hash"
            var grids = ""
            for i in layerSnapshot.indices where splitFloatHomes[i] == .overlay {
                let e = layerSnapshot[i]
                grids += " g\(e.layer.gridId):\(f.layerResolvableRowCount(e))x\(e.layer.cols)@\(Int(e.layer.originPx.x)),\(Int(e.layer.originPx.y))"
            }
            ZonvieCore.appLog("[split_islands] overlay redrawn reason=\(why) floats=\(grids)")
        }
        // Same floats at the same places: each one's background covers its
        // own rect again, so the texture is drawn over, not cleared. A
        // translucent one would blend over its old pixels: clear then.
        let drawOver = !recreated && !splitFrameForceAll && splitOverlaySignature == signature && !anyTranslucent
        splitOverlaySignature = signature
        // The texture's (0, 0) is the drawable's (rx0, ry0).
        let tw = rx1 - rx0, th = ry1 - ry0
        let extent = simd_float2(Float(tw), Float(th))
        let origin = simd_float2(Float(inset.left) - Float(rx0), Float(inset.top) - Float(ry0))
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = target
        rpd.colorAttachments[0].loadAction = drawOver ? .load : .clear
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        rpd.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return false }
        enc.label = "SplitOverlay"
        beginWindowChainLayerPass(f, enc: enc, extentPx: extent, separatorFadePx: 0)
        for i in layerSnapshot.indices where splitFloatHomes[i] == .overlay {
            let entry = layerSnapshot[i]
            let layer = entry.layer
            let rows = f.layerResolvableRowCount(entry)
            guard let clip = clampScissor(
                x: Int(layer.originPx.x.rounded(.down)) + Int(inset.left) - rx0,
                y: Int(layer.originPx.y.rounded(.down)) + Int(inset.top) - ry0,
                width: layer.drawWidthPx(surfaceCellWidthPx: cw),
                height: layer.drawHeightPx(rows: rows, surfaceCellHeightPx: ch),
                targetWidth: tw, targetHeight: th) else { continue }
            encodeLayerPass(&f, enc: enc, backTex: target, loadActionIsClear: true,
                            select: .redraw(gridId: layer.gridId, clip: clip),
                            redrawTarget: (originPx: origin, extentPx: extent))
        }
        enc.endEncoding()
        return true
    }

    /// The pixel space of a pass over the whole grid area under split islands:
    /// the back buffer's logical extent rather than the whole-cell viewport,
    /// because the cards run past whole cells by the gaps. The composite puts
    /// this space at the grid inset, as it puts the back buffer.
    private func splitGridAreaMetrics(_ f: MainSurfaceFrame) -> SurfaceViewportMetrics {
        assert(f.splitCards != nil, "the grid-area metrics belong to split islands")
        return SurfaceViewportMetrics(
            viewportWidth: Double(backBufferSize.width), viewportHeight: Double(backBufferSize.height),
            drawableSize: backBufferSize, layerOriginPx: f.viewportMetrics.layerOriginPx)
    }

    /// How far root segment `s` moves grid 1's cells: cell (s.row, s.col),
    /// at its lattice place (col * cellW, row * cellH), lands at the
    /// segment's (x_px, y_px). Pure. Pre: cell sizes positive.
    static func splitSegmentShiftPx(_ s: zonvie_root_segment, cellWPx: Int, cellHPx: Int) -> simd_float2 {
        precondition(cellWPx > 0 && cellHPx > 0, "cell size must be positive")
        return simd_float2(Float(Int(s.x_px) - Int(s.col) * cellWPx), Float(Int(s.y_px) - Int(s.row) * cellHPx))
    }

    /// Split islands: each grid 1 segment with its scissor set to the
    /// segment's rect and the layer transform binding that moves its cells
    /// there, then `draw` given its rows. The surface's (0, 0) lies at
    /// `surfaceOriginPx` in a pass of `extentPx`; the target is `scale` times
    /// that pass in size. The scissor is left at the last segment's.
    private func forEachPlacedRootSegment(
        _ split: SplitCards, enc: MTLRenderCommandEncoder, surfaceOriginPx: simd_float2, extentPx: simd_float2,
        scale: Float, targetWidth: Int, targetHeight: Int, draw: (Range<Int>) -> Void
    ) {
        let cw = Int(max(1, cellWidthPx.rounded(.up))), ch = Int(max(1, cellHeightPx.rounded(.up)))
        forEachRootSegment(split) { s, _ in
            guard let sr = makeSurfaceLayerScissor(
                originPx: surfaceOriginPx + simd_float2(Float(s.x_px), Float(s.y_px)),
                widthPx: Int(s.cols) * cw, heightPx: Int(s.rows) * ch, scale: scale,
                targetWidth: targetWidth, targetHeight: targetHeight) else { return }
            enc.setScissorRect(sr)
            bindLayerTransform(encoder: enc, LayerTransform(
                originPx: surfaceOriginPx + Self.splitSegmentShiftPx(s, cellWPx: cw, cellHPx: ch),
                extentPx: extentPx))
            draw(Int(s.row)..<Int(s.row + s.rows))
        }
    }

    /// Split islands: this frame's halos (glow textures, extracted over
    /// splitGridAreaMetrics) added over `target`, the composited frame, with
    /// the extract's origin at the grid inset. `backTex` is the texture the
    /// glow chain was planned over: the extract spans its allocated extent.
    /// Pre: f.glowOnPad, and the bloom was encoded earlier in `cmd`.
    private func encodePadGlowComposite(
        _ f: MainSurfaceFrame, cmd: MTLCommandBuffer, target: MTLTexture, backTex: MTLTexture,
        inset: (left: CGFloat, right: CGFloat, top: CGFloat)
    ) -> Bool {
        assert(f.glowOnPad, "the halos are in the back buffer unless glowOnPad")
        guard let pipe = shared.glowCompositePipeline, let vb = shared.copyVertexBuffer,
              let samp = shared.bilinearSampler else { return false }
        // The viewport stays inside the target; uvScale keeps the extract's
        // texel-to-pixel mapping where the edge cuts it.
        let w = min(Double(backTex.width), Double(target.width) - Double(inset.left))
        let h = min(Double(backTex.height), Double(target.height) - Double(inset.top))
        guard w > 0, h > 0 else { return true }
        return encodeSurfaceGlowComposite(
            cmd: cmd, target: target,
            viewport: MTLViewport(originX: Double(inset.left), originY: Double(inset.top),
                                  width: w, height: h, znear: 0, zfar: 1),
            uvScale: SIMD2(Float(w / Double(backTex.width)), Float(h / Double(backTex.height))),
            glowTextures: glowTextures, compositePipeline: pipe,
            copyVertexBuffer: vb, bilinearSampler: samp)
    }

    /// Where a cursor on grid 1 is placed under split islands: moved so its
    /// cell lands where the map draws that cell (SplitCards.cellPx), as the
    /// panes move grid 1's rows. The cell is the cursor's top-left vertex
    /// (grid-local px on the plain lattice; the slot is shared storage the
    /// core thread no longer writes).
    static func splitRootCursorOriginPx(
        _ split: SplitCards, vertices: MTLBuffer, count: Int, rootOriginPx: simd_float2,
        cellWPx: Int, cellHPx: Int
    ) -> simd_float2 {
        let v = vertices.contents().bindMemory(to: Vertex.self, capacity: count)
        var minPx = v[0].position
        for i in 1..<count { minPx = simd_min(minPx, v[i].position) }
        let row = max(0, Int((minPx.y / Float(cellHPx)).rounded(.down)))
        let col = max(0, Int((minPx.x / Float(cellWPx)).rounded(.down)))
        guard let px = split.cellPx(gridId: rootGridId, row: Int32(clamping: row), col: Int32(clamping: col))
        else { return rootOriginPx }
        return rootOriginPx + simd_float2(Float(Int(px.x) - col * cellWPx), Float(Int(px.y) - row * cellHPx))
    }

    /// Copy-pass dirty-region opportunity: characterizes how much of the
    /// drawable actually changed this frame so we can quantify Option B
    /// (skip / partial copy). Pairs 1:1 with [perf] gpu_passes copy_us.
    ///   dirty_rows=N    : rows the main pass actually rewrote
    ///   dirty_h_px=H    : bbox height in pixels (not row-count * cellH;
    ///                     accounts for non-contiguous dirty)
    ///   drawable_h_px=DH: full drawable height
    ///   dirty_pct=P     : H / DH × 100 (how much of vertical extent
    ///                     could be omitted from the copy)
    ///   category        : full | partial | scroll | blink | shader |
    ///                     noop  (what the frame actually was)
    ///   noop_eligible   : true when nothing main-touched and no blink,
    ///                     i.e. copy is structurally avoidable if we
    ///                     had drawable preservation
    private func logCopyOpportunity(_ f: inout MainSurfaceFrame, presentation: SurfaceDrawablePresentation) {
        let cellHpx = max(1, Int(f.cellHi))
        let drawableHpx = max(1, Int(f.drawableHi))
        var minRow = Int.max
        var maxRow = Int.min
        for r in f.dirtyRows {
            if r < minRow { minRow = r }
            if r > maxRow { maxRow = r }
        }
        let dirtyHpx: Int
        if f.dirtyRows.isEmpty {
            dirtyHpx = 0
        } else {
            dirtyHpx = max(0, maxRow - minRow + 1) * cellHpx
        }
        let dirtyPct = Double(dirtyHpx) * 100.0 / Double(drawableHpx)
        let category: String
        if presentation.tookCustomShaderChain {
            category = "shader"
        } else if f.smoothScrolling || f.useGpuScrollCopy {
            category = "scroll"
        } else if f.isBlinkOnlyFrame {
            category = "blink"
        } else if !f.rowMode {
            category = "full"
        } else if f.dirtyRows.isEmpty {
            category = "noop"
        } else if dirtyPct >= 95.0 {
            category = "full"
        } else {
            category = "partial"
        }
        let noopEligible = f.dirtyRows.isEmpty
            && !f.smoothScrolling
            && !f.useGpuScrollCopy
            && !f.drawableSizeChanged
            && !f.blinkStateChanged
            && f.hasPresentedOnce
            && !presentation.tookCustomShaderChain
        ZonvieCore.appLogPerf("[perf] copy_opportunity dirty_rows=\(f.dirtyRows.count) dirty_h_px=\(dirtyHpx) drawable_h_px=\(drawableHpx) dirty_pct=\(String(format: "%.1f", dirtyPct)) category=\(category) noop_eligible=\(noopEligible)")
    }

    /// The cursor, composited onto `target`: the drawable, or the frame the
    /// custom shader chain reads. Both are laid out as the drawable is.
    /// Returns false only when a cursor was owed and its encoder could not
    /// be made.
    private func encodeCursorOverlay(
        _ f: inout MainSurfaceFrame,
        cmd: MTLCommandBuffer,
        target: MTLTexture,
        committedCursor: SurfaceCursorSlot
    ) -> Bool {
        guard f.cursorBlink, f.cursorCount > 0, let cvb = committedCursor.vertexBuffer else { return true }
        let inset = gridInsetsPx
        let insetPx = Double(inset.left), insetTopPx = Double(inset.top)
        // The composite put the grid at the inset; the cursor goes there too.
        // Split panes run past whole cells by the gaps: the cursor maps over
        // the whole grid area there, or one past the last whole cell is cut.
        let vm = f.splitCards == nil ? f.viewportMetrics : splitGridAreaMetrics(f)
        let viewportMetrics = insetPx == 0 && insetTopPx == 0 ? vm : SurfaceViewportMetrics(
            viewportWidth: vm.viewportWidth, viewportHeight: vm.viewportHeight,
            drawableSize: CGSize(width: Double(vm.fragmentWidth), height: Double(vm.fragmentHeight)),
            originX: vm.originX + insetPx, originY: vm.originY + insetTopPx, layerOriginPx: vm.layerOriginPx)
        // On a grid easing sideways the cursor rides the text.
        let ownerGridId = f.cursorOwnerGridId
        let eased = hscrollLayerPlans.first { $0.gridId == ownerGridId }.flatMap {
            surfaceHScrollCursor(
                plan: $0.plan, cursor: cvb, count: f.cursorCount,
                gridOriginXPx: Int((Float(viewportMetrics.originX) + f.cursorLayerOrigin.x).rounded(.down)),
                gridOriginYPx: Int((Float(viewportMetrics.originY) + f.cursorLayerOrigin.y).rounded(.down)),
                targetWidth: target.width, targetHeight: target.height)
        }
        // Shared with ExternalGridView. The two closures below are the
        // only places the surfaces differ: perf samples, and an array
        // of per-grid offsets where an external surface binds one.
        return encodeSurfaceCursorOverlay(
            cmd: cmd,
            drawableTexture: target,
            pipeline: shared.pipeline!,
            atlasTexture: f.atlasTex,
            sampler: shared.sampler!,
            viewportMetrics: viewportMetrics,
            cursorVertexBuffer: cvb,
            cursorVertexCount: f.cursorCount,
            layerOriginPx: f.cursorLayerOrigin + simd_float2(eased?.dxPx ?? 0, 0),
            backgroundAlpha: f.backgroundAlpha,
            fixedFloatBands: f.fixedFloatBands,
            // mask a scrolling cursor under a fixed float
            fixedFloatIntervals: f.fixedFloatIntervals,
            // The offsets' clip bounds and the mask are in the grid's space,
            // which this pass draws at the inset.
            clipOriginPx: simd_float2(Float(viewportMetrics.originX), Float(viewportMetrics.originY)),
            scissor: eased?.scissor,
            prepare: { cursorRPD in
                gpuSampler.attach(to: cursorRPD, label: "cursor")
                gpuSampler.attachStats(to: cursorRPD, label: "cursor")
            },
            bindScrollOffsets: { cursorEnc in
                bindSurfaceScrollOffsets(encoder: cursorEnc, offsets: f.scrollOffsets)
            }
        )
    }

    /// Present the drawable and commit, with the completion handler that
    /// releases the frame's row set, cursor slot and in-flight slot.
    private func presentAndCommit(
        cmd: MTLCommandBuffer,
        drawable: CAMetalDrawable,
        view: MTKView,
        rowSet csi: Int,
        cursorSlot cci: Int,
        frameResetEpoch: UInt64,
        hasPresentedOnce hasPresentedOnceSnapshot: Bool
    ) {
        FrameTracer.tracePresented(drawable)
        var t_present_start: CFAbsoluteTime = 0
        if ZonvieCore.appLogEnabled {
            t_present_start = CFAbsoluteTimeGetCurrent()
            if !hasPresentedOnceSnapshot {
                ZonvieCore.appLog("[startup] first present scheduled (cmd.present called)")
            }
            // On-glass presentation cadence: presentedTime is the host time
            // the frame actually hit the display (0 if it never did). The
            // interval between consecutive presentedTimes is the ground
            // truth for vsync slips that CPU-side draw timing cannot see.
            let presentLock = lock
            drawable.addPresentedHandler { [weak self] d in
                guard ZonvieCore.appLogEnabled else { return }
                let t = d.presentedTime
                guard t > 0 else {
                    ZonvieCore.appLogPerf("[perf] presented skipped=true")
                    return
                }
                var prev: CFTimeInterval = 0
                if let self {
                    presentLock.lock()
                    prev = self.lastPresentedTime
                    self.lastPresentedTime = t
                    presentLock.unlock()
                }
                if prev > 0 {
                    ZonvieCore.appLogPerf("[perf] presented interval_ms=\(String(format: "%.3f", (t - prev) * 1000.0)) t_ms=\(String(format: "%.3f", t * 1000.0))")
                } else {
                    ZonvieCore.appLogPerf("[perf] presented first t_ms=\(String(format: "%.3f", t * 1000.0))")
                }
            }
        }
        (view as? GridInputView)?.drawLoopClock.notePresent(drawable, on: cmd)
        FrameTracer.trace(.presentCall)
        cmd.present(drawable)
        FrameTracer.trace(.gpuSubmit)
        // The same lock and semaphore draw captured for its
        // `releaseFrameState`, for the same reason: the signal has to fire
        // even if the renderer is deallocated before the GPU finishes.
        let sem = inflightSemaphore
        let lk = lock
        // Wall-time clock at submission, used to compute gpu_wall_us
        // (queue + GPU + present scheduling latency) inside the completion
        // handler. gpu_exec_us comes from Metal's own gpuStart/gpuEndTime.
        let t_gpu_submit: CFAbsoluteTime = ZonvieCore.appLogEnabled ? CFAbsoluteTimeGetCurrent() : 0
        // Snapshot per-pass slots + sample buffers + tick scale for the
        // completion handler. The sampler reuses its slot arrays next frame,
        // so a value-typed copy keeps this frame's data alive until resolve.
        // Gated on appLogEnabled so when logging is off the copy is empty
        // constants instead of array copies / ref bumps.
        let gpuFrame = gpuSampler.frameSnapshot(logging: ZonvieCore.appLogEnabled)
        cmd.addCompletedHandler { [weak self, weak view] completed in
            if FrameTracer.enabled {
                // a/b = Metal's own GPU start/end in ns, so GPU execution
                // can be separated from queue + present scheduling latency.
                FrameTracer.trace(
                    .gpuComplete,
                    a: UInt64(max(0, completed.gpuStartTime) * 1_000_000_000.0),
                    b: UInt64(max(0, completed.gpuEndTime) * 1_000_000_000.0)
                )
            }
            // Always release GPU in-flight mark + semaphore, even if self is gone.
            lk.lock()
            self?.completeSurfaceFrameReadLocked(rowSet: csi, cursorSlot: cci)
            // Before the signal: the next frame may start the moment it
            // fires, and its ensureBackBuffer or bail resets the flag. A
            // `true` written after that re-marked a fresh back texture as
            // presented, and the frame after `.load`ed undefined contents.
            let completedOk = completed.status == .completed
            var wasFirstPresent = false
            // A reset since this frame's snapshot stands: this frame did
            // not clear for it.
            if let s = self, !completedOk || s.presentedResetEpoch == frameResetEpoch {
                wasFirstPresent = completedOk && !s.hasPresentedOnce
                s.hasPresentedOnce = completedOk
            }
            lk.unlock()
            sem.signal()

            if ZonvieCore.appLogEnabled {
                // What a test waits on instead of sleeping for a frame.
                if completedOk { ZonvieCore.appLog("[trace] event=frame_done surface=1") }
                let gpu_wall_us = (CFAbsoluteTimeGetCurrent() - t_gpu_submit) * 1_000_000
                let gpu_exec_us = (completed.gpuEndTime - completed.gpuStartTime) * 1_000_000
                ZonvieCore.appLogPerf("[perf] gpu_execution exec_us=\(String(format: "%.1f", gpu_exec_us)) wall_us=\(String(format: "%.1f", gpu_wall_us))")

                gpuFrame.logResolvedPasses()
            }

            guard self != nil else { return }
            guard completedOk else {
                ZonvieCore.appLog("[WARNING] Metal command failed (status=\(completed.status.rawValue)); forcing full redraw")
                DispatchQueue.main.async { [weak view] in
                    (view as? MetalTerminalView)?.requestRedraw()
                }
                return
            }
            if ZonvieCore.appLogEnabled, wasFirstPresent {
                ZonvieCore.appLog("[startup] first present completed (GPU done)")
                // A frame that cleared and drew every row is done: what a
                // test waiting on a forced full redraw reads.
                ZonvieCore.appLog("[trace] event=full_frame_done surface=1")
            }
            if wasFirstPresent {
                // Now that the first frame is on screen, flush any
                // guifont payload that was deferred from onGuiFont. The
                // atlas rebuild and updateLayoutPx must run on main so
                // they don't race with another draw cycle.
                DispatchQueue.main.async { [weak view] in
                    (view as? MetalTerminalView)?.core?.markFirstPresentDone()
                }
            }

            if wasFirstPresent { recalculateSurfaceShadowAfterFirstPresent(view) }
        }
        cmd.commit()
        if ZonvieCore.appLogEnabled {
            let present_commit_us = (CFAbsoluteTimeGetCurrent() - t_present_start) * 1_000_000
            ZonvieCore.appLogPerf("[perf] draw_present_commit us=\(String(format: "%.1f", present_commit_us))")
        }
    }

    /// Raise the retention to cover a band this many rows wide. Set from the
    /// scroll input path, where a wheel event's row count is known.
    func setRetentionDepthRows(_ rows: Int) {
        retention.setDepthRows(rows)
    }

    /// How many rows of displacement the retention can currently cover. The
    /// keyboard ease clamps its offset to this: lagging further than the band
    /// can show would snap the picture when the clamp caught up.
    var retentionDepthRows: Int { retention.depthRows }

    /// Retain the outgoing row of a grid the row-scroll fast path cannot cover.
    /// A non-full-width window (vertical split, float) always fails that path on
    /// partial width, so applyLayerRowScroll — and with it
    /// captureLayerScrollStep — never runs for it: its outgoing row is
    /// recomposed away within the flush and the vacated band falls back to the
    /// edge-row background stretch, which paints the neighbouring row's
    /// highlight across it. Full-width grids are armed too, so the two paths
    /// overlap; `bracketStagedGrids` is what keeps them from staging the same
    /// movement twice.
    ///
    /// Called from the on_grid_scroll callback, inside the flush bracket and
    /// before row recomposition, so the flush's source set still holds the
    /// on-screen content. Only the grid's own DECO_SCROLLABLE vertices are
    /// copied: composite rows mix the grid with its backdrop, and its
    /// border/margin cells must not ease. No ease seed is staged here — the
    /// trackpad gesture owns the offset it reconciles against;
    /// captureLayerScrollStep stages the seed for the steps that need one.
    func captureRetainedRowForGridScroll(gridId: Int64, rowsDelta: Int) {
        captureRetainedRowForGridScroll(gridId: gridId, rowsDelta: rowsDelta, replaying: false)
    }

    private func captureRetainedRowForGridScroll(gridId: Int64, rowsDelta: Int, replaying: Bool, shiftOnly: Bool = false) {
        guard Self.smoothScrollEnabled, rowsDelta != 0 else { return }

        lock.lock()
        let bounds = gridScrollCaptureBounds[gridId]
        let capturable = !shiftOnly && (bounds?.bottomEx ?? 0) > (bounds?.top ?? 0)
        // The core hands a grid_scroll over exactly once (see e2e
        // grid_scroll_abort_delivery) and beginFlush discards retention staged
        // by a bracket that did not commit, so the step would be lost outright:
        // remember it here and stage it again next bracket. The rows come from
        // the committed set, which an aborted bracket left untouched. A step
        // with nothing to capture is remembered for its shift alone.
        if !replaying {
            pendingRetentionReplay.note(gridId: gridId, rowsDelta: rowsDelta, capturable: capturable)
        }
        // Remembered before this test: a bracket beginFlush refused
        // (onGridScroll joins without checking) still consumed the step.
        // ExternalGridView's noteGridScroll accumulates unconditionally too.
        guard isInFlush else {
            lock.unlock()
            return
        }
        // How far the source set is behind what this step describes. A replayed
        // step did not move the committed content, so a capture that follows it
        // in the same bracket must read that much further into the set or it
        // retains the same line twice.
        let sourceShift = bracketSourceShift[gridId] ?? 0
        bracketSourceShift[gridId] = sourceShift + rowsDelta
        lock.unlock()
        guard let bounds, capturable else {
            ZonvieCore.appLog("[retain] skip grid=\(gridId) rowsDelta=\(rowsDelta) no armed bounds")
            return
        }

        // Read the scrolling grid's OWN rows: every grid keeps its own buffers
        // and its own row space now, so the bounds above are grid-local.
        guard let sets = gridBuffers.existingSets(for: gridId) else {
            ZonvieCore.appLog("[retain] skip grid=\(gridId) rowsDelta=\(rowsDelta) no buffer sets on this surface")
            return
        }
        let cs = sets[flushSourceSetIndex]
        // A step is routinely more than one row (a whole wheel event's
        // 'mousescroll' worth, coalesced), but the retention holds only
        // `depthRows` — the offset is clamped to the same reach — so the
        // shared step keeps the rows adjacent to the edge the block left
        // through.
        let captured = captureSurfaceGridScrollStep(
            gridId: gridId,
            cs: cs,
            bounds: bounds,
            rowsDelta: rowsDelta,
            sourceShift: sourceShift,
            retention: retention,
            lock: lock,
            bracketStagedGrids: &bracketStagedGrids,
            cellHeightPx: shared.rowHeightPx(gridId)
        )
        if !captured {
            ZonvieCore.appLog(
                "[retain] skip grid=\(gridId) rowsDelta=\(rowsDelta) no row buffers or no plan (top=\(bounds.top) bottomEx=\(bounds.bottomEx) depth=\(retention.depthRows))"
            )
        }
    }



    /// Retain the rows a layer's shift takes out of view, and stage the ease
    /// seed for it. The core hands the scrolled region over here, so a keyboard
    /// scroll is covered without the gesture-armed spans
    /// captureRetainedRowForGridScroll depends on — a held key never sends the
    /// gesture that arms them.
    ///
    /// The seed is staged for every single-row step, gesture or not, and the
    /// view decides whether to spend it: tickSmoothScroll drops a seed for a
    /// grid a gesture owns, which already holds compensation of its own. Gating
    /// it here would need gesture state the main thread owns, and would drop the
    /// held-key seed on exactly the steps that need it.
    ///
    /// A larger jump — page motion, a resize — is not seeded: it would displace
    /// the picture by the whole jump and ease back only the rows the retention
    /// can cover. The rows are still retained, and the draw path prunes them.
    /// Shared with ExternalGridView (`captureSurfaceLayerScrollStep`); this
    /// surface resolves a retained row through `captureOneRetainedRow` and
    /// guards its state with its single lock.
    private func captureLayerScrollStep(
        gridId: Int64,
        sets: [SurfaceBufferSet],
        rowStart: Int,
        rowEnd: Int,
        rowsDelta: Int,
        viewMoved: Bool
    ) {
        guard Self.smoothScrollEnabled else { return }
        captureSurfaceLayerScrollStep(
            gridId: gridId,
            sets: sets,
            flushSourceSetIndex: flushSourceSetIndex,
            rowStart: rowStart,
            rowEnd: rowEnd,
            rowsDelta: rowsDelta,
            viewMoved: viewMoved,
            retention: retention,
            lock: lock,
            bracketStagedGrids: &bracketStagedGrids,
            stagedSmoothScrollSeeds: &stagedSmoothScrollSeeds,
            cellHeightPx: shared.rowHeightPx(gridId)
        )
    }

    /// Drain the ease seeds committed since the last call. The view converts
    /// them into a pixel offset and decays it; the renderer only records which
    /// grid moved by how much, because the vertices it retained carry the grid
    /// tag the shader will match.
    func takeSmoothScrollSeeds() -> [(gridId: Int64, rowsDelta: Int)] {
        drainSurfaceSmoothScrollSeeds(&smoothScrollSeeds, lock: lock)
    }

    func submitVerticesRowRaw(rowStart: Int, rowCount: Int, ptr: UnsafePointer<zonvie_vertex>?, count: Int, flags: UInt32, totalRows: Int, totalCols: Int) {
        guard isInFlush else {
            // The only caller is gated by ZonvieCore.beginMainFlushIfNeeded().
            assertionFailure("submitVerticesRowRaw called outside flush bracket")
            ZonvieCore.appLog("[WARNING] submitVerticesRowRaw called outside flush bracket")
            return
        }
        switch VertexRowUpdate(flags: flags) {
        case .main: break
        case .cursorOnly:
            submitLayerCursor(gridId: Self.rootGridId, ptr: ptr, count: count, rootRow: rowStart)
            return
        case .none: return
        }
        if rowCount == 0 {
            guard count == 0,
                  prepareMainWriteState(),
                  applySurfaceZeroCellLayout(
                    bufferSet: bufferSets[writeSetIndex],
                    totalRows: totalRows,
                    totalCols: totalCols
                  )
            else {
                flushFailed = true
                return
            }
            flushChangedMainRows.removeAll()
            flushHasStructuralMainChange = true
            return
        }
        // Content submissions are one row at a time (contract in Zig onFlush).
        // A preceding scroll may already have remapped the write set. Select
        // and synchronize that set before resolving the physical capacity
        // slot, otherwise the retry worker grows the source slot forever.
        guard prepareMainWriteState() else { return }

        let perfEnabled = ZonvieCore.appLogEnabled
        let t0 = perfEnabled ? zonvie_core_perf_now_ns() : 0
        switch submitSurfaceWriteSetRow(
            bufferSets: bufferSets,
            writeSetIndex: writeSetIndex,
            sourceSetIndex: flushSourceSetIndex,
            device: shared.device,
            ledger: rowCapacity,
            lock: lock,
            rowStart: rowStart,
            ptr: UnsafeRawPointer(ptr),
            count: count,
            maxRowBuffers: maxRowBuffers,
            totalRows: totalRows,
            totalCols: totalCols,
            logLabel: "Renderer",
            inflightRowBuffers: { self.inflightRowBuffers(gridId: Self.rootGridId, atSlot: $0) }
        ) {
        case nil: flushFailed = true
        case true?: flushHasStructuralMainChange = true
        case false?: flushChangedMainRows.insert(rowStart)
        }
        if perfEnabled {
            let dt = zonvie_core_perf_now_ns() - t0
            perfRowSubmitNs &+= dt
            perfRowSubmitCalls &+= 1
            perfRowSubmitVerts &+= count
        }
    }

    // --- Dirty marking ---
    // Row updates (on_vertices_row) should NOT expand a global dirtyRect,
    // because we can scissor per-row in draw().

    /// Mark rows dirty. Acquires lock internally. For hot-path use when rows
    /// are submitted one at a time from on_vertices_row callback.
    func markDirtyRows(rowStart: Int, rowCount: Int) {
        lock.lock()
        defer { lock.unlock() }
        markDirtyRowsLocked(rowStart: rowStart, rowCount: rowCount)
    }

    /// Mark rows dirty. Caller must hold lock. Use in batch operations to avoid
    /// per-row lock acquisition. Hot-path optimization: reduces contention on
    /// per-row callback paths.
    func markDirtyRowsLocked(rowStart: Int, rowCount: Int) {
        // Lock is held by caller
        if rowCount > 0 {
            let end = max(rowStart, rowStart + rowCount)
            pendingDirtyRows.insert(integersIn: rowStart..<end)
            pendingRootContentRows.insert(integersIn: rowStart..<end)
            // isInFlush is core-thread-only; all in-flush callers of this
            // method run on the core thread (row/partial submit paths).
            if isInFlush {
                flushDirtyRows.insert(integersIn: rowStart..<end)
            }
        }
    }

    /// Mark rect dirty. Acquires lock internally.
    func markDirtyRect(rowStart: Int, rowCount: Int, rectPx: NSRect) {
        lock.lock()
        defer { lock.unlock() }
        markDirtyRectLocked(rowStart: rowStart, rowCount: rowCount, rectPx: rectPx)
    }

    /// Mark rect dirty. Caller must hold lock. Use in batch operations to avoid
    /// per-operation lock acquisition.
    func markDirtyRectLocked(rowStart: Int, rowCount: Int, rectPx: NSRect) {
        // Lock is held by caller
        if let cur = pendingDirtyRectPx {
            pendingDirtyRectPx = cur.union(rectPx)
        } else {
            pendingDirtyRectPx = rectPx
        }

        if rowCount > 0 {
            let end = max(rowStart, rowStart + rowCount)
            pendingDirtyRows.insert(integersIn: rowStart..<end)
            pendingRootContentRows.insert(integersIn: rowStart..<end)
        }

        // isInFlush is core-thread-only; all in-flush callers of this
        // method run on the core thread (cursor erase path).
        if isInFlush {
            if let cur = flushDirtyRectPx {
                flushDirtyRectPx = cur.union(rectPx)
            } else {
                flushDirtyRectPx = rectPx
            }
            if rowCount > 0 {
                let end = max(rowStart, rowStart + rowCount)
                flushDirtyRows.insert(integersIn: rowStart..<end)
            }
        }
    }

    /// Mark all rows as dirty (for full redraw, e.g., during smooth scrolling).
    /// `contentChanged` false: the rows are redrawn for the back buffer's
    /// sake only (a layer's scroll offset under them), their cells are as
    /// they were, so split panes holding them keep their pixels.
    func markAllRowsDirty(contentChanged: Bool = true) {
        lock.lock()
        defer { lock.unlock() }

        let bufCount = bufferSets[committedSetIndex].rowState.buffers.count
        let known = bufferSets[committedSetIndex].knownTotalRows
        let rowCount = known > 0 ? min(bufCount, known) : bufCount
        // Under split islands no layer is drawn over grid 1's rows in the
        // back buffer, so a scroll offset under them changes none of them.
        if !contentChanged && committedSplitCards != nil { return }
        if rowCount > 0 {
            pendingDirtyRows.insert(integersIn: 0..<rowCount)
            if contentChanged { pendingRootContentRows.insert(integersIn: 0..<rowCount) }
        }
        // Also clear the rect so full redraw happens
        pendingDirtyRectPx = nil
    }

    /// Test only (`ZONVIE_TEST_FULL_REDRAW`): make the next frame clear the
    /// back buffer and draw every row of every layer, as the first frame does.
    /// A partial frame of the same commit must be pixel-identical to it.
    func forceFullRedrawForTest() {
        lock.lock()
        invalidatePresentedLocked()
        lock.unlock()
        markAllRowsDirty()
        markAllLayersDirty()
    }

    /// Mark every layer for a full redraw, the layer counterpart of
    /// markAllRowsDirty: a bailed draw already consumed each layer's pending
    /// rows and shift, and a full redraw of the layer heals the shift it never
    /// applied, since the committed vertices are already post-scroll.
    func markAllLayersDirty() {
        lock.lock()
        defer { lock.unlock() }
        for state in layerDrawStates.values {
            state.needsFullRedraw = true
            state.drawScroll = nil
        }
    }

}

/// Drain a surface's committed ease seeds under its `lock`. Shared by both
/// surfaces' `takeSmoothScrollSeeds`.
func drainSurfaceSmoothScrollSeeds(
    _ seeds: inout [(gridId: Int64, rowsDelta: Int)],
    lock: NSLock
) -> [(gridId: Int64, rowsDelta: Int)] {
    guard GridSurfaceRenderer.smoothScrollEnabled else { return [] }
    lock.lock()
    defer { lock.unlock() }
    guard !seeds.isEmpty else { return [] }
    let taken = seeds
    seeds.removeAll(keepingCapacity: true)
    return taken
}

/// Whether a staged layer list moves, resizes, restacks, adds or removes a
/// layer: the commits that expose pixels. Shared by both surfaces.
func surfaceLayerPlacementChanged(staged: [SurfaceLayer], committed: [SurfaceLayer]) -> Bool {
    staged.count != committed.count
        || zip(staged, committed).contains(where: {
            $0.gridId != $1.gridId || $0.originPx != $1.originPx
                || $0.rows != $1.rows || $0.cols != $1.cols
        })
}

/// Whether a float moves bodily with the scroll of the window it is anchored
/// to. Both surfaces ask this: only a buffer-tracking float that is not
/// scrolled in its own right follows, and only an anchor that is itself a
/// scrolled window (not a float) is a source.
func surfaceFloatFollowsAnchorScroll(
    followsScroll: Bool,
    scrolledInOwnRight: Bool,
    anchorIsScrolledWindow: Bool
) -> Bool {
    followsScroll && !scrolledInOwnRight && anchorIsScrolledWindow
}

/// One main-surface frame, passed `inout` (by address) through every phase of
/// `GridSurfaceRenderer.draw(in:)`: the committed state taken under `lock`,
/// what draw derives from it, and what an encoder leaves for the passes after
/// it. No escaping closure captures it, so it stays on draw's stack.
/// Internal, not fileprivate, only because it is the `Frame` of the
/// renderer's WindowChainStageHost conformance.
struct MainSurfaceFrame {
    // Taken under `lock` by `snapshotCommittedFrame`.
    var csi = 0
    var cci = 0
    var commitRevision: UInt64 = 0
    /// The committed split islands' cards; nil draws the surface as one pane.
    var splitCards: GridSurfaceRenderer.SplitCards?
    /// This frame's bloom left its halos in the glow textures for the
    /// composited frame (split islands) instead of adding them to the back
    /// buffer. Implies `splitCards != nil` and `glowEnabled`.
    var glowOnPad = false
    var atlasTex: MTLTexture?
    var dirtyRectPx: CGRect?
    /// Swapped with `dirtyRowsScratch`, so a frame allocates no row list.
    var dirtyRows: [Int] = []
    /// The grid 1 rows of `dirtyRows` whose cells changed; swapped with the
    /// renderer's pending set.
    var rootContentRows = IndexSet()
    var smoothScrolling = false
    /// Raw `scrollOffsetLatch.isActive` at snapshot time, NOT
    /// `smoothScrolling`: latched as the previous frame, so the one-frame
    /// extension does not self-latch.
    var hadActiveScrollOffset = false
    /// A sideways ease is moving this frame; raw, as `hadActiveScrollOffset`.
    var hscrollMoving = false
    /// For setVertexBytes (no GPU/CPU race).
    var scrollOffsets: [GridSurfaceRenderer.ScrollOffset] = []
    /// iCellText as of the snapshot, nil when no shader reads it.
    var cellTextTexture: MTLTexture?
    /// Rows kept alive across a smooth-scroll step.
    var retained: [RetainedScrollRow] = []
    var fixedFloatBands: [GridSurfaceRenderer.FixedFloatBand] = []
    var fixedFloatIntervals: [GridSurfaceRenderer.FixedFloatInterval] = []
    /// Whether any layer the committed layout places owes this frame rows, a
    /// shift, or a full redraw. The root grid's dirty rows do not stand in
    /// for that.
    var anyLayerWork = false
    /// The committed layout moved, resized, added or removed a layer.
    var layerPlacementChanged = false
    var bgClear = false
    var rowLogicalToSlot: [Int] = []
    var rowSlotSourceRows: [Int] = []
    var cursorLayerOrigin = simd_float2(0, 0)
    /// The grid the committed cursor vertices belong to.
    var cursorOwnerGridId: Int64 = GridSurfaceRenderer.rootGridId
    /// The committed state carries a cursor move and nothing else.
    var cursorOnlyCommit = false
    var bgRGB: UInt32 = 0
    var committedExtent = SurfaceCommittedExtent()

    // Derived by draw from the snapshot.
    var rowBuffers: [MTLBuffer?] = []
    var rowCounts: [Int] = []
    var rowMode = false
    var cursorCount = 0
    /// The frame handed to the custom shader chain already holds the native
    /// cursor, or the chain of the window the cursor is on draws it, so none
    /// is owed on the drawable.
    var cursorInShaderInput = false
    var hasPresentedOnce = false
    var cursorBlink = false
    var blinkStateChanged = false
    var hasNewCommit = false
    var drawableSizeChanged = false
    /// Blink is the ONLY change this frame.
    var isBlinkOnlyFrame = false
    // What bailWithoutSubmit rolls back.
    var prevDrawnRevision: UInt64 = 0
    var prevDrawnHadActiveScrollOffset = false
    var prevDrawnHScrollMoving = false
    var prevRenderedBlinkState = false
    var cellWi: UInt32 = 1
    var cellHi: UInt32 = 1
    var drawableHi: UInt32 = 1
    var rootLayerOrigin = simd_float2(0, 0)
    var viewportMetrics = SurfaceViewportMetrics(viewportWidth: 0, viewportHeight: 0, drawableSize: .zero)
    var use2Pass = false
    var safeRowCount = 0
    var glowEnabled = false
    var retainedRows: [RetainedScrollRow] = []
    var smoothRowRange = 0..<0
    var backgroundAlpha: Float = 1

    // Left by the encoders for the passes after them.
    var useGpuScrollCopy = false
    var drawsBands = false

    /// A root row's buffers. The slot a row maps to is bounds-checked here,
    /// the one place a row's buffers are read.
    func resolveRow(_ logicalRow: Int) -> (vc: Int, vb: MTLBuffer, translationY: Float)? {
        guard logicalRow < safeRowCount else { return nil }
        return resolveSurfaceRowSlot(
            row: logicalRow,
            rowLogicalToSlot: rowLogicalToSlot,
            buffers: rowBuffers,
            counts: rowCounts,
            rowSlotSourceRows: rowSlotSourceRows,
            cellHeightPx: Float(cellHi)
        )
    }

    /// The rows of a layer the current buffer set can actually resolve.
    /// Asked for by both the blit decision and the layer draw loop, which
    /// have to agree on how tall the layer is.
    func layerResolvableRowCount(_ entry: SurfaceLayerFrame) -> Int {
        guard let set = entry.set else { return 0 }
        return min(set.rowLogicalToSlot.count, entry.layer.rows)
    }

    /// Whether a layer redraws every row, asked by the blit ladder (so a
    /// layer that will redraw everything refuses the blit that redraw would
    /// overwrite), the damage bands and the layer pass. The blit ladder and
    /// the bands pass `loadActionIsClear: false` before the frame has chosen;
    /// that is exact for the ladder and loses no row for the bands, since a
    /// frame that clears redraws every layer whole anyway.
    func layerNeedsAllRows(
        state: SurfaceLayerDrawState?,
        rowCount: Int,
        retainedRowCount: Int,
        loadActionIsClear: Bool
    ) -> Bool {
        SurfaceFramePlan.layerNeedsAllRows(
            hasDrawState: state != nil,
            drawAllRows: state?.drawAllRows ?? false,
            loadActionIsClear: loadActionIsClear,
            smoothScrolling: smoothScrolling,
            glowEnabled: glowEnabled,
            retainedRowCount: retainedRowCount,
            rowCount: rowCount,
            lastDrawnRowCount: state?.lastDrawnRowCount ?? rowCount
        )
    }

    /// Place and clip a layer on `enc` the way this frame draws it,
    /// shared by the layer pass and the glow extract. A layer this frame
    /// displaces bodily (move_all: a float following its anchor's smooth
    /// scroll) is drawn at a shifted origin with no offset bound, so its
    /// clip and its geometry share one space; one the shader displaces
    /// per-row keeps its own offset. `scale` is the target's size
    /// relative to the surface. nil when nothing of it is on the target.
    func placeLayer(
        _ enc: MTLRenderCommandEncoder, _ layer: SurfaceLayer, rows: Int,
        scale: Float, targetWidth: Int, targetHeight: Int
    ) -> (drawOriginPx: simd_float2, bodilyMoved: Bool, scissor: MTLScissorRect, extentPx: simd_float2)? {
        let layerOffset = surfaceScrollOffset(gridId: layer.gridId, offsets: scrollOffsets)
        let bodilyMoved = (layerOffset?.move_all ?? 0) != 0
        let drawOriginPx = bodilyMoved
            ? displacedLayerOriginPx(
                originPx: layer.originPx,
                offset: layerOffset!,
                viewportHeightPx: viewportMetrics.fragmentHeight)
            : layer.originPx
        guard let scissor = makeSurfaceLayerScissor(
            originPx: drawOriginPx,
            widthPx: layer.drawWidthPx(surfaceCellWidthPx: Int(cellWi)),
            heightPx: layer.drawHeightPx(rows: rows, surfaceCellHeightPx: Int(cellHi)),
            scale: scale,
            targetWidth: targetWidth, targetHeight: targetHeight
        ) else { return nil }
        enc.setScissorRect(scissor)
        let extentPx = simd_float2(viewportMetrics.fragmentWidth, viewportMetrics.fragmentHeight)
        bindLayerTransform(encoder: enc, LayerTransform(originPx: drawOriginPx, extentPx: extentPx))
        bindSingleSurfaceScrollOffset(encoder: enc, offset: bodilyMoved ? nil : layerOffset)
        return (drawOriginPx, bodilyMoved, scissor, extentPx)
    }

    /// Place a layer on a target of `targetExtentPx` that is not the back
    /// buffer, for a pass whose viewport and fragment size are that extent.
    /// With `targetOriginPx` nil the layer goes to the target's origin
    /// without its bodily displacement (a window chain's input); otherwise
    /// it goes where this frame draws it, the surface's origin being at
    /// `targetOriginPx`, clipped to `clip`, or to its own rect when `clip` is
    /// nil. A per-row scroll offset is carried into the target's space: the
    /// shader compares its content bounds against the target's own NDC and
    /// pixel rows, which are not the surface's. nil when nothing of the
    /// layer is on the target.
    func placeLayerAlone(
        _ enc: MTLRenderCommandEncoder, _ layer: SurfaceLayer,
        clip: MTLScissorRect?, targetOriginPx: simd_float2?, targetExtentPx: simd_float2
    ) -> (drawOriginPx: simd_float2, bodilyMoved: Bool, scissor: MTLScissorRect, extentPx: simd_float2)? {
        guard targetExtentPx.x >= 1, targetExtentPx.y >= 1 else { return nil }
        let layerOffset = surfaceScrollOffset(gridId: layer.gridId, offsets: scrollOffsets)
        let bodilyMoved = (layerOffset?.move_all ?? 0) != 0
        let originPx: simd_float2
        let scissor: MTLScissorRect
        // Surface y to target y, for the rows the offset's bounds name.
        let shiftYPx: Float
        if let targetOriginPx {
            let surfaceOriginPx = bodilyMoved
                ? displacedLayerOriginPx(
                    originPx: layer.originPx,
                    offset: layerOffset!,
                    viewportHeightPx: viewportMetrics.fragmentHeight)
                : layer.originPx
            originPx = surfaceOriginPx + targetOriginPx
            shiftYPx = targetOriginPx.y
            guard let own = clip ?? makeSurfaceLayerScissor(
                originPx: originPx,
                widthPx: layer.drawWidthPx(surfaceCellWidthPx: Int(cellWi)),
                heightPx: layer.drawHeightPx(rows: layer.rows, surfaceCellHeightPx: Int(cellHi)),
                targetWidth: Int(targetExtentPx.x), targetHeight: Int(targetExtentPx.y)
            ) else { return nil }
            scissor = own
        } else {
            originPx = simd_float2(0, 0)
            shiftYPx = -layer.originPx.y
            scissor = MTLScissorRect(x: 0, y: 0, width: Int(targetExtentPx.x), height: Int(targetExtentPx.y))
        }
        enc.setScissorRect(scissor)
        bindLayerTransform(encoder: enc, LayerTransform(originPx: originPx, extentPx: targetExtentPx))
        bindSingleSurfaceScrollOffset(
            encoder: enc,
            offset: bodilyMoved ? nil : layerOffset.map {
                carriedScrollOffset($0, shiftYPx: shiftYPx, targetHeightPx: targetExtentPx.y)
            })
        return (originPx, bodilyMoved, scissor, targetExtentPx)
    }

    /// A per-row scroll offset of this surface, restated for a target of
    /// `targetHeightPx` on which surface row y lies at y + `shiftYPx`.
    func carriedScrollOffset(
        _ offset: GridSurfaceRenderer.ScrollOffset, shiftYPx: Float, targetHeightPx: Float
    ) -> GridSurfaceRenderer.ScrollOffset {
        carriedSurfaceScrollOffset(
            offset, surfaceHeightPx: viewportMetrics.fragmentHeight,
            shiftYPx: shiftYPx, targetHeightPx: targetHeightPx)
    }

    /// The scroll offset a window chain's own passes bind for `layer`: its
    /// per-row offset carried onto a target of `targetHeightPx` with the
    /// layer at the origin; nil at rest and for a layer displaced bodily,
    /// which is drawn there without its displacement.
    func windowChainScrollOffset(_ layer: SurfaceLayer, targetHeightPx: Float) -> GridSurfaceRenderer.ScrollOffset? {
        guard let o = surfaceScrollOffset(gridId: layer.gridId, offsets: scrollOffsets), o.move_all == 0 else { return nil }
        return carriedScrollOffset(o, shiftYPx: -layer.originPx.y, targetHeightPx: targetHeightPx)
    }
}

/// Which layers a layer pass draws, and how.
enum SurfaceLayerSelection {
    /// Every layer, gated by its draw state.
    case frame
    /// No FLOAT layer; whole; draw state untouched.
    case belowFloats
    /// That layer alone, whole, at the target's origin; draw state untouched.
    case only(gridId: Int64)
    /// That layer whole at its frame position, clipped; draw state untouched.
    case redraw(gridId: Int64, clip: MTLScissorRect)
    /// Every layer under `z`, whole, at its frame position and clipped to
    /// its own rect; draw state untouched.
    case under(z: Int)
}

/// The main surface's passes of the window-chain stage. Draw thread only,
/// while `windowChainContext` is set.
extension GridSurfaceRenderer: WindowChainStageHost {
    /// The layer of plan index `index`: the plan leaves out the root, which
    /// is layerSnapshot[0], so plan index i is layerSnapshot[i + 1]. The one
    /// place that offset is applied.
    private func planLayer(_ index: Int) -> SurfaceLayer {
        precondition(index >= 0 && index + 1 < layerSnapshot.count, "plan index \(index) outside the layer snapshot")
        return layerSnapshot[index + 1].layer
    }

    func windowChainLayer(_ f: MainSurfaceFrame, at index: Int) -> SurfaceLayer {
        planLayer(index)
    }

    func windowChainOwnsCursorVertices(_ f: MainSurfaceFrame, gridId: Int64) -> Bool {
        f.cursorOwnerGridId == gridId
    }

    func encodeWindowChainRedraw(
        _ f: inout MainSurfaceFrame, enc: MTLRenderCommandEncoder, target: MTLTexture, layerIndex: Int,
        clip: MTLScissorRect, into: WindowChainRedrawTarget
    ) -> Bool {
        guard let ctx = windowChainContext else {
            assertionFailure("window-chain pass outside encodeStage")
            return false
        }
        let layer = planLayer(layerIndex)
        // Where the surface's origin lies in the target, the target's extent
        // and the separator fade measured from the surface's top row.
        let originPx: simd_float2
        let extentPx: simd_float2
        let fadePx: Float
        switch into {
        case .pad, .belowFloats:
            originPx = ctx.padOriginPx
            extentPx = ctx.padExtentPx
            fadePx = separatorFadePx
        case .under(let planned):
            originPx = ctx.padOriginPx - simd_float2(Float(planned.x_px), Float(planned.y_px))
            extentPx = simd_float2(Float(target.width), Float(target.height))
            fadePx = max(0, separatorFadePx + originPx.y)
        }
        beginWindowChainLayerPass(f, enc: enc, extentPx: extentPx, separatorFadePx: fadePx)
        encodeLayerPass(
            &f, enc: enc, backTex: target, loadActionIsClear: false,
            select: .redraw(gridId: layer.gridId, clip: clip),
            redrawTarget: (originPx: originPx, extentPx: extentPx))
        return true
    }

    func encodeWindowChainInput(
        _ f: inout MainSurfaceFrame, cmd: MTLCommandBuffer, input: MTLTexture, layerIndex: Int,
        clearColor: MTLClearColor
    ) -> Bool {
        let layer = planLayer(layerIndex)
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = input
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].clearColor = clearColor
        rpd.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return false }
        enc.label = "WindowChain.input"
        beginWindowChainLayerPass(
            f, enc: enc, extentPx: simd_float2(Float(input.width), Float(input.height)),
            // The fade is measured from the surface's top row.
            separatorFadePx: max(0, separatorFadePx - layer.originPx.y))
        encodeLayerPass(&f, enc: enc, backTex: input, loadActionIsClear: true, select: .only(gridId: layer.gridId))
        enc.endEncoding()
        return true
    }

    func encodeWindowChainUnder(
        _ f: inout MainSurfaceFrame, cmd: MTLCommandBuffer, target: MTLTexture,
        planned: zonvie_window_chain_layer, layerIndex: Int, clearColor: MTLClearColor
    ) -> Bool {
        guard let ctx = windowChainContext else {
            assertionFailure("window-chain pass outside encodeStage")
            return false
        }
        let layer = planLayer(layerIndex)
        let extentPx = simd_float2(Float(target.width), Float(target.height))
        // Where the surface's origin lies in the target.
        let surfaceOriginPx = ctx.padOriginPx - simd_float2(Float(planned.x_px), Float(planned.y_px))
        // The fade is measured from the surface's top row.
        let fadePx = max(0, separatorFadePx + surfaceOriginPx.y)
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = target
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].clearColor = clearColor
        rpd.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return false }
        enc.label = "WindowChain.below"
        let rootOffset = surfaceScrollOffset(gridId: Self.rootGridId, offsets: f.scrollOffsets).map {
            f.carriedScrollOffset($0, shiftYPx: surfaceOriginPx.y, targetHeightPx: extentPx.y)
        }
        beginSurfaceRowPass(
            encoder: enc,
            viewportMetrics: SurfaceViewportMetrics(
                viewportWidth: Double(extentPx.x), viewportHeight: Double(extentPx.y),
                drawableSize: CGSize(width: Double(extentPx.x), height: Double(extentPx.y)),
                layerOriginPx: surfaceOriginPx),
            pipeline: shared.pipeline!,
            atlasTexture: f.atlasTex,
            sampler: shared.sampler!,
            backgroundAlpha: f.backgroundAlpha,
            fixedFloatBands: [],
            fixedFloatIntervals: [],
            separatorFadePx: fadePx,
            bindScrollOffsets: { bindSingleSurfaceScrollOffset(encoder: $0, offset: rootOffset) }
        )
        // Under split islands grid 1 is on screen only in its segments (a
        // window's own grid area shows its pane's clear, this pass's clear
        // colour): drawn there, as the panes and the composite place them.
        if f.rowMode, let split = f.splitCards {
            let frame = f
            forEachPlacedRootSegment(
                split, enc: enc, surfaceOriginPx: surfaceOriginPx, extentPx: extentPx, scale: 1,
                targetWidth: target.width, targetHeight: target.height
            ) { rows in
                _ = encodeSurfaceRowDraws(
                    encoder: enc, rows: rows, resolve: { frame.resolveRow($0) },
                    pipeline: shared.pipeline!, backgroundPipeline: shared.backgroundPipeline,
                    glyphPipeline: shared.glyphPipeline, useTwoPass: frame.use2Pass,
                    unifiedBlurPipeline: shared.unifiedBlurPipeline)
            }
            enc.setScissorRect(MTLScissorRect(x: 0, y: 0, width: target.width, height: target.height))
        } else if f.rowMode {
            encodeRootRows(&f, enc: enc, rowPassPlan: .allRowsWithRetained, backTex: target, view: ctx.view)
        }
        encodeLayerPass(
            &f, enc: enc, backTex: target, loadActionIsClear: true,
            select: .under(z: layer.z), redrawTarget: (originPx: surfaceOriginPx, extentPx: extentPx))
        enc.endEncoding()
        return true
    }

    func encodeWindowChainCursor(
        _ f: inout MainSurfaceFrame, cmd: MTLCommandBuffer, input: MTLTexture,
        state: SurfaceWindowChainState, layerIndex: Int
    ) -> Bool {
        guard f.cursorBlink, f.cursorCount > 0, let cvb = windowChainContext?.cursorVertexBuffer else { return true }
        let layer = planLayer(layerIndex)
        let sizePx = CGSize(width: state.sizePx.width, height: state.sizePx.height)
        // The offset the layer's rows were drawn with in the input.
        let scrollOffset = f.windowChainScrollOffset(layer, targetHeightPx: Float(state.sizePx.height))
        return encodeSurfaceCursorOverlay(
            cmd: cmd,
            drawableTexture: input,
            pipeline: shared.pipeline!,
            atlasTexture: f.atlasTex,
            sampler: shared.sampler!,
            viewportMetrics: SurfaceViewportMetrics(
                viewportWidth: Double(state.sizePx.width), viewportHeight: Double(state.sizePx.height),
                drawableSize: sizePx),
            cursorVertexBuffer: cvb,
            cursorVertexCount: f.cursorCount,
            layerOriginPx: simd_float2(0, 0),
            backgroundAlpha: f.backgroundAlpha,
            fixedFloatBands: [],
            fixedFloatIntervals: [],
            bindScrollOffsets: { bindSingleSurfaceScrollOffset(encoder: $0, offset: scrollOffset) }
        )
    }

    func windowChainTookCursor(_ f: inout MainSurfaceFrame) {
        f.cursorInShaderInput = true
    }

    func runWindowChain(
        _ f: inout MainSurfaceFrame, cmd: MTLCommandBuffer, state: SurfaceWindowChainState, layerIndex: Int,
        surfaceUniforms: zonvie_shader_uniforms, isFloat: Bool, clearColor: MTLClearColor
    ) -> Bool {
        guard let ctx = windowChainContext else {
            assertionFailure("window-chain pass outside encodeStage")
            return false
        }
        let layer = planLayer(layerIndex)
        let surfaceCellWi = Int(f.cellWi)
        let cellWidthPx = Float(layer.cellWidthPx > 0 ? layer.cellWidthPx : surfaceCellWi)
        let cellHeightPx = Float(layer.rowHeightPx(surfaceCellHeightPx: Int(f.cellHi)))
        return state.run(
            cmd: cmd, shared: shared, surfaceUniforms: surfaceUniforms,
            cellPx: (cellWidthPx, cellHeightPx), cols: layer.cols, rows: layer.rows, rootRows: layer.rows,
            // The offset the layer's rows were just drawn with, which the
            // cursor and iRowOffset share.
            scrollOffset: f.windowChainScrollOffset(layer, targetHeightPx: Float(state.sizePx.height)),
            cellText: f.cellTextTexture,
            isFloat: isFloat, clearColor: clearColor,
            // The window's text is a band of the surface's iCellText: the one
            // entry names it, at the window's origin. The list is the one the
            // surface uniforms were filled from.
            fillLayerTable: { u in
                shaderLayerScratch.withUnsafeBufferPointer {
                    zonvie_shader_fill_window_layer(&u, $0.baseAddress, $0.count, ctx.surfaceRootRows, layer.gridId)
                }
            })
    }
}
