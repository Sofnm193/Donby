//! Windows platform backend. Not yet wired into any build target or tested --
//! added as scaffolding per ADR-008 P0 so the public PAL interface exists on both
//! platforms before the Windows-specific kernel backend (D3D11VA/WASAPI/sparse-file)
//! work begins. See docs/agent/local/WINDOWS_PORT_PLATFORM_ABSTRACTION.md section 3.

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

/// Checks whether `[offset, offset + length)` is backed by allocated disk blocks, via
/// `FSCTL_QUERY_ALLOCATED_RANGES`. `fd` must be a `HANDLE` cast to an integer.
///
/// TODO(windows-port): implement via `DeviceIoControl` + `FSCTL_QUERY_ALLOCATED_RANGES`
/// (0x000940CF), looping on `ERROR_MORE_DATA`. Not yet implemented -- always returns
/// `false` so callers fall back to trusting the completion bitmap alone, which is the
/// same degraded-but-safe path already taken today for filesystems without sparse-query
/// support (exFAT/FAT32/network drives).
pub fn is_byte_range_allocated(_fd: i64, _file_size: u64, _offset: u64, _length: u64) -> bool {
    false
}

/// TODO(windows-port): implement via `DeviceIoControl` + `FSCTL_QUERY_ALLOCATED_RANGES`.
/// Returns `None` (unsupported) until implemented, matching the existing fallback contract.
pub fn enumerate_allocated_extents(_fd: i64, _logical_size: u64) -> Option<Vec<(u64, u64)>> {
    None
}
