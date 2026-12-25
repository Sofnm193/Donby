// Windows PAL: dk_plat_audio_* implemented via WASAPI (shared-mode, event-driven
// render thread). Split out of dk_ffi_audio.c (same AGENTS.md 800-line-cap
// precedent as dk_ffi_video_frame.c / dk_ffi_video_thumbnail.c) and replaces the
// previous unconditional-failure stub there -- see git history for the stub this
// supersedes and fix(kernel): disable audio HAL and fall back to system clock
// when dk_plat_audio_create fails, which this file's dk_plat_audio_create() can
// still legitimately trigger (e.g. no default render endpoint on a headless
// host): that fallback path is left completely intact as the safety net.
//
// Design mirrors the macOS AudioQueue PAL (dk_ffi_audio.c's #ifdef __APPLE__
// branch) exactly, because the Rust caller (KernelRust/src/audio.rs) is written
// against that contract and is NOT platform-specific:
//   - dk_plat_audio_create() hands back 4 fixed-size buffer handles (1024
//     stereo float frames / 8192 bytes each, matching macOS's
//     AudioQueueAllocateBuffer(aq, 8192, &b) sizing), plus one opaque "aq"
//     handle and one opaque "trampoline" handle.
//   - Whenever a buffer finishes playing, this PAL calls back into Rust
//     (the `cb` passed to dk_plat_audio_create) with a pointer straight into
//     that buffer's storage so Rust can refill it in place; Rust then calls
//     dk_plat_audio_commit_and_enqueue() to hand it back to us for playback --
//     the same "push callback, pull commit" cycle AudioQueueOutputCallback uses.
//   - dk_plat_audio_fill_and_enqueue() is the one-shot priming variant used
//     before the queue is actually started.
//
// Source PCM always arrives at a fixed 48kHz/stereo/float32 (see
// dk_shim_configure_swr in dk_ffi_audio.c, platform-independent). WASAPI shared
// mode must render at the audio engine's own mix format, which is not
// guaranteed to be 48kHz/stereo/float -- rather than negotiate a custom format
// (IsFormatSupported's "closest match" dance), this always calls
// IAudioClient::GetMixFormat() and initializes with THAT format verbatim, which
// is guaranteed to be accepted in shared mode. resample_stereo_linear() /
// write_frames_to_device() then convert our fixed-format source into whatever
// that mix format turns out to be (linear-interpolation sample-rate
// conversion, mono/stereo channel remap, float32-or-int16 sample encoding)
// only on the uncommon hosts where it differs from 48kHz/stereo/float32.
//
// Pitch-preserving time-stretch (macOS AudioQueue's
// kAudioQueueProperty_EnableTimePitch equivalent) IS implemented here, via
// libavfilter's `atempo` filter -- see
// docs/agent/local/SPIKE3_AUDIO_CLOCK_TIMESTRETCH_NOTES.md for the validated
// design and ADR-008 decision point 6 for why atempo (not a hand-written
// WSOLA/phase-vocoder implementation). The "abuffer -> atempo -> abuffersink"
// graph is built lazily, only the first time dk_plat_audio_set_rate actually
// requests a non-1.0x rate (dk_wasapi_sync_rate, polled once per render-loop
// iteration so the graph is only ever touched on the dedicated render
// thread) -- so a session that never changes rate away from 1.0x never calls
// into libavfilter at all and exercises the exact same code path this file
// shipped with originally. See the dk_wasapi_* filter helper functions below
// for the push/pull/ring-buffer mechanics; `dk_plat_audio_set_rate` only
// stores the requested rate for the render thread to pick up, matching this
// file's existing "entry point sets a flag/value, render thread acts on it"
// pattern used by start/pause/reset/dispose.
//
// dk_plat_audio_get_sample_time() returns a monotonic SOURCE-domain sample
// count (frames of 48kHz input consumed), not a device-native count:
// KernelRust's audio_clock.rs divides the delta by a hardcoded 48_000.0 (see
// get_audio_clock), mirroring how AudioQueue's mSampleTime already ticks at
// the ASBD's fixed 48kHz on macOS. Keeping this unit convention avoids having
// to touch any platform-independent Rust code for this milestone. It advances
// in whole-buffer (1024-source-frame / ~21.3ms) steps rather than continuously,
// which is coarser than macOS's real hardware clock but adequate for A/V sync
// at the polling granularity callers actually use.
//
// All WASAPI/COM object creation, use, and teardown happens on a single
// dedicated render thread (never on whatever thread Rust calls dk_plat_audio_*
// from) to avoid any cross-thread IAudioClient call-ordering hazard; every
// other dk_plat_audio_* entry point only sets a flag/event for that thread to
// act on, or touches the lock-protected pending-buffer FIFO.

