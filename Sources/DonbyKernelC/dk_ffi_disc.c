#include "dk_ffi_disc_internal.h"

#include <errno.h>
#include <limits.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
#include <libavutil/dict.h>
#include <libavutil/error.h>
#include <libavutil/mathematics.h>
#include <libavutil/mem.h>

typedef enum {
    DK_LOCAL_NONE = 0,
    DK_LOCAL_ISO = 1,
    DK_LOCAL_BDMV = 2,
    DK_LOCAL_VIDEO_TS = 3
} DKLocalDiscType;

static double dk_disc_ms_since(double start_ms) {
    return dk_plat_monotonic_ms() - start_ms;
}

static void dk_disc_set_err(char* err_buf, size_t cap, const char* msg) {
    if (err_buf && cap > 0 && msg) snprintf(err_buf, cap, "%s", msg);
}

static bool dk_disc_ends_with_ci(const char* s, size_t len, const char* suffix) {
    size_t slen = strlen(suffix);
    return len >= slen && dk_plat_strncasecmp(s + len - slen, suffix, slen) == 0;
}

static size_t dk_disc_url_path_len(const char* url) {
    if (!url) return 0;
    size_t len = 0;
    while (url[len] && url[len] != '?' && url[len] != '#') len++;
    while (len > 1 && url[len - 1] == '/') len--;
    return len;
}

static bool dk_disc_url_has_iso_hint(const char* url) {
    if (!url || !url[0]) return false;
    size_t plen = dk_disc_url_path_len(url);
    if (dk_disc_ends_with_ci(url, plen, ".iso")) return true;
    const char* q = strchr(url, '?');
    if (q) {
        for (const char* p = q + 1; *p; p++) {
            if ((p == q + 1 || *(p - 1) == '&') && dk_plat_strncasecmp(p, "container=iso", 13) == 0) {
                char next = p[13];
                if (next == '\0' || next == '&' || next == '#') return true;
            }
        }
    }
    return false;
}

static bool dk_disc_url_has_known_non_disc_ext(const char* url) {
    if (!url || !url[0]) return false;
    size_t plen = dk_disc_url_path_len(url);
    static const char* const kExts[] = {
        ".mkv", ".mp4", ".m4v", ".mov", ".webm", ".avi", ".flv", ".wmv",
        ".ts", ".m2ts", ".mts", ".m3u8", ".mpd", ".mpg", ".mpeg", ".vob",
        ".flac", ".mp3", ".aac", ".m4a", ".ogg", ".opus", ".wav"
    };
    for (size_t i = 0; i < sizeof(kExts) / sizeof(kExts[0]); i++) {
        if (dk_disc_ends_with_ci(url, plen, kExts[i])) return true;
    }
    return false;
}

static bool dk_disc_dir_exists(const char* path) {
    return dk_plat_is_dir(path);
}

static bool dk_disc_file_exists(const char* path) {
    return dk_plat_is_regular_file(path);
}

