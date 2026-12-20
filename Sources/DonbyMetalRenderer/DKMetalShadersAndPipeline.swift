import AppKit
import Metal
import simd
import DonbyKernelC

// MARK: - Metal Vertex Uniforms & Pipeline Cache

struct DKSubtitleFragmentUniforms {
    var edr_headroom: Float
    var transfer_fn: Int32
    var pad0: UInt32 = 0
    var pad1: UInt32 = 0
}

struct DKVertexUniforms {
    var scale: SIMD2<Float>
    var pad: SIMD2<Float> = .zero
    var uvRect: SIMD4<Float>
}

final class DKMetalPipelineSet: @unchecked Sendable {
    let videoPipeline: MTLRenderPipelineState?
    let bgraPipeline: MTLRenderPipelineState?
    let subPipeline: MTLRenderPipelineState?

    private static let cacheLock = NSLock()
    private static var libraryCache: [UInt64: MTLLibrary] = [:]
    private static var pipelineCache: [String: DKMetalPipelineSet] = [:]

    static func cached(device: MTLDevice, shaderSource: String, pixelFormat: MTLPixelFormat) -> DKMetalPipelineSet? {
        let key = "\(device.registryID)|\(pixelFormat.rawValue)"
        cacheLock.lock()
        if let hit = pipelineCache[key] {
            cacheLock.unlock()
            return hit
        }
        let cachedLib = libraryCache[device.registryID]
        cacheLock.unlock()

        let library: MTLLibrary
        if let cachedLib {
            library = cachedLib
        } else {
            guard let compiled = try? device.makeLibrary(source: shaderSource, options: nil) else {
                return nil
            }
            cacheLock.lock()
            library = libraryCache[device.registryID] ?? {
                libraryCache[device.registryID] = compiled
                return compiled
            }()
            cacheLock.unlock()
        }

        guard let created = DKMetalPipelineSet(library: library, device: device, pixelFormat: pixelFormat) else {
            return nil
        }
        cacheLock.lock()
        let result = pipelineCache[key] ?? {
            pipelineCache[key] = created
            return created
        }()
        cacheLock.unlock()
        return result
    }

    private convenience init?(device: MTLDevice, shaderSource: String, pixelFormat: MTLPixelFormat) {
        guard let library = try? device.makeLibrary(source: shaderSource, options: nil) else {
            return nil
        }
        self.init(library: library, device: device, pixelFormat: pixelFormat)
    }

    private init?(library: MTLLibrary, device: MTLDevice, pixelFormat: MTLPixelFormat) {
        guard let vert = library.makeFunction(name: "vertex_main") else {
            return nil
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vert
        desc.colorAttachments[0].pixelFormat = pixelFormat

        if let fragMaster = library.makeFunction(name: "fragment_video_master") {
            desc.fragmentFunction = fragMaster
            self.videoPipeline = try? device.makeRenderPipelineState(descriptor: desc)
        } else {
            self.videoPipeline = nil
        }

        if let fragBgra = library.makeFunction(name: "fragment_bgra") {
            desc.fragmentFunction = fragBgra
            self.bgraPipeline = try? device.makeRenderPipelineState(descriptor: desc)
        } else {
            self.bgraPipeline = nil
        }

        if let fragSub = library.makeFunction(name: "fragment_subtitle") {
            let subDesc = MTLRenderPipelineDescriptor()
            subDesc.vertexFunction = vert
            subDesc.fragmentFunction = fragSub
            subDesc.colorAttachments[0].pixelFormat = pixelFormat
            subDesc.colorAttachments[0].isBlendingEnabled = true
            subDesc.colorAttachments[0].sourceRGBBlendFactor = .one
            subDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            subDesc.colorAttachments[0].rgbBlendOperation = .add
            subDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
            subDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            subDesc.colorAttachments[0].alphaBlendOperation = .add
            self.subPipeline = try? device.makeRenderPipelineState(descriptor: subDesc)
        } else {
            self.subPipeline = nil
        }
    }
}

// MARK: - Embedded Metal Shader Source & Pipeline Prewarming

extension DKMetalLayerView {
    nonisolated public static let metalShaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexUniforms {
        float2 scale;
        float2 pad;
        float4 uvRect; // (uMin, vMin, uMax, vMax)
    };

    struct VertexOut {
        float4 position [[position]];
        float2 texCoord;
        float2 subParams;
    };

