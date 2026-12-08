public import Foundation

/// A deliberately submitted search, kept only on this device for the account that made it.
/// This is query history, not an index of cached posts or a remote autocomplete result.
public struct RecentSearch: Sendable, Equatable, Identifiable {
  public let id: UUID
  public let term: String
  public let filter: SearchResultFilter
  public let lastUsedAt: Date
  public init(id: UUID, term: String, filter: SearchResultFilter, lastUsedAt: Date) {
    self.id = id
    self.term = term
    self.filter = filter
    self.lastUsedAt = lastUsedAt
  }
}
