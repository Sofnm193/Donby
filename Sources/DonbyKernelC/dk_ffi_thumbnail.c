// Persistent FFmpeg + VideoToolbox thumbnailer for timeline scrubbing previews
// (local/downloaded files & cache-only ChunkStore AVIO).

#include "dk_ffi_shim_internal.h"

#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/hwcontext.h>
#include <libswscale/swscale.h>
#ifdef __APPLE__
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <CoreVideo/CoreVideo.h>
#include <VideoToolbox/VideoToolbox.h>
#endif
#include <math.h>
#include "platform/dk_compat.h"
#include <stdlib.h>
#include <string.h>

#define DK_THUMB_AVIO_BUF_SIZE (64 * 1024)

#ifdef __APPLE__
typedef struct DKShimThumbnailer {
    AVFormatContext* fmt_ctx;
    void* custom_avio;
    void* disc_ctx;
    int video_stream_idx;
    AVCodecContext* codec_ctx;
    AVBufferRef* hw_dev_ctx;
    AVPacket* pkt;
    AVFrame* frame;

    // Hardware downscale path (VideoToolbox CVPixelBuffer -> small 32BGRA CVPixelBuffer)
    VTPixelTransferSessionRef vt_transfer;
    CVPixelBufferRef vt_dst_pb;
    int vt_dst_w;
    int vt_dst_h;

    // Software fallback path
    struct SwsContext* sws;
    int sws_src_w;
    int sws_src_h;
    int sws_src_fmt;
    int sws_dst_w;
    int sws_dst_h;

    bool is_store_backed;
    bool using_hw;
    void* io_opaque;
    DKShimThumbReadFn io_read;
    DKShimThumbSeekFn io_seek;
} DKShimThumbnailer;

static dk_plat_once_t g_thumb_lut_once = DK_PLAT_ONCE_INIT;
static uint8_t g_pq_to_srgb_lut[256];
static uint8_t g_hlg_to_srgb_lut[256];

static uint8_t linear_to_srgb_u8(double linear) {
    if (linear <= 0.0) return 0;
    if (linear >= 1.0) return 255;
    double srgb = (linear <= 0.0031308)
        ? (linear * 12.92)
        : (1.055 * pow(linear, 1.0 / 2.4) - 0.055);
    int v = (int)lrint(srgb * 255.0);
    if (v < 0) return 0;
    if (v > 255) return 255;
    return (uint8_t)v;
}

static void init_hdr_preview_luts(void) {
    const double m1 = 2610.0 / 16384.0;
    const double m2 = 2523.0 / 32.0;
    const double c1 = 3424.0 / 4096.0;
    const double c2 = 2413.0 / 128.0;
    const double c3 = 2392.0 / 128.0;

    for (int i = 0; i < 256; i++) {
        double e = (double)i / 255.0;

        double ep = pow(e, 1.0 / m2);
        double num = fmax(ep - c1, 0.0);
        double den = fmax(c2 - c3 * ep, 1e-9);
        double nits = pow(num / den, 1.0 / m1) * 10000.0;
        double l_pq = nits / 220.0;
        double mapped_pq = l_pq / (1.0 + l_pq * 0.65);
        g_pq_to_srgb_lut[i] = linear_to_srgb_u8(mapped_pq);

        double l_hlg = (e <= 0.5)
            ? (e * e / 3.0)
            : ((exp((e - 0.55991073) / 0.17883277) + 0.28466892) / 12.0);
        double scaled_hlg = l_hlg * 2.2;
        double mapped_hlg = scaled_hlg / (1.0 + scaled_hlg * 0.55);
        g_hlg_to_srgb_lut[i] = linear_to_srgb_u8(mapped_hlg);
    }
}

static void apply_hdr_preview_lut_rgba(uint8_t* rgba, size_t pixel_count, enum AVColorTransferCharacteristic trc) {
    const uint8_t* lut = NULL;
    if (trc == AVCOL_TRC_SMPTE2084) {
        dk_plat_once(&g_thumb_lut_once, init_hdr_preview_luts);
        lut = g_pq_to_srgb_lut;
    } else if (trc == AVCOL_TRC_ARIB_STD_B67) {
        dk_plat_once(&g_thumb_lut_once, init_hdr_preview_luts);
        lut = g_hlg_to_srgb_lut;
    } else {
        return;
    }
    for (size_t i = 0; i < pixel_count; i++) {
        size_t off = i * 4;
        rgba[off + 0] = lut[rgba[off + 0]];
        rgba[off + 1] = lut[rgba[off + 1]];
        rgba[off + 2] = lut[rgba[off + 2]];
    }
}

