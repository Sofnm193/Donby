// Real subtitle-RENDERING end-to-end smoke test for the Windows port.
//
// Unlike scripts/windows_ci/test_cli_playback.c (which only proves real
// demux->decode->frame-output), and unlike docs/agent/local/
// SPIKE5_LIBASS_WINDOWS_NOTES.md (which only proved libass links and
// ass_library_init()/ass_renderer_init() succeed in isolation), this
// program proves that an externally loaded .ass subtitle cue is actually
// RASTERIZED INTO VISIBLE PIXELS by libass's DirectWrite font path, inside
// a real Donby player session, on real Windows CI.
//
// Flow: dk_player_create -> dk_player_open_with_tracks (hw_decode=false,
// same software CPU_NV12 path as test_cli_playback.c) ->
// dk_player_set_subtitle_viewport (viewport == video dimensions, no
// margins) -> dk_player_set_subtitle_style (sane explicit defaults) ->
// dk_player_load_external_subtitle (one ASS Dialogue cue covering a known
// time window, PlayResX/Y matching the video) -> dk_player_play -> poll
// dk_player_get_state/dk_player_acquire_frame/dk_frame_get_desc (same
// validation as test_cli_playback.c) AND, every iteration, call
// dk_player_sync_subtitle_rgba(player, pts, ...) and inspect the RGBA
// buffer handed to the callback: count pixels with alpha > 0.
//
// Pass criteria (both must hold -- "it linked" is not enough):
//   1. At least one call with pts inside the cue window produced a frame
//      with more than MIN_NONZERO_ALPHA_PIXELS pixels of alpha > 0 --
//      i.e. libass actually rasterized glyphs for real on this runner.
//   2. No call with pts clearly outside the cue window (more than
//      WINDOW_MARGIN_SEC before/after it) produced any non-transparent
//      pixel -- rules out a stuck/garbage buffer that always reports
//      "rendered" regardless of timing.
//
// Usage: test_subtitle_rendering.exe <path-to-media-file>

#include <stdio.h>
#include <stdint.h>
#include <stdbool.h>
#include <string.h>
#include <windows.h>
#include "donby_kernel.h"

#define TIMEOUT_MS 30000
#define POLL_SLEEP_MS 15

#define VIDEO_W 320
#define VIDEO_H 240

#define CUE_START_SEC 1.0
#define CUE_END_SEC 3.0
#define WINDOW_MARGIN_SEC 0.3
#define MIN_NONZERO_ALPHA_PIXELS 50

static const char* ASS_CONTENT =
    "[Script Info]\n"
    "ScriptType: v4.00+\n"
    "PlayResX: 320\n"
    "PlayResY: 240\n"
    "\n"
    "[V4+ Styles]\n"
    "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\n"
    "Style: Default,Arial,28,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,0,2,10,10,10,1\n"
    "\n"
    "[Events]\n"
    "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n"
    "Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,SUBTITLE RENDER TEST\n";

static void log_cb(int level, const char* message) {
    fprintf(stderr, "[dk log %d] %s\n", level, message ? message : "(null)");
}

static const char* state_name(DKPlayerState s) {
    switch (s) {
        case DK_STATE_IDLE: return "IDLE";
        case DK_STATE_OPENING: return "OPENING";
        case DK_STATE_BUFFERING: return "BUFFERING";
        case DK_STATE_PLAYING: return "PLAYING";
        case DK_STATE_PAUSED: return "PAUSED";
        case DK_STATE_ENDED: return "ENDED";
        case DK_STATE_ERROR: return "ERROR";
        default: return "UNKNOWN";
    }
}

typedef struct {
    double window_start;
    double window_end;
    double margin;
    double pts_for_this_call;
    bool during_window_nonzero_seen;
    bool outside_window_any_nonzero;
    int32_t max_nonzero_during_window;
    int32_t last_nonzero_count;
    int32_t callback_fire_count;
} SubtitleCheckCtx;

