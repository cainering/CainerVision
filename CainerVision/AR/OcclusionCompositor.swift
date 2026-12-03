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
/// virtual objects' depth. For every pixel that has virtual content we decide how much a closer real
/// surface hides it, then blend the camera image over it by that amount.
///
/// Edge quality comes from three things:
/// - LiDAR depth is only 256x192, so its occlusion is upsampled with a joint bilateral filter guided by
///   the full-resolution camera image (the depth edge snaps to the hand's visible edge).
/// - ARKit's person matte (`ARMatteGenerator`) is high-resolution and soft-edged, so it takes over near a hand.
/// - A light, motion-aware temporal blend of the mask removes flicker.
///
/// Color: RealityKit's rendered background isn't the raw camera image (exposure, tone and color handling), and
/// pasting the raw image back produced bright seams. Each few frames the GPU samples pixels that have no virtual
/// content (where RealityKit's output *is* the background) and the CPU fits a small per-channel color
/// model from the converted camera image to RealityKit's output. The composite uses the fitted camera color.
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

    enum EdgeQuality: String, CaseIterable {
        case standard
        case high

        var title: String {
            switch self {
            case .standard: return "Standard"
            case .high: return "High"
            }
        }

        var radius: UInt32 {
            switch self {
            case .standard: return 1
            case .high: return 2
            }
        }
    }

    private struct FrameInputs {
        var captured: CVPixelBuffer
        var lidarDepth: CVPixelBuffer?
        var lidarConfidence: CVPixelBuffer?
        var rowX: SIMD4<Float>
        var rowY: SIMD4<Float>
    }

    private struct Uniforms {
        var rowX: SIMD4<Float>
        var rowY: SIMD4<Float>
        var params: SIMD4<Float>
        var flags: SIMD4<UInt32>
        var flags2: SIMD4<UInt32>
        var calA0: SIMD4<Float>
        var calA1: SIMD4<Float>
        var calA2: SIMD4<Float>
        var calB0: SIMD4<Float>
        var calB1: SIMD4<Float>
        var calB2: SIMD4<Float>
    }

    private struct Pipelines {
        var depth: MTLComputePipelineState
        var color: MTLComputePipelineState
        var calibrateDepth: MTLComputePipelineState
        var calibrateColor: MTLComputePipelineState
        var guide: MTLComputePipelineState
    }

    private static let calibrationColumns = 48
    private static let calibrationRows = 96

    private let lock = NSLock()
    private var inputs: FrameInputs?
    private var modeValue: Mode = .custom
    private var qualityValue: EdgeQuality = .high
    private var debugTint = false

    // Person matte (main thread produces, render thread consumes).
    private var matteDevice: MTLDevice?
    private var matteQueue: MTLCommandQueue?
    private var matteGenerator: ARMatteGenerator?
    private var alphaPool: [MTLTexture] = []
    private var matteDepthPool: [MTLTexture] = []
    private var poolIndex = 0
    private var matteBusy = false
    private var latestAlpha: MTLTexture?
    private var latestMatteDepth: MTLTexture?

    // Render thread state.
    private var pipelines: Pipelines?
    private var pipelineDevice: MTLDevice?
    private var buildFailed = false
    private var cache: CVMetalTextureCache?
    private var composed: MTLTexture?
    private var history: [MTLTexture] = []
    private var historyIndex = 0
    private var historyValid = false
    private var guideStorage: MTLTexture?
    private var dummies: [MTLPixelFormat: MTLTexture] = [:]
    private var frameCounter = 0
    private var lastStatus = ""
    private var calibrationBuffers: [MTLBuffer] = []
    private var calibrationInFlight = false
    private var calibration: [SIMD4<Float>] = OcclusionCompositor.identityCalibration
    private var calibrationSamples = 0
    private var calibrationResidual: Float = 0

    private static let identityCalibration: [SIMD4<Float>] = [
        SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0),
        SIMD4(0, 0, 0, 0), SIMD4(0, 0, 0, 0), SIMD4(0, 0, 0, 0),
    ]

    var mode: Mode {
        get { lock.lock(); defer { lock.unlock() }; return modeValue }
        set { lock.lock(); modeValue = newValue; lock.unlock() }
    }

    var edgeQuality: EdgeQuality {
        get { lock.lock(); defer { lock.unlock() }; return qualityValue }
        set { lock.lock(); qualityValue = newValue; lock.unlock() }
    }

    var debugTintEnabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return debugTint }
        set { lock.lock(); debugTint = newValue; lock.unlock() }
    }

    /// The latest plain-words state of the per-pixel pass (read-only, for the on-screen status).
    var statusText: String {
        lock.lock(); defer { lock.unlock() }
        return lastStatus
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
            rowX: rowX,
            rowY: rowY
        )
        lock.lock()
        inputs = next
        let wantsMatte = modeValue == .custom
        lock.unlock()
        if wantsMatte { generateMatte(for: frame) }
    }

    /// Compile the shaders ahead of the first frame so there is no hitch when the view starts.
    func prewarm() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        lock.lock()
        let needs = pipelines == nil && !buildFailed
        lock.unlock()
        if needs { _ = buildPipelines(on: device) }
    }

    /// ARKit's person matte: a high-resolution alpha for people and hands, plus a dilated depth that stays valid
    /// just past the silhouette. The textures are copied into our own pool and only published once the GPU is done.
    private func generateMatte(for frame: ARFrame) {
        guard frame.segmentationBuffer != nil, frame.estimatedDepthData != nil else {
            lock.lock()
            latestAlpha = nil
            latestMatteDepth = nil
            lock.unlock()
            return
        }
        lock.lock()
        let busy = matteBusy
        if !busy { matteBusy = true }
        lock.unlock()
        if busy { return }

        if matteGenerator == nil {
            guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
                lock.lock(); matteBusy = false; lock.unlock()
                return
            }
            matteDevice = device
            matteQueue = queue
            matteGenerator = ARMatteGenerator(device: device, matteResolution: .half)
        }
        guard let generator = matteGenerator, let queue = matteQueue, let device = matteDevice,
              let commandBuffer = queue.makeCommandBuffer() else {
            lock.lock(); matteBusy = false; lock.unlock()
            return
        }
        let alpha = generator.generateMatte(from: frame, commandBuffer: commandBuffer)
        let depth = generator.generateDilatedDepth(from: frame, commandBuffer: commandBuffer)
        poolIndex = (poolIndex + 1) % 3
        guard let alphaCopy = poolTexture(&alphaPool, like: alpha, device: device),
              let depthCopy = poolTexture(&matteDepthPool, like: depth, device: device),
              let blit = commandBuffer.makeBlitCommandEncoder() else {
            lock.lock(); matteBusy = false; lock.unlock()
            return
        }
        blit.copy(from: alpha, to: alphaCopy)
        blit.copy(from: depth, to: depthCopy)
        blit.endEncoding()
        commandBuffer.addCompletedHandler { [weak self] buffer in
            guard let self else { return }
            self.lock.lock()
            if buffer.status == .completed {
                self.latestAlpha = alphaCopy
                self.latestMatteDepth = depthCopy
            }
            self.matteBusy = false
            self.lock.unlock()
        }
        commandBuffer.commit()
    }

    private func poolTexture(_ pool: inout [MTLTexture], like source: MTLTexture, device: MTLDevice) -> MTLTexture? {
        if pool.count == 3, pool[0].width == source.width, pool[0].height == source.height,
           pool[0].pixelFormat == source.pixelFormat {
            return pool[poolIndex]
        }
        pool.removeAll()
        for _ in 0..<3 {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: source.pixelFormat,
                width: source.width,
                height: source.height,
                mipmapped: false
            )
            descriptor.usage = .shaderRead
            descriptor.storageMode = .private
            guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
            pool.append(texture)
        }
        return pool[poolIndex]
    }

    // MARK: - Render thread

    /// Writes the final frame into `targetColorTexture` and returns the texture that holds it.
    func process(_ context: ARView.PostProcessContext) -> MTLTexture {
        let source = context.sourceColorTexture
        lock.lock()
        let activeMode = modeValue
        let quality = qualityValue
        let current = inputs
        let tint = debugTint
        let alphaTexture = latestAlpha
        let matteDepthTexture = latestMatteDepth
        let model = calibration
        let residual = calibrationResidual
        let sampleCount = calibrationSamples
        lock.unlock()

        func passThrough(_ reason: String) -> MTLTexture {
            historyValid = false
            publish(reason)
            copy(source, to: context.targetColorTexture, in: context.commandBuffer)
            return source
        }

        guard activeMode == .custom else {
            return passThrough(activeMode == .system ? "system (RealityKit's own occlusion)" : "off")
        }
        guard let current else { return passThrough("per-pixel: waiting for the first camera frame") }
        guard source.textureType == .type2D, context.sourceDepthTexture.textureType == .type2D else {
            return passThrough("per-pixel: unavailable (multisampled render target)")
        }
        guard let pipelines = buildPipelines(on: context.device) else {
            return passThrough("per-pixel: unavailable (shader didn't compile)")
        }
        let depthTexture = context.sourceDepthTexture
        let isDepthFormat = Self.isDepthFormat(depthTexture.pixelFormat)
        let composePipeline = isDepthFormat ? pipelines.depth : pipelines.color
        let calibratePipeline = isDepthFormat ? pipelines.calibrateDepth : pipelines.calibrateColor

        guard let output = outputTexture(like: source, device: context.device),
              let cache = textureCache(for: context.device),
              let previous = historyTextures(like: source, device: context.device) else {
            return passThrough("per-pixel: unavailable (no texture cache)")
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
        let hasMatte = alphaTexture != nil && matteDepthTexture != nil
        let videoRange = CVPixelBufferGetPixelFormatType(current.captured) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

        let camY = make(current.captured, .r8Unorm, plane: 0)
        let camC = make(current.captured, .rg8Unorm, plane: 1)
        let lidar = make(hasLidar ? current.lidarDepth : nil, .r32Float)
        let conf = make(hasLidar ? current.lidarConfidence : nil, .r8Unorm)
        let matteAlpha = alphaTexture ?? dummy(.r8Unorm, device: context.device)
        let matteDepth = matteDepthTexture ?? dummy(.r16Float, device: context.device)

        var uniforms = Uniforms(
            rowX: current.rowX,
            rowY: current.rowY,
            params: SIMD4<Float>(context.projection.columns.3.z, 0.04, 0.02, 0.07),
            flags: SIMD4<UInt32>(1, hasLidar ? 1 : 0, hasMatte ? 1 : 0, Self.isLinear(source.pixelFormat) ? 1 : 0),
            flags2: SIMD4<UInt32>(videoRange ? 1 : 0, tint ? 1 : 0, quality.radius, historyValid ? 1 : 0),
            calA0: model[0], calA1: model[1], calA2: model[2],
            calB0: model[3], calB1: model[4], calB2: model[5]
        )

        guard let encoder = context.commandBuffer.makeComputeCommandEncoder() else {
            return passThrough("per-pixel: unavailable (no compute encoder)")
        }
        var guide = dummy(.rgba16Float, device: context.device)
        if hasLidar, let low = guideTexture(width: lidar.width, height: lidar.height, device: context.device) {
            encoder.setComputePipelineState(pipelines.guide)
            encoder.setTexture(camY, index: 2)
            encoder.setTexture(camC, index: 3)
            encoder.setTexture(low, index: 11)
            let gw = pipelines.guide.threadExecutionWidth
            let gh = max(pipelines.guide.maxTotalThreadsPerThreadgroup / gw, 1)
            let ggroup = MTLSize(width: gw, height: min(gh, 8), depth: 1)
            encoder.dispatchThreadgroups(
                MTLSize(width: (low.width + ggroup.width - 1) / ggroup.width, height: (low.height + ggroup.height - 1) / ggroup.height, depth: 1),
                threadsPerThreadgroup: ggroup
            )
            guide = low
        }
        encoder.setComputePipelineState(composePipeline)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(depthTexture, index: 1)
        encoder.setTexture(camY, index: 2)
        encoder.setTexture(camC, index: 3)
        encoder.setTexture(lidar, index: 4)
        encoder.setTexture(conf, index: 5)
        encoder.setTexture(matteAlpha, index: 6)
        encoder.setTexture(matteDepth, index: 7)
        encoder.setTexture(output, index: 8)
        encoder.setTexture(previous.read, index: 9)
        encoder.setTexture(previous.write, index: 10)
        encoder.setTexture(guide, index: 11)
        encoder.setBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        let width = composePipeline.threadExecutionWidth
        let height = max(composePipeline.maxTotalThreadsPerThreadgroup / width, 1)
        let group = MTLSize(width: width, height: min(height, 8), depth: 1)
        let groups = MTLSize(
            width: (source.width + group.width - 1) / group.width,
            height: (source.height + group.height - 1) / group.height,
            depth: 1
        )
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: group)

        // Every few frames, sample pixels without virtual content to fit the camera-to-RealityKit color model.
        frameCounter += 1
        var calibrationBuffer: MTLBuffer?
        lock.lock()
        let canCalibrate = !calibrationInFlight
        lock.unlock()
        if frameCounter % 4 == 0, canCalibrate,
           let buffer = nextCalibrationBuffer(device: context.device) {
            let count = Self.calibrationColumns * Self.calibrationRows
            encoder.setComputePipelineState(calibratePipeline)
            encoder.setTexture(source, index: 0)
            encoder.setTexture(depthTexture, index: 1)
            encoder.setTexture(camY, index: 2)
            encoder.setTexture(camC, index: 3)
            encoder.setBuffer(buffer, offset: 0, index: 1)
            encoder.setBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            let per = 64
            encoder.dispatchThreadgroups(
                MTLSize(width: (count + per - 1) / per, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: per, height: 1, depth: 1)
            )
            calibrationBuffer = buffer
            lock.lock()
            calibrationInFlight = true
            lock.unlock()
        }
        encoder.endEncoding()

        copy(output, to: context.targetColorTexture, in: context.commandBuffer)
        let keepAlive = retained
        context.commandBuffer.addCompletedHandler { [weak self] _ in
            // Keep the camera and depth textures alive until the GPU is done with them.
            _ = keepAlive
            if let buffer = calibrationBuffer {
                self?.finishCalibration(buffer)
            }
        }
        historyValid = true
        historyIndex = (historyIndex + 1) % 2

        var sources: [String] = []
        if hasLidar { sources.append("LiDAR depth (guided upsample)") }
        if hasMatte { sources.append("person matte") }
        let formats = "\(Self.formatName(source.pixelFormat)), depth \(Self.formatName(depthTexture.pixelFormat))"
        let color = sampleCount > 0 ? "color fit \(sampleCount) px err \(String(format: "%.3f", residual))" : "color fit pending"
        if sources.isEmpty {
            publish("per-pixel: no real-world depth in this frame (\(formats))")
        } else {
            publish("per-pixel on, \(sources.joined(separator: " + ")), edges \(quality.title.lowercased()), \(color) (\(formats))")
        }
        return output
    }

    // MARK: - Color calibration

    private func nextCalibrationBuffer(device: MTLDevice) -> MTLBuffer? {
        if calibrationBuffers.isEmpty {
            let length = Self.calibrationColumns * Self.calibrationRows * 2 * MemoryLayout<SIMD4<Float>>.stride
            guard let buffer = device.makeBuffer(length: length, options: .storageModeShared) else { return nil }
            calibrationBuffers = [buffer]
        }
        return calibrationBuffers[0]
    }

    /// Least squares per output channel from [R, G, B, 1, R^2, G^2, B^2] of the converted camera pixel to the
    /// RealityKit pixel, pulled toward "no change" so a thin sample can't produce a wild curve.
    private func finishCalibration(_ buffer: MTLBuffer) {
        let count = Self.calibrationColumns * Self.calibrationRows
        let pointer = buffer.contents().bindMemory(to: SIMD4<Float>.self, capacity: count * 2)
        let samples = UnsafeBufferPointer(start: pointer, count: count * 2)
        var ata = [Double](repeating: 0, count: 49)
        var atb = [Double](repeating: 0, count: 21)
        var used = 0
        for i in 0..<count {
            let c = samples[2 * i]
            let s = samples[2 * i + 1]
            guard c.w > 0.5 else { continue }
            let f: [Double] = [Double(c.x), Double(c.y), Double(c.z), 1, Double(c.x * c.x), Double(c.y * c.y), Double(c.z * c.z)]
            let target: [Double] = [Double(s.x), Double(s.y), Double(s.z)]
            for a in 0..<7 {
                for b in 0..<7 { ata[a * 7 + b] += f[a] * f[b] }
                for ch in 0..<3 { atb[ch * 7 + a] += f[a] * target[ch] }
            }
            used += 1
        }
        var fitted: [SIMD4<Float>]?
        var residual: Float = 0
        if used >= 400 {
            let ridge = 0.003 * Double(used)
            var matrix = ata
            for a in 0..<7 { matrix[a * 7 + a] += ridge }
            var rhs = atb
            for ch in 0..<3 { rhs[ch * 7 + ch] += ridge }
            if let weights = Self.solve(matrix: matrix, rhs: rhs) {
                var rows = [SIMD4<Float>](repeating: .zero, count: 6)
                var sane = true
                for ch in 0..<3 {
                    let w = (0..<7).map { Float(weights[ch * 7 + $0]) }
                    if w.contains(where: { !$0.isFinite || abs($0) > 8 }) { sane = false }
                    rows[ch] = SIMD4(w[0], w[1], w[2], w[3])
                    rows[3 + ch] = SIMD4(w[4], w[5], w[6], 0)
                }
                if sane {
                    fitted = rows
                    var error: Double = 0
                    for i in 0..<count {
                        let c = samples[2 * i]
                        let s = samples[2 * i + 1]
                        guard c.w > 0.5 else { continue }
                        let predicted = Self.predict(rows, c)
                        error += Double(abs(predicted.x - s.x) + abs(predicted.y - s.y) + abs(predicted.z - s.z)) / 3
                    }
                    residual = Float(error / Double(max(used, 1)))
                }
            }
        }
        lock.lock()
        if let fitted {
            // Blend with the last fit so the color doesn't pulse from frame to frame.
            let blend: Float = calibrationSamples > 0 ? 0.3 : 1
            calibration = zip(calibration, fitted).map { $0 + ($1 - $0) * blend }
            calibrationSamples = used
            calibrationResidual = residual
        }
        calibrationInFlight = false
        lock.unlock()
    }

    private static func predict(_ rows: [SIMD4<Float>], _ c: SIMD4<Float>) -> SIMD3<Float> {
        var out = SIMD3<Float>(0, 0, 0)
        for ch in 0..<3 {
            let a = rows[ch]
            let b = rows[3 + ch]
            out[ch] = a.x * c.x + a.y * c.y + a.z * c.z + a.w + b.x * c.x * c.x + b.y * c.y * c.y + b.z * c.z * c.z
        }
        return out
    }

    /// Gaussian elimination with partial pivoting on a 7x7 system with three right-hand sides.
    private static func solve(matrix: [Double], rhs: [Double]) -> [Double]? {
        var result = [Double](repeating: 0, count: 21)
        for ch in 0..<3 {
            var m = matrix
            var b = Array(rhs[(ch * 7)..<(ch * 7 + 7)])
            for col in 0..<7 {
                var pivot = col
                for row in col..<7 where abs(m[row * 7 + col]) > abs(m[pivot * 7 + col]) { pivot = row }
                guard abs(m[pivot * 7 + col]) > 1e-12 else { return nil }
                if pivot != col {
                    for k in 0..<7 { m.swapAt(col * 7 + k, pivot * 7 + k) }
                    b.swapAt(col, pivot)
                }
                for row in (col + 1)..<7 where col + 1 < 7 {
                    let factor = m[row * 7 + col] / m[col * 7 + col]
                    for k in col..<7 { m[row * 7 + k] -= factor * m[col * 7 + k] }
                    b[row] -= factor * b[col]
                }
            }
            for row in stride(from: 6, through: 0, by: -1) {
                var value = b[row]
                for k in (row + 1)..<7 where row + 1 < 7 { value -= m[row * 7 + k] * result[ch * 7 + k] }
                result[ch * 7 + row] = value / m[row * 7 + row]
            }
        }
        return result
    }

    // MARK: - Helpers

    private func publish(_ text: String) {
        lock.lock()
        let changed = text != lastStatus
        if changed { lastStatus = text }
        lock.unlock()
        guard changed else { return }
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

    /// Two rg16Float textures holding last frame's mask (r) and camera luma (g), swapped every frame.
    private func historyTextures(like source: MTLTexture, device: MTLDevice) -> (read: MTLTexture, write: MTLTexture)? {
        if history.count != 2 || history[0].width != source.width || history[0].height != source.height {
            history.removeAll()
            historyValid = false
            for _ in 0..<2 {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .rg16Float,
                    width: source.width,
                    height: source.height,
                    mipmapped: false
                )
                descriptor.usage = [.shaderRead, .shaderWrite]
                descriptor.storageMode = .private
                guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
                history.append(texture)
            }
        }
        return (history[historyIndex], history[1 - historyIndex])
    }

    /// Camera Y/Cb/Cr sampled at each LiDAR texel center: the guide for the bilateral upsample.
    private func guideTexture(width: Int, height: Int, device: MTLDevice) -> MTLTexture? {
        if let guideStorage, guideStorage.width == width, guideStorage.height == height { return guideStorage }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        guideStorage = device.makeTexture(descriptor: descriptor)
        return guideStorage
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

    private func buildPipelines(on device: MTLDevice) -> Pipelines? {
        lock.lock()
        if let pipelines, pipelineDevice?.registryID == device.registryID {
            lock.unlock()
            return pipelines
        }
        if buildFailed {
            lock.unlock()
            return nil
        }
        lock.unlock()
        do {
            let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
            func pipeline(_ name: String) throws -> MTLComputePipelineState {
                guard let function = library.makeFunction(name: name) else {
                    throw UserFacingError(message: "missing function \(name)")
                }
                return try device.makeComputePipelineState(function: function)
            }
            let built = Pipelines(
                depth: try pipeline("cvOccludeDepthFormat"),
                color: try pipeline("cvOccludeColorFormat"),
                calibrateDepth: try pipeline("cvCalibrateDepthFormat"),
                calibrateColor: try pipeline("cvCalibrateColorFormat"),
                guide: try pipeline("cvBuildGuide")
            )
            lock.lock()
            pipelineDevice = device
            pipelines = built
            lock.unlock()
            return built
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
        uint4 flags;     // x: has camera, y: has lidar, z: has matte, w: output is linear
        uint4 flags2;    // x: camera is video range, y: debug tint, z: filter radius, w: history valid
        float4 calA0;    // fitted camera -> RealityKit color model, rows for R, G, B: [r g b 1]
        float4 calA1;
        float4 calA2;
        float4 calB0;    // squared terms: [r^2 g^2 b^2 0]
        float4 calB1;
        float4 calB2;
    };

    constant float3 kTint = float3(1.0, 0.0, 0.8);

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

    // Camera color as (Y, Cb, Cr), used as the edge guide.
    inline float3 guideAt(texture2d<float, access::read> camY,
                          texture2d<float, access::read> camC,
                          float2 img) {
        float y = bilinearRead(camY, img).r;
        float2 c = bilinearRead(camC, img).rg;
        return float3(y, c.x, c.y);
    }

    // Camera pixel converted to RGB (BT.601), in the same light space as RealityKit's output before the fitted model.
    inline float3 cameraRGB(texture2d<float, access::read> camY,
                            texture2d<float, access::read> camC,
                            float2 img,
                            constant OccUniforms &u) {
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
        return rgb;
    }

    inline float3 applyModel(float3 c, constant OccUniforms &u) {
        float3 sq = c * c;
        float r = dot(u.calA0.xyz, c) + u.calA0.w + dot(u.calB0.xyz, sq);
        float g = dot(u.calA1.xyz, c) + u.calA1.w + dot(u.calB1.xyz, sq);
        float b = dot(u.calA2.xyz, c) + u.calA2.w + dot(u.calB2.xyz, sq);
        return saturate(float3(r, g, b));
    }

    // Joint bilateral upsample of the LiDAR occlusion. Each low-res depth texel votes "hidden or not" for this
    // full-res pixel, weighted by distance and by how similar its camera color is to this pixel's color.
    // Returns -1 when there is no valid LiDAR evidence.
    inline float lidarOcclusion(texture2d<float, access::read> depth,
                                texture2d<float, access::read> conf,
                                texture2d<float, access::read> guideLow,
                                float2 img, float3 g, float virt,
                                float margin, float feather, int radius) {
        float2 size = float2(depth.get_width(), depth.get_height());
        float2 p = img * size - 0.5;
        int2 c0 = int2(round(p));
        int2 hi = int2(size) - 1;
        float sigmaS = radius > 1 ? 1.3 : 0.9;
        float sum = 0.0;
        float wsum = 0.0;
        for (int dy = -radius; dy <= radius; dy++) {
            for (int dx = -radius; dx <= radius; dx++) {
                int2 tc = c0 + int2(dx, dy);
                if (tc.x < 0 || tc.y < 0 || tc.x > hi.x || tc.y > hi.y) continue;
                float d = depth.read(uint2(tc)).r;
                float q = conf.read(uint2(tc)).r;
                if (!(isfinite(d) && d > 0.05 && q > 0.002)) continue;
                float2 ds = float2(tc) - p;
                float ws = exp(-dot(ds, ds) / (2.0 * sigmaS * sigmaS));
                float3 gt = guideLow.read(uint2(tc)).rgb;
                float3 dg = (g - gt) * float3(1.0, 1.5, 1.5);
                float wr = exp(-dot(dg, dg) / (2.0 * 0.06 * 0.06));
                float w = ws * wr + 1.0e-4 * ws;
                float hidden = smoothstep(margin, margin + feather, virt - d);
                sum += hidden * w;
                wsum += w;
            }
        }
        if (wsum <= 0.0) return -1.0;
        // Pull the blend toward 0 or 1 so the edge reads as a crisp, anti-aliased line rather than a ramp.
        return smoothstep(0.2, 0.8, sum / wsum);
    }

    inline float4 composePixel(uint2 gid,
                               float4 src,
                               float vdepth,
                               constant OccUniforms &u,
                               texture2d<float, access::read> camY,
                               texture2d<float, access::read> camC,
                               texture2d<float, access::read> lidar,
                               texture2d<float, access::read> conf,
                               texture2d<float, access::read> matteAlpha,
                               texture2d<float, access::read> matteDepth,
                               texture2d<float, access::read> histPrev,
                               texture2d<float, access::read> guideLow,
                               uint2 size,
                               thread float2 &histOut) {
        histOut = float2(0.0, 0.0);
        // RealityKit uses an infinite reverse-Z projection: 0 is nothing drawn, 1 is the near plane.
        if (!(vdepth > 1.0e-6)) return src;
        float virt = u.params.x / vdepth;
        if (!(virt > 0.02) || virt > 40.0) return src;

        float2 uv = (float2(gid) + 0.5) / float2(size);
        float2 img = float2(dot(u.rowX.xyz, float3(uv, 1.0)), dot(u.rowY.xyz, float3(uv, 1.0)));
        if (img.x < 0.0 || img.y < 0.0 || img.x > 1.0 || img.y > 1.0) return src;

        float3 g = guideAt(camY, camC, img);
        float margin = u.params.y + u.params.z * virt;
        float feather = u.params.w + 0.03 * virt;

        float occL = -1.0;
        if (u.flags.y != 0u) {
            occL = lidarOcclusion(lidar, conf, guideLow, img, g, virt, margin, feather, int(u.flags2.z));
        }

        float occM = 0.0;
        float alpha = 0.0;
        float nearAlpha = 0.0;
        if (u.flags.z != 0u) {
            alpha = bilinearRead(matteAlpha, img).r;
            float2 dsz = float2(matteDepth.get_width(), matteDepth.get_height());
            int2 dp = clamp(int2(img * dsz), int2(0), int2(dsz) - 1);
            float dm = matteDepth.read(uint2(dp)).r;
            if (isfinite(dm) && dm > 0.05) {
                occM = alpha * smoothstep(margin, margin + feather, virt - dm);
            }
            // Is a person (a hand) close to this pixel? Look a few matte texels around it.
            float2 asz = float2(matteAlpha.get_width(), matteAlpha.get_height());
            int2 ap = int2(img * asz);
            int2 ahi = int2(asz) - 1;
            nearAlpha = alpha;
            const int2 taps[8] = { int2(6, 0), int2(-6, 0), int2(0, 6), int2(0, -6), int2(4, 4), int2(-4, 4), int2(4, -4), int2(-4, -4) };
            for (int k = 0; k < 8; k++) {
                nearAlpha = max(nearAlpha, matteAlpha.read(uint2(clamp(ap + taps[k], int2(0), ahi))).r);
            }
        }
        float engaged = smoothstep(0.1, 0.5, nearAlpha);

        // Near a matted hand the matte owns the edge, so the blocky LiDAR halo just outside it is mostly dropped.
        float occ = 0.0;
        if (occL >= 0.0) occ = occL * (1.0 - 0.6 * engaged * (1.0 - alpha));
        occ = max(occ, occM);

        // Motion-aware temporal blend: steady pixels average over frames, pixels whose camera luma changed jump.
        float4 prev = histPrev.read(gid);
        float blend = 1.0;
        if (u.flags2.w != 0u && prev.g > 0.0) {
            blend = mix(0.4, 1.0, smoothstep(0.03, 0.10, abs(g.x - prev.g)));
        }
        float occS = mix(prev.r, occ, blend);
        histOut = float2(occS, max(g.x, 0.001));
        if (occS <= 0.002) return src;

        float3 camera = applyModel(cameraRGB(camY, camC, img, u), u);
        float3 outRGB = mix(src.rgb, camera, occS);
        if (u.flags2.y != 0u) {
            outRGB = mix(outRGB, u.flags.w != 0u ? pow(kTint, float3(2.2)) : kTint, 0.35 * occS);
        }
        return float4(outRGB, src.a);
    }

    kernel void cvBuildGuide(texture2d<float, access::read> camY [[texture(2)]],
                             texture2d<float, access::read> camC [[texture(3)]],
                             texture2d<float, access::write> guideOut [[texture(11)]],
                             uint2 gid [[thread_position_in_grid]]) {
        uint2 size = uint2(guideOut.get_width(), guideOut.get_height());
        if (gid.x >= size.x || gid.y >= size.y) return;
        float2 img = (float2(gid) + 0.5) / float2(size);
        guideOut.write(float4(guideAt(camY, camC, img), 1.0), gid);
    }

    kernel void cvOccludeDepthFormat(texture2d<float, access::read> source [[texture(0)]],
                                     depth2d<float, access::read> vdepth [[texture(1)]],
                                     texture2d<float, access::read> camY [[texture(2)]],
                                     texture2d<float, access::read> camC [[texture(3)]],
                                     texture2d<float, access::read> lidar [[texture(4)]],
                                     texture2d<float, access::read> conf [[texture(5)]],
                                     texture2d<float, access::read> matteAlpha [[texture(6)]],
                                     texture2d<float, access::read> matteDepth [[texture(7)]],
                                     texture2d<float, access::write> output [[texture(8)]],
                                     texture2d<float, access::read> histPrev [[texture(9)]],
                                     texture2d<float, access::write> histCur [[texture(10)]],
                                     texture2d<float, access::read> guideLow [[texture(11)]],
                                     constant OccUniforms &u [[buffer(0)]],
                                     uint2 gid [[thread_position_in_grid]]) {
        uint2 size = uint2(source.get_width(), source.get_height());
        if (gid.x >= size.x || gid.y >= size.y) return;
        float2 hist;
        float4 result = composePixel(gid, source.read(gid), vdepth.read(gid), u, camY, camC, lidar, conf, matteAlpha, matteDepth, histPrev, guideLow, size, hist);
        output.write(result, gid);
        histCur.write(float4(hist, 0.0, 0.0), gid);
    }

    kernel void cvOccludeColorFormat(texture2d<float, access::read> source [[texture(0)]],
                                     texture2d<float, access::read> vdepth [[texture(1)]],
                                     texture2d<float, access::read> camY [[texture(2)]],
                                     texture2d<float, access::read> camC [[texture(3)]],
                                     texture2d<float, access::read> lidar [[texture(4)]],
                                     texture2d<float, access::read> conf [[texture(5)]],
                                     texture2d<float, access::read> matteAlpha [[texture(6)]],
                                     texture2d<float, access::read> matteDepth [[texture(7)]],
                                     texture2d<float, access::write> output [[texture(8)]],
                                     texture2d<float, access::read> histPrev [[texture(9)]],
                                     texture2d<float, access::write> histCur [[texture(10)]],
                                     texture2d<float, access::read> guideLow [[texture(11)]],
                                     constant OccUniforms &u [[buffer(0)]],
                                     uint2 gid [[thread_position_in_grid]]) {
        uint2 size = uint2(source.get_width(), source.get_height());
        if (gid.x >= size.x || gid.y >= size.y) return;
        float2 hist;
        float4 result = composePixel(gid, source.read(gid), vdepth.read(gid).r, u, camY, camC, lidar, conf, matteAlpha, matteDepth, histPrev, guideLow, size, hist);
        output.write(result, gid);
        histCur.write(float4(hist, 0.0, 0.0), gid);
    }

    // Color calibration: pairs of (converted camera pixel, RealityKit pixel) wherever nothing virtual is drawn.
    inline void calibrateSample(uint tid,
                                float depthMax,
                                texture2d<float, access::read> source,
                                texture2d<float, access::read> camY,
                                texture2d<float, access::read> camC,
                                constant OccUniforms &u,
                                device float4 *out,
                                uint2 gid,
                                uint2 size) {
        float2 uv = (float2(gid) + 0.5) / float2(size);
        float2 img = float2(dot(u.rowX.xyz, float3(uv, 1.0)), dot(u.rowY.xyz, float3(uv, 1.0)));
        bool valid = !(depthMax > 1.0e-6) && img.x > 0.01 && img.y > 0.01 && img.x < 0.99 && img.y < 0.99;
        float3 c = valid ? cameraRGB(camY, camC, img, u) : float3(0.0);
        float3 s = valid ? source.read(gid).rgb : float3(0.0);
        out[2 * tid] = float4(c, valid ? 1.0 : 0.0);
        out[2 * tid + 1] = float4(s, 1.0);
    }

    constant uint kCalCols = 48;
    constant uint kCalRows = 96;

    kernel void cvCalibrateDepthFormat(texture2d<float, access::read> source [[texture(0)]],
                                       depth2d<float, access::read> vdepth [[texture(1)]],
                                       texture2d<float, access::read> camY [[texture(2)]],
                                       texture2d<float, access::read> camC [[texture(3)]],
                                       constant OccUniforms &u [[buffer(0)]],
                                       device float4 *out [[buffer(1)]],
                                       uint tid [[thread_position_in_grid]]) {
        if (tid >= kCalCols * kCalRows) return;
        uint2 size = uint2(source.get_width(), source.get_height());
        float2 cell = float2(float(tid % kCalCols) + 0.5, float(tid / kCalCols) + 0.5) / float2(kCalCols, kCalRows);
        uint2 gid = min(uint2(cell * float2(size)), size - 1);
        int2 hi = int2(size) - 1;
        float m = vdepth.read(gid);
        const int2 taps[4] = { int2(5, 0), int2(-5, 0), int2(0, 5), int2(0, -5) };
        for (int k = 0; k < 4; k++) {
            m = max(m, vdepth.read(uint2(clamp(int2(gid) + taps[k], int2(0), hi))));
        }
        calibrateSample(tid, m, source, camY, camC, u, out, gid, size);
    }

    kernel void cvCalibrateColorFormat(texture2d<float, access::read> source [[texture(0)]],
                                       texture2d<float, access::read> vdepth [[texture(1)]],
                                       texture2d<float, access::read> camY [[texture(2)]],
                                       texture2d<float, access::read> camC [[texture(3)]],
                                       constant OccUniforms &u [[buffer(0)]],
                                       device float4 *out [[buffer(1)]],
                                       uint tid [[thread_position_in_grid]]) {
        if (tid >= kCalCols * kCalRows) return;
        uint2 size = uint2(source.get_width(), source.get_height());
        float2 cell = float2(float(tid % kCalCols) + 0.5, float(tid / kCalCols) + 0.5) / float2(kCalCols, kCalRows);
        uint2 gid = min(uint2(cell * float2(size)), size - 1);
        int2 hi = int2(size) - 1;
        float m = vdepth.read(gid).r;
        const int2 taps[4] = { int2(5, 0), int2(-5, 0), int2(0, 5), int2(0, -5) };
        for (int k = 0; k < 4; k++) {
            m = max(m, vdepth.read(uint2(clamp(int2(gid) + taps[k], int2(0), hi))).r);
        }
        calibrateSample(tid, m, source, camY, camC, u, out, gid, size);
    }
    """
}
