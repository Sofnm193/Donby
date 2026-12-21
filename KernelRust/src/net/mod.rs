pub mod avio_bridge;
pub mod disk_reconcile;
pub mod disk_store;
pub mod slab;

use std::sync::atomic::{AtomicI64, AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};

pub const CHUNK_SIZE_DEFAULT: usize = 524_288;

// SEEK_DATA/SEEK_HOLE sparse-file queries and physical-RAM detection now live in
// `crate::platform` (see ADR-008); re-exported here with their original names so
// existing call sites (`disk_store.rs`, `disk_reconcile.rs`) are unaffected.
pub use crate::platform::{enumerate_allocated_extents, is_byte_range_allocated};

/// Returns the L1 GlobalSlabPool byte budget tiered by physical system RAM:
/// - `< 16 GiB` -> `96 MiB`
/// - `16 ..< 32 GiB` -> `160 MiB`
/// - `32 ..< 64 GiB` -> `256 MiB`
/// - `>= 64 GiB` -> `384 MiB`
pub fn tier_slab_budget_for_physical_ram(mem_bytes: u64) -> usize {
    const GIB: u64 = 1024 * 1024 * 1024;
    const MIB: usize = 1024 * 1024;
    if mem_bytes >= 64 * GIB {
        384 * MIB
    } else if mem_bytes >= 32 * GIB {
        256 * MIB
    } else if mem_bytes >= 16 * GIB {
        160 * MIB
    } else {
        96 * MIB
    }
}

pub fn detect_system_slab_budget_bytes() -> usize {
    match crate::platform::physical_memory_bytes() {
        Some(mem_bytes) => tier_slab_budget_for_physical_ram(mem_bytes),
        None => 128 * 1024 * 1024,
    }
}

pub fn is_range_covered(offset: u64, length: u64, extents: &[(u64, u64)]) -> bool {
    if length == 0 || extents.is_empty() {
        return false;
    }
    let Some(end_offset) = offset.checked_add(length) else {
        return false;
    };
    let idx = extents.partition_point(|&(start, _)| start <= offset);
    if idx == 0 {
        return false;
    }
    let (start, end) = extents[idx - 1];
    start <= offset && end >= end_offset
}

// MARK: - Playback Companion Pacer (Dynamic Bandwidth Yielding)

#[derive(Default)]
struct CompanionState {
    active_playback_count: i32,
    lead_cached_chunks: i32,
    in_open_probe: bool,
    last_seek_uptime_ms: u64,
    last_rescue_uptime_ms: u64,
    wire_speed_bps: i64,
    stream_bitrate_bps: i64,
    last_update_ms: u64,
}

static COMPANION_STATE: OnceLock<Mutex<CompanionState>> = OnceLock::new();
static NEXT_STORE_ID: AtomicU64 = AtomicU64::new(1);
static COMPANION_OVERRIDE_BPS: AtomicI64 = AtomicI64::new(-2);

const DEFAULT_UNPINNED_DISK_BUDGET_BYTES: i64 = 2 * 1024 * 1024 * 1024;
const MIN_UNPINNED_DISK_BUDGET_BYTES: i64 = 128 * 1024 * 1024;
static UNPINNED_DISK_BUDGET_BYTES: AtomicI64 = AtomicI64::new(DEFAULT_UNPINNED_DISK_BUDGET_BYTES);

pub fn set_unpinned_disk_budget_bytes(max_bytes: i64) {
    if max_bytes <= 0 {
        return;
    }
    let clamped = max_bytes.max(MIN_UNPINNED_DISK_BUDGET_BYTES);
    UNPINNED_DISK_BUDGET_BYTES.store(clamped, Ordering::Release);
}

pub fn unpinned_disk_budget_bytes() -> i64 {
    UNPINNED_DISK_BUDGET_BYTES.load(Ordering::Acquire)
}