static DKLocalDiscType dk_disc_classify_local_path(const char* raw_path, char* resolved_out, size_t cap) {
    if (!raw_path || raw_path[0] != '/') return DK_LOCAL_NONE;
    char clean[PATH_MAX];
    snprintf(clean, sizeof(clean), "%s", raw_path);
    size_t len = strlen(clean);
    while (len > 1 && clean[len - 1] == '/') clean[--len] = '\0';

    if (dk_disc_file_exists(clean)) {
        if (dk_disc_ends_with_ci(clean, len, ".iso")) {
            if (resolved_out && cap > 0) snprintf(resolved_out, cap, "%s", clean);
            return DK_LOCAL_ISO;
        }
        return DK_LOCAL_NONE;
    }
    if (!dk_disc_dir_exists(clean)) return DK_LOCAL_NONE;

    char sub[PATH_MAX];
    if (dk_plat_dir_find_ci(clean, "BDMV", sub, sizeof(sub))) {
        if (resolved_out && cap > 0) snprintf(resolved_out, cap, "%s", clean);
        return DK_LOCAL_BDMV;
    }
    const char* base = strrchr(clean, '/');
    base = base ? (base + 1) : clean;
    if (dk_plat_strcasecmp(base, "BDMV") == 0) {
        char check_idx[PATH_MAX], check_pl[PATH_MAX];
        snprintf(check_idx, sizeof(check_idx), "%s/index.bdmv", clean);
        if (dk_disc_file_exists(check_idx) ||
            dk_plat_dir_find_ci(clean, "PLAYLIST", check_pl, sizeof(check_pl))) {
            const char* slash = strrchr(clean, '/');
            if (slash && slash > clean && resolved_out && cap > 0) {
                size_t plen = (size_t)(slash - clean);
                if (plen >= cap) plen = cap - 1;
                memcpy(resolved_out, clean, plen);
                resolved_out[plen] = '\0';
            } else if (resolved_out && cap > 0) {
                snprintf(resolved_out, cap, "/");
            }
            return DK_LOCAL_BDMV;
        }
    }
    if (dk_plat_dir_find_ci(clean, "VIDEO_TS", sub, sizeof(sub))) {
        if (resolved_out && cap > 0) snprintf(resolved_out, cap, "%s", sub);
        return DK_LOCAL_VIDEO_TS;
    }
    if (dk_plat_strcasecmp(base, "VIDEO_TS") == 0) {
        if (resolved_out && cap > 0) snprintf(resolved_out, cap, "%s", clean);
        return DK_LOCAL_VIDEO_TS;
    }
    return DK_LOCAL_NONE;
}

static bool dk_disc_probe_custom_io_is_iso(
    void* opaque,
    int (*interrupt_cb)(void*),
    int (*read_cb)(void*, uint8_t*, int),
    int64_t (*seek_cb)(void*, int64_t, int)
) {
    if (!read_cb || !seek_cb || dk_disc_is_interrupted(interrupt_cb, opaque)) return false;
    int64_t sz = seek_cb(opaque, 0, AVSEEK_SIZE);
    if (sz >= 0 && sz < 0x10000) return false;
    if (seek_cb(opaque, 0x8000, SEEK_SET) != 0x8000) {
        seek_cb(opaque, 0, SEEK_SET);
        return false;
    }
    uint8_t probe[6];
    int got = 0;
    while (got < 6) {
        if (dk_disc_is_interrupted(interrupt_cb, opaque)) {
            seek_cb(opaque, 0, SEEK_SET);
            return false;
        }
        int n = read_cb(opaque, probe + got, 6 - got);
        if (n <= 0) break;
        got += n;
    }
    bool is_disc = (got == 6) && (
        memcmp(probe + 1, "BEA01", 5) == 0 ||
        memcmp(probe + 1, "CD001", 5) == 0 ||
        memcmp(probe + 1, "NSR02", 5) == 0 ||
        memcmp(probe + 1, "NSR03", 5) == 0
    );
    seek_cb(opaque, 0, SEEK_SET);
    return is_disc;
}

bool dk_disc_should_open(
    const char* url,
    bool is_local_file,
    bool use_custom_io,
    bool has_seek_cb,
    void* opaque,
    int (*interrupt_cb)(void*),
    int (*read_cb)(void*, uint8_t*, int),
    int64_t (*seek_cb)(void*, int64_t, int)
) {
    if (is_local_file) return dk_disc_classify_local_path(url, NULL, 0) != DK_LOCAL_NONE;
    if (dk_disc_url_has_iso_hint(url)) return true;
    if (use_custom_io && has_seek_cb && read_cb && seek_cb && !dk_disc_url_has_known_non_disc_ext(url)) {
        return dk_disc_probe_custom_io_is_iso(opaque, interrupt_cb, read_cb, seek_cb);
    }
    return false;
}

