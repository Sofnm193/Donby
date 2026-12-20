use crate::clock_probe::ClockProbe;
use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU64, Ordering};
use std::time::Instant;

static EPOCH: std::sync::OnceLock<Instant> = std::sync::OnceLock::new();

#[inline]
pub fn steady_now_ns() -> i64 {
    let base = EPOCH.get_or_init(Instant::now);
    base.elapsed().as_nanos() as i64
}

#[inline]
pub fn elapsed_since_ns(start_ns: i64) -> f64 {
    if start_ns <= 0 {
        return 0.0;
    }
    let diff = steady_now_ns() - start_ns;
    if diff > 0 {
        (diff as f64) * 1e-9
    } else {
        0.0
    }
}

#[inline]
pub fn load_f64(atom: &AtomicU64) -> f64 {
    f64::from_bits(atom.load(Ordering::Acquire))
}

#[inline]
pub fn store_f64(atom: &AtomicU64, val: f64) {
    atom.store(val.to_bits(), Ordering::Release);
}

/// Lock-free master A/V clock state shared between AudioQueue, CVDisplayLink, and demux/seek threads.
pub struct ClockState {
    pub(crate) current_pos_bits: AtomicU64,
    pub(crate) audio_clock_base_pts_bits: AtomicU64,
    pub(crate) audio_clock_base_sample_time: AtomicI64,
    pub(crate) audio_underrun_samples: AtomicI64,
    pub(crate) audio_consecutive_underrun_samples: AtomicI64,
    pub(crate) audio_clock_calibrated: AtomicBool,
    pub(crate) fallback_audio_clock_bits: AtomicU64,
    pub(crate) fallback_clock_ns: AtomicI64,
    pub(crate) ext_clock_base_pts_bits: AtomicU64,
    pub(crate) ext_clock_start_ns: AtomicI64,
    /// Opt-in `DONBY_CLOCK_PROBE` diagnostics; read-only with respect to the fields above.
    pub(crate) probe: ClockProbe,
}

impl Default for ClockState {
    fn default() -> Self {
        Self {
            current_pos_bits: AtomicU64::new(0.0f64.to_bits()),
            audio_clock_base_pts_bits: AtomicU64::new((-1.0f64).to_bits()),
            audio_clock_base_sample_time: AtomicI64::new(0),
            audio_underrun_samples: AtomicI64::new(0),
            audio_consecutive_underrun_samples: AtomicI64::new(0),
            audio_clock_calibrated: AtomicBool::new(false),
            fallback_audio_clock_bits: AtomicU64::new(0.0f64.to_bits()),
            fallback_clock_ns: AtomicI64::new(0),
            ext_clock_base_pts_bits: AtomicU64::new(0.0f64.to_bits()),
            ext_clock_start_ns: AtomicI64::new(0),
            probe: ClockProbe::default(),
        }
    }
}

impl ClockState {
    pub fn reset_to(&self, pts: f64) {
        let now = steady_now_ns();
        store_f64(&self.current_pos_bits, pts);
        store_f64(&self.audio_clock_base_pts_bits, pts);
        store_f64(&self.fallback_audio_clock_bits, pts);
        store_f64(&self.ext_clock_base_pts_bits, pts);
        self.audio_clock_base_sample_time.store(0, Ordering::Release);
        self.audio_underrun_samples.store(0, Ordering::Release);
        self.audio_consecutive_underrun_samples.store(0, Ordering::Release);
        self.audio_clock_calibrated.store(false, Ordering::Release);
        self.fallback_clock_ns.store(now, Ordering::Release);
        self.ext_clock_start_ns.store(now, Ordering::Release);
        self.probe.reset();
    }
}

pub struct SpeedTracker {
    last_bytes: i64,
    last_time: Instant,
    instant_mbs: f64,
}

impl Default for SpeedTracker {
    fn default() -> Self {
        Self {
            last_bytes: 0,
            last_time: Instant::now(),
            instant_mbs: 0.0,
        }
    }
}

impl SpeedTracker {
    pub fn reset(&mut self, cur_bytes: i64) {
        self.last_bytes = cur_bytes;
        self.last_time = Instant::now();
        self.instant_mbs = 0.0;
    }

    pub fn sample(&mut self, cur_bytes: i64) -> f64 {
        let now = Instant::now();
        let dt = now.duration_since(self.last_time).as_secs_f64();
        if dt >= 0.25 {
            let delta = (cur_bytes - self.last_bytes).max(0);
            let current_mbs = (delta as f64 / (1024.0 * 1024.0)) / dt;
            let prev = self.instant_mbs;
            self.instant_mbs = if delta > 0 {
                if prev > 0.0 { prev * 0.35 + current_mbs * 0.65 } else { current_mbs }
            } else if dt > 0.6 {
                0.0
            } else {
                prev * 0.25
            };
            self.last_bytes = cur_bytes;
            self.last_time = now;
        }
        self.instant_mbs.max(0.0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reset_to_rebases_every_anchor() {
        let c = ClockState::default();
        c.audio_clock_calibrated.store(true, Ordering::Release);
        c.audio_underrun_samples.store(99, Ordering::Release);
        let _ = steady_now_ns();
        std::thread::sleep(std::time::Duration::from_millis(2));
        c.reset_to(42.5);
        for a in [&c.current_pos_bits, &c.audio_clock_base_pts_bits, &c.fallback_audio_clock_bits, &c.ext_clock_base_pts_bits] {
            assert_eq!(load_f64(a), 42.5);
        }
        assert!(!c.audio_clock_calibrated.load(Ordering::Acquire));
        assert_eq!(c.audio_underrun_samples.load(Ordering::Acquire), 0);
        assert!(c.ext_clock_start_ns.load(Ordering::Acquire) > 0);
    }

    #[test]
    fn elapsed_scaled_by_rate() {
        let _ = steady_now_ns();
        std::thread::sleep(std::time::Duration::from_millis(1100));
        for rate in [0.5f64, 1.5, 2.0] {
            let start = steady_now_ns() - 1_000_000_000;
            let v = 10.0 + elapsed_since_ns(start) * rate;
            assert!((v - (10.0 + rate)).abs() < 0.05, "rate {rate}: {v}");
        }
    }

    #[test]
    fn speed_tracker_reports_mb_per_s() {
        let mut t = SpeedTracker::default();
        t.reset(0);
        std::thread::sleep(std::time::Duration::from_millis(300));
        let v = t.sample(3 * 1024 * 1024);
        assert!(v > 5.0 && v < 12.0, "{v}");
    }
}
