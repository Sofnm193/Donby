//! Windows platform backend. Mirrors `platform::unix` -- see ADR-008
//! (`docs/agent/decisions/008-windows-port-ui-layer-and-platform-abstraction.md`).

use std::os::raw::c_void;
use std::os::windows::fs::FileExt;
use std::os::windows::io::AsRawHandle;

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

/// `FILE_ALLOCATED_RANGE_BUFFER` -- input/output element layout for
/// `FSCTL_QUERY_ALLOCATED_RANGES` (winioctl.h). Both fields are signed 64-bit on the Win32 API
/// side; stored as-is and reinterpreted as `u64` by callers once validated non-negative.
#[repr(C)]
#[derive(Clone, Copy)]
struct FileAllocatedRangeBuffer {
    file_offset: i64,
    length: i64,
}

const FSCTL_QUERY_ALLOCATED_RANGES: u32 = 0x000940CF;
const ERROR_MORE_DATA: u32 = 234;
const FSCTL_SET_SPARSE: u32 = 0x000900C4;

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

/// Queries allocated (non-hole) ranges intersecting `[start_offset, file_size)` on the file
/// behind `handle`, growing the output buffer and retrying on `ERROR_MORE_DATA` until the
/// kernel returns the full set in one call. Returns `None` on any other failure (e.g. the
/// filesystem does not support the query -- exFAT/FAT32/network drives), matching the
/// degraded-but-safe fallback contract documented on the callers.
fn query_allocated_ranges(
    handle: *mut c_void,
    start_offset: u64,
    file_size: u64,
) -> Option<Vec<FileAllocatedRangeBuffer>> {
    if file_size <= start_offset {
        return Some(Vec::new());
    }
    let input = FileAllocatedRangeBuffer {
        file_offset: start_offset as i64,
        length: (file_size - start_offset) as i64,
    };
    let mut capacity: usize = 64;
    loop {
        let mut out_buf: Vec<FileAllocatedRangeBuffer> =
            vec![FileAllocatedRangeBuffer { file_offset: 0, length: 0 }; capacity];
        let mut bytes_returned: u32 = 0;
        let ok = unsafe {
            DeviceIoControl(
                handle,
                FSCTL_QUERY_ALLOCATED_RANGES,
                &input as *const FileAllocatedRangeBuffer as *mut c_void,
                std::mem::size_of::<FileAllocatedRangeBuffer>() as u32,
                out_buf.as_mut_ptr() as *mut c_void,
                (capacity * std::mem::size_of::<FileAllocatedRangeBuffer>()) as u32,
                &mut bytes_returned as *mut u32,
                std::ptr::null_mut(),
            )
        };
        if ok != 0 {
            let n = bytes_returned as usize / std::mem::size_of::<FileAllocatedRangeBuffer>();
            out_buf.truncate(n);
            return Some(out_buf);
        }
        let err = unsafe { GetLastError() };
        if err == ERROR_MORE_DATA && capacity < (1 << 20) {
            capacity *= 4;
            continue;
        }
        return None;
    }
}

/// Returns `true` if `ranges` (sorted ascending, non-overlapping -- the contract
/// `FSCTL_QUERY_ALLOCATED_RANGES` guarantees) fully cover `[start, end)` with no gap,
/// accumulating coverage across multiple adjacent/overlapping ranges rather than requiring
/// a single reported range to contain the whole span by itself -- Windows may report one
/// contiguous allocated region as several adjacent ranges.
fn ranges_cover(ranges: &[FileAllocatedRangeBuffer], start: u64, end: u64) -> bool {
    let mut cursor = start;
    for r in ranges {
        if r.file_offset < 0 || r.length < 0 {
            continue;
        }
        let r_start = r.file_offset as u64;
        let r_end = r_start.saturating_add(r.length as u64);
        if r_start > cursor {
            return false;
        }
        if r_end > cursor {
            cursor = r_end;
        }
        if cursor >= end {
            return true;
        }
    }
    cursor >= end
}

