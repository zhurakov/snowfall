import AppKit
import CoreGraphics
import Foundation
import Metal
import QuartzCore

private struct SnowUniforms {
    var invWidth2: Float
    var invHeight2: Float
    var invWidth: Float
    var invHeight: Float
    var lightDirX: Float
    var lightDirY: Float
    var edrHeadroom: Float
    var pad: Float
}

/// Shared GPU pipelines (SDR `.bgra8Unorm` + EDR `.rgba16Float`) and 1024x1024 mipmapped flake atlas.
final class MetalSnowContext: @unchecked Sendable {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let sdrPipelineState: MTLRenderPipelineState
    let edrPipelineState: MTLRenderPipelineState
    let samplerState: MTLSamplerState
    let atlasTexture: MTLTexture
    let fallbackIBLTexture: MTLTexture

    init?(sheet: FlakeAtlasSheet) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            return nil
        }

        let library: MTLLibrary
        do {
            let options = MTLCompileOptions()
            options.fastMathEnabled = true
            library = try device.makeLibrary(source: Self.shaderSource, options: options)
        } catch {
            return nil
        }

        guard let vertexFn = library.makeFunction(name: "snowVertex"),
              let fragmentFn = library.makeFunction(name: "snowFragment") else {
            return nil
        }

        guard let sdrPipe = Self.makePipeline(
            device: device,
            label: "SnowfallSDRPipeline",
            pixelFormat: .bgra8Unorm,
            vertexFn: vertexFn,
            fragmentFn: fragmentFn
        ),
        let edrPipe = Self.makePipeline(
            device: device,
            label: "SnowfallEDRPipeline",
            pixelFormat: .rgba16Float,
            vertexFn: vertexFn,
            fragmentFn: fragmentFn
        ) else {
            return nil
        }

        let sampDesc = MTLSamplerDescriptor()
        sampDesc.minFilter = .linear
        sampDesc.magFilter = .linear
        sampDesc.mipFilter = .linear
        sampDesc.sAddressMode = .clampToEdge
        sampDesc.tAddressMode = .clampToEdge
        sampDesc.lodMaxClamp = 3.0
        guard let sampler = device.makeSamplerState(descriptor: sampDesc) else {
            return nil
        }

        let texDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: sheet.width,
            height: sheet.height,
            mipmapped: true
        )
        texDesc.mipmapLevelCount = 4
        texDesc.usage = .shaderRead
        texDesc.storageMode = .shared

        guard let texture = device.makeTexture(descriptor: texDesc) else {
            return nil
        }

        sheet.premultipliedPixels.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            texture.replace(
                region: MTLRegionMake2D(0, 0, sheet.width, sheet.height),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: sheet.width * 4
            )
        }

        if let cmd = queue.makeCommandBuffer(),
           let blit = cmd.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()
        }

        let fallbackMap = WallpaperLighting.fallbackMap()
        guard let fbTex = Self.makeIBLTexture(device: device, map: fallbackMap) else {
            return nil
        }

        self.device = device
        self.commandQueue = queue
        self.sdrPipelineState = sdrPipe
        self.edrPipelineState = edrPipe
        self.samplerState = sampler
        self.atlasTexture = texture
        self.fallbackIBLTexture = fbTex
    }

    static func makeIBLTexture(device: MTLDevice, map: WallpaperIBLMap) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: map.width,
            height: map.height,
            mipmapped: false
        )
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        updateIBLTexture(tex, with: map)
        return tex
    }

    static func updateIBLTexture(_ texture: MTLTexture, with map: WallpaperIBLMap) {
        guard texture.width == map.width, texture.height == map.height else { return }
        map.pixels.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return }
            texture.replace(
                region: MTLRegionMake2D(0, 0, map.width, map.height),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: map.width * 4
            )
        }
    }

    private static func makePipeline(
        device: MTLDevice,
        label: String,
        pixelFormat: MTLPixelFormat,
        vertexFn: MTLFunction,
        fragmentFn: MTLFunction
    ) -> MTLRenderPipelineState? {
        let pipeDesc = MTLRenderPipelineDescriptor()
        pipeDesc.label = label
        pipeDesc.vertexFunction = vertexFn
        pipeDesc.fragmentFunction = fragmentFn
        pipeDesc.colorAttachments[0].pixelFormat = pixelFormat
        pipeDesc.colorAttachments[0].isBlendingEnabled = true
        pipeDesc.colorAttachments[0].rgbBlendOperation = .add
        pipeDesc.colorAttachments[0].alphaBlendOperation = .add
        pipeDesc.colorAttachments[0].sourceRGBBlendFactor = .one
        pipeDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        pipeDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        pipeDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        return try? device.makeRenderPipelineState(descriptor: pipeDesc)
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct SnowInstance {
        float x;
        float y;
        float size;
        float rotation;
        float tiltScale;
        float motionStretch;
        float velAngle;
        uint packedStyle;
    };

    struct SnowUniforms {
        float invWidth2;
        float invHeight2;
        float invWidth;
        float invHeight;
        float lightDirX;
        float lightDirY;
        float edrHeadroom;
        float pad;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
        float2 screenUV;
        float crestBaseY;
        float2 crestBoundsX;
        half2 localPos;
        half opacity;
        half glint;
        half warmth;
        half bokehFactor;
        uint isCrest [[flat]];
    };

    // Hash & cellular spherical-dome primitives for fluffy cumulus snowdrifts.
    static inline float snowHash1(float n) {
        return fract(sin(n * 127.1f + 311.7f) * 43758.5453f);
    }

    static inline float2 snowHash2(float2 p) {
        float2 q = float2(dot(p, float2(127.1f, 311.7f)), dot(p, float2(269.5f, 183.3f)));
        return fract(sin(q) * 43758.5453f);
    }

    // 1D union of overlapping round snow puffs: convex pillowy tops + crisp tucked creases!
    static inline float puff1D(float x, float seed) {
        float i = floor(x);
        float f = x - i;
        float best = 0.0f;
        for (int k = -1; k <= 1; ++k) {
            float cell = i + float(k);
            float h = snowHash1(cell + seed * 13.37f);
            float center = float(k) + 0.18f + 0.64f * h;
            float invRad = 1.0f / (0.68f + 0.42f * snowHash1(cell + seed * 7.13f + 19.1f));
            float d = (f - center) * invRad;
            float dome = sqrt(max(0.0f, 1.0f - d * d));
            best = max(best, dome * (0.72f + 0.28f * h));
        }
        return best;
    }

    static inline float cumulusProfile(float wx, float seed) {
        return 0.55f * puff1D(wx * 0.078f, seed)
             + 0.30f * puff1D(wx * 0.215f, seed + 17.3f)
             + 0.15f * puff1D(wx * 0.560f, seed + 41.9f);
    }

    // 2D overlapping cumulus cotton-tuft domes for internal 3D volumetric snow bumps & folds.
    static inline float puff2DLayer(float2 p, float seed) {
        float2 ip = floor(p);
        float2 fp = p - ip;
        float best = 0.0f;
        for (int jy = -1; jy <= 1; ++jy) {
            for (int jx = -1; jx <= 1; ++jx) {
                float2 off = float2(float(jx), float(jy));
                float2 h = snowHash2(ip + off + seed);
                float2 c = off + 0.16f + 0.68f * h;
                float2 diff = fp - c;
                diff.y *= 1.28f; // slightly oblate horizontal snow pillows
                float r2 = dot(diff, diff) * (0.95f + 0.55f * h.x);
                float dome = sqrt(max(0.0f, 1.0f - r2));
                best = max(best, dome * (0.76f + 0.24f * h.y));
            }
        }
        return best;
    }

    static inline float snowTuftField(float2 p, float seed) {
        return 0.54f * puff2DLayer(p * 0.135f, seed)
             + 0.31f * puff2DLayer(p * 0.310f + float2(7.3f, 3.1f), seed + 11.0f)
             + 0.15f * puff2DLayer(p * 0.720f + float2(2.9f, 9.7f), seed + 29.0f);
    }

    vertex VertexOut snowVertex(
        uint vid [[vertex_id]],
        uint iid [[instance_id]],
        constant SnowInstance *instances [[buffer(0)]],
        constant SnowUniforms &uniforms [[buffer(1)]]
    ) {
        SnowInstance inst = instances[iid];
        uint style = inst.packedStyle;
        uint tile = style & 0xFFu;

        // Tile 255 = Sculptural 3-layer cumulus snowbank with rounded macOS window corner wrap!
        if (tile == 255u) {
            bool isRight = (vid == 1u || vid == 3u);
            bool isBottom = (vid >= 2u);
            float wx = isRight ? inst.size : inst.x;
            float hEnd = isRight ? inst.motionStretch : inst.tiltScale;
            float wy = isBottom ? (inst.y + 18.0f) : (inst.y - hEnd * 1.28f - 7.5f);

            VertexOut out;
            out.position = float4(
                wx * uniforms.invWidth2 - 1.0f,
                1.0f - wy * uniforms.invHeight2,
                0.0f,
                1.0f
            );
            out.uv = float2(wx, wy);
            out.screenUV = float2(wx * uniforms.invWidth, wy * uniforms.invHeight);
            out.crestBaseY = inst.y;
            out.crestBoundsX = float2(inst.rotation, inst.velAngle);
            out.localPos = half2(half(hEnd), half((style >> 8u) & 0xFFu));
            out.opacity = 1.0h;
            out.glint = 0.0h;
            out.warmth = 1.0h;
            out.bokehFactor = 0.0h;
            out.isCrest = 1u + ((style >> 16u) & 1u);
            return out;
        }

        const float2 corners[4] = {
            float2(-0.5f, -0.5f),
            float2( 0.5f, -0.5f),
            float2(-0.5f,  0.5f),
            float2( 0.5f,  0.5f)
        };

        float2 c = corners[vid];

        // 3D crystal tumble foreshortening followed by in-plane spin.
        float2 local = float2(c.x * inst.tiltScale, c.y);
        float s = sin(inst.rotation);
        float cs = cos(inst.rotation);
        float2 rotated = float2(
            local.x * cs - local.y * s,
            local.x * s  + local.y * cs
        );

        // Subtle shutter elongation along velocity vector for fast foreground/gust flakes.
        float2 vDir = float2(cos(inst.velAngle), sin(inst.velAngle));
        float along = dot(rotated, vDir);
        float2 stretched = rotated + vDir * (along * (inst.motionStretch - 1.0f));

        float2 world = float2(inst.x, inst.y) + stretched * inst.size;

        VertexOut out;
        out.position = float4(
            world.x * uniforms.invWidth2 - 1.0f,
            1.0f - world.y * uniforms.invHeight2,
            0.0f,
            1.0f
        );
        out.screenUV = float2(world.x * uniforms.invWidth, world.y * uniforms.invHeight);
        out.crestBaseY = 0.0f;
        out.crestBoundsX = float2(0.0f);
        out.localPos = half2(rotated);

        uint col = tile & 7u;
        uint row = tile >> 3u;

        float2 cellUV = (c + 0.5f) * (126.0f / 128.0f) + (1.0f / 128.0f);
        out.uv = (float2(float(col), float(row)) + cellUV) * 0.125f;

        out.opacity = half((style >> 8u) & 0xFFu) * (1.0h / 255.0h);
        out.glint   = half((style >> 16u) & 0xFFu) * (1.0h / 255.0h);
        out.warmth  = half((style >> 24u) & 0xFFu) * (1.0h / 255.0h);
        out.bokehFactor = (tile >= 56u) ? 1.0h : clamp(half((inst.size - 12.0f) * 0.03f), 0.0h, 0.45h);
        out.isCrest = 0u;
        return out;
    }

    fragment half4 snowFragment(
        VertexOut in [[stage_in]],
        constant SnowUniforms &uniforms [[buffer(1)]],
        texture2d<half, access::sample> atlas [[texture(0)]],
        texture2d<half, access::sample> wallpaperIBL [[texture(1)]],
        sampler samp [[sampler(0)]]
    ) {
        if (in.isCrest != 0u) {
            float wx = in.uv.x;
            float wy = in.uv.y;
            float winMinX = in.crestBoundsX.x;
            float winMaxX = in.crestBoundsX.y;
            float winTopY = in.crestBaseY;
            bool frontOverhang = (in.isCrest == 2u);

            float hRaw = float(in.localPos.x);
            float seed = float(in.localPos.y) * 0.17f;

            // 1. Plump radial wrap around macOS 12.5pt rounded window corners (no flat cliff or sharp icicle tip!).
            const float R = 12.5f;
            float dLeft  = max(0.0f, (winMinX + R) - wx);
            float dRight = max(0.0f, wx - (winMaxX - R));
            float dCorner = max(dLeft, dRight);
            float clampedDC = min(dCorner, R);
            float shoulderDrop = R - sqrt(max(0.0f, R * R - clampedDC * clampedDC));
            float surfaceBaseY = winTopY + shoulderDrop;

            float pastOuter = max(0.0f, dCorner - R);
            if (!frontOverhang && pastOuter > 0.05f) {
                return half4(0.0h);
            }

            // Round plump snow cap on the outer 3.4pt overhang past `winMinX`/`winMaxX`:
            float outerNorm = clamp(pastOuter / 3.4f, 0.0f, 1.0f);
            float outerRoundCap = frontOverhang ? pow(max(0.0f, 1.0f - outerNorm * outerNorm), 0.42f) : 1.0f;
            float distFromOuterEdge = min(wx - (winMinX - 3.4f), (winMaxX + 3.4f) - wx);
            float cornerArch = clamp(distFromOuterEdge / 36.0f, 0.0f, 1.0f);
            float cornerScale = (0.26f + 0.74f * smoothstep(0.0f, 1.0f, cornerArch)) * outerRoundCap;

            float H = hRaw * cornerScale;
            if (H <= 0.10f) {
                return half4(0.0h);
            }

            // 2. Aperiodic, organic overlapping snowdrifts (incommensurate frequencies -> ZERO repeating molehills!).
            float c0 = cumulusProfile(wx * 0.96f, seed);
            float c1 = cumulusProfile(wx * 1.12f + 41.2f, seed + 13.7f);
            float fineRim = puff1D(wx * 1.25f, seed + 67.1f);
            float microFuzz = puff1D(wx * 2.60f, seed + 91.4f);

            float h0 = H * (0.68f + 0.46f * c0 + 0.07f * fineRim + 0.035f * microFuzz);

            // Gentle, sweeping foreground snowdrift fold (`h1` blends seamlessly into flanks with zero hard outline):
            float sweep1 = 0.52f * sin(wx * 0.023f + seed * 1.9f)
                         + 0.31f * sin(wx * 0.039f - seed * 1.3f + 1.7f)
                         + 0.17f * sin(wx * 0.063f + seed * 0.7f + 3.1f);
            float arch1 = smoothstep(-0.18f, 0.58f, sweep1) * 0.74f;
            float h1 = H * arch1 * (0.66f + 0.44f * c1 + 0.06f * fineRim);

            float top0 = surfaceBaseY - h0;
            float top1 = surfaceBaseY - h1;
            float topOuter = min(top0, top1);

            // Feathery snow tufts draping 0.4..3.2pt over the window's top bezel & hugging around the rounded corner!
            float cornerWrapBottom = smoothstep(2.5f, R, dCorner) * (1.0f - outerNorm * 0.65f) * 3.2f;
            float bezelFringe = (0.45f + 2.15f * pow(cumulusProfile(wx * 1.55f + 19.0f, seed + 53.0f), 1.25f) + 0.55f * fineRim)
                              * smoothstep(0.5f, 3.5f, H) * outerRoundCap;
            float botY = frontOverhang
                ? (surfaceBaseY + bezelFringe + cornerWrapBottom - pastOuter * 0.65f)
                : (winTopY + 3.5f);

            // Soft contact shadow cast onto the window titlebar right beneath the fluffy snow fringe.
            if (frontOverhang && wy > botY && wy < botY + 3.0f && wx > winMinX + 1.0f && wx < winMaxX - 1.0f && wy > surfaceBaseY) {
                float sh = (1.0f - smoothstep(botY, botY + 2.8f, wy)) * smoothstep(0.6f, 4.0f, H) * 0.24f;
                return half4(half3(0.02h, 0.04h, 0.11h) * half(sh), half(sh));
            }

            if (wy < topOuter - 1.4f || wy > botY + 1.3f) {
                return half4(0.0h);
            }

            float topAA = smoothstep(topOuter - 0.65f, topOuter + 1.15f, wy);
            float botAA = frontOverhang ? (1.0f - smoothstep(botY - 0.95f, botY + 0.95f, wy)) : 1.0f;
            float alpha = topAA * botAA * smoothstep(0.10f, 0.85f, H);
            if (alpha <= 0.003f) {
                return half4(0.0h);
            }

            // 3. Soft diagonal snowdrift fold (`w1` fades gently on flanks so drifts merge naturally without cut-out borders!).
            float flankFade = smoothstep(2.8f, 9.5f, h1) * smoothstep(1.5f, 6.5f, top1 - top0);
            float w1 = smoothstep(top1 - 0.9f, top1 + 2.2f, wy) * flankFade;
            float ridgeCreaseAO = smoothstep(top1 - 6.5f, top1 - 0.2f, wy) * (1.0f - smoothstep(top1 - 0.4f, top1 + 1.8f, wy)) * flankFade * 0.55f;

            float localTop = mix(top0, top1, w1);
            float localSpan = max(2.5f, botY - localTop);
            float dFromRidgeTop = max(0.0f, wy - localTop);
            float ridgeV = clamp(dFromRidgeTop / localSpan, 0.0f, 1.0f);

            // 4. Tactile 3D fluffy cotton-snow clusters (`snowTuftField` domes + crisp upward normal relief!).
            // Slight diagonal wind-shear (`wy * 0.22f` in X) gives realistic wind-swept snow layering!
            float2 tp = float2(wx + wy * 0.22f + w1 * 19.0f, wy * 1.15f - w1 * 4.0f);
            const float eps = 0.65f;
            float fC = snowTuftField(tp, seed);
            float fX = snowTuftField(tp + float2(eps, 0.0f), seed);
            float fY = snowTuftField(tp + float2(0.0f, eps), seed);
            // Micro crystalline fluff grain (`1.2pt` scale) so snow looks powdery & frosty, never smooth plastic!
            float frostGrain = puff2DLayer(tp * 0.95f + float2(13.1f, 5.7f), seed + 71.0f);
            float gradX = (fX - fC) * (1.0f / eps);
            float gradY = (fY - fC) * (1.0f / eps);

            float macroNy = mix(-0.92f, 0.76f, pow(ridgeV, 0.85f));
            float cornerNx = (dLeft > 0.0f ? -1.0f : (dRight > 0.0f ? 1.0f : 0.0f)) * smoothstep(1.5f, R, dCorner) * 0.60f;
            float3 normal = normalize(float3(-gradX * 2.45f + cornerNx, -gradY * 2.85f + macroNy, 0.62f));

            float2 iblUV = clamp(float2(wx * uniforms.invWidth, max(winTopY - 10.0f, 2.0f) * uniforms.invHeight), float2(0.003f), float2(0.997f));
            half4 wp = wallpaperIBL.sample(samp, iblUV);
            half peakCh = max(wp.r, max(wp.g, max(wp.b, 0.18h)));
            half3 wpHue = mix(half3(1.0h), wp.rgb / peakCh, 0.58h);

            float3 keyLight = normalize(float3(-0.24f + uniforms.lightDirX * 0.25f, -0.86f, 0.45f));
            float ndotl = clamp(dot(normal, keyLight) * 0.5f + 0.5f, 0.0f, 1.0f);

            // Sunlit upper rim on outer silhouette & overlapping pillows, contrasted against deep blue tuft undersides!
            float pillowRim = (1.0f - smoothstep(0.0f, 2.8f, dFromRidgeTop)) * (0.58f + 0.42f * fC);
            float tuftCrevice = clamp((0.64f - fC) * 2.35f, 0.0f, 1.0f);
            float undersideAO = smoothstep(0.42f, 1.0f, ridgeV) * (0.65f + 0.35f * (1.0f - frostGrain));

            float shade = clamp(
                ndotl * 0.76f
                + pillowRim * 0.48f
                + (fC - 0.5f) * 0.38f
                + (frostGrain - 0.5f) * 0.14f
                - ridgeCreaseAO * 0.56f
                - tuftCrevice * 0.34f
                - undersideAO * 0.42f,
                0.0f,
                1.0f
            );

            // Rich luminous winter subsurface palette: velvety cobalt-periwinkle crevices -> glacial cyan-blue -> pure sunlit snow!
            half3 deepCrevice = half3(0.40h, 0.55h, 0.88h) * mix(half3(1.0h), wpHue, 0.38h);
            half3 midGlacial  = half3(0.71h, 0.83h, 0.98h) * mix(half3(1.0h), wpHue, 0.34h);
            half3 sunlitSnow  = half3(0.98h, 0.995h, 1.00h) * mix(half3(1.0h), wpHue, 0.24h);

            half sHalf = half(shade);
            half3 snowRGB = (sHalf < 0.50h)
                ? mix(deepCrevice, midGlacial, sHalf * 2.0h)
                : mix(midGlacial, sunlitSnow, (sHalf - 0.50h) * 2.0h);

            float sparkleNoise = snowHash1(floor(wx * 1.8f) + floor(wy * 1.8f) * 57.0f + seed * 100.0f);
            half microSparkle = (sparkleNoise > 0.935f) ? half((sparkleNoise - 0.935f) * 15.0f * pillowRim) : 0.0h;

            half edrPeak = half(clamp(uniforms.edrHeadroom, 1.0f, 1.82f));
            half outA = half(min(0.99f, alpha));
            half3 spec = half3(0.98h, 0.995h, 1.04h) * ((half(pillowRim) * 0.12h + microSparkle * 0.26h) * outA * edrPeak);
            half3 finalRGB = min(snowRGB * outA + spec, half3(edrPeak));
            return half4(finalRGB, outA);
        }

        half4 tex = atlas.sample(samp, in.uv);
        if (tex.a <= 0.0015h) {
            return half4(0.0h);
        }

        // 1. Sample diffused desktop wallpaper IBL with subtle optical ice/bokeh lens refraction.
        float2 refractShift = float2(in.localPos) * mix(0.008f, 0.028f, float(in.bokehFactor));
        float2 iblUV = clamp(in.screenUV - refractShift, float2(0.003f), float2(0.997f));
        half4 wp = wallpaperIBL.sample(samp, iblUV);
        half3 wpColor = wp.rgb;
        half bgLum = wp.a;

        // 2. Atmospheric depth tint + directional crown shading toward the wallpaper's main light source.
        half3 farTint  = half3(0.85h, 0.925h, 1.00h);
        half3 nearTint = half3(0.99h, 0.995h, 1.00h);
        half3 baseTint = mix(farTint, nearTint, in.warmth);

        half2 lightDir = half2(uniforms.lightDirX, uniforms.lightDirY);
        half lightAlign = clamp(dot(in.localPos * 2.0h, lightDir), -1.0h, 1.0h);
        half3 crownShade = mix(half3(0.92h, 0.95h, 1.00h), half3(1.05h, 1.04h, 1.02h), lightAlign * 0.5h + 0.5h);
        baseTint *= crownShade;

        // 3. Albedo-preserving translucent rim-scatter:
        //    feathered ice rims & foreground bokeh catch golden lamp glow, while dense crystal cores stay pure white!
        half peakCh = max(wpColor.r, max(wpColor.g, max(wpColor.b, 0.22h)));
        half minCh  = min(wpColor.r, min(wpColor.g, wpColor.b));
        half3 luminousHue = mix(half3(1.0h), wpColor / peakCh, 0.82h);

        half rimProfile = 1.0h - smoothstep(0.16h, 0.74h, tex.a);
        half scatterSpatial = mix(rimProfile * 0.80h + 0.12h, 0.92h, in.bokehFactor);
        half lightStrength = smoothstep(0.18h, 0.82h, bgLum);
        half wrapWeight = scatterSpatial * lightStrength * mix(0.46h, 0.68h, in.bokehFactor);
        half3 wrappedTint = mix(baseTint, luminousHue * 1.04h, wrapWeight);

        // 4. Adaptive glacial contrast specifically over bright NEUTRAL-WHITE wallpaper regions!
        half neutralWhite = smoothstep(0.70h, 0.94h, bgLum) * (1.0h - clamp((peakCh - minCh) * 2.4h, 0.0h, 1.0h));
        half shadowSide = clamp(-lightAlign * 0.5h + 0.5h, 0.0h, 1.0h);
        wrappedTint = mix(wrappedTint, half3(0.69h, 0.80h, 0.95h), neutralWhite * shadowSide * 0.48h);

        half effectiveOpacity = min(1.0h, in.opacity * (1.0h + neutralWhite * 0.15h));
        half outA = min(1.0h, tex.a * effectiveOpacity + in.glint * tex.a * 0.22h);

        // Diffuse snow body (strictly premultiplied <= outA for zero edge fringes).
        half3 bodyRGB = min(tex.rgb * wrappedTint * effectiveOpacity, half3(outA));

        // 5. Mie forward-scatter rim glow right over bright bulbs + EDR Fresnel crystal diamond sparkles!
        half edrPeak = half(clamp(uniforms.edrHeadroom, 1.0f, 1.82f));
        half3 mieRimBloom = luminousHue * (smoothstep(0.64h, 0.98h, bgLum) * rimProfile * outA * 0.20h * edrPeak);

        half coreMask = smoothstep(0.30h, 0.76h, tex.a);
        half3 prismTint = mix(half3(0.95h, 0.985h, 1.03h), luminousHue * 0.35h + half3(0.68h), lightStrength * 0.45h);
        half3 specularRGB = prismTint * (coreMask * in.glint * (0.56h * edrPeak));

        half3 finalRGB = min(bodyRGB + mieRimBloom + specularRGB, half3(edrPeak));
        return half4(finalRGB, outA);
    }
    """
}

/// Per-screen single-pass instanced Metal renderer with EDR & Wallpaper IBL support.
final class MetalSnowSurfaceRenderer {
    private static let ringCount = 3
    private static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB)
    private static let extendedSRGBSpace = CGColorSpace(name: CGColorSpace.extendedSRGB)

    private let context: MetalSnowContext
    private var instanceBuffers: [MTLBuffer] = []
    private var iblTexture: MTLTexture?
    private var lastRequestedSpec: WallpaperSourceSpec?
    private var iblStamp: String = ""
    private(set) var lightDirection = CGPoint(x: -0.55, y: -0.83)
    private var capacity: Int = 0
    private var ringIndex: Int = 0
    private var usingEDR: Bool = false

    private let passDescriptor: MTLRenderPassDescriptor = {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        return pass
    }()
    private let lock = NSLock()
    private var inFlightFrames: Int = 0

    init(context: MetalSnowContext, initialCapacity: Int) {
        self.context = context
        ensureCapacity(max(initialCapacity, 128))
    }

    func syncIBL(from primary: MetalSnowSurfaceRenderer) {
        iblTexture = primary.iblTexture
        lightDirection = primary.lightDirection
    }

    func configure(layer: CAMetalLayer, enableEDR: Bool) {
        layer.device = context.device
        layer.isOpaque = false
        layer.framebufferOnly = true
        layer.maximumDrawableCount = 2
        layer.presentsWithTransaction = false
        layer.backgroundColor = CGColor(gray: 0, alpha: 0)
        setEDRMode(on: layer, enabled: enableEDR)
    }

    func setEDRMode(on layer: CAMetalLayer, enabled: Bool) {
        let targetFormat: MTLPixelFormat = enabled ? .rgba16Float : .bgra8Unorm
        guard usingEDR != enabled
            || layer.pixelFormat != targetFormat
            || layer.wantsExtendedDynamicRangeContent != enabled else { return }
        usingEDR = enabled
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.pixelFormat = targetFormat
        layer.wantsExtendedDynamicRangeContent = enabled
        layer.colorspace = enabled ? Self.extendedSRGBSpace : Self.srgbSpace
        CATransaction.commit()
    }

    /// Checks wallpaper metadata in microseconds; decodes & blurs off the main thread only when changed.
    func requestWallpaperUpdate(for screen: NSScreen, onLightDirection: @escaping (CGPoint) -> Void) {
        let spec = WallpaperLighting.captureSpec(for: screen)
        guard spec != lastRequestedSpec || iblTexture == nil else { return }
        lastRequestedSpec = spec

        WallpaperLighting.sampleAsync(spec: spec) { [weak self] map in
            guard let self, self.lastRequestedSpec?.stamp == map.sourceStamp else { return }
            self.iblStamp = map.sourceStamp
            self.lightDirection = map.lightDir
            if let existing = self.iblTexture, existing.width == map.width, existing.height == map.height {
                MetalSnowContext.updateIBLTexture(existing, with: map)
            } else {
                self.iblTexture = MetalSnowContext.makeIBLTexture(device: self.context.device, map: map)
            }
            onLightDirection(map.lightDir)
        }
    }

    private func ensureCapacity(_ needed: Int) {
        guard needed > capacity else { return }
        let newCap = max(needed, capacity * 2, 512)
        let byteLen = newCap * MemoryLayout<SnowInstance>.stride
        var buffers: [MTLBuffer] = []
        buffers.reserveCapacity(Self.ringCount)
        for _ in 0..<Self.ringCount {
            guard let buf = context.device.makeBuffer(length: byteLen, options: .storageModeShared) else {
                return
            }
            buffers.append(buf)
        }
        instanceBuffers = buffers
        capacity = newCap
    }

    func render(
        simulation: SnowSimulation,
        into layer: CAMetalLayer,
        viewportSize: CGSize,
        maxAirborneParticles: Int,
        edrHeadroom: CGFloat,
        planeFilter: SnowPlaneFilter = .all(opacityScale: 1.0)
    ) {
        guard viewportSize.width > 1, viewportSize.height > 1 else { return }

        lock.lock()
        if inFlightFrames >= 2 {
            lock.unlock()
            return
        }
        inFlightFrames += 1
        lock.unlock()

        let releaseSlot: () -> Void = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.inFlightFrames = max(0, self.inFlightFrames - 1)
            self.lock.unlock()
        }

        let neededCap = simulation.maxInstanceCapacity
        ensureCapacity(neededCap)
        guard instanceBuffers.count == Self.ringCount,
              let drawable = layer.nextDrawable(),
              let cmd = context.commandQueue.makeCommandBuffer() else {
            releaseSlot()
            return
        }

        let buffer = instanceBuffers[ringIndex]
        ringIndex = (ringIndex + 1) % Self.ringCount
        let ptr = buffer.contents().bindMemory(to: SnowInstance.self, capacity: capacity)
        let activeCount = simulation.fillInstances(
            into: ptr,
            maxBufferCapacity: capacity,
            maxAirborneCount: maxAirborneParticles,
            planeFilter: planeFilter
        )

        passDescriptor.colorAttachments[0].texture = drawable.texture

        guard let encoder = cmd.makeRenderCommandEncoder(descriptor: passDescriptor) else {
            releaseSlot()
            return
        }

        let w = Float(viewportSize.width)
        let h = Float(viewportSize.height)
        let effectiveHeadroom: Float = usingEDR ? Float(max(1.0, min(edrHeadroom, 1.82))) : 1.0
        var uniforms = SnowUniforms(
            invWidth2: 2.0 / w,
            invHeight2: 2.0 / h,
            invWidth: 1.0 / w,
            invHeight: 1.0 / h,
            lightDirX: Float(lightDirection.x),
            lightDirY: Float(lightDirection.y),
            edrHeadroom: effectiveHeadroom,
            pad: 0
        )

        let pipeline = usingEDR ? context.edrPipelineState : context.sdrPipelineState
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBuffer(buffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<SnowUniforms>.stride, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<SnowUniforms>.stride, index: 1)
        encoder.setFragmentTexture(context.atlasTexture, index: 0)
        encoder.setFragmentTexture(iblTexture ?? context.fallbackIBLTexture, index: 1)
        encoder.setFragmentSamplerState(context.samplerState, index: 0)
        if activeCount > 0 {
            encoder.drawPrimitives(
                type: .triangleStrip,
                vertexStart: 0,
                vertexCount: 4,
                instanceCount: activeCount
            )
        }
        encoder.endEncoding()

        cmd.addCompletedHandler { _ in
            releaseSlot()
        }
        cmd.present(drawable)
        cmd.commit()
    }
}
