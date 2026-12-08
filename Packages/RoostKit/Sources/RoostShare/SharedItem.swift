public import Foundation

/// A file another app shared, copied into its inbox item's own directory.
public struct SharedAttachment: Sendable, Equatable, Codable {
  public let fileName: String
  /// A uniform type identifier, such as public.jpeg.
  public let typeIdentifier: String
  public let byteCount: Int
  public init(fileName: String, typeIdentifier: String, byteCount: Int) {
    self.fileName = fileName
    self.typeIdentifier = typeIdentifier
    self.byteCount = byteCount
  }
}

/// Where a saved share should be handed off when the main app imports it.
/// Shares never post or send automatically; the main app only creates a draft or prefills a reply.
public enum ShareDestination: Sendable, Equatable, Hashable, Codable {
  case draft
  case message(conversationID: String?)

  /// Keeps only a single opaque conversation identifier segment without path separators or controls.
  public static func sanitizedConversationID(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.utf8.count <= 256,
      !trimmed.contains("/"), !trimmed.contains("\\"), trimmed != ".", trimmed != "..",
      !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { return nil }
    return trimmed
  }
}

/// What another app handed to Roost's share sheet. The extension leaves it in the shared inbox
/// without knowing any account; the app turns it into a draft or prefills a message for the
/// account active when the item is imported.
public struct SharedItem: Sendable, Equatable, Identifiable {
  public let id: UUID
  public let createdAt: Date
  public let text: String
  /// An http or https link; other schemes are never kept.
  public let link: URL?
  public let attachments: [SharedAttachment]
  public let destination: ShareDestination
  public init(
    id: UUID, createdAt: Date, text: String, link: URL?, attachments: [SharedAttachment],
    destination: ShareDestination = .draft
  ) {
    self.id = id
    self.createdAt = createdAt
    self.text = text
    self.link = link
    self.attachments = attachments
    self.destination = destination
  }

  /// The draft's text: the shared text, then the link unless the text already contains it.
  public var draftText: String {
    guard let link, !text.contains(link.absoluteString) else { return text }
    return text.isEmpty ? link.absoluteString : text + "\n" + link.absoluteString
  }
}

/// An inbox entry saved by a newer build. It is kept untouched so that build can import it.
public struct UnsupportedSharedItem: Sendable, Equatable {
  public let id: UUID
  public let version: Int
}

public struct SharedItemBatch: Sendable, Equatable {
  /// Oldest first.
  public let items: [SharedItem]
  public let unsupported: [UnsupportedSharedItem]
  /// Entries that could not be read and were removed.
  public let discarded: Int
}

/// The inbox entry format. Version 1 is the only one this build writes and reads.
struct SharedItemManifest: Codable {
  var version: Int
  var createdAt: Date
  var text: String
  var link: URL?
  var attachments: [SharedAttachment]
  /// Optional for backward compatibility with v1 entries written before message handoff existed.
  var destination: ShareDestination? = nil
}

struct SharedItemVersion: Decodable {
  var version: Int
}
