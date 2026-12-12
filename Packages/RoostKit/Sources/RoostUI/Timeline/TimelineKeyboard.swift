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
      if let post = post(in: child) { return post }
    }
    return nil
  }

  static func post(in child: TimelineChildRow) -> PostRowModel? {
    guard case .post(let post) = child.content, post.available, let id = post.id,
      !id.postID.isEmpty
    else { return nil }
    return post
  }

  /// Where opening the focused row leads: its first available post, user or notification target.
  public func route(in rows: [TimelineEntryRow]) -> AppRoute? {
    guard let entry, let row = rows.first(where: { $0.id == entry }) else { return nil }
    return Self.destination(in: row)
  }

  static func destination(in row: TimelineEntryRow) -> AppRoute? {
    for child in row.children {
      if let route = destination(in: child) { return route }
    }
    return nil
  }

  static func destination(in child: TimelineChildRow) -> AppRoute? {
    switch child.content {
    case .post(let post):
      if post.available, let id = post.id { return .post(id) }
      return nil
    case .user(let user):
      if user.available { return .user(.id(user.id)) }
      return nil
    case .list(let list): return .list(list.id)
    case .community(let community): return .community(community.id)
    case .topic(let topic): return .topic(topic.id)
    case .notification(let notification):
      if let target = notification.target { return .post(target) }
      return nil
    case .trend(let trend):
      switch trend.target {
      case .story(let id): return .newsStory(id)
      case .search(let query): return .search(query: query, filter: nil)
      case nil: return nil
      }
    case .gap, .label, .tile, .unavailable: return nil
    }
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

/// Sparse off-main-thread keyboard target indices for multi-child module rows.
/// Single-child and empty rows resolve directly in O(1) without allocating per-row storage.
nonisolated struct TimelineKeyboardTargets: Sendable, Equatable {
  nonisolated struct Module: Sendable, Equatable {
    let postIndex: Int?
    let routeIndex: Int?
  }

  private(set) var modules: [Int: Module] = [:]

  static let empty = Self()

  var isEmpty: Bool { modules.isEmpty }

  mutating func set(_ module: Module?, at rowIndex: Int) {
    if let module {
      modules[rowIndex] = module
    } else if !modules.isEmpty {
      modules.removeValue(forKey: rowIndex)
    }
  }

  mutating func removeAll() {
    modules.removeAll()
  }

  func post(in rows: [TimelineEntryRow], at rowIndex: Int) -> PostRowModel? {
    guard rows.indices.contains(rowIndex) else { return nil }
    return post(in: rows[rowIndex], at: rowIndex)
  }

  func route(in rows: [TimelineEntryRow], at rowIndex: Int) -> AppRoute? {
    guard rows.indices.contains(rowIndex) else { return nil }
    return route(in: rows[rowIndex], at: rowIndex)
  }

  func post(in row: TimelineEntryRow, at rowIndex: Int) -> PostRowModel? {
    Self.post(in: row, module: modules[rowIndex])
  }

  func route(in row: TimelineEntryRow, at rowIndex: Int) -> AppRoute? {
    Self.route(in: row, module: modules[rowIndex])
  }

  static func post(in row: TimelineEntryRow, module: Module?) -> PostRowModel? {
    if row.children.count <= 1 {
      guard let child = row.children.first else { return nil }
      return TimelineKeyboardFocus.post(in: child)
    }
    guard let childIndex = module?.postIndex,
      row.children.indices.contains(childIndex)
    else { return nil }
    return TimelineKeyboardFocus.post(in: row.children[childIndex])
  }

  static func route(in row: TimelineEntryRow, module: Module?) -> AppRoute? {
    if row.children.count <= 1 {
      guard let child = row.children.first else { return nil }
      return TimelineKeyboardFocus.destination(in: child)
    }
    guard let childIndex = module?.routeIndex,
      row.children.indices.contains(childIndex)
    else { return nil }
    return TimelineKeyboardFocus.destination(in: row.children[childIndex])
  }

  static func moduleTargets(in row: TimelineEntryRow) -> Module? {
    guard row.children.count > 1 else { return nil }
    var postIndex: Int?
    var routeIndex: Int?
    for (childIndex, child) in row.children.enumerated() {
      if postIndex == nil, TimelineKeyboardFocus.post(in: child) != nil {
        postIndex = childIndex
      }
      if routeIndex == nil, TimelineKeyboardFocus.destination(in: child) != nil {
        routeIndex = childIndex
      }
      if postIndex != nil && routeIndex != nil { break }
    }
    return Module(postIndex: postIndex, routeIndex: routeIndex)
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