#[cfg(test)]
pub(crate) fn set_unpinned_disk_budget_bytes_for_test(max_bytes: i64) -> i64 {
    UNPINNED_DISK_BUDGET_BYTES.swap(max_bytes.max(1), Ordering::AcqRel)
}

pub(crate) fn next_store_id() -> u64 {
    NEXT_STORE_ID.fetch_add(1, Ordering::Relaxed)
}

fn companion_state() -> &'static Mutex<CompanionState> {
    COMPANION_STATE.get_or_init(|| Mutex::new(CompanionState::default()))
}

fn monotonic_ms() -> u64 {
    static START: OnceLock<std::time::Instant> = OnceLock::new();
    let base = START.get_or_init(std::time::Instant::now);
    (base.elapsed().as_millis() as u64).saturating_add(1)
}

pub fn update_playback_companion_state(
    active_count_delta: i32,
    lead_cached_chunks: i32,
    in_open_probe: bool,
    recent_seek: bool,
    recent_rescue: bool,
    wire_speed_bps: i64,
    stream_bitrate_bps: i64,
) {
    let now = monotonic_ms();
    if let Ok(mut st) = companion_state().lock() {
        st.active_playback_count = (st.active_playback_count + active_count_delta).max(0);
        if st.active_playback_count == 0 {
            st.lead_cached_chunks = 0;
            st.in_open_probe = false;
            st.last_seek_uptime_ms = 0;
            st.last_rescue_uptime_ms = 0;
        } else if active_count_delta >= 0 {
            st.lead_cached_chunks = lead_cached_chunks.max(0);
            st.in_open_probe = in_open_probe;
            if recent_seek {
                st.last_seek_uptime_ms = now;
            }
            if recent_rescue {
                st.last_rescue_uptime_ms = now;
            }
            if wire_speed_bps > 0 {
                st.wire_speed_bps = wire_speed_bps;
            }
            if stream_bitrate_bps > 0 {
                st.stream_bitrate_bps = stream_bitrate_bps;
            }
            st.last_update_ms = now;
        }
    }
}

