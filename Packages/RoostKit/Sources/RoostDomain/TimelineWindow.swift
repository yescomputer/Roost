import Foundation
import RoostIdentity

/// A real request boundary, never a cursor synthesized from a post or sort index.
public struct TimelineWindowCheckpoint: Sendable, Equatable, Codable {
  public let direction: LoadDirection
  public let cursor: TimelineCursor?
  public let entryID: String
  public let childID: String?
  var isValid: Bool {
    guard !entryID.isEmpty else { return false }
    switch direction {
    case .refresh: return cursor == nil
    case .append: return cursor?.token.isEmpty == false
    case .module(let id):
      return id == entryID && childID?.isEmpty == false && cursor?.token.isEmpty == false
    default: return false
    }
  }
}

/// Budgets count module children as well as ordinary rows. Fixed headers and a detail's
/// focal/ancestor context have a separate, small allowance; they cannot grow indefinitely.
public enum TimelineWindow {
  public static let maximumItems = 300
  public static let maximumContextItems = 32
  public static let maximumCheckpoints = 32

  private struct Unit {
    let entry: Int
    let child: Int?
    let content: TimelineItemContent?
  }

  private static func units(_ entries: [TimelineEntry]) -> [Unit] {
    entries.enumerated().flatMap { index, entry in
      switch entry.content {
      case .item(let item): return [Unit(entry: index, child: nil, content: item)]
      case .module(let children):
        if children.isEmpty { return [Unit(entry: index, child: nil, content: nil)] }
        return children.enumerated().map {
          Unit(entry: index, child: $0.offset, content: $0.element.content)
        }
      }
    }
  }

  private static func contexts(_ units: [Unit], entries: [TimelineEntry], query: QueryIdentity)
    -> Set<Int>
  {
    var fixed = Set<Int>()
    if query.timeline == .post,
      let focal = units.firstIndex(where: {
        if case .post(let reference, _) = $0.content {
          return reference.identity?.postID == query.owner
        }
        return false
      })
    {
      fixed.formUnion(max(0, focal - maximumContextItems + 1)...focal)
    }
    for (index, unit) in units.enumerated() where fixed.count < maximumContextItems {
      let header: Bool
      switch (query.timeline, unit.content) {
      case (.user, .user(let user)): header = user.userID == query.owner
      case (.userName, .user): header = true
      case (.list, .list(let list)): header = list.id == query.owner
      case (.community, .community(let community)): header = community.id == query.owner
      default: header = false
      }
      if header || entries[unit.entry].pinned { fixed.insert(index) }
    }
    return fixed
  }

  private static func checkpointBudget(_ state: inout TimelineState) {
    if state.windowCheckpoints.count > maximumCheckpoints {
      let beginning = state.windowCheckpoints.first { $0.direction == .refresh }
      let recent = Array(state.windowCheckpoints.suffix(maximumCheckpoints - 1))
      state.windowCheckpoints =
        beginning.map { recent.contains($0) ? recent : [$0] + recent }
        ?? Array(state.windowCheckpoints.suffix(maximumCheckpoints))
    }
    if let earlier = state.earlierWindow, !state.windowCheckpoints.contains(earlier) {
      state.earlierWindow = state.windowCheckpoints.first { $0.direction == .refresh }
    }
    if let later = state.laterWindow, !state.windowCheckpoints.contains(later) {
      state.laterWindow = nil
    }
  }