static int dk_disc_avio_read(void* opaque, uint8_t* buf, int buf_size) {
    DKDiscContext* disc = (DKDiscContext*)opaque;
    if (!disc || !buf || buf_size <= 0) return AVERROR(EINVAL);
    if (dk_disc_is_interrupted(disc->interrupt_cb, disc->interrupt_opaque)) return AVERROR_EXIT;

    if (disc->kind == DK_DISC_BLURAY) {
        if (!disc->bd) return AVERROR_EOF;
        int n = bd_read(disc->bd, (unsigned char*)buf, buf_size);
        if (n > 0) return n;
        if (dk_disc_is_interrupted(disc->interrupt_cb, disc->interrupt_opaque)) return AVERROR_EXIT;
        return (n == 0) ? AVERROR_EOF : AVERROR(EIO);
    }
    if (disc->kind == DK_DISC_DVD_UDF || disc->kind == DK_DISC_DVD_DIR) {
        return dk_disc_dvd_avio_read(disc, buf, buf_size);
    }
    return AVERROR_EOF;
}

static int64_t dk_disc_avio_seek(void* opaque, int64_t offset, int whence) {
    DKDiscContext* disc = (DKDiscContext*)opaque;
    if (!disc) return AVERROR(EINVAL);
    if (dk_disc_is_interrupted(disc->interrupt_cb, disc->interrupt_opaque)) return AVERROR_EXIT;

    if (disc->kind == DK_DISC_BLURAY) {
        if (!disc->bd) return AVERROR(EINVAL);
        int64_t total = (int64_t)disc->bd_title_size;
        if (whence & AVSEEK_SIZE) return total;
        int base = whence & ~AVSEEK_FORCE;
        int64_t target = 0;
        if (base == SEEK_SET) target = offset;
        else if (base == SEEK_CUR) target = (int64_t)bd_tell(disc->bd) + offset;
        else if (base == SEEK_END) target = total + offset;
        else return AVERROR(EINVAL);
        if (target < 0) return AVERROR(EINVAL);
        if (total > 0 && target > total) target = total;
        int64_t actual = bd_seek(disc->bd, (uint64_t)target);
        if (actual < 0) {
            return dk_disc_is_interrupted(disc->interrupt_cb, disc->interrupt_opaque)
                ? AVERROR_EXIT : AVERROR(EIO);
        }
        return actual;
    }
    if (disc->kind == DK_DISC_DVD_UDF || disc->kind == DK_DISC_DVD_DIR) {
        return dk_disc_dvd_avio_seek(disc, offset, whence);
    }
    return AVERROR(ENOSYS);
}

static void dk_disc_apply_bd_stream_langs(AVFormatContext* fmt, const BLURAY_TITLE_INFO* ti) {
    if (!fmt || !ti || ti->clip_count == 0 || !ti->clips) return;
    const BLURAY_CLIP_INFO* clip = &ti->clips[0];
    for (unsigned int i = 0; i < fmt->nb_streams; i++) {
        AVStream* st = fmt->streams[i];
        if (!st || !st->codecpar || av_dict_get(st->metadata, "language", NULL, 0) != NULL) continue;
        const BLURAY_STREAM_INFO* list = NULL;
        uint8_t count = 0;
        if (st->codecpar->codec_type == AVMEDIA_TYPE_AUDIO) {
            list = clip->audio_streams;
            count = clip->audio_stream_count;
        } else if (st->codecpar->codec_type == AVMEDIA_TYPE_SUBTITLE) {
            list = clip->pg_streams;
            count = clip->pg_stream_count;
        }
        for (uint8_t j = 0; j < count && list; j++) {
            if ((int)list[j].pid == st->id && list[j].lang[0] != '\0') {
                char lang[5] = {
                    (char)list[j].lang[0], (char)list[j].lang[1],
                    (char)list[j].lang[2], '\0', '\0'
                };
                av_dict_set(&st->metadata, "language", lang, 0);
                break;
            }
        }
    }
}

