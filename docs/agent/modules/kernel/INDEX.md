# Module Map: Playback Kernel (`KernelRust` + `DonbyKernelC` ABI)

> Last synced: `v2.2.37` (C++20 baseline archived on `legacy/cpp-kernel`). Read [../../decisions/003-rust-kernel-migration.md](../../decisions/003-rust-kernel-migration.md), [../../decisions/004-zero-serial-rtt-instant-play-v3.md](../../decisions/004-zero-serial-rtt-instant-play-v3.md), [../../decisions/005-zero-crate-rust-media-data-plane-2a.md](../../decisions/005-zero-crate-rust-media-data-plane-2a.md), [../../decisions/006-intel-x64-and-hackintosh-support.md](../../decisions/006-intel-x64-and-hackintosh-support.md), and [../../decisions/007-libbluray-udfread-and-strm-playback.md](../../decisions/007-libbluray-udfread-and-strm-playback.md) for architecture rationale.

## 1. Sub-Document Routing

| If your task involves... | Read FIRST (L2) |
| :--- | :--- |
| Player lifecycle, 9-step teardown, custom AVIO, demux, seek flush, track selection, C ABI, `dk_ffi_shim.c` | [lifecycle-and-demux.md](lifecycle-and-demux.md) |
| VideoToolbox decode, `CVDisplayLink` `acquire_frame`, `AudioQueue` sync/rebuffer, clock, DoVi, VAD | [video-and-audio.md](video-and-audio.md) |
| `libass` / PGS subtitle decoding, Pair-A semantic bilingual engine, secondary affine timing | [subtitles.md](subtitles.md) |

## 2. File Inventory