static enum AVPixelFormat dk_thumb_get_hw_format(AVCodecContext* ctx, const enum AVPixelFormat* pix_fmts) {
    (void)ctx;
    for (const enum AVPixelFormat* p = pix_fmts; *p != AV_PIX_FMT_NONE; p++) {
        if (*p == AV_PIX_FMT_VIDEOTOOLBOX) {
            return *p;
        }
    }
    for (const enum AVPixelFormat* p = pix_fmts; *p != AV_PIX_FMT_NONE; p++) {
        if (*p != AV_PIX_FMT_VIDEOTOOLBOX) {
            return *p;
        }
    }
    return AV_PIX_FMT_NONE;
}

static int dk_thumb_avio_read(void* opaque, uint8_t* buf, int buf_size) {
    DKShimThumbnailer* th = (DKShimThumbnailer*)opaque;
    if (!th || !th->io_read) return AVERROR_EOF;
    int32_t n = th->io_read(th->io_opaque, buf, (int32_t)buf_size);
    if (n <= 0) return AVERROR_EOF;
    return (int)n;
}

static int64_t dk_thumb_avio_seek(void* opaque, int64_t offset, int whence) {
    DKShimThumbnailer* th = (DKShimThumbnailer*)opaque;
    if (!th || !th->io_seek) return -1;
    int32_t norm_whence = (whence == AVSEEK_SIZE) ? 65536 : (whence & ~AVSEEK_FORCE);
    return th->io_seek(th->io_opaque, offset, norm_whence);
}

