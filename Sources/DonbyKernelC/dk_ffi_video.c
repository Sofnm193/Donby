#include "dk_ffi_shim_internal.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
#include <libavutil/dict.h>
#include <libavutil/dovi_meta.h>
#include <libavutil/hwcontext.h>
#include <libavutil/mastering_display_metadata.h>
#include <libavutil/pixdesc.h>
#include <libswscale/swscale.h>

#if defined(__APPLE__)
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <CoreVideo/CoreVideo.h>
#endif

// -----------------------------------------------------------------------------
// Video Decoder, Color/DoVi Uniform Builder & Thumbnail Extraction
// -----------------------------------------------------------------------------

#include "dk_ffi_video_internal.h"

typedef struct {
    void* rust_opaque;
    bool (*is_vt_failed)(void*);
    void (*on_sw_format_selected)(void*);
} DKPlatHwFormatCtx;

static enum AVPixelFormat dk_plat_hw_get_format(AVCodecContext* ctx, const enum AVPixelFormat* pix_fmts) {
    DKPlatHwFormatCtx* hctx = ctx ? (DKPlatHwFormatCtx*)ctx->opaque : NULL;
    bool vt_failed = (hctx && hctx->is_vt_failed) ? hctx->is_vt_failed(hctx->rust_opaque) : false;
    if (!vt_failed) {
        for (const enum AVPixelFormat* p = pix_fmts; *p != AV_PIX_FMT_NONE; p++) {
            if (*p == AV_PIX_FMT_VIDEOTOOLBOX) {
                return *p;
            }
        }
    }
    for (const enum AVPixelFormat* p = pix_fmts; *p != AV_PIX_FMT_NONE; p++) {
        if (*p != AV_PIX_FMT_VIDEOTOOLBOX) {
            if (hctx && hctx->on_sw_format_selected) {
                hctx->on_sw_format_selected(hctx->rust_opaque);
            }
            return *p;
        }
    }
    return AV_PIX_FMT_NONE;
}

void* dk_plat_hw_fmt_ctx_create(
    void* rust_opaque, bool (*is_vt_failed)(void*), void (*on_sw_format_selected)(void*)
) {
    DKPlatHwFormatCtx* p = (DKPlatHwFormatCtx*)calloc(1, sizeof(DKPlatHwFormatCtx));
    if (p) {
        p->rust_opaque = rust_opaque;
        p->is_vt_failed = is_vt_failed;
        p->on_sw_format_selected = on_sw_format_selected;
    }
    return p;
}

void dk_plat_hw_fmt_ctx_release(void** ptr) {
    if (ptr && *ptr) {
        free(*ptr);
        *ptr = NULL;
    }
}

int dk_plat_hw_open_video_decoder(
    const void* fmt_raw, int32_t stream_idx, bool hw_decode, int32_t sw_threads,
    void* hw_fmt_ctx_opaque, void** out_codec_ctx, void** out_hw_ctx,
    bool* out_is_hw, char out_dec_name[32]
) {
    const AVFormatContext* fmt = (const AVFormatContext*)fmt_raw;
    if (!fmt || !out_codec_ctx || !out_hw_ctx || !out_is_hw || stream_idx < 0 || (unsigned)stream_idx >= fmt->nb_streams) {
        return -1;
    }
    *out_codec_ctx = NULL;
    *out_hw_ctx = NULL;
    *out_is_hw = false;
    if (out_dec_name) out_dec_name[0] = '\0';

    const AVStream* st = fmt->streams[stream_idx];
    const AVCodec* dec = avcodec_find_decoder(st->codecpar->codec_id);
    if (!dec) return AVERROR_DECODER_NOT_FOUND;

    AVCodecContext* ctx = avcodec_alloc_context3(dec);
    if (!ctx) return AVERROR(ENOMEM);
    avcodec_parameters_to_context(ctx, st->codecpar);
    ctx->opaque = hw_fmt_ctx_opaque;
    ctx->pkt_timebase = st->time_base;

    AVBufferRef* hw_dev = NULL;
    bool using_hw = false;
#if defined(__x86_64__)
    // Intel/AMD x86_64 Macs lack hardware AV1 and 10-bit H.264 VideoToolbox decode;
    // bypass VT immediately to avoid startup probe stalls or green/corrupt frames.
    if (hw_decode) {
        if (st->codecpar->codec_id == AV_CODEC_ID_AV1 ||
            (st->codecpar->codec_id == AV_CODEC_ID_H264 &&
             (st->codecpar->bits_per_raw_sample > 8 || st->codecpar->profile == AV_PROFILE_H264_HIGH_10))) {
            hw_decode = false;
        }
    }
#endif
    if (hw_decode) {
        if (av_hwdevice_ctx_create(&hw_dev, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, NULL, NULL, 0) == 0 && hw_dev) {
            ctx->hw_device_ctx = av_buffer_ref(hw_dev);
            ctx->get_format = dk_plat_hw_get_format;
            ctx->hwaccel_flags |= AV_HWACCEL_FLAG_IGNORE_LEVEL |
                                  AV_HWACCEL_FLAG_ALLOW_HIGH_DEPTH |
                                  AV_HWACCEL_FLAG_ALLOW_PROFILE_MISMATCH;
            using_hw = true;
        }
    }
    if (!using_hw) {
        ctx->thread_count = sw_threads < 2 ? 2 : (sw_threads > 12 ? 12 : sw_threads);
        ctx->thread_type = FF_THREAD_FRAME | FF_THREAD_SLICE;
    }

    int ret = avcodec_open2(ctx, dec, NULL);
    if (ret < 0) {
        avcodec_free_context(&ctx);
        if (hw_dev) av_buffer_unref(&hw_dev);
        return ret;
    }

    if (out_dec_name && dec->name) {
        snprintf(out_dec_name, 32, "%s", dec->name);
    }
    *out_codec_ctx = ctx;
    *out_hw_ctx = hw_dev;
    *out_is_hw = using_hw;
    return 0;
}

