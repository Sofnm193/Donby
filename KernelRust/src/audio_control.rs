use crate::abi::DKPlayerState;
use crate::clock::{steady_now_ns, store_f64};
use crate::emit_log;
use crate::ffi::{dk_plat_audio_get_sample_time, dk_plat_audio_pause, dk_plat_audio_set_rate, dk_plat_audio_start_only};
use crate::player::DKPlayer;
use std::ffi::c_void;
use std::sync::atomic::Ordering;
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::thread::{self, JoinHandle};

#[derive(Copy, Clone, PartialEq, Eq)]
enum AqOp {
    None,
    Pause,
    Resume,
}

struct AudioControlInner {
    pending_op: AqOp,
    /// Separate from `pending_op` so a Pause/Resume can never overwrite a pending rate change.
    rate_dirty: bool,
    busy: bool,
    shutdown: bool,
}

struct AudioControlHandle {
    mtx: Mutex<AudioControlInner>,
    cv: Condvar,
    thread: Mutex<Option<JoinHandle<()>>>,
}

static AQ_CONTROLS: OnceLock<Mutex<Vec<(usize, Arc<AudioControlHandle>)>>> = OnceLock::new();

fn registry() -> &'static Mutex<Vec<(usize, Arc<AudioControlHandle>)>> {
    AQ_CONTROLS.get_or_init(|| Mutex::new(Vec::new()))
}

fn get_or_spawn(player: &DKPlayer) -> Arc<AudioControlHandle> {
    let key = player as *const DKPlayer as usize;
    let mut reg = registry().lock().unwrap_or_else(|e| e.into_inner());
    if let Some((_, h)) = reg.iter().find(|(k, _)| *k == key) {
        return Arc::clone(h);
    }
    let handle = Arc::new(AudioControlHandle {
        mtx: Mutex::new(AudioControlInner {
            pending_op: AqOp::None,
            rate_dirty: false,
            busy: false,
            shutdown: false,
        }),
        cv: Condvar::new(),
        thread: Mutex::new(None),
    });
    let worker_handle = Arc::clone(&handle);
    let spawned = thread::Builder::new()
        .name("donby-aq-ctrl".to_string())
        .spawn(move || worker_loop(key, worker_handle))
        .ok();
    if let Ok(mut th) = handle.thread.lock() {
        *th = spawned;
    }
    reg.push((key, Arc::clone(&handle)));
    handle
}

fn find_handle(player: &DKPlayer) -> Option<Arc<AudioControlHandle>> {
    let key = player as *const DKPlayer as usize;
    let reg = registry().lock().unwrap_or_else(|e| e.into_inner());
    reg.iter().find(|(k, _)| *k == key).map(|(_, h)| Arc::clone(h))
}

fn worker_loop(p_addr: usize, handle: Arc<AudioControlHandle>) {
    let p = unsafe { &*(p_addr as *const DKPlayer) };
    loop {
        let (op, rate_dirty) = {
            let mut inner = handle.mtx.lock().unwrap_or_else(|e| e.into_inner());
            while matches!(inner.pending_op, AqOp::None) && !inner.rate_dirty && !inner.shutdown {
                inner = handle.cv.wait(inner).unwrap_or_else(|e| e.into_inner());
            }
            if inner.shutdown {
                break;
            }
            let taken = std::mem::replace(&mut inner.pending_op, AqOp::None);
            let dirty = std::mem::replace(&mut inner.rate_dirty, false);
            inner.busy = true;
            (taken, dirty)
        };

        while p.audio_queue_starting.load(Ordering::Acquire) {
            thread::yield_now();
        }
        if !p.abort_requested.load(Ordering::Acquire) && !p.is_closing.load(Ordering::Acquire) {
            let aq = p.audio_queue_ptr.load(Ordering::Acquire);
            // Rate applies whenever a queue exists (also before first start / while stopped for a seek).
            if !aq.is_null() && rate_dirty {
                unsafe { apply_rate(p, aq) };
            }
            if !aq.is_null() && p.audio_queue_started.load(Ordering::Acquire) {
                match op {
                    AqOp::Pause => {
                        if p.get_state() == DKPlayerState::Paused {
                            unsafe { dk_plat_audio_pause(aq) };
                        }
                    }
                    AqOp::Resume => {
                        if p.get_state() == DKPlayerState::Playing && !p.is_seeking() {
                            let _ = unsafe { dk_plat_audio_start_only(aq) };
                        }
                    }
                    AqOp::None => {}
                }
            }
        }

        let mut inner = handle.mtx.lock().unwrap_or_else(|e| e.into_inner());
        inner.busy = false;
        handle.cv.notify_all();
    }
}

pub(crate) fn enqueue_pause(player: &DKPlayer) {
    let handle = get_or_spawn(player);
    let mut inner = handle.mtx.lock().unwrap_or_else(|e| e.into_inner());
    if !inner.shutdown {
        inner.pending_op = AqOp::Pause;
        handle.cv.notify_one();
    }
}

