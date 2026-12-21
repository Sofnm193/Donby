#include "dk_ffi_shim_internal.h"
#include "dk_ffi_video_internal.h"

#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

#include <libavutil/mem.h>
#include <libswscale/swscale.h>

#if defined(__APPLE__)
#include <CoreVideo/CoreVideo.h>
#endif

// -----------------------------------------------------------------------------
// Native frame handle lifecycle (ADR-010): retain/release/describe for
// DKNativeFrameRef, plus the shared software-decode-path resource releaser.
// Split out of dk_ffi_video.c to stay under AGENTS.md's 800-line cap (zero
// behavior change), same precedent as dk_ffi_video_thumbnail.c.
//
// Apple: DKNativeFrameRef is literally CVPixelBufferRef (CoreVideo owns the
// retain/release semantics); this file is a thin pass-through. Windows:
// DKNativeFrameRef is an opaque DKFrame* (dk_ffi_video_internal.h) allocated
// in dk_ffi_video.c's dk_shim_process_video_frame and owned end-to-end here.
// -----------------------------------------------------------------------------

void dk_plat_video_release_sw_resources(void** sws, void** pool) {
    if (sws && *sws) {
        sws_freeContext((struct SwsContext*)(*sws));
        *sws = NULL;
    }
#if defined(__APPLE__)
    if (pool && *pool) {
        CVPixelBufferPoolRelease((CVPixelBufferPoolRef)(*pool));
        *pool = NULL;
    }
#else
    if (pool) *pool = NULL; // no CVPixelBufferPool-equivalent on the Windows software path
#endif
}

void dk_plat_frame_retain(DKNativeFrameRef pb) {
#if defined(__APPLE__)
    if (pb) CVPixelBufferRetain(pb);
#else
    DKFrame* f = (DKFrame*)pb;
    if (f) f->refcount++;
#endif
}

void dk_plat_frame_release(DKNativeFrameRef pb) {
#if defined(__APPLE__)
    if (pb) CVPixelBufferRelease(pb);
#else
    DKFrame* f = (DKFrame*)pb;
    if (f && --f->refcount <= 0) {
        av_free(f->plane_buf);
        free(f);
    }
#endif
}

#if !defined(__APPLE__)
bool dk_frame_get_desc(DKNativeFrameRef frame, DKFrameDesc* out) {
    DKFrame* f = (DKFrame*)frame;
    if (!f || !out) return false;
    memset(out, 0, sizeof(*out));
    out->struct_size = sizeof(DKFrameDesc);
    out->kind = f->kind;
    out->width = f->width;
    out->height = f->height;
    out->planes[0] = f->plane_buf;
    out->planes[1] = f->plane_buf + (size_t)f->y_stride * (size_t)f->height;
    out->strides[0] = f->y_stride;
    out->strides[1] = f->uv_stride;
    return true;
}

void dk_frame_release(DKNativeFrameRef frame) {
    dk_plat_frame_release(frame);
}
#endif
