use crate::redact_url_for_log;
use std::cell::RefCell;
use std::ffi::{c_char, c_int, CString};
use std::fs::File;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::OnceLock;

static TLS_CA_ENV_INIT: OnceLock<bool> = OnceLock::new();

fn is_readable_nonempty_file(path: &str) -> bool {
    let trimmed = path.trim();
    if trimmed.is_empty() {
        return false;
    }
    let p = Path::new(trimmed);
    let Ok(file) = File::open(p) else {
        return false;
    };
    file.metadata().map(|m| m.is_file() && m.len() > 0).unwrap_or(false)
}

/// Resolves a readable CA certificate bundle path.
/// Priority:
/// 1. Existing readable `env_val` (`SSL_CERT_FILE`)
/// 2. First existing readable path in `candidates` (macOS `/etc/ssl/cert.pem` first).
pub fn resolve_system_ca_file_with(env_val: Option<&str>, candidates: &[&str]) -> Option<String> {
    if let Some(env_path) = env_val {
        let trimmed = env_path.trim();
        if is_readable_nonempty_file(trimmed) {
            return Some(trimmed.to_owned());
        }
    }
    for &candidate in candidates {
        if is_readable_nonempty_file(candidate) {
            return Some(candidate.to_owned());
        }
    }
    None
}

pub fn resolve_system_ca_file() -> Option<String> {
    let env_val = std::env::var("SSL_CERT_FILE").ok();
    resolve_system_ca_file_with(env_val.as_deref(), crate::platform::ca_bundle_candidates())
}

/// Initializes `SSL_CERT_FILE` once if unset or pointing to an unreadable path.
///
/// SAFETY / THREADING: Call ONCE on the main thread during early application startup
/// before spawning background threads so POSIX `setenv` cannot race with concurrent `getenv`.
/// Per-open `avformat_open_input` calls also pass `ca_file` in `AVDictionary`, which is always
/// thread-safe.
pub fn init_tls_ca_env() -> bool {
    *TLS_CA_ENV_INIT.get_or_init(|| {
        if let Ok(existing) = std::env::var("SSL_CERT_FILE") {
            if is_readable_nonempty_file(&existing) {
                return true;
            }
        }
        let Some(resolved) = resolve_system_ca_file_with(None, crate::platform::ca_bundle_candidates()) else {
            return false;
        };
        crate::platform::set_process_env("SSL_CERT_FILE", &resolved)
    })
}

/// Extracts `User-Agent` from a CRLF-delimited headers block and returns `(user_agent, remaining_headers_crlf)`
/// so FFmpeg receives `user_agent` as an explicit AVOption without duplicating `User-Agent` in `headers`.
pub fn extract_user_agent_and_strip_headers(headers_crlf: &str) -> (Option<String>, String) {
    let mut user_agent: Option<String> = None;
    let mut kept_lines: Vec<String> = Vec::new();
    for raw_line in headers_crlf.split('\n') {
        let line = raw_line.trim_end_matches('\r').trim();
        if line.is_empty() {
            continue;
        }
        if let Some((name, val)) = line.split_once(':') {
            if name.trim().eq_ignore_ascii_case("user-agent") {
                let trimmed_val = val.trim();
                if user_agent.is_none() && !trimmed_val.is_empty() {
                    user_agent = Some(trimmed_val.to_owned());
                }
                continue;
            }
        }
        kept_lines.push(line.to_owned());
    }
    let remaining = if kept_lines.is_empty() {
        String::new()
    } else {
        let mut s = kept_lines.join("\r\n");
        s.push_str("\r\n");
        s
    };
    (user_agent, remaining)
}

pub fn sanitize_ua_for_log(ua: Option<&str>) -> String {
    let Some(raw) = ua else {
        return "default".to_owned();
    };
    let mut out = String::with_capacity(raw.len().min(120));
    for ch in raw.chars() {
        if ch.is_control() {
            out.push(' ');
        } else {
            out.push(ch);
        }
        if out.len() >= 120 {
            break;
        }
    }
    let trimmed = out.trim();
    if trimmed.is_empty() {
        "default".to_owned()
    } else {
        trimmed.to_owned()
    }
}

