import Foundation

/// Pure, stateless checks for whether current system conditions allow enabling GPU-intensive
/// player enhancements (currently: Super Frame motion interpolation). Foundation-only — no
/// Metal/AppKit/UIKit imports — so it is safe to call from any layer, including preference UI.
public enum PerfBudgetGate {
    /// `false` when the system is thermally throttled (`.serious`/`.critical`) or Low Power Mode
    /// is on. Super Frame's extra synthesis/warp passes are exactly the load that should back off
    /// first under either condition; callers should treat this as an additional gate on top of
    /// `PlayerColorPipelineState.sanitized(superFrameCapable:)`'s hardware-capability check, not a
    /// replacement for it.
    public static func allowsSuperFrame(processInfo: ProcessInfo = .processInfo) -> Bool {
        switch processInfo.thermalState {
        case .serious, .critical:
            return false
        case .nominal, .fair:
            break
        @unknown default:
            break
        }
        if processInfo.isLowPowerModeEnabled {
            return false
        }
        return true
    }
}

/// Persisted (cross-session) defaults for player color/enhancement pipeline toggles.
///
/// Distinct from `PlayerColorPipelineState`, which is session-only and explicitly never
/// written to `UserDefaults`. This struct holds the *defaults* a new playback session should
/// start from. Values are stored as `UInt32` rawValues (not the enums' own rawValue types) so
/// the on-disk layout is stable and non-stringly-typed regardless of how the enums evolve.
/// All loads are defensive: a missing, out-of-range, or otherwise invalid stored value falls
/// back to `.off` rather than throwing or trapping.
public struct PlayerEnhancementPreferences: Sendable, Equatable {
    /// Stores `PlayerDynamicRangeBoost`'s default (HDR boost / SDR-to-HDR preset intensity).
    public static let hdrDefaultsKey = "donby.hdrDefaults.v1"
    /// Stores `PlayerSuperFrameMode`'s default.
    public static let superFrameDefaultKey = "donby.superFrameDefault.v1"

    public var defaultBoost: PlayerDynamicRangeBoost
    public var defaultSuperFrame: PlayerSuperFrameMode

    public init(
        defaultBoost: PlayerDynamicRangeBoost = .off,
        defaultSuperFrame: PlayerSuperFrameMode = .off
    ) {
        self.defaultBoost = defaultBoost
        self.defaultSuperFrame = defaultSuperFrame
    }

    /// Ordinal mapping for `PlayerDynamicRangeBoost`, independent of its own (String) rawValue,
    /// so the persisted `UInt32` layout stays stable even if the enum's display-facing raw
    /// strings ever change.
    private static let boostOrdinals: [PlayerDynamicRangeBoost] = [.off, .low, .medium, .high]

    // MARK: - HDR / dynamic range boost default

    public static func loadDefaultBoost(from defaults: UserDefaults = .standard) -> PlayerDynamicRangeBoost {
        guard defaults.object(forKey: hdrDefaultsKey) != nil else { return .off }
        let stored = defaults.integer(forKey: hdrDefaultsKey)
        guard stored >= 0, stored < boostOrdinals.count else { return .off }
        return boostOrdinals[stored]
    }

    public static func saveDefaultBoost(_ boost: PlayerDynamicRangeBoost, to defaults: UserDefaults = .standard) {
        guard let ordinal = boostOrdinals.firstIndex(of: boost) else {
            defaults.set(0, forKey: hdrDefaultsKey)
            return
        }
        defaults.set(ordinal, forKey: hdrDefaultsKey)
    }

    // MARK: - Super Frame default

    public static func loadDefaultSuperFrame(from defaults: UserDefaults = .standard) -> PlayerSuperFrameMode {
        guard defaults.object(forKey: superFrameDefaultKey) != nil else { return .off }
        let stored = UInt32(exactly: defaults.integer(forKey: superFrameDefaultKey)) ?? .max
        return PlayerSuperFrameMode(rawValue: stored) ?? .off
    }

    public static func saveDefaultSuperFrame(_ mode: PlayerSuperFrameMode, to defaults: UserDefaults = .standard) {
        defaults.set(Int(mode.rawValue), forKey: superFrameDefaultKey)
    }
}
