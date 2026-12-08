#if DEBUG && canImport(UIKit)
  import CoreGraphics
  import Foundation
  import ImageIO
  import UniformTypeIdentifiers

  enum SyntheticBannerPhoto {
    static var bytes: Data? {
      guard
        let context = unsafe CGContext(
          data: nil, width: 1200, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
          space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return nil }
      context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.7, alpha: 1))
      context.fill(CGRect(x: 0, y: 0, width: 1200, height: 400))
      let bytes = NSMutableData()
      guard let image = context.makeImage(),
        let destination = CGImageDestinationCreateWithData(
          bytes, UTType.png.identifier as CFString, 1, nil)
      else { return nil }
      CGImageDestinationAddImage(destination, image, nil)
      return CGImageDestinationFinalize(destination) ? bytes as Data : nil
    }
  }
#endif