/// Returns:
/// - `-1`: unlimited (no active remote playback)
/// - `0`: pause download (playback opening, recent seek `< 3s`, recent rescue `< 10s`, or `< 32 MiB` cushion)
/// - `> 0`: allowed companion download bytes/sec when playback cushion `>= 32 MiB`
pub fn current_companion_rate_limit_bps() -> i64 {
    let ov = COMPANION_OVERRIDE_BPS.load(Ordering::Acquire);
    if ov >= -1 {
        return ov;
    }
    let now = monotonic_ms();
    let Ok(st) = companion_state().lock() else {
        return 0;
    };
    if st.active_playback_count <= 0 {
        return -1;
    }
    if st.in_open_probe || st.lead_cached_chunks < 64 {
        return 0;
    }
    if st.last_seek_uptime_ms > 0 && now.saturating_sub(st.last_seek_uptime_ms) < 3_000 {
        return 0;
    }
    if st.last_rescue_uptime_ms > 0 && now.saturating_sub(st.last_rescue_uptime_ms) < 10_000 {
        return 0;
    }
    let bitrate = st.stream_bitrate_bps.max(12_000_000);
    let required_bps = (bitrate / 8) * 16 / 10;
    let headroom = if st.wire_speed_bps > 0 {
        (st.wire_speed_bps - required_bps).max(1_048_576)
    } else {
        2_097_152
    };
    headroom.min(16 * 1024 * 1024)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ram_tier_sizing_matches_policy() {
        const GIB: u64 = 1024 * 1024 * 1024;
        const MIB: usize = 1024 * 1024;
        assert_eq!(tier_slab_budget_for_physical_ram(8 * GIB), 96 * MIB);
        assert_eq!(tier_slab_budget_for_physical_ram(16 * GIB), 160 * MIB);
        assert_eq!(tier_slab_budget_for_physical_ram(32 * GIB), 256 * MIB);
        assert_eq!(tier_slab_budget_for_physical_ram(64 * GIB), 384 * MIB);
        assert_eq!(tier_slab_budget_for_physical_ram(128 * GIB), 384 * MIB);
    }

    #[test]
    fn companion_pacer_yields_on_shallow_buffer_and_allows_on_deep_cushion() {
        if let Ok(mut st) = companion_state().lock() {
            *st = CompanionState::default();
        }
        assert_eq!(current_companion_rate_limit_bps(), -1);

        // Shallow buffer (< 64 chunks = 32 MiB) -> pause (0)
        update_playback_companion_state(1, 20, false, false, false, 12_000_000, 40_000_000);
        assert_eq!(current_companion_rate_limit_bps(), 0);

        // Deep cushion (>= 64 chunks) without recent seek/rescue -> positive pace
        update_playback_companion_state(0, 72, false, false, false, 16_000_000, 40_000_000);
        assert!(current_companion_rate_limit_bps() >= 1_048_576);

        // Recent seek -> immediate yield (0)
        update_playback_companion_state(0, 72, false, true, false, 16_000_000, 40_000_000);
        assert_eq!(current_companion_rate_limit_bps(), 0);

        // Release playback -> unlimited (-1)
        update_playback_companion_state(-1, 0, false, false, false, 0, 0);
        assert_eq!(current_companion_rate_limit_bps(), -1);
    }

    #[test]
    fn unpinned_disk_budget_caps_streaming_writes_but_allows_anchors_and_pinned() {
        let chunk_sz = 65_536usize;
        let prev_budget = set_unpinned_disk_budget_bytes_for_test((chunk_sz * 5) as i64);

        let root_unpinned = std::env::temp_dir().join(format!("donby_cap_unpinned_{}", next_store_id()));
        let _ = std::fs::remove_dir_all(&root_unpinned);
        let store = disk_store::DKChunkStore::open(&root_unpinned, (chunk_sz * 12) as i64, chunk_sz, true, false, &[]);
        let payload = vec![0x5Au8; chunk_sz];

        // Fill 0..=4 (5 chunks = exact budget) -> all persist to disk bitmap
        for i in 0..=4 {
            store.write_slice(i, &payload, true);
        }
        store.drain_pending_disk();
        for i in 0..=4 {
            assert!(store.completed_indices().contains(&i), "chunk {i} should persist within budget");
        }

        // Chunk 5 exceeds budget -> stays readable in L1 slab, must NOT persist to disk bitmap
        store.write_slice(5, &payload, true);
        store.drain_pending_disk();
        assert!(store.has_chunk(5), "capped chunk must still be readable from L1 slab");
        assert!(!store.completed_indices().contains(&5), "capped chunk must not persist to disk");

        // EOF anchor chunk 11 (last 2 chunks) is exempt so Cues/moov stay persisted
        store.write_slice(11, &payload, true);
        store.drain_pending_disk();
        assert!(store.completed_indices().contains(&11), "EOF anchor chunk should remain persisted");

        // Pinned offline download store bypasses unpinned disk budget
        let root_pinned = std::env::temp_dir().join(format!("donby_cap_pinned_{}", next_store_id()));
        let _ = std::fs::remove_dir_all(&root_pinned);
        let pinned_store = disk_store::DKChunkStore::open(&root_pinned, (chunk_sz * 12) as i64, chunk_sz, true, true, &[]);
        for i in 0..=6 {
            pinned_store.write_slice(i, &payload, false);
        }
        pinned_store.drain_pending_disk();
        assert!(pinned_store.completed_indices().contains(&6), "pinned download must bypass unpinned cap");

        set_unpinned_disk_budget_bytes_for_test(prev_budget);
        let _ = std::fs::remove_dir_all(&root_unpinned);
        let _ = std::fs::remove_dir_all(&root_pinned);
    }
}