    struct DKGpuColorUniformsMSL {
        int transfer_fn;
        int primaries;
        int is_full_range;
        int bit_depth;

        int use_dovi_chain;
        int has_dovi_reshape;
        float source_peak_nits;
        float edr_headroom;

        float4 ycc_offset;
        float4 yuv_matrix_r0;
        float4 yuv_matrix_r1;
        float4 yuv_matrix_r2;

        float4 lin_matrix_r0;
        float4 lin_matrix_r1;
        float4 lin_matrix_r2;

        int4 reshape_pieces;
        float reshape_pivots[36];
        float reshape_coeffs[96];
        int reshape_mmr_meta[24];
        float reshape_mmr_coeffs[576];
    };

    static_assert(sizeof(DKGpuColorUniformsMSL) == 3088, "DKGpuColorUniformsMSL layout mismatch");

    struct DKToneMapConstantsMSL {
        float wSrc;
        float maxLum;
        float ks;
        float dstPeakNits;

        float srcPeakNits;
        float physicalHeadroom;
        uint dynamicRange;
        uint dynamicRangeBoost;

        uint colorMode;
        uint textureMode;
        uint textureStrength;
        uint frameSeed;

        float2 viewportSize;
        float chromaKnee;
        float skinProtection;
    };

    static_assert(sizeof(DKToneMapConstantsMSL) == 64, "DKToneMapConstantsMSL layout mismatch");

    // 16-byte neutral scene-luminance stats, mirrors DKSceneLuminanceStats (Swift).
    struct DKSceneLuminanceStatsMSL {
        float emaKey;
        float emaPeak;
        float prevKey;
        uint flags;
    };

    struct DKSubtitleFragmentUniformsMSL {
        float edr_headroom;
        int transfer_fn;
        uint pad0;
        uint pad1;
    };

    vertex VertexOut vertex_main(uint vertexID [[vertex_id]],
                                 constant VertexUniforms &vu [[buffer(0)]]) {
        float2 positions[4] = {
            float2(-1.0f, -1.0f),
            float2( 1.0f, -1.0f),
            float2(-1.0f,  1.0f),
            float2( 1.0f,  1.0f)
        };
        float2 texCoords[4] = {
            float2(vu.uvRect.x, vu.uvRect.w),
            float2(vu.uvRect.z, vu.uvRect.w),
            float2(vu.uvRect.x, vu.uvRect.y),
            float2(vu.uvRect.z, vu.uvRect.y)
        };
        VertexOut out;
        out.position = float4(positions[vertexID] * vu.scale + float2(0.0f, vu.pad.y), 0.0f, 1.0f);
        out.texCoord = texCoords[vertexID];
        out.subParams = vu.pad;
        return out;
    }

    inline float3 srgb_to_linear(float3 c) {
        c = max(c, 0.0f);
        float3 lo = c / 12.92f;
        float3 hi = pow((c + 0.055f) / 1.055f, 2.4f);
        return select(hi, lo, c <= 0.04045f);
    }

    inline float3 pq_eotf_nits(float3 e) {
        const float m1 = 2610.0f / 16384.0f;
        const float m2 = (2523.0f / 4096.0f) * 128.0f;
        const float c1 = 3424.0f / 4096.0f;
        const float c2 = (2413.0f / 4096.0f) * 32.0f;
        const float c3 = (2392.0f / 4096.0f) * 32.0f;
        float3 ep = pow(clamp(e, 0.0f, 1.0f), 1.0f / m2);
        float3 num = max(ep - c1, 0.0f);
        float3 den = max(c2 - c3 * ep, 1e-6f);
        return 10000.0f * pow(num / den, 1.0f / m1);
    }

    inline float nits_to_pq_scalar(float nits) {
        float y = clamp(nits / 10000.0f, 0.0f, 1.0f);
        const float m1 = 2610.0f / 16384.0f;
        const float m2 = (2523.0f / 4096.0f) * 128.0f;
        const float c1 = 3424.0f / 4096.0f;
        const float c2 = (2413.0f / 4096.0f) * 32.0f;
        const float c3 = (2392.0f / 4096.0f) * 32.0f;
        float ym = pow(y, m1);
        return pow((c1 + c2 * ym) / (1.0f + c3 * ym), m2);
    }

