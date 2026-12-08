import CoreGraphics
public import Foundation
import ImageIO
public import RoostDomain
import UniformTypeIdentifiers

public struct PreparedPhotoUpload: Sendable, Equatable {
  public let file: URL
  public let mediaType: String
}

public enum PhotoPreparationError: Error, Sendable, Equatable {
  case unreadableImage
  case storageFailed
}

/// Every static upload is a preparation copy without capture/location metadata. HEIF/HEIC
/// becomes JPEG; JPEG keeps compressed pixels and PNG keeps alpha. The draft's original is
/// never replaced. The caller removes the preparation directory after the upload.
public enum PhotoUploadPreparation {
  /// Local memory/quality policy, not a claim about X's upload limits. Typical 4032-pixel camera
  /// photos retain their size; larger originals are downsampled before decoding.
  public static let maximumPixelSize = 4096
  public static let maximumSourceBytes = 64 * 1024 * 1024

  public static func requiresConversion(_ mediaType: String?) -> Bool {
    mediaType == "image/heic" || mediaType == "image/heif"
  }

  public static func prepare(
    _ file: URL, mediaType: String, directory: URL, edit: DraftMediaEdit? = nil
  ) throws
    -> PreparedPhotoUpload
  {
    try Task.checkCancellation()
    if let edit {
      return try prepareCrop(file, mediaType: mediaType, edit: edit, directory: directory)
    }
    guard requiresConversion(mediaType) else {
      return try prepareStaticImage(file, mediaType: mediaType, directory: directory)
    }
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
      let size = attributes[.size] as? NSNumber,
      size.int64Value > 0, size.int64Value <= Int64(maximumSourceBytes),
      let source = CGImageSourceCreateWithURL(
        file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
      CGImageSourceGetStatus(source) == .statusComplete,
      let index = primaryImageIndex(source),
      let identifier = CGImageSourceGetType(source) as String?,
      identifier == UTType.heic.identifier || identifier == UTType.heif.identifier,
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
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    } catch { throw PhotoPreparationError.storageFailed }
    let output = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("jpg")
    var completed = false
    defer { if !completed { try? FileManager.default.removeItem(at: output) } }
    guard
      let destination = CGImageDestinationCreateWithURL(
        output as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
    else { throw PhotoPreparationError.storageFailed }
    // Add decoded pixels, not the source's EXIF/GPS or auxiliary images. Orientation has already
    // been applied by ImageIO, so the output needs no rotation tag.
    CGImageDestinationAddImage(
      destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
    guard CGImageDestinationFinalize(destination) else {
      throw PhotoPreparationError.storageFailed
    }
    try Task.checkCancellation()
    completed = true
    return PreparedPhotoUpload(file: output, mediaType: "image/jpeg")
  }

  private static func prepareStaticImage(_ file: URL, mediaType: String, directory: URL) throws
    -> PreparedPhotoUpload
  {
    let png = mediaType == "image/png"
    let type = png ? UTType.png : .jpeg
    guard ["image/png", "image/jpeg"].contains(mediaType), file.isFileURL,
      let attributes = try? file.resourceValues(forKeys: [
        .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
      ]), attributes.isRegularFile == true, attributes.isSymbolicLink != true,
      let size = attributes.fileSize, (1...maximumSourceBytes).contains(size),
      let source = CGImageSourceCreateWithURL(
        file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
      CGImageSourceGetStatus(source) == .statusComplete,
      let index = primaryImageIndex(source),
      CGImageSourceGetType(source) as String? == type.identifier,
      let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int,
      (1...65_536).contains(width), (1...65_536).contains(height)
    else { throw PhotoPreparationError.unreadableImage }
    let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
    guard (1...8).contains(orientation) else { throw PhotoPreparationError.unreadableImage }
    try Task.checkCancellation()
    guard directory.isFileURL else { throw PhotoPreparationError.storageFailed }
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    } catch { throw PhotoPreparationError.storageFailed }
    let output = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(
      png ? "png" : "jpg")
    var completed = false
    defer { if !completed { try? FileManager.default.removeItem(at: output) } }
    guard
      let destination = CGImageDestinationCreateWithURL(
        output as CFURL, type.identifier as CFString, 1, nil)
    else { throw PhotoPreparationError.storageFailed }
    if png {
      // CopyImageSource's metadata replacement can retain PNG eXIf capture tags even when it
      // returns true. Encode pixels with only an orientation tag; keep their color and alpha.
      let image: CGImage?
      if max(width, height) <= maximumPixelSize {
        image = CGImageSourceCreateImageAtIndex(source, index, nil)
      } else {
        image = CGImageSourceCreateThumbnailAtIndex(
          source, index,
          [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: false,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
          ] as CFDictionary)
      }
      guard let image else { throw PhotoPreparationError.unreadableImage }
      CGImageDestinationAddImage(
        destination, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
      guard CGImageDestinationFinalize(destination) else {
        throw PhotoPreparationError.storageFailed
      }
    } else if CGImageSourceGetCount(source) > 1 {
      // A multi-picture JPEG (for example one with a depth or gain-map image) cannot be copied
      // image by image; encode only its primary picture, with just the orientation tag.
      guard let image = CGImageSourceCreateImageAtIndex(source, index, nil) else {
        throw PhotoPreparationError.unreadableImage
      }
      CGImageDestinationAddImage(
        destination, image,
        [
          kCGImagePropertyOrientation: orientation,
          kCGImageDestinationLossyCompressionQuality: 0.95,
        ] as CFDictionary)
      guard CGImageDestinationFinalize(destination) else {
        throw PhotoPreparationError.storageFailed
      }
    } else {
      // Replaces EXIF/IPTC/XMP instead of merging or excluding GPS alone (which leaves MakerNote
      // and custom XMP). Keep just the orientation tag without recompressing the JPEG pixels.
      let metadata = CGImageMetadataCreateMutable()
      guard
        CGImageMetadataRegisterNamespaceForPrefix(
          metadata, kCGImageMetadataNamespaceTIFF, "tiff" as CFString, nil),
        CGImageMetadataSetValueWithPath(
          metadata, nil, "tiff:Orientation" as CFString, NSNumber(value: orientation))
      else { throw PhotoPreparationError.storageFailed }
      guard
        CGImageDestinationCopyImageSource(
          destination, source, [kCGImageDestinationMetadata: metadata] as CFDictionary, nil)
      else { throw PhotoPreparationError.storageFailed }
      // CopyImageSource completes the destination; Finalize must not follow it.
    }
    guard let outputSize = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize,
      (1...maximumSourceBytes).contains(outputSize)
    else { throw PhotoPreparationError.storageFailed }
    try Task.checkCancellation()
    completed = true
    return PreparedPhotoUpload(file: output, mediaType: mediaType)
  }

  /// The picture a viewer shows: a multi-image or spatial HEIC/JPEG container is accepted and
  /// its primary image is used. Several PNG or GIF frames are an animation, not a still photo.
  static func primaryImageIndex(_ source: CGImageSource) -> Int? {
    let count = CGImageSourceGetCount(source)
    guard count >= 1 else { return nil }
    let type = CGImageSourceGetType(source) as String?
    if count > 1, [UTType.png.identifier, UTType.gif.identifier].contains(type) { return nil }
    let primary = CGImageSourceGetPrimaryImageIndex(source)
    return primary < count ? primary : 0
  }
}