// INITGUID must be defined before the FIRST transitive inclusion of
// <guiddef.h> in this translation unit (it governs how the DEFINE_GUID macro
// expands) -- dk_ffi_shim_internal.h pulls in dk_compat.h's `#include
// <windows.h>` first, so this has to come before that, not just before our
// own <mmdeviceapi.h>/<audioclient.h> includes below. This gives this one .c
// file real storage for CLSID_MMDeviceEnumerator/IID_IAudioClient/etc.
// without linking an extra import library.
#if !defined(__APPLE__)
#define INITGUID
// Explicit <initguid.h> (not just #define INITGUID) forces DEFINE_GUID to
// mean "emit real storage" from this point on in this translation unit,
// regardless of whether <guiddef.h> was already pulled in by some other
// header earlier with INITGUID unset -- plain #define INITGUID alone did
// NOT resolve IID_IMMDeviceEnumerator/CLSID_MMDeviceEnumerator/IID_IAudioClient/
// IID_IAudioRenderClient on the real MSVC/SDK combo this project builds with
// (confirmed: still LNK2019 on CI even after adding uuid.lib to the link
// line), so belt-and-suspenders both ways: this explicit include, AND
// uuid.lib stays on the linker command line as a second safety net.
#include <initguid.h>
#endif

#include "dk_ffi_shim_internal.h"

#if !defined(__APPLE__)

// COBJMACROS makes the Windows SDK COM headers define the flat C convenience
// macros this file calls (e.g. IAudioClient_Initialize(This, ...) expanding
// to (This)->lpVtbl->Initialize(This, ...)). Without it those names are not
// macros at all; MSVC in C mode still accepts the bare identifier as an
// implicitly-declared extern function (a warning, not an error) which then
// fails at LINK time with LNK2019 "unresolved external symbol" for every
// COM method call -- that is the failure this define fixes.
#define COBJMACROS
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <stdint.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

// DKWasapiBuffer/DKWasapiTrampoline/DKWasapiQueue, the DK_WASAPI_* sizing
// defines, and the dk_wasapi_teardown_filter_graph/dk_wasapi_sync_rate/
// dk_wasapi_push_through_filter/dk_wasapi_drain_ring prototypes now live in
// this shared header so dk_ffi_audio_windows_timestretch.c (split out to stay
// under AGENTS.md's 800-line cap, same precedent as dk_ffi_video_frame.c/
// dk_ffi_video_thumbnail.c) can see the same struct layout. Must be included
// after the INITGUID/<initguid.h> block above: it transitively pulls in
// <guiddef.h> (via <mmdeviceapi.h>) for the first time in this translation
// unit, and INITGUID governs what DEFINE_GUID expands to from that point on.
#include "dk_ffi_audio_windows_internal.h"

// KSDATAFORMAT_SUBTYPE_IEEE_FLOAT normally comes from <ksmedia.h>/<mmreg.h>,
// which pull in a large chunk of the DDK-flavored KS headers not otherwise
// needed here and are not guaranteed to be on the include path in every
// MSVC toolchain setup. Define the well-known GUID value directly instead
// (storage provided by the INITGUID define above): {00000003-0000-0010-8000-00AA00389B71}.
DEFINE_GUID(KSDATAFORMAT_SUBTYPE_IEEE_FLOAT, 0x00000003, 0x0000, 0x0010, 0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71);

