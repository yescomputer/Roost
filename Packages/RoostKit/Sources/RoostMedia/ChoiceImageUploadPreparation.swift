public import Foundation
import ImageIO
import RoostIdentity
import UniformTypeIdentifiers

public struct PreparedChoiceImageUpload: Sendable, Equatable {
  public let file: URL
  public let byteCount: Int
  public let sha256: String
}

/// Conservative local preparation budget, independent of X's maximum capabilities.
public enum ChoiceImageUploadPreparation {
  public static let maximumSourceBytes = 64 * 1024 * 1024
  public static let maximumPixelSize = 1254
  public static let maximumPreparedBytes = 5_000_000
  public static let mediaType = "image/png"
  public static let category = "card_image"

  /// Checks that a picked file can become a choice image from its metadata alone: type, size,
  /// a complete primary image and its pixel dimensions. The PNG is made once, on publishing.
  public static func validateSource(_ file: URL, mediaType: String?) throws {
    try Task.checkCancellation()
    guard let mediaType,
      ["image/png", "image/jpeg", "image/heic", "image/heif"].contains(mediaType),
      let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
      let bytes = attributes[.size] as? NSNumber,
      bytes.int64Value > 0, bytes.int64Value <= Int64(maximumSourceBytes),
      let source = CGImageSourceCreateWithURL(
        file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
      CGImageSourceGetStatus(source) == .statusComplete,
      let index = PhotoUploadPreparation.primaryImageIndex(source),
      let identifier = CGImageSourceGetType(source) as String?,
      [
        UTType.png.identifier, UTType.jpeg.identifier, UTType.heic.identifier,
        UTType.heif.identifier,
      ].contains(identifier),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int,
      width > 0, height > 0, width <= 65_536, height <= 65_536,
      CGImageSourceGetStatusAtIndex(source, index) == .statusComplete
    else { throw PhotoPreparationError.unreadableImage }
  }

  public static func prepare(_ file: URL, mediaType: String?, directory: URL) throws
    -> PreparedChoiceImageUpload
  {
    try Task.checkCancellation()
    guard let mediaType,
      ["image/png", "image/jpeg", "image/heic", "image/heif"].contains(mediaType),
      let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
      let bytes = attributes[.size] as? NSNumber,
      bytes.int64Value > 0, bytes.int64Value <= Int64(maximumSourceBytes),
      let source = CGImageSourceCreateWithURL(
        file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
      CGImageSourceGetStatus(source) == .statusComplete,
      let index = PhotoUploadPreparation.primaryImageIndex(source),
      let identifier = CGImageSourceGetType(source) as String?,
      [
        UTType.png.identifier, UTType.jpeg.identifier, UTType.heic.identifier,
        UTType.heif.identifier,
      ].contains(identifier),
      let image = CGImageSourceCreateThumbnailAtIndex(
        source, index,
        [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
          kCGImageSourceShouldAllowFloat: false,
        ] as CFDictionary)
    else { throw PhotoPreparationError.unreadableImage }
    try Task.checkCancellation()
    // Decode oriented pixels and encode fresh PNG once, in memory. No EXIF/GPS or animation
    // metadata is copied; the bytes written are the bytes hashed.
    let data = try encodePNG(image, maximumBytes: maximumPreparedBytes)
    try Task.checkCancellation()
    let output = try write(data, in: directory)
    return PreparedChoiceImageUpload(
      file: output, byteCount: data.count,
      sha256: data.sha256Hex)
  }

  /// One metadata-free PNG of fresh pixels, within a byte budget.
  static func encodePNG(_ image: CGImage, maximumBytes: Int) throws -> Data {
    let bytes = CFDataCreateMutable(nil, 0)
    guard let bytes,
      let destination = CGImageDestinationCreateWithData(
        bytes, UTType.png.identifier as CFString, 1, nil)
    else { throw PhotoPreparationError.storageFailed }
    CGImageDestinationAddImage(destination, image, [:] as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { throw PhotoPreparationError.storageFailed }
    let data = bytes as Data
    guard !data.isEmpty, data.count <= maximumBytes else {
      throw PhotoPreparationError.storageFailed
    }
    return data
  }

  /// Writes prepared bytes to a new file in `directory` and returns it.
  static func write(_ data: Data, in directory: URL) throws -> URL {
    let output = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("png")
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try data.write(to: output)
    } catch {
      try? FileManager.default.removeItem(at: output)
      throw PhotoPreparationError.storageFailed
    }
    return output
  }
}