pub(crate) fn enqueue_resume(player: &DKPlayer) {
    let handle = get_or_spawn(player);
    let mut inner = handle.mtx.lock().unwrap_or_else(|e| e.into_inner());
    if !inner.shutdown {
        inner.pending_op = AqOp::Resume;
        handle.cv.notify_one();
    }
}

pub(crate) fn enqueue_rate(player: &DKPlayer) {
    let handle = get_or_spawn(player);
    let mut inner = handle.mtx.lock().unwrap_or_else(|e| e.into_inner());
    if !inner.shutdown {
        inner.rate_dirty = true;
        handle.cv.notify_one();
    }
}

pub(crate) fn log_aq_status(what: &str, status: i32) {
    if status != 0 {
        emit_log(2, &format!("DKEngine Error: AudioQueue {what} returned OSStatus {status}"));
    }
}

/// Logs the result of time-pitch-preserving rate setup specifically. Unlike other AudioQueue
/// calls routed through `log_aq_status`, `-1` here is not a surprise failure -- it is the PAL's
/// documented "not supported" sentinel (`dk_plat_audio_create`'s `out_pitch_status`; the Windows
/// PAL always returns -1 today because it has no time-pitch implementation yet, see ADR-008).
/// Log that expected case at info level instead of Error so every single Windows playback start
/// does not print what looks like a crash-worthy audio failure.
pub(crate) fn log_pitch_status(status: i32) {
    if status == -1 {
        emit_log(1, "DKEngine: AudioQueue time-pitch setup not supported on this platform -- falling back to non-pitch-preserving rate change");
    } else if status != 0 {
        emit_log(2, &format!("DKEngine Error: AudioQueue time-pitch setup returned OSStatus {status}"));
    }
}

/// Re-applies `rate_bits` right before Prime/Start so seek/rebuffer/track switch never lose the rate.
pub(crate) unsafe fn reapply_rate(player: &DKPlayer, aq: *mut c_void) {
    log_aq_status("PlayRate (start)", dk_plat_audio_set_rate(aq, player.rate()));
}

/// Runs on donby-aq-ctrl only: serialized with pause/resume and with `stop_dispose_audio_queue`
/// (which swaps the queue pointer out and joins this thread before disposing).
unsafe fn apply_rate(p: &DKPlayer, aq: *mut c_void) {
    let started = p.audio_queue_started.load(Ordering::Acquire);
    let cur = if started { Some(p.get_audio_clock()) } else { None };
    log_aq_status("PlayRate", dk_plat_audio_set_rate(aq, p.rate()));
    let Some(cur) = cur else { return };
    // Rebase the HW clock at the switch point. Keep `calibrated` set on a fresh sample-time read;
    // clearing it would recalibrate at a later sample and step the clock backwards.
    let mut hw = 0i64;
    if p.clock.audio_clock_calibrated.load(Ordering::Acquire) && dk_plat_audio_get_sample_time(aq, &mut hw) {
        p.clock.audio_clock_base_sample_time.store(hw, Ordering::Release);
        p.clock.audio_underrun_samples.store(0, Ordering::Release);
        store_f64(&p.clock.audio_clock_base_pts_bits, cur);
    } else {
        store_f64(&p.clock.audio_clock_base_pts_bits, cur);
        p.clock.audio_underrun_samples.store(0, Ordering::Release);
        p.clock.audio_clock_calibrated.store(false, Ordering::Release);
    }
    store_f64(&p.clock.fallback_audio_clock_bits, cur);
    p.clock.fallback_clock_ns.store(steady_now_ns(), Ordering::Relaxed);
}

pub(crate) fn barrier(player: &DKPlayer) {
    let Some(handle) = find_handle(player) else { return };
    let mut inner = handle.mtx.lock().unwrap_or_else(|e| e.into_inner());
    inner.pending_op = AqOp::None;
    while inner.busy {
        inner = handle.cv.wait(inner).unwrap_or_else(|e| e.into_inner());
    }
}

pub(crate) fn shutdown(player: &DKPlayer) {
    let key = player as *const DKPlayer as usize;
    let handle = {
        let mut reg = registry().lock().unwrap_or_else(|e| e.into_inner());
        reg.iter()
            .position(|(k, _)| *k == key)
            .map(|idx| reg.swap_remove(idx).1)
    };
    let Some(handle) = handle else { return };
    {
        let mut inner = handle.mtx.lock().unwrap_or_else(|e| e.into_inner());
        inner.pending_op = AqOp::None;
        inner.shutdown = true;
        handle.cv.notify_all();
        while inner.busy {
            inner = handle.cv.wait(inner).unwrap_or_else(|e| e.into_inner());
        }
    }
    if let Ok(mut th) = handle.thread.lock() {
        if let Some(j) = th.take() {
            let _ = j.join();
        }
    };
}
