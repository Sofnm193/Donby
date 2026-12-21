use crate::abi::NativeImageRef;
use crate::ffi::{
    dk_shim_thumbnailer_close, dk_shim_thumbnailer_extract, dk_shim_thumbnailer_has_index,
    dk_shim_thumbnailer_load_index, dk_shim_thumbnailer_open_custom_io,
    dk_shim_thumbnailer_open_path,
};
use crate::net::disk_store::DKChunkStore;
use crate::normalize_path_or_url;
use std::ffi::{c_char, c_void, CStr, CString};
use std::ptr;
use std::sync::Arc;

const AVSEEK_SIZE_NORM: i32 = 65536;
const SEEK_SET_C: i32 = 0;
const SEEK_CUR_C: i32 = 1;
const SEEK_END_C: i32 = 2;

pub type DKThumbnailFetchChunkFn = unsafe extern "C" fn(*mut c_void, i32) -> bool;

struct StoreReadCtx {
    store: Arc<DKChunkStore>,
    cursor: i64,
    had_miss: bool,
    had_tail_at_open: bool,
    had_prev_tail_at_open: bool,
    had_chunk1_at_open: bool,
    fetch_opaque: *mut c_void,
    fetch_cb: Option<DKThumbnailFetchChunkFn>,
    fetch_budget_left: i32,
}

impl StoreReadCtx {
    fn new(store: Arc<DKChunkStore>) -> Self {
        store.retain_reader();
        let mut ctx = Self {
            store,
            cursor: 0,
            had_miss: false,
            had_tail_at_open: false,
            had_prev_tail_at_open: false,
            had_chunk1_at_open: false,
            fetch_opaque: ptr::null_mut(),
            fetch_cb: None,
            fetch_budget_left: 0,
        };
        ctx.snapshot_open_anchors();
        ctx
    }

    fn last_chunk_index(&self) -> Option<i32> {
        let total_size = self.store.total_size();
        let chunk_size = self.store.chunk_size() as i64;
        if total_size <= 0 || chunk_size <= 0 {
            return None;
        }
        Some(((total_size - 1) / chunk_size) as i32)
    }

    fn snapshot_open_anchors(&mut self) {
        if let Some(last) = self.last_chunk_index() {
            self.had_tail_at_open = self.store.has_chunk(last);
            self.had_prev_tail_at_open = last >= 1 && self.store.has_chunk(last - 1);
            self.had_chunk1_at_open = last >= 1 && self.store.has_chunk(1);
        } else {
            self.had_tail_at_open = false;
            self.had_prev_tail_at_open = false;
            self.had_chunk1_at_open = false;
        }
    }

    fn has_new_index_anchors(&self) -> bool {
        let Some(last) = self.last_chunk_index() else {
            return false;
        };
        if !self.had_tail_at_open && self.store.has_chunk(last) {
            return true;
        }
        if last >= 1 && !self.had_prev_tail_at_open && self.store.has_chunk(last - 1) {
            return true;
        }
        if last >= 1 && !self.had_chunk1_at_open && self.store.has_chunk(1) {
            return true;
        }
        false
    }

    fn try_fetch_chunk(&mut self, chunk_idx: i32) -> bool {
        let Some(cb) = self.fetch_cb else {
            return false;
        };
        if self.fetch_budget_left <= 0 || chunk_idx < 0 {
            return false;
        }
        self.fetch_budget_left -= 1;
        let ok = unsafe { cb(self.fetch_opaque, chunk_idx) };
        if !ok {
            // Stop issuing further network fetches during this extract after a cancellation or failure.
            self.fetch_budget_left = 0;
        }
        ok
    }