void dk_plat_hw_dev_ctx_release(void** hw_ctx) {
    if (hw_ctx && *hw_ctx) {
        AVBufferRef* b = (AVBufferRef*)(*hw_ctx);
        av_buffer_unref(&b);
        *hw_ctx = NULL;
    }
}

static float dk_shim_pq_norm_to_nits(double e) {
    if (e <= 0.0) return 0.0f;
    const double m1 = 2610.0 / 16384.0;
    const double m2 = (2523.0 / 4096.0) * 128.0;
    const double c1 = 3424.0 / 4096.0;
    const double c2 = (2413.0 / 4096.0) * 32.0;
    const double c3 = (2392.0 / 4096.0) * 32.0;
    double ep = pow(e, 1.0 / m2);
    double num = fmax(ep - c1, 0.0);
    double den = fmax(c2 - c3 * ep, 1e-9);
    return (float)(10000.0 * pow(num / den, 1.0 / m1));
}

static void dk_shim_set_default_sdr_uniforms(DKGpuColorUniforms* u) {
    memset(u, 0, sizeof(*u));
    u->transfer_fn = 0;
    u->primaries = 0;
    u->is_full_range = 0;
    u->bit_depth = 8;
    u->source_peak_nits = 203.0f;
    u->edr_headroom = 1.0f;

    const float sy = 255.0f / 219.0f;
    const float sc = 255.0f / 224.0f;
    u->ycc_offset[0] = 16.0f / 255.0f;
    u->ycc_offset[1] = 128.0f / 255.0f;
    u->ycc_offset[2] = 128.0f / 255.0f;
    u->ycc_offset[3] = 1.0f;

    u->yuv_matrix_r0[0] = sy; u->yuv_matrix_r0[1] = 0.0f;              u->yuv_matrix_r0[2] = 1.5748f * sc;
    u->yuv_matrix_r1[0] = sy; u->yuv_matrix_r1[1] = -0.18732427f * sc; u->yuv_matrix_r1[2] = -0.46812427f * sc;
    u->yuv_matrix_r2[0] = sy; u->yuv_matrix_r2[1] = 1.8556f * sc;      u->yuv_matrix_r2[2] = 0.0f;

    u->lin_matrix_r0[0] = 1.0f;
    u->lin_matrix_r1[1] = 1.0f;
    u->lin_matrix_r2[2] = 1.0f;
}

#if defined(__APPLE__)
static bool dk_plat_hw_pool_ensure(
    CVPixelBufferPoolRef* inout_pool, int32_t* inout_w, int32_t* inout_h,
    uint32_t* inout_fmt, int width, int height, OSType pix_fmt
) {
    if (*inout_pool && *inout_w == width && *inout_h == height && *inout_fmt == (uint32_t)pix_fmt) {
        return true;
    }
    if (*inout_pool) {
        CVPixelBufferPoolRelease(*inout_pool);
        *inout_pool = NULL;
    }
    CFMutableDictionaryRef io_attrs = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks
    );
    CFMutableDictionaryRef pb_attrs = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 5, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks
    );
    CFNumberRef w_num = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &width);
    CFNumberRef h_num = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &height);
    int32_t fmt_i32 = (int32_t)pix_fmt;
    CFNumberRef fmt_num = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &fmt_i32);

    CFDictionarySetValue(pb_attrs, kCVPixelBufferWidthKey, w_num);
    CFDictionarySetValue(pb_attrs, kCVPixelBufferHeightKey, h_num);
    CFDictionarySetValue(pb_attrs, kCVPixelBufferPixelFormatTypeKey, fmt_num);
    CFDictionarySetValue(pb_attrs, kCVPixelBufferIOSurfacePropertiesKey, io_attrs);
    CFDictionarySetValue(pb_attrs, kCVPixelBufferMetalCompatibilityKey, kCFBooleanTrue);

    CVReturn status = CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, pb_attrs, inout_pool);
    CFRelease(fmt_num);
    CFRelease(h_num);
    CFRelease(w_num);
    CFRelease(pb_attrs);
    CFRelease(io_attrs);

    if (status != kCVReturnSuccess || !*inout_pool) {
        *inout_pool = NULL;
        return false;
    }
    *inout_w = width;
    *inout_h = height;
    *inout_fmt = (uint32_t)pix_fmt;
    return true;
}
#endif // defined(__APPLE__)

