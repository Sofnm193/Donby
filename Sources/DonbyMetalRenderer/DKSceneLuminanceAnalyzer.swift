import Foundation
import Metal

/// Zero-CPU-stall GPU scene-luminance analyzer for adaptive SDR-to-HDR expansion.
///
/// Pipeline (entirely GPU-side, per frame):
///   1. `dk_luma_downsample_64x36` box-filters the frame's luma plane down to a fixed
///      64x36 grid (2304 texels), correcting for video/full range on the way in.
///   2. `dk_luma_reduce_ema` runs as a single 256-thread threadgroup, tree-reduces the
///      64x36 grid to a log-average key (geometric mean) and a peak, then EMA-blends
///      those against the previous frame's stats to avoid pumping/flicker on cuts.
///
/// `encode(...)` never blocks the CPU on this frame's own analysis: it dispatches the
/// current frame's downsample+reduce into the caller's command buffer, but *returns the
/// previous frame's already-GPU-completed stats buffer* for the fragment pass to bind
/// immediately. That one-frame latency is imperceptible and means there is no CPU-side
/// wait and no stall inserted into the render loop. Buffers are `.storageModePrivate`
/// (GPU-only) — nothing ever reads them back on the CPU.
internal final class DKSceneLuminanceAnalyzer {

    // MARK: Embedded MSL

    /// Mirrors `DKSceneLuminanceStats` (Swift, in DKVideoColorOverride.swift) at
    /// `[[buffer(2)]]`: float emaKey, float emaPeak, float prevKey, uint flags (16 bytes).
    static let shaderSource: String = """
    #include <metal_stdlib>
    using namespace metal;

    struct DKSceneLuminanceStatsMSL {
        float emaKey;
        float emaPeak;
        float prevKey;
        uint  flags;
    };

    // Box-filter downsample of the frame's luma plane into a fixed 64x36 grid.
    // Bounds-checked: dispatchThreadgroups rounds up to full 8x8 threadgroups, which can
    // overshoot the exact 64x36 texel count, so out-of-range threads are dropped.
    kernel void dk_luma_downsample_64x36(texture2d<half, access::sample> srcLuma [[texture(0)]],
                                          texture2d<half, access::write> dst64x36 [[texture(1)]],
                                          constant uint &isFullRange [[buffer(0)]],
                                          uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= 64u || gid.y >= 36u) {
            return;
        }
        constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 uv = (float2(gid) + 0.5f) / float2(64.0f, 36.0f);
        float y = float(srcLuma.sample(s, uv).r);
        if (isFullRange == 0u) {
            // Video/legal range (16-235 in 8-bit terms) -> full [0,1] range.
            y = clamp((y - (16.0f / 255.0f)) * (255.0f / (235.0f - 16.0f)), 0.0f, 1.0f);
        }
        dst64x36.write(half4(half(y), 0.0h, 0.0h, 1.0h), gid);
    }

    // Single-threadgroup (256 threads) reduction over the 64x36 grid (2304 texels):
    // log-average luminance (key, geometric mean) + peak, then EMA-blended against the
    // previous frame's stats. Zero simdgroup intrinsics; tree reduction via threadgroup
    // shared memory only, so this is Intel/macOS-13-safe.
    kernel void dk_luma_reduce_ema(texture2d<half, access::read> small64x36 [[texture(0)]],
                                    device DKSceneLuminanceStatsMSL *prevStats [[buffer(0)]],
                                    device DKSceneLuminanceStatsMSL *outStats [[buffer(1)]],
                                    constant float &emaAlpha [[buffer(2)]],
                                    uint tid [[thread_index_in_threadgroup]],
                                    uint tcount [[threads_per_threadgroup]]) {
        threadgroup float sumLog[256];
        threadgroup float sumPeak[256];

        float localLog = 0.0f;
        float localPeak = 0.0f;
        const uint total = 64u * 36u;
        for (uint i = tid; i < total; i += tcount) {
            uint2 p = uint2(i % 64u, i / 64u);
            float y = max(float(small64x36.read(p).r), 1e-4f);
            localLog += log(y);
            localPeak = max(localPeak, y);
        }
        uint idx = min(tid, 255u);
        sumLog[idx] = localLog;
        sumPeak[idx] = localPeak;
        threadgroup_barrier(mem_flags::mem_threadgroup);

        for (uint stride = 128u; stride > 0u; stride >>= 1u) {
            if (idx < stride) {
                sumLog[idx] += sumLog[idx + stride];
                sumPeak[idx] = max(sumPeak[idx], sumPeak[idx + stride]);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }

        if (idx == 0u) {
            float key = exp(sumLog[0] / float(total));
            float peak = sumPeak[0];
            bool hasPrev = prevStats[0].flags != 0u;
            float basisKey = hasPrev ? prevStats[0].emaKey : key;
            float basisPeak = hasPrev ? prevStats[0].emaPeak : peak;
            float alpha = clamp(emaAlpha, 0.0f, 1.0f);
            outStats[0].prevKey = hasPrev ? prevStats[0].emaKey : key;
            outStats[0].emaKey = mix(basisKey, key, alpha);
            outStats[0].emaPeak = mix(basisPeak, peak, alpha);
            outStats[0].flags = 1u;
        }
    }
    """