  public static func record(
    _ patch: TimelinePatch, cursor: TimelineCursor?, in state: inout TimelineState
  ) {
    guard
      patch.direction == .refresh || patch.direction == .append
        || { if case .module = patch.direction { true } else { false } }()
    else { return }
    if patch.direction != .refresh, cursor == nil { return }
    let all = units(state.entries)
    let fixed = contexts(all, entries: state.entries, query: state.query)
    let incoming: Set<String> = Set(
      patch.instructions.flatMap { instruction -> [String] in
        switch instruction {
        case .add(let entries): return entries.map(\.id.entryID)
        case .addToModule(let id, _, _): return [id]
        default: return []
        }
      })
    let moduleTarget: String?
    if case .module(let id) = patch.direction { moduleTarget = id } else { moduleTarget = nil }
    let incomingChildren: Set<String> = Set(
      patch.instructions.flatMap {
        if case .addToModule(_, let children, _) = $0 { return children.map(\.id) }
        return []
      })
    guard
      let index = all.indices.first(where: { index in
        let unit = all[index]
        guard !fixed.contains(index), incoming.contains(state.entries[unit.entry].id.entryID) else {
          return false
        }
        if let moduleTarget, state.entries[unit.entry].id.entryID != moduleTarget { return false }
        if !incomingChildren.isEmpty, let child = unit.child,
          case .module(let children) = state.entries[unit.entry].content
        {
          return incomingChildren.contains(children[child].id)
        }
        return true
      })
    else { return }
    let unit = all[index]
    let entry = state.entries[unit.entry]
    let childID: String?
    if let child = unit.child, case .module(let children) = entry.content {
      childID = children[child].id
    } else {
      childID = nil
    }
    let checkpoint = TimelineWindowCheckpoint(
      direction: patch.direction, cursor: patch.direction == .refresh ? nil : cursor,
      entryID: entry.id.entryID, childID: childID)
    guard checkpoint.isValid else { return }
    state.windowCheckpoints.removeAll {
      $0.entryID == checkpoint.entryID && $0.childID == checkpoint.childID
    }
    if patch.direction == .refresh {
      state.windowCheckpoints.insert(checkpoint, at: 0)
    } else {
      state.windowCheckpoints.append(checkpoint)
    }
    checkpointBudget(&state)
  }

  /// Returns whether content was shed. Only cursors bordering retained content survive.
  @discardableResult
  public static func trim(
    _ state: inout TimelineState, direction: LoadDirection = .refresh,
    startingAt checkpoint: TimelineWindowCheckpoint? = nil
  )
    -> Bool
  {
    let all = units(state.entries)
    let fixed = contexts(all, entries: state.entries, query: state.query)
    let focal =
      state.query.timeline == .post
      ? all.firstIndex(where: {
        if case .post(let reference, _) = $0.content {
          return reference.identity?.postID == state.query.owner
        }
        return false
      }) : nil
    let contextFloor = focal.map { max(0, $0 - maximumContextItems + 1) } ?? 0
    let destination = checkpoint.flatMap { checkpoint in
      all.firstIndex { unit in
        let entry = state.entries[unit.entry]
        guard entry.id.entryID == checkpoint.entryID else { return false }
        if let child = unit.child, case .module(let children) = entry.content {
          return children[child].id == checkpoint.childID
        }
        return checkpoint.childID == nil
      }
    }
    // An explicit return can read earlier ancestors within the moving budget while keeping
    // the same focal context. The initial detail read prioritizes replies after that context.
    // Home keeps its existing 300-item total; other pages allow up to 32 fixed context items.
    let bodyBudget = state.query.timeline == .home ? maximumItems - fixed.count : maximumItems
    let replies = all.indices.filter { $0 >= contextFloor && !fixed.contains($0) }.count
    let initialFloor = max(0, contextFloor - max(0, bodyBudget - replies))
    let bodyFloor = destination.map { $0 < contextFloor } == true ? 0 : initialFloor
    let body = all.indices.filter { $0 >= bodyFloor && !fixed.contains($0) }
    checkpointBudget(&state)
    guard body.count > bodyBudget || bodyFloor > 0 else {
      cleanMetadata(&state)
      return false
    }
    let append: Bool =
      direction == .append
      || {
        if case .module = direction { true } else { false }
      }()
    let anchor = state.viewport.flatMap { anchor in
      body.firstIndex { state.entries[all[$0].entry].id.entryID == anchor.entryID }
    }
    let requestedStart = checkpoint.flatMap { checkpoint in
      body.firstIndex { index in
        let unit = all[index]
        let entry = state.entries[unit.entry]
        guard entry.id.entryID == checkpoint.entryID else { return false }
        if let child = unit.child, case .module(let children) = entry.content {
          return children[child].id == checkpoint.childID
        }
        return checkpoint.childID == nil
      }
    }
    let start =
      requestedStart ?? (append ? min(max(0, body.count - bodyBudget), anchor ?? body.count) : 0)
    let end = min(body.count, start + bodyBudget)
    let retained = fixed.union(body[start..<end])
    state.windowWasTrimmed = true
    let oldEntries = state.entries
    func marker(_ index: Int) -> (String, String?) {
      let unit = all[index]
      let entry = oldEntries[unit.entry]
      if let child = unit.child, case .module(let children) = entry.content {
        return (entry.id.entryID, children[child].id)
      }
      return (entry.id.entryID, nil)
    }
    let positions = state.windowCheckpoints.compactMap {
      checkpoint -> (Int, TimelineWindowCheckpoint)? in
      guard
        let index = all.indices.first(where: {
          let value = marker($0)
          return value.0 == checkpoint.entryID && value.1 == checkpoint.childID
        })
      else { return nil }
      return (index, checkpoint)
    }.sorted { $0.0 < $1.0 }
    if start > 0 || (bodyFloor > 0 && retained.min() != 0) {
      let boundary = body.indices.contains(start) ? body[start] : contextFloor
      state.earlierWindow = positions.last { $0.0 < boundary }?.1 ?? state.earlierWindow
      state.cursors.removeValue(forKey: .top)
      state.loads.removeValue(forKey: .prepend)
    }
    if end < body.count {
      let destination = marker(body[end])
      if let request = positions.last(where: { position, request in
        guard position <= body[end] else { return false }
        if case .module(let id) = request.direction { return id == destination.0 }
        return true
      })?.1 {
        let next = TimelineWindowCheckpoint(
          direction: request.direction, cursor: request.cursor,
          entryID: destination.0, childID: destination.1)
        if next.isValid {
          state.laterWindow = next
          if !state.windowCheckpoints.contains(next) { state.windowCheckpoints.append(next) }
        }
      }
      state.cursors.removeValue(forKey: .bottom)
      state.loads.removeValue(forKey: .append)
    }
    var keptChildren: [Int: Set<Int>] = [:]
    for index in retained {
      if let child = all[index].child { keptChildren[all[index].entry, default: []].insert(child) }
    }
    let keptEntries = Set(retained.map { all[$0].entry })
    state.entries = oldEntries.enumerated().compactMap { index, entry in
      guard keptEntries.contains(index) else { return nil }
      var entry = entry
      if case .module(let children) = entry.content, let kept = keptChildren[index] {
        entry.content = .module(
          children.enumerated().compactMap { kept.contains($0.offset) ? $0.element : nil })
      }
      return entry
    }
    var previous: Int?
    for index in retained.sorted() {
      if index > (previous.map { $0 + 1 } ?? 0) {
        let value = marker(index)
        state.windowGaps[value.0, default: []].insert(value.1 ?? value.0)
      }
      previous = index
    }
    // A module cursor follows its old last child, not an arbitrary retained prefix.
    for (index, entry) in oldEntries.enumerated() {
      if case .module(let children) = entry.content, !children.isEmpty,
        keptChildren[index]?.contains(children.count - 1) != true
      {
        state.cursors.removeValue(forKey: .showMore(entry.id.entryID))
        state.loads.removeValue(forKey: .module(entry.id.entryID))
      }
    }
    state.progress.removeAll()
    state.cursorProgressHistory.removeAll()
    state.noContentPages.removeAll()
    checkpointBudget(&state)
    cleanMetadata(&state)
    return true
  }

