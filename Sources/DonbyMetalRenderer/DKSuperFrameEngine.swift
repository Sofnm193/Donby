import Metal

/// Static capability check for whether the current device can run Super Frame
/// (frame interpolation / MCFI) at all.
public enum DKSuperFrameCapability {

    private static let lock = NSLock()
    private static var cache: [UInt64: Bool] = [:]

    /// Returns whether `device` can run Super Frame synthesis.
    ///
    /// Requires Apple family 2+ (the Metal feature-set floor already used elsewhere in
    /// the renderer) and at least 512MB of recommended working set, since the engine
    /// allocates several full-resolution RGBA16F targets plus history buffers per stream.
    public static func isSupported(device: MTLDevice) -> Bool {
        let key = device.registryID

        lock.lock()
        if let cached = cache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let familyOK = device.supportsFamily(.mac2)
        let memoryOK = device.recommendedMaxWorkingSetSize >= 512 * 1024 * 1024
        let result = familyOK && memoryOK

        lock.lock()
        cache[key] = result
        lock.unlock()

        return result
    }

    /// Convenience check against `MTLCreateSystemDefaultDevice()`.
    public static func isDefaultDeviceSupported() -> Bool {
        guard let dev = MTLCreateSystemDefaultDevice() else { return false }
        return isSupported(device: dev)
    }
}

/// Owns the GPU resources and compiled compute pipelines for Super Frame (MCFI)
/// synthesis: prev/curr frame history, luma/flow/occlusion textures, and the scene-cut
/// stats buffer.
///
/// Not thread-safe by itself - callers must serialize access the same way the rest of
/// the Metal renderer serializes access to `renderLocked()` (via `renderLock`/`sizeLock`).
internal final class DKSuperFrameEngine {

    let deviceRegistryID: UInt64

    private let device: MTLDevice

    private let pipelineExtractLuma: MTLComputePipelineState
    private let pipelineDownsample: MTLComputePipelineState
    private let pipelineSceneCutDetect: MTLComputePipelineState
    private let pipelineEstimateFlow: MTLComputePipelineState
    private let pipelineSmoothFlow: MTLComputePipelineState
    private let pipelineSynthesize: MTLComputePipelineState

    // History textures (prev/curr), swapped via advanceHistorySlot().
    private var prevRGBA: MTLTexture?
    private var currRGBA: MTLTexture?
    private var synthRGBA: MTLTexture?

    private var prevLuma: MTLTexture?
    private var currLuma: MTLTexture?
    private var prevSmall64x36: MTLTexture?
    private var currSmall64x36: MTLTexture?

    private var fwdFlow: MTLTexture?
    private var bwdFlow: MTLTexture?
    private var fwdFlowSmoothed: MTLTexture?
    private var bwdFlowSmoothed: MTLTexture?
    private var occlusionTex: MTLTexture?

    private var sceneCutBuffer: MTLBuffer?

    private var targetWidth: Int = 0
    private var targetHeight: Int = 0
    private var lumaWidth: Int = 0
    private var lumaHeight: Int = 0

    private var validFrameCount: Int = 0

    // Lifetime counters for honest telemetry -- incremented only at the exact point the
    // corresponding real GPU dispatch (or CPU readback of already-shared GPU output)
    // happens, never estimated.
    private(set) var sourceFrameCount: UInt64 = 0
    private(set) var flowDispatchCount: UInt64 = 0
    private(set) var synthFrameCount: UInt64 = 0
    private(set) var sceneCutCount: UInt64 = 0
    private var sceneCutBufferHasData = false

    // Encoding a dispatch onto a command buffer is not the same as that dispatch ever
    // running on the GPU -- the caller can still hit a later failure guard and discard
    // the buffer uncommitted. So these per-call events are held here provisionally and
    // only folded into the lifetime counters above via `commitPendingTelemetry()`, which
    // the caller must call ONLY after every remaining failure point for this frame has
    // already passed (i.e. the buffer is guaranteed to reach `commit()`).
    private var pendingSourceFrameValid = false
    private var pendingFlowDispatch = false
    private var pendingSceneCutHit = false
    private var pendingSynthDispatch = false