static int dk_disc_open_bluray(
    DKDiscContext* disc,
    const char* local_bd_path,
    BLURAY_TITLE_INFO** out_selected_ti,
    char* err_buf,
    size_t err_cap
) {
    *out_selected_ti = NULL;
    BLURAY* bd = bd_init();
    if (!bd) return AVERROR(ENOMEM);

    int ok = local_bd_path
        ? bd_open_disc(bd, local_bd_path, NULL)
        : (disc->has_block_src ? bd_open_stream(bd, &disc->block_src, dk_disc_bd_read_blocks) : 0);
    if (dk_disc_is_interrupted(disc->interrupt_cb, disc->interrupt_opaque)) {
        bd_close(bd);
        return AVERROR_EXIT;
    }
    if (!ok) {
        bd_close(bd);
        return 0;
    }

    const BLURAY_DISC_INFO* info = bd_get_disc_info(bd);
    if (!info || !info->bluray_detected) {
        bd_close(bd);
        return 0;
    }
    if ((info->aacs_detected && !info->aacs_handled) ||
        (info->bdplus_detected && !info->bdplus_handled)) {
        const char* msg = "Encrypted Blu-ray disc/ISO (AACS/BD+ unsupported without keys)";
        dk_disc_set_err(err_buf, err_cap, msg);
        dk_rust_forward_ffmpeg_log(2, msg);
        bd_close(bd);
        return AVERROR(EACCES);
    }

    uint32_t num_titles = bd_get_titles(bd, TITLES_RELEVANT, 0);
    if (num_titles == 0) num_titles = bd_get_titles(bd, TITLES_ALL, 0);
    if (dk_disc_is_interrupted(disc->interrupt_cb, disc->interrupt_opaque)) {
        bd_close(bd);
        return AVERROR_EXIT;
    }
    if (num_titles == 0) {
        dk_disc_set_err(err_buf, err_cap, "Blu-ray disc/ISO contains no playable titles");
        bd_close(bd);
        return AVERROR_INVALIDDATA;
    }

    uint32_t best_idx = 0;
    BLURAY_TITLE_INFO* best_ti = NULL;
    for (uint32_t i = 0; i < num_titles; i++) {
        if (dk_disc_is_interrupted(disc->interrupt_cb, disc->interrupt_opaque)) {
            if (best_ti) bd_free_title_info(best_ti);
            bd_close(bd);
            return AVERROR_EXIT;
        }
        BLURAY_TITLE_INFO* ti = bd_get_title_info(bd, i, 0);
        if (!ti) continue;
        if (!best_ti || ti->duration > best_ti->duration) {
            if (best_ti) bd_free_title_info(best_ti);
            best_ti = ti;
            best_idx = i;
        } else {
            bd_free_title_info(ti);
        }
    }
    if (!best_ti || !bd_select_title(bd, best_idx)) {
        if (best_ti) bd_free_title_info(best_ti);
        dk_disc_set_err(err_buf, err_cap, "Failed to select Blu-ray main feature title");
        bd_close(bd);
        return AVERROR_INVALIDDATA;
    }

    disc->bd = bd;
    disc->kind = DK_DISC_BLURAY;
    disc->bd_title_size = bd_get_title_size(bd);
    disc->duration_sec = (best_ti->duration > 0) ? ((double)best_ti->duration / 90000.0) : 0.0;

    if (best_ti->chapter_count > 0 && best_ti->chapters) {
        disc->chapters = (DKChapterInfo*)calloc(best_ti->chapter_count, sizeof(DKChapterInfo));
        if (disc->chapters) {
            disc->chapter_count = best_ti->chapter_count;
            for (uint32_t c = 0; c < best_ti->chapter_count; c++) {
                const BLURAY_TITLE_CHAPTER* ch = &best_ti->chapters[c];
                DKChapterInfo* out = &disc->chapters[c];
                out->index = (int32_t)c;
                out->start_sec = (double)ch->start / 90000.0;
                out->end_sec = (double)(ch->start + ch->duration) / 90000.0;
                if (ch->chapter_name && ch->chapter_name[0]) {
                    snprintf(out->title, sizeof(out->title), "%s", ch->chapter_name);
                } else {
                    snprintf(out->title, sizeof(out->title), "Chapter %u", c + 1);
                }
            }
        }
    }

    char log_msg[256];
    snprintf(
        log_msg, sizeof(log_msg),
        "DKEngine: Blu-ray title #%u selected (playlist=%05u.mpls, duration=%.2fs, chapters=%u, size=%llu)",
        best_idx, best_ti->playlist, disc->duration_sec, disc->chapter_count,
        (unsigned long long)disc->bd_title_size
    );
    dk_rust_forward_ffmpeg_log(0, log_msg);
    *out_selected_ti = best_ti;
    return 1;
}

