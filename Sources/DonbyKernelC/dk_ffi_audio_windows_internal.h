#ifndef DONBY_DK_FFI_AUDIO_WINDOWS_INTERNAL_H
#define DONBY_DK_FFI_AUDIO_WINDOWS_INTERNAL_H

// Shared between dk_ffi_audio_windows.c and dk_ffi_audio_windows_timestretch.c
// (split out of the former to stay under AGENTS.md's 800-line cap, same
// precedent as dk_ffi_video_internal.h / dk_ffi_video_frame.c /
// dk_ffi_video_thumbnail.c). See dk_ffi_audio_windows.c's file header
// comment for the overall WASAPI + pitch-preserving-time-stretch design.
//
// Include-order note for dk_ffi_audio_windows.c specifically: this header
// must come AFTER that file's `#define INITGUID` / `#include <initguid.h>`
// block, because it is the first thing in that translation unit to pull in
// <guiddef.h> (transitively, via <mmdeviceapi.h> below) -- INITGUID governs
// what the DEFINE_GUID calls further down in dk_ffi_audio_windows.c expand
// to. dk_ffi_audio_windows_timestretch.c has no DEFINE_GUID calls of its
// own, so it has no equivalent ordering constraint.

#if !defined(__APPLE__)

#include "dk_ffi_shim_internal.h" // DKShimAqCallbackFn, used by DKWasapiTrampoline below

// COBJMACROS makes the Windows SDK COM headers define the flat C convenience
// macros both .c files call (e.g. IAudioClient_Initialize(This, ...)).
#define COBJMACROS
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <stdint.h>
#include <stdbool.h>

// Pitch-preserving time-stretch (libavfilter atempo) -- already vendored in
// the project's Windows FFmpeg dev package (SPIKE3).
#include <libavfilter/avfilter.h>
#include <libavfilter/buffersrc.h>
#include <libavfilter/buffersink.h>
#include <libavutil/frame.h>
#include <libavutil/channel_layout.h>
#include <libavutil/samplefmt.h>
#include <libavutil/opt.h>

#define DK_WASAPI_NUM_BUFFERS 4
#define DK_WASAPI_BUFFER_FRAMES 1024 // 1024 stereo float frames = 8192 bytes, matching macOS's AudioQueueAllocateBuffer(aq, 8192, &b)
#define DK_WASAPI_BUFFER_FLOATS (DK_WASAPI_BUFFER_FRAMES * 2)
#define DK_WASAPI_SRC_RATE 48000
#define DK_WASAPI_RESAMPLE_CAPACITY_FRAMES (DK_WASAPI_BUFFER_FRAMES * 4) // headroom for up to 4x upsampling (e.g. 48k -> 192k)
#define DK_WASAPI_STRETCH_RING_FRAMES 16384 // ~340ms at 48kHz; render-thread-only ring between atempo's output and resample_stereo_linear's input (see dk_wasapi_push_through_filter in dk_ffi_audio_windows_timestretch.c)

typedef struct {
    float data[DK_WASAPI_BUFFER_FLOATS];                        // raw 48kHz stereo PCM, filled by Rust
    float resampled[DK_WASAPI_RESAMPLE_CAPACITY_FRAMES * 2];     // device-rate stereo PCM, computed once when popped off the pending FIFO
    uint32_t resampled_frames;                                   // valid frames in resampled[] (0 until computed for this pop)
    uint32_t resampled_offset;                                   // how many of resampled_frames have already been written to the device
} DKWasapiBuffer;

typedef struct {
    void* rust_ctx;
    DKShimAqCallbackFn cb;
} DKWasapiTrampoline;

typedef struct {
    IMMDeviceEnumerator* enumerator;
    IMMDevice* device;
    IAudioClient* client;
    IAudioRenderClient* render_client;
    HANDLE wake_event;   // WASAPI buffer-ready event, also used as a general "re-check state" wake signal
    HANDLE ready_event;  // one-shot: signaled once device setup in the render thread has succeeded or failed
    HANDLE thread;
    DWORD thread_id;

    volatile LONG run_flag;      // set to 0 to ask the render thread to tear down and exit
    volatile LONG setup_ok;      // 0 = pending, 1 = setup succeeded, -1 = setup failed (checked after ready_event)
    volatile LONG started_flag;  // 1 once IAudioClient_Start has been called and not yet Stopped
    volatile LONG cmd_start;     // one-shot command flags, consumed (reset to 0) by the render thread
    volatile LONG cmd_pause;
    volatile LONG cmd_reset;
    volatile LONG cmd_dispose;
    volatile float volume;       // aligned 32-bit float load/store is atomic on x86_64; no lock needed

    CRITICAL_SECTION lock; // protects buffers[]/pending_* below
    DKWasapiBuffer buffers[DK_WASAPI_NUM_BUFFERS];
    int pending[DK_WASAPI_NUM_BUFFERS]; // FIFO of buffer indices with fresh PCM waiting to be rendered
    int pending_head;
    int pending_count;
    int draining_idx; // index of the buffer currently being drained by the render thread, or -1

    UINT32 engine_buffer_frames; // total frames in the WASAPI shared-mode endpoint buffer
    UINT32 device_rate;          // engine mix format sample rate (almost always 48000, but not guaranteed)
    UINT16 device_channels;      // engine mix format channel count (almost always 2)
    bool device_is_float;        // true: engine mix format is IEEE float; false: 16-bit PCM int

    volatile LONGLONG src_frames_consumed; // monotonic 48kHz-domain counter for dk_plat_audio_get_sample_time (aligned 64-bit load/store is atomic on x86_64)

    // Pitch-preserving time-stretch (see dk_ffi_audio_windows.c's file header
    // comment). filter_graph/buffersrc_ctx/buffersink_ctx/stretch_ring* are
    // touched ONLY on the render thread (built lazily in dk_wasapi_sync_rate,
    // used in the per-buffer drain loop) -- no locking needed for them, same
    // reasoning as the WASAPI COM objects above. pending_rate is the one
    // exception: it is written from whatever thread calls
    // dk_plat_audio_set_rate and read on the render thread, via a plain
    // aligned float load/store (atomic on x86_64, same pattern as `volume`
    // above), not Interlocked* (which has no float variant) and not the lock
    // (which the WASAPI render path cannot block on without risking an audio
    // glitch).
    AVFilterGraph* filter_graph;
    AVFilterContext* buffersrc_ctx;
    AVFilterContext* buffersink_ctx;
    volatile float pending_rate;
    float applied_rate; // render-thread-only "last value dk_wasapi_sync_rate actually applied"
    float stretch_ring[DK_WASAPI_STRETCH_RING_FRAMES * 2];
    UINT32 stretch_ring_head;
    UINT32 stretch_ring_count;

    DKWasapiTrampoline* trampoline;
} DKWasapiQueue;

// Implemented in dk_ffi_audio_windows_timestretch.c; called from
// dk_ffi_audio_windows.c's render loop / buffer-drain loop / stop_dispose.
void dk_wasapi_teardown_filter_graph(DKWasapiQueue* q);
void dk_wasapi_sync_rate(DKWasapiQueue* q);
void dk_wasapi_push_through_filter(DKWasapiQueue* q, const float* src, UINT32 src_frames);
UINT32 dk_wasapi_drain_ring(DKWasapiQueue* q, float* dst, UINT32 want_frames);

#endif // !defined(__APPLE__)

#endif // DONBY_DK_FFI_AUDIO_WINDOWS_INTERNAL_H
