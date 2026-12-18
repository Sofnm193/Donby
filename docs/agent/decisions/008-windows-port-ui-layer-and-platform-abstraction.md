# ADR-008: Windows Port UI Layer Choice & Kernel Platform Abstraction

## Status
Proposed

## Context
Donby is being considered for a Windows port. The kernel (`KernelRust` + `Sources/DonbyKernelC`) exposes a frozen C ABI (`donby_kernel.h`) that is largely platform-agnostic already: demuxing, A/V sync, subtitle engine, 2A scheduling, and slab allocation have no OS dependency. The platform-specific surface is concentrated in a small number of files:

- **Video hardware decode & frame handoff**: `CVPixelBufferRef` / VideoToolbox (-> `D3D11VA`/`ID3D11Texture2D` on Windows).
- **Thumbnails**: `CGImageRef` generation (-> raw BGRA buffer on Windows).
- **Audio output**: AudioQueue, including the master clock derived from `AudioQueueGetCurrentTime` sample time (-> WASAPI `IAudioClient`/`IAudioClock`, no built-in time-pitch so rate-preserving pitch must move into the kernel).
- **Sparse cache file (`media.bin`)**: `lseek(SEEK_DATA/SEEK_HOLE)` on APFS (-> `FSCTL_SET_SPARSE` + `FSCTL_QUERY_ALLOCATED_RANGES` on NTFS, which is not sparse-by-default).
- **System memory query, TLS CA bundle, CJK default font (PingFang SC -> Microsoft YaHei), Traditional/Simplified conversion, POSIX runtime shims (`dirent`, `strcasecmp`, `pthread_mutex_t`) missing under MSVC.**

Full inventory and line-level references are in `docs/agent/local/WINDOWS_PORT_PLATFORM_ABSTRACTION.md` (git-ignored draft; this ADR supersedes it as the decision record).

Outside the kernel, the larger unknowns are:
- **`DonbyMetalRenderer`** (6 files, ~2929 lines): must become a D3D11/HLSL renderer, including a new HDR output design (`IDXGISwapChain4::SetColorSpace1` + HDR10 metadata vs. macOS EDR) — this is new design work, not a line-by-line port.
- **`DonbyCore`/`DonbyNetwork`** (10 files with Apple dependencies): the actual OS-specific surface in these modules is shallow (Keychain/IOKit/Accelerate/AppKit calls with direct Windows equivalents — DPAPI, `SetThreadExecutionState`, hand-written loops, `explorer /select,`). The hard question is not these APIs; it is what language the Windows UI layer is written in, which determines whether this logic is rewritten once (in that language) or needs a second home.
- Estimated effort: kernel + renderer ~3-4 months; UI layer effort depends entirely on the decision below.

Three UI layer options were considered (see `docs/agent/local/WINDOWS_PORT_PLATFORM_ABSTRACTION.md` section 9.4):
1. C# / WinUI 3 calling `donby_kernel.dll` directly via P/Invoke.
2. Sink the UI-independent logic currently in `DonbyCore`/`DonbyNetwork` into the Rust kernel first, then build thin UI layers on both platforms.
3. Continue using Swift for the Windows UI.

## Decision
1. **Windows UI layer: C# / WinUI 3, calling `donby_kernel.dll` directly through the existing frozen C ABI.** No changes to the macOS Swift UI or to the public kernel ABI are required; Windows only adds new symbols behind `#if !defined(__APPLE__)` in the platform abstraction layer (PAL), per the layering already designed in the draft (`crate::platform` in Rust, `platform/apple/` vs `platform/windows/` in `DonbyKernelC`).
2. **Rewrite `DonbyCore`/`DonbyNetwork`'s OS-facing logic in C#, using native Windows equivalents**, not a compatibility shim: DPAPI (`CryptProtectData`) instead of Keychain/CryptoKit, `SetThreadExecutionState(ES_CONTINUOUS | ES_DISPLAY_REQUIRED | ES_SYSTEM_REQUIRED)` instead of `IOPMAssertion`, hand-written loops instead of the handful of Accelerate (`vDSP_*`) calls, MSIX/winget (or a signed custom installer) instead of the `hdiutil`/`NSWorkspace` update flow.
3. **Do not sink shared logic into the Rust kernel as a precondition of the Windows port.** This is deferred to a later, optional phase once Windows ships and real duplication pain is visible. Revisit only if maintaining two UI codebases (Swift + C#) proves costly enough to justify the upfront refactor cost.
4. **Sequencing**: P0 extracts the macOS-only platform code in the kernel into the `platform/apple/` PAL with zero behavior change (validates the abstraction without touching product behavior), before any Windows-specific backend (D3D11VA/WASAPI/sparse-file) is written. Toolchain validation (FFmpeg with `d3d11va`/`schannel`/DirectWrite-enabled libass/`libbluray`) happens after P0 and before the Windows backend work, to avoid discovering dependency problems after the abstraction is already built.

## Rejected Alternatives
- **Swift for the Windows UI (option 3)**: maximizes code reuse from the existing Swift codebase, but Windows has no SwiftUI and no mature native UI framework for Swift. This pushes the project into building UI infrastructure, not porting UI, and was judged the highest-risk path for the primary goal of getting Donby running on Windows at all.
- **Sink `DonbyCore`/`DonbyNetwork` logic into Rust first (option 2)**: architecturally the cleanest long-term outcome (one shared logic layer, thin UI on each platform), but front-loads several weeks of refactoring before any Windows build exists to validate the approach. If a blocker surfaces later (e.g. HDR output, D3D11VA frame budget), that refactor investment would not yet have produced a runnable result. Deferred, not rejected outright — see Decision point 3.

## Consequences
- Windows and macOS will have two independent UI codebases (C#/WinUI 3 and Swift/AppKit) going forward; non-trivial product logic changes need to be made twice until/unless a future sink-to-kernel phase is undertaken.
- The kernel's public C ABI must remain frozen on macOS; all Windows additions are new symbols only, enforced by keeping `cfg(target_os)`/`__APPLE__`/`_WIN32` branches confined to `KernelRust/src/platform/` and `Sources/DonbyKernelC/platform/` (same isolation discipline as existing platform extensions).
- Immediate next step is P0: extract the existing macOS platform code into the `platform/apple/` PAL on `KernelRust`/`DonbyKernelC`, with no behavior change, per the layering in `docs/agent/local/WINDOWS_PORT_PLATFORM_ABSTRACTION.md` sections 2-4.
- The renderer port (D3D11/HLSL, new HDR model) and the WASAPI audio clock/time-stretch work remain the two highest-risk, highest-effort items and should be scheduled with explicit spikes rather than estimated as straight-line porting work.
