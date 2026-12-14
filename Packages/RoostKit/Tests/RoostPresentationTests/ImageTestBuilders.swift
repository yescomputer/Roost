import CoreGraphics
import Foundation
import RoostMedia
import Testing

/// A `width`×`height` RGBA bitmap, painted wholly by `fill` when given and transparent otherwise.
/// A `bytesPerRow` of 0 lets Core Graphics choose the row length.
func filledImage(
  width: Int, height: Int, bytesPerRow: Int = 0,
  space: CGColorSpace = CGColorSpaceCreateDeviceRGB(), fill: ((CGContext) -> Void)? = nil
) throws -> CGImage {
  let context = try #require(
    unsafe CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
  if let fill {
    fill(context)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
  }
  return try #require(context.makeImage())
}

/// `image` as a network load of `url`, decoded at its own size.
func loadedImage(
  _ image: CGImage, url: String, quality: ImageQuality = .small, stale: Bool = false
) throws -> LoadedImage {
  LoadedImage(
    decoded: try DecodedImage(
      image: image, sourceWidth: image.width, sourceHeight: image.height,
      requestedMaximumDimension: max(image.width, image.height)),
    candidate: ImageCandidate(url: try #require(URL(string: url)), quality: quality),
    source: .network, isStale: stale)
}