    inline float pq_to_nits_scalar(float e) {
        const float m1 = 2610.0f / 16384.0f;
        const float m2 = (2523.0f / 4096.0f) * 128.0f;
        const float c1 = 3424.0f / 4096.0f;
        const float c2 = (2413.0f / 4096.0f) * 32.0f;
        const float c3 = (2392.0f / 4096.0f) * 32.0f;
        float ep = pow(clamp(e, 0.0f, 1.0f), 1.0f / m2);
        float num = max(ep - c1, 0.0f);
        float den = max(c2 - c3 * ep, 1e-6f);
        return 10000.0f * pow(num / den, 1.0f / m1);
    }

    // ITU-R BT.2390-10 Hermite spline perceptual tone mapping in PQ domain
    inline float bt2390_eetf_nits(float inNits, float srcPeakNits, constant DKToneMapConstantsMSL &tm) {
        if (tm.dstPeakNits >= srcPeakNits - 1.0f) {
            return min(inNits, tm.dstPeakNits);
        }
        float e1 = clamp(nits_to_pq_scalar(inNits) / tm.wSrc, 0.0f, 1.0f);
        float maxLum = tm.maxLum;
        float ks = tm.ks;
        float e2 = e1;
        if (e1 > ks) {
            float t = clamp((e1 - ks) / max(1.0f - ks, 1e-5f), 0.0f, 1.0f);
            float t2 = t * t;
            float t3 = t2 * t;
            float p0 = 2.0f * t3 - 3.0f * t2 + 1.0f;
            float p1 = t3 - 2.0f * t2 + t;
            float p2 = -2.0f * t3 + 3.0f * t2;
            e2 = p0 * ks + p1 * (1.0f - ks) + p2 * maxLum;
        }
        return pq_to_nits_scalar(clamp(e2 * tm.wSrc, 0.0f, 1.0f));
    }

    inline float3 hlg_inverse_oetf(float3 e) {
        const float a = 0.17883277f;
        const float b = 1.0f - 4.0f * a;
        const float c = 0.5f - a * log(4.0f * a);
        e = clamp(e, 0.0f, 1.0f);
        float3 lo = (e * e) / 3.0f;
        float3 hi = (exp((e - c) / a) + b) / 12.0f;
        return select(hi, lo, e <= 0.5f);
    }

    inline float3 eval_dovi_reshape(float3 raw, constant DKGpuColorUniformsMSL &u) {
        float3 outv = raw;
        float x = raw.x, y = raw.y, z = raw.z;
        float xy = x * y, xz = x * z, yz = y * z, xyz = xy * z;
        for (int ch = 0; ch < 3; ch++) {
            int np = u.reshape_pieces[ch];
            if (np <= 0) continue;
            float v = raw[ch];
            int piv_base = ch * 12;
            int pc = 0;
            for (int i = 0; i < np - 1 && i < 7; i++) {
                if (v >= u.reshape_pivots[piv_base + i + 1]) {
                    pc = i + 1;
                } else {
                    break;
                }
            }
            int piece_idx = ch * 8 + pc;
            int mmr_order = u.reshape_mmr_meta[piece_idx];
            if (mmr_order <= 0) {
                int cbase = piece_idx * 4;
                float c0 = u.reshape_coeffs[cbase + 0];
                float c1 = u.reshape_coeffs[cbase + 1];
                float c2 = u.reshape_coeffs[cbase + 2];
                outv[ch] = clamp(c0 + v * (c1 + v * c2), 0.0f, 1.0f);
            } else {
                int mbase = piece_idx * 24;
                float acc = u.reshape_mmr_coeffs[mbase + 0];
                float t1[7] = { x, y, z, xy, xz, yz, xyz };
                for (int k = 0; k < 7; k++) {
                    acc += u.reshape_mmr_coeffs[mbase + 1 + k] * t1[k];
                }
                if (mmr_order >= 2) {
                    for (int k = 0; k < 7; k++) {
                        float t2 = t1[k] * t1[k];
                        acc += u.reshape_mmr_coeffs[mbase + 8 + k] * t2;
                    }
                }
                if (mmr_order >= 3) {
                    for (int k = 0; k < 7; k++) {
                        float t3 = t1[k] * t1[k] * t1[k];
                        acc += u.reshape_mmr_coeffs[mbase + 15 + k] * t3;
                    }
                }
                outv[ch] = clamp(acc, 0.0f, 1.0f);
            }
        }
        return outv;
    }