/// Checks whether `[offset, offset + length)` is fully backed by allocated disk blocks, via
/// `FSCTL_QUERY_ALLOCATED_RANGES`. `fd` must be a `HANDLE` cast to an integer (see
/// `raw_descriptor`). Returns `false` (safe fallback) if the query is unsupported on this
/// volume or the handle/range is invalid.
///
/// Queries only `[offset, offset + length)` -- not the whole file -- so this stays bounded
/// rather than scaling with file size/fragmentation on a path that is called per-chunk in
/// the reconcile loop. Accumulates coverage across multiple ranges (see `ranges_cover`)
/// instead of requiring one single reported range to fully contain the span, since Windows
/// may report one contiguous allocated region as several adjacent ranges.
pub fn is_byte_range_allocated(fd: i64, file_size: u64, offset: u64, length: u64) -> bool {
    if length == 0 || offset.saturating_add(length) > file_size {
        return false;
    }
    let handle = fd as *mut c_void;
    let want_end = offset + length;
    let ranges = match query_allocated_ranges(handle, offset, want_end) {
        Some(r) => r,
        None => return false,
    };
    ranges_cover(&ranges, offset, want_end)
}

/// Enumerates allocated (non-hole) byte extents covering `[0, logical_size)`, via
/// `FSCTL_QUERY_ALLOCATED_RANGES`. Returns `None` (unsupported) if the first query fails,
/// matching the existing fallback contract; returns `Some(vec![])` if the whole file is a
/// hole (fully sparse) or empty.
pub fn enumerate_allocated_extents(fd: i64, logical_size: u64) -> Option<Vec<(u64, u64)>> {
    let handle = fd as *mut c_void;
    let ranges = query_allocated_ranges(handle, 0, logical_size)?;
    let mut extents = Vec::with_capacity(ranges.len());
    for r in &ranges {
        if r.file_offset < 0 || r.length < 0 {
            continue;
        }
        let start = r.file_offset as u64;
        let len = r.length as u64;
        if len == 0 {
            continue;
        }
        extents.push((start, (start + len).min(logical_size)));
    }
    Some(extents)
}

/// Returns the raw `HANDLE` for `file` cast to a platform-neutral `i64`. Mirrors
/// `platform::unix::raw_descriptor` -- see ADR-008.
pub fn raw_descriptor(file: &std::fs::File) -> i64 {
    file.as_raw_handle() as i64
}

/// Marks the file behind `fd` (a `HANDLE` cast to `i64` -- see `raw_descriptor`) as
/// NTFS-sparse via `FSCTL_SET_SPARSE`, so `FSCTL_QUERY_ALLOCATED_RANGES` reports real
/// hole/allocated-extent information for it instead of treating an ordinary (never marked
/// sparse) file as having no allocated ranges at all -- confirmed on a real
/// `x86_64-pc-windows-msvc` CI run: `is_byte_range_allocated`/`enumerate_allocated_extents`
/// reported `false`/no ranges for a freshly-written ordinary file until this was wired in.
/// ADR-008's `SparseFile::open_or_create` design (section 3) already calls for this step.
///
/// Best-effort: silently does nothing when the control code itself fails (e.g. FAT32/exFAT,
/// which don't support NTFS sparse files, or a network share) -- callers should treat a
/// failed mark the same way they already treat an unsupported `FSCTL_QUERY_ALLOCATED_RANGES`
/// call: `is_byte_range_allocated`/`enumerate_allocated_extents` degrade to `false`/`None`.
/// Idempotent: safe to call on a file that is already sparse, or every time `media.bin`'s
/// write handle is (re-)opened.
pub fn mark_sparse_if_supported(fd: i64) -> bool {
    let handle = fd as *mut c_void;
    let mut bytes_returned: u32 = 0;
    let ok = unsafe {
        DeviceIoControl(
            handle,
            FSCTL_SET_SPARSE,
            std::ptr::null_mut(),
            0,
            std::ptr::null_mut(),
            0,
            &mut bytes_returned as *mut u32,
            std::ptr::null_mut(),
        )
    };
    ok != 0
}

/// Reads exactly `buf.len()` bytes from `file` at `offset`. Windows `FileExt::seek_read`
/// is not guaranteed to fill the buffer in one call (mirrors unix `read_exact_at`), so loop
/// until it is full or report an error on a short/zero read.
pub fn read_exact_at(file: &std::fs::File, buf: &mut [u8], offset: u64) -> std::io::Result<()> {
    let mut filled = 0usize;
    while filled < buf.len() {
        let n = file.seek_read(&mut buf[filled..], offset + filled as u64)?;
        if n == 0 {
            return Err(std::io::Error::new(
                std::io::ErrorKind::UnexpectedEof,
                "failed to fill whole buffer",
            ));
        }
        filled += n;
    }
    Ok(())
}

