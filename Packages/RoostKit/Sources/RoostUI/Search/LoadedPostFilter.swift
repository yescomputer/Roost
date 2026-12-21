import Foundation
import RoostDomain
import RoostIdentity
import RoostText

/// The attachment a loaded bookmark or liked post must carry. Only the post itself counts: a
/// quoted post's video does not make the post a video, and a link is a structured URL or link
/// card, never text that only looks like an address.
public nonisolated enum LoadedPostMedia: String, CaseIterable, Sendable, Hashable {
  case all, photos, videos, links

  func matches(_ post: PostRowModel) -> Bool {
    switch self {
    case .all: true
    case .photos: post.media.contains { $0.kind == .image }
    case .videos: post.media.contains { $0.kind == .video || $0.kind == .animatedGIF }
    case .links: Self.hasLink(post)
    }
  }

  /// A web link card, or a URL in the text that does not stand for the post's own quoted post
  /// or Article. Media links are their own entity kind and never count.
  static func hasLink(_ post: PostRowModel) -> Bool {
    if let card = post.card {
      switch card.kind {
      case .summary, .summaryLargeImage, .unknown: return true
      case .poll, .audioSpace, .broadcast: break
      }
    }
    return post.textDocument?.entities.contains { $0.kind == .url && !$0.associatedAttachment }
      == true
  }
}

/// Keywords and one kind of attachment, applied together to the posts a list has loaded.
public nonisolated struct LoadedPostFilter: Sendable, Equatable {
  public var text: String
  public var media: LoadedPostMedia
  public init(text: String = "", media: LoadedPostMedia = .all) {
    self.text = text
    self.media = media
  }
  public var isActive: Bool {
    media != .all || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }
}

nonisolated extension LoadedPostSearch {
  /// What a loaded post must satisfy. In a bookmarks or liked-posts list a post the account has
  /// since removed from that list (a confirmed change, not one still pending) no longer matches;
  /// the other list keeps it.
  nonisolated struct Criteria: Sendable, Equatable {
    let terms: [Data]
    let media: LoadedPostMedia
    let membership: PostViewerField?

    init(text: String, media: LoadedPostMedia, timeline: TimelineKind) {
      terms = LoadedPostSearch.parseTerms(text)
      self.media = media
      switch timeline {
      case .bookmarks: membership = .bookmarked
      case .likes: membership = .liked
      default: membership = nil
      }
    }

    var isActive: Bool { !terms.isEmpty || media != .all }

    func matches(_ post: PostRowModel) -> Bool {
      if let membership, post.viewer[membership] == false { return false }
      return media.matches(post)
    }
  }

  /// Filters `rows`, reusing the previous result when the same criteria ran over a prefix of
  /// the same rows: a page appended to the list is the only part checked. Any other change
  /// (a refresh that reorders, a removed like or bookmark, a rollback) checks every row again.
  static func filter(
    _ rows: [TimelineEntryRow], criteria: Criteria,
    previous: (source: [TimelineEntryRow], result: [TimelineEntryRow], criteria: Criteria)?
  ) throws -> [TimelineEntryRow] {
    guard criteria.isActive else { return rows }
    if let previous, previous.criteria == criteria, !previous.source.isEmpty,
      previous.source.count <= rows.count
    {
      var samePrefix = true
      for index in previous.source.indices {
        if index & 63 == 0 { try Task.checkCancellation() }
        if previous.source[index] != rows[index] {
          samePrefix = false
          break
        }
      }
      if samePrefix {
        let tail = try filter(Array(rows[previous.source.count...]), criteria: criteria)
        return previous.result + tail
      }
    }
    return try filter(rows, criteria: criteria)
  }
}
