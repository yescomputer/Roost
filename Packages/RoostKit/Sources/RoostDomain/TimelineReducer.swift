import Foundation
import RoostIdentity

public enum TimelineError: Error, Sendable {
  case wrongQuery, missingCursor, exhausted, revisionExhausted
}
public enum TimelineUpdateSource: Sendable { case network, cache }

extension LoadDirection {
  var cursorKey: CursorPosition {
    switch self {
    case .refresh, .prepend: .top
    case .append: .bottom
    case .middle(let id): .gap(id)
    case .module(let id): .showMore(id)
    }
  }
}

/// Pure state transition for applying a `TimelinePatch` to a `TimelineState`.
/// Keeps directional cursors scoped to their matching load direction (so a refresh does not
/// blindly wipe unrelated cursors unless the response clears the timeline), removes orphaned gap
/// cursors when their entries disappear, and advances window trimming/checkpoints on network loads.
public enum TimelineReducer {
  public static func apply(
    _ patch: TimelinePatch, to original: TimelineState, source: TimelineUpdateSource = .network,
    requestCursor: TimelineCursor? = nil, windowDirection: LoadDirection? = nil,
    windowStart: TimelineWindowCheckpoint? = nil
  ) throws -> TimelineState {
    guard patch.query == original.query else { throw TimelineError.wrongQuery }
    var state = original
    var cleared = false
    for instruction in patch.instructions {
      switch instruction {
      case .add(let entries):
        guard entries.allSatisfy({ $0.id.query == state.query }) else {
          throw TimelineError.wrongQuery
        }
        state.entries = merge(
          entries, into: state.entries, direction: patch.direction, query: state.query)
      case .remove(let ids):
        for entry in state.entries where ids.contains(entry.id.entryID) {
          for position in cursorPositions(in: entry) { state.cursors.removeValue(forKey: position) }
          state.cursors.removeValue(forKey: .gap(entry.id.entryID))
          state.cursors.removeValue(forKey: .showMore(entry.id.entryID))
        }
        state.entries.removeAll { ids.contains($0.id.entryID) }
      case .replace(let id, let entry):
        guard entry.id.query == state.query else { throw TimelineError.wrongQuery }
        if state.entries.contains(where: { $0.id.entryID == id }) {
          state.entries.removeAll { $0.id.entryID == entry.id.entryID && $0.id.entryID != id }
          if let index = state.entries.firstIndex(where: { $0.id.entryID == id }) {
            for position in cursorPositions(in: state.entries[index]) {
              state.cursors.removeValue(forKey: position)
            }
            state.entries[index] = entry
          }
        } else {
          state.entries = merge(
            [entry], into: state.entries, direction: patch.direction, query: state.query)
        }
      case .pin(var entry):
        guard entry.id.query == state.query else { throw TimelineError.wrongQuery }
        entry.pinned = true
        state.entries.removeAll { $0.id == entry.id }
        state.entries.insert(entry, at: 0)
      case .addToModule(let id, let items, let prepend):
        guard let index = state.entries.firstIndex(where: { $0.id.entryID == id }),
          case .module(let old) = state.entries[index].content
        else {
          state.issues.append(DecodeIssue(path: ["module", id], reason: .missingIdentity))
          continue
        }
        let incoming = uniqueItems(items)
        let ids = Set(incoming.map(\.id))
        let kept = old.filter { !ids.contains($0.id) }
        state.entries[index].content = .module(prepend ? incoming + kept : kept + incoming)
      case .terminate(let direction): state.loads[direction] = .exhausted
      case .clear:
        cleared = true
        state.entries.removeAll()
        state.unreadEntries.removeAll()
        state.cursors.removeAll()
        state.progress.removeAll()
        state.cursorProgressHistory.removeAll()
        state.noContentPages.removeAll()
        state.loads.removeAll()
        state.windowCheckpoints.removeAll()
        state.earlierWindow = nil
        state.laterWindow = nil
        state.windowGaps.removeAll()
        state.windowWasTrimmed = false
      case .alert(let message): state.alert = message
      case .clearUnread:
        state.unreadEntries = Dictionary(
          uniqueKeysWithValues: state.entries.filter { !isCursor($0) }.map {
            ($0.id.entryID, false)
          })
      case .markUnreadGreaterThan(let boundary):
        state.unreadEntries = Dictionary(
          uniqueKeysWithValues: state.entries.compactMap { entry in
            isCursor(entry)
              ? nil
              : greaterThan(entry.sortIndex, boundary).map { (entry.id.entryID, $0) }
          })
      case .unreadUnavailable: state.unreadEntries.removeAll()
      case .unknown: break
      }
    }
    let retainedIDs = Set(state.entries.map { $0.id.entryID })
    state.unreadEntries = state.unreadEntries.filter { retainedIDs.contains($0.key) }
    for (position, change) in patch.cursors
    where permits(position, direction: patch.direction, original: original, cleared: cleared) {
      switch change {
      case .missing: break
      case .null: state.cursors.removeValue(forKey: position)
      case .value(let cursor): state.cursors[position] = cursor
      }
    }
    if case .middle(let id) = patch.direction, !state.entries.contains(where: { isGap($0, id: id) })
    {
      state.cursors.removeValue(forKey: .gap(id))
    }
    if source == .network { TimelineWindow.record(patch, cursor: requestCursor, in: &state) }
    TimelineWindow.trim(
      &state, direction: windowDirection ?? patch.direction, startingAt: windowStart)
    let orderedBefore = original.entries.map(\.id)
    let orderedAfter = state.entries.map(\.id)
    let afterIDs = Set(orderedAfter)
    state.effect = .none
    if orderedBefore != orderedAfter {
      if source == .network, state.query.timeline == .post,
        let focalAfter = focalEntryIndex(in: state.entries, query: state.query)
      {
        let focalBefore = focalEntryIndex(in: original.entries, query: state.query)
        let previousFocalID = focalBefore.map { original.entries[$0].id.entryID }
        let anchoredOnFocal =
          original.viewport == nil
          || original.viewport?.entryID == "local-detail"
          || (previousFocalID != nil && original.viewport?.entryID == previousFocalID)
        if anchoredOnFocal {
          let preservedOffset =
            (original.viewport?.entryID == "local-detail"
              || (previousFocalID != nil && original.viewport?.entryID == previousFocalID))
            ? (original.viewport?.offset ?? 0)
            : 0
          let anchor = ViewportAnchor(
            entryID: state.entries[focalAfter].id.entryID, offset: preservedOffset)
          let aboveBefore = focalBefore.map { original.entries[..<$0].map(\.id) } ?? []
          let aboveAfter = state.entries[..<focalAfter].map(\.id)
          if aboveBefore != aboveAfter {
            state.viewport = anchor
            state.effect = .preserve(anchor)
          } else if original.viewport != nil {
            state.viewport = anchor
          }
          return state
        }
      }
      if let anchor = original.viewport {
        if let after = state.entries.firstIndex(where: { $0.id.entryID == anchor.entryID }) {
          // Only entries above the anchor move it; what is added or removed below leaves the
          // reading position where it is.
          let before = original.entries.firstIndex { $0.id.entryID == anchor.entryID }
          let above = before.map { original.entries[..<$0].map(\.id) }
          // A page resting at its top shows a header pinned above it (a list's or profile's), as
          // it would on first opening; new posts above still keep the reading position.
          let atTop = before == 0 && anchor.offset <= 0
          let headersOnly = state.entries[..<after].allSatisfy { entry in
            entry.pinned || above?.contains(entry.id) == true
          }
          if source == .network, above != state.entries[..<after].map(\.id),
            !(atTop && headersOnly)
          {
            state.effect = .preserve(anchor)
          }
        } else if anchor.offset <= 0,
          original.entries.first?.id.entryID == anchor.entryID
        {
          // A page resting at its top whose first entry went away (Explore's trends, read again)
          // stays at the top of what replaced it, instead of jumping to an old entry further
          // down and hiding the new ones above it.
          state.viewport = nil
          if source == .network { state.effect = .fallback(nil) }
        } else {
          let index = original.entries.firstIndex { $0.id.entryID == anchor.entryID } ?? 0
          let candidates =
            Array(original.entries.dropFirst(index))
            + Array(original.entries.prefix(index).reversed())
          let neighbor =
            candidates.first { old in afterIDs.contains(old.id) }
            ?? state.entries.first
          let fallback = neighbor.map { ViewportAnchor(entryID: $0.id.entryID, offset: 0) }
          state.viewport = fallback
          if source == .network { state.effect = .fallback(fallback) }
        }
      }
    }
    return state
  }