    inline float3 gamut_map_to_linear_p3(float3 rgb, int primaries) {
        float3 p3;
        if (primaries == 1) {
            // ITU-R BT.2020 -> Display P3 (D65)
            p3 = float3(
                dot(float3( 1.3435783f, -0.2821797f, -0.0613986f), rgb),
                dot(float3(-0.0652975f,  1.0757879f, -0.0104905f), rgb),
                dot(float3( 0.0028218f, -0.0195985f,  1.0167767f), rgb)
            );
        } else if (primaries == 0) {
            // ITU-R BT.709 -> Display P3 (D65)
            p3 = float3(
                dot(float3(0.8224620f, 0.1775380f, 0.0f), rgb),
                dot(float3(0.0331942f, 0.9668058f, 0.0f), rgb),
                dot(float3(0.0170826f, 0.0723974f, 0.9105199f), rgb)
            );
        } else {
            p3 = rgb;
        }

        // Analytical luminance-preserving gamut compression for ultra-wide BT.2020 colors outside P3
        float minC = min(p3.r, min(p3.g, p3.b));
        if (minC < 0.0f) {
            float lum = dot(p3, float3(0.2289746f, 0.6917385f, 0.0792869f));
            if (lum > 1e-5f) {
                float t = clamp(lum / (lum - minC), 0.0f, 1.0f);
                p3 = mix(float3(lum), p3, t);
            }
            p3 = max(p3, 0.0f);
        }
        return p3;
    }

    inline float soft_knee_cap(float x, float ceiling) {
        float knee = ceiling * 0.80f;
        if (x <= knee) return x;
        float over = x - knee;
        float span = max(ceiling - knee, 1e-4f);
        return knee + span * (over / (over + span));
    }

    inline float dk_hash12(float2 p) {
        float3 p3 = fract(float3(p.xyx) * 0.1031f);
        p3 += dot(p3, p3.yzx + 33.33f);
        return fract((p3.x + p3.y) * p3.z);
    }

    // ITM v2 helpers: C1 highlight expansion, chroma compression, skin-tone mask.
    inline float itm_highlight_expand(float Lt, float P, float targetPeak, float k) {
        float span = max(targetPeak - P, 1e-4f);
        float x = clamp((Lt - P) / span, 0.0f, 4.0f);
        float denom = max(tanh(k), 1e-4f);
        return P + span * (tanh(k * x) / denom);
    }

    inline float3 itm_chroma_compress(float3 dir, float g, float chromaKnee) {
        float s = 1.0f / (1.0f + max(chromaKnee, 0.0f) * max(g - 1.0f, 0.0f));
        return mix(float3(1.0f), dir, s);
    }

    inline float itm_skin_mask(float3 dir) {
        float mx = max(dir.r, max(dir.g, dir.b));
        float mn = min(dir.r, min(dir.g, dir.b));
        if (mx <= 1e-4f) {
            return 0.0f;
        }
        float sat = (mx - mn) / mx;
        float orderScore = smoothstep(0.0f, 0.12f, dir.r - dir.g) * smoothstep(0.0f, 0.25f, dir.g - dir.b);
        float satScore = smoothstep(0.06f, 0.18f, sat) * (1.0f - smoothstep(0.55f, 0.85f, sat));
        return clamp(orderScore * satScore, 0.0f, 1.0f);
    }

    // BT.709-sourced midtone chroma gently widened toward native P3 saturation,
    // with a highlight desaturation roll-off so near-clipped colors never go neon.
    inline float3 apply_sdr_to_hdr_gamut_expand(float3 c, constant DKToneMapConstantsMSL &tm, bool isHDRBase, uint primaries) {
        bool allowEDR = (tm.physicalHeadroom > 1.05f && tm.dynamicRange != 3u);
        if (isHDRBase || primaries != 0u || tm.dynamicRangeBoost == 0u || !allowEDR) {
            return c;
        }
        const float3 kP3Lum = float3(0.22897456f, 0.69173852f, 0.07928691f);
        float3 safeC = max(c, 0.0f);
        float L = dot(safeC, kP3Lum);
        if (L <= 1e-6f) {
            return safeC;
        }
        float midGain = mix(1.0f, 1.08f, smoothstep(0.05f, 0.55f, L));
        float3 chroma = safeC - L;
        float3 widened = L + chroma * midGain;
        float rollOff = smoothstep(0.65f, 1.0f, L);
        return mix(widened, safeC, rollOff);
    }

