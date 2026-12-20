#pragma once

#include "dk_ffi_shim_internal.h"

#include "platform/dk_compat.h"
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include <libavformat/avio.h>

// Built for both Apple and Windows (see docs/agent/local/SPIKE4_BLURAY_DVD_WINDOWS_NOTES.md);
// the ssize_t shim udfread.h needs on MSVC lives in platform/dk_compat.h, included above.
#include <libbluray/bluray.h>
#include <udfread/blockinput.h>
#include <udfread/udfread.h>

// Exact multiple of both 6144 (Blu-ray aligned unit) and 2048 (UDF sector)
#define DK_DISC_AVIO_BUF_SIZE (40 * 6144)
#define DK_DISC_MAX_VOB_SEGS 9

typedef enum {
    DK_DISC_NONE = 0,
    DK_DISC_BLURAY = 1,
    DK_DISC_DVD_UDF = 2,
    DK_DISC_DVD_DIR = 3
} DKDiscKind;

typedef struct {
    int64_t start_offset;
    int64_t size;
    UDFFILE* udf_file;
    int fd;
} DKDiscVobSeg;

typedef struct {
    bool owns_remote_avio;
    AVIOContext* remote_avio;
    void* opaque;
    int (*interrupt_cb)(void*);
    int (*read_cb)(void*, uint8_t*, int);
    int64_t (*seek_cb)(void*, int64_t, int);
    int64_t cur_pos;
    int64_t total_bytes;
    dk_plat_mutex_t io_mtx;
} DKDiscBlockSrc;

typedef struct {
    udfread_block_input base; // Must remain first field for callback cast
    DKDiscBlockSrc* src;
} DKDiscUdfInput;

typedef struct {
    DKDiscKind kind;
    BLURAY* bd;
    uint64_t bd_title_size;
    udfread* udf;
    DKDiscUdfInput udf_input;
    bool has_block_src;
    DKDiscBlockSrc block_src;

    DKDiscVobSeg vob_segs[DK_DISC_MAX_VOB_SEGS];
    uint32_t vob_seg_count;
    int64_t vob_total_size;
    int64_t vob_pos;

    void* interrupt_opaque;
    int (*interrupt_cb)(void*);

    double duration_sec;
    int64_t pts_offset_us;
    uint32_t chapter_count;
    DKChapterInfo* chapters;
} DKDiscContext;


static inline bool dk_disc_is_interrupted(int (*interrupt_cb)(void*), void* opaque) {
    return interrupt_cb && interrupt_cb(opaque) != 0;
}

// Block source & DVD UDF/VIDEO_TS helpers (dk_ffi_disc_dvd.c)
int dk_disc_init_remote_block_src(
    DKDiscContext* disc, const char* url, const char* headers_crlf,
    const char* user_agent, const char* ca_file, bool use_custom_io, bool has_seek_cb,
    void* opaque, int (*interrupt_cb)(void*),
    int (*read_cb)(void*, uint8_t*, int), int64_t (*seek_cb)(void*, int64_t, int),
    char* err_buf, size_t err_cap
);
int dk_disc_bd_read_blocks(void* handle, void* buf, int lba, int num_blocks);
bool dk_disc_open_dvd_udf(DKDiscContext* disc, const char* local_iso_path);
bool dk_disc_open_dvd_dir(DKDiscContext* disc, const char* video_ts_dir);
int dk_disc_dvd_avio_read(DKDiscContext* disc, uint8_t* buf, int buf_size);
int64_t dk_disc_dvd_avio_seek(DKDiscContext* disc, int64_t offset, int whence);