// IID_IMMDeviceEnumerator/CLSID_MMDeviceEnumerator/IID_IAudioClient/
// IID_IAudioRenderClient: mmdeviceapi.h/audioclient.h only *declare* these
// ("EXTERN_C const IID IID_IAudioClient;" etc, no storage) -- the real
// Windows SDK normally supplies storage via a MIDL-generated .c baked into
// uuid.lib, but CI's diagnostic dump of uuid.lib's own symbol table showed
// CLSID_MMDeviceEnumerator listed there as UNDEF (an unresolved external
// uuid.lib itself carries, not a definition) -- so linking uuid.lib (still
// on the link line as a harmless no-op) never could have resolved this.
// INITGUID above doesn't help either: it only governs what DEFINE_GUID
// expands to, and these four are never wrapped in a DEFINE_GUID call by the
// SDK headers themselves. Fix: supply the storage directly, with the exact
// byte values read back off this CI runner's own mmdeviceapi.h/audioclient.h
// (DECLSPEC_SELECTANY from DEFINE_GUID merges harmlessly with any other
// definition that happens to also be linked in, so this is safe even if a
// future SDK/import-lib change starts providing these again).
DEFINE_GUID(IID_IMMDeviceEnumerator, 0xa95664d2, 0x9614, 0x4f35, 0xa7, 0x46, 0xde, 0x8d, 0xb6, 0x36, 0x17, 0xe6);
DEFINE_GUID(CLSID_MMDeviceEnumerator, 0xbcde0395, 0xe52f, 0x467c, 0x8e, 0x3d, 0xc4, 0x57, 0x92, 0x91, 0x69, 0x2e);
DEFINE_GUID(IID_IAudioClient, 0x1cb9ad4c, 0xdbfa, 0x4c32, 0xb1, 0x78, 0xc2, 0xf5, 0x68, 0xa7, 0x03, 0xb2);
DEFINE_GUID(IID_IAudioRenderClient, 0xf294acfc, 0x3146, 0x4483, 0xa7, 0xbf, 0xad, 0xdc, 0xa7, 0xc2, 0x60, 0xe2);

// DKWasapiBuffer/DKWasapiTrampoline/DKWasapiQueue and the DK_WASAPI_* sizing
// defines now live in dk_ffi_audio_windows_internal.h (included above).

// ---- small helpers ----------------------------------------------------------

static void push_filled_buffer(DKWasapiQueue* q, DKWasapiBuffer* buf) {
    int idx = (int)(buf - q->buffers);
    if (idx < 0 || idx >= DK_WASAPI_NUM_BUFFERS) return;
    EnterCriticalSection(&q->lock);
    buf->resampled_frames = 0;
    buf->resampled_offset = 0;
    int tail = (q->pending_head + q->pending_count) % DK_WASAPI_NUM_BUFFERS;
    q->pending[tail] = idx;
    q->pending_count++;
    LeaveCriticalSection(&q->lock);
    if (q->wake_event) SetEvent(q->wake_event);
}

// Linear-interpolation stereo resample from DK_WASAPI_SRC_RATE to dst_rate.
// Restarts phase at 0 for every call (slight discontinuity at buffer
// boundaries, acceptable quality trade-off for this milestone -- see file
// header comment). Returns frames written (capped by dst_capacity_frames).
static UINT32 resample_stereo_linear(
    const float* src, UINT32 src_frames, UINT32 src_rate,
    float* dst, UINT32 dst_capacity_frames, UINT32 dst_rate
) {
    if (src_rate == dst_rate) {
        UINT32 n = src_frames < dst_capacity_frames ? src_frames : dst_capacity_frames;
        memcpy(dst, src, (size_t)n * 2 * sizeof(float));
        return n;
    }
    double ratio = (double)src_rate / (double)dst_rate;
    double pos = 0.0;
    UINT32 out_n = 0;
    while (out_n < dst_capacity_frames) {
        UINT32 i0 = (UINT32)pos;
        if (i0 + 1 >= src_frames) break;
        double frac = pos - (double)i0;
        dst[out_n * 2 + 0] = (float)(src[i0 * 2 + 0] + (src[(i0 + 1) * 2 + 0] - src[i0 * 2 + 0]) * frac);
        dst[out_n * 2 + 1] = (float)(src[i0 * 2 + 1] + (src[(i0 + 1) * 2 + 1] - src[i0 * 2 + 1]) * frac);
        pos += ratio;
        out_n++;
    }
    return out_n;
}

// dk_wasapi_teardown_filter_graph/dk_wasapi_sync_rate/dk_wasapi_push_through_filter/
// dk_wasapi_drain_ring (pitch-preserving time-stretch via libavfilter atempo,
// see file header comment) are implemented in dk_ffi_audio_windows_timestretch.c
// now, split out to stay under AGENTS.md's 800-line cap -- prototypes in
// dk_ffi_audio_windows_internal.h (included above).