    // Stage 2: Hue-preserving Dynamic Range Boost / Inverse Tone Mapping (ITM v2):
    // shadow/midtone C1 anchor, tanh-based headroom-scaled highlight expansion,
    // chroma compression against neon speculars, and skin-tone gain protection.
    inline float3 apply_dynamic_range_boost(float3 p3, bool isHDRBase, constant DKToneMapConstantsMSL &tm, constant DKSceneLuminanceStatsMSL &sceneStats) {
        if (tm.dynamicRangeBoost == 0u) {
            return p3;
        }
        const float3 kP3Lum = float3(0.22897456f, 0.69173852f, 0.07928691f);
        float3 safeP3 = max(p3, 0.0f);
        float L = dot(safeP3, kP3Lum);
        if (L <= 1e-6f) {
            return safeP3;
        }
        float3 dir = safeP3 / L;

        float ceiling;
        float L_out;
        float L_toe;
        if (!isHDRBase) {
            bool allowEDR = (tm.physicalHeadroom > 1.05f && tm.dynamicRange != 3u);
            ceiling = allowEDR ? max(tm.physicalHeadroom, 1.0f) : 1.0f;

            float emaKey = (sceneStats.flags != 0u) ? clamp(sceneStats.emaKey, 0.04f, 0.65f) : 0.18f;
            float emaPeak = (sceneStats.flags != 0u) ? clamp(sceneStats.emaPeak, 0.45f, 1.2f) : 1.0f;

            // Shadow/midtone C1 anchor: pivot slides lower in dark scenes so
            // speculars have more room to pop, while the black floor (L < 0.08)
            // stays pinned.
            float P = mix(0.28f, 0.38f, smoothstep(0.08f, 0.45f, emaKey));
            float toeAmt = (tm.dynamicRangeBoost == 1u) ? 0.04f : ((tm.dynamicRangeBoost == 2u) ? 0.07f : 0.10f);
            L_toe = L * (1.0f - toeAmt * smoothstep(0.08f, 0.0f, L));

            if (allowEDR) {
                float desiredPeak = (tm.dynamicRangeBoost == 1u) ? 1.55f : ((tm.dynamicRangeBoost == 2u) ? 2.25f : 3.20f);
                desiredPeak *= clamp(emaPeak, 0.85f, 1.15f);
                float targetPeak = min(ceiling * 0.96f, max(desiredPeak, P + 0.05f));
                float k = (tm.dynamicRangeBoost == 1u) ? 1.6f : ((tm.dynamicRangeBoost == 2u) ? 1.9f : 2.2f);
                L_out = (L_toe <= P) ? L_toe : itm_highlight_expand(L_toe, P, targetPeak, k);
                L_out = soft_knee_cap(L_out, ceiling);
            } else {
                float u = max(L_toe - P, 0.0f) / max(1.0f - P, 1e-4f);
                float punch = (tm.dynamicRangeBoost == 1u) ? 0.14f : ((tm.dynamicRangeBoost == 2u) ? 0.24f : 0.34f);
                float L_boost = L_toe + punch * pow(clamp(u, 0.0f, 1.0f), 1.35f) * (1.0f - min(u, 1.0f) * 0.65f);
                L_out = soft_knee_cap(L_boost, 1.0f);
            }

            float g = L_out / max(L_toe, 1e-4f);
            float3 dir2 = itm_chroma_compress(dir, g, tm.chromaKnee);
            float skin = itm_skin_mask(dir);
            float gSkin = mix(g, min(g, 1.25f), skin * clamp(tm.skinProtection, 0.0f, 1.0f));
            float3 res = dir2 * L_toe * gSkin;

            float maxC = max(res.r, max(res.g, res.b));
            if (maxC > ceiling * 0.85f) {
                res *= (soft_knee_cap(maxC, ceiling) / maxC);
            }
            return res;
        } else {
            // HDR-base: gentle HDR-only dynamic enhancer — never apply SDR ITM
            // to HDR10/HLG/DoVi sources, just a mild midtone lift under ceiling.
            ceiling = max(tm.physicalHeadroom, 1.0f);
            float toeAmt = (tm.dynamicRangeBoost == 1u) ? 0.03f : ((tm.dynamicRangeBoost == 2u) ? 0.05f : 0.07f);
            L_toe = L * (1.0f - toeAmt * smoothstep(0.08f, 0.0f, L));
            float liftStrength = (tm.dynamicRangeBoost == 1u) ? 0.16f : ((tm.dynamicRangeBoost == 2u) ? 0.30f : 0.45f);
            float midMask = smoothstep(0.03f, 0.25f, L_toe);
            float L_boost = L_toe * (1.0f + liftStrength * midMask);
            L_out = soft_knee_cap(L_boost, ceiling);

            float3 res = safeP3 * (L_out / L);
            float maxC = max(res.r, max(res.g, res.b));
            if (maxC > ceiling * 0.85f) {
                res *= (soft_knee_cap(maxC, ceiling) / maxC);
            }
            return res;
        }
    }

