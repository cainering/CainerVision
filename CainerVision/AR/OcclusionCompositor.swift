import ARKit
import CoreVideo
import Foundation
import Metal
import RealityKit
import UIKit
import simd

/// Per-pixel real-world occlusion that lands in RealityKit's rendered output (and so in recordings).
///
/// RealityKit's post-process callback gives us the finished frame (camera + virtual objects) and the
/// virtual objects' depth. For every pixel that has virtual content we compare its distance with the
/// real distance from ARKit (LiDAR scene depth, plus person depth when a person is segmented). When a
/// real surface is clearly closer, the camera image is shown instead of the virtual pixel, with a
/// soft depth feather so edges don't look cut out.
///
/// The compositor always copies a frame into `targetColorTexture` (a skipped pixel would freeze the view)
/// and hands back the texture the recorder should read, so the saved clip matches the screen.
final class OcclusionCompositor {
    enum Mode: String, CaseIterable {
        case custom
        case system
        case off

        var title: String {
            switch self {
            case .custom: return "Per-pixel"
            case .system: return "System"
            case .off: return "Off"
            }
        }
    }

    private struct FrameInputs {
        var captured: CVPixelBuffer
        var lidarDepth: CVPixelBuffer?
        var lidarConfidence: CVPixelBuffer?
        var segmentation: CVPixelBuffer?
        var personDepth: CVPixelBuffer?
        var rowX: SIMD4<Float>
        var rowY: SIMD4<Float>
    }

    private struct Uniforms {
        var rowX: SIMD4<Float>
        var rowY: SIMD4<Float>
        var params: SIMD4<Float>
        var flags: SIMD4<UInt32>
        var flags2: SIMD4<UInt32>
    }

    private let lock = NSLock()
    private var inputs: FrameInputs?
    private var modeValue: Mode = .custom
    private var debugTint = false

    private var pipelineDevice: MTLDevice?
    private var depthPipeline: MTLComputePipelineState?
    private var colorDepthPipeline: MTLComputePipelineState?
    private var buildFailed = false
    private var cache: CVMetalTextureCache?
    private var composed: MTLTexture?
    private var dummies: [MTLPixelFormat: MTLTexture] = [:]
    private var renderedFrames = 0
    private var lastStatus = ""

    var mode: Mode {
        get { lock.lock(); defer { lock.unlock() }; return modeValue }
        set { lock.lock(); modeValue = newValue; lock.unlock() }
    }

