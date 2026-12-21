use std::ffi::{c_char, CString};
#[cfg(target_os = "macos")]
use std::ffi::c_void;
use std::os::unix::fs::FileExt;
use std::os::unix::io::AsRawFd;

pub const DARWIN_SEEK_HOLE: i32 = 3;
pub const DARWIN_SEEK_DATA: i32 = 4;
pub const DARWIN_ENXIO: i32 = 6;

/// Platform-neutral `SEEK_DATA`/`SEEK_HOLE` `lseek` whence values. On macOS these alias the
/// Darwin constants above (zero behavior change). The numeric values are swapped on Linux
/// (`SEEK_DATA=3`/`SEEK_HOLE=4`) relative to Darwin -- Linux-only dev-sandbox fix so
/// `is_byte_range_allocated`/`enumerate_allocated_extents` resolve real holes/data correctly
/// instead of being silently backwards; not part of the shipped Donby product (macOS 13+ only
/// per README).
#[cfg(target_os = "macos")]
const SEEK_DATA_WHENCE: i32 = DARWIN_SEEK_DATA;
#[cfg(target_os = "macos")]
const SEEK_HOLE_WHENCE: i32 = DARWIN_SEEK_HOLE;
#[cfg(all(target_os = "linux", not(target_os = "macos")))]
const SEEK_DATA_WHENCE: i32 = 3;
#[cfg(all(target_os = "linux", not(target_os = "macos")))]
const SEEK_HOLE_WHENCE: i32 = 4;

extern "C" {
    fn lseek(fd: i32, offset: i64, whence: i32) -> i64;
    fn setenv(name: *const c_char, value: *const c_char, overwrite: i32) -> i32;
}

#[cfg(target_os = "macos")]
extern "C" {
    fn sysctlbyname(
        name: *const c_char,
        oldp: *mut c_void,
        oldlenp: *mut usize,
        newp: *const c_void,
        newlen: usize,
    ) -> i32;
}

/// Returns physical system RAM in bytes via `sysctlbyname("hw.memsize")`, or `None` on failure.
#[cfg(target_os = "macos")]
pub fn physical_memory_bytes() -> Option<u64> {
    let mut mem_bytes: u64 = 0;
    let mut size = std::mem::size_of::<u64>();
    let name = b"hw.memsize\0";
    let rc = unsafe {
        sysctlbyname(
            name.as_ptr() as *const c_char,
            (&mut mem_bytes as *mut u64).cast::<c_void>(),
            &mut size,
            std::ptr::null(),
            0,
        )
    };
    if rc == 0 && mem_bytes > 0 {
        Some(mem_bytes)
    } else {
        None
    }
}

/// Returns physical system RAM in bytes by reading `/proc/meminfo` (`MemTotal`), or `None` on
/// failure. Linux-only dev-sandbox fallback so this crate links/tests outside macOS; not part of
/// the shipped Donby product (macOS 13+ only per README).
#[cfg(all(target_os = "linux", not(target_os = "macos")))]
pub fn physical_memory_bytes() -> Option<u64> {
    let text = std::fs::read_to_string("/proc/meminfo").ok()?;
    for line in text.lines() {
        if let Some(rest) = line.strip_prefix("MemTotal:") {
            let kb: u64 = rest.trim().trim_end_matches(" kB").trim().parse().ok()?;
            return Some(kb.saturating_mul(1024));
        }
    }
    None
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
pub fn physical_memory_bytes() -> Option<u64> {
    None
}

/// Returns `true` for an absolute local filesystem path (macOS/Linux: starts with `/`).
pub fn is_local_path(s: &str) -> bool {
    s.starts_with('/')
}

/// Default CA bundle candidates when `SSL_CERT_FILE` is unset (macOS: no system bundle via schannel).
pub fn ca_bundle_candidates() -> &'static [&'static str] {
    &[
        "/etc/ssl/cert.pem",
        "/opt/homebrew/etc/openssl@3/cert.pem",
        "/usr/local/etc/openssl@3/cert.pem",
    ]
}

/// Sets a process environment variable via POSIX `setenv`. Returns `true` on success.
///
/// SAFETY / THREADING: must be called before spawning background threads -- same contract
/// as the previous direct call site in `tls.rs`.
pub fn set_process_env(key: &str, val: &str) -> bool {
    let (Ok(c_key), Ok(c_val)) = (CString::new(key), CString::new(val)) else {
        return false;
    };
    unsafe { setenv(c_key.as_ptr(), c_val.as_ptr(), 1) == 0 }
}

/// Default CJK display font (macOS: PingFang SC).
pub fn default_cjk_font() -> &'static str {
    "PingFang SC"
}

