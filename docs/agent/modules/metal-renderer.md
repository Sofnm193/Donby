# Module Map: Metal EDR Video Renderer (`DonbyMetalRenderer`)

> Last synced: `v2.2.39`. Load this doc for CVDisplayLink presentation, Metal shaders, HDR10/Dolby Vision EDR tone mapping, adaptive SDR-to-HDR ITM v2, Super Frame optical-flow MCFI interpolation, discrete/dual-GPU display routing, GPU snapshots, first-frame callbacks, and subtitle overlay rendering.

## 1. File Inventory & Core Symbols
- `Sources/DonbyMetalRenderer/DKVideoColorOverride.swift`
  - `DKVideoColorOverride` — session-level 4-stage color pipeline override (`DynamicRangeTarget`, `DynamicRangeBoost`, `SDRToHDRPreset`, `ColorMode`, `TextureMode`, `TextureStrength`, `.default`), plus renderer-local `DKSuperFrameMode` (`off`, `smooth`, `auto`, `ultra`) and 16-byte `DKSceneLuminanceStats`.
  - `DKToneMapConstants` — 64-byte fragment constant buffer (`[[buffer(1)]]`) matching `DKToneMapConstantsMSL` (with `chromaKnee` and `skinProtection` in former padding slots), enforcing `sourceAlreadyHDR` double-boost guards alongside stages 1-4 controls, `frameSeed`, and `viewportSize`.
- `Sources/DonbyMetalRenderer/DKSceneLuminanceAnalyzer.swift`
  - `DKSceneLuminanceAnalyzer` — zero-CPU-stall 2-pass Metal compute scene-luminance analyzer (`dk_luma_downsample_64x36`, `dk_luma_reduce_ema` using threadgroup shared memory with zero `simdgroup` ops and `dispatchThreadgroups` Intel compatibility) computing temporally smoothed log-average key and peak luminance with >2-stop scene-cut snap for adaptive SDR-to-HDR ITM v2 (`[[buffer(2)]]`).
- `Sources/DonbyMetalRenderer/DKSuperFrameShaders.swift`
  - `DKSuperFrameUniforms` (32B), `DKSuperFrameSceneCutStats` (16B), and embedded MSL compute shaders (`sf_extract_luma`, `sf_downsample_64x36`, `sf_scenecut_detect`, `sf_estimate_flow`, `sf_smooth_flow`, `sf_synthesize_mcfi`) implementing Intel-safe diamond patch-SAD optical flow, forward-backward occlusion gating, scene-cut hard snap, and bidirectional halo-clamped MCFI synthesis in linear P3 `.rgba16Float`.
- `Sources/DonbyMetalRenderer/DKSuperFrameCadence.swift`
  - `DKSuperFrameCadence` — pure `Sendable` state machine (`idle`, `locking`, `locked`, `bypassed`) estimating median source frame duration snapped to standard cinema/broadcast rates, computing ProMotion 60/120Hz phase `alpha`, and auto-bypassing on pause, seek, abnormal rate, or high-FPS sources.
- `Sources/DonbyMetalRenderer/DKSuperFrameEngine.swift`
  - `DKSuperFrameCapability` (per-`device.registryID` `.mac2` + working-set capability cache) and `DKSuperFrameEngine` managing lazy `.private` 2-slot linear P3 history textures (zero `CVPixelBufferPool` retention), capped-resolution luma/flow/occlusion textures, scene-cut buffer, and full `reset()`/`teardown()` lifecycle.
- `Sources/DonbyMetalRenderer/DKRenderTelemetrySnapshot.swift`
  - `DKITMBypassReason` / `DKSuperFrameBypassReason` — explicit, `CaseIterable` reasons mirroring the real per-frame gate logic (`DKITMDecision`, `DKSuperFrameBypassDecision`) for why ITM v2 / Super Frame did not execute this frame/tick, including the confirmed `renderBGRA` bug (`renderPathUnsupported`: Super Frame silently inert for BGRA-format source buffers regardless of mode/capability).
  - `DKSceneLuminanceTelemetry` — honest scene-luminance key state (`live`, `livePendingReadback`, `neutralFallback`, `notApplicable`) bound at the real fragment-pass decision point, never a config echo.
  - `DKRenderTelemetrySnapshot` — lock-guarded, zero-fabrication per-frame/tick telemetry struct ("requested" vs. "actually executed/active" fields and bypass reasons never conflated) read via `Coordinator.telemetrySnapshot()` / `DKMetalTelemetryBridge.snapshot()`; `.empty` default never claims real work happened.
