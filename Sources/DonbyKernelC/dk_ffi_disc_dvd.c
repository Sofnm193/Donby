#include "dk_ffi_disc_internal.h"

#include <ctype.h>
#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>

#include <libavutil/dict.h>
#include <libavutil/error.h>

static int dk_disc_block_read_locked(
    DKDiscBlockSrc* src,
    uint64_t lba,
    void* buf,
    uint32_t num_blocks
) {
    if (!src || !buf || num_blocks == 0) return 0;
    if (dk_disc_is_interrupted(src->interrupt_cb, src->opaque)) return -1;

    int64_t target_pos = (int64_t)lba * 2048LL;
    size_t want_bytes = (size_t)num_blocks * 2048ULL;
    if (src->total_bytes > 0 && target_pos >= src->total_bytes) return 0;

    if (src->cur_pos != target_pos) {
        int64_t sret = -1;
        if (src->remote_avio) {
            sret = avio_seek(src->remote_avio, target_pos, SEEK_SET);
        } else if (src->seek_cb) {
            sret = src->seek_cb(src->opaque, target_pos, SEEK_SET);
        }
        if (sret < 0) {
            src->cur_pos = -1;
            return -1;
        }
        src->cur_pos = target_pos;
    }

    uint8_t* dst = (uint8_t*)buf;
    size_t got = 0;
    bool hit_eof = false;
    while (got < want_bytes) {
        if (dk_disc_is_interrupted(src->interrupt_cb, src->opaque)) {
            src->cur_pos = -1;
            return -1;
        }
        size_t rem = want_bytes - got;
        int chunk = (rem > (size_t)INT_MAX) ? INT_MAX : (int)rem;
        int n = 0;
        if (src->remote_avio) {
            n = avio_read(src->remote_avio, dst + got, chunk);
        } else if (src->read_cb) {
            n = src->read_cb(src->opaque, dst + got, chunk);
        } else {
            src->cur_pos = -1;
            return -1;
        }
        if (n > 0) {
            got += (size_t)n;
            src->cur_pos += (int64_t)n;
            continue;
        }
        if (n == 0 || n == AVERROR_EOF) {
            hit_eof = true;
            break;
        }
        src->cur_pos = -1;
        return -1;
    }

    if (got == 0 && !hit_eof) return -1;
    if (got > 0 && (got % 2048ULL) != 0 && hit_eof) {
        size_t pad = 2048ULL - (got % 2048ULL);
        if (got + pad <= want_bytes) {
            memset(dst + got, 0, pad);
            got += pad;
        }
    }
    return (int)(got / 2048ULL);
}

int dk_disc_bd_read_blocks(void* handle, void* buf, int lba, int num_blocks) {
    DKDiscBlockSrc* src = (DKDiscBlockSrc*)handle;
    if (!src || lba < 0 || num_blocks <= 0) return -1;
    dk_plat_mutex_lock(&src->io_mtx);
    int ret = dk_disc_block_read_locked(src, (uint64_t)(uint32_t)lba, buf, (uint32_t)num_blocks);
    dk_plat_mutex_unlock(&src->io_mtx);
    return ret;
}

static int dk_disc_udf_close(udfread_block_input* in) {
    (void)in;
    return 0;
}

static int dk_disc_udf_read(
    udfread_block_input* in, uint32_t lba, void* buf, uint32_t nblocks, int flags
) {
    (void)flags;
    DKDiscUdfInput* uin = (DKDiscUdfInput*)in;
    if (!uin || !uin->src) return -1;
    dk_plat_mutex_lock(&uin->src->io_mtx);
    int ret = dk_disc_block_read_locked(uin->src, (uint64_t)lba, buf, nblocks);
    dk_plat_mutex_unlock(&uin->src->io_mtx);
    return ret;
}

static uint32_t dk_disc_udf_size(udfread_block_input* in) {
    DKDiscUdfInput* uin = (DKDiscUdfInput*)in;
    if (!uin || !uin->src || uin->src->total_bytes <= 0) return 0;
    uint64_t blocks = (uint64_t)uin->src->total_bytes / 2048ULL;
    return (blocks > UINT32_MAX) ? UINT32_MAX : (uint32_t)blocks;
}

