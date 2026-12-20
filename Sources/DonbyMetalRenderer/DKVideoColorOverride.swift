import Foundation
import simd
import DonbyKernelC

/// Real-time 4-stage Metal color management override configured per playback session.
public struct DKVideoColorOverride: Sendable, Equatable {
    public enum DynamicRangeTarget: UInt32, Sendable, Equatable {
        case auto = 0
        case dolbyVision = 1
        case hdr10 = 2
        case sdr = 3
    }

    public enum DynamicRangeBoost: UInt32, Sendable, Equatable {
        case off = 0
        case low = 1
        case medium = 2
        case high = 3
    }

    public enum ColorMode: UInt32, Sendable, Equatable {
        case original = 0
        case bwFilm = 1
        case highContrastBW = 2
    }

    public enum TextureMode: UInt32, Sendable, Equatable {
        case off = 0
        case screen = 1
        case filmGrain = 2
    }

    public enum TextureStrength: UInt32, Sendable, Equatable {
        case low = 0
        case medium = 1
        case high = 2
    }

    /// SDR-to-HDR preset labels, a zero-cost 1:1 relabeling of `DynamicRangeBoost`.
    /// Never an independent source of truth -- always bridged from `dynamicRangeBoost`.
    public enum SDRToHDRPreset: UInt32, Sendable, Equatable, CaseIterable {
        case off = 0
        case natural = 1
        case cinema = 2
        case vivid = 3
    }

    public var dynamicRange: DynamicRangeTarget
    public var dynamicRangeBoost: DynamicRangeBoost
    public var colorMode: ColorMode
    public var textureMode: TextureMode
    public var textureStrength: TextureStrength

    /// Bridged 1:1 view of `dynamicRangeBoost` as an `SDRToHDRPreset`.
    public var sdrToHDRPreset: SDRToHDRPreset {
        get { SDRToHDRPreset(rawValue: dynamicRangeBoost.rawValue) ?? .off }
        set { dynamicRangeBoost = DynamicRangeBoost(rawValue: newValue.rawValue) ?? .off }
    }

    public static let `default` = DKVideoColorOverride()

    public init(
        dynamicRange: DynamicRangeTarget = .auto,
        dynamicRangeBoost: DynamicRangeBoost = .off,
        colorMode: ColorMode = .original,
        textureMode: TextureMode = .off,
        textureStrength: TextureStrength = .medium
    ) {
        self.dynamicRange = dynamicRange
        self.dynamicRangeBoost = dynamicRangeBoost
        self.colorMode = colorMode
        self.textureMode = textureMode
        self.textureStrength = textureStrength
    }
}

/// Pure MetalRenderer-side Super Frame (frame interpolation) quality tier.
/// Never crosses the kernel ABI boundary and is NOT part of `DKToneMapConstants`.
public enum DKSuperFrameMode: UInt32, Sendable, Equatable, CaseIterable {
    case off = 0
    case smooth = 1
    case auto = 2
    case ultra = 3
}

/// 16-byte scene-luminance EMA state layout at `[[buffer(2)]]`.
/// The offscreen Snapshot path still binds a fresh neutral instance per call (no EMA).
/// `DKMetalLayerView+Rendering.swift`'s bi-planar path binds the real, live-updated buffer
/// produced by `DKSceneLuminanceAnalyzer.encode()` (one-frame-latency EMA of key/peak
/// luminance); other render paths (interpolated, BGRA) bind a neutral instance since they
/// have no luma source to analyze.
public struct DKSceneLuminanceStats: Sendable, Equatable {
    public var emaKey: Float = 0.18
    public var emaPeak: Float = 1.0
    public var prevKey: Float = 0.18
    public var flags: UInt32 = 0

    public init(emaKey: Float = 0.18, emaPeak: Float = 1.0, prevKey: Float = 0.18, flags: UInt32 = 0) {
        self.emaKey = emaKey
        self.emaPeak = emaPeak
        self.prevKey = prevKey
        self.flags = flags
    }
}