void dk_disc_close(void** disc_ptr) {
    if (!disc_ptr || !*disc_ptr) return;
    DKDiscContext* disc = (DKDiscContext*)(*disc_ptr);
    *disc_ptr = NULL;

    if (disc->bd) {
        bd_close(disc->bd);
        disc->bd = NULL;
    }
    for (uint32_t i = 0; i < disc->vob_seg_count && i < DK_DISC_MAX_VOB_SEGS; i++) {
        if (disc->vob_segs[i].udf_file) {
            udfread_file_close(disc->vob_segs[i].udf_file);
            disc->vob_segs[i].udf_file = NULL;
        }
        if (disc->vob_segs[i].fd >= 0) {
            dk_plat_close(disc->vob_segs[i].fd);
            disc->vob_segs[i].fd = -1;
        }
    }
    disc->vob_seg_count = 0;
    if (disc->udf) {
        udfread_close(disc->udf);
        disc->udf = NULL;
    }
    if (disc->has_block_src) {
        if (disc->block_src.owns_remote_avio && disc->block_src.remote_avio) {
            avio_closep(&disc->block_src.remote_avio);
        }
        dk_plat_mutex_destroy(&disc->block_src.io_mtx);
        disc->has_block_src = false;
    }
    free(disc->chapters);
    disc->chapters = NULL;
    free(disc);
}

