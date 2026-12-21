//! Windows platform backend. Most of this module is still scaffolding -- not yet wired
//! into any build target -- per ADR-008 P0, added so the public PAL interface exists on
//! both platforms before the remaining Windows-specific kernel backend (D3D11VA/WASAPI)
//! work begins. See `docs/agent/decisions/008-windows-port-ui-layer-and-platform-abstraction.md`
//! section 3 (`crate::platform` interface) for the full PAL contract.
//!
//! `is_byte_range_allocated`/`enumerate_allocated_extents` below are a real implementation
//! (via `FSCTL_QUERY_ALLOCATED_RANGES`), not scaffolding -- see their doc comments.

use std::ffi::c_void;
use std::fs::File;
use std::io::{self, ErrorKind};
use std::os::windows::fs::FileExt;
use std::os::windows::io::AsRawHandle;
use std::ptr;

/// Returns physical system RAM in bytes via `GlobalMemoryStatusEx`, or `None` on failure.
pub fn physical_memory_bytes() -> Option<u64> {
    #[repr(C)]
    struct MemoryStatusEx {
        dw_length: u32,
        dw_memory_load: u32,
        ull_total_phys: u64,
        ull_avail_phys: u64,
        ull_total_page_file: u64,
        ull_avail_page_file: u64,
        ull_total_virtual: u64,
        ull_avail_virtual: u64,
        ull_avail_extended_virtual: u64,
    }
    extern "system" {
        fn GlobalMemoryStatusEx(buf: *mut MemoryStatusEx) -> i32;
    }
    let mut status = MemoryStatusEx {
        dw_length: std::mem::size_of::<MemoryStatusEx>() as u32,
        dw_memory_load: 0,
        ull_total_phys: 0,
        ull_avail_phys: 0,
        ull_total_page_file: 0,
        ull_avail_page_file: 0,
        ull_total_virtual: 0,
        ull_avail_virtual: 0,
        ull_avail_extended_virtual: 0,
    };
    let ok = unsafe { GlobalMemoryStatusEx(&mut status as *mut MemoryStatusEx) != 0 };
    if ok && status.ull_total_phys > 0 {
        Some(status.ull_total_phys)
    } else {
        None
    }
}

/// Returns `true` for a drive-letter path (`C:\...`), a UNC path (`\\server\share`), or a
/// long-path-prefixed path (`\\?\...`).
pub fn is_local_path(s: &str) -> bool {
    let bytes = s.as_bytes();
    if s.starts_with(r"\\?\") || s.starts_with(r"\\") {
        return true;
    }
    bytes.len() >= 3 && bytes[1] == b':' && (bytes[2] == b'\\' || bytes[2] == b'/')
}

/// Windows uses schannel for TLS, which reads the system certificate store directly --
/// no on-disk CA bundle candidates to probe.
pub fn ca_bundle_candidates() -> &'static [&'static str] {
    &[]
}

/// Sets a process environment variable via `SetEnvironmentVariableW`. Returns `true` on success.
pub fn set_process_env(key: &str, val: &str) -> bool {
    extern "system" {
        fn SetEnvironmentVariableW(name: *const u16, value: *const u16) -> i32;
    }
    let to_wide = |s: &str| -> Vec<u16> { s.encode_utf16().chain(std::iter::once(0)).collect() };
    let w_key = to_wide(key);
    let w_val = to_wide(val);
    unsafe { SetEnvironmentVariableW(w_key.as_ptr(), w_val.as_ptr()) != 0 }
}

/// Default CJK display font (Windows: Microsoft YaHei).
pub fn default_cjk_font() -> &'static str {
    "Microsoft YaHei"
}