    private static let smallLumaW = 64
    private static let smallLumaH = 36

    var hasValidPair: Bool { validFrameCount >= 2 }

    var currentFrameTexture: MTLTexture? { currRGBA }

    /// Sum of all currently-allocated history/flow/synth texture bytes, for honest
    /// telemetry (not a static estimate -- 0 whenever `ensureTargets` has not (yet, or
    /// no longer) allocated real GPU memory, e.g. SuperFrame off or torn down).
    var allocatedHistoryBytes: Int {
        guard targetWidth > 0, targetHeight > 0 else { return 0 }
        // prevRGBA + currRGBA + synthRGBA: rgba16Float = 8 bytes/pixel.
        let rgbaBytes = 3 * targetWidth * targetHeight * 8
        // prev/curr full-res luma + prev/curr 64x36 luma: r16Float = 2 bytes/pixel.
        let lumaBytes = 2 * lumaWidth * lumaHeight * 2 + 2 * Self.smallLumaW * Self.smallLumaH * 2
        // fwd/bwd flow + fwd/bwd smoothed flow: rg16Float = 4 bytes/pixel; occlusion: r16Float = 2 bytes/pixel.
        let flowBytes = 4 * lumaWidth * lumaHeight * 4 + lumaWidth * lumaHeight * 2
        return rgbaBytes + lumaBytes + flowBytes
    }
    var synthesizedTexture: MTLTexture? { synthRGBA }

    init?(device: MTLDevice) {
        self.device = device
        self.deviceRegistryID = device.registryID

        guard let library = try? device.makeLibrary(source: DKSuperFrameShaders.shaderSource, options: nil) else {
            return nil
        }

        func makePipeline(_ name: String) -> MTLComputePipelineState? {
            guard let function = library.makeFunction(name: name) else { return nil }
            return try? device.makeComputePipelineState(function: function)
        }

        guard
            let extractLuma = makePipeline("sf_extract_luma"),
            let downsample = makePipeline("sf_downsample_64x36"),
            let sceneCutDetect = makePipeline("sf_scenecut_detect"),
            let estimateFlow = makePipeline("sf_estimate_flow"),
            let smoothFlow = makePipeline("sf_smooth_flow"),
            let synthesize = makePipeline("sf_synthesize_mcfi")
        else {
            return nil
        }

        self.pipelineExtractLuma = extractLuma
        self.pipelineDownsample = downsample
        self.pipelineSceneCutDetect = sceneCutDetect
        self.pipelineEstimateFlow = estimateFlow
        self.pipelineSmoothFlow = smoothFlow
        self.pipelineSynthesize = synthesize
    }

    // MARK: - Resource (re)allocation

    /// Allocates (or reallocates, if size changed) all private-storage targets for the
    /// given full output resolution. Returns `false` on allocation failure (caller
    /// should treat Super Frame as unavailable for this size rather than crash).
    func ensureTargets(width: Int, height: Int) -> Bool {
        guard width > 0, height > 0 else { return false }
        if width == targetWidth, height == targetHeight,
           prevRGBA != nil, currRGBA != nil, synthRGBA != nil {
            return true
        }

        let isLargeRes = width > 1920 || height > 1920
        let newLumaWidth = isLargeRes ? 960 : 640
        let newLumaHeight = isLargeRes ? 540 : 360

        func makeRGBA16F(_ w: Int, _ h: Int) -> MTLTexture? {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
            desc.storageMode = .private
            desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
            return device.makeTexture(descriptor: desc)
        }

        func makeR16F(_ w: Int, _ h: Int) -> MTLTexture? {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .r16Float, width: w, height: h, mipmapped: false)
            desc.storageMode = .private
            desc.usage = [.shaderRead, .shaderWrite]
            return device.makeTexture(descriptor: desc)
        }