/// Writes all of `buf` to `file` at `offset`. Windows `FileExt::seek_write` is not
/// guaranteed to write the whole buffer in one call (mirrors unix `write_all_at`), so loop
/// until it is all written or report an error on a zero-length write.
pub fn write_all_at(file: &std::fs::File, buf: &[u8], offset: u64) -> std::io::Result<()> {
    let mut written = 0usize;
    while written < buf.len() {
        let n = file.seek_write(&buf[written..], offset + written as u64)?;
        if n == 0 {
            return Err(std::io::Error::new(
                std::io::ErrorKind::WriteZero,
                "failed to write whole buffer",
            ));
        }
        written += n;
    }
    Ok(())
}
#[cfg(test)]
mod tests {
    use super::*;
    use std::fs::OpenOptions;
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
    fn is_byte_range_allocated_rejects_zero_length_and_out_of_bounds() {
        let path = temp_path("bounds");
        let file = OpenOptions::new().create(true).write(true).read(true).open(&path).unwrap();
        file.set_len(16).unwrap();
        let fd = raw_descriptor(&file);
        // Zero-length range.
        assert!(!is_byte_range_allocated(fd, 16, 0, 0));
        // 10 + 10 = 20 > file_size (16).
        assert!(!is_byte_range_allocated(fd, 16, 10, 10));
        // offset + length overflows u64; saturating_add must not panic and must reject.
        assert!(!is_byte_range_allocated(fd, 16, u64::MAX - 1, 10));
        drop(file);
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn is_byte_range_allocated_true_for_freshly_written_region() {
        let path = temp_path("alloc");
        // GENERIC_READ matters here, not just GENERIC_WRITE: FSCTL_QUERY_ALLOCATED_RANGES
        // requires read access on the handle and fails outright without it -- confirmed on a
        // real x86_64-pc-windows-msvc runner -- so this uses the same OpenOptions
        // (create + write + read) as the real media.bin write handle in disk_reconcile.rs,
        // not File::create.
        let mut file = OpenOptions::new().create(true).write(true).read(true).open(&path).unwrap();
        let fd = raw_descriptor(&file);
        // Mirrors real media.bin usage (disk_reconcile.rs calls this right after opening the
        // write handle): without marking the file sparse first, FSCTL_QUERY_ALLOCATED_RANGES
        // reports no allocated ranges at all for an ordinary (non-sparse) file -- confirmed by
        // this test actually failing on a real x86_64-pc-windows-msvc runner before
        // mark_sparse_if_supported was wired in.
        assert!(mark_sparse_if_supported(fd));
        file.write_all(&[7u8; 4096]).unwrap();
        file.sync_all().unwrap();
        assert!(is_byte_range_allocated(fd, 4096, 0, 4096));
        drop(file);
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn is_byte_range_allocated_detects_adjacent_split_ranges_as_covered() {
        // Regression test for the ranges_cover fix: writes two adjacent 4 KiB regions via
        // two separate write_all_at calls (the same per-chunk pattern disk_reconcile.rs
        // uses) and checks a query spanning both is reported allocated even if Windows
        // reports them as two separate adjacent ranges rather than one merged range.
        let path = temp_path("adjacent");
        let file = OpenOptions::new().create(true).write(true).read(true).open(&path).unwrap();
        let fd = raw_descriptor(&file);
        assert!(mark_sparse_if_supported(fd));
        write_all_at(&file, &[7u8; 4096], 0).unwrap();
        write_all_at(&file, &[7u8; 4096], 4096).unwrap();
        file.set_len(8192).unwrap();
        file.sync_all().unwrap();
        assert!(is_byte_range_allocated(fd, 8192, 0, 8192));
        drop(file);
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn enumerate_allocated_extents_empty_for_zero_size() {
        let path = temp_path("empty");
        let file = OpenOptions::new().create(true).write(true).read(true).open(&path).unwrap();
        let fd = raw_descriptor(&file);
        assert_eq!(enumerate_allocated_extents(fd, 0), Some(Vec::new()));
        drop(file);
        let _ = std::fs::remove_file(&path);
    }
}