    fn read_into(&mut self, dst: &mut [u8]) -> i32 {
        if dst.is_empty() {
            return 0;
        }
        let total_size = self.store.total_size();
        if total_size <= 0 || self.cursor < 0 || self.cursor >= total_size {
            return -1;
        }
        let chunk_size = self.store.chunk_size() as i64;
        if chunk_size <= 0 {
            return -1;
        }

        let max_avail = (total_size - self.cursor).min(dst.len() as i64) as usize;
        let mut total_read = 0usize;

        while total_read < max_avail {
            let pos = self.cursor + total_read as i64;
            let chunk_idx = (pos / chunk_size) as i32;
            let offset_in_chunk = (pos % chunk_size) as usize;
            let chunk_rem = (chunk_size as usize).saturating_sub(offset_in_chunk);
            let want = (max_avail - total_read).min(chunk_rem);

            let mut n = self.store.read_bytes(
                chunk_idx,
                offset_in_chunk,
                &mut dst[total_read..total_read + want],
            );
            if n <= 0 && self.try_fetch_chunk(chunk_idx) {
                n = self.store.read_bytes(
                    chunk_idx,
                    offset_in_chunk,
                    &mut dst[total_read..total_read + want],
                );
            }
            if n <= 0 {
                self.had_miss = true;
                break;
            }
            total_read += n as usize;
            if (n as usize) < want {
                break;
            }
        }

        if total_read == 0 {
            return -1;
        }
        self.cursor += total_read as i64;
        total_read as i32
    }

    fn seek_to(&mut self, offset: i64, whence: i32) -> i64 {
        let total_size = self.store.total_size();
        if whence == AVSEEK_SIZE_NORM {
            return if total_size > 0 { total_size } else { -1 };
        }
        let target = match whence {
            SEEK_SET_C => offset,
            SEEK_CUR_C => self.cursor.saturating_add(offset),
            SEEK_END_C => {
                if total_size <= 0 {
                    return -1;
                }
                total_size.saturating_add(offset)
            }
            _ => return -1,
        };
        if target < 0 {
            return -1;
        }
        let clamped = if total_size > 0 {
            target.min(total_size)
        } else {
            target
        };
        self.cursor = clamped;
        clamped
    }
}

impl Drop for StoreReadCtx {
    fn drop(&mut self) {
        self.store.release_reader();
    }
}

unsafe extern "C" fn store_avio_read(
    opaque: *mut c_void,
    buf: *mut u8,
    buf_size: i32,
) -> i32 {
    if opaque.is_null() || buf.is_null() || buf_size <= 0 {
        return -1;
    }
    let ctx = &mut *(opaque as *mut StoreReadCtx);
    let slice = std::slice::from_raw_parts_mut(buf, buf_size as usize);
    ctx.read_into(slice)
}

unsafe extern "C" fn store_avio_seek(
    opaque: *mut c_void,
    offset: i64,
    whence: i32,
) -> i64 {
    if opaque.is_null() {
        return -1;
    }
    let ctx = &mut *(opaque as *mut StoreReadCtx);
    ctx.seek_to(offset, whence)
}

pub struct DKThumbnailer {
    shim: *mut c_void,
    store_io: *mut StoreReadCtx,
    has_index: bool,
    cues_poisoned: bool,
    open_fetch_no_index_attempts: u8,
}