int dk_disc_open_format(
    const char* url,
    const char* headers_crlf,
    const char* user_agent,
    const char* ca_file,
    bool is_local_file,
    bool use_custom_io,
    bool has_seek_cb,
    void* opaque,
    int (*interrupt_cb)(void*),
    int (*read_cb)(void*, uint8_t*, int),
    int64_t (*seek_cb)(void*, int64_t, int),
    void** out_fmt,
    void** out_avio,
    void** out_disc,
    double* out_open_ms,
    double* out_probe_ms,
    char* err_buf,
    size_t err_cap
) {
    if (!out_fmt || !out_avio || !out_disc) return AVERROR(EINVAL);
    *out_fmt = NULL;
    *out_avio = NULL;
    *out_disc = NULL;

    double t_open = dk_plat_monotonic_ms();

    DKDiscContext* disc = (DKDiscContext*)calloc(1, sizeof(DKDiscContext));
    if (!disc) return AVERROR(ENOMEM);
    for (int i = 0; i < DK_DISC_MAX_VOB_SEGS; i++) disc->vob_segs[i].fd = -1;
    disc->interrupt_opaque = opaque;
    disc->interrupt_cb = interrupt_cb;

    BLURAY_TITLE_INFO* selected_ti = NULL;
    int init_rc = 0;
    if (is_local_file) {
        char resolved[PATH_MAX];
        DKLocalDiscType ltype = dk_disc_classify_local_path(url, resolved, sizeof(resolved));
        if (ltype == DK_LOCAL_ISO || ltype == DK_LOCAL_BDMV) {
            int bd_rc = dk_disc_open_bluray(disc, resolved, &selected_ti, err_buf, err_cap);
            if (bd_rc < 0) {
                init_rc = bd_rc;
            } else if (bd_rc == 0 && ltype == DK_LOCAL_ISO) {
                if (!dk_disc_open_dvd_udf(disc, resolved)) {
                    dk_disc_set_err(err_buf, err_cap, "Unsupported or empty disc ISO (no Blu-ray BDMV or DVD VIDEO_TS found)");
                    init_rc = AVERROR_INVALIDDATA;
                }
            } else if (bd_rc == 0) {
                dk_disc_set_err(err_buf, err_cap, "Failed to open Blu-ray BDMV directory");
                init_rc = AVERROR_INVALIDDATA;
            }
        } else if (ltype == DK_LOCAL_VIDEO_TS) {
            if (!dk_disc_open_dvd_dir(disc, resolved)) {
                dk_disc_set_err(err_buf, err_cap, "DVD VIDEO_TS folder contains no playable VTS VOB files");
                init_rc = AVERROR_INVALIDDATA;
            }
        } else {
            init_rc = AVERROR_INVALIDDATA;
        }
    } else {
        init_rc = dk_disc_init_remote_block_src(
            disc, url, headers_crlf, user_agent, ca_file,
            use_custom_io, has_seek_cb, opaque, interrupt_cb, read_cb, seek_cb,
            err_buf, err_cap
        );
        if (init_rc >= 0) {
            int bd_rc = dk_disc_open_bluray(disc, NULL, &selected_ti, err_buf, err_cap);
            if (bd_rc < 0) {
                init_rc = bd_rc;
            } else if (bd_rc == 0) {
                disc->block_src.cur_pos = -1;
                if (!dk_disc_open_dvd_udf(disc, NULL)) {
                    dk_disc_set_err(err_buf, err_cap, "Unsupported or empty remote disc ISO (no Blu-ray BDMV or DVD VIDEO_TS found)");
                    init_rc = AVERROR_INVALIDDATA;
                }
            }
        }
    }
    if (init_rc < 0) {
        if (selected_ti) bd_free_title_info(selected_ti);
        void* d = disc;
        dk_disc_close(&d);
        return init_rc;
    }

    AVFormatContext* fmt = avformat_alloc_context();
    uint8_t* avio_buf = (uint8_t*)av_malloc(DK_DISC_AVIO_BUF_SIZE);
    AVIOContext* disc_avio = (fmt && avio_buf)
        ? avio_alloc_context(avio_buf, DK_DISC_AVIO_BUF_SIZE, 0, disc, dk_disc_avio_read, NULL, dk_disc_avio_seek)
        : NULL;
    if (!fmt || !disc_avio) {
        if (selected_ti) bd_free_title_info(selected_ti);
        if (!disc_avio && avio_buf) av_free(avio_buf);
        if (fmt) avformat_free_context(fmt);
        void* d = disc;
        dk_disc_close(&d);
        return AVERROR(ENOMEM);
    }

    fmt->interrupt_callback.callback = interrupt_cb;
    fmt->interrupt_callback.opaque = opaque;
    fmt->pb = disc_avio;
    fmt->flags |= AVFMT_FLAG_CUSTOM_IO;

    const AVInputFormat* ifmt = av_find_input_format(disc->kind == DK_DISC_BLURAY ? "mpegts" : "mpeg");
    AVDictionary* opts = NULL;
    av_dict_set(&opts, "probesize", "8388608", 0);
    av_dict_set(&opts, "analyzeduration", "3000000", 0);
    av_dict_set(&opts, "fpsprobesize", "4", 0);
    if (disc->kind == DK_DISC_BLURAY) av_dict_set(&opts, "scan_all_pmts", "1", 0);

    int open_ret = avformat_open_input(&fmt, NULL, ifmt, &opts);
    if (out_open_ms) *out_open_ms = dk_disc_ms_since(t_open);
    av_dict_free(&opts);

    if (open_ret < 0 || dk_disc_is_interrupted(interrupt_cb, opaque)) {
        if (selected_ti) bd_free_title_info(selected_ti);
        if (open_ret >= 0 && fmt) {
            fmt->pb = NULL;
            avformat_close_input(&fmt);
        } else if (fmt) {
            fmt->pb = NULL;
            avformat_free_context(fmt);
        }
        av_freep(&disc_avio->buffer);
        avio_context_free(&disc_avio);
        void* d = disc;
        dk_disc_close(&d);
        return (open_ret < 0) ? open_ret : AVERROR_EXIT;
    }

    // Apply PGS/DVD subtitle probe bypass before avformat_find_stream_info
    unsigned int nb = fmt->nb_streams;
    enum AVDiscard* saved_discard = nb > 0 ? (enum AVDiscard*)calloc(nb, sizeof(enum AVDiscard)) : NULL;
    bool* seeded_dims = nb > 0 ? (bool*)calloc(nb, sizeof(bool)) : NULL;
    for (unsigned int i = 0; i < nb; i++) {
        AVStream* st = fmt->streams[i];
        if (!st || !st->codecpar || st->codecpar->codec_type != AVMEDIA_TYPE_SUBTITLE) continue;
        if (saved_discard) saved_discard[i] = st->discard;
        st->discard = AVDISCARD_ALL;
        if ((st->codecpar->codec_id == AV_CODEC_ID_HDMV_PGS_SUBTITLE ||
             st->codecpar->codec_id == AV_CODEC_ID_DVD_SUBTITLE) &&
            (st->codecpar->width == 0 || st->codecpar->height == 0)) {
            st->codecpar->width = 1920;
            st->codecpar->height = 1080;
            if (seeded_dims) seeded_dims[i] = true;
        }
    }

    double t_probe = dk_plat_monotonic_ms();
    int find_ret = avformat_find_stream_info(fmt, NULL);
    if (out_probe_ms) *out_probe_ms = dk_disc_ms_since(t_probe);

    for (unsigned int i = 0; i < fmt->nb_streams && i < nb; i++) {
        AVStream* st = fmt->streams[i];
        if (st && st->codecpar && st->codecpar->codec_type == AVMEDIA_TYPE_SUBTITLE) {
            if (saved_discard) st->discard = saved_discard[i];
            if (seeded_dims && seeded_dims[i]) {
                st->codecpar->width = 0;
                st->codecpar->height = 0;
            }
        }
    }
    free(saved_discard);
    free(seeded_dims);

    if (selected_ti) {
        if (find_ret >= 0) dk_disc_apply_bd_stream_langs(fmt, selected_ti);
        bd_free_title_info(selected_ti);
    }

    if (find_ret < 0 || dk_disc_is_interrupted(interrupt_cb, opaque)) {
        fmt->pb = NULL;
        avformat_close_input(&fmt);
        av_freep(&disc_avio->buffer);
        avio_context_free(&disc_avio);
        void* d = disc;
        dk_disc_close(&d);
        return (find_ret < 0) ? find_ret : AVERROR_EXIT;
    }

    if (fmt->start_time != AV_NOPTS_VALUE && fmt->start_time > 0) disc->pts_offset_us = fmt->start_time;
    if (disc->duration_sec <= 0.0 && fmt->duration > 0) {
        disc->duration_sec = (double)fmt->duration / (double)AV_TIME_BASE;
    }
    *out_fmt = fmt;
    *out_avio = disc_avio;
    *out_disc = disc;
    return 0;
}

