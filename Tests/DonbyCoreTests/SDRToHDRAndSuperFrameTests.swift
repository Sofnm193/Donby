import Foundation
import Testing
import Metal
import DonbyKernelC
@testable import DonbyCore
@testable import DonbyMetalRenderer

@Suite("SDR-to-HDR & Super Frame Core Tests")
struct SDRToHDRAndSuperFrameTests {
    @Test func superFrameModeMetadataAndDefaults() {
        #expect(PlayerSuperFrameMode.allCases == [.off, .low, .medium, .high])
        #expect(PlayerSuperFrameMode.off.rawValue == 0)
        #expect(PlayerSuperFrameMode.low.rawValue == 1)
        #expect(PlayerSuperFrameMode.medium.rawValue == 2)
        #expect(PlayerSuperFrameMode.high.rawValue == 3)

        #expect(PlayerSuperFrameMode.off.localizationKey == "player.superFrame.off")
        #expect(PlayerSuperFrameMode.low.localizationKey == "player.superFrame.low")
        #expect(PlayerSuperFrameMode.medium.localizationKey == "player.superFrame.medium")
        #expect(PlayerSuperFrameMode.high.localizationKey == "player.superFrame.high")

        var state = PlayerColorPipelineState()
        #expect(state.superFrameMode == .off)
        #expect(state.isDefault)

        state.superFrameMode = .medium
        #expect(!state.isDefault)

        state.resetToDefault()
        #expect(state.superFrameMode == .off)
        #expect(state.isDefault)
    }

    @Test func sanitizedGatesSuperFrameByCapabilityAndVideoTrack() {
        let active = PlayerColorPipelineState(
            dynamicRange: .auto,
            dynamicRangeBoost: .medium,
            colorMode: .original,
            textureMode: .off,
            textureStrength: .medium,
            superFrameMode: .high
        )

        let capableWithVideo = active.sanitized(
            isDolbyVision: false,
            isHDR: false,
            hasVideoTrack: true,
            superFrameCapable: true
        )
        #expect(capableWithVideo.superFrameMode == .high)

        let unsupportedGPU = active.sanitized(
            isDolbyVision: false,
            isHDR: false,
            hasVideoTrack: true,
            superFrameCapable: false
        )
        #expect(unsupportedGPU.superFrameMode == .off)
        #expect(unsupportedGPU.dynamicRangeBoost == .medium)

        let noVideoTrack = active.sanitized(
            isDolbyVision: false,
            isHDR: false,
            hasVideoTrack: false,
            superFrameCapable: true
        )
        #expect(noVideoTrack.superFrameMode == .off)
    }

    @Test func enhancementPreferencesRoundTripAndFallback() {
        let suiteName = "com.don.Donby.test.enhancement.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            Issue.record("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(PlayerEnhancementPreferences.loadDefaultBoost(from: defaults) == .off)
        #expect(PlayerEnhancementPreferences.loadDefaultSuperFrame(from: defaults) == .off)

        PlayerEnhancementPreferences.saveDefaultBoost(.high, to: defaults)
        PlayerEnhancementPreferences.saveDefaultSuperFrame(.medium, to: defaults)

        #expect(PlayerEnhancementPreferences.loadDefaultBoost(from: defaults) == .high)
        #expect(PlayerEnhancementPreferences.loadDefaultSuperFrame(from: defaults) == .medium)

        defaults.set(999, forKey: PlayerEnhancementPreferences.hdrDefaultsKey)
        defaults.set(777, forKey: PlayerEnhancementPreferences.superFrameDefaultKey)
        #expect(PlayerEnhancementPreferences.loadDefaultBoost(from: defaults) == .off)
        #expect(PlayerEnhancementPreferences.loadDefaultSuperFrame(from: defaults) == .off)
    }

    @Test func perfBudgetGateReturnsBooleanWithoutCrash() {
        let allowed = PerfBudgetGate.allowsSuperFrame()
        #expect(allowed == true || allowed == false)
    }
}

/// Adversarial honesty-invariant suite for the Detailed Stats HUD: every `@Test` here
/// exists to make the HUD's "actually executed / actually active" claims fail loudly
/// the moment they drift from the real gate logic, rather than silently lying.
@Suite("Detailed Stats HUD Honesty Invariants")
struct HUDHonestyInvariantTests {

    // MARK: - ITM v2 (SDR-to-HDR) bypass decision

    @Test func itmDisabledByUserWhenBoostOff() {
        var uniforms = DKGpuColorUniforms()
        uniforms.transfer_fn = 0
        uniforms.use_dovi_chain = 0
        let override = DKVideoColorOverride(dynamicRange: .auto, dynamicRangeBoost: .off)
        let result = DKITMDecision.evaluate(uniforms: uniforms, colorOverride: override)
        #expect(result.active == false)
        #expect(result.bypassReason == .disabledByUser)
    }

    @Test func itmSourceAlreadyHDRBypassesWhenTargetIsSDR() {
        var uniforms = DKGpuColorUniforms()
        uniforms.transfer_fn = 1
        uniforms.use_dovi_chain = 0
        let override = DKVideoColorOverride(dynamicRange: .sdr, dynamicRangeBoost: .medium)
        let result = DKITMDecision.evaluate(uniforms: uniforms, colorOverride: override)
        #expect(result.active == false)
        #expect(result.bypassReason == .sourceAlreadyHDR)
    }

    @Test func itmDolbyVisionProfile5LocksOutBoost() {
        var uniforms = DKGpuColorUniforms()
        uniforms.transfer_fn = 1
        uniforms.use_dovi_chain = 1
        let override = DKVideoColorOverride(dynamicRange: .hdr10, dynamicRangeBoost: .high)
        let result = DKITMDecision.evaluate(uniforms: uniforms, colorOverride: override)
        #expect(result.active == false)
        #expect(result.bypassReason == .doViActive)
    }

