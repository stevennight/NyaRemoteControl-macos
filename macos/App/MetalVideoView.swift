import AppKit
import Metal
import MetalKit
import CoreVideo

/// Zero-copy Metal view displaying `CVPixelBuffer` frames from VideoToolbox.
/// Automatically enables EDR (`itur_2100_PQ` + `rgba16Float`) when both the
/// stream and the current `NSScreen` support HDR, and falls back cleanly on SDR screens.
final class MetalVideoView: MTKView {
    private var commandQueue: MTLCommandQueue?
    private var textureCache: CVMetalTextureCache?
    private var pipelineBGRA: MTLRenderPipelineState?
    private var pipelineNV12: MTLRenderPipelineState?
    private var pipelineNV12HdrEdr: MTLRenderPipelineState?
    private var pipelineNV12HdrToSdr: MTLRenderPipelineState?
    private var latestBuffer: CVPixelBuffer?
    private var latestIsHdr: Bool = false
    private(set) var videoWidth: Int = 1920
    private(set) var videoHeight: Int = 1080
    private let bufferLock = NSLock()

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VSOut {
        float4 pos [[position]];
        float2 uv;
    };

    vertex VSOut nya_vs(uint vid [[vertex_id]]) {
        const float2 pos[4] = { {-1,-1}, {1,-1}, {-1,1}, {1,1} };
        const float2 uv[4]  = { {0,1}, {1,1}, {0,0}, {1,0} };
        VSOut o;
        o.pos = float4(pos[vid], 0.0, 1.0);
        o.uv  = uv[vid];
        return o;
    }

    fragment float4 nya_fs_bgra(VSOut in [[stage_in]],
                                texture2d<float> tex [[texture(0)]]) {
        constexpr sampler s(mag_filter::linear, min_filter::linear);
        return tex.sample(s, in.uv);
    }

    fragment float4 nya_fs_nv12(VSOut in [[stage_in]],
                                texture2d<float> texY [[texture(0)]],
                                texture2d<float> texUV [[texture(1)]]) {
        constexpr sampler s(mag_filter::linear, min_filter::linear);
        float y = (texY.sample(s, in.uv).r - 16.0/255.0) * (255.0/219.0);
        float2 uv = texUV.sample(s, in.uv).rg - float2(0.5, 0.5);
        float r = y + 1.5748 * uv.y;
        float g = y - 0.1873 * uv.x - 0.4681 * uv.y;
        float b = y + 1.8556 * uv.x;
        return float4(saturate(float3(r, g, b)), 1.0);
    }

    // BT.2020 PQ (HDR10) -> SDR tone-mapping fallback for SDR displays.
    static float3 pqToLinear(float3 pq) {
        const float m1 = 0.1593017578125;
        const float m2 = 78.84375;
        const float c1 = 0.8359375;
        const float c2 = 18.8515625;
        const float c3 = 18.6875;
        float3 p = pow(max(pq, 0.0), 1.0 / m2);
        return pow(max(p - c1, 0.0) / max(c2 - c3 * p, 1e-6), 1.0 / m1) * 10000.0;
    }

    // BT.2020 PQ (HDR10) -> extended linear BT.2020 for macOS EDR (`nits / 203.0`).
    fragment float4 nya_fs_nv12_hdr_edr(VSOut in [[stage_in]],
                                        texture2d<float> texY [[texture(0)]],
                                        texture2d<float> texUV [[texture(1)]]) {
        constexpr sampler s(mag_filter::linear, min_filter::linear);
        float y = (texY.sample(s, in.uv).r - 64.0/1023.0) * (1023.0/876.0);
        float2 uv = (texUV.sample(s, in.uv).rg - 512.0/1023.0) * (1023.0/896.0);
        float r = y + 1.4746 * uv.y;
        float g = y - 0.16455 * uv.x - 0.57135 * uv.y;
        float b = y + 1.8814 * uv.x;
        float3 nits = pqToLinear(saturate(float3(r, g, b)));
        return float4(nits / 203.0, 1.0);
    }