/// Reads exactly `buf.len()` bytes starting at `offset`, without moving the file's cursor,
/// via `std::os::windows::fs::FileExt::seek_read` (backed by `ReadFile` at an explicit
/// offset -- does not touch the file's internal position). `seek_read` only guarantees a
/// *partial* transfer per call (like a raw `read`), so this loops until `buf` is full,
/// mirroring the exact retry-on-`Interrupted`/short-read loop `std::os::unix::fs::FileExt`'s
/// `read_exact_at` already uses on the Apple side, and fails with `UnexpectedEof` if the
/// file ends before `buf` is full -- matching `read_exact_at`'s contract exactly.
pub fn read_exact_at(file: &File, mut buf: &mut [u8], mut offset: u64) -> io::Result<()> {
    while !buf.is_empty() {
        match file.seek_read(buf, offset) {
            Ok(0) => break,
            Ok(n) => {
                let tmp = buf;
                buf = &mut tmp[n..];
                offset += n as u64;
            }
            Err(ref e) if e.kind() == ErrorKind::Interrupted => {}
            Err(e) => return Err(e),
        }
    }
    if !buf.is_empty() {
        Err(io::Error::new(ErrorKind::UnexpectedEof, "failed to fill whole buffer"))
    } else {
        Ok(())
    }
}

/// Writes all of `buf` starting at `offset`, without moving the file's cursor, via
/// `std::os::windows::fs::FileExt::seek_write` (backed by `WriteFile` at an explicit
/// offset). Loops on a partial write exactly like `std::io::Write::write_all` loops over
/// `write`, matching `std::os::unix::fs::FileExt::write_all_at`'s contract.
pub fn write_all_at(file: &File, mut buf: &[u8], mut offset: u64) -> io::Result<()> {
    while !buf.is_empty() {
        match file.seek_write(buf, offset) {
            Ok(0) => {
                return Err(io::Error::new(ErrorKind::WriteZero, "failed to write whole buffer"));
            }
            Ok(n) => {
                buf = &buf[n..];
                offset += n as u64;
            }
            Err(ref e) if e.kind() == ErrorKind::Interrupted => {}
            Err(e) => return Err(e),
        }
    }
    Ok(())
}

const FSCTL_QUERY_ALLOCATED_RANGES: u32 = 0x000940CF;
const ERROR_MORE_DATA: u32 = 234;
const FSCTL_SET_SPARSE: u32 = 0x000900C4;

#[repr(C)]
#[derive(Clone, Copy)]
struct FileAllocatedRangeBuffer {
    file_offset: i64,
    length: i64,
}

extern "system" {
    fn DeviceIoControl(
        h_device: *mut c_void,
        dw_io_control_code: u32,
        lp_in_buffer: *mut c_void,
        n_in_buffer_size: u32,
        lp_out_buffer: *mut c_void,
        n_out_buffer_size: u32,
        lp_bytes_returned: *mut u32,
        lp_overlapped: *mut c_void,
    ) -> i32;
    fn GetLastError() -> u32;
}

/// Queries the allocated (non-hole) byte ranges within `[offset, offset + length)` of
/// `handle` via `FSCTL_QUERY_ALLOCATED_RANGES`, growing the output buffer and retrying on
/// `ERROR_MORE_DATA` until the whole result fits (capped at 65536 ranges -- far more than
/// any real media.bin fragmentation pattern, just a runaway-growth guard). Returns `None`
/// if the filesystem does not support the query at all (any other `DeviceIoControl`
/// failure -- e.g. FAT32/exFAT or a network share), so callers fall back to the same
/// degraded-but-safe path `unix.rs` takes when `SEEK_DATA`/`SEEK_HOLE` are unsupported.
/// The ranges Windows returns are already sorted ascending and non-overlapping.
fn query_allocated_ranges(handle: *mut c_void, offset: u64, length: u64) -> Option<Vec<(u64, u64)>> {
    if length == 0 {
        return Some(Vec::new());
    }
    let input = FileAllocatedRangeBuffer {
        file_offset: offset as i64,
        length: length as i64,
    };
    let mut capacity: usize = 16;
    loop {
        let mut out_buf = vec![FileAllocatedRangeBuffer { file_offset: 0, length: 0 }; capacity];
        let mut bytes_returned: u32 = 0;
        let ok = unsafe {
            DeviceIoControl(
                handle,
                FSCTL_QUERY_ALLOCATED_RANGES,
                &input as *const FileAllocatedRangeBuffer as *mut c_void,
                std::mem::size_of::<FileAllocatedRangeBuffer>() as u32,
                out_buf.as_mut_ptr() as *mut c_void,
                (capacity * std::mem::size_of::<FileAllocatedRangeBuffer>()) as u32,
                &mut bytes_returned,
                ptr::null_mut(),
            )
        };
        if ok != 0 {
            let entry_size = std::mem::size_of::<FileAllocatedRangeBuffer>();
            let count = (bytes_returned as usize) / entry_size;
            let ranges = out_buf[..count]
                .iter()
                .filter(|r| r.length > 0)
                .map(|r| (r.file_offset as u64, (r.file_offset as u64).saturating_add(r.length as u64)))
                .collect();
            return Some(ranges);
        }
        let err = unsafe { GetLastError() };
        if err == ERROR_MORE_DATA && capacity < (1 << 16) {
            capacity = capacity.saturating_mul(4);
            continue;
        }
        return None;
    }
}