unsafe fn maybe_ensure_store_thumbnailer_index(
    th: &mut DKThumbnailer,
    fetch_opaque: *mut c_void,
    fetch_cb: Option<DKThumbnailFetchChunkFn>,
    max_index_fetch_chunks: i32,
) -> bool {
    if th.has_index || th.store_io.is_null() || th.shim.is_null() {
        return th.has_index;
    }

    let io = &mut *th.store_io;
    let has_new_anchors = io.has_new_index_anchors();
    let allow_fetch = fetch_cb.is_some()
        && max_index_fetch_chunks > 0
        && th.open_fetch_no_index_attempts < 2;
    if !has_new_anchors && !allow_fetch {
        return false;
    }

    if allow_fetch {
        let need_reopen = th.cues_poisoned || has_new_anchors;
        if need_reopen {
            io.cursor = 0;
            io.had_miss = false;
            io.fetch_opaque = fetch_opaque;
            io.fetch_cb = fetch_cb;
            io.fetch_budget_left = max_index_fetch_chunks.max(2);
            let new_shim = dk_shim_thumbnailer_open_custom_io(
                th.store_io as *mut c_void,
                store_avio_read,
                store_avio_seek,
            );
            io.fetch_opaque = ptr::null_mut();
            io.fetch_cb = None;
            io.fetch_budget_left = 0;
            if !new_shim.is_null() {
                let old_shim = th.shim;
                th.shim = new_shim;
                th.has_index = dk_shim_thumbnailer_has_index(new_shim);
                th.cues_poisoned = false;
                io.snapshot_open_anchors();
                if !old_shim.is_null() {
                    dk_shim_thumbnailer_close(old_shim);
                }
            }
            if th.has_index {
                return true;
            }
        }

        // Trigger deferred container index parsing (e.g. Matroska Cues at EOF) with network fetch enabled.
        io.had_miss = false;
        io.fetch_opaque = fetch_opaque;
        io.fetch_cb = fetch_cb;
        io.fetch_budget_left = max_index_fetch_chunks.max(2);
        let loaded = dk_shim_thumbnailer_load_index(th.shim);
        let had_miss = io.had_miss;
        io.fetch_opaque = ptr::null_mut();
        io.fetch_cb = None;
        io.fetch_budget_left = 0;

        th.has_index = loaded || dk_shim_thumbnailer_has_index(th.shim);
        io.snapshot_open_anchors();
        if th.has_index {
            th.cues_poisoned = false;
        } else if had_miss {
            // Cancelled or transient network miss may have cleared Matroska cues_parsing_deferred.
            th.cues_poisoned = true;
        } else {
            th.open_fetch_no_index_attempts = th.open_fetch_no_index_attempts.saturating_add(1);
        }
        return th.has_index;
    }

    // Cache-only anchor refresh when tail chunks arrived from active playback.
    io.cursor = 0;
    io.had_miss = false;
    io.fetch_opaque = ptr::null_mut();
    io.fetch_cb = None;
    io.fetch_budget_left = 0;

    let new_shim = dk_shim_thumbnailer_open_custom_io(
        th.store_io as *mut c_void,
        store_avio_read,
        store_avio_seek,
    );
    if !new_shim.is_null() {
        let old_shim = th.shim;
        th.shim = new_shim;
        th.cues_poisoned = false;
        if !old_shim.is_null() {
            dk_shim_thumbnailer_close(old_shim);
        }
        io.had_miss = false;
        let loaded = dk_shim_thumbnailer_load_index(th.shim);
        th.has_index = loaded || dk_shim_thumbnailer_has_index(th.shim);
        if !th.has_index && io.had_miss {
            th.cues_poisoned = true;
        }
        io.snapshot_open_anchors();
    }
    th.has_index
}

#[no_mangle]
pub unsafe extern "C" fn dk_thumbnailer_create_from_path(
    file_path_or_url: *const c_char,
) -> *mut DKThumbnailer {
    if file_path_or_url.is_null() {
        return ptr::null_mut();
    }
    let Ok(raw) = CStr::from_ptr(file_path_or_url).to_str() else {
        return ptr::null_mut();
    };
    let path = normalize_path_or_url(raw);
    let Ok(cpath) = CString::new(path) else {
        return ptr::null_mut();
    };
    let shim = dk_shim_thumbnailer_open_path(cpath.as_ptr());
    if shim.is_null() {
        return ptr::null_mut();
    }
    Box::into_raw(Box::new(DKThumbnailer {
        shim,
        store_io: ptr::null_mut(),
        has_index: true,
        cues_poisoned: false,
        open_fetch_no_index_attempts: 0,
    }))
}

#[no_mangle]
pub unsafe extern "C" fn dk_thumbnailer_create_from_store(
    store: *mut DKChunkStore,
) -> *mut DKThumbnailer {
    if store.is_null() {
        return ptr::null_mut();
    }
    Arc::increment_strong_count(store);
    let arc_store = Arc::from_raw(store);
    if arc_store.total_size() <= 0 || !arc_store.has_chunk(0) {
        return ptr::null_mut();
    }

    let io_ptr = Box::into_raw(Box::new(StoreReadCtx::new(arc_store)));
    let shim = dk_shim_thumbnailer_open_custom_io(
        io_ptr as *mut c_void,
        store_avio_read,
        store_avio_seek,
    );
    if shim.is_null() {
        drop(Box::from_raw(io_ptr));
        return ptr::null_mut();
    }
    let has_index = dk_shim_thumbnailer_has_index(shim);

    Box::into_raw(Box::new(DKThumbnailer {
        shim,
        store_io: io_ptr,
        has_index,
        cues_poisoned: false,
        open_fetch_no_index_attempts: 0,
    }))
}

