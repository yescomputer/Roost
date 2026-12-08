import CoreGraphics
public import Foundation
import ImageIO
public import RoostDomain
import UniformTypeIdentifiers

/// Local static-photo preparation policy. These budgets do not describe X's image limits.
public enum ProfilePhotoPreparation {
  public static let maximumPreparedBytes = 5_000_000
  public static func crop(
    _ source: PhotoEditSource, slot: ProfileImageSlot,
    horizontal: Double, vertical: Double, zoom: Double
  ) throws -> MediaPhotoCrop {
    guard (0...1).contains(horizontal), (0...1).contains(vertical), (1...4).contains(zoom)
    else { throw MediaEditError.invalidSelection }
    let aspect = slot == .avatar ? 1.0 : 3.0
    let sourceAspect = Double(source.width) / Double(source.height)
    let width = min(1, aspect / sourceAspect) / zoom
    let height = min(1, sourceAspect / aspect) / zoom
    return MediaPhotoCrop(
      x: horizontal * (1 - width), y: vertical * (1 - height),
      width: width, height: height, sourceWidth: source.width, sourceHeight: source.height,
      sourceOrientation: source.orientation)
  }
  /// One decode of the original, the crop and scale in memory, and one metadata-free PNG
  /// encode; nothing intermediate is written or read back.
  public static func prepare(
    _ file: URL, mediaType: String, source: PhotoEditSource,
    crop: MediaPhotoCrop, directory: URL, slot: ProfileImageSlot = .avatar
  ) throws -> URL {
    let image = try pixels(
      file, mediaType: mediaType, source: source, crop: crop, slot: slot,
      maximumSide: ChoiceImageUploadPreparation.maximumPixelSize)
    let data = try ChoiceImageUploadPreparation.encodePNG(
      image, maximumBytes: maximumPreparedBytes)
    return try ChoiceImageUploadPreparation.write(data, in: directory)
  }

  /// The crop on an exact integer grid (an avatar square, a banner 3:1), scaled so its longer
  /// side is at most `maximumSide`.
  static func pixels(
    _ file: URL, mediaType: String, source: PhotoEditSource,
    crop: MediaPhotoCrop, slot: ProfileImageSlot, maximumSide: Int
  ) throws -> CGImage {
    let edit = DraftMediaEdit(sourceSHA256: source.sha256, operation: .photoCrop(crop))
    let selected = try PhotoUploadPreparation.croppedPixels(file, mediaType: mediaType, edit: edit)
    // Outward rounding in the general cropper can add one pixel. Finish on an integer grid
    // so an avatar stays square and a banner stays exactly 3:1.
    let ratio = slot == .avatar ? 1 : 3
    let height = min(selected.height, selected.width / ratio)
    let width = height * ratio
    guard height > 0,
      let exact = selected.cropping(
        to: CGRect(
          x: (selected.width - width) / 2, y: (selected.height - height) / 2, width: width,
          height: height))
    else { throw PhotoPreparationError.unreadableImage }
    let outputHeight = min(height, maximumSide / ratio)
    let outputWidth = outputHeight * ratio
    if slot == .banner, outputWidth < 200 || outputHeight < 100 {
      throw PhotoPreparationError.unreadableImage
    }
    guard outputHeight > 0 else { throw PhotoPreparationError.unreadableImage }
    if outputHeight == height { return exact }
    return try scaled(exact, width: outputWidth, height: outputHeight)
  }

  static func scaled(_ image: CGImage, width: Int, height: Int) throws -> CGImage {
    guard
      let context = unsafe CGContext(
        data: nil, width: width, height: height,
        bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { throw PhotoPreparationError.unreadableImage }
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    guard let result = context.makeImage() else { throw PhotoPreparationError.unreadableImage }
    return result
  }
  public static func validate(_ file: URL, slot: ProfileImageSlot = .avatar) throws {
    let attributes = try file.resourceValues(forKeys: [
      .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
    ])
    guard file.isFileURL, attributes.isRegularFile == true, attributes.isSymbolicLink != true,
      let size = attributes.fileSize, (1...maximumPreparedBytes).contains(size),
      let source = CGImageSourceCreateWithURL(file as CFURL, nil),
      CGImageSourceGetType(source) as String? == UTType.png.identifier,
      CGImageSourceGetStatus(source) == .statusComplete, CGImageSourceGetCount(source) == 1,
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int,
      (1...1254).contains(width), (1...1254).contains(height)
    else { throw PhotoPreparationError.unreadableImage }
    if slot == .banner, width < 200 || height < 100 { throw PhotoPreparationError.unreadableImage }
  }
}
