import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

/// JPEGs that iOS decodes for the core, since it also knows HEIC, video and PDF:
/// small ones for thumbnails, and pages of documents. Made in memory. Nil if iOS can't decode the source.
enum Previews {
  static let side = 512
  /// Longest side of a page. The core makes photos no larger than this either.
  private static let pageSide = 3000
  /// A page rendered from a PDF has no noise, so it stays readable when smaller.
  static let pdfPageSide = 2200

  static func ofPhoto(_ photo: Data) -> Data? {
    decode(photo, side: side).flatMap { jpeg($0) }
  }

  /// A photo of a document, for the core to find the page in. Without metadata
  /// such as the place.
  static func ofDocument(_ photo: Data) -> Data? {
    decode(photo, side: pageSide).flatMap { jpeg($0, quality: 0.95) }
  }

  /// A page of a PDF, with what was filled in or written on it.
  static func ofPdfPage(_ page: PDFPage, side: Int = pdfPageSide) -> Data? {
    drawPdfPage(size: page.bounds(for: .cropBox).size, rotation: page.rotation, side: side) {
      page.draw(with: .cropBox, to: $0)
    }
  }

  /// The same without PDFKit, and so without what was filled in.
  static func ofPdfPage(_ page: CGPDFPage, side: Int) -> Data? {
    let box = page.getBoxRect(.cropBox)
    let rotation = Int(page.rotationAngle)
    let isTurned = rotation % 180 != 0
    let shown = CGRect(
      x: 0, y: 0, width: isTurned ? box.height : box.width,
      height: isTurned ? box.width : box.height)
    return drawPdfPage(size: box.size, rotation: rotation, side: side) {
      $0.concatenate(
        page.getDrawingTransform(.cropBox, rect: shown, rotate: 0, preserveAspectRatio: true))
      $0.clip(to: box)
      $0.drawPDFPage(page)
    }
  }

  private static func drawPdfPage(
    size: CGSize, rotation: Int, side: Int, draw: (CGContext) -> Void
  ) -> Data? {
    var size = size
    if rotation % 180 != 0 { size = CGSize(width: size.height, height: size.width) }
    guard size.width > 0, size.height > 0, side > 0 else { return nil }
    let scale = CGFloat(side) / max(size.width, size.height)
    guard
      let context = CGContext(
        data: nil, width: max(1, Int(size.width * scale)), height: max(1, Int(size.height * scale)),
        bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    // PDFs don't paint the paper.
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
    context.scaleBy(x: scale, y: scale)
    draw(context)
    return context.makeImage().flatMap { jpeg($0, quality: 0.9) }
  }

  private static func decode(_ photo: Data, side: Int) -> CGImage? {
    let noCache = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithData(photo as CFData, noCache) else { return nil }
    let options =
      [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: side,
      ] as [CFString: Any]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
  }

  static func jpeg(_ image: CGImage, quality: Double = 0.85) -> Data? {
    let out = NSMutableData()
    let type = UTType.jpeg.identifier as CFString
    guard let target = CGImageDestinationCreateWithData(out, type, 1, nil) else { return nil }
    let options = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
    CGImageDestinationAddImage(target, image, options)
    return CGImageDestinationFinalize(target) ? out as Data : nil
  }
}
