use std::ffi::{c_char, c_void, CString};

pub const DARWIN_SEEK_HOLE: i32 = 3;
pub const DARWIN_SEEK_DATA: i32 = 4;
pub const DARWIN_ENXIO: i32 = 6;

extern "C" {
    fn lseek(fd: i32, offset: i64, whence: i32) -> i64;
    fn sysctlbyname(
        name: *const c_char,
        oldp: *mut c_void,
        oldlenp: *mut usize,
        newp: *const c_void,
        newlen: usize,
    ) -> i32;
    fn setenv(name: *const c_char, value: *const c_char, overwrite: i32) -> i32;
}

/// Returns physical system RAM in bytes via `sysctlbyname("hw.memsize")`, or `None` on failure.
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
pub fn is_byte_range_allocated(fd: i32, file_size: u64, offset: u64, length: u64) -> bool {
    if length == 0 || offset.saturating_add(length) > file_size {
        return false;
    }
    let off_i64 = match i64::try_from(offset) {
        Ok(v) => v,
        Err(_) => return false,
    };
    let data_start = unsafe { lseek(fd, off_i64, DARWIN_SEEK_DATA) };
    if data_start < 0 {
        let err = std::io::Error::last_os_error().raw_os_error().unwrap_or(0);
        return err != DARWIN_ENXIO;
    }
    if data_start as u64 != offset {
        return false;
    }
    let hole_start = unsafe { lseek(fd, off_i64, DARWIN_SEEK_HOLE) };
    if hole_start < 0 {
        return true;
    }
    (hole_start as u64) >= offset.saturating_add(length)
}

/// Enumerates all allocated (non-hole) `[start, end)` byte extents in `fd`.
/// Returns `None` if the underlying filesystem does not support `SEEK_DATA`/`SEEK_HOLE`.
pub fn enumerate_allocated_extents(fd: i32, logical_size: u64) -> Option<Vec<(u64, u64)>> {
    if logical_size == 0 {
        return Some(Vec::new());
    }
    let mut extents = Vec::new();
    let mut pos: u64 = 0;
    while pos < logical_size {
        let pos_i64 = i64::try_from(pos).ok()?;
        let ds = unsafe { lseek(fd, pos_i64, DARWIN_SEEK_DATA) };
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
        let hs = unsafe { lseek(fd, ds, DARWIN_SEEK_HOLE) };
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
