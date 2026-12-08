public import CoreGraphics
public import Foundation
import ImageIO
public import RoostDomain

/// Structured `@concurrent` entrypoints for off-main-actor media decoding, inspection,
/// and upload preparation. Runs on the cooperative thread pool while inheriting structured
/// task cancellation, replacing detached tasks in UI code.
public enum MediaBackgroundWork {
  @concurrent public static func run<T: Sendable>(
    _ work: @Sendable () throws -> T
  ) async throws -> T {
    try Task.checkCancellation()
    return try work()
  }

  @concurrent public static func runAsync<T: Sendable>(
    _ work: @Sendable () async throws -> T
  ) async throws -> T {
    try Task.checkCancellation()
    return try await work()
  }

  @concurrent public static func inspectPhotoForEditing(
    _ file: URL, mediaType: String
  ) async throws -> PhotoEditSource {
    try Task.checkCancellation()
    return try PhotoUploadPreparation.inspectForEditing(file, mediaType: mediaType)
  }

  /// A small upright preview of a local photo, or of a GIF's first frame, decoded straight
  /// from the file at the requested size: no hashing, full-size raster or whole-file read.
  @concurrent public static func thumbnail(
    _ file: URL, maximumDimension: Int = 256, limits: ImageLimits = ImageLimits()
  ) async throws -> CGImage {
    try Task.checkCancellation()
    guard let count = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
      count > 0, count <= limits.maximumEncodedBytes,
      let source = CGImageSourceCreateWithURL(
        file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
      let image = CGImageSourceCreateThumbnailAtIndex(
        source, PhotoUploadPreparation.primaryImageIndex(source) ?? 0,
        [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceThumbnailMaxPixelSize: max(1, maximumDimension),
          kCGImageSourceShouldCacheImmediately: true,
          kCGImageSourceShouldAllowFloat: false,
        ] as CFDictionary)
    else { throw ImageLoadError.oversizedImage }
    try Task.checkCancellation()
    return image
  }

  /// Applying an edit checks its parameters against the original's metadata only; the one
  /// export happens when the post is published.
  @concurrent public static func validateMediaEdit(
    file: URL, contentType: String?, edit: DraftMediaEdit
  ) async throws {
    try Task.checkCancellation()
    guard edit.isValid(for: contentType) else { throw MediaEditError.invalidSelection }
    if contentType?.hasPrefix("video/") == true {
      try await VideoUploadPreparation.validateTrim(file, edit: edit)
    } else {
      try PhotoUploadPreparation.validateCrop(file, mediaType: contentType ?? "", edit: edit)
    }
  }
}