pub fn redact_embedded_urls(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(pos) = find_http_scheme(rest) {
        out.push_str(&rest[..pos]);
        let after = &rest[pos..];
        let end = after
            .find(|c: char| c.is_whitespace() || matches!(c, '\'' | '"' | '<' | '>' | ')' | ']'))
            .unwrap_or(after.len());
        let raw_slice = &after[..end];
        let trimmed_slice = raw_slice.trim_end_matches(|c: char| matches!(c, ':' | ',' | ';' | '.'));
        let trailing = &raw_slice[trimmed_slice.len()..];
        out.push_str(&redact_url_for_log(trimmed_slice));
        out.push_str(trailing);
        rest = &after[end..];
    }
    out.push_str(rest);
    out
}

fn find_http_scheme(s: &str) -> Option<usize> {
    let bytes = s.as_bytes();
    let mut i = 0usize;
    while i + 7 <= bytes.len() {
        if bytes[i..].len() >= 7 && bytes[i..i + 7].eq_ignore_ascii_case(b"http://") {
            return Some(i);
        }
        if bytes[i..].len() >= 8 && bytes[i..i + 8].eq_ignore_ascii_case(b"https://") {
            return Some(i);
        }
        i += 1;
    }
    None
}

fn is_fatal_tls_log(lower: &str) -> bool {
    lower.contains("certificate verify failed")
        || lower.contains("self signed certificate")
        || lower.contains("unable to get local issuer certificate")
        || lower.contains("unable to verify the first certificate")
        || lower.contains("ssl routines::certificate")
        || lower.contains("tlsv1 alert")
        || lower.contains("ssl handshake failed")
}

fn log_priority(level: c_int, lower: &str) -> u8 {
    if is_fatal_tls_log(lower) {
        return 4;
    }
    if lower.contains("http error 5")
        || lower.contains("server returned 5")
        || lower.contains("5xx server error")
        || lower.contains("http error 4")
        || lower.contains("server returned 4")
        || lower.contains("4xx ")
    {
        return 3;
    }
    if lower.contains("will reconnect") {
        return 0;
    }
    if level >= 2 {
        return 2;
    }
    1
}

struct OpenLogCapture {
    best_msg: Option<String>,
    best_priority: u8,
    fatal_tls_flag: *const AtomicBool,
}

thread_local! {
    static OPEN_LOG_CAPTURE: RefCell<Option<OpenLogCapture>> = const { RefCell::new(None) };
}

pub(crate) struct OpenLogCaptureGuard {
    active: bool,
}

impl OpenLogCaptureGuard {
    pub(crate) fn arm(fatal_tls_flag: &AtomicBool) -> Self {
        fatal_tls_flag.store(false, Ordering::Release);
        let flag_ptr = fatal_tls_flag as *const AtomicBool;
        OPEN_LOG_CAPTURE.with(|cell| {
            *cell.borrow_mut() = Some(OpenLogCapture {
                best_msg: None,
                best_priority: 0,
                fatal_tls_flag: flag_ptr,
            });
        });
        Self { active: true }
    }

    pub(crate) fn finish(mut self) -> Option<String> {
        self.active = false;
        OPEN_LOG_CAPTURE.with(|cell| cell.borrow_mut().take().and_then(|c| c.best_msg))
    }
}

impl Drop for OpenLogCaptureGuard {
    fn drop(&mut self) {
        if self.active {
            OPEN_LOG_CAPTURE.with(|cell| {
                let _ = cell.borrow_mut().take();
            });
        }
    }
}

pub(crate) fn record_ffmpeg_log_for_open(level: c_int, raw_msg: &str) {
    let trimmed = raw_msg.trim();
    if trimmed.is_empty() {
        return;
    }
    OPEN_LOG_CAPTURE.with(|cell| {
        let mut borrow = cell.borrow_mut();
        let Some(capture) = borrow.as_mut() else {
            return;
        };
        let lower = trimmed.to_ascii_lowercase();
        if is_fatal_tls_log(&lower) && !capture.fatal_tls_flag.is_null() {
            unsafe {
                (*capture.fatal_tls_flag).store(true, Ordering::Release);
            }
        }
        let prio = log_priority(level, &lower);
        if prio > 0 && prio >= capture.best_priority {
            let mut sanitized = redact_embedded_urls(trimmed);
            if sanitized.len() > 240 {
                sanitized.truncate(237);
                sanitized.push_str("...");
            }
            capture.best_priority = prio;
            capture.best_msg = Some(sanitized);
        }
    });
}

