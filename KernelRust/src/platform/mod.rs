//! Platform abstraction layer (PAL) for OS-specific primitives used by the
//! otherwise platform-agnostic kernel logic (file I/O quirks, system memory
//! query, TLS CA bundle resolution, default CJK font, path classification).
//!
//! Per ADR-008 (`docs/agent/decisions/008-windows-port-ui-layer-and-platform-abstraction.md`):
//! all `cfg(unix)`/`cfg(windows)` branching for these concerns must stay confined to this
//! directory. No other file in the crate should contain `cfg(target_os)`/`cfg(unix)`/`cfg(windows)`.

#[cfg(unix)]
mod unix;
#[cfg(unix)]
pub use unix::*;

#[cfg(windows)]
mod windows;
#[cfg(windows)]
pub use windows::*;