    // Stage 3: Full-resolution Display P3 photometric luminance extraction & tonal shaping
    inline float3 apply_color_mode(float3 p3, bool isHDRBase, constant DKToneMapConstantsMSL &tm) {
        if (tm.colorMode == 0u) {
            return p3;
        }
        const float3 kP3Lum = float3(0.22897456f, 0.69173852f, 0.07928691f);
        float L = max(dot(max(p3, 0.0f), kP3Lum), 0.0f);
        bool allowEDR = isHDRBase || (tm.dynamicRangeBoost != 0u && tm.physicalHeadroom > 1.05f && tm.dynamicRange != 3u);
        float ceiling = allowEDR ? max(tm.physicalHeadroom, 1.0f) : 1.0f;

        float baseL = min(L, 1.0f);
        float p = pow(baseL, 1.0f / 2.2f);
        float s1 = p * p * (3.0f - 2.0f * p);
        float L_out;
        if (tm.colorMode == 1u) {
            float pOut = mix(p, s1, 0.28f);
            L_out = pow(pOut, 2.2f);
            if (L > 1.0f) {
                L_out = 1.0f + (L - 1.0f) * 0.90f;
            }
        } else {
            float s2 = s1 * s1 * (3.0f - 2.0f * s1);
            float pOut = mix(p, s2, 0.65f);
            L_out = pow(pOut, 2.2f);
            if (L > 1.0f) {
                L_out = 1.0f + (L - 1.0f) * 0.95f;
            }
        }
        return float3(soft_knee_cap(L_out, ceiling));
    }

    // Stage 4: Luminance-coupled procedural screen weave / organic film grain
    inline float3 apply_procedural_texture(float3 p3, float2 fragPosXY, constant DKToneMapConstantsMSL &tm) {
        if (tm.textureMode == 0u) {
            return p3;
        }
        const float3 kP3Lum = float3(0.22897456f, 0.69173852f, 0.07928691f);
        float L = max(dot(max(p3, 0.0f), kP3Lum), 0.0f);
        if (L <= 1e-4f) {
            return max(p3, 0.0f);
        }
        float pLum = pow(clamp(L, 0.0f, 1.0f), 1.0f / 2.2f);
        float shadowFade = smoothstep(0.03f, 0.24f, pLum);
        float highlightFade = 1.0f - smoothstep(0.82f, 1.35f, L);
        float envelope = shadowFade * highlightFade;
        if (envelope <= 1e-4f) {
            return p3;
        }

        float2 px = floor(fragPosXY);
        float amp;
        float texVal;
        if (tm.textureMode == 1u) {
            amp = (tm.textureStrength == 0u) ? 0.024f : ((tm.textureStrength == 1u) ? 0.042f : 0.068f);
            float weaveX = sin(px.x * 2.0943951f);
            float weaveY = sin(px.y * 2.0943951f);
            float weave = (weaveX * weaveY) * 0.55f + (weaveX + weaveY) * 0.15f;
            float micro = dk_hash12(px) * 2.0f - 1.0f;
            texVal = weave * 0.60f + micro * 0.40f;
        } else {
            amp = (tm.textureStrength == 0u) ? 0.032f : ((tm.textureStrength == 1u) ? 0.056f : 0.088f);
            float2 seedOffset = float2(
                float(tm.frameSeed & 0x3FFu) * 17.13f,
                float((tm.frameSeed >> 10) & 0x3FFu) * 31.71f
            );
            float fine = (dk_hash12(px + seedOffset) + dk_hash12(px + seedOffset + float2(59.3f, 97.1f))) - 1.0f;
            float2 clumpPx = floor(px * 0.5f);
            float clump = (dk_hash12(clumpPx + seedOffset * 0.73f) + dk_hash12(clumpPx + seedOffset * 0.73f + float2(23.7f, 41.9f))) - 1.0f;
            texVal = fine * 0.65f + clump * 0.35f;
        }

        return max(p3 * (1.0f + texVal * amp * envelope), 0.0f);
    }

