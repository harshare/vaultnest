import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Small JPEGs for thumbnails, which iOS decodes for the core: it also knows
/// HEIC and video. Made in memory. Nil if iOS can't decode the source.
enum Previews {
  static let side = 512

  static func ofPhoto(_ photo: Data) -> Data? {
    let noCache = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithData(photo as CFData, noCache) else { return nil }
    let options =
      [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: side,
      ] as [CFString: Any]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).flatMap(jpeg)
  }

  static func jpeg(_ image: CGImage) -> Data? {
    let out = NSMutableData()
    let type = UTType.jpeg.identifier as CFString
    guard let target = CGImageDestinationCreateWithData(out, type, 1, nil) else { return nil }
    let quality = [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary
    CGImageDestinationAddImage(target, image, quality)
    return CGImageDestinationFinalize(target) ? out as Data : nil
  }
}
