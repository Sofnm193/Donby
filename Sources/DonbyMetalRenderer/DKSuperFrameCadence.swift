import Foundation

/// Tracks interpolation cadence state and computes the blend alpha for Super Frame
/// reconstruction.
///
/// `DKSuperFrameCadence` is a pure, Sendable value type: it owns no Metal resources or
/// GPU state, only the per-frame timing needed to decide whether/where to interpolate
/// between two decoded frames.
public struct DKSuperFrameCadence: Sendable {

    /// Cadence lock state.
    public enum State: Equatable, Sendable {
        /// No observations yet, or just reset.
        case idle
        /// Observing frame intervals, not yet confident enough to interpolate.
        case locking
        /// Cadence is locked; estimatedSourceDuration is trustworthy.
        case locked
        /// Interpolation is bypassed this tick (seek, pause, rate out of range, etc).
        case bypassed
    }

    public private(set) var state: State = .idle

    /// Estimated per-frame duration of the *source* content, in seconds.
    /// 0 until enough samples have been observed to form an estimate.
    public private(set) var estimatedSourceDuration: Double = 0

    // MARK: - Private tracking state

    private var lastPts: Double?
    private var lastUptime: Double?
    private var lockingSamples: [Double] = []
    private var bypassTickCount: Int = 0

    private static let lockingSampleCountRequired = 6
    private static let maxLockingSamples = 12
    private static let hysteresisTicks = 2
    private static let minSourceDuration = 1.0 / 240.0
    private static let maxSourceDuration = 1.0 / 4.0

    public init() {}

    /// Resets all cadence tracking to the initial idle state.
    /// Called on seek, source switch, or when handing off to a scene-cut bypass.
    public mutating func reset() {
        state = .idle
        estimatedSourceDuration = 0
        lastPts = nil
        lastUptime = nil
        lockingSamples.removeAll(keepingCapacity: true)
        bypassTickCount = 0
    }

    /// Call once per decoded source frame (the CVDisplayLink tick that produced a new
    /// pixel buffer).
    ///
    /// - Returns: `true` if cadence is (or just became) locked and usable for
    ///   interpolation, `false` if idle/locking/bypassed.
    @discardableResult
    public mutating func observeFrame(
        pts: Double,
        uptime: Double,
        isSeeking: Bool,
        isPaused: Bool,
        playbackRate: Double,
        displayRefreshPeriod: Double,
        mode: DKSuperFrameMode
    ) -> Bool {
        guard mode != .off else {
            reset()
            return false
        }

        if isSeeking {
            reset()
            return false
        }

        guard !isPaused, playbackRate >= 0.5, playbackRate <= 2.0 else {
            // Keep an existing lock (don't throw away a good estimate), but mark this
            // tick as bypassed rather than feeding it into the locking/EMA math.
            bypassTickCount += 1
            if state == .locked, bypassTickCount >= Self.hysteresisTicks {
                state = .bypassed
            } else if state == .idle || state == .locking {
                state = .bypassed
            }
            lastPts = pts
            lastUptime = uptime
            return false
        }
        bypassTickCount = 0

        defer {
            lastPts = pts
            lastUptime = uptime
        }

        guard let prevPts = lastPts else {
            state = .locking
            return false
        }

        let delta = pts - prevPts
        guard delta > Self.minSourceDuration, delta < Self.maxSourceDuration else {
            // Non-monotonic or implausible delta (e.g. a discontinuity) - don't poison
            // the sample set with it, but don't drop an existing lock either.
            return state == .locked
        }

        switch state {
        case .idle, .bypassed:
            state = .locking
            lockingSamples.removeAll(keepingCapacity: true)
            lockingSamples.append(delta)
            return false

        case .locking:
            lockingSamples.append(delta)
            if lockingSamples.count > Self.maxLockingSamples {
                lockingSamples.removeFirst(lockingSamples.count - Self.maxLockingSamples)
            }
            if lockingSamples.count >= Self.lockingSampleCountRequired {
                let sorted = lockingSamples.sorted()
                estimatedSourceDuration = sorted[sorted.count / 2]
                state = .locked
                return true
            }
            return false

        case .locked:
            // Slow EMA drift correction so small clock jitter doesn't force a full relock.
            estimatedSourceDuration = estimatedSourceDuration * 0.9 + delta * 0.1
            return true
        }
    }

    /// Computes the blend alpha in `[0, 1]` for the synthetic frame at `uptime`, or
    /// `nil` if interpolation should be bypassed entirely this tick (fall through to
    /// the single real-frame render path).
    public func interpolationAlpha(
        uptime: Double,
        isSeeking: Bool,
        isPaused: Bool,
        playbackRate: Double,
        displayRefreshPeriod: Double,
        mode: DKSuperFrameMode
    ) -> Float? {
        guard mode != .off else { return nil }
        guard !isSeeking, !isPaused else { return nil }
        guard playbackRate >= 0.5, playbackRate <= 2.0 else { return nil }
        guard state == .locked, estimatedSourceDuration > 0 else { return nil }
        guard let lastUptime else { return nil }

        let elapsed = uptime - lastUptime
        guard elapsed >= 0, elapsed < estimatedSourceDuration * 2 else { return nil }

        let alpha = elapsed / estimatedSourceDuration
        return Float(min(max(alpha, 0.0), 1.0))
    }
}
