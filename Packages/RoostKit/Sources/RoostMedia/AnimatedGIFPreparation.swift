public import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum GIFPreparationError: Error, Sendable, Equatable {
  case invalidPolicy, unreadableSource, notAnimatedGIF, resourceLimit, storageFailed
}

public struct PreparedGIFUpload: Sendable, Equatable {
  public let file: URL
  public let byteCount: Int
  public let frameCount: Int
  public var mediaType: String { "image/gif" }
}

/// Copies and validates GIF bytes without changing animation timing or silently converting to
/// a static image. Limits are local resource policy; this does not enable GIF publishing.
public enum AnimatedGIFPreparation {
  @concurrent
  public static func prepare(
    _ source: URL, directory: URL, maximumBytes: Int = 64 * 1024 * 1024,
    maximumFrames: Int = 500, maximumDimension: Int = 4096
  ) async throws -> PreparedGIFUpload {
    guard maximumBytes > 0, maximumFrames >= 2, maximumDimension > 0 else {
      throw GIFPreparationError.invalidPolicy
    }
    try Task.checkCancellation()
    guard source.isFileURL, directory.isFileURL else { throw GIFPreparationError.unreadableSource }
    let values: URLResourceValues
    do { values = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) } catch {
      throw GIFPreparationError.unreadableSource
    }
    guard values.isRegularFile == true, let size = values.fileSize, size > 0 else {
      throw GIFPreparationError.unreadableSource
    }
    guard size <= maximumBytes else { throw GIFPreparationError.resourceLimit }
    // Inspect the source before copying anything: the type, frame count and every frame's
    // stated size come from metadata, and only the first frame is decoded.
    guard
      let image = CGImageSourceCreateWithURL(
        source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
      CGImageSourceGetType(image) as String? == UTType.gif.identifier,
      CGImageSourceGetStatus(image) == .statusComplete
    else { throw GIFPreparationError.notAnimatedGIF }
    let frames = CGImageSourceGetCount(image)
    guard frames >= 2 else { throw GIFPreparationError.notAnimatedGIF }
    guard frames <= maximumFrames else { throw GIFPreparationError.resourceLimit }
    for index in 0..<frames {
      try Task.checkCancellation()
      guard
        let properties = CGImageSourceCopyPropertiesAtIndex(image, index, nil) as? [CFString: Any],
        let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
        let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
        width.intValue > 0, height.intValue > 0,
        width.intValue <= maximumDimension, height.intValue <= maximumDimension
      else { throw GIFPreparationError.resourceLimit }
    }
    let decoded = autoreleasepool {
      CGImageSourceCreateThumbnailAtIndex(
        image, 0,
        [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceThumbnailMaxPixelSize: 64,
          kCGImageSourceShouldCache: false,
        ] as CFDictionary) != nil
    }
    guard decoded, CGImageSourceGetStatusAtIndex(image, 0) == .statusComplete else {
      throw GIFPreparationError.notAnimatedGIF
    }
    try Task.checkCancellation()
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    } catch {
      throw GIFPreparationError.storageFailed
    }
    let copy = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("gif")
    var completed = false
    defer { if !completed { try? FileManager.default.removeItem(at: copy) } }
    // One file-system copy (a clone on APFS) of the bytes just inspected.
    do { try FileManager.default.copyItem(at: source, to: copy) } catch {
      throw GIFPreparationError.storageFailed
    }
    guard (try? copy.resourceValues(forKeys: [.fileSizeKey]).fileSize) == size else {
      throw GIFPreparationError.unreadableSource
    }
    completed = true
    return PreparedGIFUpload(file: copy, byteCount: size, frameCount: frames)
  }
}
