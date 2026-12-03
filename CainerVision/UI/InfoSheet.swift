import SwiftUI
import UIKit

struct InfoSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var confirmClear = false
    @State private var report = ""
    @State private var occlusion: OcclusionCompositor.Mode = .custom
    @State private var shadowStrength = 0.5
    @State private var lightSwing = 0.0
    @State private var occlusionDebug = false
    @State private var aimReadout = true
    @State private var edgeQuality: OcclusionCompositor.EdgeQuality = .high

    var body: some View {
        NavigationStack {
            List {
                Section("This iPhone") {
                    capability("Room lighting and reflections", true, "Objects pick up the color of the room, and metal shows reflections.")
                    capability("People occlusion", model.capabilities.peopleOcclusion, "People walking in front of an object can hide it when this phone supports it.")
                    capability("LiDAR occlusion", model.capabilities.lidarMesh, "Furniture and walls can hide objects. This needs a Pro iPhone with LiDAR.")
                    capability("Object scanning", model.capabilities.objectCapture, "Turn a real object into a 3D model. iPhone 12 Pro and later Pro models.")
                }
                Section("Scene") {
                    Button("Remove objects from the scene", role: .destructive) {
                        confirmClear = true
                    }
                    Button("Reset tracking") {
                        model.scene.resetTracking()
                        dismiss()
                    }
                    Button("Restore sample objects") {
                        model.restoreSamples()
                        dismiss()
                    }
                }
                Section("Realism") {
                    Picker("Hand and object occlusion", selection: $occlusion) {
                        ForEach(OcclusionCompositor.Mode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text("Per-pixel hides an object wherever your hand, a fist, or furniture is closer to the camera. System is Apple's built-in version. If a clip ever looks wrong, switch to System.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Picker("Edge quality", selection: $edgeQuality) {
                        ForEach(OcclusionCompositor.EdgeQuality.allCases, id: \.self) { quality in
                            Text(quality.title).tag(quality)
                        }
                    }
                    .pickerStyle(.segmented)
                    Toggle("Show aim readout near the circle", isOn: $aimReadout)
                    Toggle("Tint occluded pixels (debug)", isOn: $occlusionDebug)
                    VStack(alignment: .leading) {
                        Text("Shadow darkness")
                        Slider(value: $shadowStrength, in: 0...1)
                    }
                    VStack(alignment: .leading) {
                        Text("Shadow direction")
                        Slider(value: $lightSwing, in: -180...180, step: 5)
                        Text("Shadows start out falling to the right of what you place. Swing it to match the room.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Section("This build") {
                    Text("Build 12: placement fix. The circle and the placed object now use the exact same real surface, and a tap places at the circle (the center of the screen), wherever you tap.")
                        .font(.subheadline)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Test checklist")
                            .font(.subheadline.weight(.semibold))
                        Text("1. Aim at the small kids' table. The circle should sit flat on the tabletop, not above it. The line under it should say LiDAR mesh.")
                        Text("2. Tap anywhere. The object should land touching the table, right where the circle was.")
                        Text("3. Aim at the floor, the table, then the chair seat. The circle should stay on each surface in turn, and objects should land on each.")
                        Text("4. Place an object, then Duplicate it near the table edge. The copy should sit on the table, not hang in the air.")
                        Text("5. Shadows should still start at the base, a hand in front should still hide objects cleanly, and scanning should still work.")
                        Text("If something is off, open this sheet and read the Last placement line. It lists the surface type, distance, heights, and where the base ended up.")
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    Text(Diagnostics.shared.sessionStatus())
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Section("Diagnostics") {
                    Text(report.isEmpty ? "No report yet." : String(report.prefix(1200)))
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Button("Copy full report") {
                        UIPasteboard.general.string = report
                    }
                    ShareLink(item: report.isEmpty ? "No report yet." : report) {
                        Text("Share report")
                    }
                }
                Section("How to shoot") {
                    Text("Choose an object in the tray, then tap a floor or wall to place it. Drag to move it, pinch to resize, and twist with two fingers to rotate. The record button saves the camera and the 3D objects, not the buttons.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Section("Limits") {
                    Text("LiDAR occlusion and object scanning are only on Pro iPhones with a LiDAR scanner. Scans are the mobile detail level and struggle with shiny, clear, or very thin things. Clips stop at 5 minutes. The scene is not saved when you leave the app.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("CainerVision")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear {
            report = Diagnostics.shared.report()
            occlusion = model.scene.occlusionMode
            shadowStrength = model.scene.shadowStrength
            lightSwing = model.scene.lightAzimuth
            occlusionDebug = model.scene.occlusionDebug
            aimReadout = model.scene.aimReadout
            edgeQuality = model.scene.edgeQuality
        }
        .onChange(of: occlusion) { _, value in model.scene.occlusionMode = value }
        .onChange(of: shadowStrength) { _, value in model.scene.shadowStrength = value }
        .onChange(of: lightSwing) { _, value in model.scene.lightAzimuth = value }
        .onChange(of: edgeQuality) { _, value in model.scene.edgeQuality = value }
        .onChange(of: occlusionDebug) { _, value in model.scene.occlusionDebug = value }
        .onChange(of: aimReadout) { _, value in model.scene.aimReadout = value }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .confirmationDialog("Remove every object from the scene?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Remove objects", role: .destructive) {
                model.scene.clearPlaced()
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func capability(_ title: String, _ on: Bool, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(on ? "On" : "Not on this phone")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(on ? Theme.copper : .secondary)
            }
            Text(detail)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}
