// test_dvd_video_ts_playback.c
//
// Real end-to-end DVD VIDEO_TS playback smoke test for the Windows port
// (SPIKE4_BLURAY_DVD_WINDOWS_NOTES.md's open item #2: "linked clean" is not
// the same as "actually opened a disc and demuxed real data").
//
// Unlike scripts/windows_ci/test_full_kernel_link.c (link-only) and the
// windows-disc-smoke.yml compile-only CRT check, this drives the SAME public
// DKPlayer API scripts/windows_ci/test_cli_playback.c uses against a regular
// media file -- except the path given here is a VIDEO_TS folder (or a disc
// root directory containing one). dk_shim_open_format() (dk_ffi_shim.c)
// calls dk_disc_should_open() on every local-file open and, for a path that
// classifies as DK_LOCAL_VIDEO_TS (Sources/DonbyKernelC/dk_ffi_disc.c's
// dk_disc_classify_local_path), routes into dk_disc_open_dvd_dir()
// (dk_ffi_disc_dvd.c): it scans the folder for VTS_XX_Y.VOB parts, picks the
// titleset with the largest total byte count, concatenates its parts into
// one logical stream, and hands that to FFmpeg's "mpeg" (MPEG-PS) demuxer
// via custom AVIO. No UDF/ISO image, no IFO navigation parsing -- this is
// the plain-folder path, by design the simpler of the two DK_LOCAL_* disc
// cases (the other being DK_LOCAL_ISO / DK_LOCAL_BDMV, which route through
// libbluray's bd_open_disc()).
//
// This test does NOT prove ISO or BDMV opening -- only that a real VIDEO_TS
// folder with a real MPEG-PS-encoded VOB is found, demuxed, decoded, and
// produces real video frames, exactly like test_cli_playback.c does for a
// normal file.
//
// Usage: test_dvd_video_ts_playback.exe <path-to-VIDEO_TS-folder-or-disc-root>
// Exit 0 + prints "dvd video_ts playback smoke test OK" only if at least one
// valid video frame was acquired AND the player reached DK_STATE_ENDED (not
// stuck, not errored, not timed out).

#include <stdio.h>
#include <stdbool.h>
#include <string.h>
#include <windows.h>
#include "donby_kernel.h"

#define TIMEOUT_MS 30000
#define POLL_SLEEP_MS 15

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

int main(int argc, char** argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: %s <path-to-VIDEO_TS-folder-or-disc-root>\n", argv[0]);
        return 2;
    }
    const char* disc_path = argv[1];

    dk_set_log_callback(log_cb);

    DKPlayer* player = dk_player_create();
    if (!player) {
        fprintf(stderr, "dk_player_create() returned NULL\n");
        return 1;
    }

    // hw_decode = false: same reasoning as test_cli_playback.c -- forces the
    // Windows software CPU_NV12/CPU_P010 decode path, the only Windows
    // frame-producing path wired up today.
    int open_rc = dk_player_open_with_tracks(
        player, disc_path, NULL, 0.0, /*hw_decode=*/false, -1, -1);
    if (open_rc != 0) {
        char err_buf[512];
        err_buf[0] = 0;
        dk_player_copy_last_open_error(player, err_buf, (int32_t)sizeof(err_buf));
        fprintf(stderr, "dk_player_open_with_tracks(%s) failed: rc=%d err=%s\n",
                disc_path, open_rc, err_buf);
        dk_player_destroy(player);
        return 1;
    }

    dk_player_play(player);

    DWORD start_tick = GetTickCount();
    int32_t frame_count = 0;
    int32_t bad_frame_count = 0;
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

        Sleep(POLL_SLEEP_MS);
    }

    double position = dk_player_get_position(player);
    double duration = dk_player_get_duration(player);
    fprintf(stderr, "final: state=%s frames=%d bad_frames=%d position=%.3f duration=%.3f timed_out=%d\n",
            state_name(final_state), frame_count, bad_frame_count, position, duration,
            timed_out ? 1 : 0);

    dk_player_close(player);
    dk_player_destroy(player);

    bool ok = !timed_out && final_state == DK_STATE_ENDED && frame_count > 0 && bad_frame_count == 0;
    if (!ok) {
        fprintf(stderr, "dvd video_ts playback smoke test FAILED\n");
        return 1;
    }

    printf("dvd video_ts playback smoke test OK (frames=%d duration=%.3f)\n", frame_count, duration);
    return 0;
}