    @Test func itmActuallyExecutesWhenEligible() {
        var uniforms = DKGpuColorUniforms()
        uniforms.transfer_fn = 0
        uniforms.use_dovi_chain = 0
        let override = DKVideoColorOverride(dynamicRange: .auto, dynamicRangeBoost: .medium)
        let result = DKITMDecision.evaluate(uniforms: uniforms, colorOverride: override)
        #expect(result.active == true)
        #expect(result.bypassReason == nil)
    }

    /// Core honesty invariant: `active` and `bypassReason` must never disagree -- a HUD
    /// that reads one must never be contradicted by the other, across every input combo.
    @Test func itmActiveAndBypassReasonAreNeverBothSetOrBothUnset() {
        let dynamicRanges: [DKVideoColorOverride.DynamicRangeTarget] = [.auto, .dolbyVision, .hdr10, .sdr]
        let boosts: [DKVideoColorOverride.DynamicRangeBoost] = [.off, .low, .medium, .high]
        for dynamicRange in dynamicRanges {
            for boost in boosts {
                for transferFn: Int32 in [0, 1] {
                    for doviChain: Int32 in [0, 1] {
                        var uniforms = DKGpuColorUniforms()
                        uniforms.transfer_fn = transferFn
                        uniforms.use_dovi_chain = doviChain
                        let override = DKVideoColorOverride(dynamicRange: dynamicRange, dynamicRangeBoost: boost)
                        let result = DKITMDecision.evaluate(uniforms: uniforms, colorOverride: override)
                        let consistent = (result.active && result.bypassReason == nil) || (!result.active && result.bypassReason != nil)
                        #expect(consistent)
                    }
                }
            }
        }
    }

    // MARK: - Super Frame (MCFI) bypass decision

    @Test func superFrameOffReasonWinsRegardlessOfOtherGates() {
        let reason = DKSuperFrameBypassDecision.evaluate(
            mode: .off,
            pixelFormat: .rgba16Float,
            isNewFrame: true,
            device: MTLCreateSystemDefaultDevice(),
            engine: nil
        )
        #expect(reason == .off)
    }

    @Test func superFrameRejectsNonEDRPixelFormat() {
        let reason = DKSuperFrameBypassDecision.evaluate(
            mode: .smooth,
            pixelFormat: .bgra8Unorm_srgb,
            isNewFrame: true,
            device: MTLCreateSystemDefaultDevice(),
            engine: nil
        )
        #expect(reason == .pixelFormatNotEDR)
    }

    @Test func superFrameSkipsRedundantTicks() {
        let reason = DKSuperFrameBypassDecision.evaluate(
            mode: .smooth,
            pixelFormat: .rgba16Float,
            isNewFrame: false,
            device: MTLCreateSystemDefaultDevice(),
            engine: nil
        )
        #expect(reason == .notThisTick)
    }

    @Test func superFrameWithoutDeviceIsUnsupported() {
        let reason = DKSuperFrameBypassDecision.evaluate(
            mode: .smooth,
            pixelFormat: .rgba16Float,
            isNewFrame: true,
            device: nil,
            engine: nil
        )
        #expect(reason == .deviceUnsupported)
    }

    @Test func superFrameWithNoEngineIsBuildingHistoryOrUnsupported() {
        guard let device = MTLCreateSystemDefaultDevice() else {
            return // No Metal device on this runner -- nothing GPU-backed to assert here.
        }
        let reason = DKSuperFrameBypassDecision.evaluate(
            mode: .smooth,
            pixelFormat: .rgba16Float,
            isNewFrame: true,
            device: device,
            engine: nil
        )
        let expected: DKSuperFrameBypassReason = DKSuperFrameCapability.isSupported(device: device) ? .buildingHistory : .deviceUnsupported
        #expect(reason == expected)
    }

    // MARK: - Snapshot defaults: `.empty` must never claim real work happened

    @Test func emptySnapshotNeverClaimsExecutionOrLiveData() {
        let snapshot = DKRenderTelemetrySnapshot.empty
        #expect(snapshot.itmActuallyExecuted == false)
        #expect(snapshot.itmBypassReason == .disabledByUser)
        #expect(snapshot.itmExecutedFrames == 0)
        #expect(snapshot.superFrameActuallyActive == false)
        #expect(snapshot.superFrameBypassReason == .off)
        #expect(snapshot.flowDispatchCount == 0)
        #expect(snapshot.synthFrameCount == 0)
        #expect(snapshot.sourceFrameCount == 0)
        #expect(snapshot.sceneCutCount == 0)
        #expect(snapshot.historyTextureBytes == 0)
        #expect(snapshot.hasValidPair == false)
        #expect(snapshot.lastAlpha == nil)
        #expect(snapshot.sceneLuminance == .notApplicable)
    }

    // MARK: - Bypass-reason enums must stay exhaustive (no case silently dropped)

    @Test func bypassReasonEnumsCoverAllDocumentedCases() {
        #expect(DKITMBypassReason.allCases.count == 3)
        for reason: DKITMBypassReason in [.disabledByUser, .sourceAlreadyHDR, .doViActive] {
            #expect(DKITMBypassReason.allCases.contains(reason))
        }

        #expect(DKSuperFrameBypassReason.allCases.count == 6)
        for reason: DKSuperFrameBypassReason in [.off, .pixelFormatNotEDR, .deviceUnsupported, .notThisTick, .buildingHistory, .renderPathUnsupported] {
            #expect(DKSuperFrameBypassReason.allCases.contains(reason))
        }
    }
}
