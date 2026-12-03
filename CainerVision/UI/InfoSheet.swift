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
    @State private var lightHeight = 55.0
    @State private var lightText = ""
    @State private var occlusionDebug = false
    @State private var aimReadout = true
    @State private var statusLine = true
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
                    Toggle("Show status line (occlusion, gap, tracking)", isOn: $statusLine)
                    Toggle("Tint occluded pixels (debug)", isOn: $occlusionDebug)
                    VStack(alignment: .leading) {
                        Text("Shadow darkness")
                        Slider(value: $shadowStrength, in: 0...1)
                    }
                    VStack(alignment: .leading) {
                        Text("Shadow direction")
                        Slider(value: $lightSwing, in: -180...180, step: 5)
                        Text("Fine-tune on top of the sun button's setting. Without it, shadows start out falling to the right of what you place.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading) {
                        Text("Light height")
                        Slider(value: $lightHeight, in: 20...80, step: 5)
                        Text("Higher means shorter shadows. \(lightText)")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Section("This build") {
                    Text("Build 17: fixes the missing Fox. The Fox is now added to existing libraries and is first in the tray. It idles where you put it. While it is selected, tap a spot on the same floor or table and it walks there, then idles again. The status line ends with Fox: idle or Fox: walking.")
                        .font(.subheadline)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Test checklist")
                            .font(.subheadline.weight(.semibold))
                        Text("1. Tap the sun button, aim at the brightest lamp, and tap Set light.")
                        Text("2. Check that Fox is first in the tray (paw icon). Then pick it and place it on the floor. Its paws should touch the floor and the status line should read Gap about 0 mm and Fox: idle.")
                        Text("3. With the Fox selected (orange ring), tap a floor spot about 1 m away. It should turn, walk there with its legs moving, and stop in idle.")
                        Text("4. Tap a spot past a table or rug edge or a step. It should stop before the edge and never walk into the air.")
                        Text("5. Check its shadow, put your hand in front of it, and lock and unlock the phone. It should still be there.")
                        Text("To place something else, tap a tray item (that deselects the Fox).")
                        Text("If something is off, open this sheet and read the Library, Last placement, Seat check and Character lines.")
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    Text(Diagnostics.shared.sessionStatus())
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Section("Credits") {
                    Text("Fox model by PixelMannen (CC0). Rigging and animation by tomkranis (CC BY 4.0). glTF conversion by @AsoboStudio and @scurest (CC BY 4.0). From the Khronos glTF Sample Assets; converted to USDZ for this app.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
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
            lightHeight = model.scene.lightElevationDegrees
            lightText = model.scene.lightDescription
            occlusionDebug = model.scene.occlusionDebug
            aimReadout = model.scene.aimReadout
            statusLine = model.scene.statusLine
            edgeQuality = model.scene.edgeQuality
        }
        .onChange(of: occlusion) { _, value in model.scene.occlusionMode = value }
        .onChange(of: shadowStrength) { _, value in model.scene.shadowStrength = value }
        .onChange(of: lightSwing) { _, value in model.scene.lightAzimuth = value }
        .onChange(of: lightHeight) { _, value in model.scene.lightElevationDegrees = value }
        .onChange(of: edgeQuality) { _, value in model.scene.edgeQuality = value }
        .onChange(of: occlusionDebug) { _, value in model.scene.occlusionDebug = value }
        .onChange(of: aimReadout) { _, value in model.scene.aimReadout = value }
        .onChange(of: statusLine) { _, value in model.scene.statusLine = value }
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