static void dk_shim_build_color_uniforms(
    const AVFrame* frame, const AVFormatContext* fmt, int32_t video_stream_idx,
    uint8_t stream_dovi_profile, const void* pixbuf_native, DKGpuColorUniforms* u,
    bool* out_is_hdr, bool* out_is_dovi, char out_cs_label[32]
) {
    dk_shim_set_default_sdr_uniforms(u);
    if (out_is_hdr) *out_is_hdr = false;
    if (out_is_dovi) *out_is_dovi = false;
    if (out_cs_label) out_cs_label[0] = '\0';
    if (!frame) return;

    const AVStream* st = (fmt && video_stream_idx >= 0 && (unsigned)video_stream_idx < fmt->nb_streams)
        ? fmt->streams[video_stream_idx]
        : NULL;

#if defined(__APPLE__)
    CVPixelBufferRef pixbuf = (CVPixelBufferRef)pixbuf_native;
    OSType pf = pixbuf ? CVPixelBufferGetPixelFormatType(pixbuf) : 0;
#else
    (void)pixbuf_native;
#endif

    // ADR-008 4.3: bit depth's primary signal is now the AVFrame's own pixel format --
    // for a VideoToolbox hw frame (AV_PIX_FMT_VIDEOTOOLBOX) that means the underlying
    // AVHWFramesContext::sw_format, which a future D3D11VA hwaccel exposes the same way,
    // so this part of the judgment is already platform-shared code. The pixbuf
    // pixel-format check is kept only as a defensive OR fallback (it can only ever add
    // bit_depth=10, never remove it, so it cannot regress existing output) until real
    // HDR10/HLG/DoVi hardware verification on macOS confirms it is safe to drop.
    enum AVPixelFormat decode_fmt = (enum AVPixelFormat)frame->format;
    if (decode_fmt == AV_PIX_FMT_VIDEOTOOLBOX && frame->hw_frames_ctx && frame->hw_frames_ctx->data) {
        const AVHWFramesContext* hwfc = (const AVHWFramesContext*)frame->hw_frames_ctx->data;
        decode_fmt = hwfc->sw_format;
    }
    const AVPixFmtDescriptor* decode_desc = av_pix_fmt_desc_get(decode_fmt);
    bool is_10bit_avframe = decode_desc && decode_desc->comp[0].depth > 8;

#if defined(__APPLE__)
    bool is_10bit_pixbuf = (pf == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                            pf == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange ||
                            pf == 0x78343230 || pf == 0x78663230 || pf == 0x70303130);
#else
    bool is_10bit_pixbuf = false;
#endif
    u->bit_depth = (is_10bit_avframe || is_10bit_pixbuf) ? 10 : 8;

    AVRational sar = frame->sample_aspect_ratio;
    if ((sar.num <= 0 || sar.den <= 0) && st) {
        sar = st->sample_aspect_ratio;
        if (sar.num <= 0 || sar.den <= 0) sar = st->codecpar->sample_aspect_ratio;
    }
    float sar_f = (sar.num > 0 && sar.den > 0) ? (float)av_q2d(sar) : 1.0f;
    if (!isfinite(sar_f) || sar_f <= 0.05f || sar_f > 10.0f) sar_f = 1.0f;

    enum AVColorTransferCharacteristic trc = frame->color_trc;
    if (trc == AVCOL_TRC_UNSPECIFIED && st) trc = st->codecpar->color_trc;

    enum AVColorPrimaries pri = frame->color_primaries;
    if (pri == AVCOL_PRI_UNSPECIFIED && st) pri = st->codecpar->color_primaries;

    enum AVColorSpace csp = frame->colorspace;
    if (csp == AVCOL_SPC_UNSPECIFIED && st) csp = st->codecpar->color_space;

    enum AVColorRange rng = frame->color_range;
    if (rng == AVCOL_RANGE_UNSPECIFIED && st) rng = st->codecpar->color_range;

#if defined(__APPLE__)
    if (pixbuf && trc == AVCOL_TRC_UNSPECIFIED) {
        CFTypeRef tf = CVBufferCopyAttachment(pixbuf, kCVImageBufferTransferFunctionKey, NULL);
        if (tf) {
            if (CFGetTypeID(tf) == CFStringGetTypeID()) {
                CFStringRef s = (CFStringRef)tf;
                if (CFStringCompare(s, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, 0) == kCFCompareEqualTo) {
                    trc = AVCOL_TRC_SMPTE2084;
                } else if (CFStringCompare(s, kCVImageBufferTransferFunction_ITU_R_2100_HLG, 0) == kCFCompareEqualTo) {
                    trc = AVCOL_TRC_ARIB_STD_B67;
                }
            }
            CFRelease(tf);
        }
    }
#endif

    // ADR-008 4.3: `rng` (AVFrame::color_range, falling back to the stream's
    // codecpar::color_range above) is already the AVFrame-derived primary signal here;
    // the pixbuf full-range pixel-format checks are the same kind of defensive OR
    // fallback as the bit-depth check above, kept until hardware-verified removable.
#if defined(__APPLE__)
    bool full_range = (rng == AVCOL_RANGE_JPEG ||
                       pf == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                       pf == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange ||
                       pf == 0x78663230);
#else
    bool full_range = (rng == AVCOL_RANGE_JPEG);
#endif
    u->is_full_range = full_range ? 1 : 0;

    if (trc == AVCOL_TRC_SMPTE2084) {
        u->transfer_fn = 1;
        u->source_peak_nits = 1000.0f;
        if (out_is_hdr) *out_is_hdr = true;
        if (out_cs_label) snprintf(out_cs_label, 32, "BT.2020 PQ (HDR10)");
    } else if (trc == AVCOL_TRC_ARIB_STD_B67) {
        u->transfer_fn = 2;
        u->source_peak_nits = 1000.0f;
        if (out_is_hdr) *out_is_hdr = true;
        if (out_cs_label) snprintf(out_cs_label, 32, "BT.2020 HLG");
    } else {
        u->transfer_fn = 0;
        u->source_peak_nits = 203.0f;
    }

    if (pri == AVCOL_PRI_BT2020) {
        u->primaries = 1;
    } else if (pri == AVCOL_PRI_SMPTE432 || pri == AVCOL_PRI_SMPTE431) {
        u->primaries = 2;
    } else {
        u->primaries = (u->transfer_fn != 0) ? 1 : 0;
    }

    float off_y = 0.0f, off_c = 0.5f, sy = 1.0f, sc = 1.0f;
    if (u->bit_depth >= 10) {
        if (full_range) {
            off_y = 0.0f; off_c = 512.0f / 1024.0f; sy = 1024.0f / 1023.0f; sc = 1024.0f / 1023.0f;
        } else {
            off_y = 64.0f / 1024.0f; off_c = 512.0f / 1024.0f; sy = 1024.0f / 876.0f; sc = 1024.0f / 896.0f;
        }
    } else {
        if (full_range) {
            off_y = 0.0f; off_c = 128.0f / 255.0f; sy = 1.0f; sc = 1.0f;
        } else {
            off_y = 16.0f / 255.0f; off_c = 128.0f / 255.0f; sy = 255.0f / 219.0f; sc = 255.0f / 224.0f;
        }
    }
    u->ycc_offset[0] = off_y;
    u->ycc_offset[1] = off_c;
    u->ycc_offset[2] = off_c;
    u->ycc_offset[3] = sar_f;

    bool use_2020_mtx = (csp == AVCOL_SPC_BT2020_NCL || csp == AVCOL_SPC_BT2020_CL ||
                         (csp == AVCOL_SPC_UNSPECIFIED && u->primaries == 1));
    bool use_601_mtx = (csp == AVCOL_SPC_BT470BG || csp == AVCOL_SPC_SMPTE170M ||
                        (csp == AVCOL_SPC_UNSPECIFIED && u->primaries == 0 && frame->height > 0 && frame->height <= 576));

    if (use_2020_mtx) {
        u->yuv_matrix_r0[0] = sy; u->yuv_matrix_r0[1] = 0.0f;              u->yuv_matrix_r0[2] = 1.4746f * sc;
        u->yuv_matrix_r1[0] = sy; u->yuv_matrix_r1[1] = -0.16455313f * sc; u->yuv_matrix_r1[2] = -0.57135313f * sc;
        u->yuv_matrix_r2[0] = sy; u->yuv_matrix_r2[1] = 1.8814f * sc;      u->yuv_matrix_r2[2] = 0.0f;
    } else if (use_601_mtx) {
        u->yuv_matrix_r0[0] = sy; u->yuv_matrix_r0[1] = 0.0f;              u->yuv_matrix_r0[2] = 1.402f * sc;
        u->yuv_matrix_r1[0] = sy; u->yuv_matrix_r1[1] = -0.34413629f * sc; u->yuv_matrix_r1[2] = -0.71413629f * sc;
        u->yuv_matrix_r2[0] = sy; u->yuv_matrix_r2[1] = 1.772f * sc;       u->yuv_matrix_r2[2] = 0.0f;
    } else {
        u->yuv_matrix_r0[0] = sy; u->yuv_matrix_r0[1] = 0.0f;              u->yuv_matrix_r0[2] = 1.5748f * sc;
        u->yuv_matrix_r1[0] = sy; u->yuv_matrix_r1[1] = -0.18732427f * sc; u->yuv_matrix_r1[2] = -0.46812427f * sc;
        u->yuv_matrix_r2[0] = sy; u->yuv_matrix_r2[1] = 1.8556f * sc;      u->yuv_matrix_r2[2] = 0.0f;
    }

    const AVFrameSideData* mdm_sd = av_frame_get_side_data(frame, AV_FRAME_DATA_MASTERING_DISPLAY_METADATA);
    if (mdm_sd && mdm_sd->data) {
        const AVMasteringDisplayMetadata* mdm = (const AVMasteringDisplayMetadata*)mdm_sd->data;
        if (mdm->has_luminance) {
            double max_l = av_q2d(mdm->max_luminance);
            if (max_l >= 100.0 && max_l <= 10000.0) u->source_peak_nits = (float)max_l;
        }
    }
    const AVFrameSideData* cll_sd = av_frame_get_side_data(frame, AV_FRAME_DATA_CONTENT_LIGHT_LEVEL);
    if (cll_sd && cll_sd->data) {
        const AVContentLightMetadata* cll = (const AVContentLightMetadata*)cll_sd->data;
        if (cll->MaxCLL >= 150 && cll->MaxCLL <= 10000) u->source_peak_nits = (float)cll->MaxCLL;
    }

    const AVFrameSideData* dovi_sd = av_frame_get_side_data(frame, AV_FRAME_DATA_DOVI_METADATA);
    if (dovi_sd && dovi_sd->data) {
        const AVDOVIMetadata* dovi = (const AVDOVIMetadata*)dovi_sd->data;
        const AVDOVIRpuDataHeader* hdr = av_dovi_get_header(dovi);
        const AVDOVIDataMapping* mapping = av_dovi_get_mapping(dovi);
        const AVDOVIColorMetadata* color = av_dovi_get_color(dovi);

        if (out_is_dovi) *out_is_dovi = true;
        if (out_is_hdr) *out_is_hdr = true;
        if (out_cs_label) {
            snprintf(out_cs_label, 32, stream_dovi_profile == 5 ? "Dolby Vision P5" : "Dolby Vision P8");
        }

        if (color) {
            double m00 = av_q2d(color->ycc_to_rgb_matrix[0]);
            if (fabs(m00) > 0.01 && (stream_dovi_profile == 5 || u->transfer_fn == 1)) {
                u->use_dovi_chain = 1;
                u->transfer_fn = 1;
                u->primaries = 1;

                u->ycc_offset[0] = (float)av_q2d(color->ycc_to_rgb_offset[0]);
                u->ycc_offset[1] = (float)av_q2d(color->ycc_to_rgb_offset[1]);
                u->ycc_offset[2] = (float)av_q2d(color->ycc_to_rgb_offset[2]);
                u->ycc_offset[3] = sar_f;

                u->yuv_matrix_r0[0] = (float)av_q2d(color->ycc_to_rgb_matrix[0]);
                u->yuv_matrix_r0[1] = (float)av_q2d(color->ycc_to_rgb_matrix[1]);
                u->yuv_matrix_r0[2] = (float)av_q2d(color->ycc_to_rgb_matrix[2]);
                u->yuv_matrix_r1[0] = (float)av_q2d(color->ycc_to_rgb_matrix[3]);
                u->yuv_matrix_r1[1] = (float)av_q2d(color->ycc_to_rgb_matrix[4]);
                u->yuv_matrix_r1[2] = (float)av_q2d(color->ycc_to_rgb_matrix[5]);
                u->yuv_matrix_r2[0] = (float)av_q2d(color->ycc_to_rgb_matrix[6]);
                u->yuv_matrix_r2[1] = (float)av_q2d(color->ycc_to_rgb_matrix[7]);
                u->yuv_matrix_r2[2] = (float)av_q2d(color->ycc_to_rgb_matrix[8]);

                const double hpe_lms2rgb[3][3] = {
                    {  3.06441879, -2.16597676,  0.10155818 },
                    { -0.65612108,  1.78554118, -0.12943749 },
                    {  0.01736321, -0.04725154,  1.03004253 }
                };
                double r2l[3][3];
                for (int r = 0; r < 3; r++) {
                    for (int c = 0; c < 3; c++) {
                        r2l[r][c] = av_q2d(color->rgb_to_lms_matrix[r * 3 + c]);
                    }
                }
                for (int c = 0; c < 3; c++) {
                    u->lin_matrix_r0[c] = (float)(hpe_lms2rgb[0][0] * r2l[0][c] + hpe_lms2rgb[0][1] * r2l[1][c] + hpe_lms2rgb[0][2] * r2l[2][c]);
                    u->lin_matrix_r1[c] = (float)(hpe_lms2rgb[1][0] * r2l[0][c] + hpe_lms2rgb[1][1] * r2l[1][c] + hpe_lms2rgb[1][2] * r2l[2][c]);
                    u->lin_matrix_r2[c] = (float)(hpe_lms2rgb[2][0] * r2l[0][c] + hpe_lms2rgb[2][1] * r2l[1][c] + hpe_lms2rgb[2][2] * r2l[2][c]);
                }
            }

            if (color->source_max_pq > 0) {
                float src_nits = dk_shim_pq_norm_to_nits((double)color->source_max_pq / 4095.0);
                if (src_nits >= 150.0f && src_nits <= 10000.0f) {
                    if (u->source_peak_nits >= 999.0f || src_nits < u->source_peak_nits) {
                        u->source_peak_nits = src_nits;
                    }
                }
            }
        }

        const AVDOVIDmData* l6 = av_dovi_find_level(dovi, 6);
        if (l6) {
            if (l6->l6.max_cll >= 150 && l6->l6.max_cll <= 10000) {
                u->source_peak_nits = (float)l6->l6.max_cll;
            } else if (l6->l6.max_luminance >= 150 && l6->l6.max_luminance <= 10000 && u->source_peak_nits >= 999.0f) {
                u->source_peak_nits = (float)l6->l6.max_luminance;
            }
        }

        if (hdr && mapping && hdr->coef_log2_denom > 0 && hdr->coef_log2_denom <= 31) {
            const double denom = (double)(1ULL << hdr->coef_log2_denom);
            const int bl_bits = (hdr->bl_bit_depth >= 8 && hdr->bl_bit_depth <= 16) ? hdr->bl_bit_depth : 10;
            const double pivot_norm = (double)(1 << bl_bits);
            bool any_non_identity = false;

            for (int ch = 0; ch < 3; ch++) {
                const AVDOVIReshapingCurve* curve = &mapping->curves[ch];
                int npiv = curve->num_pivots > 9 ? 9 : curve->num_pivots;
                int npieces = npiv > 1 ? (npiv - 1) : 0;
                u->reshape_pieces[ch] = npieces;
                for (int p = 0; p < npiv; p++) {
                    float pv = (float)((double)curve->pivots[p] / pivot_norm);
                    if (p == npiv - 1 && pv > 0.998f) pv = 1.0f;
                    u->reshape_pivots[ch * 12 + p] = pv;
                }
                for (int pc = 0; pc < npieces && pc < 8; pc++) {
                    float c0 = 0.0f, c1 = 1.0f, c2 = 0.0f;
                    int piece_idx = ch * 8 + pc;
                    if (curve->mapping_idc[pc] == AV_DOVI_MAPPING_POLYNOMIAL) {
                        u->reshape_mmr_meta[piece_idx] = 0;
                        c0 = (float)((double)curve->poly_coef[pc][0] / denom);
                        c1 = (curve->poly_order[pc] >= 1) ? (float)((double)curve->poly_coef[pc][1] / denom) : 0.0f;
                        c2 = (curve->poly_order[pc] >= 2) ? (float)((double)curve->poly_coef[pc][2] / denom) : 0.0f;
                        if (fabsf(c0) > 1e-4f || fabsf(c1 - 1.0f) > 1e-4f || fabsf(c2) > 1e-4f) {
                            any_non_identity = true;
                        }
                    } else if (curve->mapping_idc[pc] == AV_DOVI_MAPPING_MMR) {
                        int order = curve->mmr_order[pc] < 1 ? 1 : (curve->mmr_order[pc] > 3 ? 3 : curve->mmr_order[pc]);
                        u->reshape_mmr_meta[piece_idx] = order;
                        int mbase = piece_idx * 24;
                        u->reshape_mmr_coeffs[mbase + 0] = (float)((double)curve->mmr_constant[pc] / denom);
                        for (int ord = 0; ord < order; ord++) {
                            for (int t = 0; t < 7; t++) {
                                u->reshape_mmr_coeffs[mbase + 1 + ord * 7 + t] =
                                    (float)((double)curve->mmr_coef[pc][ord][t] / denom);
                            }
                        }
                        any_non_identity = true;
                    }
                    int base = piece_idx * 4;
                    u->reshape_coeffs[base + 0] = c0;
                    u->reshape_coeffs[base + 1] = c1;
                    u->reshape_coeffs[base + 2] = c2;
                    u->reshape_coeffs[base + 3] = 0.0f;
                }
            }
            u->has_dovi_reshape = any_non_identity ? 1 : 0;
        }
    } else if (stream_dovi_profile == 5 && u->use_dovi_chain == 0) {
        u->use_dovi_chain = 1;
        u->transfer_fn = 1;
        u->primaries = 1;
        u->ycc_offset[0] = 0.0f; u->ycc_offset[1] = 0.5f; u->ycc_offset[2] = 0.5f; u->ycc_offset[3] = sar_f;
        u->yuv_matrix_r0[0] = 1.0f; u->yuv_matrix_r0[1] =  0.0975689f; u->yuv_matrix_r0[2] =  0.2052264f;
        u->yuv_matrix_r1[0] = 1.0f; u->yuv_matrix_r1[1] = -0.1138765f; u->yuv_matrix_r1[2] =  0.1332172f;
        u->yuv_matrix_r2[0] = 1.0f; u->yuv_matrix_r2[1] =  0.0326151f; u->yuv_matrix_r2[2] = -0.6768872f;
        u->lin_matrix_r0[0] =  3.0644188f; u->lin_matrix_r0[1] = -2.1659768f; u->lin_matrix_r0[2] =  0.1015582f;
        u->lin_matrix_r1[0] = -0.6561211f; u->lin_matrix_r1[1] =  1.7855412f; u->lin_matrix_r1[2] = -0.1294375f;
        u->lin_matrix_r2[0] =  0.0173632f; u->lin_matrix_r2[1] = -0.0472515f; u->lin_matrix_r2[2] =  1.0300425f;
    }
}