int dk_disc_init_remote_block_src(
    DKDiscContext* disc,
    const char* url,
    const char* headers_crlf,
    const char* user_agent,
    const char* ca_file,
    bool use_custom_io,
    bool has_seek_cb,
    void* opaque,
    int (*interrupt_cb)(void*),
    int (*read_cb)(void*, uint8_t*, int),
    int64_t (*seek_cb)(void*, int64_t, int),
    char* err_buf,
    size_t err_cap
) {
    DKDiscBlockSrc* src = &disc->block_src;
    memset(src, 0, sizeof(*src));
    dk_plat_mutex_init(&src->io_mtx);
    disc->has_block_src = true;
    src->opaque = opaque;
    src->interrupt_cb = interrupt_cb;
    src->cur_pos = -1;

    if (use_custom_io) {
        if (read_cb && has_seek_cb && seek_cb) {
            src->read_cb = read_cb;
            src->seek_cb = seek_cb;
            int64_t sz = seek_cb(opaque, 0, AVSEEK_SIZE);
            src->total_bytes = (sz > 0) ? sz : 0;
            return 0;
        }
        if (!url || (dk_plat_strncasecmp(url, "http://", 7) != 0 && dk_plat_strncasecmp(url, "https://", 8) != 0)) {
            if (err_buf && err_cap > 0) {
                snprintf(err_buf, err_cap, "Seekable stream required for remote ISO playback");
            }
            return AVERROR(ENOSYS);
        }
    }

    AVIOInterruptCB icb = { interrupt_cb, opaque };
    AVDictionary* opts = NULL;
    av_dict_set(&opts, "reconnect", "1", 0);
    av_dict_set(&opts, "reconnect_streamed", "1", 0);
    av_dict_set(&opts, "reconnect_on_network_error", "1", 0);
    av_dict_set(&opts, "reconnect_delay_max", "3", 0);
    av_dict_set(&opts, "reconnect_max_retries", "2", 0);
    av_dict_set(&opts, "multiple_requests", "1", 0);
    av_dict_set(&opts, "rw_timeout", "10000000", 0);
    av_dict_set(&opts, "timeout", "10000000", 0);
    av_dict_set(&opts, "tcp_nodelay", "1", 0);
    if (ca_file && ca_file[0]) av_dict_set(&opts, "ca_file", ca_file, 0);
    if (user_agent && user_agent[0]) av_dict_set(&opts, "user_agent", user_agent, 0);
    if (headers_crlf && headers_crlf[0]) av_dict_set(&opts, "headers", headers_crlf, 0);

    int ret = avio_open2(&src->remote_avio, url, AVIO_FLAG_READ, &icb, &opts);
    av_dict_free(&opts);
    if (ret < 0 || !src->remote_avio) {
        if (err_buf && err_cap > 0) {
            snprintf(err_buf, err_cap, "Failed to open remote ISO stream");
        }
        return (ret < 0) ? ret : AVERROR(EIO);
    }
    src->owns_remote_avio = true;
    int64_t sz = avio_size(src->remote_avio);
    src->total_bytes = (sz > 0) ? sz : 0;
    return 0;
}

static bool dk_disc_parse_vts_name(const char* name, int* out_ts, int* out_part) {
    // Match VTS_XX_Y.VOB (case-insensitive), Y in 1..9 (skip menu _0.VOB)
    if (!name || strlen(name) != 12) return false;
    if (dk_plat_strncasecmp(name, "VTS_", 4) != 0) return false;
    if (!isdigit((unsigned char)name[4]) || !isdigit((unsigned char)name[5])) return false;
    if (name[6] != '_' || name[7] < '1' || name[7] > '9') return false;
    if (dk_plat_strcasecmp(name + 8, ".VOB") != 0) return false;
    int ts = (name[4] - '0') * 10 + (name[5] - '0');
    if (ts < 1 || ts > 99) return false;
    *out_ts = ts;
    *out_part = name[7] - '0';
    return true;
}

static int dk_disc_pick_best_titleset(const int64_t ts_totals[100]) {
    int best_ts = -1;
    int64_t best_bytes = 0;
    for (int ts = 1; ts <= 99; ts++) {
        if (ts_totals[ts] > best_bytes) {
            best_bytes = ts_totals[ts];
            best_ts = ts;
        }
    }
    return best_ts;
}

