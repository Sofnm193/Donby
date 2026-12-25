// Pitch-preserving time-stretch (macOS AudioQueue's kAudioQueueProperty_EnableTimePitch
// equivalent) for the Windows WASAPI PAL, via libavfilter's `atempo` filter.
// Split out of dk_ffi_audio_windows.c to stay under AGENTS.md's 800-line cap
// (zero behavior change vs. keeping this inline there), same precedent as
// dk_ffi_video_frame.c/dk_ffi_video_thumbnail.c being split out of
// dk_ffi_video.c. See dk_ffi_audio_windows.c's file header comment for the
// overall design, and docs/agent/local/SPIKE3_AUDIO_CLOCK_TIMESTRETCH_NOTES.md
// / ADR-008 decision point 6 for why atempo (not a hand-written WSOLA/
// phase-vocoder implementation).
//
// Everything in this file runs ONLY on dk_ffi_audio_windows.c's dedicated
// render thread (dk_wasapi_render_thread calls dk_wasapi_sync_rate once per
// iteration and dk_wasapi_push_through_filter/dk_wasapi_drain_ring in its
// per-buffer drain loop; dk_plat_audio_stop_dispose calls
// dk_wasapi_teardown_filter_graph after that thread has already been
// joined) -- so filter_graph/buffersrc_ctx/buffersink_ctx/stretch_ring* on
// DKWasapiQueue never need locking.

#include "dk_ffi_audio_windows_internal.h"

#if !defined(__APPLE__)

#include <string.h>

#define DK_WASAPI_STRETCH_TEMPO_MIN 0.25
#define DK_WASAPI_STRETCH_TEMPO_MAX 4.0

void dk_wasapi_teardown_filter_graph(DKWasapiQueue* q) {
    if (q->filter_graph) {
        avfilter_graph_free(&q->filter_graph);
    }
    q->buffersrc_ctx = NULL;
    q->buffersink_ctx = NULL;
    q->stretch_ring_head = 0;
    q->stretch_ring_count = 0;
}

static double dk_wasapi_clamp_tempo(float rate) {
    double clamped = (double)rate;
    if (clamped < DK_WASAPI_STRETCH_TEMPO_MIN) clamped = DK_WASAPI_STRETCH_TEMPO_MIN;
    if (clamped > DK_WASAPI_STRETCH_TEMPO_MAX) clamped = DK_WASAPI_STRETCH_TEMPO_MAX;
    return clamped;
}

// Builds an "abuffer -> atempo=<rate> -> abuffersink" graph for
// 48kHz/stereo/float32 (DK_WASAPI_SRC_RATE, the fixed source format
// documented in dk_ffi_audio_windows.c's file header). Returns false on any
// failure, in which case the caller must fall back to the unmodified
// rate==1.0 drain path in dk_ffi_audio_windows.c (never corrupt audio just
// because time-stretch setup failed).
static bool dk_wasapi_build_filter_graph(DKWasapiQueue* q, float rate) {
    dk_wasapi_teardown_filter_graph(q);

    AVFilterGraph* graph = avfilter_graph_alloc();
    if (!graph) return false;

    const AVFilter* abuffer = avfilter_get_by_name("abuffer");
    const AVFilter* atempo = avfilter_get_by_name("atempo");
    const AVFilter* abuffersink = avfilter_get_by_name("abuffersink");
    if (!abuffer || !atempo || !abuffersink) {
        avfilter_graph_free(&graph);
        return false;
    }

    char src_args[256];
    snprintf(src_args, sizeof(src_args),
             "time_base=1/%d:sample_rate=%d:sample_fmt=flt:channel_layout=stereo",
             DK_WASAPI_SRC_RATE, DK_WASAPI_SRC_RATE);
    AVFilterContext* src_ctx = NULL;
    if (avfilter_graph_create_filter(&src_ctx, abuffer, "dk_src", src_args, NULL, graph) < 0) {
        avfilter_graph_free(&graph);
        return false;
    }

    char tempo_args[32];
    snprintf(tempo_args, sizeof(tempo_args), "%.6f", dk_wasapi_clamp_tempo(rate));
    AVFilterContext* atempo_ctx = NULL;
    if (avfilter_graph_create_filter(&atempo_ctx, atempo, "dk_atempo", tempo_args, NULL, graph) < 0) {
        avfilter_graph_free(&graph);
        return false;
    }

    AVFilterContext* sink_ctx = NULL;
    if (avfilter_graph_create_filter(&sink_ctx, abuffersink, "dk_sink", NULL, NULL, graph) < 0) {
        avfilter_graph_free(&graph);
        return false;
    }

    if (avfilter_link(src_ctx, 0, atempo_ctx, 0) < 0 ||
        avfilter_link(atempo_ctx, 0, sink_ctx, 0) < 0 ||
        avfilter_graph_config(graph, NULL) < 0) {
        avfilter_graph_free(&graph);
        return false;
    }

    q->filter_graph = graph;
    q->buffersrc_ctx = src_ctx;
    q->buffersink_ctx = sink_ctx;
    q->stretch_ring_head = 0;
    q->stretch_ring_count = 0;
    return true;
}

