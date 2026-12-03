import ARKit
import RealityKit
import simd
import UIKit

/// Owns the AR view, placement, gestures, and the bridge into the video recorder.
final class SceneController: NSObject, ARSessionDelegate, ARCoachingOverlayViewDelegate {
    weak var model: AppModel?
    private(set) var isRecording = false

    private var arView: ARView?
    private var coaching: ARCoachingOverlayView?
    private var coachingActive = false
    private var reticleAnchor: AnchorEntity?
    private var reticle: Entity?
    private var reticleVisible = false
    private var loggedFirstHit = false
    private var instances: [UUID: Entity] = [:]
    private var anchors: [UUID: AnchorEntity] = [:]
    private var playbacks: [UUID: [AnimationPlaybackController]] = [:]
    /// Placed animated characters (the Fox), by instance.
    private var characters: [UUID: CharacterRig] = [:]
    private var lastCharacterStep: TimeInterval = 0
    private var frameCount = 0
    private var pausedForScan = false
    private let recorder = FrameRecorder()
    private var keyLight: DirectionalLight?
    private let compositor = OcclusionCompositor()
    private var probes: [UUID: AREnvironmentProbeAnchor] = [:]
    private var lastPlacedWorld: SIMD3<Float>?
    /// Horizontal direction the light travels, fixed when the first object is placed after a session starts.
    private var lightTravel: SIMD3<Float>?
    /// Height of the light above the horizon, in radians. Set from the calibration or the Light height slider.
    private var lightElevation: Float { Float(lightElevationDegrees) * .pi / 180 }
    /// Set once the user points at the real light. World-space heading of the light's position, degrees
    /// clockwise from the session's starting forward direction (for the diagnostics).
    private var calibratedAzimuth: Double?
    private var calibratedElevation: Double?
    /// How far an object's base is pressed into the surface it sits on, in meters.
    private static let seatSink: Float = 0.0015
    private var catcherCount = 0

    /// Per placed object: what the settle check needs to know.
    private struct SeatInfo {
        var placedAt: TimeInterval
        var upright: Bool
        var lastGesture: TimeInterval
        var settlingUntil: TimeInterval = 0
        var totalSettled: Float = 0
    }
    private var seatInfo: [UUID: SeatInfo] = [:]
    private var meshUpdatedAt: TimeInterval = 0
    private var lastSettleCheck: TimeInterval = 0
    private var lastFrameTime: TimeInterval = 0

    private enum Keys {
        static let occlusion = "cv.occlusionMode"
        static let shadowStrength = "cv.shadowStrength"
        static let lightAzimuth = "cv.lightAzimuth"
        static let occlusionDebug = "cv.occlusionDebug"
        static let edgeQuality = "cv.edgeQuality"
        static let aimReadout = "cv.aimReadout"
        static let lightElevation = "cv.lightElevationDegrees"
        static let statusLine = "cv.statusLine"
    }

