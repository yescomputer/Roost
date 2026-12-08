public import Foundation
public import RoostIdentity

public enum ThreadDetailError: Error, Sendable, Equatable { case unconfirmed }

/// Only direct conversation items can confirm a thread item. Embedded quoted/reposted bodies,
/// a different focal post, or a tombstone cannot stand in for an independent fresh detail.
public struct ThreadPostDetail: Sendable, Equatable {
  public let post: PostIdentity
  public let author: UserIdentity
  /// The author's `privacy.protected` as this response stated it. Nil is unknown, never
  /// "public".
  public let authorProtected: Bool?
  public let parent: PostIdentity?
  public let replyAuthor: UserIdentity?
  public let conversation: PostIdentity
  public let text: String
  /// Missing is unknown; null is an explicitly non-quote; value is a consistent declared
  /// quote identity. Embedded bodies never establish the focal post's own relationship.
  public let quoteEvidence: FieldInput<PostIdentity>
  /// Only the focal Tweet's observed community identity. Embedded quotations and the
  /// requested timeline do not establish that a post belongs to a community.
  public let communityID: String?
  public let mediaIDs: [String]
  /// Absent when media types or descriptions cannot be checked. Ordinary thread identity
  /// decoding remains independent of the stricter mixed-media confirmation.
  public let mediaEvidence: [PostMediaEvidence]?
  public let replyControl: ReplyControl
  /// The account's content declarations on this post, when the response states them.
  public let disclosure: FieldInput<ContentDisclosure>
  /// The focal response used a visibility wrapper with the observed media interstitial. Empty
  /// or unknown-only visibility objects do not confirm a warning.
  public let mediaWarning: PostMediaWarning?
  public var contentWarningVisible: Bool { mediaWarning != nil }
  /// Management is offered only for an ordinary, directly returned focal Tweet.
  public let managementAvailable: Bool
  public var createdAt: Date? = nil
  public var conversationMuted: Bool? = nil
  public var conversationMuteObservation: RequestObservation? = nil
  private let restoredText: String?

  public init(
    post: PostIdentity,
    author: UserIdentity,
    authorProtected: Bool?,
    parent: PostIdentity?,
    replyAuthor: UserIdentity?,
    conversation: PostIdentity,
    text: String,
    quoteEvidence: FieldInput<PostIdentity>,
    communityID: String?,
    mediaIDs: [String],
    mediaEvidence: [PostMediaEvidence]?,
    replyControl: ReplyControl,
    disclosure: FieldInput<ContentDisclosure>,
    mediaWarning: PostMediaWarning?,
    managementAvailable: Bool,
    createdAt: Date? = nil,
    conversationMuted: Bool? = nil,
    conversationMuteObservation: RequestObservation? = nil,
    restoredText: String? = nil
  ) {
    self.post = post
    self.author = author
    self.authorProtected = authorProtected
    self.parent = parent
    self.replyAuthor = replyAuthor
    self.conversation = conversation
    self.text = text
    self.quoteEvidence = quoteEvidence
    self.communityID = communityID
    self.mediaIDs = mediaIDs
    self.mediaEvidence = mediaEvidence
    self.replyControl = replyControl
    self.disclosure = disclosure
    self.mediaWarning = mediaWarning
    self.managementAvailable = managementAvailable
    self.createdAt = createdAt
    self.conversationMuted = conversationMuted
    self.conversationMuteObservation = conversationMuteObservation
    self.restoredText = restoredText
  }

  /// Used only for an explicitly supplied recovery candidate. Unknown or malformed entity
  /// ranges refuse recovery; matching topology alone cannot recover an unrelated same-parent post.
  public func matches(text expected: String, mediaIDs expectedMedia: [String]) -> Bool {
    guard let restoredText, mediaIDs == expectedMedia else { return false }
    func unescape(_ text: String) -> String {
      text.replacingOccurrences(of: "&lt;", with: "<")
        .replacingOccurrences(of: "&gt;", with: ">")
        .replacingOccurrences(of: "&amp;", with: "&")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return unescape(restoredText) == expected.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}