    // MARK: State

    private let device: MTLDevice
    let deviceRegistryID: UInt64

    private let downsamplePipeline: MTLComputePipelineState
    private let reducePipeline: MTLComputePipelineState
    private var small64x36Texture: MTLTexture

    // Ping-pong GPU-private 16-byte stats buffers. 3 slots so in-flight frames never alias
    // a buffer still being read by a previously-submitted (not yet completed) command buffer.
    private var statsBuffers: [MTLBuffer]
    private var writeIndex: Int = 0

    private let neutralBuffer: MTLBuffer

    /// Default/neutral stats (flags = 0, key = 0.18, peak = 1.0) for callers that need a
    /// valid buffer before the analyzer has produced its first real frame of output —
    /// e.g. the snapshot/export path, which does not run this analyzer at all.
    var neutralStatsBuffer: MTLBuffer { neutralBuffer }

    // MARK: - HUD readback (stats-HUD-only, zero cost unless enabled)
    //
    // `statsBuffers` are `.storageModePrivate` by design (GPU-only, zero CPU-stall hot
    // path). When a stats HUD wants to show the real key/peak, we copy the 16-byte
    // output into a `.storageModeShared` buffer via a blit -- but only when enabled, and
    // throttled to ~4Hz, so playback with the HUD hidden pays exactly zero extra cost.
    private let hudLock = NSLock()
    private var _isHUDReadbackEnabled = false
    private var hudReadbackBuffer: MTLBuffer?
    private var lastHUDReadbackScheduleUptime: TimeInterval = 0
    private var hudStats: DKSceneLuminanceStats?
    private static let hudReadbackMinInterval: TimeInterval = 0.25 // ~4Hz ceiling

    /// Lifetime count of real downsample+reduce dispatches (incremented in `encode()`
    /// only on the path that actually dispatches, never estimated).
    private(set) var dispatchCount: UInt64 = 0

    // `encode()` can only guarantee a dispatch was *encoded* onto the caller's command
    // buffer, not that the buffer ever commits -- the caller may still hit a later
    // failure guard and discard it. So the increment is held here provisionally until
    // the caller calls `commitPendingDispatch()`, which it must do ONLY once every
    // remaining failure point for this frame has already passed.
    private var pendingDispatch = false

    var isHUDReadbackEnabled: Bool {
        get { hudLock.lock(); defer { hudLock.unlock() }; return _isHUDReadbackEnabled }
        set {
            hudLock.lock()
            _isHUDReadbackEnabled = newValue
            if !newValue { hudStats = nil }
            hudLock.unlock()
        }
    }

    /// Most recent CPU-visible stats from the ~4Hz readback blit, or nil if telemetry is
    /// off or no readback has completed yet (never fabricated).
    func hudReadback() -> DKSceneLuminanceStats? {
        hudLock.lock()
        defer { hudLock.unlock() }
        return hudStats
    }