    inline float3 apply_color_pipeline_post(float3 p3, bool isHDRBase, float2 fragPosXY, constant DKToneMapConstantsMSL &tm, constant DKSceneLuminanceStatsMSL &sceneStats) {
        float3 c = apply_dynamic_range_boost(p3, isHDRBase, tm, sceneStats);
        c = apply_color_mode(c, isHDRBase, tm);
        c = apply_procedural_texture(c, fragPosXY, tm);
        return c;
    }

    fragment float4 fragment_video_master(VertexOut in [[stage_in]],
                                          texture2d<float, access::sample> texY [[texture(0)]],
                                          texture2d<float, access::sample> texUV [[texture(1)]],
                                          constant DKGpuColorUniformsMSL &u [[buffer(0)]],
                                          constant DKToneMapConstantsMSL &tm [[buffer(1)]],
                                          constant DKSceneLuminanceStatsMSL &sceneStats [[buffer(2)]]) {
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float ySample = texY.sample(s, in.texCoord).r;
        float2 uvSample = texUV.sample(s, in.texCoord).rg;
        float3 raw = float3(ySample, uvSample.x, uvSample.y);

        // 'x420' / 'xf20' / 'p010' store 10-bit codes in MSB (code10 * 64);
        // multiplying unorm16 (/65535) by 65535/65536 yields exact code10 / 1024.0
        if (u.bit_depth >= 10) {
            raw *= (65535.0f / 65536.0f);
        }

        bool bypassDoViReshape = (tm.dynamicRange == 2u && u.use_dovi_chain == 0);
        if (u.has_dovi_reshape != 0 && !bypassDoViReshape) {
            raw = eval_dovi_reshape(raw, u);
        }

        float3 ycc = raw - u.ycc_offset.xyz;
        float3 nl = float3(
            dot(u.yuv_matrix_r0.xyz, ycc),
            dot(u.yuv_matrix_r1.xyz, ycc),
            dot(u.yuv_matrix_r2.xyz, ycc)
        );

        const float kRefWhiteNits = 203.0f;
        float headroom = (tm.dynamicRange == 3u) ? 1.0f : max(u.edr_headroom, 1.0f);
        float dstPeakNits = tm.dstPeakNits;
        float srcPeak = tm.srcPeakNits;
        float3 linearRGB;

        if (u.transfer_fn == 1) {
            // SMPTE ST 2084 PQ (HDR10 & Dolby Vision)
            float3 nits = pq_eotf_nits(nl);
            float3 lin = float3(
                dot(u.lin_matrix_r0.xyz, nits),
                dot(u.lin_matrix_r1.xyz, nits),
                dot(u.lin_matrix_r2.xyz, nits)
            );
            lin = max(lin, 0.0f);

            if (srcPeak > dstPeakNits + 1.0f) {
                float maxC = max(lin.r, max(lin.g, lin.b));
                float lumC = dot(lin, float3(0.2627002f, 0.6779981f, 0.0593017f));
                float sigNits = mix(maxC, lumC, 0.25f);
                if (sigNits > 1e-4f) {
                    float mappedNits = bt2390_eetf_nits(sigNits, srcPeak, tm);
                    lin *= (mappedNits / sigNits);
                }
                float postMax = max(lin.r, max(lin.g, lin.b));
                if (postMax > dstPeakNits) {
                    lin *= (dstPeakNits / postMax);
                }
            }

            linearRGB = lin / kRefWhiteNits;
            if (headroom < 2.5f) {
                float adapt = mix(1.06f, 1.0f, clamp((headroom - 1.0f) / 1.5f, 0.0f, 1.0f));
                float lumLin = max(dot(linearRGB, float3(0.2627002f, 0.6779981f, 0.0593017f)), 1e-6f);
                linearRGB *= pow(min(lumLin, 1.0f), adapt - 1.0f);
            }
        } else if (u.transfer_fn == 2) {
            // ARIB STD-B67 HLG
            float3 scene = hlg_inverse_oetf(nl);
            float ys = max(dot(scene, float3(0.2627002f, 0.6779981f, 0.0593017f)), 1e-6f);
            float3 lin = scene * pow(ys, 0.2f) * 1000.0f;
            if (srcPeak > dstPeakNits + 1.0f) {
                float maxC = max(lin.r, max(lin.g, lin.b));
                float lumC = dot(lin, float3(0.2627002f, 0.6779981f, 0.0593017f));
                float sigNits = mix(maxC, lumC, 0.25f);
                if (sigNits > 1e-4f) {
                    float mappedNits = bt2390_eetf_nits(sigNits, srcPeak, tm);
                    lin *= (mappedNits / sigNits);
                }
                float postMax = max(lin.r, max(lin.g, lin.b));
                if (postMax > dstPeakNits) {
                    lin *= (dstPeakNits / postMax);
                }
            }
            linearRGB = lin / kRefWhiteNits;
        } else {
            // SDR (sRGB / ITU-R BT.709)
            linearRGB = srgb_to_linear(clamp(nl, 0.0f, 1.0f));
        }

        float3 outP3 = gamut_map_to_linear_p3(linearRGB, u.primaries);
        bool isHDRBase = (u.transfer_fn != 0 && tm.dynamicRange != 3u);
        outP3 = apply_sdr_to_hdr_gamut_expand(outP3, tm, isHDRBase, u.primaries);
        outP3 = apply_color_pipeline_post(outP3, isHDRBase, in.position.xy, tm, sceneStats);
        return float4(outP3, 1.0f);
    }