  private static func focalEntryIndex(in entries: [TimelineEntry], query: QueryIdentity) -> Int? {
    guard query.timeline == .post, let owner = query.owner else { return nil }
    return entries.firstIndex { entry in
      switch entry.content {
      case .item(.post(.present(let id), nil)):
        id.postID == owner
      case .module(let children):
        children.contains { child in
          if case .post(.present(let id), nil) = child.content { return id.postID == owner }
          return false
        }
      default:
        false
      }
    }
  }

  private static func isCursor(_ entry: TimelineEntry) -> Bool {
    if case .item(.cursor) = entry.content { true } else { false }
  }

  /// X compares decimal sort indices after left-padding them to the same length. Keep the
  /// wire strings opaque and avoid integer overflow; reject other alphabets rather than guess.
  private static func greaterThan(_ index: String, _ boundary: String) -> Bool? {
    guard !index.isEmpty, !boundary.isEmpty,
      index.utf8.allSatisfy({ (48...57).contains($0) }),
      boundary.utf8.allSatisfy({ (48...57).contains($0) })
    else { return nil }
    let lhs = index.drop(while: { $0 == "0" })
    let rhs = boundary.drop(while: { $0 == "0" })
    return lhs.count == rhs.count
      ? lhs.lexicographicallyPrecedes(rhs) == false && lhs != rhs
      : lhs.count > rhs.count
  }

