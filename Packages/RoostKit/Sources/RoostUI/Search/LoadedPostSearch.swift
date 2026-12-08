import Foundation
import RoostDomain
import RoostIdentity

/// Searches only the page projection already loaded from this account's cache or X. The
/// source snapshot, remote query, cursors and unavailable/hidden content are not indexed.
public nonisolated enum LoadedPostSearch {
  public static func filter(_ rows: [TimelineEntryRow], text: String) -> [TimelineEntryRow] {
    let terms = normalized(text).split(whereSeparator: \.isWhitespace).map(String.init)
    guard !terms.isEmpty else { return rows }
    return rows.compactMap { row in
      let children = row.children.filter { child in
        guard case .post(let post) = child.content, post.available else { return false }
        let document = normalized(
          [
            post.text.map { String($0.characters) }, post.author?.name, post.author?.username,
            post.article?.title,
          ].compactMap { $0 }.joined(separator: " "))
        return terms.allSatisfy { document.contains($0) }
      }
      guard !children.isEmpty else { return nil }
      let ids = Set(children.map(\.id))
      return TimelineEntryRow(
        id: row.id, pinned: row.pinned, children: children,
        occurrences: row.occurrences.filter { ids.contains($0.childID ?? row.id.entryID) },
        unread: row.unread, purpose: row.purpose, preservesContext: row.preservesContext)
    }
  }

  public static func count(_ rows: [TimelineEntryRow]) -> Int {
    Set(
      rows.flatMap(\.children).compactMap { child in
        if case .post(let post) = child.content, post.available { return post.id }
        return nil
      }
    ).count
  }

  private static func normalized(_ text: String) -> String {
    text.folding(
      options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
  }
}