    // 32-bit BGRA fallback converted to Linear Display P3
    fragment float4 fragment_bgra(VertexOut in [[stage_in]],
                                  texture2d<float, access::sample> tex [[texture(0)]],
                                  constant DKToneMapConstantsMSL &tm [[buffer(1)]],
                                  constant DKSceneLuminanceStatsMSL &sceneStats [[buffer(2)]]) {
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float4 c = tex.sample(s, in.texCoord);
        float3 lin = srgb_to_linear(c.rgb);
        float3 outP3 = gamut_map_to_linear_p3(lin, 0);
        outP3 = apply_sdr_to_hdr_gamut_expand(outP3, tm, false, 0u);
        outP3 = apply_color_pipeline_post(outP3, false, in.position.xy, tm, sceneStats);
        return float4(outP3, c.a);
    }

    // Premultiplied RGBA8 subtitle overlay blended in linear Display P3 light with steady SDR/HDR paper-white calibration
    fragment float4 fragment_subtitle(VertexOut in [[stage_in]],
                                      texture2d<float, access::sample> texSub [[texture(0)]],
                                      constant DKSubtitleFragmentUniformsMSL &u [[buffer(0)]]) {
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float4 sub = texSub.sample(s, in.texCoord);
        if (sub.a <= 1e-4f) {
            return float4(0.0f);
        }
        float3 srgb = clamp(sub.rgb / max(sub.a, 1.0f / 255.0f), 0.0f, 1.0f);
        float targetNits = (in.subParams.x >= 100.0f) ? in.subParams.x : 203.0f;
        float headroom = max(u.edr_headroom, 1.0f);
        float paperWhite;
        if (u.transfer_fn != 0 && headroom > 1.01f) {
            // Calibrated HDR subtitle luminance: maps user peak nit selection cleanly without clipping or glare
            float requestedGain = clamp(targetNits / 203.0f, 0.72f, 2.20f);
            paperWhite = min(requestedGain, headroom * 0.92f);
        } else {
            // SDR / EDR-disabled display: crisp reference white without dulling PGS/ASS glyphs
            paperWhite = 0.94f;
        }
        float3 lin = srgb_to_linear(srgb) * paperWhite;
        float3 p3 = gamut_map_to_linear_p3(lin, 0);
        return float4(p3 * sub.a, sub.a);
    }
    """

    nonisolated public static func prewarmPipelines() {
        guard let dev = DKMetalLayerView.preferredMetalDevice(for: nil) ?? MTLCreateSystemDefaultDevice() else { return }
        let targetFormat = DKMetalLayerView.preferredLayerFormat(device: dev, screen: nil).pixelFormat
        _ = DKMetalPipelineSet.cached(device: dev, shaderSource: Self.metalShaderSource, pixelFormat: targetFormat)
    }
}
