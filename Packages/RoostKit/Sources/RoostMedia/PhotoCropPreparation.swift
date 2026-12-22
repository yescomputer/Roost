public import CoreGraphics
public import Foundation
import ImageIO
public import RoostDomain
import UniformTypeIdentifiers

public struct PhotoEditSource: Sendable, Equatable {
  public let sha256: String
  public let width: Int
  public let height: Int
  public let orientation: Int
  public let previewPNG: Data
}

extension PhotoUploadPreparation {
  /// The preview is upright and bounded. Crop coordinates refer to the original upright
  /// dimensions, so reopening or changing the preview size never shifts the selected pixels.
  public static func inspectForEditing(_ file: URL, mediaType: String) throws -> PhotoEditSource {
    let hash = try MediaEditSource.digest(file, maximumBytes: maximumSourceBytes)
    let source = try editableSource(file, mediaType: mediaType)
    let info = try dimensions(source)
    let preview = try uprightImage(source, maximumSize: 1024)
    let bytes = NSMutableData()
    guard
      let destination = CGImageDestinationCreateWithData(
        bytes, UTType.png.identifier as CFString, 1, nil)
    else { throw PhotoPreparationError.storageFailed }
    CGImageDestinationAddImage(destination, preview, nil)
    guard CGImageDestinationFinalize(destination) else { throw PhotoPreparationError.storageFailed }
    try Task.checkCancellation()
    return PhotoEditSource(
      sha256: hash, width: info.width, height: info.height, orientation: info.orientation,
      previewPNG: bytes as Data)
  }

  /// Checks a crop against the original's metadata without decoding or encoding pixels:
  /// the source is the one the edit names and the selection fits its upright size.
  public static func validateCrop(_ file: URL, mediaType: String, edit: DraftMediaEdit) throws {
    try MediaEditSource.validate(
      edit, file: file, mediaType: mediaType, maximumBytes: maximumSourceBytes)
    guard case .photoCrop(let crop) = edit.operation else { throw MediaEditError.invalidSelection }
    let info = try dimensions(try editableSource(file, mediaType: mediaType))
    guard crop.sourceWidth == info.width, crop.sourceHeight == info.height,
      crop.sourceOrientation == info.orientation
    else { throw MediaEditError.sourceChanged }
    let sideways = (crop.quarterTurns ?? 0) % 2 == 1
    let width = (crop.width * Double(sideways ? info.height : info.width)).rounded(.up)
    let height = (crop.height * Double(sideways ? info.width : info.height)).rounded(.up)
    guard width >= 1, height >= 1 else { throw MediaEditError.invalidSelection }
  }

  /// The selected upright pixels, decoded once from the original and held in memory.
  static func croppedPixels(_ file: URL, mediaType: String, edit: DraftMediaEdit) throws
    -> CGImage
  {
    try MediaEditSource.validate(
      edit, file: file, mediaType: mediaType, maximumBytes: maximumSourceBytes)
    guard case .photoCrop(let crop) = edit.operation else { throw MediaEditError.invalidSelection }
    let source = try editableSource(file, mediaType: mediaType)
    let info = try dimensions(source)
    guard crop.sourceWidth == info.width, crop.sourceHeight == info.height,
      crop.sourceOrientation == info.orientation
    else { throw MediaEditError.sourceChanged }
    let original = try turned(
      uprightImage(source, maximumSize: maximumPixelSize), quarterTurns: crop.quarterTurns ?? 0)
    // Round outward on the prepared pixel grid, after applying source orientation. Integral
    // pixel bounds are shared with the preview instead of using UIImageView point coordinates.
    let left = floor(crop.x * Double(original.width))
    let top = floor(crop.y * Double(original.height))
    let right = min(Double(original.width), ceil((crop.x + crop.width) * Double(original.width)))
    let bottom = min(
      Double(original.height), ceil((crop.y + crop.height) * Double(original.height)))
    guard
      let selected = original.cropping(
        to: CGRect(x: left, y: top, width: right - left, height: bottom - top))
    else { throw MediaEditError.invalidSelection }
    try Task.checkCancellation()
    return selected
  }

