//! Master/audio playback clock reads and `AudioChunk` ring-buffer draining.
//!
//! Split out of `audio.rs` (ADR-010-style split to stay under AGENTS.md's 800-line
//! cap; zero behavior change) -- these are pure clock-state readers and the
//! `fill_audio_buffer` consumer used by the platform audio-queue fill callbacks in
//! `audio.rs`, kept separate from the AudioQueue lifecycle/decode-worker code that
//! owns the platform PAL calls.

use crate::abi::DKPlayerState;
use crate::clock::{elapsed_since_ns, load_f64, steady_now_ns, store_f64};
use crate::emit_log;
use crate::ffi::dk_plat_audio_get_sample_time;
use crate::player::DKPlayer;
use std::sync::atomic::Ordering;

impl DKPlayer {
    pub(crate) fn get_audio_clock(&self) -> f64 {
        let aq = self.audio_queue_ptr.load(Ordering::Acquire);
        if self.abort_requested.load(Ordering::Acquire) || self.is_closing.load(Ordering::Acquire) || aq.is_null() {
            return load_f64(&self.clock.current_pos_bits);
        }
        if !self.audio_queue_started.load(Ordering::Acquire) {
            let base = load_f64(&self.clock.audio_clock_base_pts_bits);
            return if base >= 0.0 { base } else { load_f64(&self.clock.current_pos_bits) };
        }
        if self.get_state() == DKPlayerState::Paused && self.clock.audio_clock_calibrated.load(Ordering::Acquire) {
            return load_f64(&self.clock.fallback_audio_clock_bits);
        }
        let mut hw_sample_time = 0i64;
        if unsafe { dk_plat_audio_get_sample_time(aq, &mut hw_sample_time) } {
            if !self.clock.audio_clock_calibrated.load(Ordering::Acquire) {
                self.clock.audio_clock_base_sample_time.store(hw_sample_time, Ordering::Release);
                self.clock.audio_underrun_samples.store(0, Ordering::Release);
                self.clock.audio_clock_calibrated.store(true, Ordering::Release);
                emit_log(
                    0,
                    &format!(
                        "DKEngine: Master audio clock calibrated at hardware sample {} (base PTS: {:.3}s)",
                        hw_sample_time,
                        load_f64(&self.clock.audio_clock_base_pts_bits)
                    ),
                );
            }
            let mut sample_diff = hw_sample_time - self.clock.audio_clock_base_sample_time.load(Ordering::Acquire);
            sample_diff -= self.clock.audio_underrun_samples.load(Ordering::Relaxed);
            if sample_diff < 0 {
                sample_diff = 0;
            }
            let clk = load_f64(&self.clock.audio_clock_base_pts_bits) + (sample_diff as f64) / 48_000.0 * (self.rate() as f64);
            store_f64(&self.clock.fallback_audio_clock_bits, clk);
            self.clock.fallback_clock_ns.store(steady_now_ns(), Ordering::Relaxed);
            return clk;
        }
        if self.get_state() == DKPlayerState::Playing && self.clock.audio_clock_calibrated.load(Ordering::Acquire) {
            let elapsed = elapsed_since_ns(self.clock.fallback_clock_ns.load(Ordering::Relaxed)) * (self.rate() as f64);
            return load_f64(&self.clock.fallback_audio_clock_bits) + elapsed;
        }
        let base_pts = load_f64(&self.clock.audio_clock_base_pts_bits);
        if base_pts >= 0.0 {
            base_pts
        } else {
            load_f64(&self.clock.fallback_audio_clock_bits)
        }
    }

    pub(crate) fn get_master_clock(&self) -> f64 {
        if self.abort_requested.load(Ordering::Acquire) || self.is_closing.load(Ordering::Acquire) {
            return 0.0;
        }
        if self.is_seeking() {
            return load_f64(&self.seek_target_bits);
        }
        if self.audio_stream_idx.load(Ordering::Acquire) >= 0
            && !self.audio_queue_ptr.load(Ordering::Acquire).is_null()
            && !self.audio_hal_disabled.load(Ordering::Acquire)
        {
            return self.get_audio_clock();
        }
        if self.get_state() == DKPlayerState::Playing {
            let elapsed = elapsed_since_ns(self.clock.ext_clock_start_ns.load(Ordering::Relaxed)) * (self.rate() as f64);
            return load_f64(&self.clock.ext_clock_base_pts_bits) + elapsed;
        }
        load_f64(&self.clock.ext_clock_base_pts_bits)
    }

    pub(crate) fn fill_audio_buffer(&self, dst: &mut [f32]) {
        let needed_floats = dst.len();
        let mut filled = 0usize;
        if let Ok(mut chunks) = self.audio_chunks_mtx.lock() {
            while filled < needed_floats {
                let Some(front) = chunks.front_mut() else { break };
                let avail = front.pcm.len().saturating_sub(front.read_offset);
                let to_copy = (needed_floats - filled).min(avail);
                dst[filled..filled + to_copy]
                    .copy_from_slice(&front.pcm[front.read_offset..front.read_offset + to_copy]);
                filled += to_copy;
                front.read_offset += to_copy;
                if front.read_offset >= front.pcm.len() {
                    let samples = (front.pcm.len() / 2) as i64;
                    self.buffered_audio_samples.fetch_sub(samples, Ordering::Relaxed);
                    chunks.pop_front();
                }
            }
        }
        if filled < needed_floats {
            dst[filled..].fill(0.0);
            if self.clock.audio_clock_calibrated.load(Ordering::Relaxed) && !self.audio_eof.load(Ordering::Relaxed) {
                let silence_samples = ((needed_floats - filled) / 2) as i64;
                self.clock.audio_underrun_samples.fetch_add(silence_samples, Ordering::Relaxed);
                self.clock
                    .audio_consecutive_underrun_samples
                    .fetch_add(silence_samples, Ordering::Relaxed);
            }
        } else {
            self.clock.audio_consecutive_underrun_samples.store(0, Ordering::Relaxed);
        }
    }

}