bool dk_disc_open_dvd_udf(DKDiscContext* disc, const char* local_iso_path) {
    udfread* udf = udfread_init();
    if (!udf) return false;

    int rc = -1;
    if (local_iso_path) {
        rc = udfread_open(udf, local_iso_path);
    } else if (disc->has_block_src) {
        disc->udf_input.base.close = dk_disc_udf_close;
        disc->udf_input.base.read = dk_disc_udf_read;
        disc->udf_input.base.size = dk_disc_udf_size;
        disc->udf_input.src = &disc->block_src;
        rc = udfread_open_input(udf, &disc->udf_input.base);
    }
    if (rc < 0) {
        udfread_close(udf);
        return false;
    }

    UDFDIR* vts_dir = udfread_opendir(udf, "/VIDEO_TS");
    if (!vts_dir) {
        UDFDIR* root = udfread_opendir(udf, "/");
        if (root) {
            struct udfread_dirent ent;
            while (udfread_readdir(root, &ent) != NULL) {
                if (ent.d_type == UDF_DT_DIR && ent.d_name && dk_plat_strcasecmp(ent.d_name, "VIDEO_TS") == 0) {
                    vts_dir = udfread_opendir_at(root, ent.d_name);
                    break;
                }
            }
            udfread_closedir(root);
        }
    }
    if (!vts_dir) {
        udfread_close(udf);
        return false;
    }

    int64_t ts_totals[100] = {0};
    int64_t part_sizes[100][10] = {{0}};
    char part_names[100][10][16];
    memset(part_names, 0, sizeof(part_names));

    struct udfread_dirent ent;
    while (udfread_readdir(vts_dir, &ent) != NULL) {
        if (dk_disc_is_interrupted(disc->interrupt_cb, disc->interrupt_opaque)) {
            udfread_closedir(vts_dir);
            udfread_close(udf);
            return false;
        }
        if (ent.d_type != UDF_DT_REG || !ent.d_name) continue;
        int ts = 0, part = 0;
        if (!dk_disc_parse_vts_name(ent.d_name, &ts, &part)) continue;
        UDFFILE* f = udfread_file_openat(vts_dir, ent.d_name);
        if (!f) continue;
        int64_t fsz = udfread_file_size(f);
        udfread_file_close(f);
        if (fsz > 0) {
            ts_totals[ts] += fsz;
            part_sizes[ts][part] = fsz;
            snprintf(part_names[ts][part], sizeof(part_names[ts][part]), "%s", ent.d_name);
        }
    }

    int best_ts = dk_disc_pick_best_titleset(ts_totals);
    if (best_ts < 0) {
        udfread_closedir(vts_dir);
        udfread_close(udf);
        return false;
    }

    int64_t cursor = 0;
    uint32_t seg_idx = 0;
    for (int part = 1; part <= 9 && seg_idx < DK_DISC_MAX_VOB_SEGS; part++) {
        if (part_sizes[best_ts][part] <= 0 || !part_names[best_ts][part][0]) continue;
        UDFFILE* f = udfread_file_openat(vts_dir, part_names[best_ts][part]);
        if (!f) continue;
        int64_t fsz = udfread_file_size(f);
        if (fsz <= 0) {
            udfread_file_close(f);
            continue;
        }
        disc->vob_segs[seg_idx].start_offset = cursor;
        disc->vob_segs[seg_idx].size = fsz;
        disc->vob_segs[seg_idx].udf_file = f;
        disc->vob_segs[seg_idx].fd = -1;
        cursor += fsz;
        seg_idx++;
    }
    udfread_closedir(vts_dir);
    if (seg_idx == 0) {
        udfread_close(udf);
        return false;
    }

    disc->udf = udf;
    disc->vob_seg_count = seg_idx;
    disc->vob_total_size = cursor;
    disc->vob_pos = 0;
    disc->kind = DK_DISC_DVD_UDF;
    return true;
}