  private static func permits(
    _ position: CursorPosition, direction: LoadDirection, original: TimelineState, cleared: Bool
  ) -> Bool {
    switch (direction, position) {
    case (.refresh, .bottom), (.prepend, .bottom): cleared || original.entries.isEmpty
    case (.refresh, _), (.prepend, _): true
    case (.append, .top): false
    case (.append, _): true
    case (.middle(let target), .gap(let id)): id == target || original.cursors[position] == nil
    case (.module(let target), .showMore(let id)): target == id
    default: false
    }
  }

  static func isGap(_ entry: TimelineEntry, id: String) -> Bool {
    if case .item(.cursor(.gap(let owner), _)) = entry.content {
      return owner == id || entry.id.entryID == id
    }
    return false
  }

  private static func cursorPositions(in entry: TimelineEntry) -> [CursorPosition] {
    let items: [TimelineItemContent]
    switch entry.content {
    case .item(let item): items = [item]
    case .module(let children): items = children.map(\.content)
    }
    return items.compactMap { item in
      if case .cursor(let position, _) = item { return position }
      return nil
    }
  }

  private static func uniqueItems(_ items: [TimelineModuleItem]) -> [TimelineModuleItem] {
    var result: [TimelineModuleItem] = []
    var positions: [String: Int] = [:]
    for item in items {
      if let index = positions[item.id] {
        result[index] = item
      } else {
        positions[item.id] = result.count
        result.append(item)
      }
    }
    return result
  }