#[no_mangle]
pub unsafe extern "C" fn dk_thumbnailer_has_index(thumb: *const DKThumbnailer) -> bool {
    if thumb.is_null() {
        return false;
    }
    (*thumb).has_index
}

#[no_mangle]
pub unsafe extern "C" fn dk_thumbnailer_ensure_index(
    thumb: *mut DKThumbnailer,
    fetch_opaque: *mut c_void,
    fetch_chunk_cb: Option<DKThumbnailFetchChunkFn>,
    max_fetch_chunks: i32,
) -> bool {
    if thumb.is_null() {
        return false;
    }
    let th = &mut *thumb;
    if th.has_index {
        return true;
    }
    maybe_ensure_store_thumbnailer_index(th, fetch_opaque, fetch_chunk_cb, max_fetch_chunks)
}

#[no_mangle]
pub unsafe extern "C" fn dk_thumbnailer_extract(
    thumb: *mut DKThumbnailer,
    target_sec: f64,
    max_width: i32,
    max_pts_delta_sec: f64,
) -> NativeImageRef {
    dk_thumbnailer_extract_with_fetch(
        thumb,
        target_sec,
        max_width,
        max_pts_delta_sec,
        ptr::null_mut(),
        None,
        0,
    )
}

#[no_mangle]
pub unsafe extern "C" fn dk_thumbnailer_extract_with_fetch(
    thumb: *mut DKThumbnailer,
    target_sec: f64,
    max_width: i32,
    max_pts_delta_sec: f64,
    fetch_opaque: *mut c_void,
    fetch_chunk_cb: Option<DKThumbnailFetchChunkFn>,
    max_fetch_chunks: i32,
) -> NativeImageRef {
    if thumb.is_null() {
        return ptr::null_mut();
    }
    let th = &mut *thumb;
    if th.shim.is_null() {
        return ptr::null_mut();
    }

    let fetch_budget = max_fetch_chunks.max(0);
    if fetch_chunk_cb.is_some() && fetch_budget > 0 {
        let _ = maybe_ensure_store_thumbnailer_index(
            th,
            fetch_opaque,
            fetch_chunk_cb,
            fetch_budget.max(4),
        );
    } else if !th.has_index {
        let _ = maybe_ensure_store_thumbnailer_index(th, ptr::null_mut(), None, 0);
    }

    let miss_ptr = if !th.store_io.is_null() {
        let io = &mut *th.store_io;
        io.had_miss = false;
        io.fetch_opaque = fetch_opaque;
        io.fetch_cb = if fetch_budget > 0 { fetch_chunk_cb } else { None };
        io.fetch_budget_left = fetch_budget;
        &io.had_miss as *const bool
    } else {
        ptr::null()
    };

    let result = dk_shim_thumbnailer_extract(
        th.shim,
        target_sec,
        max_width,
        max_pts_delta_sec,
        miss_ptr,
    );

    if !th.store_io.is_null() {
        let io = &mut *th.store_io;
        let had_miss = io.had_miss;
        io.fetch_opaque = ptr::null_mut();
        io.fetch_cb = None;
        io.fetch_budget_left = 0;
        th.has_index = dk_shim_thumbnailer_has_index(th.shim);
        if !th.has_index && had_miss {
            th.cues_poisoned = true;
        }
    }

    result
}