// Writes `frames` stereo samples (from buf->resampled starting at `offset`)
// into a WASAPI render-client buffer region, applying volume and converting
// to the engine's channel count / sample encoding.
static void write_frames_to_device(DKWasapiQueue* q, const float* stereo, UINT32 frames, BYTE* dst, float vol) {
    UINT16 ch = q->device_channels;
    if (ch < 1) ch = 1;
    if (q->device_is_float) {
        float* out = (float*)dst;
        for (UINT32 i = 0; i < frames; i++) {
            float l = stereo[i * 2 + 0] * vol;
            float r = stereo[i * 2 + 1] * vol;
            if (ch == 1) {
                out[i] = 0.5f * (l + r);
            } else {
                out[i * ch + 0] = l;
                out[i * ch + 1] = r;
                for (UINT16 c = 2; c < ch; c++) out[i * ch + c] = 0.0f;
            }
        }
    } else {
        int16_t* out = (int16_t*)dst;
        for (UINT32 i = 0; i < frames; i++) {
            float l = stereo[i * 2 + 0] * vol;
            float r = stereo[i * 2 + 1] * vol;
            float mono = 0.5f * (l + r);
            if (l > 1.0f) l = 1.0f; else if (l < -1.0f) l = -1.0f;
            if (r > 1.0f) r = 1.0f; else if (r < -1.0f) r = -1.0f;
            if (mono > 1.0f) mono = 1.0f; else if (mono < -1.0f) mono = -1.0f;
            if (ch == 1) {
                out[i] = (int16_t)(mono * 32767.0f);
            } else {
                out[i * ch + 0] = (int16_t)(l * 32767.0f);
                out[i * ch + 1] = (int16_t)(r * 32767.0f);
                for (UINT16 c = 2; c < ch; c++) out[i * ch + c] = 0;
            }
        }
    }
}

// Hands a drained buffer's ownership back to Rust for refilling (same
// callback AudioQueueOutputCallback invokes on macOS when a buffer finishes).
static void refill_buffer(DKWasapiQueue* q, DKWasapiBuffer* buf) {
    if (!q->trampoline || !q->trampoline->cb) return;
    q->trampoline->cb(q->trampoline->rust_ctx, (void*)q, (void*)buf, buf->data, DK_WASAPI_BUFFER_FLOATS);
}

// ---- render thread -----------------------------------------------------------