  /// The pixels turned clockwise by whole quarter turns; nothing is resampled.
  public static func turned(_ image: CGImage, quarterTurns: Int) throws -> CGImage {
    guard (1...3).contains(quarterTurns) else { return image }
    let width = image.width
    let height = image.height
    let sideways = quarterTurns % 2 == 1
    guard
      let context = unsafe CGContext(
        data: nil, width: sideways ? height : width, height: sideways ? width : height,
        bitsPerComponent: 8, bytesPerRow: (sideways ? height : width) * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { throw PhotoPreparationError.unreadableImage }
    // The context's origin is its bottom left corner.
    let (w, h) = (CGFloat(width), CGFloat(height))
    let turn =
      switch quarterTurns {
      case 1: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w)
      case 2: CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h)
      default: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0)
      }
    context.concatenate(turn)
    context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    guard let pixels = context.makeImage() else { throw PhotoPreparationError.unreadableImage }
    return pixels
  }

  static func prepareCrop(
    _ file: URL, mediaType: String, edit: DraftMediaEdit, directory: URL
  ) throws -> PreparedPhotoUpload {
    let selected = try croppedPixels(file, mediaType: mediaType, edit: edit)
    guard directory.isFileURL else { throw PhotoPreparationError.storageFailed }
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    } catch { throw PhotoPreparationError.storageFailed }
    // PNG preserves alpha. JPEG/HEIF edits become fresh JPEGs. Only decoded pixels are added;
    // source GPS, EXIF, orientation and auxiliary metadata are not copied.
    let png = mediaType == "image/png"
    let output = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(
      png ? "png" : "jpg")
    var completed = false
    defer { if !completed { try? FileManager.default.removeItem(at: output) } }
    guard
      let destination = CGImageDestinationCreateWithURL(
        output as CFURL, (png ? UTType.png : .jpeg).identifier as CFString, 1, nil)
    else { throw PhotoPreparationError.storageFailed }
    CGImageDestinationAddImage(
      destination, selected,
      png ? nil : [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { throw PhotoPreparationError.storageFailed }
    guard
      let size = try output.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]).fileSize,
      size > 0, size <= maximumSourceBytes
    else { throw PhotoPreparationError.storageFailed }
    try Task.checkCancellation()
    completed = true
    return PreparedPhotoUpload(file: output, mediaType: png ? "image/png" : "image/jpeg")
  }

  private static func editableSource(_ file: URL, mediaType: String) throws -> CGImageSource {
    guard
      let expected = [
        "image/png": UTType.png.identifier, "image/jpeg": UTType.jpeg.identifier,
        "image/heic": UTType.heic.identifier, "image/heif": UTType.heif.identifier,
      ][mediaType],
      let source = CGImageSourceCreateWithURL(
        file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
      CGImageSourceGetStatus(source) == .statusComplete,
      PhotoUploadPreparation.primaryImageIndex(source) != nil,
      let type = CGImageSourceGetType(source) as String?,
      type == expected
        || (requiresConversion(mediaType)
          && [UTType.heic.identifier, UTType.heif.identifier].contains(type))
    else { throw PhotoPreparationError.unreadableImage }
    return source
  }

  private static func dimensions(_ source: CGImageSource) throws -> (
    width: Int, height: Int, orientation: Int
  ) {
    let index = PhotoUploadPreparation.primaryImageIndex(source) ?? 0
    guard
      let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int,
      width > 0, height > 0, width <= 65_536, height <= 65_536
    else { throw PhotoPreparationError.unreadableImage }
    let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
    guard (1...8).contains(orientation) else { throw PhotoPreparationError.unreadableImage }
    return orientation >= 5 ? (height, width, orientation) : (width, height, orientation)
  }

  private static func uprightImage(_ source: CGImageSource, maximumSize: Int) throws -> CGImage {
    let info = try dimensions(source)
    guard
      let image = CGImageSourceCreateThumbnailAtIndex(
        source, PhotoUploadPreparation.primaryImageIndex(source) ?? 0,
        [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceThumbnailMaxPixelSize: min(maximumSize, max(info.width, info.height)),
          kCGImageSourceShouldAllowFloat: false,
        ] as CFDictionary)
    else { throw PhotoPreparationError.unreadableImage }
    // Drawing a thumbnail and cropping its backing pixels can differ on iOS HEIF sources.
    // Materialize upright RGBA pixels before selecting a subregion, so preview and export
    // share explicit pixel coordinates. The raster stays within the decoding bound.
    guard
      let context = unsafe CGContext(
        data: nil, width: image.width, height: image.height,
        bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { throw PhotoPreparationError.unreadableImage }
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    guard let pixels = context.makeImage() else { throw PhotoPreparationError.unreadableImage }
    return pixels
  }
}