bool dk_disc_open_dvd_dir(DKDiscContext* disc, const char* video_ts_dir) {
    dk_plat_dir_iter_t it;
    if (!dk_plat_dir_iter_open(&it, video_ts_dir)) return false;

    int64_t ts_totals[100] = {0};
    int64_t part_sizes[100][10] = {{0}};
    char part_names[100][10][16];
    memset(part_names, 0, sizeof(part_names));

    const char* name;
    while ((name = dk_plat_dir_iter_next(&it)) != NULL) {
        int ts = 0, part = 0;
        if (!dk_disc_parse_vts_name(name, &ts, &part)) continue;
        char full[PATH_MAX];
        snprintf(full, sizeof(full), "%s/%s", video_ts_dir, name);
        int64_t fsz = dk_plat_file_size(full);
        if (fsz > 0) {
            ts_totals[ts] += fsz;
            part_sizes[ts][part] = fsz;
            snprintf(part_names[ts][part], sizeof(part_names[ts][part]), "%s", name);
        }
    }
    dk_plat_dir_iter_close(&it);

    int best_ts = dk_disc_pick_best_titleset(ts_totals);
    if (best_ts < 0) return false;

    int64_t cursor = 0;
    uint32_t seg_idx = 0;
    for (int part = 1; part <= 9 && seg_idx < DK_DISC_MAX_VOB_SEGS; part++) {
        if (part_sizes[best_ts][part] <= 0 || !part_names[best_ts][part][0]) continue;
        char full[PATH_MAX];
        snprintf(full, sizeof(full), "%s/%s", video_ts_dir, part_names[best_ts][part]);
        int fd = dk_plat_open_ro(full);
        if (fd < 0) continue;
        disc->vob_segs[seg_idx].start_offset = cursor;
        disc->vob_segs[seg_idx].size = part_sizes[best_ts][part];
        disc->vob_segs[seg_idx].udf_file = NULL;
        disc->vob_segs[seg_idx].fd = fd;
        cursor += part_sizes[best_ts][part];
        seg_idx++;
    }
    if (seg_idx == 0) return false;

    disc->vob_seg_count = seg_idx;
    disc->vob_total_size = cursor;
    disc->vob_pos = 0;
    disc->kind = DK_DISC_DVD_DIR;
    return true;
}

int dk_disc_dvd_avio_read(DKDiscContext* disc, uint8_t* buf, int buf_size) {
    if (disc->vob_pos >= disc->vob_total_size) return AVERROR_EOF;
    for (uint32_t i = 0; i < disc->vob_seg_count; i++) {
        DKDiscVobSeg* seg = &disc->vob_segs[i];
        if (disc->vob_pos >= seg->start_offset && disc->vob_pos < seg->start_offset + seg->size) {
            int64_t seg_off = disc->vob_pos - seg->start_offset;
            int64_t avail = seg->size - seg_off;
            size_t to_read = ((int64_t)buf_size < avail) ? (size_t)buf_size : (size_t)avail;
            ssize_t n = -1;
            if (disc->kind == DK_DISC_DVD_UDF) {
                if (udfread_file_tell(seg->udf_file) != seg_off) {
                    if (udfread_file_seek(seg->udf_file, seg_off, UDF_SEEK_SET) < 0) {
                        return dk_disc_is_interrupted(disc->interrupt_cb, disc->interrupt_opaque)
                            ? AVERROR_EXIT : AVERROR(EIO);
                    }
                }
                n = udfread_file_read(seg->udf_file, buf, to_read);
            } else {
                n = dk_plat_pread(seg->fd, buf, to_read, seg_off);
            }
            if (n > 0) {
                disc->vob_pos += (int64_t)n;
                return (int)n;
            }
            if (dk_disc_is_interrupted(disc->interrupt_cb, disc->interrupt_opaque)) return AVERROR_EXIT;
            return (n == 0) ? AVERROR_EOF : AVERROR(EIO);
        }
    }
    return AVERROR_EOF;
}

int64_t dk_disc_dvd_avio_seek(DKDiscContext* disc, int64_t offset, int whence) {
    if (whence & AVSEEK_SIZE) return disc->vob_total_size;
    int base = whence & ~AVSEEK_FORCE;
    int64_t target = 0;
    if (base == SEEK_SET) {
        target = offset;
    } else if (base == SEEK_CUR) {
        target = disc->vob_pos + offset;
    } else if (base == SEEK_END) {
        target = disc->vob_total_size + offset;
    } else {
        return AVERROR(EINVAL);
    }
    if (target < 0) return AVERROR(EINVAL);
    if (target > disc->vob_total_size) target = disc->vob_total_size;
    disc->vob_pos = target;
    return target;
}