/// Checks whether `[offset, offset + length)` is backed by allocated disk blocks
/// (not past EOF and not inside an unallocated APFS sparse hole).
pub fn is_byte_range_allocated(fd: i64, file_size: u64, offset: u64, length: u64) -> bool {
    let fd = fd as i32;
    if length == 0 || offset.saturating_add(length) > file_size {
        return false;
    }
    let off_i64 = match i64::try_from(offset) {
        Ok(v) => v,
        Err(_) => return false,
    };
    let data_start = unsafe { lseek(fd, off_i64, SEEK_DATA_WHENCE) };
    if data_start < 0 {
        let err = std::io::Error::last_os_error().raw_os_error().unwrap_or(0);
        return err != DARWIN_ENXIO;
    }
    if data_start as u64 != offset {
        return false;
    }
    let hole_start = unsafe { lseek(fd, off_i64, SEEK_HOLE_WHENCE) };
    if hole_start < 0 {
        return true;
    }
    (hole_start as u64) >= offset.saturating_add(length)
}

/// Enumerates all allocated (non-hole) `[start, end)` byte extents in `fd`.
/// Returns `None` if the underlying filesystem does not support `SEEK_DATA`/`SEEK_HOLE`.
pub fn enumerate_allocated_extents(fd: i64, logical_size: u64) -> Option<Vec<(u64, u64)>> {
    let fd = fd as i32;
    if logical_size == 0 {
        return Some(Vec::new());
    }
    let mut extents = Vec::new();
    let mut pos: u64 = 0;
    while pos < logical_size {
        let pos_i64 = i64::try_from(pos).ok()?;
        let ds = unsafe { lseek(fd, pos_i64, SEEK_DATA_WHENCE) };
        if ds < 0 {
            let err = std::io::Error::last_os_error().raw_os_error().unwrap_or(0);
            if err == DARWIN_ENXIO {
                break;
            }
            return None;
        }
        let data_start = ds as u64;
        if data_start >= logical_size {
            break;
        }
        let hs = unsafe { lseek(fd, ds, SEEK_HOLE_WHENCE) };
        if hs < 0 {
            return None;
        }
        let hole_start = logical_size.min(hs as u64);
        if hole_start > data_start {
            extents.push((data_start, hole_start));
        }
        if hole_start <= pos {
            break;
        }
        pos = hole_start;
    }
    Some(extents)
}

/// Returns the raw OS file descriptor for `file` as a platform-neutral `i64` (POSIX `fd`
/// on macOS/Linux, a `HANDLE` cast to `i64` on Windows). Callers outside `platform/` must
/// use this instead of `AsRawFd`/`AsRawHandle` directly, per ADR-008.
pub fn raw_descriptor(file: &std::fs::File) -> i64 {
    file.as_raw_fd() as i64
}

/// Reads exactly `buf.len()` bytes from `file` at `offset` without moving the shared file
/// cursor. Platform-neutral wrapper around `FileExt::read_exact_at`.
pub fn read_exact_at(file: &std::fs::File, buf: &mut [u8], offset: u64) -> std::io::Result<()> {
    file.read_exact_at(buf, offset)
}

/// Writes all of `buf` to `file` at `offset` without moving the shared file cursor.
/// Platform-neutral wrapper around `FileExt::write_all_at`.
pub fn write_all_at(file: &std::fs::File, buf: &[u8], offset: u64) -> std::io::Result<()> {
    file.write_all_at(buf, offset)
}

/// No-op on Unix: a freshly created/truncate-extended file on APFS/most Linux filesystems
/// is sparse by default -- there is no separate "mark this file sparse" step the way NTFS
/// requires `FSCTL_SET_SPARSE`. Exists only so cross-platform callers (e.g.
/// `disk_reconcile.rs`) can call one PAL function unconditionally after opening
/// `media.bin`'s write handle, on both platforms.
pub fn mark_sparse_if_supported(_fd: i64) -> bool {
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs::File;
    use std::io::Write;

    fn temp_path(name: &str) -> std::path::PathBuf {
        let mut p = std::env::temp_dir();
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        p.push(format!("donby_pal_unix_test_{}_{}_{}", std::process::id(), name, nanos));
        p
    }

    #[test]
    fn is_byte_range_allocated_rejects_zero_length_and_out_of_bounds() {
        let path = temp_path("bounds");
        let file = File::create(&path).unwrap();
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
        let mut file = File::create(&path).unwrap();
        file.write_all(&[7u8; 4096]).unwrap();
        file.sync_all().unwrap();
        let fd = raw_descriptor(&file);
        assert!(is_byte_range_allocated(fd, 4096, 0, 4096));
        drop(file);
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn enumerate_allocated_extents_empty_for_zero_size() {
        let path = temp_path("empty");
        let file = File::create(&path).unwrap();
        let fd = raw_descriptor(&file);
        assert_eq!(enumerate_allocated_extents(fd, 0), Some(Vec::new()));
        drop(file);
        let _ = std::fs::remove_file(&path);
    }
}