static DWORD WINAPI dk_wasapi_render_thread(LPVOID param) {
    DKWasapiQueue* q = (DKWasapiQueue*)param;
    HRESULT hr;
    WAVEFORMATEX* mix_format = NULL;
    bool com_inited = false;

    hr = CoInitializeEx(NULL, COINIT_MULTITHREADED);
    com_inited = (hr == S_OK || hr == S_FALSE);

    hr = CoCreateInstance(&CLSID_MMDeviceEnumerator, NULL, CLSCTX_ALL, &IID_IMMDeviceEnumerator, (void**)&q->enumerator);
    if (FAILED(hr)) goto setup_failed;

    hr = IMMDeviceEnumerator_GetDefaultAudioEndpoint(q->enumerator, eRender, eConsole, &q->device);
    if (FAILED(hr)) goto setup_failed;

    hr = IMMDevice_Activate(q->device, &IID_IAudioClient, CLSCTX_ALL, NULL, (void**)&q->client);
    if (FAILED(hr)) goto setup_failed;

    hr = IAudioClient_GetMixFormat(q->client, &mix_format);
    if (FAILED(hr) || !mix_format) goto setup_failed;

    q->device_rate = mix_format->nSamplesPerSec;
    q->device_channels = mix_format->nChannels;
    if (mix_format->wFormatTag == WAVE_FORMAT_IEEE_FLOAT) {
        q->device_is_float = true;
    } else if (mix_format->wFormatTag == WAVE_FORMAT_EXTENSIBLE) {
        WAVEFORMATEXTENSIBLE* ext = (WAVEFORMATEXTENSIBLE*)mix_format;
        q->device_is_float = IsEqualGUID(&ext->SubFormat, &KSDATAFORMAT_SUBTYPE_IEEE_FLOAT) ? true : false;
    } else {
        q->device_is_float = false; // treat anything else (WAVE_FORMAT_PCM, etc.) as 16-bit PCM int
    }
    if (q->device_rate == 0) q->device_rate = DK_WASAPI_SRC_RATE;
    if (q->device_channels == 0) q->device_channels = 2;

    {
        REFERENCE_TIME hns_buffer_duration = 200 * 10000; // 200ms, matches a comfortable multi-buffer cushion over our 4x~21ms chunks
        hr = IAudioClient_Initialize(q->client, AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_EVENTCALLBACK,
                                      hns_buffer_duration, 0, mix_format, NULL);
    }
    CoTaskMemFree(mix_format);
    mix_format = NULL;
    if (FAILED(hr)) goto setup_failed;

    q->wake_event = CreateEventW(NULL, FALSE, FALSE, NULL);
    if (!q->wake_event) goto setup_failed;
    hr = IAudioClient_SetEventHandle(q->client, q->wake_event);
    if (FAILED(hr)) goto setup_failed;

    hr = IAudioClient_GetService(q->client, &IID_IAudioRenderClient, (void**)&q->render_client);
    if (FAILED(hr)) goto setup_failed;

    hr = IAudioClient_GetBufferSize(q->client, &q->engine_buffer_frames);
    if (FAILED(hr)) goto setup_failed;

    // Prime the whole engine buffer with silence before the first Start(), so
    // there is no glitch/underrun race between Start() and the first real data.
    {
        BYTE* data = NULL;
        hr = IAudioRenderClient_GetBuffer(q->render_client, q->engine_buffer_frames, &data);
        if (SUCCEEDED(hr)) {
            IAudioRenderClient_ReleaseBuffer(q->render_client, q->engine_buffer_frames, AUDCLNT_BUFFERFLAGS_SILENT);
        }
    }

    InterlockedExchange(&q->setup_ok, 1);
    SetEvent(q->ready_event);

    // Main loop: wait for either a WASAPI buffer-ready signal, a manual wake
    // (new data pushed / a command issued), or the periodic timeout, then act
    // on any pending one-shot commands and drain as much pending PCM as the
    // engine currently has room for.
    for (;;) {
        DWORD wait_ms = (InterlockedCompareExchange(&q->started_flag, 0, 0) != 0) ? 200 : 2000;
        WaitForSingleObject(q->wake_event, wait_ms);
        if (InterlockedCompareExchange(&q->run_flag, 0, 0) == 0) break;

        if (InterlockedExchange(&q->cmd_dispose, 0) != 0) {
            InterlockedExchange(&q->run_flag, 0);
        }
        if (InterlockedExchange(&q->cmd_pause, 0) != 0) {
            if (InterlockedCompareExchange(&q->started_flag, 0, 0) != 0) {
                IAudioClient_Stop(q->client);
                InterlockedExchange(&q->started_flag, 0);
            }
        }
        if (InterlockedExchange(&q->cmd_reset, 0) != 0) {
            EnterCriticalSection(&q->lock);
            if (q->draining_idx >= 0) {
                DKWasapiBuffer* b = &q->buffers[q->draining_idx];
                b->resampled_frames = 0;
                b->resampled_offset = 0;
                q->draining_idx = -1;
                LeaveCriticalSection(&q->lock);
                refill_buffer(q, b);
                EnterCriticalSection(&q->lock);
            }
            while (q->pending_count > 0) {
                int idx = q->pending[q->pending_head];
                q->pending_head = (q->pending_head + 1) % DK_WASAPI_NUM_BUFFERS;
                q->pending_count--;
                DKWasapiBuffer* b = &q->buffers[idx];
                b->resampled_frames = 0;
                b->resampled_offset = 0;
                LeaveCriticalSection(&q->lock);
                refill_buffer(q, b);
                EnterCriticalSection(&q->lock);
            }
            LeaveCriticalSection(&q->lock);
        }
        dk_wasapi_sync_rate(q); // pick up any dk_plat_audio_set_rate change before this iteration's drain work

        if (InterlockedExchange(&q->cmd_start, 0) != 0) {
            if (InterlockedCompareExchange(&q->started_flag, 0, 0) == 0 &&
                InterlockedCompareExchange(&q->run_flag, 0, 0) != 0) {
                if (SUCCEEDED(IAudioClient_Start(q->client))) {
                    InterlockedExchange(&q->started_flag, 1);
                }
            }
        }
        if (InterlockedCompareExchange(&q->run_flag, 0, 0) == 0) break;
        if (InterlockedCompareExchange(&q->started_flag, 0, 0) == 0) continue;

        UINT32 padding = 0;
        if (FAILED(IAudioClient_GetCurrentPadding(q->client, &padding))) continue;
        UINT32 available = (q->engine_buffer_frames > padding) ? (q->engine_buffer_frames - padding) : 0;

        while (available > 0) {
            EnterCriticalSection(&q->lock);
            if (q->draining_idx < 0) {
                if (q->pending_count == 0) {
                    LeaveCriticalSection(&q->lock);
                    break;
                }
                int idx = q->pending[q->pending_head];
                q->pending_head = (q->pending_head + 1) % DK_WASAPI_NUM_BUFFERS;
                q->pending_count--;
                q->draining_idx = idx;
                LeaveCriticalSection(&q->lock);
                DKWasapiBuffer* b = &q->buffers[idx];
                if (q->filter_graph && q->applied_rate != 1.0f) {
                    // Pitch-preserving path: push this buffer's raw 48kHz source
                    // frames through atempo, then resample whatever stretch_ring
                    // already has available (possibly 0 the first few pops while
                    // atempo is still buffering internally -- see dk_wasapi_sync_rate).
                    dk_wasapi_push_through_filter(q, b->data, DK_WASAPI_BUFFER_FRAMES);
                    float stretched[DK_WASAPI_RESAMPLE_CAPACITY_FRAMES * 2];
                    UINT32 stretched_frames = dk_wasapi_drain_ring(q, stretched, DK_WASAPI_RESAMPLE_CAPACITY_FRAMES);
                    b->resampled_frames = stretched_frames > 0
                        ? resample_stereo_linear(stretched, stretched_frames, DK_WASAPI_SRC_RATE,
                                                  b->resampled, DK_WASAPI_RESAMPLE_CAPACITY_FRAMES, q->device_rate)
                        : 0;
                } else {
                    // Unmodified original path (rate == 1.0x, or filter graph was
                    // never built / failed to build): byte-for-byte what this file
                    // shipped with before pitch-preserving rate change existed.
                    b->resampled_frames = resample_stereo_linear(
                        b->data, DK_WASAPI_BUFFER_FRAMES, DK_WASAPI_SRC_RATE,
                        b->resampled, DK_WASAPI_RESAMPLE_CAPACITY_FRAMES, q->device_rate);
                }
                b->resampled_offset = 0;
                EnterCriticalSection(&q->lock);
            }
            DKWasapiBuffer* b = &q->buffers[q->draining_idx];
            UINT32 remaining = b->resampled_frames - b->resampled_offset;
            UINT32 chunk = remaining < available ? remaining : available;
            LeaveCriticalSection(&q->lock);

            if (chunk > 0) {
                BYTE* dst = NULL;
                if (FAILED(IAudioRenderClient_GetBuffer(q->render_client, chunk, &dst))) break;
                write_frames_to_device(q, &b->resampled[b->resampled_offset * 2], chunk, dst, q->volume);
                IAudioRenderClient_ReleaseBuffer(q->render_client, chunk, 0);
            }

            EnterCriticalSection(&q->lock);
            b->resampled_offset += chunk;
            available -= chunk;
            bool done = (b->resampled_offset >= b->resampled_frames);
            if (done) {
                q->draining_idx = -1;
            }
            LeaveCriticalSection(&q->lock);

            if (done) {
                InterlockedExchangeAdd64(&q->src_frames_consumed, DK_WASAPI_BUFFER_FRAMES);
                refill_buffer(q, b);
            }
            if (chunk == 0) break; // nothing more could be written this pass (engine buffer full)
        }
    }

    if (InterlockedCompareExchange(&q->started_flag, 0, 0) != 0) {
        IAudioClient_Stop(q->client);
    }
    if (q->render_client) { IAudioRenderClient_Release(q->render_client); q->render_client = NULL; }
    if (q->client) { IAudioClient_Release(q->client); q->client = NULL; }
    if (q->device) { IMMDevice_Release(q->device); q->device = NULL; }
    if (q->enumerator) { IMMDeviceEnumerator_Release(q->enumerator); q->enumerator = NULL; }
    if (com_inited) CoUninitialize();
    return 0;

setup_failed:
    if (mix_format) CoTaskMemFree(mix_format);
    InterlockedExchange(&q->setup_ok, -1);
    SetEvent(q->ready_event);
    if (q->render_client) { IAudioRenderClient_Release(q->render_client); q->render_client = NULL; }
    if (q->client) { IAudioClient_Release(q->client); q->client = NULL; }
    if (q->device) { IMMDevice_Release(q->device); q->device = NULL; }
    if (q->enumerator) { IMMDeviceEnumerator_Release(q->enumerator); q->enumerator = NULL; }
    if (com_inited) CoUninitialize();
    return 1;
}