    var debugTintEnabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return debugTint }
        set { lock.lock(); debugTint = newValue; lock.unlock() }
    }

    // MARK: - Main thread

    /// Called from the ARSession delegate for each camera frame.
    func ingest(frame: ARFrame, orientation: UIInterfaceOrientation, viewport: CGSize) {
        guard viewport.width > 1, viewport.height > 1 else { return }
        let transform = frame.displayTransform(for: orientation, viewportSize: viewport).inverted()
        let rowX = SIMD4<Float>(Float(transform.a), Float(transform.c), Float(transform.tx), 0)
        let rowY = SIMD4<Float>(Float(transform.b), Float(transform.d), Float(transform.ty), 0)
        let next = FrameInputs(
            captured: frame.capturedImage,
            lidarDepth: frame.sceneDepth?.depthMap,
            lidarConfidence: frame.sceneDepth?.confidenceMap,
            segmentation: frame.segmentationBuffer,
            personDepth: frame.estimatedDepthData,
            rowX: rowX,
            rowY: rowY
        )
        lock.lock()
        inputs = next
        lock.unlock()
    }

    /// Compile the shaders ahead of the first frame so there is no hitch when the view starts.
    func prewarm() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        lock.lock()
        let needs = depthPipeline == nil && !buildFailed
        lock.unlock()
        if needs { _ = buildPipelines(on: device) }
    }

    // MARK: - Render thread

    /// Writes the final frame into `targetColorTexture` and returns the texture that holds it.
    func process(_ context: ARView.PostProcessContext) -> MTLTexture {
        let source = context.sourceColorTexture
        lock.lock()
        let activeMode = modeValue
        let current = inputs
        let tint = debugTint
        lock.unlock()

        guard activeMode == .custom else {
            publish(activeMode == .system ? "system (RealityKit's own occlusion)" : "off")
            copy(source, to: context.targetColorTexture, in: context.commandBuffer)
            return source
        }
        guard let current else {
            publish("per-pixel: waiting for the first camera frame")
            copy(source, to: context.targetColorTexture, in: context.commandBuffer)
            return source
        }
        guard source.textureType == .type2D, context.sourceDepthTexture.textureType == .type2D else {
            publish("per-pixel: unavailable (multisampled render target)")
            copy(source, to: context.targetColorTexture, in: context.commandBuffer)
            return source
        }
        guard let pipelines = buildPipelines(on: context.device) else {
            publish("per-pixel: unavailable (shader didn't compile)")
            copy(source, to: context.targetColorTexture, in: context.commandBuffer)
            return source
        }
        let depthTexture = context.sourceDepthTexture
        let isDepthFormat = Self.isDepthFormat(depthTexture.pixelFormat)
        let pipeline = isDepthFormat ? pipelines.depth : pipelines.color

        guard let output = outputTexture(like: source, device: context.device),
              let cache = textureCache(for: context.device) else {
            publish("per-pixel: unavailable (no texture cache)")
            copy(source, to: context.targetColorTexture, in: context.commandBuffer)
            return source
        }

        var retained: [CVMetalTexture] = []
        func make(_ buffer: CVPixelBuffer?, _ format: MTLPixelFormat, plane: Int = 0) -> MTLTexture {
            if let buffer, let result = Self.texture(from: buffer, format: format, plane: plane, cache: cache) {
                retained.append(result.0)
                return result.1
            }
            return dummy(format, device: context.device)
        }

        let hasLidar = current.lidarDepth != nil && current.lidarConfidence != nil
        let hasPerson = current.segmentation != nil && current.personDepth != nil
        let videoRange = CVPixelBufferGetPixelFormatType(current.captured) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

        let camY = make(current.captured, .r8Unorm, plane: 0)
        let camC = make(current.captured, .rg8Unorm, plane: 1)
        let lidar = make(hasLidar ? current.lidarDepth : nil, .r32Float)
        let conf = make(hasLidar ? current.lidarConfidence : nil, .r8Unorm)
        let mask = make(hasPerson ? current.segmentation : nil, .r8Unorm)
        let person = make(hasPerson ? current.personDepth : nil, .r16Float)

        var uniforms = Uniforms(
            rowX: current.rowX,
            rowY: current.rowY,
            params: SIMD4<Float>(context.projection.columns.3.z, 0.04, 0.02, 0.07),
            flags: SIMD4<UInt32>(1, hasLidar ? 1 : 0, hasPerson ? 1 : 0, Self.isLinear(source.pixelFormat) ? 1 : 0),
            flags2: SIMD4<UInt32>(videoRange ? 1 : 0, tint ? 1 : 0, 0, 0)
        )

        guard let encoder = context.commandBuffer.makeComputeCommandEncoder() else {
            copy(source, to: context.targetColorTexture, in: context.commandBuffer)
            return source
        }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(depthTexture, index: 1)
        encoder.setTexture(camY, index: 2)
        encoder.setTexture(camC, index: 3)
        encoder.setTexture(lidar, index: 4)
        encoder.setTexture(conf, index: 5)
        encoder.setTexture(mask, index: 6)
        encoder.setTexture(person, index: 7)
        encoder.setTexture(output, index: 8)
        encoder.setBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        let width = pipeline.threadExecutionWidth
        let height = max(pipeline.maxTotalThreadsPerThreadgroup / width, 1)
        let group = MTLSize(width: width, height: min(height, 8), depth: 1)
        let groups = MTLSize(
            width: (source.width + group.width - 1) / group.width,
            height: (source.height + group.height - 1) / group.height,
            depth: 1
        )
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: group)
        encoder.endEncoding()

        copy(output, to: context.targetColorTexture, in: context.commandBuffer)
        let keepAlive = retained
        context.commandBuffer.addCompletedHandler { _ in
            // Keep the camera and depth textures alive until the GPU is done with them.
            _ = keepAlive
        }

        renderedFrames += 1
        var sources: [String] = []
        if hasLidar { sources.append("LiDAR depth") }
        if hasPerson { sources.append("person depth") }
        let formats = "\(Self.formatName(source.pixelFormat)), depth \(Self.formatName(depthTexture.pixelFormat))"
        if sources.isEmpty {
            publish("per-pixel: no real-world depth in this frame (\(formats))")
        } else {
            publish("per-pixel on, \(sources.joined(separator: " + ")) (\(formats))")
        }
        return output
    }

    // MARK: - Helpers

    private func publish(_ text: String) {
        guard text != lastStatus else { return }
        lastStatus = text
        Diagnostics.setStatus("Occlusion", text)
    }

    private func copy(_ source: MTLTexture, to target: MTLTexture, in commandBuffer: MTLCommandBuffer) {
        guard let blit = commandBuffer.makeBlitCommandEncoder() else { return }
        blit.copy(
            from: source,
            sourceSlice: 0,
            sourceLevel: 0,
            sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: MTLSize(width: source.width, height: source.height, depth: 1),
            to: target,
            destinationSlice: 0,
            destinationLevel: 0,
            destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
        )
        blit.endEncoding()
    }

    private func outputTexture(like source: MTLTexture, device: MTLDevice) -> MTLTexture? {
        if let composed, composed.width == source.width, composed.height == source.height,
           composed.pixelFormat == source.pixelFormat {
            return composed
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: source.pixelFormat,
            width: source.width,
            height: source.height,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        let texture = device.makeTexture(descriptor: descriptor)
        composed = texture
        return texture
    }

    private func textureCache(for device: MTLDevice) -> CVMetalTextureCache? {
        if let cache, pipelineDevice?.registryID == device.registryID { return cache }
        var created: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &created) == kCVReturnSuccess else { return nil }
        cache = created
        return created
    }

    private func dummy(_ format: MTLPixelFormat, device: MTLDevice) -> MTLTexture {
        if let texture = dummies[format] { return texture }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 1, height: 1, mipmapped: false)
        descriptor.usage = .shaderRead
        let texture = device.makeTexture(descriptor: descriptor)!
        let zeros = [UInt8](repeating: 0, count: 8)
        zeros.withUnsafeBytes { raw in
            texture.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: 8)
        }
        dummies[format] = texture
        return texture
    }

    private static func texture(
        from buffer: CVPixelBuffer,
        format: MTLPixelFormat,
        plane: Int,
        cache: CVMetalTextureCache
    ) -> (CVMetalTexture, MTLTexture)? {
        let planar = CVPixelBufferIsPlanar(buffer)
        let width = planar ? CVPixelBufferGetWidthOfPlane(buffer, plane) : CVPixelBufferGetWidth(buffer)
        let height = planar ? CVPixelBufferGetHeightOfPlane(buffer, plane) : CVPixelBufferGetHeight(buffer)
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, format, width, height, plane, &cvTexture)
        guard status == kCVReturnSuccess, let cvTexture, let texture = CVMetalTextureGetTexture(cvTexture) else { return nil }
        return (cvTexture, texture)
    }

    private static func isDepthFormat(_ format: MTLPixelFormat) -> Bool {
        switch format {
        case .depth32Float, .depth16Unorm, .depth32Float_stencil8, .depth24Unorm_stencil8:
            return true
        default:
            return false
        }
    }

    /// Float and sRGB render targets hold linear light; the camera image is display-encoded.
    private static func isLinear(_ format: MTLPixelFormat) -> Bool {
        switch format {
        case .rgba16Float, .rgba32Float, .bgra8Unorm_srgb, .rgba8Unorm_srgb:
            return true
        default:
            return false
        }
    }

    private static func formatName(_ format: MTLPixelFormat) -> String {
        switch format {
        case .rgba16Float: return "rgba16f"
        case .bgra8Unorm: return "bgra8"
        case .bgra8Unorm_srgb: return "bgra8 sRGB"
        case .rgba8Unorm: return "rgba8"
        case .depth32Float: return "depth32f"
        case .r32Float: return "r32f"
        case .r16Float: return "r16f"
        case .depth16Unorm: return "depth16"
        default: return "format \(format.rawValue)"
        }
    }

    private func buildPipelines(on device: MTLDevice) -> (depth: MTLComputePipelineState, color: MTLComputePipelineState)? {
        lock.lock()
        if let depthPipeline, let colorDepthPipeline, pipelineDevice?.registryID == device.registryID {
            lock.unlock()
            return (depthPipeline, colorDepthPipeline)
        }
        if buildFailed {
            lock.unlock()
            return nil
        }
        lock.unlock()
        do {
            let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
            guard let depthFunction = library.makeFunction(name: "cvOccludeDepthFormat"),
                  let colorFunction = library.makeFunction(name: "cvOccludeColorFormat") else {
                throw UserFacingError(message: "missing function")
            }
            let depth = try device.makeComputePipelineState(function: depthFunction)
            let color = try device.makeComputePipelineState(function: colorFunction)
            lock.lock()
            pipelineDevice = device
            depthPipeline = depth
            colorDepthPipeline = color
            lock.unlock()
            return (depth, color)
        } catch {
            lock.lock()
            buildFailed = true
            lock.unlock()
            Diagnostics.crumb("occlusion: shader build failed \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Metal

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct OccUniforms {
        float4 rowX;
        float4 rowY;
        float4 params;   // x: near plane (m), y: depth margin, z: margin per meter, w: feather
        uint4 flags;     // x: has camera, y: has lidar, z: has person, w: output is linear
        uint4 flags2;    // x: camera is video range, y: debug tint
    };

    constant float3 kTint = float3(1.0, 0.0, 0.8);

    // Bilinear read of a metric depth map that ignores invalid texels. Returns (depth, weight).
    inline float2 lidarDepthAt(texture2d<float, access::read> depth,
                               texture2d<float, access::read> conf,
                               float2 uv) {
        float2 size = float2(depth.get_width(), depth.get_height());
        float2 p = uv * size - 0.5;
        float2 f = fract(p);
        int2 i0 = int2(floor(p));
        int2 hi = int2(size) - 1;
        float sum = 0.0;
        float weight = 0.0;
        for (int k = 0; k < 4; k++) {
            int2 o = int2(k & 1, k >> 1);
            int2 c = clamp(i0 + o, int2(0), hi);
            float w = ((o.x == 0) ? (1.0 - f.x) : f.x) * ((o.y == 0) ? (1.0 - f.y) : f.y);
            float d = depth.read(uint2(c)).r;
            float q = conf.read(uint2(c)).r;
            bool ok = isfinite(d) && d > 0.05 && q > 0.002;
            if (ok) {
                sum += d * w;
                weight += w;
            }
        }
        return float2(weight > 0.0 ? sum / weight : 0.0, weight);
    }

    inline float2 personDepthAt(texture2d<float, access::read> depth,
                                texture2d<float, access::read> mask,
                                float2 uv) {
        // Mask is bilinear for a soft edge; depth uses the nearest valid texel.
        float2 msize = float2(mask.get_width(), mask.get_height());
        float2 mp = uv * msize - 0.5;
        float2 mf = fract(mp);
        int2 mi = int2(floor(mp));
        int2 mhi = int2(msize) - 1;
        float m = 0.0;
        for (int k = 0; k < 4; k++) {
            int2 o = int2(k & 1, k >> 1);
            float w = ((o.x == 0) ? (1.0 - mf.x) : mf.x) * ((o.y == 0) ? (1.0 - mf.y) : mf.y);
            m += mask.read(uint2(clamp(mi + o, int2(0), mhi))).r * w;
        }
        float2 dsize = float2(depth.get_width(), depth.get_height());
        int2 dp = clamp(int2(uv * dsize), int2(0), int2(dsize) - 1);
        float d = depth.read(uint2(dp)).r;
        bool ok = isfinite(d) && d > 0.05;
        return float2(ok ? d : 0.0, ok ? m : 0.0);
    }

    inline float4 bilinearRead(texture2d<float, access::read> t, float2 q) {
        float2 tsz = float2(t.get_width(), t.get_height());
        float2 pp = q * tsz - 0.5;
        float2 ff = fract(pp);
        int2 ii = int2(floor(pp));
        int2 hh = int2(tsz) - 1;
        float4 a = t.read(uint2(clamp(ii, int2(0), hh)));
        float4 b = t.read(uint2(clamp(ii + int2(1, 0), int2(0), hh)));
        float4 c = t.read(uint2(clamp(ii + int2(0, 1), int2(0), hh)));
        float4 d = t.read(uint2(clamp(ii + int2(1, 1), int2(0), hh)));
        return mix(mix(a, b, ff.x), mix(c, d, ff.x), ff.y);
    }

    inline float4 compose(uint2 gid,
                          float4 src,
                          float vdepth,
                          constant OccUniforms &u,
                          texture2d<float, access::read> camY,
                          texture2d<float, access::read> camC,
                          texture2d<float, access::read> lidar,
                          texture2d<float, access::read> conf,
                          texture2d<float, access::read> mask,
                          texture2d<float, access::read> person,
                          uint2 size) {
        // RealityKit uses an infinite reverse-Z projection: 0 is nothing drawn, 1 is the near plane.
        if (!(vdepth > 1.0e-6)) return src;
        float virt = u.params.x / vdepth;
        if (!(virt > 0.02) || virt > 40.0) return src;

        float2 uv = (float2(gid) + 0.5) / float2(size);
        float2 img = float2(dot(u.rowX.xyz, float3(uv, 1.0)), dot(u.rowY.xyz, float3(uv, 1.0)));
        if (img.x < 0.0 || img.y < 0.0 || img.x > 1.0 || img.y > 1.0) return src;

        float margin = u.params.y + u.params.z * virt;
        float feather = u.params.w + 0.03 * virt;
        float occ = 0.0;
        if (u.flags.y != 0u) {
            float2 l = lidarDepthAt(lidar, conf, img);
            if (l.y > 0.0) {
                occ = smoothstep(margin, margin + feather, virt - l.x);
            }
        }
        if (u.flags.z != 0u) {
            float2 p = personDepthAt(person, mask, img);
            if (p.y > 0.0) {
                float occP = smoothstep(margin, margin + feather, virt - p.x) * smoothstep(0.25, 0.75, p.y);
                occ = max(occ, occP);
            }
        }
        if (occ <= 0.001) return src;

        // YCbCr camera frame to RGB (BT.601).
        float y = bilinearRead(camY, img).r;
        float2 cbcr = bilinearRead(camC, img).rg;
        if (u.flags2.x != 0u) {
            y = (y - 16.0 / 255.0) * (255.0 / 219.0);
            cbcr = (cbcr - 128.0 / 255.0) * (255.0 / 224.0);
        } else {
            cbcr = cbcr - 0.5;
        }
        float3 rgb = float3(y + 1.402 * cbcr.y,
                            y - 0.3441 * cbcr.x - 0.7141 * cbcr.y,
                            y + 1.772 * cbcr.x);
        rgb = saturate(rgb);
        if (u.flags.w != 0u) {
            rgb = pow(rgb, float3(2.2));
        }
        float3 outRGB = mix(src.rgb, rgb, occ);
        if (u.flags2.y != 0u) {
            outRGB = mix(outRGB, u.flags.w != 0u ? pow(kTint, float3(2.2)) : kTint, 0.35 * occ);
        }
        return float4(outRGB, src.a);
    }

    kernel void cvOccludeDepthFormat(texture2d<float, access::read> source [[texture(0)]],
                                     depth2d<float, access::read> vdepth [[texture(1)]],
                                     texture2d<float, access::read> camY [[texture(2)]],
                                     texture2d<float, access::read> camC [[texture(3)]],
                                     texture2d<float, access::read> lidar [[texture(4)]],
                                     texture2d<float, access::read> conf [[texture(5)]],
                                     texture2d<float, access::read> mask [[texture(6)]],
                                     texture2d<float, access::read> person [[texture(7)]],
                                     texture2d<float, access::write> output [[texture(8)]],
                                     constant OccUniforms &u [[buffer(0)]],
                                     uint2 gid [[thread_position_in_grid]]) {
        uint2 size = uint2(source.get_width(), source.get_height());
        if (gid.x >= size.x || gid.y >= size.y) return;
        float4 src = source.read(gid);
        float4 result = compose(gid, src, vdepth.read(gid), u, camY, camC, lidar, conf, mask, person, size);
        output.write(result, gid);
    }

    kernel void cvOccludeColorFormat(texture2d<float, access::read> source [[texture(0)]],
                                     texture2d<float, access::read> vdepth [[texture(1)]],
                                     texture2d<float, access::read> camY [[texture(2)]],
                                     texture2d<float, access::read> camC [[texture(3)]],
                                     texture2d<float, access::read> lidar [[texture(4)]],
                                     texture2d<float, access::read> conf [[texture(5)]],
                                     texture2d<float, access::read> mask [[texture(6)]],
                                     texture2d<float, access::read> person [[texture(7)]],
                                     texture2d<float, access::write> output [[texture(8)]],
                                     constant OccUniforms &u [[buffer(0)]],
                                     uint2 gid [[thread_position_in_grid]]) {
        uint2 size = uint2(source.get_width(), source.get_height());
        if (gid.x >= size.x || gid.y >= size.y) return;
        float4 src = source.read(gid);
        float4 result = compose(gid, src, vdepth.read(gid).r, u, camY, camC, lidar, conf, mask, person, size);
        output.write(result, gid);
    }
    """
}