static void subtitle_rgba_cb(const uint8_t* rgba, int32_t width, int32_t height, uint64_t serial, void* context) {
    (void)serial;
    SubtitleCheckCtx* ctx = (SubtitleCheckCtx*)context;
    ctx->callback_fire_count++;

    if (!rgba || width <= 0 || height <= 0) {
        ctx->last_nonzero_count = 0;
        return;
    }

    int64_t nonzero = 0;
    int64_t total_pixels = (int64_t)width * (int64_t)height;
    for (int64_t i = 0; i < total_pixels; i++) {
        uint8_t alpha = rgba[i * 4 + 3];
        if (alpha > 0) nonzero++;
    }
    ctx->last_nonzero_count = (int32_t)nonzero;

    double pts = ctx->pts_for_this_call;
    bool in_window = (pts >= ctx->window_start && pts <= ctx->window_end);
    bool clearly_outside = (pts < ctx->window_start - ctx->margin) || (pts > ctx->window_end + ctx->margin);

    if (in_window && nonzero > 0) {
        ctx->during_window_nonzero_seen = true;
        if ((int32_t)nonzero > ctx->max_nonzero_during_window) {
            ctx->max_nonzero_during_window = (int32_t)nonzero;
        }
    }
    if (clearly_outside && nonzero > 0) {
        ctx->outside_window_any_nonzero = true;
        fprintf(stderr, "WARNING: non-transparent pixels (%lld) seen outside cue window at pts=%.3f\n",
                (long long)nonzero, pts);
    }
}

