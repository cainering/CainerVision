import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// The system Photos picker. It needs no permission prompt: the picker runs out of process and only hands
/// back what the person selects. Anything that arrives as a 3D file (USDZ or Reality) is passed through as
/// a file; stills (PNG, JPEG, HEIC) become picture cards.
struct PhotoImportPicker: UIViewControllerRepresentable {
    /// Called on the main thread with temporary file URLs and the number of items that couldn't be read.
    var onPicked: ([URL], Int) -> Void
    var onDone: () -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.selectionLimit = 10
        configuration.filter = .images
        // Hand back the original file (a PNG stays a PNG with its transparency) rather than a transcode.
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        private let parent: PhotoImportPicker

        init(parent: PhotoImportPicker) {
            self.parent = parent
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            let providers = results.map(\.itemProvider)
            let finished = parent.onPicked
            parent.onDone()
            guard !providers.isEmpty else { return }
            Task.detached {
                var urls: [URL] = []
                var failures = 0
                for provider in providers {
                    if let url = await Self.copyOut(provider) {
                        urls.append(url)
                    } else {
                        failures += 1
                    }
                }
                let picked = urls
                let missed = failures
                await MainActor.run { finished(picked, missed) }
            }
        }

        /// Prefers a 3D file when the item has one, then PNG, JPEG, HEIC, then any other image type.
        private static func orderedTypeIdentifiers(for provider: NSItemProvider) -> [String] {
            let ids = provider.registeredTypeIdentifiers
            func conforms(_ id: String, to type: UTType) -> Bool {
                UTType(id)?.conforms(to: type) ?? false
            }
            var ordered: [String] = []
            let threeD: [UTType] = [.usdz, .realityFile]
            ordered += ids.filter { id in threeD.contains { conforms(id, to: $0) } || id == "com.pixar.universal-scene-description-mobile" }
            for preferred in [UTType.png, UTType.jpeg, UTType.heic] {
                ordered += ids.filter { $0 == preferred.identifier && !ordered.contains($0) }
            }
            ordered += ids.filter { conforms($0, to: .image) && !ordered.contains($0) }
            return ordered
        }

        private static func copyOut(_ provider: NSItemProvider) async -> URL? {
            for identifier in orderedTypeIdentifiers(for: provider) {
                if let url = await load(provider, identifier) { return url }
            }
            return nil
        }

        /// `loadFileRepresentation` deletes its file as soon as the handler returns, so copy it first.
        private static func load(_ provider: NSItemProvider, _ identifier: String) async -> URL? {
            await withCheckedContinuation { (continuation: CheckedContinuation<URL?, Never>) in
                provider.loadFileRepresentation(forTypeIdentifier: identifier) { url, _ in
                    guard let url else {
                        continuation.resume(returning: nil)
                        return
                    }
                    var ext = url.pathExtension
                    if ext.isEmpty { ext = UTType(identifier)?.preferredFilenameExtension ?? "" }
                    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " _-"))
                    let suggested = provider.suggestedName ?? url.deletingPathExtension().lastPathComponent
                    var base = String(suggested.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
                    if base.trimmingCharacters(in: .whitespaces).isEmpty { base = "Photo" }
                    let folder = FileManager.default.temporaryDirectory
                        .appendingPathComponent("photo-import-\(UUID().uuidString)", isDirectory: true)
                    let destination = folder.appendingPathComponent(base).appendingPathExtension(ext)
                    do {
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        try FileManager.default.copyItem(at: url, to: destination)
                        continuation.resume(returning: destination)
                    } catch {
                        continuation.resume(returning: nil)
                    }
                }
            }
        }
    }
}
