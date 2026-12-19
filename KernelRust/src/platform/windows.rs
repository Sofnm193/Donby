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

/// Checks whether `[offset, offset + length)` is fully backed by allocated disk blocks, via
/// `FSCTL_QUERY_ALLOCATED_RANGES`. `fd` must be a `HANDLE` cast to an integer (see
/// `raw_descriptor`). Returns `false` (safe fallback) if the query is unsupported on this
/// volume or the handle/range is invalid.
pub fn is_byte_range_allocated(fd: i64, file_size: u64, offset: u64, length: u64) -> bool {
    if length == 0 || offset >= file_size {
        return false;
    }
    let handle = fd as *mut c_void;
    let ranges = match query_allocated_ranges(handle, 0, file_size) {
        Some(r) => r,
        None => return false,
    };
    let want_end = offset + length;
    for r in &ranges {
        if r.file_offset < 0 || r.length < 0 {
            continue;
        }
        let r_start = r.file_offset as u64;
        let r_end = r_start + r.length as u64;
        if r_start <= offset && want_end <= r_end {
            return true;
        }
    }
    false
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