int main(int argc, char** argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: %s <path-to-media-file>\n", argv[0]);
        return 2;
    }
    const char* media_path = argv[1];

    dk_set_log_callback(log_cb);

    DKPlayer* player = dk_player_create();
    if (!player) {
        fprintf(stderr, "dk_player_create() returned NULL\n");
        return 1;
    }

    int open_rc = dk_player_open_with_tracks(
        player, media_path, NULL, 0.0, /*hw_decode=*/false, -1, -1);
    if (open_rc != 0) {
        char err_buf[512];
        err_buf[0] = 0;
        dk_player_copy_last_open_error(player, err_buf, (int32_t)sizeof(err_buf));
        fprintf(stderr, "dk_player_open_with_tracks(%s) failed: rc=%d err=%s\n",
                media_path, open_rc, err_buf);
        dk_player_destroy(player);
        return 1;
    }

    dk_player_set_subtitle_viewport(player, VIDEO_W, VIDEO_H, VIDEO_W, VIDEO_H, 0, 0, 0, 0);

    DKSubtitleStyleConfig style_cfg;
    memset(&style_cfg, 0, sizeof(style_cfg));
    style_cfg.scale = 1.0f;
    style_cfg.border_width = 1.0f;
    style_cfg.vertical_pos_percent = 90.0f;
    style_cfg.primary_delay_sec = 0.0;
    style_cfg.secondary_delay_sec = 0.0;
    style_cfg.text_transform = 0;
    style_cfg.override_ass_style = false;
    style_cfg.forced_only = false;
    style_cfg.unify_pingfang_font = false;
    style_cfg.enhance_secondary_yellow = false;
    style_cfg.secondary_scale = 0.80f;
    style_cfg.dual_gap_px = 10.0f;
    style_cfg.primary_on_top = true;
    style_cfg.dual_layout_mode = 0;
    style_cfg.dual_anchor_mode = 0;
    dk_player_set_subtitle_style(player, &style_cfg);

    dk_player_load_external_subtitle(player, ASS_CONTENT, /*is_ass=*/true);

    dk_player_play(player);

    SubtitleCheckCtx sub_ctx;
    memset(&sub_ctx, 0, sizeof(sub_ctx));
    sub_ctx.window_start = CUE_START_SEC;
    sub_ctx.window_end = CUE_END_SEC;
    sub_ctx.margin = WINDOW_MARGIN_SEC;

    DWORD start_tick = GetTickCount();
    int32_t frame_count = 0;
    int32_t bad_frame_count = 0;
    uint64_t iteration = 0;
    DKPlayerState final_state = DK_STATE_IDLE;
    bool timed_out = false;

    for (;;) {
        DKPlayerState st = dk_player_get_state(player);
        final_state = st;

        if (st == DK_STATE_ERROR) {
            char err_buf[512];
            err_buf[0] = 0;
            dk_player_copy_last_open_error(player, err_buf, (int32_t)sizeof(err_buf));
            fprintf(stderr, "player entered DK_STATE_ERROR after %d frame(s): %s\n",
                    frame_count, err_buf);
            break;
        }
        if (st == DK_STATE_ENDED) {
            break;
        }
        if (GetTickCount() - start_tick > TIMEOUT_MS) {
            timed_out = true;
            fprintf(stderr, "timed out after %d ms, state=%s, frames=%d\n",
                    TIMEOUT_MS, state_name(st), frame_count);
            break;
        }

        double pts = 0.0;
        DKGpuColorUniforms color;
        memset(&color, 0, sizeof(color));
        DKNativeFrameRef frame = dk_player_acquire_frame(player, &pts, &color);
        if (frame) {
            DKFrameDesc desc;
            memset(&desc, 0, sizeof(desc));
            if (dk_frame_get_desc(frame, &desc) &&
                desc.width > 0 && desc.height > 0 &&
                (desc.kind == DK_FRAME_CPU_NV12 || desc.kind == DK_FRAME_CPU_P010) &&
                desc.planes[0] != NULL) {
                frame_count++;
                if (frame_count == 1 || frame_count % 10 == 0) {
                    fprintf(stderr, "frame #%d: kind=%d %dx%d pts=%.3f state=%s\n",
                            frame_count, desc.kind, desc.width, desc.height, pts,
                            state_name(st));
                }
            } else {
                bad_frame_count++;
                fprintf(stderr, "acquired frame #%d failed validation (kind=%d %dx%d plane0=%p)\n",
                        frame_count + bad_frame_count, desc.kind, desc.width, desc.height,
                        (void*)desc.planes[0]);
            }
            dk_frame_release(frame);
        }

        double sub_pts = dk_player_get_position(player);
        sub_ctx.pts_for_this_call = sub_pts;
        uint64_t fake_last_serial = (uint64_t)0xFFFFFFFFFFFFFFFFULL - iteration;
        dk_player_sync_subtitle_rgba(player, sub_pts, VIDEO_W, VIDEO_H, fake_last_serial, subtitle_rgba_cb, &sub_ctx);
        iteration++;

        if (iteration % 10 == 0) {
            fprintf(stderr, "subtitle check @ pts=%.3f: nonzero_alpha_pixels=%d\n", sub_pts, sub_ctx.last_nonzero_count);
        }

        Sleep(POLL_SLEEP_MS);
    }

    double position = dk_player_get_position(player);
    double duration = dk_player_get_duration(player);
    fprintf(stderr, "final: state=%s frames=%d bad_frames=%d position=%.3f duration=%.3f timed_out=%d\n",
            state_name(final_state), frame_count, bad_frame_count, position, duration,
            timed_out ? 1 : 0);
    fprintf(stderr, "subtitle: callback_fire_count=%d during_window_nonzero_seen=%d max_nonzero_during_window=%d outside_window_any_nonzero=%d\n",
            sub_ctx.callback_fire_count, sub_ctx.during_window_nonzero_seen ? 1 : 0,
            sub_ctx.max_nonzero_during_window, sub_ctx.outside_window_any_nonzero ? 1 : 0);

    dk_player_close(player);
    dk_player_destroy(player);

    bool playback_ok = !timed_out && final_state == DK_STATE_ENDED && frame_count > 0 && bad_frame_count == 0;
    bool subtitle_ok = sub_ctx.during_window_nonzero_seen
        && !sub_ctx.outside_window_any_nonzero
        && sub_ctx.max_nonzero_during_window > MIN_NONZERO_ALPHA_PIXELS;

    if (!playback_ok) {
        fprintf(stderr, "subtitle rendering smoke test FAILED (playback did not complete cleanly)\n");
        return 1;
    }
    if (!subtitle_ok) {
        fprintf(stderr, "subtitle rendering smoke test FAILED (libass did not rasterize the expected visible pixels in the cue window, or rendered outside it)\n");
        return 1;
    }

    printf("subtitle rendering smoke test OK (frames=%d duration=%.3f max_nonzero_during_window=%d)\n",
           frame_count, duration, sub_ctx.max_nonzero_during_window);
    return 0;
}
