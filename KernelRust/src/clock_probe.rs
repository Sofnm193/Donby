//! Opt-in master audio clock probe gated by `DONBY_CLOCK_PROBE=1`.
//!
//! Emits at most one log line per second from `get_audio_clock` so the hardware sample-time rate can be
//! compared against wall time at different playback rates. Read-only: it never mutates clock state.
//! When the variable is unset the only cost is one `OnceLock` load per clock read.

use crate::clock::{steady_now_ns, ClockState};
use crate::emit_log;
use std::sync::atomic::{AtomicI64, AtomicU64, Ordering};
use std::sync::OnceLock;

const PROBE_INTERVAL_NS: i64 = 1_000_000_000;
const GAP_INTERVAL_NS: i64 = 1_500_000_000;
const SAMPLE_RATE: f64 = 48_000.0;

fn env_flag_enabled(v: Option<&str>) -> bool {
    v.and_then(|s| s.bytes().next())
        .is_some_and(|b| matches!(b, b'1' | b't' | b'T'))
}

pub(crate) fn enabled() -> bool {
    static ENABLED: OnceLock<bool> = OnceLock::new();
    *ENABLED.get_or_init(|| env_flag_enabled(std::env::var("DONBY_CLOCK_PROBE").ok().as_deref()))
}

/// Called from `get_audio_clock` right after a successful hardware sample-time read.
#[inline]
pub(crate) fn observe(clock: &ClockState, rate: f32, hw_sample_time: i64, clk: f64) {
    if !enabled() {
        return;
    }
    let underrun = clock.audio_underrun_samples.load(Ordering::Relaxed);
    if let Some(line) = clock
        .probe
        .sample_at(steady_now_ns(), rate, hw_sample_time, underrun, clk)
    {
        emit_log(0, &line);
    }
}

/// Per-player probe state. `last_ns == 0` means the next sample starts a new series.
#[derive(Default)]
pub(crate) struct ClockProbe {
    last_ns: AtomicI64,
    last_hw: AtomicI64,
    last_underrun: AtomicI64,
    last_clk_bits: AtomicU64,
}

impl ClockProbe {
    pub(crate) fn reset(&self) {
        self.last_ns.store(0, Ordering::Release);
    }

    /// Returns a log line when at least `PROBE_INTERVAL_NS` passed since the previous line.
    /// The CAS on `last_ns` lets exactly one concurrent caller win each interval.
    pub(crate) fn sample_at(&self, now_ns: i64, rate: f32, hw: i64, underrun: i64, clk: f64) -> Option<String> {
        let now_ns = now_ns.max(1);
        let prev_ns = self.last_ns.load(Ordering::Acquire);
        if prev_ns != 0 && now_ns - prev_ns < PROBE_INTERVAL_NS {
            return None;
        }
        if self
            .last_ns
            .compare_exchange(prev_ns, now_ns, Ordering::AcqRel, Ordering::Acquire)
            .is_err()
        {
            return None;
        }
        let prev_hw = self.last_hw.swap(hw, Ordering::AcqRel);
        let prev_underrun = self.last_underrun.swap(underrun, Ordering::AcqRel);
        let prev_clk = f64::from_bits(self.last_clk_bits.swap(clk.to_bits(), Ordering::AcqRel));
        let d_hw = hw - prev_hw;
        if prev_ns == 0 || d_hw < 0 {
            let kind = if prev_ns == 0 { "start" } else { "restart" };
            return Some(format!(
                "DKClockProbe {kind} rate={rate:.2} hw={hw} underrun={underrun} clk={clk:.3}"
            ));
        }
        let d_wall = (now_ns - prev_ns) as f64 * 1e-9;
        let hw_per_s = d_hw as f64 / d_wall;
        let content_ratio = if rate > 0.0 {
            hw_per_s / (SAMPLE_RATE * rate as f64)
        } else {
            0.0
        };
        let clk_per_s = (clk - prev_clk) / d_wall;
        let gap = if now_ns - prev_ns > GAP_INTERVAL_NS { " gap" } else { "" };
        Some(format!(
            "DKClockProbe rate={rate:.2} hw={hw} d_hw={d_hw} d_wall={d_wall:.3} hw_per_s={hw_per_s:.0} \
             content_ratio={content_ratio:.3} d_underrun={} clk={clk:.3} clk_per_s={clk_per_s:.3}{gap}",
            underrun - prev_underrun
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const S: i64 = 1_000_000_000;

    #[test]
    fn env_flag_parsing() {
        assert!(env_flag_enabled(Some("1")));
        assert!(env_flag_enabled(Some("true")));
        assert!(env_flag_enabled(Some("T")));
        assert!(!env_flag_enabled(Some("0")));
        assert!(!env_flag_enabled(Some("")));
        assert!(!env_flag_enabled(None));
    }

    #[test]
    fn rate_limit_and_content_ratio() {
        let p = ClockProbe::default();
        let first = p.sample_at(10 * S, 2.0, 1_000, 0, 5.0).unwrap();
        assert!(first.starts_with("DKClockProbe start rate=2.00"));
        assert!(p.sample_at(10 * S + S / 2, 2.0, 49_000, 0, 6.0).is_none());
        let line = p.sample_at(11 * S, 2.0, 97_000, 0, 7.0).unwrap();
        assert!(line.contains("d_hw=96000"), "{line}");
        assert!(line.contains("hw_per_s=96000"), "{line}");
        assert!(line.contains("content_ratio=1.000"), "{line}");
        assert!(line.contains("clk_per_s=2.000"), "{line}");
        assert!(!line.ends_with(" gap"), "{line}");
    }

    #[test]
    fn device_frame_counting_shows_inverse_ratio() {
        let p = ClockProbe::default();
        p.sample_at(S, 2.0, 0, 0, 0.0).unwrap();
        let line = p.sample_at(2 * S, 2.0, 48_000, 0, 2.0).unwrap();
        assert!(line.contains("content_ratio=0.500"), "{line}");
    }

    #[test]
    fn restart_gap_and_reset() {
        let p = ClockProbe::default();
        p.sample_at(S, 1.0, 500_000, 0, 10.0).unwrap();
        let restart = p.sample_at(2 * S, 1.0, 100, 0, 10.5).unwrap();
        assert!(restart.starts_with("DKClockProbe restart"), "{restart}");
        let gap = p.sample_at(5 * S, 1.0, 48_100, 0, 11.5).unwrap();
        assert!(gap.ends_with(" gap"), "{gap}");
        p.reset();
        let again = p.sample_at(5 * S + 1, 1.0, 48_200, 0, 11.6).unwrap();
        assert!(again.starts_with("DKClockProbe start"), "{again}");
    }
}