#[no_mangle]
pub unsafe extern "C" fn dk_thumbnailer_destroy(thumb: *mut DKThumbnailer) {
    if thumb.is_null() {
        return;
    }
    let th = Box::from_raw(thumb);
    if !th.shim.is_null() {
        dk_shim_thumbnailer_close(th.shim);
    }
    if !th.store_io.is_null() {
        drop(Box::from_raw(th.store_io));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn store_read_ctx_reads_cached_and_marks_miss_on_hole() {
        let nonce = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("donby_thumb_ctx_test_{}", nonce));
        let chunk_size = 65_536usize;
        let total_size = (chunk_size * 3) as i64;
        let store = DKChunkStore::open(&dir, total_size, chunk_size, false, false, &[]);

        let chunk0 = vec![0xABu8; chunk_size];
        store.write_slice(0, &chunk0, true);

        let mut ctx = StoreReadCtx::new(Arc::clone(&store));
        assert_eq!(store.active_readers(), 1);
        assert_eq!(ctx.seek_to(0, AVSEEK_SIZE_NORM), total_size);

        let mut buf = [0u8; 16];
        let n = ctx.read_into(&mut buf);
        assert_eq!(n, 16);
        assert!(buf.iter().all(|&b| b == 0xAB));
        assert!(!ctx.had_miss);

        // Seek into uncached chunk 1 -> must fail immediately and set had_miss
        assert_eq!(ctx.seek_to(chunk_size as i64, SEEK_SET_C), chunk_size as i64);
        let n2 = ctx.read_into(&mut buf);
        assert_eq!(n2, -1);
        assert!(ctx.had_miss);

        drop(ctx);
        assert_eq!(store.active_readers(), 0);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn store_read_ctx_on_demand_fetch_and_anchor_detection() {
        struct MockFetcher {
            store: Arc<DKChunkStore>,
            chunk_size: usize,
            calls: Vec<i32>,
        }
        unsafe extern "C" fn mock_fetch(opaque: *mut c_void, chunk_idx: i32) -> bool {
            let f = &mut *(opaque as *mut MockFetcher);
            f.calls.push(chunk_idx);
            let data = vec![(chunk_idx as u8).wrapping_add(0x40); f.chunk_size];
            f.store.write_slice(chunk_idx, &data, true);
            true
        }

        let nonce = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("donby_thumb_fetch_test_{}", nonce));
        let chunk_size = 65_536usize;
        let total_size = (chunk_size * 4) as i64;
        let store = DKChunkStore::open(&dir, total_size, chunk_size, false, false, &[]);
        store.write_slice(0, &vec![0x11u8; chunk_size], true);

        let mut ctx = StoreReadCtx::new(Arc::clone(&store));
        assert!(!ctx.has_new_index_anchors());

        // Writing tail chunk #3 must trigger anchor detection for index reopen
        store.write_slice(3, &vec![0x33u8; chunk_size], true);
        assert!(ctx.has_new_index_anchors());
        ctx.snapshot_open_anchors();
        assert!(!ctx.has_new_index_anchors());

        // On-demand fetch for uncached chunk #2 with budget 1
        let mut fetcher = MockFetcher {
            store: Arc::clone(&store),
            chunk_size,
            calls: Vec::new(),
        };
        ctx.fetch_opaque = (&mut fetcher as *mut MockFetcher) as *mut c_void;
        ctx.fetch_cb = Some(mock_fetch);
        ctx.fetch_budget_left = 1;

        assert_eq!(ctx.seek_to((chunk_size * 2) as i64, SEEK_SET_C), (chunk_size * 2) as i64);
        let mut buf = [0u8; 8];
        let n = ctx.read_into(&mut buf);
        assert_eq!(n, 8);
        assert!(buf.iter().all(|&b| b == 0x42));
        assert!(!ctx.had_miss);
        assert_eq!(fetcher.calls, vec![2]);
        assert_eq!(ctx.fetch_budget_left, 0);

        // Budget exhausted: reading uncached chunk #1 must fail without calling fetcher again
        assert_eq!(ctx.seek_to(chunk_size as i64, SEEK_SET_C), chunk_size as i64);
        let n_miss = ctx.read_into(&mut buf);
        assert_eq!(n_miss, -1);
        assert!(ctx.had_miss);
        assert_eq!(fetcher.calls, vec![2]);

        ctx.fetch_opaque = ptr::null_mut();
        ctx.fetch_cb = None;
        drop(ctx);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
