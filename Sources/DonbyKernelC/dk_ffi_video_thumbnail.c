#include "dk_ffi_shim_internal.h"

#include <stdbool.h>
#include <stdlib.h>

#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
#include <libswscale/swscale.h>

#ifdef __APPLE__
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#endif

// -----------------------------------------------------------------------------
// One-shot Library Poster Thumbnail Extraction
// -----------------------------------------------------------------------------
// Split out of dk_ffi_video.c (which hit AGENTS.md's 800-line cap) with no
// changes to the function body: open input (delegating disc/.iso/BDMV/
// VIDEO_TS and HTTP(S) opening to dk_disc_open_thumbnail_input), seek,
// decode a handful of packets looking for one usable video frame, downscale
// with swscale to at most 640px wide, and hand back a CGImageRef. This is
// the single-frame "poster" thumbnail path used for the media library grid;
// the persistent scrubber-timeline thumbnailer lives in dk_ffi_thumbnail.c.

#ifdef __APPLE__
DKNativeImageRef dk_shim_extract_thumbnail(const char* path, double target_sec) {
    if (!path || !path[0]) return NULL;

    void* fmt_raw = NULL;
    void* disc_avio = NULL;
    void* disc_ctx = NULL;
    if (!dk_disc_open_thumbnail_input(path, &fmt_raw, &disc_avio, &disc_ctx)) {
        return NULL;
    }
    AVFormatContext* fmt_ctx = (AVFormatContext*)fmt_raw;

    int video_stream_idx = av_find_best_stream(fmt_ctx, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    if (video_stream_idx < 0) {
        dk_shim_close_format(&fmt_raw, &disc_avio, &disc_ctx);
        return NULL;
    }

    AVStream* st = fmt_ctx->streams[video_stream_idx];
    const AVCodec* decoder = avcodec_find_decoder(st->codecpar->codec_id);
    if (!decoder) {
        dk_shim_close_format(&fmt_raw, &disc_avio, &disc_ctx);
        return NULL;
    }

    AVCodecContext* codec_ctx = avcodec_alloc_context3(decoder);
    if (!codec_ctx) {
        dk_shim_close_format(&fmt_raw, &disc_avio, &disc_ctx);
        return NULL;
    }
    if (avcodec_parameters_to_context(codec_ctx, st->codecpar) < 0) {
        avcodec_free_context(&codec_ctx);
        dk_shim_close_format(&fmt_raw, &disc_avio, &disc_ctx);
        return NULL;
    }
    codec_ctx->thread_count = 2;
    if (avcodec_open2(codec_ctx, decoder, NULL) < 0) {
        avcodec_free_context(&codec_ctx);
        dk_shim_close_format(&fmt_raw, &disc_avio, &disc_ctx);
        return NULL;
    }

    if (target_sec > 0.05) {
        dk_shim_seek_format(fmt_raw, disc_ctx, target_sec, true);
        avcodec_flush_buffers(codec_ctx);
    }

    AVPacket* pkt = av_packet_alloc();
    AVFrame* frame = av_frame_alloc();
    bool got_frame = false;

    int max_total_pkts = 1500;
    int max_video_pkts = 120;
    while (max_total_pkts-- > 0 && max_video_pkts > 0 && av_read_frame(fmt_ctx, pkt) >= 0) {
        if (pkt->stream_index == video_stream_idx) {
            max_video_pkts--;
            if (avcodec_send_packet(codec_ctx, pkt) == 0) {
                if (avcodec_receive_frame(codec_ctx, frame) == 0) {
                    got_frame = true;
                    av_packet_unref(pkt);
                    break;
                }
            }
        }
        av_packet_unref(pkt);
    }
    if (!got_frame) {
        avcodec_send_packet(codec_ctx, NULL);
        if (avcodec_receive_frame(codec_ctx, frame) == 0) {
            got_frame = true;
        }
    }

    CGImageRef result_cg = NULL;
    if (got_frame && frame->width > 0 && frame->height > 0) {
        int src_w = frame->width;
        int src_h = frame->height;
        int dst_w = src_w;
        int dst_h = src_h;
        if (dst_w > 640) {
            dst_h = (dst_h * 640) / dst_w;
            dst_w = 640;
        }
        dst_w = (dst_w / 2) * 2;
        dst_h = (dst_h / 2) * 2;
        if (dst_w < 16) dst_w = 16;
        if (dst_h < 16) dst_h = 16;

        struct SwsContext* sws = sws_getContext(
            src_w, src_h, (enum AVPixelFormat)frame->format,
            dst_w, dst_h, AV_PIX_FMT_RGBA,
            SWS_FAST_BILINEAR, NULL, NULL, NULL
        );
        if (sws) {
            size_t byte_len = (size_t)dst_w * (size_t)dst_h * 4;
            uint8_t* rgba_data = (uint8_t*)malloc(byte_len);
            if (rgba_data) {
                uint8_t* dst_data[4] = { rgba_data, NULL, NULL, NULL };
                int dst_linesize[4] = { dst_w * 4, 0, 0, 0 };
                sws_scale(sws, (const uint8_t* const*)frame->data, frame->linesize, 0, src_h, dst_data, dst_linesize);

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
            sws_freeContext(sws);
        }
    }

    av_frame_free(&frame);
    av_packet_free(&pkt);
    avcodec_free_context(&codec_ctx);
    dk_shim_close_format(&fmt_raw, &disc_avio, &disc_ctx);
    return result_cg;
}
#else
DKNativeImageRef dk_shim_extract_thumbnail(const char* path, double target_sec) {
    (void)path;
    (void)target_sec;
    return NULL;
}
#endif
