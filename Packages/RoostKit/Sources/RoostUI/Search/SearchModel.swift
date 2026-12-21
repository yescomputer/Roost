import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity

public nonisolated struct SearchSelection: Sendable, Equatable, Hashable {
  public let query: QueryIdentity
  public let account: AccountRef
  /// What the person typed, before the author scope was added to the query.
  public let keywords: String
  public let author: SearchAuthor?
  init(
    query: QueryIdentity, account: AccountRef, keywords: String? = nil,
    author: SearchAuthor? = nil
  ) {
    self.query = query
    self.account = account
    self.keywords = keywords ?? query.filter
    self.author = author
  }
}
/// Editing never starts a request. Only submitting, choosing history or changing a filter
/// on the submitted term publishes a query; unfinished text cannot replace that query.
@MainActor @Observable
public final class SearchModel {
  public private(set) var selection: SearchSelection?
  /// The account a search from a profile is limited to, until the person removes it. It is not
  /// part of the typed text: every submit adds it to the query (`SearchAuthor.query`).
  public private(set) var author: SearchAuthor?
  public init(author: SearchAuthor? = nil) { self.author = author }
  /// A navigation push or tab change keeps the submitted query and its page alive. Only a
  /// different session invalidates ownership; returning cannot silently issue a new search.
  public func bind(_ account: AccountRef) {
    if let selection, selection.account != account { self.selection = nil }
  }
  public func update(text: String, filter: String?, account: AccountRef) {
    bind(account)
    // Unsubmitted edits (including the system Cancel clearing its field) retain the result page.
  }
  /// With an author, empty text is a search of all the author's posts.
  public func submit(text: String, filter: String?, account: AccountRef) {
    selection = Self.selection(text: text, filter: filter, author: author, account: account)
  }
  public func cancel() { selection = nil }
  /// Whether the results on screen are for `text` in the current scope.
  public func isSubmitted(_ text: String) -> Bool {
    guard let selection else { return false }
    return selection.author == author
      && selection.keywords == text.trimmingCharacters(in: .whitespacesAndNewlines)
  }
  /// Removing the author widens the scope to all of X and keeps the keywords. Results on screen
  /// are replaced by that wider search at once, or by the page before a search when there are
  /// no keywords; before any search nothing is requested.
  public func removeAuthor(text: String, filter: String?, account: AccountRef) {
    guard author != nil else { return }
    author = nil
    if selection != nil { submit(text: text, filter: filter, account: account) }
  }
  /// The scope moves into text the person can edit, such as Advanced search's own fields.
  public func dropAuthor() { author = nil }

  /// A profile shortcut is explicit for @handles, or for a single handle in People search.
  /// It identifies an address to open, never a claim that the account exists.
  public nonisolated static func profileUsername(in text: String, peopleOnly: Bool) -> String? {
    let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let explicit = value.hasPrefix("@")
    guard explicit || peopleOnly else { return nil }
    let username = explicit ? String(value.dropFirst()) : value
    guard !username.isEmpty, username.utf8.count <= 15,
      username.utf8.allSatisfy({
        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95
      })
    else { return nil }
    return username.lowercased()
  }

  private static func selection(
    text: String, filter: String?, author: SearchAuthor?, account: AccountRef
  ) -> SearchSelection? {
    let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let query: String
    if let author {
      query = author.query(keywords: value)
    } else {
      guard !value.isEmpty else { return nil }
      query = value
    }
    return SearchSelection(
      query: QueryIdentity(account: account.id, timeline: .search, child: filter, filter: query),
      account: account, keywords: value, author: author)
  }
}