void dk_disc_overlay_summary(const void* disc_raw, uint32_t* out_nb_chapters, double* out_duration_sec) {
    const DKDiscContext* disc = (const DKDiscContext*)disc_raw;
    if (!disc) return;
    if (out_nb_chapters && disc->chapter_count > 0) *out_nb_chapters = disc->chapter_count;
    if (out_duration_sec && disc->duration_sec > 0.0) *out_duration_sec = disc->duration_sec;
}

bool dk_disc_get_chapter_info(const void* disc_raw, uint32_t idx, DKChapterInfo* out) {
    const DKDiscContext* disc = (const DKDiscContext*)disc_raw;
    if (!disc || !out || !disc->chapters || idx >= disc->chapter_count) return false;
    *out = disc->chapters[idx];
    return true;
}

int dk_disc_seek_format(void* fmt_raw, void* disc_raw, double target_sec, bool allow_fallback) {
    AVFormatContext* fmt = (AVFormatContext*)fmt_raw;
    DKDiscContext* disc = (DKDiscContext*)disc_raw;
    if (!fmt || !disc) return -1;

    dk_shim_clear_avio_error(fmt);
    double clamped = (target_sec < 0.0) ? 0.0 : target_sec;
    int64_t ts_raw = (int64_t)(clamped * (double)AV_TIME_BASE) + disc->pts_offset_us;

    int ret = avformat_seek_file(fmt, -1, INT64_MIN, ts_raw, ts_raw, AVSEEK_FLAG_BACKWARD);
    if (ret < 0 && allow_fallback) {
        dk_shim_clear_avio_error(fmt);
        ret = av_seek_frame(fmt, -1, ts_raw, AVSEEK_FLAG_BACKWARD);
    }
    if (ret < 0 && disc->kind == DK_DISC_BLURAY && disc->bd && fmt->pb) {
        dk_shim_clear_avio_error(fmt);
        int64_t new_pos = bd_seek_time(disc->bd, (uint64_t)(clamped * 90000.0));
        if (new_pos >= 0) {
            avformat_flush(fmt);
            if (avio_seek(fmt->pb, new_pos, SEEK_SET) >= 0) ret = 0;
        }
    }
    if (ret < 0 && (disc->kind == DK_DISC_DVD_UDF || disc->kind == DK_DISC_DVD_DIR) &&
        disc->vob_total_size > 0 && disc->duration_sec > 0.0 && fmt->pb) {
        dk_shim_clear_avio_error(fmt);
        double frac = clamped / disc->duration_sec;
        if (frac > 0.99) frac = 0.99;
        int64_t byte_pos = ((int64_t)(frac * (double)disc->vob_total_size) / 2048LL) * 2048LL;
        ret = av_seek_frame(fmt, -1, byte_pos, AVSEEK_FLAG_BYTE);
    }
    dk_shim_clear_avio_error(fmt);
    return ret;
}