/// 64-byte fragment constant buffer shared with `DKToneMapConstantsMSL` at `[[buffer(1)]]`.
struct DKToneMapConstants {
    var wSrc: Float
    var maxLum: Float
    var ks: Float
    var dstPeakNits: Float

    var srcPeakNits: Float
    var physicalHeadroom: Float
    var dynamicRange: UInt32
    var dynamicRangeBoost: UInt32

    var colorMode: UInt32
    var textureMode: UInt32
    var textureStrength: UInt32
    var frameSeed: UInt32

    var viewportSize: SIMD2<Float>
    var chromaKnee: Float = 0.35
    var skinProtection: Float = 0.60

    init(
        uniforms: DKGpuColorUniforms,
        colorOverride: DKVideoColorOverride = .default,
        viewportSize: SIMD2<Float> = .zero,
        frameSeed: UInt32 = 0
    ) {
        let physHeadroom = max(uniforms.edr_headroom, 1.0)
        let targetHeadroom: Float = (colorOverride.dynamicRange == .sdr) ? 1.0 : physHeadroom
        let dstPeak = Float(203.0) * targetHeadroom

        let srcPeak: Float
        if colorOverride.dynamicRange == .hdr10 && uniforms.transfer_fn == 1 && uniforms.use_dovi_chain != 0 {
            // Profile 5 (IPTPQc2): lock static 1000 nit peak to eliminate dynamic dimming flicker.
            srcPeak = 1000.0
        } else if uniforms.transfer_fn == 2 {
            srcPeak = max(uniforms.source_peak_nits, 1000.0)
        } else {
            srcPeak = max(uniforms.source_peak_nits, 203.0)
        }

        let w = max(Self.nitsToPQ(srcPeak), 1e-4)
        let mLum = min(max(Self.nitsToPQ(dstPeak) / w, 0.05), 1.0)
        let k = max(1.5 * mLum - 0.5, 0.10)

        // Strict double-boost guard: an already-HDR/DoVi source must never also receive
        // the SDR-to-HDR boost intended for genuinely SDR sources.
        let sourceAlreadyHDR = (uniforms.transfer_fn != 0 || uniforms.use_dovi_chain != 0)
        var effectiveBoost = colorOverride.dynamicRangeBoost
        if sourceAlreadyHDR && colorOverride.dynamicRange == .sdr {
            effectiveBoost = .off
        }

        switch colorOverride.sdrToHDRPreset {
        case .natural:
            self.chromaKnee = 0.35
            self.skinProtection = 0.65
        case .cinema:
            self.chromaKnee = 0.42
            self.skinProtection = 0.70
        case .vivid:
            self.chromaKnee = 0.28
            self.skinProtection = 0.55
        case .off:
            self.chromaKnee = 0.35
            self.skinProtection = 0.60
        }

        self.wSrc = w
        self.maxLum = mLum
        self.ks = k
        self.dstPeakNits = dstPeak
        self.srcPeakNits = srcPeak
        self.physicalHeadroom = physHeadroom
        self.dynamicRange = colorOverride.dynamicRange.rawValue
        self.dynamicRangeBoost = effectiveBoost.rawValue
        self.colorMode = colorOverride.colorMode.rawValue
        self.textureMode = colorOverride.textureMode.rawValue
        self.textureStrength = colorOverride.textureStrength.rawValue
        self.frameSeed = frameSeed
        self.viewportSize = viewportSize
    }

    private static func nitsToPQ(_ nits: Float) -> Float {
        let y = min(max(nits / 10000.0, 0.0), 1.0)
        let m1: Float = 2610.0 / 16384.0
        let m2: Float = (2523.0 / 4096.0) * 128.0
        let c1: Float = 3424.0 / 4096.0
        let c2: Float = (2413.0 / 4096.0) * 32.0
        let c3: Float = (2392.0 / 4096.0) * 32.0
        let ym = powf(y, m1)
        return powf((c1 + c2 * ym) / (1.0 + c3 * ym), m2)
    }
}