DKNativeFrameRef dk_shim_process_video_frame(
    const void* frame_raw, const void* fmt_raw, int32_t video_stream_idx,
    uint8_t stream_dovi_profile, double fallback_fps, double prev_pts,
    double drop_until_pts, bool* out_dropped, double* out_pts,
    void** inout_sws, void** inout_pool, int32_t* inout_pool_w,
    int32_t* inout_pool_h, uint32_t* inout_pool_fmt,
    DKGpuColorUniforms* out_color, bool* out_is_hw, bool* out_is_hdr,
    bool* out_is_dovi, char out_cs_label[32]
) {
    const AVFrame* frame = (const AVFrame*)frame_raw;
    const AVFormatContext* fmt = (const AVFormatContext*)fmt_raw;
    if (out_dropped) *out_dropped = false;
    if (!frame) return NULL;

    double pts = -1.0;
    if (fmt && video_stream_idx >= 0 && (unsigned)video_stream_idx < fmt->nb_streams) {
        double tb = av_q2d(fmt->streams[video_stream_idx]->time_base);
        if (frame->best_effort_timestamp != AV_NOPTS_VALUE) {
            pts = (double)frame->best_effort_timestamp * tb;
        } else if (frame->pts != AV_NOPTS_VALUE) {
            pts = (double)frame->pts * tb;
        }
    }
    if (pts < 0.0) {
        double safe_fps = fallback_fps > 1.0 ? fallback_fps : 24.0;
        pts = (prev_pts >= 0.0) ? (prev_pts + 1.0 / safe_fps) : 0.0;
    }
    if (out_pts) *out_pts = pts;

    if (drop_until_pts > 0.0 && pts < drop_until_pts - 0.04) {
        if (out_dropped) *out_dropped = true;
        return NULL;
    }

#if defined(__APPLE__)
    bool is_hw = (frame->format == AV_PIX_FMT_VIDEOTOOLBOX);
    if (out_is_hw) *out_is_hw = is_hw;

    CVPixelBufferRef pixbuf = NULL;
    if (is_hw) {
        pixbuf = (CVPixelBufferRef)frame->data[3];
        if (pixbuf) CVPixelBufferRetain(pixbuf);
    } else {
        int width = frame->width;
        int height = frame->height;
        if (width <= 0 || height <= 0) return NULL;

        const AVPixFmtDescriptor* desc = av_pix_fmt_desc_get((enum AVPixelFormat)frame->format);
        bool is_high_depth = (desc && desc->comp[0].depth > 8);
        enum AVPixelFormat dst_av_fmt = is_high_depth ? AV_PIX_FMT_P010LE : AV_PIX_FMT_NV12;
        OSType dst_cv_fmt = is_high_depth
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;

        bool can_direct_yuv420p = (frame->format == AV_PIX_FMT_YUV420P) &&
                                  (width & 1) == 0 && (height & 1) == 0 &&
                                  frame->linesize[0] > 0 && frame->linesize[1] > 0 && frame->linesize[2] > 0;
        bool can_direct_p010 = (frame->format == AV_PIX_FMT_YUV420P10LE) &&
                               (width & 1) == 0 && (height & 1) == 0 &&
                               frame->linesize[0] > 0 && frame->linesize[1] > 0 && frame->linesize[2] > 0;

        struct SwsContext* sws = (struct SwsContext*)(*inout_sws);
        if (!can_direct_yuv420p && !can_direct_p010) {
            sws = sws_getCachedContext(
                sws, width, height, (enum AVPixelFormat)frame->format,
                width, height, dst_av_fmt, SWS_FAST_BILINEAR, NULL, NULL, NULL
            );
            *inout_sws = sws;
            if (!sws) return NULL;
        }

        CVPixelBufferPoolRef pool = (CVPixelBufferPoolRef)(*inout_pool);
        if (!dk_plat_hw_pool_ensure(&pool, inout_pool_w, inout_pool_h, inout_pool_fmt, width, height, dst_cv_fmt)) {
            *inout_pool = pool;
            return NULL;
        }
        *inout_pool = pool;

        if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixbuf) != kCVReturnSuccess || !pixbuf) {
            return NULL;
        }

        CVPixelBufferLockBaseAddress(pixbuf, 0);
        uint8_t* dst_y = (uint8_t*)CVPixelBufferGetBaseAddressOfPlane(pixbuf, 0);
        uint8_t* dst_uv = (uint8_t*)CVPixelBufferGetBaseAddressOfPlane(pixbuf, 1);
        int dst_y_stride = (int)CVPixelBufferGetBytesPerRowOfPlane(pixbuf, 0);
        int dst_uv_stride = (int)CVPixelBufferGetBytesPerRowOfPlane(pixbuf, 1);

        if (can_direct_yuv420p) {
            for (int y = 0; y < height; y++) {
                memcpy(dst_y + (size_t)y * (size_t)dst_y_stride, frame->data[0] + (size_t)y * (size_t)frame->linesize[0], (size_t)width);
            }
            int cw = width >> 1;
            int ch = height >> 1;
            for (int y = 0; y < ch; y++) {
                const uint8_t* u = frame->data[1] + (size_t)y * (size_t)frame->linesize[1];
                const uint8_t* v = frame->data[2] + (size_t)y * (size_t)frame->linesize[2];
                uint8_t* uv = dst_uv + (size_t)y * (size_t)dst_uv_stride;
                for (int x = 0; x < cw; x++) {
                    uv[2 * x] = u[x];
                    uv[2 * x + 1] = v[x];
                }
            }
        } else if (can_direct_p010) {
            for (int y = 0; y < height; y++) {
                const uint16_t* sy = (const uint16_t*)(frame->data[0] + (size_t)y * (size_t)frame->linesize[0]);
                uint16_t* dy = (uint16_t*)(dst_y + (size_t)y * (size_t)dst_y_stride);
                for (int x = 0; x < width; x++) {
                    dy[x] = (uint16_t)(sy[x] << 6);
                }
            }
            int cw = width >> 1;
            int ch = height >> 1;
            for (int y = 0; y < ch; y++) {
                const uint16_t* su = (const uint16_t*)(frame->data[1] + (size_t)y * (size_t)frame->linesize[1]);
                const uint16_t* sv = (const uint16_t*)(frame->data[2] + (size_t)y * (size_t)frame->linesize[2]);
                uint16_t* duv = (uint16_t*)(dst_uv + (size_t)y * (size_t)dst_uv_stride);
                for (int x = 0; x < cw; x++) {
                    duv[2 * x] = (uint16_t)(su[x] << 6);
                    duv[2 * x + 1] = (uint16_t)(sv[x] << 6);
                }
            }
        } else {
            uint8_t* dst_data[4] = { dst_y, dst_uv, NULL, NULL };
            int dst_linesize[4] = { dst_y_stride, dst_uv_stride, 0, 0 };
            sws_scale(sws, (const uint8_t* const*)frame->data, frame->linesize, 0, height, dst_data, dst_linesize);
        }
        CVPixelBufferUnlockBaseAddress(pixbuf, 0);
    }

    if (pixbuf && out_color) {
        dk_shim_build_color_uniforms(
            frame, fmt, video_stream_idx, stream_dovi_profile, pixbuf,
            out_color, out_is_hdr, out_is_dovi, out_cs_label
        );
    }
    return pixbuf;