    // Time constant tuned to blend over roughly 0.5-1s at typical playback frame rates —
    // slow enough that cuts/flashes don't pump the exposure, fast enough that a sustained
    // scene change settles within a second.
    private static let emaAlpha: Float = 0.08

    init?(device: MTLDevice) {
        self.device = device
        self.deviceRegistryID = device.registryID

        guard let library = try? device.makeLibrary(source: Self.shaderSource, options: nil),
              let downsampleFn = library.makeFunction(name: "dk_luma_downsample_64x36"),
              let reduceFn = library.makeFunction(name: "dk_luma_reduce_ema"),
              let downsamplePipeline = try? device.makeComputePipelineState(function: downsampleFn),
              let reducePipeline = try? device.makeComputePipelineState(function: reduceFn) else {
            return nil
        }
        self.downsamplePipeline = downsamplePipeline
        self.reducePipeline = reducePipeline

        let texDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r16Float, width: 64, height: 36, mipmapped: false
        )
        texDesc.usage = [.shaderRead, .shaderWrite]
        texDesc.storageMode = .private
        guard let tex = device.makeTexture(descriptor: texDesc) else {
            return nil
        }
        self.small64x36Texture = tex

        let stride = MemoryLayout<DKSceneLuminanceStats>.stride

        guard let neutral = device.makeBuffer(length: stride, options: .storageModeShared) else {
            return nil
        }
        neutral.contents().bindMemory(to: DKSceneLuminanceStats.self, capacity: 1).pointee = DKSceneLuminanceStats()
        self.neutralBuffer = neutral

        var buffers: [MTLBuffer] = []
        for _ in 0..<3 {
            guard let b = device.makeBuffer(length: stride, options: .storageModePrivate) else {
                return nil
            }
            buffers.append(b)
        }
        self.statsBuffers = buffers

