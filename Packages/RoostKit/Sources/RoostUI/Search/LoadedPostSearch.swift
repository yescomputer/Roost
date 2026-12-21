import Foundation
import RoostDomain
import RoostIdentity

/// Searches only the page projection already loaded from this account's cache or X. The
/// source snapshot, remote query, cursors and unavailable/hidden content are not indexed.
public nonisolated enum LoadedPostSearch {
  /// The lists whose loaded posts can be searched and filtered on the device.
  static func supports(_ timeline: TimelineKind) -> Bool {
    timeline == .bookmarks || timeline == .community || timeline == .likes
  }

  static func showsOriginalRows(for query: QueryIdentity) -> Bool {
    query.timeline == .community
      || ((query.timeline == .bookmarks || query.timeline == .likes) && query.child == nil)
  }

  /// Keep only a reference in the per-post derived cache. Never retain a large article's
  /// second full text or build a document before a search actually needs it.
  nonisolated final class Document: Sendable {
    private let data: Data
    private let unicode: String?

    init(_ raw: String) {
      let text = LoadedPostSearch.normalized(raw)
      data = Data(text.utf8)
      unicode = text.utf8.allSatisfy { $0 < 0x80 } ? nil : text
    }

    var canCache: Bool { data.count + (unicode?.utf8.count ?? 0) <= 16 * 1024 }

    func matches(_ terms: [Data]) -> Bool {
      terms.allSatisfy { contains($0) }
    }

    private func contains(_ needle: Data) -> Bool {
      guard !needle.isEmpty else { return true }
      var start = 0
      while let range = data.range(of: needle, in: start..<data.count) {
        // Byte equality on NFC text is only a candidate. Swift's String.contains requires
        // whole characters, e.g. a standalone person but not one inside a family emoji.
        if isBoundary(range.lowerBound) && isBoundary(range.upperBound) { return true }
        start = range.lowerBound + 1
      }
      return false
    }

    private func isBoundary(_ i: Int) -> Bool {
      guard let unicode, i > 0, i < data.count else { return true }
      // Query terms never contain whitespace, including CR and LF.
      if data[i - 1] < 0x80 && data[i] < 0x80 { return true }
      let index = unicode.utf8.index(unicode.startIndex, offsetBy: i)
      return index.samePosition(in: unicode) != nil
    }
  }

  private static let posixLocale = Locale(identifier: "en_US_POSIX")

  public static func filter(_ rows: [TimelineEntryRow], text: String) -> [TimelineEntryRow] {
    let criteria = Criteria(text: text, media: .all, timeline: .community)
    guard criteria.isActive else { return rows }
    return filterRows(rows, criteria: criteria) {}
  }

  public static func hasMatch(in rows: [TimelineEntryRow], text: String) -> Bool {
    let criteria = Criteria(text: text, media: .all, timeline: .community)
    guard criteria.isActive else { return false }
    return rows.contains { row in
      row.children.contains { matches($0, criteria: criteria) }
    }
  }

  static func filter(_ rows: [TimelineEntryRow], criteria: Criteria) throws -> [TimelineEntryRow] {
    guard criteria.isActive else { return rows }
    return try filterRows(rows, criteria: criteria) {
      try Task.checkCancellation()
    }
  }

  static func parseTerms(_ text: String) -> [Data] {
    guard !text.isEmpty else { return [] }
    return normalized(text).split(whereSeparator: \.isWhitespace).map { Data($0.utf8) }
  }

  private static func normalized(_ text: String) -> String {
    if text.utf8.allSatisfy({ $0 < 0x80 }) { return text.lowercased() }
    return text.folding(
      options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
      locale: posixLocale
    )
    .precomposedStringWithCanonicalMapping
  }

  public static func count(_ rows: [TimelineEntryRow]) -> Int {
    var seen: Set<PostIdentity> = []
    seen.reserveCapacity(rows.count)
    for row in rows {
      for child in row.children {
        if case .post(let post) = child.content, post.available, let id = post.id {
          seen.insert(id)
        }
      }
    }
    return seen.count
  }

  private static func filterRows(
    _ rows: [TimelineEntryRow], criteria: Criteria, beforePost: () throws -> Void
  ) rethrows -> [TimelineEntryRow] {
    var result: [TimelineEntryRow] = []
    result.reserveCapacity(rows.count)
    for row in rows {
      try beforePost()
      if row.children.count == 1 {
        let child = row.children[0]
        guard matches(child, criteria: criteria) else { continue }
        if canReuseRow(row, singleChildID: child.id) {
          result.append(row)
        } else {
          result.append(
            TimelineEntryRow(
              id: row.id, pinned: row.pinned, children: row.children,
              occurrences: row.occurrences.filter { ($0.childID ?? row.id.entryID) == child.id },
              unread: row.unread, purpose: row.purpose, preservesContext: row.preservesContext))
        }
        continue
      }
      var children: [TimelineChildRow] = []
      for child in row.children {
        try beforePost()
        if matches(child, criteria: criteria) {
          children.append(child)
        }
      }
      guard !children.isEmpty else { continue }
      let ids = Set(children.map(\.id))
      if children.count == row.children.count, hasDefaultSearchMetadata(row),
        row.occurrences.allSatisfy({ ids.contains($0.childID ?? row.id.entryID) })
      {
        result.append(row)
        continue
      }
      result.append(
        TimelineEntryRow(
          id: row.id, pinned: row.pinned, children: children,
          occurrences: row.occurrences.filter { ids.contains($0.childID ?? row.id.entryID) },
          unread: row.unread, purpose: row.purpose, preservesContext: row.preservesContext))
    }
    return result
  }

  private static func matches(_ child: TimelineChildRow, criteria: Criteria) -> Bool {
    guard case .post(let post) = child.content, post.available, criteria.matches(post) else {
      return false
    }
    guard !criteria.terms.isEmpty else { return true }
    let document = post.loadedSearchDocument {
      Document(rawDocument(for: post))
    }
    return document.matches(criteria.terms)
  }

  private static func rawDocument(for post: PostRowModel) -> String {
    let text = post.text.map { String($0.characters) }
    let quote = post.quote.flatMap { $0.available ? $0 : nil }
    let quoteText = quote?.text.map { String($0.characters) }
    let parts: [String?] = [
      text,
      post.author?.name,
      post.author?.username,
      post.article?.title,
      post.article?.preview,
      quote?.author,
      quote?.username,
      quoteText,
      post.card?.title,
      post.card?.summary,
    ]
    let nonEmpty = parts.compactMap { part -> String? in
      guard let part, !part.isEmpty else { return nil }
      return part
    }
    if nonEmpty.count == 1 { return nonEmpty[0] }
    return nonEmpty.joined(separator: " ")
  }

  private static func hasDefaultSearchMetadata(_ row: TimelineEntryRow) -> Bool {
    row.moduleTitle == nil && row.connectsPeople == nil && row.windowGaps.isEmpty
      && row.notificationSources.isEmpty && row.focalChildID == nil
  }

  private static func canReuseRow(_ row: TimelineEntryRow, singleChildID: String) -> Bool {
    guard hasDefaultSearchMetadata(row) else { return false }
    return row.occurrences.isEmpty
      || row.occurrences.allSatisfy { ($0.childID ?? row.id.entryID) == singleChildID }
  }
}