// ---- dk_plat_audio_* PAL entry points ----------------------------------------

bool dk_plat_audio_create(
    DKShimAqCallbackFn cb,
    void* rust_ctx,
    float rate,
    float effective_vol,
    void** out_aq,
    void** out_trampoline,
    void* out_bufs[4],
    int32_t* out_pitch_status
) {
    // Windows now implements pitch-preserving rate via libavfilter atempo (see
    // file header comment); 0 matches noErr/success, same convention as
    // macOS's synchronous AudioQueueSetProperty/SetParameter result. The
    // graph itself is built lazily on the render thread (dk_wasapi_sync_rate),
    // seeded below with this `rate` as the initial pending_rate so a caller
    // that creates the queue already wanting a non-1.0x rate gets it applied
    // on the very first render-loop iteration, without a redundant explicit
    // dk_plat_audio_set_rate call.
    if (out_pitch_status) *out_pitch_status = 0;
    if (!out_aq || !out_trampoline || !out_bufs) return false;
    *out_aq = NULL;
    *out_trampoline = NULL;
    for (int i = 0; i < 4; i++) out_bufs[i] = NULL;

    DKWasapiQueue* q = (DKWasapiQueue*)calloc(1, sizeof(DKWasapiQueue));
    if (!q) return false;
    DKWasapiTrampoline* tr = (DKWasapiTrampoline*)calloc(1, sizeof(DKWasapiTrampoline));
    if (!tr) { free(q); return false; }
    tr->rust_ctx = rust_ctx;
    tr->cb = cb;
    q->trampoline = tr;
    q->volume = effective_vol;
    q->draining_idx = -1;
    q->run_flag = 1;
    q->pending_rate = rate;   // dk_wasapi_sync_rate applies this on the render thread's first iteration
    q->applied_rate = 1.0f;   // forces that first sync even if rate == 1.0 (no-op in that case: filter_graph stays NULL)
    InitializeCriticalSection(&q->lock);

    q->ready_event = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!q->ready_event) {
        DeleteCriticalSection(&q->lock);
        free(tr);
        free(q);
        return false;
    }

    q->thread = CreateThread(NULL, 0, dk_wasapi_render_thread, q, 0, &q->thread_id);
    if (!q->thread) {
        CloseHandle(q->ready_event);
        DeleteCriticalSection(&q->lock);
        free(tr);
        free(q);
        return false;
    }

    WaitForSingleObject(q->ready_event, 5000);
    CloseHandle(q->ready_event);
    q->ready_event = NULL;

    if (InterlockedCompareExchange(&q->setup_ok, 0, 0) != 1) {
        InterlockedExchange(&q->run_flag, 0);
        if (q->wake_event) SetEvent(q->wake_event);
        WaitForSingleObject(q->thread, 2000);
        CloseHandle(q->thread);
        if (q->wake_event) CloseHandle(q->wake_event);
        DeleteCriticalSection(&q->lock);
        free(tr);
        free(q);
        return false;
    }

    for (int i = 0; i < DK_WASAPI_NUM_BUFFERS; i++) out_bufs[i] = (void*)&q->buffers[i];
    *out_aq = (void*)q;
    *out_trampoline = (void*)tr;
    return true;
}