        func makeRG16F(_ w: Int, _ h: Int) -> MTLTexture? {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rg16Float, width: w, height: h, mipmapped: false)
            desc.storageMode = .private
            desc.usage = [.shaderRead, .shaderWrite]
            return device.makeTexture(descriptor: desc)
        }

        guard
            let newPrevRGBA = makeRGBA16F(width, height),
            let newCurrRGBA = makeRGBA16F(width, height),
            let newSynthRGBA = makeRGBA16F(width, height),
            let newPrevLuma = makeR16F(newLumaWidth, newLumaHeight),
            let newCurrLuma = makeR16F(newLumaWidth, newLumaHeight),
            let newPrevSmall = makeR16F(Self.smallLumaW, Self.smallLumaH),
            let newCurrSmall = makeR16F(Self.smallLumaW, Self.smallLumaH),
            let newFwdFlow = makeRG16F(newLumaWidth, newLumaHeight),
            let newBwdFlow = makeRG16F(newLumaWidth, newLumaHeight),
            let newFwdFlowSmoothed = makeRG16F(newLumaWidth, newLumaHeight),
            let newBwdFlowSmoothed = makeRG16F(newLumaWidth, newLumaHeight),
            let newOcclusion = makeR16F(newLumaWidth, newLumaHeight),
            let newSceneCutBuffer = device.makeBuffer(
                length: MemoryLayout<DKSuperFrameSceneCutStats>.stride, options: .storageModeShared)
        else {
            return false
        }

        targetWidth = width
        targetHeight = height
        lumaWidth = newLumaWidth
        lumaHeight = newLumaHeight

        prevRGBA = newPrevRGBA
        currRGBA = newCurrRGBA
        synthRGBA = newSynthRGBA
        prevLuma = newPrevLuma
        currLuma = newCurrLuma
        prevSmall64x36 = newPrevSmall
        currSmall64x36 = newCurrSmall
        fwdFlow = newFwdFlow
        bwdFlow = newBwdFlow
        fwdFlowSmoothed = newFwdFlowSmoothed
        bwdFlowSmoothed = newBwdFlowSmoothed
        occlusionTex = newOcclusion
        sceneCutBuffer = newSceneCutBuffer
        validFrameCount = 0

        return true
    }

    /// Swaps prev/curr history slots so the next real frame renders into `currRGBA`
    /// while the previous `currRGBA` becomes the new `prevRGBA`. Call once per real
    /// decoded frame, before encoding the new frame's render into `currRGBA`.
    func advanceHistorySlot() {
        swap(&prevRGBA, &currRGBA)
        swap(&prevLuma, &currLuma)
        swap(&prevSmall64x36, &currSmall64x36)
    }

    /// Marks that a real frame has now been ingested into `currRGBA`/`currLuma`.
    /// `hasValidPair` becomes true once at least 2 consecutive frames have been
    /// ingested without an intervening `reset()`.
    func markCurrentFrameValid() {
        if validFrameCount < 2 {
            validFrameCount += 1
        }
        pendingSourceFrameValid = true
    }

    // MARK: - Encoding

    /// Dispatches the luma-extract/downsample stage unconditionally, and (once a
    /// valid prev/curr pair exists) the scene-cut/flow/smoothing stages.
    func encodeFlowAnalysis(commandBuffer: MTLCommandBuffer, mode: DKSuperFrameMode) {
        guard let currRGBA, let currLuma, let currSmall64x36 else { return }

        guard let extractEncoder = commandBuffer.makeComputeCommandEncoder() else { return }
        extractEncoder.label = "sf_extract_luma"
        extractEncoder.setComputePipelineState(pipelineExtractLuma)
        extractEncoder.setTexture(currRGBA, index: 0)
        extractEncoder.setTexture(currLuma, index: 1)
        dispatchCeil(extractEncoder, pipelineExtractLuma, width: currLuma.width, height: currLuma.height)
        extractEncoder.endEncoding()

        guard let downsampleEncoder = commandBuffer.makeComputeCommandEncoder() else { return }
        downsampleEncoder.label = "sf_downsample_64x36"
        downsampleEncoder.setComputePipelineState(pipelineDownsample)
        downsampleEncoder.setTexture(currLuma, index: 0)
        downsampleEncoder.setTexture(currSmall64x36, index: 1)
        dispatchCeil(downsampleEncoder, pipelineDownsample, width: currSmall64x36.width, height: currSmall64x36.height)
        downsampleEncoder.endEncoding()

        guard hasValidPair,
              let prevLuma, let prevSmall64x36,
              let fwdFlow, let bwdFlow, let fwdFlowSmoothed, let bwdFlowSmoothed, let occlusionTex,
              let sceneCutBuffer
        else { return }

        // `sceneCutBuffer` is `.storageModeShared` (allocated in `ensureTargets`), so the
        // CPU can read the *previous* dispatch's result directly here, before this frame's
        // `cutEncoder` overwrites it -- free readback, no blit, same honesty bar as the
        // scene-luminance HUD path. Skipped on the very first dispatch (uninitialized memory).
        if sceneCutBufferHasData {
            let prevCut = sceneCutBuffer.contents().load(as: DKSuperFrameSceneCutStats.self)
            if prevCut.isCut != 0 { pendingSceneCutHit = true }
        }
        pendingFlowDispatch = true

        var uniforms = makeUniforms(alpha: 0, mode: mode)

        guard let cutEncoder = commandBuffer.makeComputeCommandEncoder() else { return }
        cutEncoder.label = "sf_scenecut_detect"
        cutEncoder.setComputePipelineState(pipelineSceneCutDetect)
        cutEncoder.setTexture(prevSmall64x36, index: 0)
        cutEncoder.setTexture(currSmall64x36, index: 1)
        cutEncoder.setBuffer(sceneCutBuffer, offset: 0, index: 0)
        cutEncoder.setBytes(&uniforms, length: MemoryLayout<DKSuperFrameUniforms>.stride, index: 1)
        cutEncoder.dispatchThreadgroups(
            MTLSize(width: 1, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        cutEncoder.endEncoding()
        sceneCutBufferHasData = true

        guard let flowEncoder = commandBuffer.makeComputeCommandEncoder() else { return }
        flowEncoder.label = "sf_estimate_flow"
        flowEncoder.setComputePipelineState(pipelineEstimateFlow)
        flowEncoder.setTexture(prevLuma, index: 0)
        flowEncoder.setTexture(currLuma, index: 1)
        flowEncoder.setTexture(fwdFlow, index: 2)
        flowEncoder.setTexture(bwdFlow, index: 3)
        flowEncoder.setBytes(&uniforms, length: MemoryLayout<DKSuperFrameUniforms>.stride, index: 0)
        dispatchCeil(flowEncoder, pipelineEstimateFlow, width: lumaWidth, height: lumaHeight)
        flowEncoder.endEncoding()

        guard let smoothEncoder = commandBuffer.makeComputeCommandEncoder() else { return }
        smoothEncoder.label = "sf_smooth_flow"
        smoothEncoder.setComputePipelineState(pipelineSmoothFlow)
        smoothEncoder.setTexture(fwdFlow, index: 0)
        smoothEncoder.setTexture(bwdFlow, index: 1)
        smoothEncoder.setTexture(fwdFlowSmoothed, index: 2)
        smoothEncoder.setTexture(bwdFlowSmoothed, index: 3)
        smoothEncoder.setTexture(occlusionTex, index: 4)
        dispatchCeil(smoothEncoder, pipelineSmoothFlow, width: lumaWidth, height: lumaHeight)
        smoothEncoder.endEncoding()
    }

    /// Dispatches the final MCFI synthesis stage and returns the texture the caller
    /// should present for this tick: either `currRGBA` verbatim (no valid pair yet) or
    /// `synthRGBA` (the interpolated / scene-cut-snapped result).
    func encodeSynthesize(commandBuffer: MTLCommandBuffer, alpha: Float, mode: DKSuperFrameMode) -> MTLTexture? {
        guard let currRGBA else { return nil }
        guard hasValidPair,
              let prevRGBA, let synthRGBA,
              let fwdFlowSmoothed, let bwdFlowSmoothed, let occlusionTex,
              let sceneCutBuffer
        else {
            return currRGBA
        }

        var uniforms = makeUniforms(alpha: alpha, mode: mode)

        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { return currRGBA }
        encoder.label = "sf_synthesize_mcfi"
        encoder.setComputePipelineState(pipelineSynthesize)
        encoder.setTexture(prevRGBA, index: 0)
        encoder.setTexture(currRGBA, index: 1)
        encoder.setTexture(fwdFlowSmoothed, index: 2)
        encoder.setTexture(bwdFlowSmoothed, index: 3)
        encoder.setTexture(occlusionTex, index: 4)
        encoder.setTexture(synthRGBA, index: 5)
        encoder.setBytes(&uniforms, length: MemoryLayout<DKSuperFrameUniforms>.stride, index: 0)
        encoder.setBuffer(sceneCutBuffer, offset: 0, index: 1)
        dispatchCeil(encoder, pipelineSynthesize, width: targetWidth, height: targetHeight)
        encoder.endEncoding()

        pendingSynthDispatch = true
        return synthRGBA
    }

    /// Promotes this frame's pending counter events to the permanent lifetime counters.
    /// Call ONLY once the command buffer that encoded them is guaranteed to reach
    /// `commit()` -- never speculatively, so a counter never reflects GPU work that was
    /// encoded but then discarded uncommitted.
    func commitPendingTelemetry() {
        if pendingSourceFrameValid { sourceFrameCount &+= 1 }
        if pendingFlowDispatch { flowDispatchCount &+= 1 }
        if pendingSceneCutHit { sceneCutCount &+= 1 }
        if pendingSynthDispatch { synthFrameCount &+= 1 }
        discardPendingTelemetry()
    }

    /// Drops this frame's pending counter events without promoting them -- call on a
    /// failure path where this frame's command buffer will never be committed.
    func discardPendingTelemetry() {
        pendingSourceFrameValid = false
        pendingFlowDispatch = false
        pendingSceneCutHit = false
        pendingSynthDispatch = false
    }

    // MARK: - Lifecycle

    /// Keeps textures allocated but forgets history: the next frame will not be
    /// treated as having a valid prior pair until 2 more frames are ingested.
    func reset() {
        validFrameCount = 0
        sceneCutBufferHasData = false
        discardPendingTelemetry()
    }

    /// Releases all GPU resources. Safe to call multiple times.
    func teardown() {
        prevRGBA = nil
        currRGBA = nil
        synthRGBA = nil
        prevLuma = nil
        currLuma = nil
        prevSmall64x36 = nil
        currSmall64x36 = nil
        fwdFlow = nil
        bwdFlow = nil
        fwdFlowSmoothed = nil
        bwdFlowSmoothed = nil
        occlusionTex = nil
        sceneCutBuffer = nil
        validFrameCount = 0
        targetWidth = 0
        targetHeight = 0
    }

    // MARK: - Private helpers

    private func makeUniforms(alpha: Float, mode: DKSuperFrameMode) -> DKSuperFrameUniforms {
        DKSuperFrameUniforms(
            alpha: alpha,
            mode: mode.rawValue,
            flowWidth: UInt32(lumaWidth),
            flowHeight: UInt32(lumaHeight),
            fullWidth: UInt32(targetWidth),
            fullHeight: UInt32(targetHeight),
            cutThreshold: 0.35,
            lumaJumpThreshold: 0.4)
    }

    private func dispatchCeil(_ encoder: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, width: Int, height: Int) {
        let w = pipeline.threadExecutionWidth
        let h = max(1, pipeline.maxTotalThreadsPerThreadgroup / w)
        let threadsPerGroup = MTLSize(width: w, height: h, depth: 1)
        let groups = MTLSize(
            width: (width + w - 1) / w,
            height: (height + h - 1) / h,
            depth: 1)
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: threadsPerGroup)
    }
}