    fragment float4 nya_fs_nv12_hdr_to_sdr(VSOut in [[stage_in]],
                                           texture2d<float> texY [[texture(0)]],
                                           texture2d<float> texUV [[texture(1)]]) {
        constexpr sampler s(mag_filter::linear, min_filter::linear);
        float y = (texY.sample(s, in.uv).r - 64.0/1023.0) * (1023.0/876.0);
        float2 uv = (texUV.sample(s, in.uv).rg - 512.0/1023.0) * (1023.0/896.0);
        float r = y + 1.4746 * uv.y;
        float g = y - 0.16455 * uv.x - 0.57135 * uv.y;
        float b = y + 1.8814 * uv.x;
        float3 nits = pqToLinear(saturate(float3(r, g, b)));
        // Simple Reinhard tone mapping referenced to 200 nits SDR white
        float3 lin = nits / 200.0;
        float3 mapped = lin / (1.0 + lin);
        float3 srgb = pow(saturate(mapped), 1.0 / 2.2);
        return float4(srgb, 1.0);
    }
    """

    init(frame: NSRect) {
        let dev = MTLCreateSystemDefaultDevice()
        super.init(frame: frame, device: dev)
        self.enableSetNeedsDisplay = false
        self.isPaused = true
        self.framebufferOnly = true
        self.colorPixelFormat = .bgra8Unorm

        guard let dev else { return }
        self.commandQueue = dev.makeCommandQueue()
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &textureCache)
        buildPipelines(device: dev)
    }

    required init(coder: NSCoder) { fatalError("init(coder:) not supported") }

    private func buildPipelines(device: MTLDevice) {
        guard let lib = try? device.makeLibrary(source: Self.shaderSource, options: nil),
              let vs = lib.makeFunction(name: "nya_vs"),
              let fsBgra = lib.makeFunction(name: "nya_fs_bgra"),
              let fsNv12 = lib.makeFunction(name: "nya_fs_nv12"),
              let fsHdrEdr = lib.makeFunction(name: "nya_fs_nv12_hdr_edr"),
              let fsHdrToSdr = lib.makeFunction(name: "nya_fs_nv12_hdr_to_sdr") else { return }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vs
        desc.colorAttachments[0].pixelFormat = colorPixelFormat

        desc.fragmentFunction = fsBgra
        pipelineBGRA = try? device.makeRenderPipelineState(descriptor: desc)

        desc.fragmentFunction = fsNv12
        pipelineNV12 = try? device.makeRenderPipelineState(descriptor: desc)

        desc.fragmentFunction = fsHdrEdr
        pipelineNV12HdrEdr = try? device.makeRenderPipelineState(descriptor: desc)

        desc.fragmentFunction = fsHdrToSdr
        pipelineNV12HdrToSdr = try? device.makeRenderPipelineState(descriptor: desc)
    }

    func present(pixelBuffer: CVPixelBuffer, hdr: Bool) {
        bufferLock.lock()
        latestBuffer = pixelBuffer
        latestIsHdr = hdr
        videoWidth = max(1, CVPixelBufferGetWidth(pixelBuffer))
        videoHeight = max(1, CVPixelBufferGetHeight(pixelBuffer))
        bufferLock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.configureEdrIfNeeded(hdr: hdr)
            self?.draw()
        }
    }

    /// Letterboxed video rect inside `bounds` (AppKit bottom-left coordinates)
    /// so mouse coordinates map accurately to the remote desktop.
    func videoRectInBounds() -> NSRect {
        let bw = bounds.width
        let bh = bounds.height
        guard bw > 0, bh > 0, videoWidth > 0, videoHeight > 0 else { return bounds }
        let srcAspect = CGFloat(videoWidth) / CGFloat(videoHeight)
        let dstAspect = bw / bh
        if dstAspect > srcAspect {
            let w = bh * srcAspect
            return NSRect(x: (bw - w) * 0.5, y: 0, width: w, height: bh)
        } else {
            let h = bw / srcAspect
            return NSRect(x: 0, y: (bh - h) * 0.5, width: bw, height: h)
        }
    }

    private func configureEdrIfNeeded(hdr: Bool) {
        guard let layer = self.layer as? CAMetalLayer else { return }
        let screenEdr = (window?.screen?.maximumReferenceExtendedDynamicRangeColorComponentValue ?? 1.0) > 1.0
        let wantHdr = hdr && screenEdr
        if wantHdr && !layer.wantsExtendedDynamicRangeContent {
            layer.wantsExtendedDynamicRangeContent = true
            layer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)
            colorPixelFormat = .rgba16Float
            if let dev = device { buildPipelines(device: dev) }
        } else if !wantHdr && layer.wantsExtendedDynamicRangeContent {
            layer.wantsExtendedDynamicRangeContent = false
            layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
            colorPixelFormat = .bgra8Unorm
            if let dev = device { buildPipelines(device: dev) }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        bufferLock.lock()
        let pb = latestBuffer
        bufferLock.unlock()
        guard let pixelBuffer = pb,
              let cache = textureCache,
              let queue = commandQueue,
              let drawable = currentDrawable,
              let passDesc = currentRenderPassDescriptor,
              let cmdBuf = queue.makeCommandBuffer() else { return }

        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: passDesc) else { return }

        // Aspect-ratio preserving viewport (letterbox)
        let dw = Double(drawable.texture.width)
        let dh = Double(drawable.texture.height)
        let srcAspect = Double(max(1, CVPixelBufferGetWidth(pixelBuffer))) / Double(max(1, CVPixelBufferGetHeight(pixelBuffer)))
        let dstAspect = dw / max(1.0, dh)
        let vp: MTLViewport
        if dstAspect > srcAspect {
            let w = dh * srcAspect
            vp = MTLViewport(originX: (dw - w) * 0.5, originY: 0, width: w, height: dh, znear: 0, zfar: 1)
        } else {
            let h = dw / srcAspect
            vp = MTLViewport(originX: 0, originY: (dh - h) * 0.5, width: dw, height: h, znear: 0, zfar: 1)
        }
        enc.setViewport(vp)

        let planeCount = CVPixelBufferGetPlaneCount(pixelBuffer)
        let isEdrActive = (self.layer as? CAMetalLayer)?.wantsExtendedDynamicRangeContent ?? false
        let nv12Pipe: MTLRenderPipelineState?
        if latestIsHdr {
            nv12Pipe = isEdrActive ? (pipelineNV12HdrEdr ?? pipelineNV12) : (pipelineNV12HdrToSdr ?? pipelineNV12)
        } else {
            nv12Pipe = pipelineNV12
        }
        if planeCount >= 2, let pipe = nv12Pipe {
            let wY = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            let hY = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            let wUV = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
            let hUV = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
            let fmtY: MTLPixelFormat = latestIsHdr ? .r16Unorm : .r8Unorm
            let fmtUV: MTLPixelFormat = latestIsHdr ? .rg16Unorm : .rg8Unorm
            var texYRef: CVMetalTexture?
            var texUVRef: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, fmtY, wY, hY, 0, &texYRef)
            CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, fmtUV, wUV, hUV, 1, &texUVRef)
            if let tY = texYRef.flatMap(CVMetalTextureGetTexture),
               let tUV = texUVRef.flatMap(CVMetalTextureGetTexture) {
                enc.setRenderPipelineState(pipe)
                enc.setFragmentTexture(tY, index: 0)
                enc.setFragmentTexture(tUV, index: 1)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
        } else if let pipe = pipelineBGRA {
            let w = CVPixelBufferGetWidth(pixelBuffer)
            let h = CVPixelBufferGetHeight(pixelBuffer)
            var texRef: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, .bgra8Unorm, w, h, 0, &texRef)
            if let tex = texRef.flatMap(CVMetalTextureGetTexture) {
                enc.setRenderPipelineState(pipe)
                enc.setFragmentTexture(tex, index: 0)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
        }

        enc.endEncoding()
        cmdBuf.present(drawable)
        cmdBuf.commit()
    }
}
