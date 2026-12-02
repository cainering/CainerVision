import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Prepares photos and graphics for use as AR picture cards: bakes in the orientation, keeps any
/// transparency, and shrinks very large images so they stay a sane texture size.
enum ImageAsset {
    static let maxPixelSize = 2048
    static let fileExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "heif"]

    struct Info {
        var size: CGSize
        var hasAlpha: Bool
    }

    static func isImage(_ url: URL) -> Bool {
        fileExtensions.contains(url.pathExtension.lowercased())
    }

    /// Reads the pixel size and whether the file has an alpha channel without decoding the picture.
    static func info(at url: URL) -> Info? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let rawWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let rawHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              rawWidth > 0, rawHeight > 0 else { return nil }
        var size = CGSize(width: rawWidth, height: rawHeight)
        // EXIF orientations 5...8 swap width and height.
        if let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue, orientation >= 5 {
            size = CGSize(width: rawHeight, height: rawWidth)
        }
        let hasAlpha = (properties[kCGImagePropertyHasAlpha] as? NSNumber)?.boolValue ?? false
        return Info(size: size, hasAlpha: hasAlpha)
    }

    /// Writes an upright, size-limited copy into `folder`. PNG stays PNG (and anything with alpha
    /// is saved as PNG so transparency survives); photos are saved as high-quality JPEG.
    static func prepare(from url: URL, into folder: URL) throws -> URL {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw UserFacingError(message: "That picture couldn't be read.")
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let hasAlpha = (properties?[kCGImagePropertyHasAlpha] as? NSNumber)?.boolValue ?? false
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw UserFacingError(message: "That picture couldn't be read.")
        }
        let isPNG = url.pathExtension.lowercased() == "png"
        let asPNG = hasAlpha || isPNG
        let destinationURL = folder.appendingPathComponent(asPNG ? "image.png" : "image.jpg")
        let type = asPNG ? UTType.png : UTType.jpeg
        guard let destination = CGImageDestinationCreateWithURL(destinationURL as CFURL, type.identifier as CFString, 1, nil) else {
            throw UserFacingError(message: "That picture couldn't be saved.")
        }
        var writeOptions: [CFString: Any] = [:]
        if !asPNG { writeOptions[kCGImageDestinationLossyCompressionQuality] = 0.92 }
        CGImageDestinationAddImage(destination, image, writeOptions as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw UserFacingError(message: "That picture couldn't be saved.")
        }
        return destinationURL
    }
}