  private static func cleanMetadata(_ state: inout TimelineState) {
    let ids = Set(state.entries.map(\.id.entryID))
    state.unreadEntries = state.unreadEntries.filter { ids.contains($0.key) }
    state.cursors = state.cursors.filter { position, _ in
      switch position {
      case .gap(let id), .showMore(let id): ids.contains(id)
      default: true
      }
    }
    state.windowGaps = state.windowGaps.compactMapValues { gaps in gaps.isEmpty ? nil : gaps }
      .filter { ids.contains($0.key) }
    for entry in state.entries {
      let children: Set<String>
      switch entry.content {
      case .item: children = [entry.id.entryID]
      case .module(let items): children = Set(items.map(\.id))
      }
      if let gaps = state.windowGaps[entry.id.entryID] {
        let retained = gaps.intersection(children)
        state.windowGaps[entry.id.entryID] = retained.isEmpty ? nil : retained
      }
    }
    for direction in state.loads.keys {
      switch direction {
      case .middle(let id), .module(let id):
        if !ids.contains(id) { state.loads.removeValue(forKey: direction) }
      default: break
      }
    }
  }

  /// Re-reading a prior boundary replaces the moving body only after an owned delivery.
  static func contextEntries(in state: TimelineState) -> [TimelineEntry] {
    let all = units(state.entries)
    let fixed = contexts(all, entries: state.entries, query: state.query)
    return state.entries.enumerated().compactMap { index, entry in
      let kept = fixed.filter { all[$0].entry == index }
      guard !kept.isEmpty else { return nil }
      var copy = entry
      if case .module(let children) = entry.content {
        let childIDs = Set(kept.compactMap { all[$0].child })
        copy.content = .module(
          children.enumerated().compactMap { childIDs.contains($0.offset) ? $0.element : nil })
      }
      return copy
    }
  }
}
