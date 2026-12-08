import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

/// Real synthetic rasters for tests that cross the static-photo preparation boundary.
enum SyntheticPhotoFixture {
  static func write(
    to file: URL, type: UTType = .png, seed: Int = 1,
    width: Int = 16, height: Int = 8, metadata: Bool = false
  ) throws {
    let context = try #require(
      unsafe CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: CGFloat(seed % 7) / 7, green: 0.5, blue: 0.75, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let destination = try #require(
      CGImageDestinationCreateWithURL(file as CFURL, type.identifier as CFString, 1, nil))
    let properties: [CFString: Any] =
      metadata
      ? [
        kCGImagePropertyGPSDictionary: [
          kCGImagePropertyGPSLatitude: 1.0, kCGImagePropertyGPSLatitudeRef: "N",
        ],
        kCGImagePropertyExifDictionary: [
          kCGImagePropertyExifDateTimeOriginal: "2000:01:01 00:00:00"
        ],
      ] : [:]
    CGImageDestinationAddImage(
      destination, try #require(context.makeImage()), properties as CFDictionary)
    try #require(CGImageDestinationFinalize(destination))
  }
}