pub fn classify_open_error(
    captured_log: Option<&str>,
    open_ret: c_int,
    averr_str: &str,
    averr_exit: c_int,
) -> &'static str {
    let combined = match captured_log {
        Some(c) => format!("{} {}", c, averr_str).to_ascii_lowercase(),
        None => averr_str.to_ascii_lowercase(),
    };
    if is_fatal_tls_log(&combined)
        || (combined.contains("ssl routines") && (combined.contains("verify") || combined.contains("cert")))
    {
        return "tls_verify_failed";
    }
    if combined.contains("http error 5")
        || combined.contains("server returned 5")
        || combined.contains("5xx server error")
    {
        return "http_5xx";
    }
    if combined.contains("http error 4")
        || combined.contains("server returned 4")
        || combined.contains("4xx ")
    {
        return "http_4xx";
    }
    if combined.contains("timed out") || combined.contains("timeout") {
        return "timeout";
    }
    if combined.contains("failed to resolve hostname") || combined.contains("nodename nor servname") {
        return "dns_failed";
    }
    if combined.contains("connection refused") {
        return "connection_refused";
    }
    if open_ret == averr_exit || combined.contains("immediate exit requested") {
        return "aborted";
    }
    "io_error"
}

pub fn format_open_error_summary(
    category: &str,
    captured_log: Option<&str>,
    open_ret: c_int,
    averr_str: &str,
) -> String {
    match captured_log {
        Some(detail) if !detail.is_empty() => {
            format!("{}: {} (averr={}: {})", category, detail, open_ret, averr_str)
        }
        _ => format!("{}: {} (averr={})", category, averr_str, open_ret),
    }
}

pub(crate) struct PreparedRemoteOpen {
    pub(crate) headers_c: Option<CString>,
    pub(crate) ua_c: Option<CString>,
    pub(crate) ca_c: Option<CString>,
    pub(crate) log_suffix: String,
}

impl PreparedRemoteOpen {
    pub(crate) unsafe fn build(headers_crlf: *const c_char, is_direct_remote: bool) -> Self {
        if !is_direct_remote {
            return Self { headers_c: None, ua_c: None, ca_c: None, log_suffix: String::new() };
        }
        let raw_headers = if headers_crlf.is_null() {
            String::new()
        } else {
            std::ffi::CStr::from_ptr(headers_crlf).to_string_lossy().into_owned()
        };
        let (ua_opt, stripped_headers) = extract_user_agent_and_strip_headers(&raw_headers);
        let ca_opt = resolve_system_ca_file();
        let log_suffix = format!(
            ", ca_file={}, ua={}",
            ca_opt.as_deref().unwrap_or("none"),
            sanitize_ua_for_log(ua_opt.as_deref())
        );
        Self {
            headers_c: (!stripped_headers.is_empty()).then(|| CString::new(stripped_headers).ok()).flatten(),
            ua_c: ua_opt.and_then(|s| CString::new(s).ok()),
            ca_c: ca_opt.and_then(|s| CString::new(s).ok()),
            log_suffix,
        }
    }