- `Sources/DonbyKernelC/include/donby_kernel.h` (**FROZEN C ABI on Apple**) — `dk_player_*` / `dk_*` public entrypoints (including `dk_player_get_rate`, `dk_player_is_seeking`, `dk_player_copy_last_open_error`, and persistent timeline `dk_thumbnailer_*`) plus `dk_net_*` 2A data plane & `dk_net_init_tls_ca`. Per ADR-008 4.1, frame/image return types are now `DKNativeFrameRef`/`DKNativeImageRef` (`#if defined(__APPLE__)`: exactly `CVPixelBufferRef`/`CGImageRef`, zero behavior change; `#else`: opaque `DKFrame*`/`DKImage*`), plus Windows-only `DKFrameDesc`/`DKImageDesc`/`dk_frame_*`/`dk_image_*`/`dk_player_set_d3d11_device` declarations-only scaffolding (not implemented, not part of the macOS ABI).
- `Sources/DonbyKernelC/dk_ffi_shim_internal.h` (pure C11 internal header) — shared `DKShimStreamMeta`, callback typedefs, and cross-unit `dk_shim_*` / `dk_disc_*` prototypes.
- `Sources/DonbyKernelC/dk_ffi_disc_internal.h` (pure C11 internal header) — private `DKDiscContext`, `DKDiscBlockSrc`, `DKDiscVobSeg`, and block-source/DVD helper prototypes.
- `Sources/DonbyKernelC/dk_ffi_disc.c` (pure C11) — Blu-ray `.iso` & `BDMV` adapter via `libbluray` (`bd_open_disc` / `bd_open_stream`), AACS/BD+ encryption fast-fail, longest-title & chapter/language extraction, sector-16 ISO/UDF probe for custom AVIO, disc `AVIOContext` + PTS-offset normalization, and `.iso`/`BDMV`/`VIDEO_TS` thumbnail opener.
- `Sources/DonbyKernelC/dk_ffi_disc_dvd.c` (pure C11) — `2048`-byte sector block reader (`DKDiscBlockSrc` over custom AVIO / remote `AVIOContext` with `interrupt_cb` checks), DVD `.iso` (`libudfread`) & local `VIDEO_TS` largest-titleset concatenated VOB (`VTS_XX_1..9.VOB`) reader/seeker.
- `Sources/DonbyKernelC/dk_ffi_shim.c` (pure C11) — `_Static_assert` ABI checks, `av_log` bridge, packet/frame alloc, format open with `ca_file`/`user_agent` TLS/HTTP options, disc delegation, and PGS/DVD fast-probe bypass, custom AVIO, stream/chapter metadata, seek/read, shared codec helpers.
- `Sources/DonbyKernelC/dk_ffi_video.c` (pure C11, 680L) — VideoToolbox hwaccel, `IOSurface`-backed `CVPixelBufferPool` + `SwsContext` fallback, HDR10/DoVi RPU `DKGpuColorUniforms` builder (bit depth now AVFrame/`AVHWFramesContext::sw_format`-primary per ADR-008 §4.3, pixbuf pixel-format checks kept as a defensive fallback pending hardware verification). Native frame handle lifecycle (retain/release) now lives in `dk_ffi_video_frame.c` (ADR-010).
- `Sources/DonbyKernelC/dk_ffi_video_internal.h` (pure C11 internal header, new, ADR-010) — private `DKFrame` struct (Windows-only: heap-owned `av_malloc`'d NV12/P010 2-plane buffer, refcounted) backing `DKNativeFrameRef` until D3D11VA hw passthrough (`DK_FRAME_D3D11`) is wired up; Apple has no equivalent (`DKNativeFrameRef` is literally `CVPixelBufferRef`).
- `Sources/DonbyKernelC/dk_ffi_video_frame.c` (pure C11, split out of `dk_ffi_video.c` to stay under AGENTS.md's 800-line cap; zero behavior change, ADR-010) — native frame handle lifecycle (`dk_plat_frame_retain`/`dk_plat_frame_release`) and the shared `dk_plat_video_release_sw_resources` software-decode-path resource releaser; Apple: thin `CVPixelBufferRef` pass-through; Windows: owns `DKFrame` refcounting end-to-end.
- `Sources/DonbyKernelC/dk_ffi_video_thumbnail.c` (pure C11, split out of `dk_ffi_video.c` to stay under AGENTS.md's 800-line cap; zero behavior change) — one-shot library poster `dk_shim_extract_thumbnail` (delegating disc `.iso`/`BDMV`/`VIDEO_TS` and HTTP/HTTPS `ca_file` open to `dk_disc_open_thumbnail_input`); distinct from the persistent scrubber-timeline thumbnailer in `dk_ffi_thumbnail.c`.
- `Sources/DonbyKernelC/dk_ffi_thumbnail.c` (pure C11) — Persistent timeline `DKShimThumbnailer` (`dk_shim_thumbnailer_open_path`, `dk_shim_thumbnailer_open_custom_io`, `dk_shim_thumbnailer_extract`, `dk_shim_thumbnailer_has_index`, `dk_shim_thumbnailer_load_index`, `dk_shim_thumbnailer_close`) reusing `AVFormatContext`/`AVCodecContext`/`SwsContext` with non-video stream discard, SAR aspect handling, and HDR10 PQ/HLG-to-sRGB LUT tone-mapping.
- `Sources/DonbyKernelC/dk_ffi_audio.c` (pure C11) — audio decoder, `SwrContext` 48kHz stereo resampler + 5.1 downmix + VAD tap, `AudioQueue` C trampoline & playback/clock wrappers.
- `Sources/DonbyKernelC/dk_ffi_subtitle.c` (pure C11) — `CFStringTransform`, FFmpeg ASS/PGS/DVD subtitle packet decode, and `libass` struct accessors.
- `Sources/DonbyKernelC/platform/dk_compat.h` (C-side PAL compat shim, ADR-008 §4.7; now wired into `dk_ffi_disc.c`/`dk_ffi_disc_dvd.c`/`dk_ffi_shim.c` via `dk_plat_is_dir`/`dk_plat_file_size`/`dk_plat_open_ro`/`dk_plat_close`/`dk_plat_pread`/`dk_plat_default_ca_file`/`dk_plat_monotonic_ms`) — Apple branch maps directly onto existing POSIX calls (`pthread_mutex_t`/`pthread_once_t`, `strcasecmp`/`strncasecmp`, `dk_plat_dir_find_ci`/`dk_plat_dir_iter_*` over `opendir`/`readdir`, `dk_plat_is_regular_file` over `stat`/`S_ISREG`, `dk_plat_trim_heap` over `malloc_zone_pressure_relief`, `stat`/`open`/`pread`/`clock_gettime`); Windows branch now MSVC-compiles the same surface (CI-verified object-only via `windows-disc-smoke.yml`, not yet linked/run end-to-end) — `SRWLOCK`/`InitOnceExecuteOnce`, `_stricmp`/`_strnicmp`, `FindFirstFileW`/`FindNextFileW` with UTF-8/UTF-16 conversion, `_wstat64`/`_wopen`/`ReadFile`+`OVERLAPPED`, `HeapCompact`, `QueryPerformanceCounter`, plus MSVC `ssize_t`/`PATH_MAX` fallbacks for libudfread's header.
- `KernelRust/src/` (`donby_kernel_rs`, zero external Cargo deps -> `build_kernel/libdonby_kernel.a`):
  - `lib.rs` — Crate root, `LOG_CALLBACK`/`LIVE_PLAYERS`, `dk_rust_forward_ffmpeg_log`, `ReaderGuard`, URL normalization/redaction.
  - `tls.rs` — System CA bundle resolver (`resolve_system_ca_file`, `init_tls_ca_env` for `SSL_CERT_FILE`, delegating the candidate list and `setenv` call to `crate::platform`), `User-Agent` header extraction/deduplication, thread-local FFmpeg open-error capture & fatal-TLS fast-abort, and open failure classifier (`tls_verify_failed`, `http_5xx`, `http_4xx`, `timeout`, `dns_failed`, `connection_refused`, `aborted`, `io_error`).
  - `player.rs` — `DKPlayer` (`#[repr(C)]`, including `initial_open_seek_pending`, `open_fatal_tls_abort`, `last_open_error_mtx`), sub-state structs, RAII guards, lock partial order docs.
  - `lifecycle.rs` — AVIO/interrupt thunks, `create_raw`/`destroy_raw`/`request_abort_raw`, `open_with_tracks`, 9-step `close_session`.
  - `demux.rs` — `demux_worker`, buffer backpressure, DoVi probe, `execute_pending_seek`.
  - `video.rs` — VT callbacks, software fallback, `video_decode_worker`, `acquire_frame`, `extract_video_thumbnail`.
  - `thumbnail.rs` — Persistent `DKThumbnailer` C ABI (`dk_thumbnailer_create_from_path`, `dk_thumbnailer_create_from_store`, `dk_thumbnailer_has_index`, `dk_thumbnailer_ensure_index`, `dk_thumbnailer_extract`, `dk_thumbnailer_extract_with_fetch`, `dk_thumbnailer_destroy`) with cache-only + on-demand fetch `StoreReadCtx` over `Arc<DKChunkStore>` (`retain_reader`/`release_reader`, deferred `Cues` index loading, `cues_poisoned` recovery, and `had_miss` tracking).
  - `audio.rs` — AQ trampolines, `stop_reset_audio_queue`/`stop_dispose_audio_queue`, clock, `audio_decode_worker`, playback controls.
  - `audio_control.rs` — Per-player `"donby-aq-ctrl"` background worker for non-blocking `AudioQueuePause`/`AudioQueueStart` and `rate_dirty` `PlayRate` dispatch, seek barriers, and teardown sync.
  - `tracks.rs` — Auto-subtitle scoring, subtitle packet history, track/chapter getters, `select_track`.
  - `c_api.rs` — 41 `#[no_mangle] extern "C" fn dk_*` thin ABI wrappers (including `dk_player_get_rate`, `dk_player_is_seeking`, `dk_player_copy_last_open_error`, and `dk_player_notify_metal_first_frame` `[StartupTiming]` emitter).
  - `c_api_net.rs` — `#[no_mangle] extern "C" fn dk_net_*` (including `dk_net_init_tls_ca`) & `dk_player_attach_stream_bridge` C ABI wrappers for the 2A media data plane.
  - `net/` (zero-dependency 2A media data plane):
    - `net/mod.rs` — Re-exports `is_byte_range_allocated`/`enumerate_allocated_extents` and physical-RAM detection from `crate::platform` (see `platform/` below), and owns `tier_slab_budget_for_physical_ram`, `detect_system_slab_budget_bytes`, and `PlaybackCompanionPacer`.
    - `net/slab.rs` — `GlobalSlabPool` fixed `512 KiB` page allocator with hard RAM cap and anchor pinning.
    - `net/disk_store.rs` — `DKChunkStore` sparse `media.bin` storage via `crate::platform::{raw_descriptor, read_exact_at, write_all_at}` (platform-neutral `i64` descriptor, ADR-009) and bounded background disk writer.
    - `net/disk_reconcile.rs` — `chunks.bitmap` binary codec, open-time reconciliation via `crate::platform::enumerate_allocated_extents` (Darwin `SEEK_DATA`/`SEEK_HOLE` or Windows `FSCTL_QUERY_ALLOCATED_RANGES`, ADR-009), legacy `.chk` folding, tombstone removal, and O(words) `contiguous_cached_end_offset` bitmap scanner (`dk_net_store_contiguous_cached_end_offset`).
    - `net/avio_bridge.rs` — `DKStreamBridge` in-kernel `AVIO` fast path (authoritative `cursor_offset` sync across fast/miss paths), partial slab ingestion, and `DKDownloadAssembler`.
  - `platform/` (PAL; see [../../decisions/008-windows-port-ui-layer-and-platform-abstraction.md](../../decisions/008-windows-port-ui-layer-and-platform-abstraction.md) — all `cfg(unix)`/`cfg(windows)` branching for these concerns must stay confined here):
    - `platform/mod.rs` — `cfg`-dispatch to the `unix`/`windows` backend module.
    - `platform/unix.rs` — macOS/Linux backend: `physical_memory_bytes` (`sysctlbyname("hw.memsize")`), `is_byte_range_allocated`/`enumerate_allocated_extents` (Darwin `SEEK_DATA`/`SEEK_HOLE`, `fd: i64`), `raw_descriptor`/`read_exact_at`/`write_all_at` (platform-neutral `i64` descriptor + positional I/O wrappers around `AsRawFd`/`FileExt`, ADR-009), `is_local_path`, `ca_bundle_candidates`, `set_process_env` (POSIX `setenv`), `default_cjk_font` (`PingFang SC`).
    - `platform/windows.rs` — `physical_memory_bytes` (`GlobalMemoryStatusEx`), `is_local_path` (drive-letter/UNC/long-path), `set_process_env` (`SetEnvironmentVariableW`), `default_cjk_font` (`Microsoft YaHei`); `is_byte_range_allocated`/`enumerate_allocated_extents` now real via `DeviceIoControl` + `FSCTL_QUERY_ALLOCATED_RANGES` (`query_allocated_ranges` helper, growth-retry on `ERROR_MORE_DATA`, ADR-009); `raw_descriptor` (`as_raw_handle() as i64`), `read_exact_at`/`write_all_at` (looping `seek_read`/`seek_write`). Compiles clean on native Windows MSVC (`cargo build`); still scaffolding for the rest of the kernel (D3D11VA/WASAPI backends not yet implemented, so `cargo test` does not link on Windows).
  - `abi.rs` — `#[repr(C)]` ABI structs, `DKGpuColorUniforms::default_sdr()`, C-string helpers, `offset_of!` tests.
  - `ffi.rs` — `extern "C"` bindings + RAII `Drop` wrappers (`AvPacket`, `AvFrame`, `OwnedNativeFrame` -- renamed from `OwnedPixelBuffer` per ADR-008 4.1; retain/release still call the existing `dk_shim_*_pixbuf` shims).
  - `clock.rs` — Monotonic ns clock helpers, `ClockState`, `SpeedTracker`.
  - `dovi.rs` — `check_dovi_rpu_or_el` (`check_dovi_fel` & `pq_norm_to_nits` are `#[cfg(test)]`).
  - `vad.rs` — `VadAudioRing` (60s @ 16kHz mono 3:1 decimator).
  - `subtitle/` (8 submodules; see [subtitles.md](subtitles.md) for task routing):
    - `subtitle/mod.rs` — `SubtitleEngine` struct/lifecycle/`Drop`/`mark_replayed` + unit tests.
    - `subtitle/pgs.rs` — FFmpeg packet decode (`DecodeCtx` callbacks) & PGS bitmap cue/pixel overrides.
    - `subtitle/ass_text.rs` — External SRT/VTT/ASS ingestion, `CFStringTransform`, ASS payload/tag sanitization.
    - `subtitle/ass_style.rs` — Style/viewport/affine time scale setters, header/style override application.
    - `subtitle/compositor.rs` — `prewarm_cjk_font`, `update_subtitle_rgba`, `raster_paired_line`, dual-layer RGBA blitting.
    - `subtitle/async_worker.rs` — Per-player `"donby-sub-worker"` thread for background `libass` CJK font prewarm, async `ass_render_frame` rasterization, and ready RGBA frame swaps for `CVDisplayLink`.
    - `subtitle/pair_a_render.rs` — Pair-A cinema bilingual layout engine & 1200px viewport anchoring.
    - `subtitle/pair_a_parse.rs` — Pair-A dialogue cleaning, speaker-dash grouping, semantic turn pairing.

## 3. Top Kernel Invariants (DO NOT BREAK)
1. **CVDisplayLink Purity**: Never call `try_start_audio_queue_if_ready` or `AudioQueueStart` inside `acquire_frame`.
2. **`audio_queue_starting` Serialization**: All `AudioQueueStop`/`Reset`/`Dispose` paths spin-wait `audio_queue_starting`.
3. **Lock Partial Order**: `LIVE_PLAYERS` -> `custom_io`; `demux_mtx` -> workers/queues/codecs; `audio_codec_mtx` -> `{vad_mtx, audio_chunks_mtx, video_queue_mtx, audio_buffers, audio_pkt_mtx, stats_mtx, workers_mtx}`.
4. **PGS/DVD Probe Bypass**: `dk_ffi_shim.c` temporarily sets `AVDISCARD_ALL` + `1920x1080` on PGS/DVD streams during `avformat_find_stream_info`.
5. **URL Redaction**: Strip host/query secrets in `Opening URL` logs via `redact_url_for_log`.