/// Returns `true` if `ranges` (sorted ascending, non-overlapping -- the contract
/// `FSCTL_QUERY_ALLOCATED_RANGES` guarantees) fully cover `[start, end)` with no gap.
fn ranges_cover(ranges: &[(u64, u64)], start: u64, end: u64) -> bool {
    let mut cursor = start;
    for &(range_start, range_end) in ranges {
        if range_start > cursor {
            return false;
        }
        if range_end > cursor {
            cursor = range_end;
        }
        if cursor >= end {
            return true;
        }
    }
    cursor >= end
}

/// Checks whether `[offset, offset + length)` is backed by allocated disk blocks, via
/// `FSCTL_QUERY_ALLOCATED_RANGES`.
///
/// Mirrors `unix.rs`'s bounds contract exactly: a zero-length range, or a range that would
/// extend past `file_size`, returns `false` immediately -- computed with `saturating_add`
/// so a pathological `offset`/`length` combination can never panic (debug) or silently
/// wrap around (release) before reaching the syscall. Falls back to `false` ("assume not
/// allocated", the same degraded-but-safe path `unix.rs` takes for query-unsupported
/// filesystems) whenever the sparse-file query itself is unsupported.
pub fn is_byte_range_allocated(file: &File, file_size: u64, offset: u64, length: u64) -> bool {
    if length == 0 || offset.saturating_add(length) > file_size {
        return false;
    }
    let handle = file.as_raw_handle() as *mut c_void;
    let want_end = offset.saturating_add(length);
    match query_allocated_ranges(handle, offset, length) {
        Some(ranges) => ranges_cover(&ranges, offset, want_end),
        None => false,
    }
}

/// Enumerates all allocated (non-hole) `[start, end)` byte extents in `file`.
/// Returns `None` if the underlying filesystem does not support the sparse-file query.
pub fn enumerate_allocated_extents(file: &File, logical_size: u64) -> Option<Vec<(u64, u64)>> {
    if logical_size == 0 {
        return Some(Vec::new());
    }
    let handle = file.as_raw_handle() as *mut c_void;
    query_allocated_ranges(handle, 0, logical_size)
}

