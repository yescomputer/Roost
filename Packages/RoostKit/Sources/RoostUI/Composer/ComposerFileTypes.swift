import Foundation
import UniformTypeIdentifiers

/// The Files picker accepts the same source formats as the existing media preparation path.
/// MIME types are explicit: generic image/movie types never widen publishing capabilities.
nonisolated enum ComposerFileTypes {
  static let allowedContentTypes: [UTType] = [
    .png, .jpeg, .heic, .heif, .gif, .mpeg4Movie, .quickTimeMovie,
  ]

  static let choiceImageContentTypes: [UTType] = [.png, .jpeg, .heic, .heif]

  static func contentType(for url: URL) -> String? {
    switch url.pathExtension.lowercased() {
    case "png": "image/png"
    case "jpg", "jpeg", "jpe": "image/jpeg"
    case "heic": "image/heic"
    case "heif": "image/heif"
    case "gif": "image/gif"
    case "mp4": "video/mp4"
    case "mov", "qt": "video/quicktime"
    default: nil
    }
  }
}