        guard Self.zeroFill(buffers, device: device) else {
            return nil
        }
    }

    /// Zero-fills the private ping-pong buffers so the first few frames see `flags == 0`
    /// (no valid prior stats) rather than undefined GPU memory. Only ever used at
    /// construction and on `reset()` — not part of the per-frame hot path, so this one-time
    /// blit (and its implicit commit) carries no steady-state CPU-stall cost.
    private static func zeroFill(_ buffers: [MTLBuffer], device: MTLDevice) -> Bool {
        guard let queue = device.makeCommandQueue() else {
            return false
        }
        for buffer in buffers {
            guard let cb = queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() else {
                return false
            }
            blit.fill(buffer: buffer, range: 0..<buffer.length, value: 0)
            blit.endEncoding()
            cb.commit()
        }
        return true
    }

    /// Clears accumulated EMA state (e.g. on seek/source change) so the next frame starts
    /// from neutral instead of carrying over a stale key/peak from a different clip.
    func reset() {
        writeIndex = 0
        _ = Self.zeroFill(statsBuffers, device: device)
        pendingDispatch = false
    }

    /// Promotes this frame's pending dispatch count to the permanent lifetime counter.
    /// Call ONLY once the command buffer that encoded it is guaranteed to reach
    /// `commit()`.
    func commitPendingDispatch() {
        if pendingDispatch { dispatchCount &+= 1 }
        pendingDispatch = false
    }

    /// Drops this frame's pending dispatch count without promoting it -- call on a
    /// failure path where this frame's command buffer will never be committed.
    func discardPendingDispatch() {
        pendingDispatch = false
    }

    /// Encodes this frame's luminance analysis into `commandBuffer` and returns the stats
    /// buffer the fragment pass should bind at `[[buffer(2)]]` for *this* frame.
    ///
    /// Returns the previous frame's output buffer (one-frame latency), not the buffer being
    /// written by the passes just encoded here — that buffer is still in flight on the GPU
    /// timeline when this call returns, so binding it this frame would require the fragment
    /// pass to wait on it. Returning last frame's already-complete buffer means the only
    /// synchronization needed is Metal's automatic GPU-side hazard tracking between this
    /// buffer's prior write and the fragment encoder's read — no CPU wait, ever.
    func encode(commandBuffer: MTLCommandBuffer, lumaTexture: MTLTexture, isFullRange: Bool) -> MTLBuffer {
        guard lumaTexture.width > 0, lumaTexture.height > 0 else {
            return neutralBuffer
        }

        let readIndex = writeIndex
        let nextIndex = (writeIndex + 1) % statsBuffers.count
        let prevBuffer = statsBuffers[readIndex]
        let outBuffer = statsBuffers[nextIndex]
        writeIndex = nextIndex
        pendingDispatch = true

        guard let downEncoder = commandBuffer.makeComputeCommandEncoder() else {
            return prevBuffer
        }
        downEncoder.label = "DKSceneLuminanceAnalyzer.downsample"
        downEncoder.setComputePipelineState(downsamplePipeline)
        downEncoder.setTexture(lumaTexture, index: 0)
        downEncoder.setTexture(small64x36Texture, index: 1)
        var fullRangeFlag: UInt32 = isFullRange ? 1 : 0
        downEncoder.setBytes(&fullRangeFlag, length: MemoryLayout<UInt32>.stride, index: 0)
        downEncoder.dispatchThreadgroups(
            MTLSize(width: 8, height: 5, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1)
        )
        downEncoder.endEncoding()

        guard let reduceEncoder = commandBuffer.makeComputeCommandEncoder() else {
            return prevBuffer
        }
        reduceEncoder.label = "DKSceneLuminanceAnalyzer.reduceEMA"
        reduceEncoder.setComputePipelineState(reducePipeline)
        reduceEncoder.setTexture(small64x36Texture, index: 0)
        reduceEncoder.setBuffer(prevBuffer, offset: 0, index: 0)
        reduceEncoder.setBuffer(outBuffer, offset: 0, index: 1)
        var alpha = Self.emaAlpha
        reduceEncoder.setBytes(&alpha, length: MemoryLayout<Float>.stride, index: 2)
        reduceEncoder.dispatchThreadgroups(
            MTLSize(width: 1, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
        )
        reduceEncoder.endEncoding()

        encodeHUDReadbackIfDue(commandBuffer: commandBuffer, source: outBuffer)

        return prevBuffer
    }

    /// Encodes a cheap 16-byte blit of this frame's freshly-written stats into a shared
    /// buffer, throttled to `hudReadbackMinInterval`, only while HUD readback is enabled.
    /// Disabled (the common case): no lock contention beyond one bool check, no blit
    /// encoder created, no completion handler added -- zero added GPU/CPU cost.
    private func encodeHUDReadbackIfDue(commandBuffer: MTLCommandBuffer, source: MTLBuffer) {
        hudLock.lock()
        guard _isHUDReadbackEnabled else { hudLock.unlock(); return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastHUDReadbackScheduleUptime >= Self.hudReadbackMinInterval else { hudLock.unlock(); return }
        lastHUDReadbackScheduleUptime = now
        if hudReadbackBuffer == nil {
            hudReadbackBuffer = device.makeBuffer(length: MemoryLayout<DKSceneLuminanceStats>.stride, options: .storageModeShared)
        }
        let dest = hudReadbackBuffer
        hudLock.unlock()
        guard let dest, let blit = commandBuffer.makeBlitCommandEncoder() else { return }
        blit.copy(from: source, sourceOffset: 0, to: dest, destinationOffset: 0, size: MemoryLayout<DKSceneLuminanceStats>.stride)
        blit.endEncoding()
        commandBuffer.addCompletedHandler { [weak self] _ in
            guard let self else { return }
            let value = dest.contents().bindMemory(to: DKSceneLuminanceStats.self, capacity: 1).pointee
            self.hudLock.lock()
            self.hudStats = value
            self.hudLock.unlock()
        }
    }

    func teardown() {
        statsBuffers.removeAll()
    }
}
