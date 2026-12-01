import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// An image the person attaches to a message, made into one every model takes
/// before it leaves this Mac: PNG, JPEG, GIF or WebP, upright, at most
/// `maximumPixels` on its longer side and at most `maximumBytes` long.
/// Providers refuse larger ones (Anthropic stops at 5 MB of base64, and every
/// provider scales down past about 2,000 pixels anyway), so a Retina
/// screenshot would otherwise fail the turn on whichever machine runs it.
enum MessageImage {
    static let maximumPixels = 2_000
    /// 3 MiB, about 4.2 MB once a runtime puts it in a request as base64.
    static let maximumBytes = 3 << 20
    /// Smaller than this, a picture no longer shows what it was sent for.
    private static let minimumPixels = 400

    struct Prepared: Equatable, Sendable {
        let data: Data
        let mimeType: String
        let fileName: String
    }

    /// The image as models take it, unchanged when it already fits; nil when
    /// the data is not an image ImageIO can read.
    static func prepare(_ data: Data, fileName: String) -> Prepared? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
              let identifier = CGImageSourceGetType(source), let type = UTType(identifier as String) else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        guard let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let longest = max(width, height)
        if let mimeType = inlineMimeType(type), orientation == 1, longest <= maximumPixels, data.count <= maximumBytes {
            return Prepared(data: data, mimeType: mimeType, fileName: fileName)
        }
        // A screenshot or drawing stays PNG, sharp and with its transparency,
        // while it fits; a photo, or a PNG too heavy to fit, becomes JPEG.
        let keepsPNG = type.conforms(to: .png) || type.conforms(to: .gif) || properties[kCGImagePropertyHasAlpha] as? Bool == true
        var size = min(longest, maximumPixels)
        while true {
            let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                           kCGImageSourceCreateThumbnailWithTransform: true,
                           kCGImageSourceShouldCacheImmediately: true,
                           kCGImageSourceThumbnailMaxPixelSize: size] as CFDictionary
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
            if keepsPNG, let png = encode(image, as: .png, quality: nil), png.count <= maximumBytes {
                return Prepared(data: png, mimeType: "image/png", fileName: renamed(fileName, to: .png))
            }
            let opaque = flattened(image) ?? image
            for quality in [0.9, 0.8, 0.7] {
                if let jpeg = encode(opaque, as: .jpeg, quality: quality), jpeg.count <= maximumBytes {
                    return Prepared(data: jpeg, mimeType: "image/jpeg", fileName: renamed(fileName, to: .jpeg))
                }
            }
            guard size > minimumPixels else { return nil }
            size = max(minimumPixels, size * 3 / 4)
        }
    }

    /// The types every provider takes inline.
    private static func inlineMimeType(_ type: UTType) -> String? {
        if type.conforms(to: .png) { return "image/png" }
        if type.conforms(to: .jpeg) { return "image/jpeg" }
        if type.conforms(to: .gif) { return "image/gif" }
        if type.conforms(to: .webP) { return "image/webp" }
        return nil
    }

    private static func encode(_ image: CGImage, as type: UTType, quality: Double?) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else { return nil }
        let options = quality.map { [kCGImageDestinationLossyCompressionQuality: $0] as CFDictionary }
        CGImageDestinationAddImage(destination, image, options)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    /// JPEG has no transparency: what was see-through becomes white, as it
    /// looked on the page, rather than black.
    private static func flattened(_ image: CGImage) -> CGImage? {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return image
        default: break
        }
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(bounds)
        context.draw(image, in: bounds)
        return context.makeImage()
    }

    private static func renamed(_ fileName: String, to type: UTType) -> String {
        let base = (fileName as NSString).deletingPathExtension
        return (base.isEmpty ? "Image" : base) + "." + (type.preferredFilenameExtension ?? "png")
    }
}