void dk_plat_audio_fill_and_enqueue(
    void* aq_raw,
    void* buf_raw,
    void (*fill_fn)(void* ctx, float* dst, uint32_t cap_floats),
    void* ctx
) {
    DKWasapiQueue* q = (DKWasapiQueue*)aq_raw;
    DKWasapiBuffer* buf = (DKWasapiBuffer*)buf_raw;
    if (!q || !buf || !fill_fn) return;
    fill_fn(ctx, buf->data, DK_WASAPI_BUFFER_FLOATS);
    push_filled_buffer(q, buf);
}

void dk_plat_audio_commit_and_enqueue(void* aq_raw, void* buf_raw) {
    DKWasapiQueue* q = (DKWasapiQueue*)aq_raw;
    DKWasapiBuffer* buf = (DKWasapiBuffer*)buf_raw;
    if (!q || !buf) return;
    push_filled_buffer(q, buf);
}

int32_t dk_plat_audio_prime_and_start(void* aq_raw) {
    DKWasapiQueue* q = (DKWasapiQueue*)aq_raw;
    if (!q) return -1;
    InterlockedExchange(&q->cmd_start, 1);
    if (q->wake_event) SetEvent(q->wake_event);
    return 0;
}

int32_t dk_plat_audio_start_only(void* aq_raw) {
    return dk_plat_audio_prime_and_start(aq_raw);
}

