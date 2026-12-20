#ifndef DONBY_DK_FFI_VIDEO_INTERNAL_H
#define DONBY_DK_FFI_VIDEO_INTERNAL_H

#include <stdint.h>

#if !defined(__APPLE__)
// Windows-only opaque frame wrapper (ADR-010): backs DKNativeFrameRef with a
// heap-owned 2-plane NV12/P010 buffer instead of a CVPixelBufferRef. D3D11VA
// hw passthrough (DK_FRAME_D3D11) is not wired up yet -- dk_shim_process_video_frame's
// Windows branch (dk_ffi_video.c) and the frame handle lifecycle functions
// (dk_ffi_video_frame.c) only ever produce/consume DK_FRAME_CPU_NV12/DK_FRAME_CPU_P010
// today.
typedef struct DKFrame {
    uint8_t* plane_buf; // av_malloc'd, holds Y plane followed by interleaved UV plane
    int32_t width, height;
    int32_t y_stride, uv_stride;
    int32_t kind;  // DKFrameKind
    int32_t refcount;
} DKFrame;
#endif

#endif // DONBY_DK_FFI_VIDEO_INTERNAL_H