  private static func merge(
    _ incoming: [TimelineEntry], into original: [TimelineEntry], direction: LoadDirection,
    query: QueryIdentity
  ) -> [TimelineEntry] {
    var items: [TimelineEntry] = []
    var positions: [EntryIdentity: Int] = [:]
    let pinned = Set(original.filter(\.pinned).map(\.id))
    for var item in incoming {
      if case .item(.cursor(let position, _)) = item.content,
        position == .top || position == .bottom
      {
        continue
      }
      if pinned.contains(item.id) { item.pinned = true }
      if let index = positions[item.id] {
        items[index] = item
      } else {
        positions[item.id] = items.count
        items.append(item)
      }
    }
    let ids = Set(items.map(\.id))
    var retained = original.filter { !ids.contains($0.id) }
    let merged: [TimelineEntry]
    switch direction {
    case .refresh
    where original.first?.id.query.timeline == .home
      && original.first?.id.query.sort == "ranked":
      // The recommendation service can re-rank existing posts on each read. Keep those
      // placements stable while a new head waits, but still update their content.
      let existing = Set(original.map(\.id))
      merged =
        items.filter { !existing.contains($0.id) }
        + original.map { entry in
          positions[entry.id].map { items[$0] } ?? entry
        }
    case .refresh, .prepend: merged = items + retained
    case .append where query.isFollowingPopular:
      // A further page of a ranked list only extends it: a post it repeats keeps the place the
      // ranking already gave it (with the newer content), and nothing is reordered by time.
      // Entries under a new identity whose posts are all already shown are dropped without
      // splitting partially new conversation modules or moving earlier rows.
      let existing = Set(original.map(\.id))
      var shown = ShownPosts(entries: original)
      let appended = items.filter { entry in
        guard !existing.contains(entry.id) else { return false }
        guard !shown.coversAllPosts(in: entry) else { return false }
        shown.record(entry)
        return true
      }
      merged =
        original.map { entry in positions[entry.id].map { items[$0] } ?? entry }
        + appended
    case .append:
      // Drop appended entries under a new identity when every post they contain is already in
      // the list; keep partially new entries intact and leave earlier rows untouched.
      let existing = Set(original.map(\.id))
      var shown = ShownPosts(entries: original)
      let keptItems = items.filter { entry in
        if existing.contains(entry.id) { return true }
        guard !shown.coversAllPosts(in: entry) else { return false }
        shown.record(entry)
        return true
      }
      let keptIDs = Set(keptItems.map(\.id))
      merged = original.filter { !keptIDs.contains($0.id) } + keptItems
    case .module: merged = retained + items
    case .middle(let gap):
      let prefix = original.prefix { !isGap($0, id: gap) }
      let index = prefix.filter { !ids.contains($0.id) }.count
      retained.removeAll { isGap($0, id: gap) }
      retained.insert(contentsOf: items, at: min(index, retained.count))
      merged = retained
    }
    return merged.filter(\.pinned) + merged.filter { !$0.pinned }
  }

  /// Tracks present posts already in a timeline so an appended entry under a new identity is
  /// dropped only when every item it carries is a present post already shown. Non-post items
  /// (such as module `showMore` cursors, gaps, users or labels) and unavailable placeholders
  /// keep the entry intact, and reposts match by repost event identity so hiding reposts in
  /// projection never drops a direct appearance of the original post.
  private struct ShownPosts {
    private var direct: Set<PostIdentity> = []
    private var reposts: Set<PostIdentity> = []

    init(entries: [TimelineEntry]) {
      for entry in entries { record(entry) }
    }

    mutating func record(_ entry: TimelineEntry) {
      for item in Self.items(in: entry) {
        guard case .post(let reference, let repost) = item else { continue }
        if let repost {
          if case .present = repost.original { reposts.insert(repost.outerPost) }
        } else if case .present(let id) = reference {
          direct.insert(id)
        }
      }
    }

    func coversAllPosts(in entry: TimelineEntry) -> Bool {
      let contents = Self.items(in: entry)
      guard !contents.isEmpty else { return false }
      for item in contents {
        guard case .post(let reference, let repost) = item else { return false }
        if let repost {
          guard case .present = repost.original, reposts.contains(repost.outerPost) else {
            return false
          }
        } else {
          guard case .present(let id) = reference, direct.contains(id) else { return false }
        }
      }
      return true
    }

    private static func items(in entry: TimelineEntry) -> [TimelineItemContent] {
      switch entry.content {
      case .item(let item): [item]
      case .module(let children): children.map(\.content)
      }
    }
  }
}
