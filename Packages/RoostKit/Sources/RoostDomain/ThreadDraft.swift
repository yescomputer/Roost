public import Foundation
public import RoostIdentity

/// A confirmed prefix is immutable. Only the remaining ordinary posts may be edited or moved.
/// Every item keeps its own draft identity and copied attachment references across reordering.
public struct ThreadDraft: Sendable, Equatable, Identifiable {
  /// A local editor budget, not a server-side thread limit.
  public static let maximumItems = 25
  public let id: UUID
  public let owner: AccountID
  public var items: [Draft]
  public let confirmed: [ThreadPostConfirmation]
  public var updatedAt: Date
  public var revision: UUID?

  public init(
    id: UUID = UUID(), owner: AccountID, items: [Draft],
    confirmed: [ThreadPostConfirmation] = [], updatedAt: Date = Date(), revision: UUID? = nil
  ) {
    self.id = id
    self.owner = owner
    self.items = items
    self.confirmed = confirmed
    self.updatedAt = updatedAt
    self.revision = revision
  }

  public var isComplete: Bool { !items.isEmpty && confirmed.count == items.count }
  public var nextItem: Draft? {
    confirmed.count < items.count ? items[confirmed.count] : nil
  }
}

/// Fresh remote detail confirmed this exact author, parent, and conversation, after CreateTweet.
/// The receipt is retained with the group; local draft cleanup cannot discard the chain.
public struct ThreadPostConfirmation: Sendable, Equatable, Codable {
  public let itemID: UUID
  public let post: PostIdentity
  public let author: UserIdentity
  public let parent: PostIdentity?
  public let conversation: PostIdentity
  public init(
    itemID: UUID, post: PostIdentity, author: UserIdentity, parent: PostIdentity?,
    conversation: PostIdentity
  ) {
    self.itemID = itemID
    self.post = post
    self.author = author
    self.parent = parent
    self.conversation = conversation
  }
}
