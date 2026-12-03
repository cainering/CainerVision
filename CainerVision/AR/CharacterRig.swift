import Foundation
import RealityKit
import simd

/// What the app knows about a bundled animated character: where its clips sit on the USD timeline and how it moves.
struct CharacterProfile {
    let name: String
    /// Seconds on the asset's single animation timeline.
    let idle: ClosedRange<Double>
    let walk: ClosedRange<Double>
    /// Walking speed in meters per second at the character's authored size.
    let speed: Float
    /// Approximate size (x wide, y tall, z long) for the tap target and the floor catcher.
    /// Skinned meshes report their bind-pose bounds, which don't match the animated pose, so these are fixed.
    let footprint: SIMD3<Float>

    /// The Khronos sample Fox. Its feet are at y = 0 and it faces +Z. See CREDITS.md.
    static let fox = CharacterProfile(
        name: "Fox",
        idle: 0...(82.0 / 24.0),
        walk: (100.0 / 24.0)...(117.0 / 24.0),
        speed: 0.26,
        footprint: SIMD3(0.12, 0.2, 0.4)
    )

    static func match(_ item: AssetItem) -> CharacterProfile? {
        if case .file(let path, _) = item.source, (path as NSString).lastPathComponent == "Fox.usdz" {
            return .fox
        }
        if item.builtIn && item.name == "Fox" { return .fox }
        return nil
    }
}

/// Drives one placed character: idle by default, and on request turns toward a point and walks there on the
/// surface, then idles again. The caller supplies the ground height under each step, and the walk stops
/// rather than stepping off an edge.
final class CharacterRig {
    enum State: String {
        case idle
        case walking
    }

    let profile: CharacterProfile
    private weak var wrapper: Entity?
    private weak var animated: Entity?
    private var idleClip: AnimationResource?
    private var walkClip: AnimationResource?
    private(set) var state: State = .idle
    private(set) var note = ""
    private var target: SIMD3<Float>?
    private(set) var controller: AnimationPlaybackController?
    var onController: ((AnimationPlaybackController) -> Void)?

    /// Largest ground height change allowed in one step, in meters. More than this is a step or an edge.
    private let maxStep: Float = 0.05
    private let turnRate: Float = 4.0

    init?(visual: Entity, wrapper: Entity, profile: CharacterProfile) {
        self.profile = profile
        self.wrapper = wrapper
        guard let found = Self.firstAnimation(in: visual) else { return nil }
        let (node, animation) = found
        animated = node
        idleClip = Self.clip(animation, profile.idle, name: "idle")
        walkClip = Self.clip(animation, profile.walk, name: "walk")
        if idleClip == nil && walkClip == nil { return nil }
    }

    var hasClips: Bool { idleClip != nil }

    var statusText: String {
        switch state {
        case .idle: return note.isEmpty ? "\(profile.name): idle" : "\(profile.name): idle (\(note))"
        case .walking: return "\(profile.name): walking"
        }
    }

    func startIdle() {
        play(idleClip ?? walkClip)
    }

    /// Start walking to a point on the surface. The caller has already checked the path.
    func walk(to point: SIMD3<Float>) {
        target = point
        note = ""
        if state != .walking {
            state = .walking
            play(walkClip ?? idleClip)
        }
    }

    func stop(_ reason: String = "") {
        target = nil
        note = reason
        guard state != .idle else { return }
        state = .idle
        play(idleClip ?? walkClip)
    }

    /// Advance the walk by `dt` seconds. `ground` returns the surface height under an x/z point near a height.
    func step(dt: Float, ground: (SIMD3<Float>) -> Float?) {
        guard state == .walking, let wrapper, let target, dt > 0, dt < 0.25 else { return }
        let scale = max(wrapper.scale(relativeTo: nil).x, 0.05)
        var position = wrapper.position(relativeTo: nil)
        var toTarget = target - position
        toTarget.y = 0
        let distance = simd_length(toTarget)
        if distance < 0.015 {
            stop()
            return
        }
        let forward = wrapper.orientation(relativeTo: nil).act(SIMD3<Float>(0, 0, 1))
        let current = atan2(forward.x, forward.z)
        let desired = atan2(toTarget.x, toTarget.z)
        var diff = desired - current
        while diff > .pi { diff -= 2 * .pi }
        while diff < -.pi { diff += 2 * .pi }
        let turn = max(-turnRate * dt, min(turnRate * dt, diff))
        wrapper.setOrientation(simd_quatf(angle: current + turn, axis: SIMD3(0, 1, 0)), relativeTo: nil)
        // Turn mostly in place first, then walk; a sharp turn while walking would skid.
        guard abs(diff) < 0.6 else { return }
        let stepLength = min(profile.speed * scale * dt, distance)
        var next = position + simd_normalize(toTarget) * stepLength
        guard let height = ground(next) else {
            stop("no surface ahead")
            return
        }
        if abs(height - position.y) > maxStep {
            stop(height < position.y ? "edge ahead" : "step ahead")
            return
        }
        // Follow the surface height smoothly; the mesh has a few millimeters of noise from point to point.
        next.y = position.y + (height - position.y) * min(1, dt * 12)
        position = next
        wrapper.setPosition(position, relativeTo: nil)
    }

    private func play(_ clip: AnimationResource?) {
        guard let clip, let animated else { return }
        let started = animated.playAnimation(clip, transitionDuration: 0.3, startsPaused: false)
        controller = started
        onController?(started)
    }

    private static func firstAnimation(in entity: Entity) -> (Entity, AnimationResource)? {
        if let animation = entity.availableAnimations.first { return (entity, animation) }
        for child in entity.children {
            if let found = firstAnimation(in: child) { return found }
        }
        return nil
    }

    /// A looping clip cut from the asset's single timeline.
    private static func clip(_ source: AnimationResource, _ range: ClosedRange<Double>, name: String) -> AnimationResource? {
        let view = AnimationView(
            source: source.definition,
            name: name,
            trimStart: range.lowerBound,
            trimEnd: range.upperBound
        )
        guard let trimmed = try? AnimationResource.generate(with: view) else { return nil }
        return trimmed.repeat(duration: .infinity)
    }
}