    /// A small always-on status line (occlusion, gap under the object, tracking) so a clip explains itself.
    var statusLine: Bool {
        get { UserDefaults.standard.object(forKey: Keys.statusLine) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: Keys.statusLine)
            if !newValue { model?.statusHUD = nil }
        }
    }

    /// Degrees above the horizon (20 to 80). A high light makes short shadows, a low one long shadows.
    var lightElevationDegrees: Double {
        get { UserDefaults.standard.object(forKey: Keys.lightElevation) as? Double ?? 55 }
        set {
            UserDefaults.standard.set(min(max(newValue, 20), 80), forKey: Keys.lightElevation)
            applyKeyLight()
        }
    }

    /// Plain-words summary of where the shadow light comes from, for the info sheet.
    var lightDescription: String {
        if let az = calibratedAzimuth, let el = calibratedElevation {
            return String(format: "Set from the real light: %.0f° around, %.0f° high.", az, el)
        }
        return "Not set. Shadows use a default direction."
    }

    /// Reads the camera's aim as the direction toward the main real light, and points the shadow light
    /// away from it. The direction is world-space (it stays put as you move) and lasts for this AR session.
    /// Elevation comes from how far above the horizon the camera points: a high light gives short shadows.
    @MainActor
    func calibrateLight() {
        guard let arView else { return }
        let center = CGPoint(x: arView.bounds.midX, y: arView.bounds.midY)
        var toward: SIMD3<Float>?
        if let ray = arView.ray(through: center) {
            toward = ray.direction
        } else if let t = arView.session.currentFrame?.camera.transform {
            toward = SIMD3(-t.columns.2.x, -t.columns.2.y, -t.columns.2.z)
        }
        guard let toward, simd_length(toward) > 0.1 else {
            model?.showNotice("The camera isn't ready yet. Try again in a moment.")
            return
        }
        let direction = simd_normalize(toward)
        let rawElevation = Double(asin(min(max(direction.y, -1), 1))) * 180 / .pi
        let elevation = min(max(rawElevation, 35), 80)
        // The light shines from its position toward the scene, so shadows fall away from it.
        var travel = SIMD3<Float>(-direction.x, 0, -direction.z)
        if simd_length(travel) < 0.1 {
            // Straight overhead: no horizontal direction to read, keep the current heading.
            travel = lightTravel ?? SIMD3(1, 0, 0)
        }
        lightTravel = simd_normalize(travel)
        calibratedAzimuth = Double(atan2(direction.x, -direction.z)) * 180 / .pi
        calibratedElevation = elevation
        UserDefaults.standard.set(0.0, forKey: Keys.lightAzimuth)
        UserDefaults.standard.set(elevation, forKey: Keys.lightElevation)
        model?.lightIsSet = true
        model?.lightAiming = false
        applyKeyLight()
        Haptics.place()
        var message = String(format: "Light set: %.0f° high. Shadows now fall away from it.", elevation)
        if rawElevation < 35 {
            message = "Light set, but it is very low, so its shadows are limited to 35° high. Aim higher at the lamp itself if they look too short."
        } else if rawElevation > 80 {
            message = "Light set almost straight overhead (limited to 80° high), so shadows will be short and close."
        }
        model?.showNotice(message)
    }

    /// A small line of text on screen showing what the center reticle is aimed at (default on in this build).
    var aimReadout: Bool {
        get { UserDefaults.standard.object(forKey: Keys.aimReadout) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: Keys.aimReadout)
            if !newValue { model?.aimDebug = nil }
        }
    }

    /// One real surface the reticle points at. The reticle and the placement both use exactly this value.
    struct Surface {
        var position: SIMD3<Float>
        var normal: SIMD3<Float>
        /// "LiDAR mesh", "LiDAR mesh + plane normal", "plane geometry" or "estimated plane".
        var source: String
        var distance: Float
        var planeAnchor: ARPlaneAnchor?
        var meshY: Float?
        var planeHitY: Float?
        var isPlaneOnly: Bool

        /// y is the surface normal, so the reticle and the object's base lie flat on the surface.
        var transform: simd_float4x4 {
            let y = normal
            let helper: SIMD3<Float> = abs(y.y) > 0.9 ? SIMD3(0, 0, 1) : SIMD3(0, 1, 0)
            let x = simd_normalize(simd_cross(helper, y))
            let z = simd_cross(x, y)
            return simd_float4x4(columns: (SIMD4(x, 0), SIMD4(y, 0), SIMD4(z, 0), SIMD4(position, 1)))
        }
    }
    private var currentSurface: Surface?
    private var currentSurfaceTime: TimeInterval = 0

    /// High filters the LiDAR depth over a 5x5 neighborhood; Standard over 3x3 (lighter on the GPU).
    var edgeQuality: OcclusionCompositor.EdgeQuality {
        get {
            OcclusionCompositor.EdgeQuality(rawValue: UserDefaults.standard.string(forKey: Keys.edgeQuality) ?? "") ?? .high
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: Keys.edgeQuality)
            compositor.edgeQuality = newValue
        }
    }

    var occlusionMode: OcclusionCompositor.Mode {
        get {
            OcclusionCompositor.Mode(rawValue: UserDefaults.standard.string(forKey: Keys.occlusion) ?? "") ?? .custom
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: Keys.occlusion)
            applySceneUnderstanding()
        }
    }

    /// 0 (faint) to 1 (dark). Drives the proxy light's intensity, which sets how dark its shadow reads.
    var shadowStrength: Double {
        get {
            UserDefaults.standard.object(forKey: Keys.shadowStrength) as? Double ?? 0.5
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Keys.shadowStrength)
            applyKeyLight()
        }
    }

    /// Degrees to swing the shadow direction around the object, relative to the default (light from the upper left).
    var lightAzimuth: Double {
        get {
            UserDefaults.standard.object(forKey: Keys.lightAzimuth) as? Double ?? 0
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Keys.lightAzimuth)
            applyKeyLight()
        }
    }

    var occlusionDebug: Bool {
        get { UserDefaults.standard.bool(forKey: Keys.occlusionDebug) }
        set {
            UserDefaults.standard.set(newValue, forKey: Keys.occlusionDebug)
            compositor.debugTintEnabled = newValue
        }
    }

    func attach(_ view: ARView) {
        if arView === view { return }
        arView = view
        PlacedObjectComponent.registerIfNeeded()
        view.automaticallyConfigureSession = false
        // Leave the image-based light at its neutral exposure. A +1 exponent doubled the room light,
        // which made objects glow in dark rooms.
        view.environment.lighting.intensityExponent = 0
        view.renderOptions.remove(.disableGroundingShadows)
        view.renderOptions.remove(.disableAREnvironmentLighting)
        compositor.debugTintEnabled = occlusionDebug
        compositor.mode = occlusionMode
        compositor.edgeQuality = edgeQuality
        DispatchQueue.global(qos: .userInitiated).async { [compositor = self.compositor] in compositor.prewarm() }
        Diagnostics.crumb("scene: attach begin")
        applySceneUnderstanding()

        let coaching = ARCoachingOverlayView()
        coaching.session = view.session
        coaching.goal = .anyPlane
        coaching.activatesAutomatically = true
        coaching.delegate = self
        coaching.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(coaching)
        NSLayoutConstraint.activate([
            coaching.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            coaching.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            coaching.topAnchor.constraint(equalTo: view.topAnchor),
            coaching.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        self.coaching = coaching

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        view.addGestureRecognizer(tap)

        installReticle(in: view)
        installKeyLight(in: view)
        // Always installed: it copies the frame to the screen, applies per-pixel occlusion, and
        // hands the finished frame to the recorder while a clip is running.
        view.renderCallbacks.postProcess = { [weak self] context in
            guard let self else { return }
            let finished = self.compositor.process(context)
            self.recorder.consume(context, frame: finished)
        }
        Diagnostics.crumb("scene: reticle installed")
        view.session.delegate = self
        view.session.delegateQueue = .main
        recorder.onRuntimeFailure = { [weak self] message in
            Task { @MainActor in
                await self?.model?.handleRecordingFailure(message)
            }
        }
        do {
            try recorder.prepareIfNeeded()
        } catch {
            // The record button reports this if preparation is still failing later.
        }
        restartSession(resettingAnchors: true)
        Diagnostics.crumb("scene: attach done")
    }

    func pauseForScan() {
        pausedForScan = true
        arView?.session.pause()
    }

    func resumeAfterScan(clearScene: Bool) {
        guard pausedForScan else { return }
        pausedForScan = false
        if clearScene {
            clearPlaced()
            restartSession(resettingAnchors: true)
        } else if let arView {
            let configuration = model?.capabilities.makeConfiguration() ?? DeviceCapabilities.current.makeConfiguration()
            arView.session.run(configuration)
        }
    }

    func clearPlaced() {
        for id in Array(instances.keys) {
            removeInstance(id)
        }
        if let model {
            model.placed.removeAll()
            model.selectedInstanceID = nil
        }
        refreshSelectionRings()
    }

    func resetTracking() {
        clearPlaced()
        restartSession(resettingAnchors: true)
    }

    func deleteSelected() {
        guard let model, let id = model.selectedInstanceID else { return }
        removeInstance(id)
        model.placed.removeAll { $0.id == id }
        model.selectedInstanceID = nil
        refreshSelectionRings()
        Haptics.tick()
    }

    func toggleAnimation() {
        guard let model, let id = model.selectedInstanceID, let controllers = playbacks[id], !controllers.isEmpty else { return }
        guard let index = model.placed.firstIndex(where: { $0.id == id }) else { return }
        if model.placed[index].isPlaying {
            // A paused character can't keep sliding along: stop its walk first.
            if let rig = characters[id] {
                rig.stop("paused")
                (playbacks[id] ?? controllers).forEach { $0.pause() }
                model.placed[index].isPlaying = false
                return
            }
            controllers.forEach { $0.pause() }
            model.placed[index].isPlaying = false
        } else {
            controllers.forEach { $0.resume() }
            model.placed[index].isPlaying = true
        }
    }

    func duplicateSelected() {
        guard let model, let id = model.selectedInstanceID, let wrapper = instances[id] else { return }
        guard let info = wrapper.components[PlacedObjectComponent.self] else { return }
        let world = wrapper.position(relativeTo: nil)
        Task { @MainActor in
            await self.place(assetID: info.assetID, surface: self.surfaceBelow(world + SIMD3<Float>(0.14, 0, 0.05)))
        }
    }

    func startRecording(includeAudio: Bool) throws {
        Diagnostics.crumb("record: start audio=\(includeAudio)")
        try recorder.begin(includeAudio: includeAudio)
        if let warning = recorder.microphoneWarning {
            model?.showNotice(warning)
        }
        isRecording = true
        coaching?.setActive(false, animated: true)
        refreshSelectionRings()
    }

    @MainActor
    func stopRecording() async throws -> URL {
        isRecording = false
        refreshSelectionRings()
        return try await recorder.finish()
    }

    func session(_ session: ARSession, cameraDidChangeTrackingState camera: ARCamera) {
        Diagnostics.crumb("ar: tracking \(camera.trackingState)")
        switch camera.trackingState {
        case .normal:
            model?.trackingReady = true
            model?.trackingMessage = nil
        case .notAvailable:
            model?.trackingReady = false
            model?.trackingMessage = "AR isn't available right now."
        case .limited(let reason):
            model?.trackingReady = true
            model?.trackingMessage = Self.trackingMessage(reason)
        }
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        frameCount += 1
        if let arView {
            let orientation = arView.window?.windowScene?.interfaceOrientation ?? .portrait
            compositor.ingest(frame: frame, orientation: orientation, viewport: arView.bounds.size)
        }
        if frameCount % 90 == 0 { reportReflections() }
        stepCharacters(now: frame.timestamp)
        lastFrameTime = frame.timestamp
        if frameCount % 15 == 0 { housekeeping(frame) }
        guard frameCount % 3 == 0 else { return }
        updateKeyLight(from: frame)
        guard shouldShowReticle, let arView else {
            hideReticle()
            if model?.aimDebug != nil { model?.aimDebug = nil }
            return
        }
        if !reticleVisible && !loggedFirstHit { Diagnostics.crumb("reticle: armed, raycasting") }
        let point = CGPoint(x: arView.bounds.midX, y: arView.bounds.midY)
        let surface = resolveSurface(at: point)
        currentSurface = surface
        currentSurfaceTime = frame.timestamp
        applyReticle(surface: surface)
    }

    func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
        trackProbes(anchors)
        if anchors.contains(where: { $0 is ARMeshAnchor }) { meshUpdatedAt = lastFrameTime }
    }

    func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
        trackProbes(anchors)
        if anchors.contains(where: { $0 is ARMeshAnchor }) { meshUpdatedAt = lastFrameTime }
    }

    func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        for anchor in anchors where anchor is AREnvironmentProbeAnchor {
            probes[anchor.identifier] = nil
        }
    }

    private func trackProbes(_ anchors: [ARAnchor]) {
        for anchor in anchors {
            if let probe = anchor as? AREnvironmentProbeAnchor {
                probes[probe.identifier] = probe
            }
        }
    }

    /// Reports whether ARKit has built room reflections and whether one surrounds the last object.
    private func reportReflections() {
        let withTexture = probes.values.filter { $0.environmentTexture != nil }
        var text = "\(probes.count) probes, \(withTexture.count) with a room cube map"
        if let object = lastPlacedWorld, !probes.isEmpty {
            var inside = false
            var nearest = Float.greatestFiniteMagnitude
            for probe in probes.values {
                let local = simd_mul(simd_inverse(probe.transform), SIMD4<Float>(object, 1))
                let half = probe.extent * 0.5
                if abs(local.x) <= half.x, abs(local.y) <= half.y, abs(local.z) <= half.z {
                    inside = true
                }
                let center = SIMD3<Float>(probe.transform.columns.3.x, probe.transform.columns.3.y, probe.transform.columns.3.z)
                nearest = min(nearest, simd_distance(center, object))
            }
            text += "; object \(inside ? "inside" : "outside") a probe, nearest \(String(format: "%.1f", nearest)) m"
        } else if lastPlacedWorld != nil {
            text += "; no probe near the object yet (move the phone around the room)"
        }
        Diagnostics.setStatus("Reflections", text)
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        Diagnostics.crumb("ar: session failed \(error.localizedDescription)")
        Task { @MainActor in
            self.model?.showNotice("AR stopped. \(error.localizedDescription)")
        }
    }

    func sessionWasInterrupted(_ session: ARSession) {
        Task { @MainActor in
            if self.model?.isRecording == true {
                await self.model?.stopRecording()
            }
            self.model?.showNotice("The camera was interrupted.")
        }
    }

    func sessionInterruptionEnded(_ session: ARSession) {
        Task { @MainActor in
            // Resume without resetting tracking. A reset moves the world's origin while placed objects keep
            // their old coordinates, which shifts every object off the real surface it was sitting on.
            Diagnostics.crumb("ar: interruption ended, resuming without a tracking reset")
            self.restartSession(resettingAnchors: false, resetTracking: false)
        }
    }

    func coachingOverlayViewWillActivate(_ coachingOverlayView: ARCoachingOverlayView) {
        coachingActive = true
        hideReticle()
    }

    func coachingOverlayViewDidDeactivate(_ coachingOverlayView: ARCoachingOverlayView) {
        coachingActive = false
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended, let arView, model?.isBusy != true, model?.lightAiming != true else { return }
        let point = gesture.location(in: arView)
        Diagnostics.crumb("scene: tap")
        if let hit = arView.entity(at: point), let wrapper = hit.placedWrapper(),
           let info = wrapper.components[PlacedObjectComponent.self] {
            select(info.instanceID)
            return
        }
        // With a character selected, a tap on the floor is a "walk here", not a placement.
        if let id = model?.selectedInstanceID, characters[id] != nil {
            walkCharacter(id, toScreenPoint: point)
            return
        }
        guard let assetID = model?.armedAssetID else {
            select(nil)
            return
        }
        // Place at exactly what the reticle shows (the screen center), wherever on the screen the tap lands.
        Task { @MainActor in
            await self.placeAtReticle(assetID: assetID)
        }
    }

    @objc private func entityGesture(_ gesture: UIGestureRecognizer) {
        guard let entityGesture = gesture as? EntityGestureRecognizer,
              let entity = entityGesture.entity?.placedWrapper(),
              let info = entity.components[PlacedObjectComponent.self] else { return }
        let now = arView?.session.currentFrame?.timestamp ?? lastFrameTime
        seatInfo[info.instanceID]?.lastGesture = now
        if gesture.state == .began {
            select(info.instanceID)
            characters[info.instanceID]?.stop()
        }
        if gesture.state == .ended || gesture.state == .cancelled {
            // After a drag or resize, watch the seat again for a few seconds.
            seatInfo[info.instanceID]?.placedAt = now
            let scale = entity.scale
            entity.scale = SIMD3(
                min(max(scale.x, 0.05), 8),
                min(max(scale.y, 0.05), 8),
                min(max(scale.z, 0.05), 8)
            )
        }
    }

    @MainActor
    private func placeAtReticle(assetID: UUID) async {
        guard let arView else { return }
        let center = CGPoint(x: arView.bounds.midX, y: arView.bounds.midY)
        // Reuse the reticle's own hit when it is fresh; otherwise ask again with the same resolver.
        let fresh = (arView.session.currentFrame?.timestamp ?? 0) - currentSurfaceTime < 0.35
        guard let surface = (reticleVisible && fresh ? currentSurface : nil) ?? resolveSurface(at: center) else {
            model?.showNotice("Point at a floor, table, or wall until the circle appears, then tap.")
            return
        }
        await place(assetID: assetID, surface: surface)
    }

    @MainActor
    private func place(assetID: UUID, surface: Surface) async {
        guard let model, let root = model.library.root, let item = model.library.items.first(where: { $0.id == assetID }) else { return }
        guard model.isBusy == false else { return }
        if let problem = model.library.sampleProblem(for: item) {
            model.showNotice("\(problem) Open the info button and tap Restore sample objects to copy it again.")
            Diagnostics.setStatus("Library", model.library.traySummary)
            return
        }
        if CharacterProfile.match(item) != nil, surface.normal.y < 0.75 {
            model.showNotice("\(item.name) needs a floor or a table. Aim the circle at a flat surface.")
            return
        }
        Diagnostics.crumb("place: begin \(item.name)")
        model.isBusy = true
        model.busyText = "Placing \(item.name)…"
        defer { model.isBusy = false }
        do {
            let visual = try await ModelLoader.loadVisual(for: item, libraryRoot: root)
            Diagnostics.crumb("place: visual loaded")
            let placed = try install(visual: visual, item: item, surface: surface)
            Diagnostics.crumb("place: installed")
            model.placed.append(placed)
            select(placed.id)
            Haptics.place()
        } catch {
            model.showNotice((error as? LocalizedError)?.errorDescription ?? "That object couldn't be placed.")
        }
    }

    private func install(visual: Entity, item: AssetItem, surface: Surface) throws -> PlacedInstance {
        guard let arView else {
            throw UserFacingError(message: "The camera isn't ready yet.")
        }
        let holder = Entity()
        holder.name = "holder"
        holder.addChild(visual)
        let apiBounds = visual.visualBounds(relativeTo: holder)
        // Cross-check RealityKit's bounds with the mesh corners carried through the entity transforms. If the two
        // disagree by more than 1 cm, the corner version is used, so the base can't end up floating on a bad value.
        var bounds = apiBounds
        var boundsNote = "RealityKit bounds"
        let profile = CharacterProfile.match(item)
        if let profile {
            // A skinned mesh reports its bind pose (here 7 cm below the feet), not the animated pose. The Fox's
            // animated feet are at its origin in every frame (checked offline), so the origin is the base.
            let size = profile.footprint
            bounds = BoundingBox(min: SIMD3(-size.x / 2, 0, -size.z / 2), max: SIMD3(size.x / 2, size.y, size.z / 2))
            boundsNote = String(format: "character feet at origin (skinned bounds min.y %.3f ignored)", apiBounds.min.y)
        } else if let corner = Self.meshBounds(of: visual, in: holder) {
            let delta = max(abs(corner.min.y - apiBounds.min.y), abs(corner.max.y - apiBounds.max.y))
            if delta > 0.01 {
                bounds = BoundingBox(min: corner.min, max: corner.max)
                boundsNote = String(format: "mesh corners (RealityKit bounds were off by %.0f mm)", delta * 1000)
            } else {
                boundsNote = "RealityKit bounds (match mesh corners)"
            }
        }
        let extents = SIMD3<Float>(
            max(bounds.extents.x, 0.02),
            max(bounds.extents.y, 0.02),
            max(bounds.extents.z, 0.02)
        )
        // Sink the base 1.5 mm into the snapped surface. Rounding in the plane/mesh height would otherwise
        // leave a hairline gap under the object, which also shows up as a gap before the shadow starts.
        holder.position = SIMD3(-bounds.center.x, -bounds.min.y - Self.seatSink, -bounds.center.z)

        let wrapper = ModelEntity()
        wrapper.name = item.name
        wrapper.addChild(holder)
        let collisionCenter = holder.position + bounds.center
        let shape = ShapeResource.generateBox(size: extents).offsetBy(translation: collisionCenter)
        wrapper.components.set(CollisionComponent(shapes: [shape]))

        var ringMaterial = UnlitMaterial(color: UIColor(red: 0.89, green: 0.60, blue: 0.29, alpha: 1))
        ringMaterial.blending = .transparent(opacity: .init(floatLiteral: 0.55))
        let ring = ModelEntity(
            mesh: MeshResource.generateCylinder(height: 0.002, radius: max(extents.x, extents.z) * 0.6),
            materials: [ringMaterial]
        )
        ring.name = "selectionRing"
        ring.position.y = 0.003
        ring.isEnabled = false
        ring.components.set(DynamicLightShadowComponent(castsShadow: false))
        wrapper.addChild(ring)

        let instanceID = UUID()
        var hasAnimation = false
        if let profile, let rig = CharacterRig(visual: visual, wrapper: wrapper, profile: profile), rig.hasClips {
            rig.onController = { [weak self] controller in
                guard let self else { return }
                self.playbacks[instanceID] = [controller]
                if let index = self.model?.placed.firstIndex(where: { $0.id == instanceID }), self.model?.placed[index].isPlaying == false {
                    self.model?.placed[index].isPlaying = true
                }
            }
            characters[instanceID] = rig
            rig.startIdle()
            hasAnimation = true
            Diagnostics.crumb("character: \(profile.name) idle")
        } else {
            hasAnimation = startAnimations(on: visual, id: instanceID)
        }
        wrapper.components.set(PlacedObjectComponent(
            instanceID: instanceID,
            assetID: item.id,
            title: item.name,
            hasAnimation: hasAnimation
        ))

        let normal = surface.normal
        var translation = surface.position
        if abs(normal.y) < 0.75, simd_length(normal) > 0.1 {
            translation += simd_normalize(normal) * (max(extents.x, extents.z) * 0.5 + 0.01)
        }
        let yaw = yawFacingCamera(from: translation)
        // Only a plane-only hit is tied to its plane anchor (so it follows the plane's refinement). A hit
        // on the LiDAR mesh is already exact, so it gets a world anchor at that point: nothing can move it.
        let planeAnchor: ARAnchor? = surface.isPlaneOnly ? (surface.planeAnchor as ARAnchor?) : nil
        let anchor: AnchorEntity
        if let planeAnchor {
            anchor = AnchorEntity(anchor: planeAnchor)
        } else {
            anchor = AnchorEntity(world: translation)
            anchor.orientation = simd_quatf(angle: yaw, axis: SIMD3(0, 1, 0))
        }
        let catcher = Self.makeShadowCatcher(width: max(extents.x, extents.z), height: extents.y)
        wrapper.addChild(catcher)
        anchor.addChild(wrapper)
        arView.scene.addAnchor(anchor)
        if planeAnchor != nil {
            wrapper.setPosition(translation, relativeTo: nil)
            wrapper.orientation = simd_quatf(angle: yaw, axis: SIMD3(0, 1, 0))
        }
        Self.enableShadows(on: visual)
        catcherCount += 1
        lastPlacedWorld = translation
        aimLightIfNeeded(viewing: translation)
        reportReflections()
        reportPlacement(surface: surface, visual: visual, holder: holder, boundsMinY: bounds.min.y, boundsNote: boundsNote, wrapper: wrapper)
        for recognizer in arView.installGestures([.translation, .rotation, .scale], for: wrapper) {
            recognizer.addTarget(self, action: #selector(entityGesture(_:)))
        }
        instances[instanceID] = wrapper
        anchors[instanceID] = anchor
        seatInfo[instanceID] = SeatInfo(
            placedAt: arView.session.currentFrame?.timestamp ?? lastFrameTime,
            upright: abs(normal.y) >= 0.75,
            lastGesture: -100
        )
        return PlacedInstance(id: instanceID, assetID: item.id, title: item.name, hasAnimation: hasAnimation, isPlaying: hasAnimation)
    }

    private func startAnimations(on entity: Entity, id: UUID) -> Bool {
        var controllers: [AnimationPlaybackController] = []
        func walk(_ node: Entity) {
            for animation in node.availableAnimations {
                let looping = animation.repeat(duration: .infinity)
                controllers.append(node.playAnimation(looping, transitionDuration: 0.25, startsPaused: false))
            }
            for child in node.children {
                walk(child)
            }
        }
        walk(entity)
        playbacks[id] = controllers
        return !controllers.isEmpty
    }

    private func select(_ id: UUID?) {
        guard model?.selectedInstanceID != id else {
            refreshSelectionRings()
            return
        }
        model?.selectedInstanceID = id
        if id != nil { Haptics.tick() }
        refreshSelectionRings()
    }

    func refreshSelectionRings() {
        let selected = model?.selectedInstanceID
        for (id, wrapper) in instances {
            let show = !isRecording && id == selected
            wrapper.findEntity(named: "selectionRing")?.isEnabled = show
        }
    }

    private func removeInstance(_ id: UUID) {
        playbacks[id]?.forEach { $0.stop() }
        playbacks[id] = nil
        if let anchor = anchors[id], let arView {
            arView.scene.removeAnchor(anchor)
        }
        anchors[id] = nil
        instances[id] = nil
        seatInfo[id] = nil
        characters[id] = nil
        catcherCount = max(catcherCount - 1, 0)
    }

    private var shouldShowReticle: Bool {
        model?.armedAssetID != nil && !isRecording && model?.isBusy != true && !coachingActive && model?.lightAiming != true
            && !selectedIsCharacter
    }

    private var selectedIsCharacter: Bool {
        guard let id = model?.selectedInstanceID else { return false }
        return characters[id] != nil
    }

    private func hideReticle() {
        reticle?.isEnabled = false
        if reticleVisible {
            reticleVisible = false
            Diagnostics.crumb("reticle: hide")
        }
    }

    private func applyReticle(surface: Surface?) {
        guard let reticle, let surface, Self.isFinite(surface.transform) else {
            hideReticle()
            model?.aimDebug = aimReadout ? "No surface found. Aim at a floor, table, or wall." : nil
            Diagnostics.setStatus("Reticle", "no surface under the center of the screen")
            return
        }
        if !loggedFirstHit {
            loggedFirstHit = true
            Diagnostics.crumb("reticle: first hit \(surface.source) \(surface.position)")
        }
        reticle.setTransformMatrix(surface.transform, relativeTo: nil)
        if !reticleVisible {
            Diagnostics.crumb("reticle: show")
            reticleVisible = true
        }
        reticle.isEnabled = true
        let line = String(
            format: "%@ · %.2f m away · surface y %.3f m",
            surface.source, surface.distance, surface.position.y
        )
        // The log records every status change, so only the surface type goes there. The on-screen line
        // is refreshed about 7 times a second.
        Diagnostics.setStatus("Reticle", "aimed at \(surface.source)")
        if frameCount % 9 == 0 || model?.aimDebug == nil {
            let text: String? = aimReadout ? line : nil
            if model?.aimDebug != text { model?.aimDebug = text }
        }
    }

    private static func isFinite(_ matrix: simd_float4x4) -> Bool {
        for column in [matrix.columns.0, matrix.columns.1, matrix.columns.2, matrix.columns.3] {
            if !(column.x.isFinite && column.y.isFinite && column.z.isFinite && column.w.isFinite) {
                return false
            }
        }
        return true
    }

    /// A flat translucent disc built from RealityKit's own generators. The anchor stays at the
    /// world origin and the disc moves under it, so no anchor transform is rewritten while running.
    private func installReticle(in view: ARView) {
        var material = UnlitMaterial(color: UIColor(white: 1, alpha: 1))
        material.blending = .transparent(opacity: .init(floatLiteral: 0.4))
        let disc = ModelEntity(mesh: MeshResource.generateCylinder(height: 0.002, radius: 0.06), materials: [material])
        disc.position.y = 0.002
        disc.components.set(DynamicLightShadowComponent(castsShadow: false))
        let reticle = Entity()
        reticle.addChild(disc)
        reticle.isEnabled = false
        let anchor = AnchorEntity(world: .zero)
        anchor.addChild(reticle)
        view.scene.addAnchor(anchor)
        reticleAnchor = anchor
        self.reticle = reticle
    }

    /// The one place that decides which real surface is under a screen point.
    ///
    /// With a LiDAR mesh, the mesh is the measured surface, so the nearest mesh hit along the camera ray
    /// is used for the position. Plane detection can merge planes or extend one past a table's edge, and
    /// an estimated plane is only a guess from feature points, so neither may set the height when the
    /// mesh has an answer. A plane hit within 4 cm of the mesh only lends its smoother normal.
    /// Without a mesh hit, an existing plane's real geometry is next, then an estimated plane.
    private func resolveSurface(at point: CGPoint) -> Surface? {
        guard let arView, arView.bounds.width > 1, arView.bounds.contains(point) else { return nil }
        let camera = arView.cameraTransform.translation
        let planeHit = arView.raycast(from: point, allowing: .existingPlaneGeometry, alignment: .any).first

        if model?.capabilities.lidarMesh == true, let ray = arView.ray(through: point) {
            let hits = arView.scene.raycast(
                origin: ray.origin, direction: ray.direction, length: 6, query: .all, mask: .sceneUnderstanding, relativeTo: nil
            )
            let meshHit = hits
                .filter { $0.distance.isFinite && $0.distance > 0.05 && $0.entity.placedWrapper() == nil }
                .min { $0.distance < $1.distance }
            if let meshHit {
                var normal = simd_length(meshHit.normal) > 0.1 ? simd_normalize(meshHit.normal) : SIMD3<Float>(0, 1, 0)
                if simd_dot(normal, -ray.direction) < 0 { normal = -normal }
                var source = "LiDAR mesh"
                var anchor: ARPlaneAnchor?
                var planeY: Float?
                if let planeHit {
                    let planePos = Self.position(of: planeHit.worldTransform)
                    if simd_distance(planePos, meshHit.position) < 0.04 {
                        let planeNormal = simd_normalize(SIMD3(planeHit.worldTransform.columns.1.x, planeHit.worldTransform.columns.1.y, planeHit.worldTransform.columns.1.z))
                        normal = simd_dot(planeNormal, normal) < 0 ? -planeNormal : planeNormal
                        source = "LiDAR mesh + plane normal"
                    }
                    anchor = planeHit.anchor as? ARPlaneAnchor
                    planeY = planePos.y
                }
                // Within about 11 degrees of straight up counts as flat: noise in the mesh shouldn't lean the object.
                if normal.y > 0.98 { normal = SIMD3(0, 1, 0) }
                return Surface(
                    position: meshHit.position, normal: normal, source: source, distance: simd_distance(camera, meshHit.position),
                    planeAnchor: anchor, meshY: meshHit.position.y, planeHitY: planeY, isPlaneOnly: false
                )
            }
        }

        var result = planeHit
        var source = "plane geometry"
        if result == nil {
            result = arView.raycast(from: point, allowing: .estimatedPlane, alignment: .any).first
            source = "estimated plane"
        }
        guard let hit = result, Self.isFinite(hit.worldTransform) else { return nil }
        let position = Self.position(of: hit.worldTransform)
        var normal = SIMD3<Float>(hit.worldTransform.columns.1.x, hit.worldTransform.columns.1.y, hit.worldTransform.columns.1.z)
        normal = simd_length(normal) > 0.1 ? simd_normalize(normal) : SIMD3(0, 1, 0)
        if normal.y > 0.98 { normal = SIMD3(0, 1, 0) }
        return Surface(
            position: position, normal: normal, source: source, distance: simd_distance(camera, position),
            planeAnchor: hit.anchor as? ARPlaneAnchor, meshY: nil, planeHitY: position.y, isPlaneOnly: true
        )
    }

    /// Used by Duplicate: drop the copy onto whatever real surface is under the spot, not in mid-air.
    private func surfaceBelow(_ point: SIMD3<Float>) -> Surface {
        let camera = arView?.cameraTransform.translation ?? point
        if model?.capabilities.lidarMesh == true, let arView {
            let origin = SIMD3(point.x, point.y + 0.15, point.z)
            let hit = arView.scene.raycast(
                origin: origin, direction: SIMD3(0, -1, 0), length: 0.5, query: .all, mask: .sceneUnderstanding, relativeTo: nil
            )
                .filter { $0.distance.isFinite && $0.entity.placedWrapper() == nil }
                .min { $0.distance < $1.distance }
            if let hit {
                return Surface(
                    position: hit.position, normal: SIMD3(0, 1, 0), source: "LiDAR mesh (duplicate)",
                    distance: simd_distance(camera, hit.position), planeAnchor: nil, meshY: hit.position.y, planeHitY: nil, isPlaneOnly: false
                )
            }
        }
        return Surface(
            position: point, normal: SIMD3(0, 1, 0), source: "same height as the original (duplicate)",
            distance: simd_distance(camera, point), planeAnchor: nil, meshY: nil, planeHitY: nil, isPlaneOnly: false
        )
    }

    private static func position(of matrix: simd_float4x4) -> SIMD3<Float> {
        SIMD3(matrix.columns.3.x, matrix.columns.3.y, matrix.columns.3.z)
    }

    // MARK: - Characters

    /// Moves walking characters along the surface, once per camera frame.
    private func stepCharacters(now: TimeInterval) {
        let dt = Float(now - lastCharacterStep)
        lastCharacterStep = now
        guard !characters.isEmpty else { return }
        for (id, rig) in characters where rig.state == .walking {
            rig.step(dt: dt) { self.groundHeight(at: $0) }
            if rig.state == .idle {
                // Arrived (or stopped): watch the seat again for a few seconds, as after a drag.
                seatInfo[id]?.placedAt = now
                let message = rig.note.isEmpty ? "arrived, idle" : "stopped: \(rig.note), idle"
                Diagnostics.crumb("character: \(message)")
                Diagnostics.setStatus("Character", "\(rig.profile.name) \(message)")
            }
        }
    }

    /// Tap-to-walk. The tapped spot comes from the same resolver as placement. The straight path is checked
    /// in 5 cm steps first, and the walk ends before any gap, edge, or step, so the character never walks into the air.
    private func walkCharacter(_ id: UUID, toScreenPoint point: CGPoint) {
        guard let rig = characters[id], let wrapper = instances[id] else { return }
        let name = rig.profile.name
        guard let surface = resolveSurface(at: point), surface.normal.y > 0.75 else {
            model?.showNotice("Tap a spot on the floor or table the \(name) is standing on.")
            return
        }
        let start = wrapper.position(relativeTo: nil)
        guard abs(surface.position.y - start.y) < 0.08 else {
            model?.showNotice("That spot is on a different surface. Tap the surface the \(name) is standing on.")
            Diagnostics.setStatus("Character", String(format: "refused: tap %+.0f mm from its surface", (surface.position.y - start.y) * 1000))
            return
        }
        var flat = surface.position - start
        flat.y = 0
        var distance = simd_length(flat)
        guard distance > 0.03 else { return }
        let direction = flat / distance
        distance = min(distance, 4)
        var lastGood = start
        var height = start.y
        var blocked: String?
        var travelled: Float = 0
        while travelled < distance {
            travelled = min(travelled + 0.05, distance)
            let probe = start + direction * travelled
            guard let ground = groundHeight(at: SIMD3(probe.x, height, probe.z)) else {
                blocked = "no surface found"
                break
            }
            if abs(ground - height) > 0.05 {
                blocked = ground < height ? "an edge" : "a step"
                break
            }
            height = ground
            lastGood = SIMD3(probe.x, ground, probe.z)
        }
        var goal = lastGood
        if blocked != nil {
            goal -= direction * 0.03
        }
        var reach = goal - start
        reach.y = 0
        guard simd_length(reach) > 0.05 else {
            model?.showNotice("The \(name) can't walk there: \(blocked ?? "too close").")
            Diagnostics.setStatus("Character", "refused: \(blocked ?? "too close")")
            return
        }
        if let blocked {
            model?.showNotice("The \(name) will stop before \(blocked).")
        }
        rig.walk(to: goal)
        let text = String(format: "walking %.2f m to %@%@", simd_length(reach), surface.source, blocked.map { ", stopping before \($0)" } ?? "")
        Diagnostics.crumb("character: \(text)")
        Diagnostics.setStatus("Character", "\(name) \(text)")
        Haptics.tick()
    }

    /// Height of the real surface under a point while walking: the LiDAR mesh within 10 cm above and 15 cm
    /// below it (the hit nearest the point's height), else a detected horizontal plane. Nil means no surface.
    private func groundHeight(at point: SIMD3<Float>) -> Float? {
        if model?.capabilities.lidarMesh == true, let y = meshHeight(below: point, above: 0.1, reach: 0.15, nearest: true) {
            return y
        }
        guard let arView else { return nil }
        let query = ARRaycastQuery(
            origin: point + SIMD3(0, 0.1, 0), direction: SIMD3(0, -1, 0), allowing: .existingPlaneGeometry, alignment: .horizontal
        )
        guard let hit = arView.session.raycast(query).first else { return nil }
        let y = hit.worldTransform.columns.3.y
        return abs(y - point.y) < 0.15 ? y : nil
    }

    /// Straight-down raycast on the LiDAR mesh from `above` meters over a point, reaching `reach` meters under it.
    /// Returns the highest hit, or with `nearest` the hit closest to the point's own height.
    private func meshHeight(below point: SIMD3<Float>, above: Float, reach: Float, nearest: Bool = false) -> Float? {
        guard let arView else { return nil }
        let hits = arView.scene.raycast(
            origin: point + SIMD3(0, above, 0), direction: SIMD3(0, -1, 0), length: above + reach,
            query: .all, mask: .sceneUnderstanding, relativeTo: nil
        )
            .filter { $0.distance.isFinite && $0.entity.placedWrapper() == nil }
        if nearest {
            return hits.min { abs($0.position.y - point.y) < abs($1.position.y - point.y) }?.position.y
        }
        return hits.min { $0.distance < $1.distance }?.position.y
    }

    // MARK: - Seat check and status line

    /// Runs about four times a second.
    private func housekeeping(_ frame: ARFrame) {
        let now = frame.timestamp
        settleObjects(now: now)
        updateStatusLine(frame: frame, now: now)
        if frameCount % 150 == 0 { reportOcclusionSetup(frame: frame) }
    }

    /// Bounds of every mesh under `root`, in `frame`'s coordinates, built from each mesh's own bounding box
    /// corners and the entity transforms (no use of `visualBounds`).
    private static func meshBounds(of root: Entity, in frame: Entity) -> (min: SIMD3<Float>, max: SIMD3<Float>)? {
        var low = SIMD3<Float>(repeating: .infinity)
        var high = SIMD3<Float>(repeating: -.infinity)
        func walk(_ entity: Entity) {
            if let model = entity.components[ModelComponent.self] {
                let box = model.mesh.bounds
                for x in [box.min.x, box.max.x] {
                    for y in [box.min.y, box.max.y] {
                        for z in [box.min.z, box.max.z] {
                            let point = entity.convert(position: SIMD3(x, y, z), to: frame)
                            low = simd_min(low, point)
                            high = simd_max(high, point)
                        }
                    }
                }
            }
            for child in entity.children { walk(child) }
        }
        walk(root)
        guard low.x.isFinite, high.x.isFinite else { return nil }
        return (low, high)
    }

    /// The highest real surface under an object's footprint, found by raycasting straight down onto the
    /// LiDAR mesh from just above the base at the center and four points inside the footprint. Returns the gap
    /// in meters between the base (as it should be seated, with its small sink added back) and that surface:
    /// about 0 when the object touches, positive when it hovers, negative when it is pressed in.
    private func supportGap(of wrapper: Entity) -> Float? {
        supportMeasure(of: wrapper)?.gap
    }

    private func supportMeasure(of wrapper: Entity) -> (gap: Float, support: Float)? {
        guard let arView, model?.capabilities.lidarMesh == true,
              let holder = wrapper.children.first(where: { $0.name == "holder" }) else { return nil }
        if let id = wrapper.components[PlacedObjectComponent.self]?.instanceID, characters[id] != nil {
            // A character's feet are at its wrapper origin (its skinned bounds are the bind pose, not the pose
            // you see), so measure from the origin, at the paws' spot and just ahead of and behind it.
            let origin = wrapper.position(relativeTo: nil)
            let forward = wrapper.orientation(relativeTo: nil).act(SIMD3<Float>(0, 0, 1)) * 0.1 * wrapper.scale(relativeTo: nil).x
            var support: Float?
            for point in [origin, origin + forward, origin - forward] {
                if let y = meshHeight(below: point, above: 0.04, reach: 0.39) {
                    support = max(support ?? -.infinity, y)
                }
            }
            guard let support else { return nil }
            return (origin.y - support + Self.seatSink * wrapper.scale(relativeTo: nil).y, support)
        }
        let bounds = holder.visualBounds(relativeTo: nil)
        guard bounds.min.y.isFinite, bounds.extents.x.isFinite else { return nil }
        let baseY = bounds.min.y
        var points = [SIMD2<Float>(bounds.center.x, bounds.center.z)]
        if bounds.extents.x > 0.04 || bounds.extents.z > 0.04 {
            let dx = bounds.extents.x * 0.3
            let dz = bounds.extents.z * 0.3
            points += [
                SIMD2(bounds.center.x + dx, bounds.center.z + dz), SIMD2(bounds.center.x - dx, bounds.center.z + dz),
                SIMD2(bounds.center.x + dx, bounds.center.z - dz), SIMD2(bounds.center.x - dx, bounds.center.z - dz),
            ]
        }
        let lift: Float = 0.04
        var support: Float?
        for point in points {
            let origin = SIMD3(point.x, baseY + lift, point.y)
            let hit = arView.scene.raycast(
                origin: origin, direction: SIMD3(0, -1, 0), length: lift + 0.35, query: .all, mask: .sceneUnderstanding, relativeTo: nil
            )
                .filter { $0.distance.isFinite && $0.entity.placedWrapper() == nil }
                .min { $0.distance < $1.distance }
            if let hit {
                support = max(support ?? -.infinity, hit.position.y)
            }
        }
        guard let support else { return nil }
        let sink = Self.seatSink * wrapper.scale(relativeTo: nil).y
        return (baseY - support + sink, support)
    }

    /// Safety net for a hovering object. For a few seconds after placement, after a drag, and whenever the
    /// room mesh updates, look straight down from each upright object. If the surface is more than 1 cm below
    /// its base (and not a floor far below a table edge), ease the object down onto it. It never lifts an object.
    private func settleObjects(now: TimeInterval) {
        let meshChanged = meshUpdatedAt > lastSettleCheck && now - lastSettleCheck > 1.0
        for (id, wrapper) in instances {
            guard var info = seatInfo[id], info.upright, now > info.settlingUntil, now - info.lastGesture > 1.5 else { continue }
            if characters[id]?.state == .walking { continue }
            let recent = now - info.placedAt < 8
            guard recent || meshChanged else { continue }
            guard let measure = supportMeasure(of: wrapper) else { continue }
            let gap = measure.gap
            guard gap > 0.01, gap < 0.30, info.totalSettled + gap < 0.35 else { continue }
            let position = wrapper.position(relativeTo: nil)
            if abs(position.y - measure.support) < 0.015, let holder = wrapper.children.first(where: { $0.name == "holder" }) {
                // The placement point is on the surface but the object sits above it inside its wrapper:
                // lower only the object, so the floor catcher and shadow stay on the surface.
                var local = holder.transform
                local.translation.y -= gap / max(wrapper.scale(relativeTo: nil).y, 0.01)
                holder.move(to: local, relativeTo: wrapper, duration: 0.4, timingFunction: .easeInOut)
            } else {
                let target = Transform(
                    scale: wrapper.scale(relativeTo: nil),
                    rotation: wrapper.orientation(relativeTo: nil),
                    translation: position - SIMD3(0, gap, 0)
                )
                wrapper.move(to: target, relativeTo: nil, duration: 0.4, timingFunction: .easeInOut)
            }
            info.settlingUntil = now + 0.6
            info.totalSettled += gap
            seatInfo[id] = info
            let mm = String(format: "%.0f", gap * 1000)
            Diagnostics.crumb("seat: lowered \(wrapper.name) \(mm) mm onto the surface below")
            Diagnostics.setStatus("Seat check", "lowered \(wrapper.name) by \(mm) mm (total \(String(format: "%.0f", info.totalSettled * 1000)) mm)")
        }
        if meshChanged { lastSettleCheck = now }
    }

    private func updateStatusLine(frame: ARFrame, now: TimeInterval) {
        guard let model else { return }
        guard statusLine else {
            if model.statusHUD != nil { model.statusHUD = nil }
            return
        }
        // Occlusion: what is on, and what ARKit is actually delivering this frame.
        let depth = frame.sceneDepth != nil ? "LiDAR depth yes" : "LiDAR depth no"
        let person = frame.segmentationBuffer != nil ? "person matte yes" : "person matte no"
        let occlusion: String
        switch compositor.mode {
        case .custom:
            let state = compositor.statusText
            occlusion = state.hasPrefix("per-pixel on")
                ? "Occlusion ON (per-pixel) · \(depth) · \(person)"
                : "Occlusion OFF: \(state)"
        case .system:
            occlusion = "Occlusion ON (system) · \(depth) · \(person)"
        case .off:
            occlusion = "Occlusion OFF (turned off in settings)"
        }
        // Gap of the selected (or last placed) object's base to the real surface below it.
        var gapText = "no object placed"
        let targetID = model.selectedInstanceID ?? model.placed.last?.id
        if let targetID, let wrapper = instances[targetID] {
            if let gap = supportGap(of: wrapper) {
                gapText = String(format: "Gap %+.0f mm", gap * 1000)
            } else if model.capabilities.lidarMesh {
                gapText = "Gap: no mesh under it"
            } else {
                gapText = "Gap: needs LiDAR"
            }
        }
        let tracking: String
        switch frame.camera.trackingState {
        case .normal: tracking = "tracking ok"
        case .notAvailable: tracking = "tracking unavailable"
        case .limited(let reason):
            switch reason {
            case .relocalizing: tracking = "tracking relocalizing"
            case .initializing: tracking = "tracking starting"
            case .excessiveMotion: tracking = "tracking limited (motion)"
            case .insufficientFeatures: tracking = "tracking limited (features)"
            @unknown default: tracking = "tracking limited"
            }
        }
        var text = "\(occlusion)\n\(gapText) · \(tracking)"
        let characterID = (model.selectedInstanceID.flatMap { characters[$0] != nil ? $0 : nil })
            ?? model.placed.last(where: { characters[$0.id] != nil })?.id
        if let characterID, let rig = characters[characterID] {
            text += " · \(rig.statusText)"
        }
        if model.statusHUD != text { model.statusHUD = text }
    }

    /// Records the AR configuration that is really running and the occlusion settings applied to the view.
    private func reportOcclusionSetup(frame: ARFrame) {
        guard let arView else { return }
        if let config = arView.session.configuration as? ARWorldTrackingConfiguration {
            Diagnostics.setStatus(
                "Session config",
                "sceneDepth \(config.frameSemantics.contains(.sceneDepth)), personSegmentationWithDepth \(config.frameSemantics.contains(.personSegmentationWithDepth)), personSegmentation \(config.frameSemantics.contains(.personSegmentation)), meshReconstruction \(config.sceneReconstruction == .mesh), planes \(config.planeDetection.rawValue)"
            )
        }
        let options = arView.environment.sceneUnderstanding.options
        Diagnostics.setStatus(
            "Occlusion setup",
            "mode \(compositor.mode.rawValue), view mesh occlusion \(options.contains(.occlusion)), collision \(options.contains(.collision)), RealityKit person occlusion \(!arView.renderOptions.contains(.disablePersonOcclusion)); this frame: depth \(frame.sceneDepth != nil), person matte \(frame.segmentationBuffer != nil)"
        )
    }

    /// Writes everything needed to explain a placement into the info sheet's diagnostics.
    private func reportPlacement(surface: Surface, visual: Entity, holder: Entity, boundsMinY: Float, boundsNote: String, wrapper: Entity) {
        let f = { (value: Float) in String(format: "%.3f", value) }
        let finalBase = visual.visualBounds(relativeTo: nil).min.y
        let wrapperY = wrapper.position(relativeTo: nil).y
        var parts = [
            "target: \(surface.source)",
            "hit distance \(String(format: "%.2f", surface.distance)) m",
            "hit world y \(f(surface.position.y))",
        ]
        if let meshY = surface.meshY { parts.append("mesh y \(f(meshY))") }
        if let anchor = surface.planeAnchor {
            parts.append("plane \(String(anchor.identifier.uuidString.prefix(6))) world y \(f(anchor.transform.columns.3.y))")
        } else {
            parts.append("plane: none")
        }
        if let planeY = surface.planeHitY { parts.append("plane hit y \(f(planeY))") }
        parts.append("anchored to \(surface.isPlaneOnly && surface.planeAnchor != nil ? "plane" : "world point")")
        parts.append("bounds from \(boundsNote)")
        parts.append("model bounds min.y \(f(boundsMinY)) m applied, holder y \(f(holder.position.y)) (includes \(String(format: "%.1f", Self.seatSink * 1000)) mm sink)")
        parts.append("final base y \(f(finalBase)), \(String(format: "%+.1f", (finalBase - surface.position.y) * 1000)) mm from the hit, wrapper y \(f(wrapperY))")
        parts.append(visual.name == "pictureCard" ? "picture card" : "model")
        parts.append("light: \(lightDescription)")
        Diagnostics.setStatus("Last placement", parts.joined(separator: "; "))
    }

    private func yawFacingCamera(from position: SIMD3<Float>) -> Float {
        guard let camera = arView?.cameraTransform.translation else { return 0 }
        var direction = camera - position
        direction.y = 0
        guard simd_length(direction) > 0.001 else { return 0 }
        return atan2(direction.x, direction.z)
    }

    private func restartSession(resettingAnchors: Bool, resetTracking: Bool = true) {
        guard let arView else { return }
        guard let model else {
            arView.session.run(DeviceCapabilities.current.makeConfiguration())
            return
        }
        var options: ARSession.RunOptions = resetTracking ? [.resetTracking] : []
        if resetTracking {
            // Resetting tracking moves the world's origin, so a light direction measured before it no longer applies.
            calibratedAzimuth = nil
            calibratedElevation = nil
            lightTravel = nil
            model.lightIsSet = false
        }
        if resettingAnchors {
            options.insert(.removeExistingAnchors)
            probes.removeAll()
            lastPlacedWorld = nil
            lightTravel = nil
            catcherCount = 0
        }
        applySceneUnderstanding()
        applyKeyLight()
        let configuration = model.capabilities.makeConfiguration()
        Diagnostics.crumb("ar: run semantics=\(configuration.frameSemantics.rawValue) mesh=\(configuration.sceneReconstruction == .mesh) envTexturing=\(configuration.environmentTexturing.rawValue) occlusion=\(arView.environment.sceneUnderstanding.options.contains(.occlusion))")
        arView.session.run(configuration, options: options)
    }

    /// Occlusion has three modes. Per-pixel (the default) turns RealityKit's own occlusion off, so the
    /// depth buffer holds only virtual objects, and `OcclusionCompositor` hides them wherever a real
    /// surface (a hand, a fist, furniture) is closer. System mode is RealityKit's mesh and person occlusion.
    private func applySceneUnderstanding() {
        guard let arView, let model else { return }
        var mode = occlusionMode
        let hasRealDepth = model.capabilities.sceneDepth || model.capabilities.peopleOcclusion
        if mode == .custom && !hasRealDepth { mode = .system }
        compositor.mode = mode

        var options: ARView.Environment.SceneUnderstanding.Options = []
        if model.capabilities.lidarMesh {
            options.insert(.collision)
            if mode == .system {
                options.insert(.occlusion)
                options.insert(.receivesLighting)
            }
        }
        arView.environment.sceneUnderstanding.options = options
        if mode == .system {
            arView.renderOptions.remove(.disablePersonOcclusion)
        } else {
            arView.renderOptions.insert(.disablePersonOcclusion)
        }
        let groundingOn = !arView.renderOptions.contains(.disableGroundingShadows)
        Diagnostics.setStatus("Grounding shadows", groundingOn ? "on" : "off")
        Diagnostics.setStatus(
            "Room mesh shadows",
            options.contains(.receivesLighting) ? "on (LiDAR)" : "off (shadows land on each object's own floor plane)"
        )
        switch mode {
        case .custom:
            Diagnostics.setStatus("Occlusion", "per-pixel starting (RealityKit's own occlusion is off)")
        case .system:
            Diagnostics.setStatus("Occlusion", "system (RealityKit mesh + people)")
        case .off:
            Diagnostics.setStatus("Occlusion", "off")
        }
    }

    /// Invisible plane at the object's base. It receives the proxy light's cast shadow and the contact
    /// shadow, including when the LiDAR mesh has gaps (a stove grate, a glass table). It is large enough
    /// for a long, low shadow.
    private static func makeShadowCatcher(width: Float, height: Float) -> ModelEntity {
        let size = min(max(width * 3 + height * 1.5, 0.5), 2.0)
        let catcher = ModelEntity(
            mesh: MeshResource.generatePlane(width: size, depth: size),
            materials: [OcclusionMaterial(receivesDynamicLighting: true)]
        )
        catcher.name = "shadowCatcher"
        catcher.position.y = 0
        catcher.components.set(GroundingShadowComponent(castsShadow: false, receivesShadow: true))
        return catcher
    }

    /// Soft contact shadow under every mesh of a placed object. On LiDAR phones the reconstructed
    /// room mesh also receives lighting (.receivesLighting).
    private static func enableShadows(on entity: Entity) {
        if entity.components.has(ModelComponent.self), entity.name != "shadowCatcher", entity.name != "selectionRing" {
            entity.components.set(GroundingShadowComponent(castsShadow: true, receivesShadow: true))
            entity.components.set(DynamicLightShadowComponent(castsShadow: true))
        }
        for child in entity.children {
            enableShadows(on: child)
        }
    }

    /// A directional light that only casts shadows onto occlusion materials (each object's floor plane).
    /// `isRealWorldProxy` keeps it from lighting the object itself, which was flattening the object
    /// in a dim room and fighting the room's own environment light. Only one directional light can
    /// exist in a RealityKit scene. ARKit doesn't measure light direction in world tracking (that is
    /// face tracking only), so the direction is a sensible default: high on the upper left of the
    /// view the first object was placed in, so shadows fall to the right. The info sheet can swing it.
    private func installKeyLight(in view: ARView) {
        let light = DirectionalLight()
        light.light.color = .white
        light.light.isRealWorldProxy = true
        light.shadow = DirectionalLightComponent.Shadow(maximumDistance: 3, depthBias: 0.6)
        light.orientation = simd_quatf(angle: -.pi / 2 + 0.2, axis: SIMD3(1, 0, 0))
        let anchor = AnchorEntity(world: .zero)
        anchor.addChild(light)
        view.scene.addAnchor(anchor)
        keyLight = light
        applyKeyLight()
        Diagnostics.crumb("scene: proxy shadow light installed")
    }

    /// Fix the light's heading from the view the first object was placed in. Directions come from the
    /// line of sight to the object, not from the camera matrix's x axis: ARKit's camera matrix stays in
    /// the sensor's landscape frame, so in portrait its x axis points up the phone, which sent the
    /// light along the view axis and laid the shadow straight toward the camera.
    private func aimLightIfNeeded(viewing target: SIMD3<Float>) {
        guard lightTravel == nil, let camera = arView?.cameraTransform.translation else {
            applyKeyLight()
            return
        }
        var forward = SIMD3<Float>(target.x - camera.x, 0, target.z - camera.z)
        if simd_length(forward) < 0.05, let t = arView?.session.currentFrame?.camera.transform {
            forward = SIMD3(-t.columns.2.x, 0, -t.columns.2.z)
        }
        if simd_length(forward) < 0.05 { forward = SIMD3(0, 0, -1) }
        forward = simd_normalize(forward)
        // Screen-right on the floor: forward x up.
        let right = simd_normalize(simd_cross(forward, SIMD3<Float>(0, 1, 0)))
        // Light travels to the right and a little away from the camera, so the shadow falls right and back.
        lightTravel = simd_normalize(right + forward * 0.35)
        applyKeyLight()
    }

    private func applyKeyLight() {
        guard let keyLight else { return }
        let intensity = Float(1000 + 7000 * min(max(shadowStrength, 0), 1))
        keyLight.light.intensity = intensity
        guard let travel = lightTravel else {
            Diagnostics.setStatus("Cast shadow", "proxy light ready, waiting for the first placed object")
            return
        }
        let swing = Float(lightAzimuth) * .pi / 180
        let rotated = simd_quatf(angle: swing, axis: SIMD3(0, 1, 0)).act(travel)
        let shine = simd_normalize(rotated * cos(lightElevation) + SIMD3<Float>(0, -sin(lightElevation), 0))
        let origin = keyLight.position(relativeTo: nil)
        keyLight.look(at: origin + shine, from: origin, relativeTo: nil)
        let heading = Double(atan2(shine.x, -shine.z)) * 180 / .pi
        Diagnostics.setStatus(
            "Cast shadow",
            "proxy light on, \(Int(lightElevation * 180 / .pi)) deg high, swing \(Int(lightAzimuth)) deg, intensity \(Int(intensity)), \(catcherCount) floor catcher(s) placed"
        )
        Diagnostics.setStatus("Light direction", "\(lightDescription) Fine-tune swing \(Int(lightAzimuth))°. Light shines toward \(Int(heading))° (clockwise from session start), \(Int(lightElevation * 180 / .pi))° down; shadow length about \(String(format: "%.1f", 1 / max(tan(lightElevation), 0.05))) x object height.")
    }

    private func updateKeyLight(from frame: ARFrame) {
        guard let keyLight else { return }
        guard let estimate = frame.lightEstimate else {
            Diagnostics.setStatus("Light estimation", "no estimate yet")
            return
        }
        Diagnostics.setStatus(
            "Light estimation",
            "on, ambient \(Int(estimate.ambientIntensity)) lux, \(Int(estimate.ambientColorTemperature)) K (direction is assumed, not measured)"
        )
        keyLight.light.color = Self.color(temperature: estimate.ambientColorTemperature)
    }

    private static func color(temperature kelvin: CGFloat) -> UIColor {
        // Small, smooth approximation: 2700 K warm to 6500 K neutral white.
        let t = min(max((kelvin - 2700) / (6500 - 2700), 0), 1)
        return UIColor(red: 1, green: 0.82 + 0.18 * t, blue: 0.62 + 0.38 * t, alpha: 1)
    }

    private static func trackingMessage(_ reason: ARCamera.TrackingState.Reason) -> String {
        switch reason {
        case .initializing: return "Starting the camera…"
        case .excessiveMotion: return "Move more slowly."
        case .insufficientFeatures: return "Point at a surface with more detail."
        case .relocalizing: return "Finding the room again…"
        @unknown default: return "Tracking is limited."
        }
    }
}