void dk_disc_adjust_packet_ts(const void* fmt_raw, const void* disc_raw, void* pkt_raw) {
    const AVFormatContext* fmt = (const AVFormatContext*)fmt_raw;
    const DKDiscContext* disc = (const DKDiscContext*)disc_raw;
    AVPacket* pkt = (AVPacket*)pkt_raw;
    if (!fmt || !disc || !pkt || disc->pts_offset_us <= 0) return;
    if (pkt->stream_index < 0 || (unsigned)pkt->stream_index >= fmt->nb_streams) return;
    AVStream* st = fmt->streams[pkt->stream_index];
    if (!st || st->time_base.num <= 0 || st->time_base.den <= 0) return;
    int64_t off = av_rescale_q(disc->pts_offset_us, AV_TIME_BASE_Q, st->time_base);
    int64_t five_sec = av_rescale_q(5LL * AV_TIME_BASE, AV_TIME_BASE_Q, st->time_base);
    int64_t ref_ts = (pkt->pts != AV_NOPTS_VALUE) ? pkt->pts : pkt->dts;
    if (ref_ts == AV_NOPTS_VALUE || ref_ts < off - five_sec) return;
    if (pkt->pts != AV_NOPTS_VALUE) pkt->pts -= off;
    if (pkt->dts != AV_NOPTS_VALUE) pkt->dts -= off;
}

bool dk_disc_open_thumbnail_input(
    const char* path,
    void** out_fmt,
    void** out_avio,
    void** out_disc
) {
    if (!path || !path[0] || !out_fmt || !out_avio || !out_disc) return false;
    *out_fmt = NULL;
    *out_avio = NULL;
    *out_disc = NULL;

    if (path[0] == '/' && dk_disc_classify_local_path(path, NULL, 0) != DK_LOCAL_NONE) {
        char err_buf[256] = {0};
        int rc = dk_disc_open_format(
            path, NULL, NULL, NULL, true, false, false,
            NULL, NULL, NULL, NULL,
            out_fmt, out_avio, out_disc,
            NULL, NULL, err_buf, sizeof(err_buf)
        );
        return rc >= 0 && *out_fmt != NULL;
    }

    AVFormatContext* fmt_ctx = NULL;
    AVDictionary* opts = NULL;
    av_dict_set(&opts, "scan_all_pmts", "1", 0);
    const char* default_ca_file = dk_plat_default_ca_file();
    if (default_ca_file && dk_disc_file_exists(default_ca_file) &&
        (dk_plat_strncasecmp(path, "http://", 7) == 0 || dk_plat_strncasecmp(path, "https://", 8) == 0)) {
        av_dict_set(&opts, "ca_file", default_ca_file, 0);
    }
    if (avformat_open_input(&fmt_ctx, path, NULL, &opts) < 0) {
        if (opts) av_dict_free(&opts);
        return false;
    }
    if (opts) av_dict_free(&opts);
    if (avformat_find_stream_info(fmt_ctx, NULL) < 0) {
        avformat_close_input(&fmt_ctx);
        return false;
    }
    *out_fmt = fmt_ctx;
    return true;
}

