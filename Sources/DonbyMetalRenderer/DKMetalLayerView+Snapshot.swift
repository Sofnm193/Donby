import AppKit
import Metal
import CoreVideo
import CoreGraphics
import simd
import DonbyKernelC

// MARK: - Offscreen Metal Snapshot Rendering

extension DKMetalLayerView {
    /// Shared offscreen Metal context for GPU Display P3 sRGB snapshots and thumbnails.
    private final class OffscreenMetalContext: @unchecked Sendable {
        static let shared = OffscreenMetalContext()
        let lock = NSLock()
        let device: MTLDevice?
        let queue: MTLCommandQueue?
        let texCache: CVMetalTextureCache?
        let videoPipeline: MTLRenderPipelineState?
        let bgraPipeline: MTLRenderPipelineState?
        let subPipeline: MTLRenderPipelineState?
        var stagingTexture: MTLTexture?
        var stagingSize: (width: Int, height: Int) = (0, 0)
        var stagingDeviceID: UInt64 = 0

        static func releaseStagingIfIdle() {
            guard shared.lock.try() else { return }
            shared.stagingTexture = nil
            shared.stagingSize = (0, 0)
            if let cache = shared.texCache {
                CVMetalTextureCacheFlush(cache, 0)
            }
            shared.lock.unlock()
        }

        private init() {
            guard let dev = DKMetalLayerView.preferredMetalDevice(for: nil) ?? MTLCreateSystemDefaultDevice(),
                  let q = dev.makeCommandQueue() else {
                self.device = nil; self.queue = nil; self.texCache = nil
                self.videoPipeline = nil; self.bgraPipeline = nil; self.subPipeline = nil
                return
            }
            var cache: CVMetalTextureCache?
            CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cache)
            self.device = dev
            self.queue = q
            self.texCache = cache

