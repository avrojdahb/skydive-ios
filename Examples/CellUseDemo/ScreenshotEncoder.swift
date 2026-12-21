import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Compresses portrait iPhone screenshots into readable, low-bandwidth JPEG payloads for DeepSeek Vision.
/// Preserves small-text legibility (~720 px portrait width, 0.82 JPEG quality) while reducing payload size
/// by ~10x compared to full-resolution Retina PNGs. Never writes images to disk.
enum ScreenshotEncoder {
    static let targetMaxWidth = 720
    static let defaultJPEGQuality: CGFloat = 0.82

    /// Resizes (preserving aspect ratio) and JPEG-encodes a CGImage in memory.
    static func encodeJPEG(
        _ image: CGImage,
        maxWidth: Int = targetMaxWidth,
        quality: CGFloat = defaultJPEGQuality
    ) -> (data: Data, mimeType: String, width: Int, height: Int)? {
        let sourceWidth = image.width
        let sourceHeight = image.height
        guard sourceWidth > 0, sourceHeight > 0 else { return nil }

        let targetImage: CGImage
        let outWidth: Int
        let outHeight: Int

        if sourceWidth > maxWidth {
            let scale = Double(maxWidth) / Double(sourceWidth)
            outWidth = maxWidth
            outHeight = max(2, 2 * Int((Double(sourceHeight) * scale / 2.0).rounded()))
            guard let context = CGContext(
                data: nil,
                width: outWidth,
                height: outHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else {
                return nil
            }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: outWidth, height: outHeight))
            guard let resized = context.makeImage() else { return nil }
            targetImage = resized
        } else {
            targetImage = image
            outWidth = sourceWidth
            outHeight = sourceHeight
        }

        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(dest, targetImage, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (mutable as Data, "image/jpeg", outWidth, outHeight)
    }

    /// Re-encodes an existing PNG `Data` buffer into compressed JPEG (falls back to original PNG on failure).
    static func compressPNGData(
        _ pngData: Data,
        maxWidth: Int = targetMaxWidth,
        quality: CGFloat = defaultJPEGQuality
    ) -> (data: Data, mimeType: String) {
        guard let source = CGImageSourceCreateWithData(pngData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let encoded = encodeJPEG(cgImage, maxWidth: maxWidth, quality: quality) else {
            return (pngData, "image/png")
        }
        return (encoded.data, encoded.mimeType)
    }
}