- `Sources/DonbyMetalRenderer/DKMetalShadersAndPipeline.swift`
  - `DKVertexUniforms` — vertex scale, subtitle lift/nit parameters, and UV crop uniforms.
  - `DKSubtitleFragmentUniforms` (16-byte on `fragment_subtitle`) — subtitle EDR calibration uniforms preserving the 3088-byte `DKGpuColorUniformsMSL` layout.
  - `DKMetalPipelineSet` — compiled & cached Metal render pipelines (`videoPipeline` for NV12/P010/DoVi -> linear EDR `.rgba16Float`, `bgraPipeline` fallback, and `subPipeline` for linear-space alpha-blended subtitles).
  - `DKMetalLayerView.metalShaderSource` & `prewarmPipelines()` — embedded MSL shaders (`vertex_main`, `fragment_video_master`, `fragment_bgra`, `fragment_subtitle`, shared `apply_color_pipeline_post` 4-stage color pipeline) and startup pipeline prewarming.
- `Sources/DonbyMetalRenderer/DKMetalLayerView.swift`
  - `DKMetalLayerView` — `NSView` hosting `CAMetalLayer` (`pixelFormat = .rgba16Float`, `wantsExtendedDynamicRangeContent = true`, `colorspace = extendedLinearDisplayP3` / SDR fallback, `contentsGravity = .resizeAspect`), stored state (`hasExternalDisplayLink`, `lastRenderSkipReason`, thread-safe `colorOverride` / `setColorOverride(_:)`, `advanceFrameSeed()` / `resetFrameSeed()`), monotonic `requestRedraw()` (`_redrawRequestGeneration` / `_renderedRedrawGeneration`), EDR headroom observer, `inLiveResize` coalesced `drawableSize` updates, `CGDirectDisplayID` + `potentialEDR` fast-path `reconfigureMetalIfNeeded` (non-blocking `PendingMetalConfig` consumed on render thread), `viewDidChangeBackingProperties` metal reconfiguration, and `setupMetal()`.
- `Sources/DonbyMetalRenderer/DKMetalLayerView+Rendering.swift`
  - `DKMetalLayerView` rendering extension — `CVMetalTextureCache` frame upload (`renderLocked` using `drawable.texture` dimensions for `calculateScale`, `renderBiPlanar`, `renderBGRA` binding `DKToneMapConstants` at `[[buffer(1)]]`), non-blocking `clearDisplayedFrame()` (submitting an explicit clear-black render pass + `malloc_zone_pressure_relief`), `releasePlaybackResourcesOnExit()`, skip diagnostics (`_lastRenderSkipReason`), 3-slot subtitle `MTLTexture` ring (`updateSubtitleOverlay` with non-blocking nil-clear), and `subtitleViewportMetrics`.
- `Sources/DonbyMetalRenderer/DKMetalLayerView+Snapshot.swift`
  - `OffscreenMetalContext` / `releaseOffscreenStagingIfIdle()` / `renderOffscreenCGImage` — offscreen GPU sRGB Display P3 snapshot/thumbnail renderer sharing `DKToneMapConstants` (`colorOverride:`) across both YCbCr and BGRA pipelines.
- `Sources/DonbyMetalRenderer/DKMetalVideoView.swift`
  - `DisplayLinkDriver` — manages `CVDisplayLink` callbacks and `.common`-mode 60Hz timer fallback (only started when `playerHandle != nil`).
  - `MetalSubtitleRedrawTrigger` — `@unchecked Sendable` monotonic paused-redraw trigger (`requestPausedRedraw()`).
  - `DKMetalVideoView` + `Coordinator` (`colorOverride` prop synced via `sizeLock` for pause-safe single-frame redraws, PTS-gated `lastSeededPts` advancing `frameSeed` only on new video frames, cached viewport metrics, stack-isolated `SubtitleSyncState`, `DonbyMetalRequestPausedSubtitleRedraw` notification observer, immediate `lastSubSerial` advance after texture upload) — SwiftUI `NSViewRepresentable` bridge, `onRenderDiagnostic` startup stall logger, and `dk_player_notify_metal_first_frame` dispatch.

## 2. Key Rendering Behaviors
- **HDR10 & Dolby Vision EDR Pipeline**:
  - 10-bit bi-planar (`isTenBitBiPlanar`) and 8-bit `CVPixelBuffer` textures bound via `CVMetalTextureCache`.
  - Queries macOS `NSScreen.maximumExtendedDynamicRangeColorComponentValue` for EDR headroom calibration.
  - Subtitle luminance calibrated in nits (`203 / 250 / 400 nit` via `SubtitleHDRPeakNits`), auto-falling back on SDR displays.