            let pipelines = DKMetalPipelineSet.cached(
                device: dev,
                shaderSource: DKMetalLayerView.metalShaderSource,
                pixelFormat: .rgba8Unorm_srgb
            )
            self.videoPipeline = pipelines?.videoPipeline
            self.bgraPipeline = pipelines?.bgraPipeline
            self.subPipeline = pipelines?.subPipeline
        }
    }

    static func releaseOffscreenStagingIfIdle() {
        OffscreenMetalContext.releaseStagingIfIdle()
    }

    nonisolated public static func renderOffscreenCGImage(
        pixelBuffer: CVPixelBuffer,
        colorUniforms: DKGpuColorUniforms,
        edrHeadroom: Float = 1.0,
        colorOverride: DKVideoColorOverride = .default,
        subtitleRGBA: UnsafePointer<UInt8>? = nil,
        subtitleWidth: Int = 0,
        subtitleHeight: Int = 0,
        outputWidth: Int? = nil,
        outputHeight: Int? = nil,
        maxDimension: Int? = nil
    ) -> CGImage? {
        let ctx = OffscreenMetalContext.shared
        ctx.lock.lock()
        defer { ctx.lock.unlock() }

        guard let dev = ctx.device,
              let queue = ctx.queue,
              let texCache = ctx.texCache,
              let videoPipe = ctx.videoPipeline else { return nil }

        let cleanW = CVPixelBufferGetWidth(pixelBuffer)
        let cleanH = CVPixelBufferGetHeight(pixelBuffer)
        var outW = outputWidth ?? cleanW
        var outH = outputHeight ?? cleanH
        if outputWidth == nil && outputHeight == nil, let maxDim = maxDimension, maxDim > 0 {
            let longest = max(cleanW, cleanH)
            if longest > maxDim {
                let ratio = Double(maxDim) / Double(longest)
                outW = max(2, Int((Double(cleanW) * ratio).rounded()))
                outH = max(2, Int((Double(cleanH) * ratio).rounded()))
            }
        }
        guard outW > 0, outH > 0 else { return nil }

        if ctx.stagingTexture == nil || ctx.stagingSize.width != outW || ctx.stagingSize.height != outH || ctx.stagingDeviceID != dev.registryID {
            let outDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm_srgb,
                width: outW,
                height: outH,
                mipmapped: false
            )
            outDesc.usage = [.renderTarget, .shaderRead]
            outDesc.storageMode = dev.hasUnifiedMemory ? .shared : .managed
            ctx.stagingTexture = dev.makeTexture(descriptor: outDesc)
            ctx.stagingSize = (outW, outH)
            ctx.stagingDeviceID = dev.registryID
        }
        guard let outTex = ctx.stagingTexture else { return nil }

        let pf = CVPixelBufferGetPixelFormatType(pixelBuffer)
        var uniforms = colorUniforms
        uniforms.edr_headroom = max(1.0, edrHeadroom)
        let viewportSize = SIMD2<Float>(Float(outW), Float(outH))

        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = outTex
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].storeAction = .store
        passDesc.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)

        guard let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: passDesc) else { return nil }

        var neutralStats = DKSceneLuminanceStats()

        if pf == kCVPixelFormatType_32BGRA || pf == 0x42475241 {
            guard let bgraPipe = ctx.bgraPipeline else { enc.endEncoding(); return nil }
            var bgraRef: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, texCache, pixelBuffer, nil, .bgra8Unorm, cleanW, cleanH, 0, &bgraRef) == kCVReturnSuccess,
                  let bgraTex = bgraRef.flatMap({ CVMetalTextureGetTexture($0) }) else {
                enc.endEncoding()
                return nil
            }
            var vu = DKVertexUniforms(scale: SIMD2<Float>(1, 1), uvRect: SIMD4<Float>(0, 0, 1, 1))
            var tm = DKToneMapConstants(
                uniforms: uniforms,
                colorOverride: colorOverride,
                viewportSize: viewportSize,
                frameSeed: 0
            )
            enc.setRenderPipelineState(bgraPipe)
            enc.setVertexBytes(&vu, length: MemoryLayout<DKVertexUniforms>.stride, index: 0)
            enc.setFragmentTexture(bgraTex, index: 0)
            enc.setFragmentBytes(&tm, length: MemoryLayout<DKToneMapConstants>.stride, index: 1)
            enc.setFragmentBytes(&neutralStats, length: MemoryLayout<DKSceneLuminanceStats>.stride, index: 2)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        } else {
            let is10Bit = isTenBitBiPlanar(pf)
            if is10Bit && uniforms.bit_depth < 10 { uniforms.bit_depth = 10 }
            let widthY = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            let heightY = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            let widthUV = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
            let heightUV = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)

            var yRef: CVMetalTexture?
            var uvRef: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, texCache, pixelBuffer, nil, is10Bit ? .r16Unorm : .r8Unorm, widthY, heightY, 0, &yRef) == kCVReturnSuccess,
                  CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, texCache, pixelBuffer, nil, is10Bit ? .rg16Unorm : .rg8Unorm, widthUV, heightUV, 1, &uvRef) == kCVReturnSuccess,
                  let yTex = yRef.flatMap({ CVMetalTextureGetTexture($0) }),
                  let uvTex = uvRef.flatMap({ CVMetalTextureGetTexture($0) }) else {
                enc.endEncoding()
                return nil
            }

            let uMax = widthY > 0 ? min(1.0, Float(cleanW) / Float(widthY)) : 1.0
            let vMax = heightY > 0 ? min(1.0, Float(cleanH) / Float(heightY)) : 1.0
            var vu = DKVertexUniforms(scale: SIMD2<Float>(1, 1), uvRect: SIMD4<Float>(0, 0, uMax, vMax))
            var tm = DKToneMapConstants(
                uniforms: uniforms,
                colorOverride: colorOverride,
                viewportSize: viewportSize,
                frameSeed: 0
            )
            enc.setRenderPipelineState(videoPipe)
            enc.setVertexBytes(&vu, length: MemoryLayout<DKVertexUniforms>.stride, index: 0)
            enc.setFragmentTexture(yTex, index: 0)
            enc.setFragmentTexture(uvTex, index: 1)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<DKGpuColorUniforms>.stride, index: 0)
            enc.setFragmentBytes(&tm, length: MemoryLayout<DKToneMapConstants>.stride, index: 1)
            enc.setFragmentBytes(&neutralStats, length: MemoryLayout<DKSceneLuminanceStats>.stride, index: 2)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }

        if let subPtr = subtitleRGBA, subtitleWidth > 0, subtitleHeight > 0,
           let subPipe = ctx.subPipeline {
            let sDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: subtitleWidth, height: subtitleHeight, mipmapped: false)
            sDesc.usage = [.shaderRead]
            sDesc.storageMode = dev.hasUnifiedMemory ? .shared : .managed
            if let sTex = dev.makeTexture(descriptor: sDesc) {
                sTex.replace(region: MTLRegionMake2D(0, 0, subtitleWidth, subtitleHeight), mipmapLevel: 0, withBytes: subPtr, bytesPerRow: subtitleWidth * 4)
                var svu = DKVertexUniforms(scale: SIMD2<Float>(1, 1), uvRect: SIMD4<Float>(0, 0, 1, 1))
                var subFU = DKSubtitleFragmentUniforms(edr_headroom: uniforms.edr_headroom, transfer_fn: uniforms.transfer_fn)
                enc.setRenderPipelineState(subPipe)
                enc.setVertexBytes(&svu, length: MemoryLayout<DKVertexUniforms>.stride, index: 0)
                enc.setFragmentTexture(sTex, index: 0)
                enc.setFragmentBytes(&subFU, length: MemoryLayout<DKSubtitleFragmentUniforms>.stride, index: 0)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
        }

        enc.endEncoding()
        if outTex.storageMode == .managed, let blit = cmd.makeBlitCommandEncoder() {
            blit.synchronize(resource: outTex)
            blit.endEncoding()
        }
        cmd.commit()
        cmd.waitUntilCompleted()
        CVMetalTextureCacheFlush(texCache, 0)

        // GPU hardware already encoded linear Display P3 -> sRGB Display P3 RGBA8 via .rgba8Unorm_srgb
        var rgba8Data = Data(count: outW * outH * 4)
        rgba8Data.withUnsafeMutableBytes { rawBuf in
            if let base = rawBuf.baseAddress {
                outTex.getBytes(base, bytesPerRow: outW * 4, from: MTLRegionMake2D(0, 0, outW, outH), mipmapLevel: 0)
            }
        }

        guard let cs = CGColorSpace(name: CGColorSpace.displayP3),
              let provider = CGDataProvider(data: rgba8Data as CFData) else { return nil }
        return CGImage(
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: outW * 4,
            space: cs,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
