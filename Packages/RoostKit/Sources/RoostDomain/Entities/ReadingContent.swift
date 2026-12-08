public import Foundation
public import RoostIdentity
public import RoostText

public struct ReadingSource: Sendable, Equatable, Codable {
  public let url: URL
  public let label: String
  public init(url: URL, label: String) {
    self.url = url
    self.label = label
  }
}

public enum ArticleReadingStatus: String, Sendable, Codable {
  case full, summary, incomplete, unavailable
}

public struct ArticleBlock: Sendable, Equatable, Codable, Identifiable {
  public enum Kind: String, Sendable, Codable {
    case paragraph, heading, bullet, numbered, quote, code, media, unsupported
  }
  public let id: String
  public let kind: Kind
  public let ordinal: Int?
  public let headingLevel: Int?
  public let text: TextDocument
  public let media: [Media]
  /// Sources remain usable when an ambiguous or malformed decoration cannot be applied.
  public let sources: [ReadingSource]
  /// An embedded X post referenced directly by an article block.
  public let embeddedPost: PostIdentity?
  public init(
    id: String, kind: Kind, text: TextDocument, media: [Media], sources: [ReadingSource],
    ordinal: Int? = nil, headingLevel: Int? = nil, embeddedPost: PostIdentity? = nil
  ) {
    self.id = id
    self.kind = kind
    self.ordinal = ordinal
    self.headingLevel = headingLevel
    self.text = text
    self.media = media
    self.sources = sources
    self.embeddedPost = embeddedPost
  }
}

public struct ArticleBody: Sendable, Equatable, Codable {
  public let blocks: [ArticleBlock]
  public let cover: Media?
  public init(blocks: [ArticleBlock], cover: Media?) {
    self.blocks = blocks
    self.cover = cover
  }
  public var media: [Media] {
    var seen: Set<MediaIdentity> = []
    return ([cover].compactMap { $0 } + blocks.flatMap(\.media)).filter {
      seen.insert($0.id).inserted
    }
  }
}

public struct CommunityNoteContext: Sendable, Equatable, Codable {
  public let id: String
  public let title: String
  public let text: String
  public let explanation: String?
  public let sources: [ReadingSource]
  public let url: URL
  public let fetchedAt: Date
  // The observed pivot contains no note rating. Titles and icons are not a rating contract.
  public init(
    id: String, title: String, text: String, explanation: String?, sources: [ReadingSource],
    url: URL, fetchedAt: Date
  ) {
    self.id = id
    self.title = title
    self.text = text
    self.explanation = explanation
    self.sources = sources
    self.url = url
    self.fetchedAt = fetchedAt
  }
}

public enum CommunityNoteReading: Sendable, Equatable, Codable {
  case provided(CommunityNoteContext)
  case unavailable
}