static bool dk_thumb_init_decoder(DKShimThumbnailer* th) {
    AVFormatContext* fmt = th->fmt_ctx;
    int v_idx = av_find_best_stream(fmt, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    if (v_idx < 0) return false;
    th->video_stream_idx = v_idx;

    for (unsigned i = 0; i < fmt->nb_streams; i++) {
        if ((int)i != v_idx) {
            fmt->streams[i]->discard = AVDISCARD_ALL;
        }
    }

    AVStream* st = fmt->streams[v_idx];
    const AVCodec* decoder = avcodec_find_decoder(st->codecpar->codec_id);
    if (!decoder) return false;

    AVCodecContext* codec_ctx = avcodec_alloc_context3(decoder);
    if (!codec_ctx) return false;
    if (avcodec_parameters_to_context(codec_ctx, st->codecpar) < 0) {
        avcodec_free_context(&codec_ctx);
        return false;
    }

    bool try_hw = true;
#if defined(__x86_64__)
    if (st->codecpar->codec_id == AV_CODEC_ID_AV1 ||
        (st->codecpar->codec_id == AV_CODEC_ID_H264 &&
         (st->codecpar->bits_per_raw_sample > 8 || st->codecpar->profile == AV_PROFILE_H264_HIGH_10))) {
        try_hw = false;
    }
#endif

    AVBufferRef* hw_dev = NULL;
    if (try_hw && av_hwdevice_ctx_create(&hw_dev, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, NULL, NULL, 0) == 0 && hw_dev) {
        codec_ctx->hw_device_ctx = av_buffer_ref(hw_dev);
        codec_ctx->get_format = dk_thumb_get_hw_format;
        codec_ctx->hwaccel_flags |= AV_HWACCEL_FLAG_IGNORE_LEVEL |
                                    AV_HWACCEL_FLAG_ALLOW_HIGH_DEPTH |
                                    AV_HWACCEL_FLAG_ALLOW_PROFILE_MISMATCH;
        th->using_hw = true;
    } else {
        codec_ctx->thread_count = 2;
        codec_ctx->skip_loop_filter = AVDISCARD_ALL;
    }
    codec_ctx->skip_frame = AVDISCARD_NONKEY;
    codec_ctx->flags2 |= AV_CODEC_FLAG2_FAST;

    if (avcodec_open2(codec_ctx, decoder, NULL) < 0) {
        avcodec_free_context(&codec_ctx);
        if (hw_dev) av_buffer_unref(&hw_dev);
        return false;
    }

    AVPacket* pkt = av_packet_alloc();
    AVFrame* frame = av_frame_alloc();
    if (!pkt || !frame) {
        av_packet_free(&pkt);
        av_frame_free(&frame);
        avcodec_free_context(&codec_ctx);
        if (hw_dev) av_buffer_unref(&hw_dev);
        return false;
    }

    th->codec_ctx = codec_ctx;
    th->hw_dev_ctx = hw_dev;
    th->pkt = pkt;
    th->frame = frame;
    return true;
}

static bool dk_thumb_open_fast_local_file(const char* path, AVFormatContext** out_fmt) {
    AVFormatContext* fmt = avformat_alloc_context();
    if (!fmt) return false;
    fmt->probesize = 2 * 1024 * 1024;
    fmt->max_analyze_duration = (int64_t)(1.5 * AV_TIME_BASE);
    if (avformat_open_input(&fmt, path, NULL, NULL) < 0) {
        return false;
    }
    for (unsigned i = 0; i < fmt->nb_streams; i++) {
        if (fmt->streams[i]->codecpar->codec_type != AVMEDIA_TYPE_VIDEO) {
            fmt->streams[i]->discard = AVDISCARD_ALL;
        }
    }
    if (avformat_find_stream_info(fmt, NULL) < 0) {
        avformat_close_input(&fmt);
        return false;
    }
    *out_fmt = fmt;
    return true;
}

static bool dk_thumb_is_disc_path(const char* path) {
    size_t len = strlen(path);
    if (len >= 4 && strcasecmp(path + len - 4, ".iso") == 0) return true;
    if (strstr(path, "/BDMV") != NULL || strstr(path, "/VIDEO_TS") != NULL) return true;
    return false;
}

void* dk_shim_thumbnailer_open_path(const char* path) {
    if (!path || !path[0]) return NULL;
    DKShimThumbnailer* th = (DKShimThumbnailer*)calloc(1, sizeof(DKShimThumbnailer));
    if (!th) return NULL;
    th->video_stream_idx = -1;

    void* fmt_raw = NULL;
    void* disc_avio = NULL;
    void* disc_ctx = NULL;

    if (path[0] == '/' && !dk_thumb_is_disc_path(path)) {
        AVFormatContext* fast_fmt = NULL;
        if (dk_thumb_open_fast_local_file(path, &fast_fmt)) {
            fmt_raw = fast_fmt;
        }
    }
    if (!fmt_raw) {
        if (!dk_disc_open_thumbnail_input(path, &fmt_raw, &disc_avio, &disc_ctx)) {
            free(th);
            return NULL;
        }
    }

    th->fmt_ctx = (AVFormatContext*)fmt_raw;
    th->custom_avio = disc_avio;
    th->disc_ctx = disc_ctx;
    th->is_store_backed = false;

    if (!dk_thumb_init_decoder(th)) {
        dk_shim_thumbnailer_close(th);
        return NULL;
    }
    return th;
}

void* dk_shim_thumbnailer_open_custom_io(
    void* io_opaque,
    DKShimThumbReadFn io_read,
    DKShimThumbSeekFn io_seek
) {
    if (!io_opaque || !io_read || !io_seek) return NULL;
    DKShimThumbnailer* th = (DKShimThumbnailer*)calloc(1, sizeof(DKShimThumbnailer));
    if (!th) return NULL;
    th->video_stream_idx = -1;
    th->is_store_backed = true;
    th->io_opaque = io_opaque;
    th->io_read = io_read;
    th->io_seek = io_seek;

    uint8_t* avio_buf = (uint8_t*)av_malloc(DK_THUMB_AVIO_BUF_SIZE);
    if (!avio_buf) {
        free(th);
        return NULL;
    }
    AVIOContext* avio = avio_alloc_context(
        avio_buf, DK_THUMB_AVIO_BUF_SIZE, 0, th, dk_thumb_avio_read, NULL, dk_thumb_avio_seek
    );
    if (!avio) {
        av_free(avio_buf);
        free(th);
        return NULL;
    }

    AVFormatContext* fmt = avformat_alloc_context();
    if (!fmt) {
        av_freep(&avio->buffer);
        avio_context_free(&avio);
        free(th);
        return NULL;
    }
    fmt->pb = avio;
    fmt->flags |= AVFMT_FLAG_CUSTOM_IO;
    fmt->probesize = 2 * 1024 * 1024;
    fmt->max_analyze_duration = (int64_t)(1.5 * AV_TIME_BASE);

    if (avformat_open_input(&fmt, "", NULL, NULL) < 0) {
        av_freep(&avio->buffer);
        avio_context_free(&avio);
        free(th);
        return NULL;
    }

    for (unsigned i = 0; i < fmt->nb_streams; i++) {
        if (fmt->streams[i]->codecpar->codec_type != AVMEDIA_TYPE_VIDEO) {
            fmt->streams[i]->discard = AVDISCARD_ALL;
        }
    }

    if (avformat_find_stream_info(fmt, NULL) < 0) {
        void* fmt_raw = fmt;
        void* avio_raw = avio;
        void* disc_raw = NULL;
        dk_shim_close_format(&fmt_raw, &avio_raw, &disc_raw);
        free(th);
        return NULL;
    }

    th->fmt_ctx = fmt;
    th->custom_avio = avio;
    if (!dk_thumb_init_decoder(th)) {
        dk_shim_thumbnailer_close(th);
        return NULL;
    }
    return th;
}

static CGImageRef dk_thumb_convert_vt_pixbuf_to_cgimage(
    DKShimThumbnailer* th,
    CVPixelBufferRef src_pb,
    int dst_w,
    int dst_h
) {
    if (!src_pb) return NULL;

    if (!th->vt_transfer) {
        if (VTPixelTransferSessionCreate(kCFAllocatorDefault, &th->vt_transfer) != noErr || !th->vt_transfer) {
            return NULL;
        }
        VTSessionSetProperty(th->vt_transfer, kVTPixelTransferPropertyKey_ScalingMode, kVTScalingMode_Normal);
        VTSessionSetProperty(th->vt_transfer, kVTPixelTransferPropertyKey_DestinationColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2);
        VTSessionSetProperty(th->vt_transfer, kVTPixelTransferPropertyKey_DestinationTransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2);
        VTSessionSetProperty(th->vt_transfer, kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2);
    }

    if (!th->vt_dst_pb || th->vt_dst_w != dst_w || th->vt_dst_h != dst_h) {
        if (th->vt_dst_pb) {
            CVPixelBufferRelease(th->vt_dst_pb);
            th->vt_dst_pb = NULL;
        }
        CFMutableDictionaryRef attrs = CFDictionaryCreateMutable(
            kCFAllocatorDefault, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks
        );
        if (!attrs) return NULL;
        CFDictionarySetValue(attrs, kCVPixelBufferCGImageCompatibilityKey, kCFBooleanTrue);
        CFDictionarySetValue(attrs, kCVPixelBufferIOSurfacePropertiesKey, CFDictionaryCreate(
            kCFAllocatorDefault, NULL, NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks
        ));
        // Clean up nested empty dict cleanly via CFRelease after CVPixelBufferCreate
        CFTypeRef iosurf_dict = CFDictionaryGetValue(attrs, kCVPixelBufferIOSurfacePropertiesKey);
        CVReturn cv_ret = CVPixelBufferCreate(
            kCFAllocatorDefault, (size_t)dst_w, (size_t)dst_h,
            kCVPixelFormatType_32BGRA, attrs, &th->vt_dst_pb
        );
        if (iosurf_dict) CFRelease(iosurf_dict);
        CFRelease(attrs);
        if (cv_ret != kCVReturnSuccess || !th->vt_dst_pb) {
            th->vt_dst_pb = NULL;
            return NULL;
        }
        th->vt_dst_w = dst_w;
        th->vt_dst_h = dst_h;
    }

    if (VTPixelTransferSessionTransferImage(th->vt_transfer, src_pb, th->vt_dst_pb) != noErr) {
        return NULL;
    }

    if (CVPixelBufferLockBaseAddress(th->vt_dst_pb, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
        return NULL;
    }
    const uint8_t* base = (const uint8_t*)CVPixelBufferGetBaseAddress(th->vt_dst_pb);
    size_t bytes_per_row = CVPixelBufferGetBytesPerRow(th->vt_dst_pb);
    size_t total_bytes = bytes_per_row * (size_t)dst_h;
    CGImageRef cg_img = NULL;
    if (base && total_bytes > 0) {
        CFDataRef cf_data = CFDataCreate(kCFAllocatorDefault, base, (CFIndex)total_bytes);
        if (cf_data) {
            CGDataProviderRef provider = CGDataProviderCreateWithCFData(cf_data);
            CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            if (provider && cs) {
                cg_img = CGImageCreate(
                    (size_t)dst_w, (size_t)dst_h, 8, 32, bytes_per_row, cs,
                    (CGBitmapInfo)kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little,
                    provider, NULL, true, kCGRenderingIntentDefault
                );
            }
            if (cs) CGColorSpaceRelease(cs);
            if (provider) CGDataProviderRelease(provider);
            CFRelease(cf_data);
        }
    }
    CVPixelBufferUnlockBaseAddress(th->vt_dst_pb, kCVPixelBufferLock_ReadOnly);
    return cg_img;
}

DKNativeImageRef dk_shim_thumbnailer_extract(
    void* raw_thumb,
    double target_sec,
    int32_t max_width,
    double max_pts_delta_sec,
    const bool* cache_miss_flag
) {
    DKShimThumbnailer* th = (DKShimThumbnailer*)raw_thumb;
    if (!th || !th->fmt_ctx || !th->codec_ctx || th->video_stream_idx < 0) return NULL;

    double clamped_sec = target_sec < 0.0 ? 0.0 : target_sec;
    int seek_ret = dk_shim_seek_format(th->fmt_ctx, th->disc_ctx, clamped_sec, !th->is_store_backed);
    if (seek_ret < 0 && th->is_store_backed) {
        return NULL;
    }
    avcodec_flush_buffers(th->codec_ctx);
    av_frame_unref(th->frame);

    // Fast single-keyframe drain: send the first keyframe packet and immediately flush
    // instead of decoding 4-6 extra 4K B/P frames just to push the keyframe through reorder.
    bool got_frame = false;
    bool sent_video_pkt = false;
    int non_key_seen = 0;
    int max_total_pkts = 400;
    int max_video_pkts = 24;
    while (max_total_pkts-- > 0 && max_video_pkts > 0 && av_read_frame(th->fmt_ctx, th->pkt) >= 0) {
        if (th->pkt->stream_index == th->video_stream_idx) {
            max_video_pkts--;
            bool is_key = (th->pkt->flags & AV_PKT_FLAG_KEY) != 0;
            if (!is_key && !sent_video_pkt && non_key_seen < 12) {
                non_key_seen++;
                av_packet_unref(th->pkt);
                continue;
            }
            if (avcodec_send_packet(th->codec_ctx, th->pkt) == 0) {
                sent_video_pkt = true;
                int rx = avcodec_receive_frame(th->codec_ctx, th->frame);
                if (rx == 0) {
                    got_frame = true;
                    av_packet_unref(th->pkt);
                    break;
                }
                if (is_key) {
                    // Drain this single keyframe immediately without reading more packets.
                    av_packet_unref(th->pkt);
                    avcodec_send_packet(th->codec_ctx, NULL);
                    if (avcodec_receive_frame(th->codec_ctx, th->frame) == 0) {
                        got_frame = true;
                    }
                    break;
                }
            }
        }
        av_packet_unref(th->pkt);
    }

    bool had_miss = (cache_miss_flag != NULL && *cache_miss_flag);
    if (!got_frame && sent_video_pkt && !(th->is_store_backed && had_miss)) {
        avcodec_send_packet(th->codec_ctx, NULL);
        if (avcodec_receive_frame(th->codec_ctx, th->frame) == 0) {
            got_frame = true;
        }
    }

    if (!got_frame || th->frame->width <= 0 || th->frame->height <= 0) {
        av_frame_unref(th->frame);
        return NULL;
    }

    if (max_pts_delta_sec > 0.0) {
        AVStream* st = th->fmt_ctx->streams[th->video_stream_idx];
        int64_t raw_ts = (th->frame->best_effort_timestamp != AV_NOPTS_VALUE)
            ? th->frame->best_effort_timestamp
            : th->frame->pts;
        if (raw_ts != AV_NOPTS_VALUE) {
            double pts_sec = (double)raw_ts * av_q2d(st->time_base);
            double delta = fabs(pts_sec - clamped_sec);
            if (th->fmt_ctx->start_time != AV_NOPTS_VALUE && th->fmt_ctx->start_time > 0) {
                double start_sec = (double)th->fmt_ctx->start_time / (double)AV_TIME_BASE;
                double rel_delta = fabs((pts_sec - start_sec) - clamped_sec);
                if (rel_delta < delta) delta = rel_delta;
            }
            if (isfinite(delta) && delta > max_pts_delta_sec) {
                av_frame_unref(th->frame);
                return NULL;
            }
        } else if (had_miss) {
            av_frame_unref(th->frame);
            return NULL;
        }
    }

    int src_w = th->frame->width;
    int src_h = th->frame->height;
    int disp_w = src_w;
    if (th->frame->sample_aspect_ratio.num > 0 &&
        th->frame->sample_aspect_ratio.den > 0 &&
        th->frame->sample_aspect_ratio.num != th->frame->sample_aspect_ratio.den) {
        double sar = (double)th->frame->sample_aspect_ratio.num / (double)th->frame->sample_aspect_ratio.den;
        if (sar > 0.5 && sar < 2.5) {
            disp_w = (int)lrint((double)src_w * sar);
        }
    }

    int cap_w = (max_width >= 64 && max_width <= 960) ? max_width : 320;
    int dst_w = disp_w;
    int dst_h = src_h;
    if (dst_w > cap_w) {
        dst_h = (int)lrint(((double)dst_h * (double)cap_w) / (double)dst_w);
        dst_w = cap_w;
    }
    dst_w = (dst_w / 2) * 2;
    dst_h = (dst_h / 2) * 2;
    if (dst_w < 16) dst_w = 16;
    if (dst_h < 16) dst_h = 16;

    CGImageRef result_cg = NULL;
    if (th->frame->format == AV_PIX_FMT_VIDEOTOOLBOX && th->frame->data[3] != NULL) {
        CVPixelBufferRef src_pb = (CVPixelBufferRef)th->frame->data[3];
        result_cg = dk_thumb_convert_vt_pixbuf_to_cgimage(th, src_pb, dst_w, dst_h);
    } else {
        if (!th->sws ||
            th->sws_src_w != src_w || th->sws_src_h != src_h ||
            th->sws_src_fmt != th->frame->format ||
            th->sws_dst_w != dst_w || th->sws_dst_h != dst_h) {
            if (th->sws) {
                sws_freeContext(th->sws);
                th->sws = NULL;
            }
            th->sws = sws_getContext(
                src_w, src_h, (enum AVPixelFormat)th->frame->format,
                dst_w, dst_h, AV_PIX_FMT_RGBA,
                SWS_FAST_BILINEAR, NULL, NULL, NULL
            );
            th->sws_src_w = src_w;
            th->sws_src_h = src_h;
            th->sws_src_fmt = th->frame->format;
            th->sws_dst_w = dst_w;
            th->sws_dst_h = dst_h;
        }
        if (th->sws) {
            size_t byte_len = (size_t)dst_w * (size_t)dst_h * 4;
            uint8_t* rgba_data = (uint8_t*)malloc(byte_len);
            if (rgba_data) {
                uint8_t* dst_data[4] = { rgba_data, NULL, NULL, NULL };
                int dst_linesize[4] = { dst_w * 4, 0, 0, 0 };
                sws_scale(
                    th->sws,
                    (const uint8_t* const*)th->frame->data,
                    th->frame->linesize,
                    0,
                    src_h,
                    dst_data,
                    dst_linesize
                );

                apply_hdr_preview_lut_rgba(rgba_data, (size_t)dst_w * (size_t)dst_h, th->frame->color_trc);

                CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
                CFDataRef cf_data = CFDataCreate(kCFAllocatorDefault, rgba_data, (CFIndex)byte_len);
                CGDataProviderRef provider = CGDataProviderCreateWithCFData(cf_data);

                result_cg = CGImageCreate(
                    (size_t)dst_w, (size_t)dst_h, 8, 32, (size_t)(dst_w * 4), cs,
                    (CGBitmapInfo)kCGImageAlphaNoneSkipLast | kCGBitmapByteOrderDefault,
                    provider, NULL, true, kCGRenderingIntentDefault
                );

                CGDataProviderRelease(provider);
                CFRelease(cf_data);
                CGColorSpaceRelease(cs);
                free(rgba_data);
            }
        }
    }

    av_frame_unref(th->frame);
    return result_cg;
}

bool dk_shim_thumbnailer_has_index(const void* raw_thumb) {
    const DKShimThumbnailer* th = (const DKShimThumbnailer*)raw_thumb;
    if (!th || !th->fmt_ctx || th->video_stream_idx < 0) return false;
    if ((unsigned)th->video_stream_idx >= th->fmt_ctx->nb_streams) return false;
    const AVStream* st = th->fmt_ctx->streams[th->video_stream_idx];
    if (!st) return false;
    int n = avformat_index_get_entries_count(st);
    if (n <= 0) return false;
    if (n >= 16) return true;
    double dur_sec = (th->fmt_ctx->duration != AV_NOPTS_VALUE && th->fmt_ctx->duration > 0)
        ? ((double)th->fmt_ctx->duration / (double)AV_TIME_BASE)
        : 0.0;
    return (dur_sec > 0.0 && dur_sec < 60.0);
}

bool dk_shim_thumbnailer_load_index(void* raw_thumb) {
    DKShimThumbnailer* th = (DKShimThumbnailer*)raw_thumb;
    if (!th || !th->fmt_ctx || th->video_stream_idx < 0) return false;
    if (dk_shim_thumbnailer_has_index(th)) return true;

    // Trigger deferred container index loading (e.g. Matroska Cues at EOF) via a seek near start
    // so only the index tail is fetched without touching mid-file media chunks.
    double dur_sec = (th->fmt_ctx->duration != AV_NOPTS_VALUE && th->fmt_ctx->duration > 0)
        ? ((double)th->fmt_ctx->duration / (double)AV_TIME_BASE)
        : 0.0;
    double probe_sec = (dur_sec > 10.0) ? 1.0 : 0.0;
    (void)dk_shim_seek_format(th->fmt_ctx, th->disc_ctx, probe_sec, false);
    if (th->codec_ctx) {
        avcodec_flush_buffers(th->codec_ctx);
    }
    return dk_shim_thumbnailer_has_index(th);
}

void dk_shim_thumbnailer_close(void* raw_thumb) {
    DKShimThumbnailer* th = (DKShimThumbnailer*)raw_thumb;
    if (!th) return;
    if (th->vt_transfer) {
        VTPixelTransferSessionInvalidate(th->vt_transfer);
        CFRelease(th->vt_transfer);
        th->vt_transfer = NULL;
    }
    if (th->vt_dst_pb) {
        CVPixelBufferRelease(th->vt_dst_pb);
        th->vt_dst_pb = NULL;
    }
    if (th->sws) {
        sws_freeContext(th->sws);
        th->sws = NULL;
    }
    if (th->frame) {
        av_frame_free(&th->frame);
    }
    if (th->pkt) {
        av_packet_free(&th->pkt);
    }
    if (th->codec_ctx) {
        avcodec_free_context(&th->codec_ctx);
    }
    if (th->hw_dev_ctx) {
        av_buffer_unref(&th->hw_dev_ctx);
    }
    void* fmt_raw = th->fmt_ctx;
    void* avio_raw = th->custom_avio;
    void* disc_raw = th->disc_ctx;
    dk_shim_close_format(&fmt_raw, &avio_raw, &disc_raw);
    th->fmt_ctx = NULL;
    th->custom_avio = NULL;
    th->disc_ctx = NULL;
    free(th);
}
#else

void* dk_shim_thumbnailer_open_path(const char* path) {
    (void)path;
    return NULL;
}

void* dk_shim_thumbnailer_open_custom_io(
    void* io_opaque,
    DKShimThumbReadFn io_read,
    DKShimThumbSeekFn io_seek
) {
    (void)io_opaque;
    (void)io_read;
    (void)io_seek;
    return NULL;
}

DKNativeImageRef dk_shim_thumbnailer_extract(
    void* raw_thumb,
    double target_sec,
    int32_t max_width,
    double max_pts_delta_sec,
    const bool* cache_miss_flag
) {
    (void)raw_thumb;
    (void)target_sec;
    (void)max_width;
    (void)max_pts_delta_sec;
    (void)cache_miss_flag;
    return NULL;
}

bool dk_shim_thumbnailer_has_index(const void* raw_thumb) {
    (void)raw_thumb;
    return false;
}

bool dk_shim_thumbnailer_load_index(void* raw_thumb) {
    (void)raw_thumb;
    return false;
}

void dk_shim_thumbnailer_close(void* raw_thumb) {
    (void)raw_thumb;
}

#endif
