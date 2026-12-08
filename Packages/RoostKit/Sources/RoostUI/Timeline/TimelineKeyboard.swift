import Foundation
public import RoostDomain
public import RoostIdentity

/// The keyboard reading position on a page. It moves one row at a time and never changes what
/// is loaded; inserted or removed rows keep it on the same entry or its former position.
public nonisolated struct TimelineKeyboardFocus: Sendable, Equatable {
  public private(set) var entry: EntryIdentity?
  private var index: Int?
  public init() {}

  /// The first press focuses the first row (or the last one when moving backwards).
  public mutating func move(by step: Int, in rows: [TimelineEntryRow]) {
    guard !rows.isEmpty, step != 0 else { return }
    let next: Int
    if let entry, let current = rows.firstIndex(where: { $0.id == entry }) {
      next = min(max(current + step, 0), rows.count - 1)
    } else {
      next = step > 0 ? 0 : rows.count - 1
    }
    entry = rows[next].id
    index = next
  }

  public mutating func reconcile(with rows: [TimelineEntryRow]) {
    guard let entry else { return }
    if let found = rows.firstIndex(where: { $0.id == entry }) {
      index = found
      return
    }
    guard let index, !rows.isEmpty else {
      self.entry = nil
      self.index = nil
      return
    }
    let fallback = min(index, rows.count - 1)
    self.entry = rows[fallback].id
    self.index = fallback
  }

  /// Likes act only on a directly rendered post in the focused entry. Navigation targets and
  /// embedded quotes do not provide an interaction target.
  public func focusedPost(in rows: [TimelineEntryRow]) -> PostRowModel? {
    guard let entry, let row = rows.first(where: { $0.id == entry }) else { return nil }
    return Self.post(in: row)
  }
  static func post(in row: TimelineEntryRow) -> PostRowModel? {
    for child in row.children {
      if case .post(let post) = child.content, post.available, let id = post.id,
        !id.postID.isEmpty
      {
        return post
      }
    }
    return nil
  }

  /// Where opening the focused row leads: its first available post, user or notification target.
  public func route(in rows: [TimelineEntryRow]) -> AppRoute? {
    guard let entry, let row = rows.first(where: { $0.id == entry }) else { return nil }
    return Self.destination(in: row)
  }
  static func destination(in row: TimelineEntryRow) -> AppRoute? {
    for child in row.children {
      switch child.content {
      case .post(let post):
        if post.available, let id = post.id { return .post(id) }
      case .user(let user):
        if user.available { return .user(.id(user.id)) }
      case .list(let list): return .list(list.id)
      case .community(let community): return .community(community.id)
      case .topic(let topic): return .topic(topic.id)
      case .notification(let notification):
        let target = notification.target
        if let target { return .post(target) }
      case .trend(let trend):
        switch trend.target {
        case .story(let id): return .newsStory(id)
        case .search(let query): return .search(query: query, filter: nil)
        case nil: continue
        }
      case .gap, .label, .tile, .unavailable: continue
      }
    }
    return nil
  }

  /// Uses the already prepared index, while preserving keyboard changes made during preparation.
  mutating func reconcile(with ids: [EntryIdentity], indices: [EntryIdentity: Int]) {
    guard let entry else { return }
    if let found = indices[entry] {
      index = found
    } else if let index, !ids.isEmpty {
      let fallback = min(index, ids.count - 1)
      self.entry = ids[fallback]
      self.index = fallback
    } else {
      self.entry = nil
      index = nil
    }
  }

  mutating func move(by step: Int, in ids: [EntryIdentity], indices: [EntryIdentity: Int]) {
    guard !ids.isEmpty, step != 0 else { return }
    let next: Int
    if let entry, let current = indices[entry] {
      let (sum, overflow) = current.addingReportingOverflow(step)
      next = overflow ? (step > 0 ? ids.count - 1 : 0) : min(max(sum, 0), ids.count - 1)
    } else {
      next = step > 0 ? 0 : ids.count - 1
    }
    entry = ids[next]
    index = next
  }
}

/// The final local eligibility check shared by shortcut presentation and execution.
nonisolated enum TimelineKeyboardLike {
  static func target(
    _ post: PostRowModel?, owner: AccountRef, enabled: Bool, revealed: Set<String>
  ) -> PostRowModel? {
    guard enabled, let post, post.owner == owner, post.available, let id = post.id,
      !id.postID.isEmpty, post.filtered == nil || revealed.contains(id.postID)
    else { return nil }
    return post
  }
}
