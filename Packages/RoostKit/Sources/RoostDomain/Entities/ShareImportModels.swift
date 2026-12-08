public import Foundation

/// A shared text/link payload targeting Messages. Never sent automatically; only prefills the
/// active account's conversation input.
public struct PendingSharedMessage: Sendable, Equatable, Identifiable {
  public let id: UUID
  public let conversationID: String?
  public let text: String
  public init(id: UUID, conversationID: String?, text: String) {
    self.id = id
    self.conversationID = conversationID
    self.text = text
  }
}

public struct ShareImportReport: Sendable, Equatable {
  /// Drafts created from shares, oldest share first.
  public var imported: [UUID] = []
  /// Shared messages ready to prefill in Messages, oldest share first.
  public var messages: [PendingSharedMessage] = []
  /// Shares left in the inbox: for a later try, or for the newer build that saved them.
  public var kept = 0
  /// Shares that could not be read and were removed.
  public var discarded = 0
  public init(
    imported: [UUID] = [], messages: [PendingSharedMessage] = [], kept: Int = 0, discarded: Int = 0
  ) {
    self.imported = imported
    self.messages = messages
    self.kept = kept
    self.discarded = discarded
  }
}
