/*
 * Headless audio-only playback harness for the DONBY_CLOCK_PROBE measurement (macOS).
 *
 * Drives the real kernel (KernelRust + DonbyKernelC) through the public dk_player_* ABI:
 * opens an audio-only file, plays it, switches playback rate on a fixed schedule, and polls
 * dk_player_get_position() (get_master_clock -> get_audio_clock) every 10 ms so the probe
 * emits DKClockProbe lines. Prints one DKHarness tick per second with the clock rate it sees.
 * With no video stream, try_start_audio_queue_if_ready never waits on the video queue.
 *
 * Usage: clock_probe_harness <absolute-media-path> [rate:seconds ...]
 * Exit codes: 0 schedule completed, 3 open failed, 4 never reached PLAYING,
 *             5 playback ended or errored early, 64 bad arguments, 70 dk_player_create failed.
 */
#include "donby_kernel.h"

#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define MAX_SEGMENTS 16
#define POLL_US 10000
#define TICK_S 1.0
#define PLAY_WAIT_S 20.0

typedef struct {
    float rate;
    double seconds;
} Segment;

static pthread_mutex_t g_out_mtx = PTHREAD_MUTEX_INITIALIZER;
static double g_t0 = 0.0;

static double now_s(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static void emit_line(const char* tag, const char* text) {
    size_t n = strlen(text);
    pthread_mutex_lock(&g_out_mtx);
    fprintf(stdout, "[%9.3f] %s %s", now_s() - g_t0, tag, text);
    if (n == 0 || text[n - 1] != '\n') fputc('\n', stdout);
    fflush(stdout);
    pthread_mutex_unlock(&g_out_mtx);
}

static void kernel_log(int level, const char* message) {
    char tag[8];
    if (!message) return;
    snprintf(tag, sizeof(tag), "L%d", level);
    emit_line(tag, message);
}

static void harness_log(const char* fmt, ...) {
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    emit_line("H", buf);
}

static int parse_segment(const char* s, Segment* out) {
    char* end = NULL;
    double rate = strtod(s, &end);
    if (!end || *end != ':') return 0;
    double secs = strtod(end + 1, &end);
    if (!end || *end != '\0') return 0;
    if (rate < 0.25 || rate > 4.0 || secs <= 0.0 || secs > 600.0) return 0;
    out->rate = (float)rate;
    out->seconds = secs;
    return 1;
}

static const char* state_name(DKPlayerState st) {
    switch (st) {
        case DK_STATE_IDLE: return "idle";
        case DK_STATE_OPENING: return "opening";
        case DK_STATE_BUFFERING: return "buffering";
        case DK_STATE_PLAYING: return "playing";
        case DK_STATE_PAUSED: return "paused";
        case DK_STATE_ENDED: return "ended";
        case DK_STATE_ERROR: return "error";
    }
    return "unknown";
}

/* Polls the clock for seg->seconds, printing one tick per second. Returns 0, or 5 when playback stops. */
static int run_segment(DKPlayer* p, int idx, const Segment* seg) {
    double start = now_s();
    double tick_wall = start;
    double tick_pos = dk_player_get_position(p);
    harness_log("DKHarness segment idx=%d rate=%.2f seconds=%.1f pos=%.3f", idx, seg->rate, seg->seconds, tick_pos);
    while (now_s() - start < seg->seconds) {
        usleep(POLL_US);
        double pos = dk_player_get_position(p);
        double t = now_s();
        DKPlayerState st = dk_player_get_state(p);
        if (st == DK_STATE_ENDED || st == DK_STATE_ERROR) {
            harness_log("DKHarness stopped idx=%d state=%s pos=%.3f", idx, state_name(st), pos);
            return 5;
        }
        if (t - tick_wall >= TICK_S) {
            double d_wall = t - tick_wall;
            double d_pos = pos - tick_pos;
            double pos_per_s = d_pos / d_wall;
            harness_log(
                "DKHarness tick seg=%d rate=%.2f d_wall=%.3f d_pos=%.3f pos_per_s=%.3f pos_ratio=%.3f pos=%.3f buffered=%.2f state=%s",
                idx, seg->rate, d_wall, d_pos, pos_per_s, pos_per_s / seg->rate, pos,
                dk_player_get_buffered_duration(p), state_name(st));
            tick_wall = t;
            tick_pos = pos;
        }
    }
    return 0;
}

int main(int argc, char** argv) {
    static const char* defaults[] = {"1.0:20", "2.0:20", "0.5:20", "1.0:10"};
    Segment segs[MAX_SEGMENTS];
    int nseg = 0;

    if (argc < 2 || argv[1][0] != '/') {
        fprintf(stderr, "usage: %s <absolute-media-path> [rate:seconds ...]\n", argv[0]);
        return 64;
    }
    if (argc > 2) {
        for (int i = 2; i < argc; i++) {
            if (nseg >= MAX_SEGMENTS || !parse_segment(argv[i], &segs[nseg])) {
                fprintf(stderr, "bad segment '%s' (expected rate:seconds, rate 0.25..4, at most %d segments)\n", argv[i], MAX_SEGMENTS);
                return 64;
            }
            nseg++;
        }
    } else {
        for (size_t i = 0; i < sizeof(defaults) / sizeof(defaults[0]); i++) {
            parse_segment(defaults[i], &segs[nseg++]);
        }
    }

    g_t0 = now_s();
    dk_set_log_callback(kernel_log);
    DKPlayer* p = dk_player_create();
    if (!p) {
        harness_log("DKHarness create_failed");
        return 70;
    }

    harness_log("DKHarness open path=%s segments=%d", argv[1], nseg);
    int rc = dk_player_open_with_tracks(p, argv[1], NULL, 0.0, false, -1, -1);
    if (rc != 0) {
        char err[512] = {0};
        dk_player_copy_last_open_error(p, err, (int32_t)sizeof(err));
        harness_log("DKHarness open_failed rc=%d error=%s", rc, err[0] ? err : "-");
        dk_player_destroy(p);
        return 3;
    }
    harness_log("DKHarness opened duration=%.3f track_type0=%d track_type1=%d",
                dk_player_get_duration(p), dk_player_get_track_count(p, 0), dk_player_get_track_count(p, 1));

    dk_player_set_volume(p, 1.0f, false); /* DONBY_TEST_MUTED=1 still forces 0 inside the kernel */
    dk_player_play(p);

    double wait_start = now_s();
    DKPlayerState st = dk_player_get_state(p);
    while (st != DK_STATE_PLAYING && now_s() - wait_start < PLAY_WAIT_S) {
        (void)dk_player_get_position(p);
        usleep(POLL_US);
        st = dk_player_get_state(p);
    }
    int code = 0;
    if (st != DK_STATE_PLAYING) {
        harness_log("DKHarness not_playing state=%s after=%.1fs", state_name(st), now_s() - wait_start);
        code = 4;
    } else {
        harness_log("DKHarness playing after=%.3fs", now_s() - wait_start);
        for (int i = 0; i < nseg && code == 0; i++) {
            dk_player_set_rate(p, segs[i].rate);
            code = run_segment(p, i, &segs[i]);
        }
    }

    harness_log("DKHarness done code=%d", code);
    dk_player_close(p);
    dk_player_destroy(p);
    return code;
}
