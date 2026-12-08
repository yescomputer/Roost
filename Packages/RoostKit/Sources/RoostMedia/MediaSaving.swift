public import Foundation
import ImageIO
public import RoostDomain
import UniformTypeIdentifiers

/// What a saved file becomes in Photos. A GIF keeps its product meaning, but the file is the MP4
/// X delivers it as (MEDIA-05), so Photos keeps it as a video.
public enum MediaSaveKind: String, Sendable, Equatable { case photo, video }

/// A selection must belong to the captured media's current file or HLS variants.
public enum MediaDownloadSelection: Sendable, Hashable {
  case best
  case video(URL)
}

public enum MediaSaveUnavailable: Error, Sendable, Equatable {
  /// No supported direct file or HLS variant was provided.
  case noDirectFile
  case unsupportedMedia
}

public struct MediaSavePlan: Sendable, Equatable {
  public let url: URL
  public let kind: MediaSaveKind
  public let semanticKind: MediaKind
  public let maximumBytes: Int64
  public var container: VideoContainer = .unknown
}

public enum MediaSavePlanner {
  /// Media writes stream to disk without an application byte quota. Other users of the
  /// downloader can still provide their own explicit resource budgets.
  public static let maximumImageBytes = Int64.max
  public static let maximumVideoBytes = Int64.max

  /// A photo uses its original-size variant. Video saving prefers a direct MP4, with HLS
  /// export available when no MP4 exists or the person explicitly selects a playlist.
  public static func videoOptions(_ media: Media) -> [VideoCandidate] {
    guard media.kind == .video || media.kind == .animatedGIF else { return [] }
    var seen = Set<URL>()
    return VideoPlanner.sorted(media.variants.map { VideoCandidate(variant: $0) }).filter {
      [.mp4, .hls].contains($0.container) && (try? MediaURL.validate($0.variant.url)) != nil
        && seen.insert($0.variant.url).inserted
    }
  }

  public static func plan(_ media: Media, selection: MediaDownloadSelection = .best)
    -> Result<MediaSavePlan, MediaSaveUnavailable>
  {
    switch media.kind {
    case .image:
      guard selection == .best else { return .failure(.unsupportedMedia) }
      // Direct message images need the account's credentials; saving never sends them.
      guard let url = media.previewURL, let resource = try? ImageVariantResolver.resolve(url),
        resource.family != .directMessage, let candidate = resource.candidate(for: .original)
      else { return .failure(.unsupportedMedia) }
      return .success(
        MediaSavePlan(
          url: candidate.url, kind: .photo, semanticKind: .image, maximumBytes: maximumImageBytes))
    case .video, .animatedGIF:
      if case .video(let url) = selection {
        guard let option = videoOptions(media).first(where: { $0.variant.url == url }) else {
          return .failure(.noDirectFile)
        }
        return .success(
          MediaSavePlan(
            url: url, kind: .video, semanticKind: media.kind, maximumBytes: maximumVideoBytes,
            container: option.container))
      }
      switch VideoPlanner.download(
        media.variants.map { VideoCandidate(variant: $0) }, kind: media.kind)
      {
      case .file(let url, let container, let kind):
        return .success(
          MediaSavePlan(
            url: url, kind: .video, semanticKind: kind, maximumBytes: maximumVideoBytes,
            container: container)
        )
      case .unavailable(.noDirectVideo): return .failure(.noDirectFile)
      case .unavailable(.unsupportedMedia): return .failure(.unsupportedMedia)
      }
    case .unknown: return .failure(.unsupportedMedia)
    }
  }
}

public enum MediaFileCheckError: Error, Sendable, Equatable { case notAVideo, notAnImage }

/// A downloaded file judged by its own bytes, never by its URL or Content-Type: a playlist or an
/// error page saved under a video URL is refused.
public struct CheckedMediaFile: Sendable, Equatable {
  public let url: URL
  public let kind: MediaSaveKind
  public let fileExtension: String
}

public enum MediaFileCheck {
  private static let photoTypes: [UTType] = [.jpeg, .png, .gif, .heic, .webP]

  /// Checks `file` and moves it to a name with the extension its content calls for, since Photos
  /// reads the resource type from it. A WebP image is re-encoded as JPEG for Photos.
  public static func check(_ file: URL, as kind: MediaSaveKind) throws -> CheckedMediaFile {
    let directory = file.deletingLastPathComponent()
    switch kind {
    case .video:
      let handle = try FileHandle(forReadingFrom: file)
      defer { try? handle.close() }
      let header = try handle.read(upToCount: 12) ?? Data()
      // An ISO base media file starts with a box of type "ftyp"; "qt  " brands QuickTime.
      guard header.count == 12, header[4..<8].elementsEqual("ftyp".utf8) else {
        throw MediaFileCheckError.notAVideo
      }
      let fileExtension = header[8..<12].elementsEqual("qt  ".utf8) ? "mov" : "mp4"
      let named = directory.appendingPathComponent("media." + fileExtension)
      try FileManager.default.moveItem(at: file, to: named)
      return CheckedMediaFile(url: named, kind: .video, fileExtension: fileExtension)
    case .photo:
      guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
        CGImageSourceGetStatus(source) == .statusComplete, CGImageSourceGetCount(source) > 0,
        let identifier = CGImageSourceGetType(source) as String?,
        let type = UTType(identifier), photoTypes.contains(type)
      else { throw MediaFileCheckError.notAnImage }
      if type == .webP {
        let named = directory.appendingPathComponent("media.jpg")
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
          let destination = CGImageDestinationCreateWithURL(
            named as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw MediaFileCheckError.notAnImage }
        CGImageDestinationAddImage(
          destination, image, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
          throw MediaFileCheckError.notAnImage
        }
        try? FileManager.default.removeItem(at: file)
        return CheckedMediaFile(url: named, kind: .photo, fileExtension: "jpg")
      }
      let fileExtension = type.preferredFilenameExtension ?? "jpg"
      let named = directory.appendingPathComponent("media." + fileExtension)
      try FileManager.default.moveItem(at: file, to: named)
      return CheckedMediaFile(url: named, kind: .photo, fileExtension: fileExtension)
    }
  }
}
