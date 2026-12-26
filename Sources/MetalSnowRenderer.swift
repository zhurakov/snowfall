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
        half2 localPos;
        half opacity;
        half glint;
        half warmth;
        half bokehFactor;
        uint isCrest [[flat]];
    };

    vertex VertexOut snowVertex(
        uint vid [[vertex_id]],
        uint iid [[instance_id]],
        constant SnowInstance *instances [[buffer(0)]],
        constant SnowUniforms &uniforms [[buffer(1)]]
    ) {
        SnowInstance inst = instances[iid];
        uint style = inst.packedStyle;
        uint tile = style & 0xFFu;

        // Tile 255 = Seamless C1-continuous window-top snowdrift ribbon segment (zero discrete beads/granules).
        if (tile == 255u) {
            bool isRight = (vid == 1u || vid == 3u);
            bool isBottom = (vid >= 2u);
            float wx = isRight ? inst.size : inst.x;
            float hEnd = isRight ? inst.motionStretch : inst.tiltScale;
            float wy = isBottom ? (inst.y + 4.0f) : (inst.y - hEnd - 2.5f);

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
            out.localPos = half2(half(hEnd), half(inst.velAngle));
            out.opacity = 1.0h;
            out.glint = 0.0h;
            out.warmth = 1.0h;
            out.bokehFactor = 0.0h;
            out.isCrest = 1u;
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
        out.localPos = half2(rotated);

        uint col = tile & 7u;
        uint row = tile >> 3u;

        float2 cellUV = (c + 0.5f) * (126.0f / 128.0f) + (1.0f / 128.0f);
        out.uv = (float2(float(col), float(row)) + cellUV) * 0.125f;

        out.opacity = half((style >> 8u) & 0xFFu) * (1.0h / 255.0h);
        out.glint   = half((style >> 16u) & 0xFFu) * (1.0h / 255.0h);
        out.warmth  = half((style >> 24u) & 0xFFu) * (1.0h / 255.0h);
        // Tiles 56..63 are foreground cinema bokeh discs; larger flakes also refract more wallpaper light.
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
            float hBase = float(in.localPos.x);
            float phase = float(in.localPos.y);
            float amp = clamp(hBase * 0.28f, 0.0f, 1.0f);
            float softWave = (0.34f * sin(wx * 0.048f + phase) + 0.16f * sin(wx * 0.135f - phase * 1.4f)) * amp;
            float h = max(0.0f, hBase + softWave);
            if (h <= 0.05f) {
                return half4(0.0h);
            }

            float topY = in.crestBaseY - h;
            float d = wy - topY;
            float feather = smoothstep(-0.35f, 1.45f, d) * smoothstep(0.05f, 0.85f, h);
            if (feather <= 0.002f) {
                return half4(0.0h);
            }

            float2 iblUV = clamp(in.screenUV, float2(0.003f), float2(0.997f));
            half4 wp = wallpaperIBL.sample(samp, iblUV);
            half peakCh = max(wp.r, max(wp.g, max(wp.b, 0.22h)));
            half3 wpHue = mix(half3(1.0h), wp.rgb / peakCh, 0.32h);

            // Soft 3D pillowy snowdrift shading: luminous sunlit top crown -> cool powder-blue base shadow.
            half depthT = half(clamp(d / max(h + 1.5f, 2.5f), 0.0f, 1.0f));
            half3 crownWhite = half3(0.975h, 0.99h, 1.00h) * mix(half3(1.0h), wpHue, smoothstep(0.25h, 0.85h, wp.a) * 0.35h);
            half3 baseShadow = half3(0.79h, 0.87h, 0.97h);
            half3 snowRGB = mix(crownWhite, baseShadow, smoothstep(0.15h, 1.0h, depthT));

            half edrPeak = half(clamp(uniforms.edrHeadroom, 1.0f, 1.82f));
            half crownRim = half(1.0f - smoothstep(0.0f, 1.8f, max(0.0f, d)));
            half outA = half(min(0.96f, feather * 0.94f));
            half3 body = min(snowRGB * outA + half3(0.96h, 0.99h, 1.03h) * (crownRim * outA * 0.09h * edrPeak), half3(edrPeak));
            return half4(body, outA);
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