// Live "tempo" parameter update on an already-built graph -- no rebuild, no
// dropped internal WSOLA state (SPIKE3: avfilter_graph_send_command is the
// documented mechanism for this).
static bool dk_wasapi_send_tempo(DKWasapiQueue* q, float rate) {
    if (!q->filter_graph) return false;
    char val[32];
    snprintf(val, sizeof(val), "%.6f", dk_wasapi_clamp_tempo(rate));
    char resp[128];
    return avfilter_graph_send_command(q->filter_graph, "dk_atempo", "tempo", val, resp, sizeof(resp), 0) >= 0;
}

// Polled once per render-loop iteration to pick up a rate change requested
// from any thread via dk_plat_audio_set_rate's q->pending_rate store. Lazily
// builds the filter graph the first time a non-1.0x rate is actually
// requested; while rate has been and remains 1.0x, filter_graph stays NULL
// for the whole session and this is a single float comparison per iteration.
// Known limitation (noted, not blocking -- SPIKE3 flagged dynamic rate
// changes as a real-implementation detail, not an architecture risk): if
// rate changes back to 1.0x mid-stream while the graph still holds buffered
// internal WSOLA state, that small amount of buffered audio (well under
// 100ms) is dropped rather than drained, matching the trade-off already
// accepted in dk_ffi_audio_windows.c's push_filled_buffer phase-discontinuity
// comment.
void dk_wasapi_sync_rate(DKWasapiQueue* q) {
    float want = q->pending_rate; // plain aligned load, see field comment
    if (want == q->applied_rate) return;
    if (!q->filter_graph) {
        if (want != 1.0f) {
            dk_wasapi_build_filter_graph(q, want); // best-effort; on failure filter_graph stays NULL and the rate==1.0 drain path keeps playing at normal speed instead of crashing
        }
    } else {
        dk_wasapi_send_tempo(q, want);
    }
    q->applied_rate = want;
}

// Pushes `src_frames` of 48kHz/stereo/float32 source PCM into the atempo
// graph and drains every frame it is willing to give back right now into
// stretch_ring (saturating: oldest buffered audio is dropped rather than
// overflowing the ring, which should only happen with `rate` pinned at one
// of DK_WASAPI_STRETCH_TEMPO_MIN/MAX's extremes for a sustained period).
void dk_wasapi_push_through_filter(DKWasapiQueue* q, const float* src, UINT32 src_frames) {
    AVFrame* frame = av_frame_alloc();
    if (!frame) return;
    frame->sample_rate = DK_WASAPI_SRC_RATE;
    frame->format = AV_SAMPLE_FMT_FLT;
    av_channel_layout_default(&frame->ch_layout, 2);
    frame->nb_samples = (int)src_frames;
    if (av_frame_get_buffer(frame, 0) < 0) {
        av_frame_free(&frame);
        return;
    }
    memcpy(frame->data[0], src, (size_t)src_frames * 2 * sizeof(float));

    int add_rc = av_buffersrc_add_frame(q->buffersrc_ctx, frame);
    av_frame_free(&frame);
    if (add_rc < 0) return;

    AVFrame* out = av_frame_alloc();
    if (!out) return;
    for (;;) {
        int rc = av_buffersink_get_frame(q->buffersink_ctx, out);
        if (rc < 0) break; // AVERROR(EAGAIN) (needs more input) or AVERROR_EOF -- nothing more available right now
        UINT32 n = (UINT32)out->nb_samples;
        const float* data = (const float*)out->data[0];
        for (UINT32 i = 0; i < n; i++) {
            if (q->stretch_ring_count >= DK_WASAPI_STRETCH_RING_FRAMES) {
                q->stretch_ring_head = (q->stretch_ring_head + 1) % DK_WASAPI_STRETCH_RING_FRAMES;
                q->stretch_ring_count--;
            }
            UINT32 tail = (q->stretch_ring_head + q->stretch_ring_count) % DK_WASAPI_STRETCH_RING_FRAMES;
            q->stretch_ring[tail * 2 + 0] = data[i * 2 + 0];
            q->stretch_ring[tail * 2 + 1] = data[i * 2 + 1];
            q->stretch_ring_count++;
        }
        av_frame_unref(out);
    }
    av_frame_free(&out);
}

// Drains up to `want_frames` from stretch_ring into a linear scratch buffer
// (ring wraparound makes the ring itself unusable as resample_stereo_linear's
// direct input, back in dk_ffi_audio_windows.c). Returns frames actually
// drained (<= want_frames).
UINT32 dk_wasapi_drain_ring(DKWasapiQueue* q, float* dst, UINT32 want_frames) {
    UINT32 n = q->stretch_ring_count < want_frames ? q->stretch_ring_count : want_frames;
    for (UINT32 i = 0; i < n; i++) {
        UINT32 idx = (q->stretch_ring_head + i) % DK_WASAPI_STRETCH_RING_FRAMES;
        dst[i * 2 + 0] = q->stretch_ring[idx * 2 + 0];
        dst[i * 2 + 1] = q->stretch_ring[idx * 2 + 1];
    }
    q->stretch_ring_head = (q->stretch_ring_head + n) % DK_WASAPI_STRETCH_RING_FRAMES;
    q->stretch_ring_count -= n;
    return n;
}

#endif // !defined(__APPLE__)