- **4-Stage Color Management Pipeline (`DKVideoColorOverride`)**:
  - Executed in order across both `fragment_video_master` and `fragment_bgra` (and offscreen snapshot rendering) via 64-byte `DKToneMapConstants` (`[[buffer(1)]]`) with zero `DKGpuColorUniforms` ABI changes:
    1. Stage 1 (Dynamic Range target): `auto`/`dolbyVision` preserves reference chain; `hdr10` bypasses `eval_dovi_reshape` when `use_dovi_chain == 0` (Profile 7/8) or keeps IPTPQc2 matrix with static `1000 nit` peak when `use_dovi_chain != 0` (Profile 5); `sdr` clamps target headroom to `1.0` (`203 nit`).
    2. Stage 2 (Dynamic Range Boost): SDR-base skin-tone-locked Inverse Tone Mapping (`L <= 0.35` anchored, degrading to `1.0x` soft-knee contrast stretch when `physicalHeadroom <= 1.05` or `sdr` target); HDR-base hue-preserving Dynamic Tone Enhancer with soft-knee peak protection.
    3. Stage 3 (Color Mode): `original` passthrough, `bwFilm` (Display P3 photometric luminance preserving `> 1.0` EDR highlights + gentle film curve), `highContrastBW` (perceptual grayscale S-curve).
    4. Stage 4 (Procedural Texture): midtone-enveloped screen weave (`screen`) and PTS-seeded organic grain (`filmGrain`, `frameSeed` static while paused).
- **Full-Viewport Letterbox Subtitles, HUD Avoidance & Instant Paused Redraw (`v1.4.7`)**:
  - `DKMetalLayerView.subtitleViewportMetrics(videoWidth:videoHeight:)` computes the full-window subtitle canvas (normalized `<=1920px` long edge) and exact letterbox margins, passes them to `dk_player_set_subtitle_viewport`, and draws the subtitle quad at full NDC `scale = (1, 1)` so ASS/SRT/PGS subtitles display freely in black bars.
  - Smoothly interpolates full-viewport `currentSubtitleLiftNDC` when the bottom player control bar is visible so subtitles do not collide with the scrubber.
  - `DKMetalVideoView.subtitleStyleRevision` flags `needsRedrawOnSameFrame = true` in `updateNSView`, bypassing paused DisplayLink throttling so dragging scale/position sliders updates subtitles at 60fps while paused.
  - `DKMetalLayerView` rotates subtitle uploads across a 3-slot `MTLTexture` ring (`subtitleTextures`, `v1.4.21`) so CPU `replace(region:)` never mutates an in-flight GPU texture on 120Hz ProMotion displays.
- **Clean Player Detach & First-Frame Signal (`v1.4.0`+)**:
  - `clearDisplayedFrame()` clears stale drawable content immediately via an off-MainActor clear-black render pass when player detaches, becomes `nil`, or switches handles (no ghost frame from previous video).
  - `onFirstFrameRendered` fires on `MainActor` once the first real video frame is presented on screen, and `dk_player_notify_metal_first_frame` emits the single-line `[StartupTiming]` summary once per open.
  - `hasExternalDisplayLink` prevents `layout()`, `subtitleHDRPeakNits`, and `didChangeScreenParametersNotification` from calling `renderLastPixelBuffer()` (`metalLayer.nextDrawable()`) synchronously on the main thread while `CVDisplayLink` is active — avoiding 1-second `tryLockBusy` starvation during macOS's 60Hz EDR headroom ramp on initial process launch.

## 3. Critical Invariants & Pitfalls (DO NOT BREAK)
1. **Zero Main-Thread / Render-Thread Blocking & Coordinator Lock Hygiene**: `renderLocked(_:colorUniforms:)` runs on the DisplayLink path; never invoke synchronous `renderLastPixelBuffer()` from main-thread notifications/layout while `hasExternalDisplayLink` is `true`, and never call blocking `renderLock.lock()` on MainActor (`reconfigureMetalIfNeeded`, `clearDisplayedFrame`, and `updateSubtitleOverlay(nil)` must use `sizeLock` dirty flags consumed on the render thread/queue). All cross-thread `Coordinator` state (`_player`, `onFirstFrameRendered`, `onRenderDiagnostic`, `lastPts`, `lastBufferPtr`, `lastSubSerial`, `didNotifyFirstFrame`) MUST be synchronized with `playerLock`.
2. **Stale Frame Cleanup**: Always invoke `clearDisplayedFrame()` when switching/closing players so the previous item's last frame never flashes during new item startup.
3. **sRGB Snapshot Color Accuracy**: `OffscreenMetalContext` must convert HDR/EDR frames to sRGB for saved watch-record thumbnails (`v1.3.17` fix).