    pub(crate) fn headers_ptr(&self) -> *const c_char {
        self.headers_c.as_ref().map_or(std::ptr::null(), |c| c.as_ptr())
    }
    pub(crate) fn ua_ptr(&self) -> *const c_char {
        self.ua_c.as_ref().map_or(std::ptr::null(), |c| c.as_ptr())
    }
    pub(crate) fn ca_ptr(&self) -> *const c_char {
        self.ca_c.as_ref().map_or(std::ptr::null(), |c| c.as_ptr())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // Rewritten to be genuinely cross-platform: writes its own temp CA file and never
    // touches a real OS certificate path, unlike the original version of this test (which
    // hardcoded and asserted on "/etc/ssl/cert.pem" -- that failed outright on the first
    // real Windows/NTFS CI run, since the path does not exist there). No #[cfg(unix)] gate
    // needed or wanted: this exercises resolve_system_ca_file_with's pure candidate-list-scan
    // logic, which has no platform branching, so it should run -- and does -- on every target.
    #[test]
    fn resolve_system_ca_file_with_prefers_valid_env_then_first_existing_candidate() {
        // Portable across macOS/Linux/Windows: does not depend on any real OS
        // certificate path existing (the previous version hard-coded and asserted
        // on "/etc/ssl/cert.pem", which is absent on a Windows CI runner).
        let dir = std::env::temp_dir();
        let unique = format!(
            "donby_test_ca_{}_{}.pem",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        );
        let cert_path = dir.join(unique);
        std::fs::write(&cert_path, b"-----BEGIN CERTIFICATE-----
test
-----END CERTIFICATE-----
")
            .expect("failed to write temp CA file for test");
        let cert_path_str = cert_path.to_str().expect("temp path must be valid UTF-8");
        let candidates: &[&str] = &[cert_path_str];

        let resolved_unset = resolve_system_ca_file_with(None, candidates);
        assert_eq!(resolved_unset.as_deref(), Some(cert_path_str));

        let resolved_bad_env = resolve_system_ca_file_with(
            Some("/nonexistent/path/to/cert.pem"),
            candidates,
        );
        assert_eq!(resolved_bad_env.as_deref(), Some(cert_path_str));

        // A valid env override wins even when the candidate list has no existing path.
        let resolved_valid_env = resolve_system_ca_file_with(
            Some(cert_path_str),
            &["/nonexistent/fallback.pem"],
        );
        assert_eq!(resolved_valid_env.as_deref(), Some(cert_path_str));

        let _ = std::fs::remove_file(&cert_path);
    }

    #[test]
    fn extract_user_agent_strips_duplicate_and_preserves_other_headers() {
        let raw = "Authorization: MediaBrowser Token=\"abc\"\r\nUser-Agent: Donby/2.1.20 (macOS)\r\nReferer: https://example.com\r\nuser-agent: IgnoredSecond\r\n";
        let (ua, rest) = extract_user_agent_and_strip_headers(raw);
        assert_eq!(ua.as_deref(), Some("Donby/2.1.20 (macOS)"));
        assert_eq!(
            rest,
            "Authorization: MediaBrowser Token=\"abc\"\r\nReferer: https://example.com\r\n"
        );
    }

    #[test]
    fn classify_open_error_maps_tls_http_timeout_and_abort() {
        assert_eq!(
            classify_open_error(
                Some("error:0A000086:SSL routines::certificate verify failed"),
                -5,
                "Input/output error",
                -1414092869
            ),
            "tls_verify_failed"
        );
        assert_eq!(
            classify_open_error(
                Some("Server returned 5XX Server Error reply"),
                -5,
                "Input/output error",
                -1414092869
            ),
            "http_5xx"
        );
        assert_eq!(
            classify_open_error(
                Some("HTTP error 403 Forbidden"),
                -825242872,
                "Server returned 403 Forbidden (access denied)",
                -1414092869
            ),
            "http_4xx"
        );
        assert_eq!(
            classify_open_error(
                Some("Connection to tcp://1.2.3.4:443 failed: Operation timed out"),
                -60,
                "Operation timed out",
                -1414092869
            ),
            "timeout"
        );
        assert_eq!(
            classify_open_error(None, -1414092869, "Immediate exit requested", -1414092869),
            "aborted"
        );
        assert_eq!(
            classify_open_error(None, -5, "Input/output error", -1414092869),
            "io_error"
        );
    }

    #[test]
    fn open_log_capture_sets_fatal_tls_flag_and_keeps_root_cause() {
        let fatal = AtomicBool::new(false);
        let guard = OpenLogCaptureGuard::arm(&fatal);
        record_ffmpeg_log_for_open(2, "error:0A000086:SSL routines::certificate verify failed");
        record_ffmpeg_log_for_open(1, "Will reconnect at 0 in 0 second(s), error=Input/output error.");
        record_ffmpeg_log_for_open(2, "https://secret.example.com/115/url/video.mp4?pickcode=abc&userid=999: Input/output error");
        assert!(fatal.load(Ordering::Acquire));
        let captured = guard.finish();
        assert_eq!(
            captured.as_deref(),
            Some("error:0A000086:SSL routines::certificate verify failed")
        );
    }

    #[test]
    fn redact_embedded_urls_removes_host_and_query() {
        let msg = "Failed opening https://cdn.secret.net:8443/path/a.mp4?pickcode=p1&userid=u2: HTTP 403";
        assert_eq!(
            redact_embedded_urls(msg),
            "Failed opening https://<HOST>/path/a.mp4?<REDACTED>: HTTP 403"
        );
    }
}