void dk_plat_audio_pause(void* aq_raw) {
    DKWasapiQueue* q = (DKWasapiQueue*)aq_raw;
    if (!q) return;
    InterlockedExchange(&q->cmd_pause, 1);
    if (q->wake_event) SetEvent(q->wake_event);
}

void dk_plat_audio_stop_reset(void* aq_raw) {
    DKWasapiQueue* q = (DKWasapiQueue*)aq_raw;
    if (!q) return;
    InterlockedExchange(&q->cmd_pause, 1);
    InterlockedExchange(&q->cmd_reset, 1);
    if (q->wake_event) SetEvent(q->wake_event);
}

void dk_plat_audio_reset_only(void* aq_raw) {
    DKWasapiQueue* q = (DKWasapiQueue*)aq_raw;
    if (!q) return;
    InterlockedExchange(&q->cmd_reset, 1);
    if (q->wake_event) SetEvent(q->wake_event);
}

void dk_plat_audio_stop_dispose(void** aq_ptr, void** trampoline_ptr) {
    if (!aq_ptr || !*aq_ptr) {
        if (trampoline_ptr) *trampoline_ptr = NULL;
        return;
    }
    DKWasapiQueue* q = (DKWasapiQueue*)(*aq_ptr);
    InterlockedExchange(&q->cmd_dispose, 1);
    if (q->wake_event) SetEvent(q->wake_event);
    if (q->thread) {
        WaitForSingleObject(q->thread, 3000);
        CloseHandle(q->thread);
    }
    if (q->wake_event) CloseHandle(q->wake_event);
    dk_wasapi_teardown_filter_graph(q); // safe to call even if the graph was never built (filter_graph == NULL)
    DeleteCriticalSection(&q->lock);
    *aq_ptr = NULL;
    if (trampoline_ptr && *trampoline_ptr) {
        free(*trampoline_ptr);
        *trampoline_ptr = NULL;
    }
    free(q);
}

int32_t dk_plat_audio_set_rate(void* aq_raw, float rate) {
    DKWasapiQueue* q = (DKWasapiQueue*)aq_raw;
    if (!q) return -1;
    q->pending_rate = rate; // plain aligned store; dk_wasapi_sync_rate picks this up on the render thread next iteration (async, same "entry point sets a value, render thread acts on it" pattern as cmd_start/cmd_pause/cmd_reset/cmd_dispose above)
    if (q->wake_event) SetEvent(q->wake_event);
    return 0;
}

void dk_plat_audio_set_volume(void* aq_raw, float vol) {
    DKWasapiQueue* q = (DKWasapiQueue*)aq_raw;
    if (q) q->volume = vol;
}

bool dk_plat_audio_get_sample_time(void* aq_raw, int64_t* out_sample_time) {
    DKWasapiQueue* q = (DKWasapiQueue*)aq_raw;
    if (!q || !out_sample_time) return false;
    *out_sample_time = (int64_t)InterlockedCompareExchange64(&q->src_frames_consumed, 0, 0);
    return true;
}

#endif // !defined(__APPLE__)