/// Marks `file` as NTFS-sparse via `FSCTL_SET_SPARSE`, so `FSCTL_QUERY_ALLOCATED_RANGES`
/// reports real hole/allocated-extent information for it instead of undefined behavior.
///
/// **Why this exists**: confirmed by a real `x86_64-pc-windows-msvc` CI run (not just a
/// hypothesis) -- `is_byte_range_allocated`/`enumerate_allocated_extents` returned `false`/
/// no ranges for an ordinary file written via `File::create` + `write_all`, even though the
/// bytes were really there, because the file was never marked sparse. ADR-008's
/// `SparseFile::open_or_create` design (section 3) says Windows "also calls
/// `FSCTL_SET_SPARSE`" for exactly this reason; this function is that call, usable
/// independently of the (not yet implemented) `SparseFile` wrapper.
///
/// Best-effort: silently does nothing when the control code itself fails (e.g. FAT32/exFAT,
/// which don't support NTFS sparse files, or a network share) -- callers should treat a
/// failed mark the same way they already treat an unsupported `FSCTL_QUERY_ALLOCATED_RANGES`
/// call: `is_byte_range_allocated`/`enumerate_allocated_extents` degrade to `false`/`None`.
/// Idempotent: safe to call on a file that is already sparse, or every time `media.bin`'s
/// write handle is (re-)opened.
pub fn mark_sparse_if_supported(file: &File) -> bool {
    let handle = file.as_raw_handle() as *mut c_void;
    let mut bytes_returned: u32 = 0;
    let ok = unsafe {
        DeviceIoControl(
            handle,
            FSCTL_SET_SPARSE,
            ptr::null_mut(),
            0,
            ptr::null_mut(),
            0,
            &mut bytes_returned,
            ptr::null_mut(),
        )
    };
    ok != 0
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    fn temp_path(name: &str) -> std::path::PathBuf {
        let mut p = std::env::temp_dir();
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        p.push(format!("donby_pal_windows_test_{}_{}_{}", std::process::id(), name, nanos));
        p
    }

    #[test]
    fn ranges_cover_detects_gap() {
        assert!(ranges_cover(&[(0, 10), (10, 20)], 0, 20));
        assert!(!ranges_cover(&[(0, 5), (10, 20)], 0, 20));
        assert!(!ranges_cover(&[(5, 20)], 0, 20));
        assert!(ranges_cover(&[(0, 30)], 5, 20));
    }

    #[test]
    fn is_byte_range_allocated_rejects_zero_length_and_out_of_bounds() {
        let path = temp_path("bounds");
        let file = File::create(&path).unwrap();
        file.set_len(16).unwrap();
        assert!(!is_byte_range_allocated(&file, 16, 0, 0));
        assert!(!is_byte_range_allocated(&file, 16, 10, 10));
        assert!(!is_byte_range_allocated(&file, 16, u64::MAX - 1, 10));
        drop(file);
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn is_byte_range_allocated_true_for_freshly_written_region() {
        let path = temp_path("alloc");
        // GENERIC_READ matters here, not just GENERIC_WRITE: FSCTL_QUERY_ALLOCATED_RANGES
        // requires read access on the handle and fails outright (DeviceIoControl returns
        // false, GetLastError ERROR_ACCESS_DENIED) without it -- confirmed on a real
        // x86_64-pc-windows-msvc runner via a `File::create` (write-only) handle here,
        // which is why this uses the same `OpenOptions` (create + write + read) as the real
        // `media.bin` write handle in `disk_reconcile.rs`, not `File::create`.
        let mut file = std::fs::OpenOptions::new()
            .create(true)
            .write(true)
            .read(true)
            .open(&path)
            .unwrap();
        // Mirrors real `media.bin` usage (`disk_reconcile.rs` calls this right after
        // opening the write handle): without marking the file sparse first,
        // FSCTL_QUERY_ALLOCATED_RANGES reports no allocated ranges at all for an ordinary
        // (non-sparse) file -- also confirmed by this test actually failing on a real
        // x86_64-pc-windows-msvc runner before this call was added.
        assert!(mark_sparse_if_supported(&file));
        file.write_all(&[7u8; 4096]).unwrap();
        file.sync_all().unwrap();
        assert!(is_byte_range_allocated(&file, 4096, 0, 4096));
        drop(file);
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn enumerate_allocated_extents_empty_for_zero_size() {
        let path = temp_path("empty");
        let file = File::create(&path).unwrap();
        assert_eq!(enumerate_allocated_extents(&file, 0), Some(Vec::new()));
        drop(file);
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn read_exact_at_and_write_all_at_roundtrip() {
        let path = temp_path("rw_roundtrip");
        let file = std::fs::OpenOptions::new()
            .create(true)
            .read(true)
            .write(true)
            .open(&path)
            .unwrap();
        file.set_len(64).unwrap();
        write_all_at(&file, b"hello-pal", 10).unwrap();
        let mut buf = [0u8; 9];
        read_exact_at(&file, &mut buf, 10).unwrap();
        assert_eq!(&buf, b"hello-pal");
        drop(file);
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn read_exact_at_fails_past_eof() {
        let path = temp_path("rw_eof");
        let file = std::fs::OpenOptions::new()
            .create(true)
            .read(true)
            .write(true)
            .open(&path)
            .unwrap();
        file.set_len(4).unwrap();
        let mut buf = [0u8; 16];
        assert!(read_exact_at(&file, &mut buf, 0).is_err());
        drop(file);
        let _ = std::fs::remove_file(&path);
    }
}