#else
    // Windows: D3D11VA hw passthrough not implemented yet (ADR-008/009 pending);
    // always take the software-decode path and pack into a heap-owned DKFrame
    // (2-plane NV12/P010), mirroring the Apple software branch's pixel packing
    // 1:1 so dk_frame_get_desc() exposes the exact same layout CVPixelBuffer gave.
    if (out_is_hw) *out_is_hw = false;

    int width = frame->width;
    int height = frame->height;
    if (width <= 0 || height <= 0) return NULL;

    const AVPixFmtDescriptor* desc = av_pix_fmt_desc_get((enum AVPixelFormat)frame->format);
    bool is_high_depth = (desc && desc->comp[0].depth > 8);
    enum AVPixelFormat dst_av_fmt = is_high_depth ? AV_PIX_FMT_P010LE : AV_PIX_FMT_NV12;

    bool can_direct_yuv420p = (frame->format == AV_PIX_FMT_YUV420P) &&
                              (width & 1) == 0 && (height & 1) == 0 &&
                              frame->linesize[0] > 0 && frame->linesize[1] > 0 && frame->linesize[2] > 0;
    bool can_direct_p010 = (frame->format == AV_PIX_FMT_YUV420P10LE) &&
                           (width & 1) == 0 && (height & 1) == 0 &&
                           frame->linesize[0] > 0 && frame->linesize[1] > 0 && frame->linesize[2] > 0;

    struct SwsContext* sws = (struct SwsContext*)(*inout_sws);
    if (!can_direct_yuv420p && !can_direct_p010) {
        sws = sws_getCachedContext(
            sws, width, height, (enum AVPixelFormat)frame->format,
            width, height, dst_av_fmt, SWS_FAST_BILINEAR, NULL, NULL, NULL
        );
        *inout_sws = sws;
        if (!sws) return NULL;
    }

    size_t bpp = is_high_depth ? 2 : 1;
    int dst_y_stride = width * (int)bpp;
    int dst_uv_stride = dst_y_stride;
    size_t y_size = (size_t)dst_y_stride * (size_t)height;
    size_t uv_size = (size_t)dst_uv_stride * (size_t)(height / 2);

    DKFrame* dkf = (DKFrame*)calloc(1, sizeof(DKFrame));
    if (!dkf) return NULL;
    uint8_t* plane_buf = (uint8_t*)av_malloc(y_size + uv_size);
    if (!plane_buf) {
        free(dkf);
        return NULL;
    }
    uint8_t* dst_y = plane_buf;
    uint8_t* dst_uv = plane_buf + y_size;

    if (can_direct_yuv420p) {
        for (int y = 0; y < height; y++) {
            memcpy(dst_y + (size_t)y * (size_t)dst_y_stride, frame->data[0] + (size_t)y * (size_t)frame->linesize[0], (size_t)width);
        }
        int cw = width >> 1;
        int ch = height >> 1;
        for (int y = 0; y < ch; y++) {
            const uint8_t* u = frame->data[1] + (size_t)y * (size_t)frame->linesize[1];
            const uint8_t* v = frame->data[2] + (size_t)y * (size_t)frame->linesize[2];
            uint8_t* uv = dst_uv + (size_t)y * (size_t)dst_uv_stride;
            for (int x = 0; x < cw; x++) {
                uv[2 * x] = u[x];
                uv[2 * x + 1] = v[x];
            }
        }
    } else if (can_direct_p010) {
        for (int y = 0; y < height; y++) {
            const uint16_t* sy = (const uint16_t*)(frame->data[0] + (size_t)y * (size_t)frame->linesize[0]);
            uint16_t* dy = (uint16_t*)(dst_y + (size_t)y * (size_t)dst_y_stride);
            for (int x = 0; x < width; x++) {
                dy[x] = (uint16_t)(sy[x] << 6);
            }
        }
        int cw = width >> 1;
        int ch = height >> 1;
        for (int y = 0; y < ch; y++) {
            const uint16_t* su = (const uint16_t*)(frame->data[1] + (size_t)y * (size_t)frame->linesize[1]);
            const uint16_t* sv = (const uint16_t*)(frame->data[2] + (size_t)y * (size_t)frame->linesize[2]);
            uint16_t* duv = (uint16_t*)(dst_uv + (size_t)y * (size_t)dst_uv_stride);
            for (int x = 0; x < cw; x++) {
                duv[2 * x] = (uint16_t)(su[x] << 6);
                duv[2 * x + 1] = (uint16_t)(sv[x] << 6);
            }
        }
    } else {
        uint8_t* dst_data[4] = { dst_y, dst_uv, NULL, NULL };
        int dst_linesize[4] = { dst_y_stride, dst_uv_stride, 0, 0 };
        sws_scale(sws, (const uint8_t* const*)frame->data, frame->linesize, 0, height, dst_data, dst_linesize);
    }

    dkf->plane_buf = plane_buf;
    dkf->width = width;
    dkf->height = height;
    dkf->y_stride = dst_y_stride;
    dkf->uv_stride = dst_uv_stride;
    dkf->kind = is_high_depth ? DK_FRAME_CPU_P010 : DK_FRAME_CPU_NV12;
    dkf->refcount = 1;

    if (out_color) {
        dk_shim_build_color_uniforms(
            frame, fmt, video_stream_idx, stream_dovi_profile, NULL,
            out_color, out_is_hdr, out_is_dovi, out_cs_label
        );
    }
    return (DKNativeFrameRef)dkf;
#endif
}
