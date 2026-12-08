import Foundation
public import Observation
public import RoostIdentity

public nonisolated struct SearchSelection: Sendable, Equatable, Hashable {
  public let query: QueryIdentity
  public let account: AccountRef
}
/// Editing never starts a request. Only submitting, choosing history or changing a filter
/// on the submitted term publishes a query; unfinished text cannot replace that query.
@MainActor @Observable
public final class SearchModel {
  public private(set) var selection: SearchSelection?
  public init() {}
  /// A navigation push or tab change keeps the submitted query and its page alive. Only a
  /// different session invalidates ownership; returning cannot silently issue a new search.
  public func bind(_ account: AccountRef) {
    if let selection, selection.account != account { self.selection = nil }
  }
  public func update(text: String, filter: String?, account: AccountRef) {
    bind(account)
    // Unsubmitted edits (including the system Cancel clearing its field) retain the result page.
  }
  public func submit(text: String, filter: String?, account: AccountRef) {
    selection = Self.selection(text: text, filter: filter, account: account)
  }
  public func cancel() { selection = nil }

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

  private static func selection(text: String, filter: String?, account: AccountRef)
    -> SearchSelection?
  {
    let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty else { return nil }
    return SearchSelection(
      query: QueryIdentity(account: account.id, timeline: .search, child: filter, filter: value),
      account: account)
  }
}
