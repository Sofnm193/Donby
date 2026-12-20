import Foundation

internal struct DKSuperFrameUniforms {
    var alpha: Float
    var mode: UInt32
    var flowWidth: UInt32
    var flowHeight: UInt32
    var fullWidth: UInt32
    var fullHeight: UInt32
    var cutThreshold: Float
    var lumaJumpThreshold: Float
}

internal struct DKSuperFrameSceneCutStats {
    var mad: Float
    var lumaDelta: Float
    var motionMag: Float
    var isCut: UInt32
}

internal enum DKSuperFrameShaders {
    static let shaderSource: String = """
    #include <metal_stdlib>
    using namespace metal;

    struct DKSuperFrameUniformsMSL {
        float alpha;
        uint  mode;
        uint  flowWidth;
        uint  flowHeight;
        uint  fullWidth;
        uint  fullHeight;
        float cutThreshold;
        float lumaJumpThreshold;
    };

    struct DKSuperFrameSceneCutStatsMSL {
        float mad;
        float lumaDelta;
        float motionMag;
        uint  isCut;
    };

    kernel void sf_extract_luma(texture2d<half, access::sample> srcRGBA [[texture(0)]],
                                 texture2d<half, access::write> dstLuma [[texture(1)]],
                                 uint2 gid [[thread_position_in_grid]])
    {
        if (gid.x >= dstLuma.get_width() || gid.y >= dstLuma.get_height()) return;
        constexpr sampler s(address::clamp_to_edge, filter::nearest);
        half4 c = srcRGBA.sample(s, (float2(gid) + 0.5f) / float2(srcRGBA.get_width(), srcRGBA.get_height()));
        half l = dot(c.rgb, half3(0.2126h, 0.7152h, 0.0722h));
        dstLuma.write(half4(l, l, l, 1.0h), gid);
    }

    kernel void sf_downsample_64x36(texture2d<half, access::sample> srcLuma [[texture(0)]],
                                     texture2d<half, access::write> dst64x36 [[texture(1)]],
                                     uint2 gid [[thread_position_in_grid]])
    {
        if (gid.x >= 64 || gid.y >= 36) return;
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float2 uv = (float2(gid) + 0.5f) / float2(64.0f, 36.0f);
        half l = srcLuma.sample(s, uv).r;
        dst64x36.write(half4(l, l, l, 1.0h), gid);
    }

    // 64 threads, 1 threadgroup, tree reduction, zero simdgroup ops.
    kernel void sf_scenecut_detect(texture2d<half, access::read> prev64x36 [[texture(0)]],
                                    texture2d<half, access::read> curr64x36 [[texture(1)]],
                                    device DKSuperFrameSceneCutStatsMSL *outStats [[buffer(0)]],
                                    constant DKSuperFrameUniformsMSL &u [[buffer(1)]],
                                    uint tid [[thread_index_in_threadgroup]])
    {
        threadgroup float madShared[64];
        threadgroup float deltaShared[64];

        float madSum = 0.0f;
        float deltaSum = 0.0f;

        for (uint y = 0; y < 36; y++) {
            uint2 p = uint2(tid, y);
            half pv = prev64x36.read(p).r;
            half cv = curr64x36.read(p).r;
            float d = float(cv) - float(pv);
            madSum += fabs(d);
            deltaSum += d;
        }

        madShared[tid] = madSum;
        deltaShared[tid] = deltaSum;
        threadgroup_barrier(mem_flags::mem_threadgroup);

        for (uint stride = 32; stride > 0; stride >>= 1) {
            if (tid < stride) {
                madShared[tid] += madShared[tid + stride];
                deltaShared[tid] += deltaShared[tid + stride];
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }

        if (tid == 0) {
            float n = 64.0f * 36.0f;
            float mad = madShared[0] / n;
            float lumaDelta = fabs(deltaShared[0] / n);
            float motionMag = mad;
            uint isCut = (mad > u.cutThreshold || lumaDelta > u.lumaJumpThreshold) ? 1u : 0u;
            outStats[0].mad = mad;
            outStats[0].lumaDelta = lumaDelta;
            outStats[0].motionMag = motionMag;
            outStats[0].isCut = isCut;
        }
    }

    inline float dkPatchSAD(texture2d<half, access::sample> a, texture2d<half, access::sample> b,
                             float2 centerA, float2 centerB, float2 texSize)
    {
        constexpr sampler s(address::clamp_to_edge, filter::nearest);
        float sad = 0.0f;
        for (int dy = -1; dy <= 1; dy++) {
            for (int dx = -1; dx <= 1; dx++) {
                float2 offs = float2(float(dx), float(dy));
                half la = a.sample(s, (centerA + offs) / texSize).r;
                half lb = b.sample(s, (centerB + offs) / texSize).r;
                sad += fabs(float(la) - float(lb));
            }
        }
        return sad;
    }

    // 3x3 patch-SAD diamond search (steps 4,2,1) + 1px refine. mode==1 -> mirrored bwd; mode>=2 -> independent bwd.
    kernel void sf_estimate_flow(texture2d<half, access::sample> prevLuma [[texture(0)]],
                                  texture2d<half, access::sample> currLuma [[texture(1)]],
                                  texture2d<half, access::write> fwdFlow [[texture(2)]],
                                  texture2d<half, access::write> bwdFlow [[texture(3)]],
                                  constant DKSuperFrameUniformsMSL &u [[buffer(0)]],
                                  uint2 gid [[thread_position_in_grid]])
    {
        if (gid.x >= u.flowWidth || gid.y >= u.flowHeight) return;
        float2 texSize = float2(float(u.flowWidth), float(u.flowHeight));
        float2 center = float2(gid) + 0.5f;
        const int steps[3] = {4, 2, 1};

        float2 best = float2(0.0f, 0.0f);
        float bestCost = dkPatchSAD(currLuma, prevLuma, center, center + best, texSize);
        for (int si = 0; si < 3; si++) {
            int step = steps[si];
            bool improved = true;
            int guard = 0;
            while (improved && guard < 8) {
                improved = false;
                guard++;
                const int2 dirs[4] = { int2(step, 0), int2(-step, 0), int2(0, step), int2(0, -step) };
                for (int i = 0; i < 4; i++) {
                    float2 cand = best + float2(dirs[i]);
                    float cost = dkPatchSAD(currLuma, prevLuma, center, center + cand, texSize);
                    if (cost < bestCost) { bestCost = cost; best = cand; improved = true; }
                }
            }
        }
        for (int dy = -1; dy <= 1; dy++) {
            for (int dx = -1; dx <= 1; dx++) {
                if (dx == 0 && dy == 0) continue;
                float2 cand = best + float2(float(dx), float(dy));
                float cost = dkPatchSAD(currLuma, prevLuma, center, center + cand, texSize);
                if (cost < bestCost) { bestCost = cost; best = cand; }
            }
        }

        half2 fwd = half2(best.x / texSize.x, best.y / texSize.y);
        fwdFlow.write(half4(fwd.x, fwd.y, 0.0h, 1.0h), gid);

        if (u.mode == 1u) {
            bwdFlow.write(half4(-fwd.x, -fwd.y, 0.0h, 1.0h), gid);
        } else if (u.mode >= 2u) {
            float2 bbest = float2(0.0f, 0.0f);
            float bbestCost = dkPatchSAD(prevLuma, currLuma, center, center + bbest, texSize);
            for (int si = 0; si < 3; si++) {
                int step = steps[si];
                bool improved = true;
                int guard = 0;
                while (improved && guard < 8) {
                    improved = false;
                    guard++;
                    const int2 dirs[4] = { int2(step, 0), int2(-step, 0), int2(0, step), int2(0, -step) };
                    for (int i = 0; i < 4; i++) {
                        float2 cand = bbest + float2(dirs[i]);
                        float cost = dkPatchSAD(prevLuma, currLuma, center, center + cand, texSize);
                        if (cost < bbestCost) { bbestCost = cost; bbest = cand; improved = true; }
                    }
                }
            }
            half2 bwd = half2(bbest.x / texSize.x, bbest.y / texSize.y);
            bwdFlow.write(half4(bwd.x, bwd.y, 0.0h, 1.0h), gid);
        } else {
            bwdFlow.write(half4(0.0h, 0.0h, 0.0h, 1.0h), gid);
        }
    }

    // 3x3 bilateral smoothing on fwd/bwd + forward-backward consistency occlusion weight.
    kernel void sf_smooth_flow(texture2d<half, access::sample> fwdIn [[texture(0)]],
                                texture2d<half, access::sample> bwdIn [[texture(1)]],
                                texture2d<half, access::write> fwdOut [[texture(2)]],
                                texture2d<half, access::write> bwdOut [[texture(3)]],
                                texture2d<half, access::write> occOut [[texture(4)]],
                                uint2 gid [[thread_position_in_grid]])
    {
        if (gid.x >= fwdIn.get_width() || gid.y >= fwdIn.get_height()) return;
        constexpr sampler s(address::clamp_to_edge, filter::nearest);
        float2 texSize = float2(fwdIn.get_width(), fwdIn.get_height());
        int2 maxIdx = int2(int(texSize.x) - 1, int(texSize.y) - 1);

        half2 centerFwd = fwdIn.read(gid).xy;
        float2 sum = float2(0.0f, 0.0f);
        float wsum = 0.0f;
        for (int dy = -1; dy <= 1; dy++) {
            for (int dx = -1; dx <= 1; dx++) {
                int2 p = clamp(int2(gid) + int2(dx, dy), int2(0,0), maxIdx);
                half2 v = fwdIn.read(uint2(p)).xy;
                float w = exp(-length(float2(v) - float2(centerFwd)) * 8.0f);
                sum += float2(v) * w;
                wsum += w;
            }
        }
        half2 fwdSmoothed = half2(sum / max(wsum, 1e-5f));
        fwdOut.write(half4(fwdSmoothed.x, fwdSmoothed.y, 0.0h, 1.0h), gid);

        half2 centerBwd = bwdIn.read(gid).xy;
        float2 bsum = float2(0.0f, 0.0f);
        float bwsum = 0.0f;
        for (int dy = -1; dy <= 1; dy++) {
            for (int dx = -1; dx <= 1; dx++) {
                int2 p = clamp(int2(gid) + int2(dx, dy), int2(0,0), maxIdx);
                half2 v = bwdIn.read(uint2(p)).xy;
                float w = exp(-length(float2(v) - float2(centerBwd)) * 8.0f);
                bsum += float2(v) * w;
                bwsum += w;
            }
        }
        half2 bwdSmoothed = half2(bsum / max(bwsum, 1e-5f));
        bwdOut.write(half4(bwdSmoothed.x, bwdSmoothed.y, 0.0h, 1.0h), gid);

        float2 center = float2(gid) + 0.5f;
        float2 fwdPx = float2(fwdSmoothed) * texSize;
        half2 bwdAtTarget = bwdIn.sample(s, (center + fwdPx) / texSize).xy;
        float2 roundTrip = fwdPx + float2(bwdAtTarget) * texSize;
        float occ = saturate(1.0f - length(roundTrip) / 4.0f);
        occOut.write(half4(half(occ), 0.0h, 0.0h, 1.0h), gid);
    }

    // isCut -> snap to prev/curr by alpha; else bidirectional occlusion-aware warp + 3x3 min/max halo clamp.
    kernel void sf_synthesize_mcfi(texture2d<half, access::sample> prevRGBA [[texture(0)]],
                                    texture2d<half, access::sample> currRGBA [[texture(1)]],
                                    texture2d<half, access::sample> fwdFlow [[texture(2)]],
                                    texture2d<half, access::sample> bwdFlow [[texture(3)]],
                                    texture2d<half, access::sample> occTex [[texture(4)]],
                                    texture2d<half, access::write> outRGBA [[texture(5)]],
                                    constant DKSuperFrameUniformsMSL &u [[buffer(0)]],
                                    constant DKSuperFrameSceneCutStatsMSL &cut [[buffer(1)]],
                                    uint2 gid [[thread_position_in_grid]])
    {
        if (gid.x >= u.fullWidth || gid.y >= u.fullHeight) return;
        constexpr sampler s(address::clamp_to_edge, filter::linear);

        if (cut.isCut != 0u) {
            half4 snapped = (u.alpha < 0.5f) ? prevRGBA.read(gid) : currRGBA.read(gid);
            outRGBA.write(snapped, gid);
            return;
        }

        float2 fullSize = float2(float(u.fullWidth), float(u.fullHeight));
        float2 fullUV = (float2(gid) + 0.5f) / fullSize;

        half2 fwd = fwdFlow.sample(s, fullUV).xy;
        half2 bwd = bwdFlow.sample(s, fullUV).xy;
        half occ = occTex.sample(s, fullUV).x;

        float2 prevUV = fullUV + float2(fwd) * u.alpha;
        float2 currUV = fullUV - float2(bwd) * (1.0f - u.alpha);

        half4 warpedPrev = prevRGBA.sample(s, prevUV);
        half4 warpedCurr = currRGBA.sample(s, currUV);
        half blendT = half(u.alpha);
        half4 blended = mix(warpedPrev, warpedCurr, blendT);

        half4 directBlend = mix(prevRGBA.sample(s, fullUV), currRGBA.sample(s, fullUV), blendT);
        half4 result = mix(directBlend, blended, occ);

        half4 lo = half4(1e4h, 1e4h, 1e4h, 1e4h);
        half4 hi = half4(-1e4h, -1e4h, -1e4h, -1e4h);
        int2 maxIdx = int2(int(fullSize.x) - 1, int(fullSize.y) - 1);
        for (int dy = -1; dy <= 1; dy++) {
            for (int dx = -1; dx <= 1; dx++) {
                int2 p = clamp(int2(gid) + int2(dx, dy), int2(0,0), maxIdx);
                half4 pp = prevRGBA.read(uint2(p));
                half4 cc = currRGBA.read(uint2(p));
                lo = min(lo, min(pp, cc));
                hi = max(hi, max(pp, cc));
            }
        }
        result = clamp(result, lo, hi);

        outRGBA.write(result, gid);
    }
    """
}
