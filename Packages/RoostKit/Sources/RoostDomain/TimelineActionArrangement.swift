public import Foundation

/// Actions available in a timeline post's bottom action bar.
public enum TimelinePostAction: String, Sendable, CaseIterable, Hashable, Codable {
  case reply, repost, like, bookmark, views, share
}

/// Validated order and visibility for timeline post action bar controls.
/// Every action appears exactly once in `order`; at least one action remains visible.
public struct TimelineActionArrangement: Sendable, Hashable, Codable {
  public static let defaultOrder: [TimelinePostAction] = [
    .reply, .repost, .like, .bookmark, .views, .share,
  ]
  public static let defaultHidden: Set<TimelinePostAction> = [.views, .share]
  public static let defaultValue = TimelineActionArrangement(
    uncheckedOrder: defaultOrder, hidden: defaultHidden)

  public let order: [TimelinePostAction]
  public let hidden: Set<TimelinePostAction>

  private init(uncheckedOrder order: [TimelinePostAction], hidden: Set<TimelinePostAction>) {
    self.order = order
    self.hidden = hidden
  }

  public init?(order: [TimelinePostAction], hidden: Set<TimelinePostAction> = []) {
    guard order.count == TimelinePostAction.allCases.count,
      Set(order).count == TimelinePostAction.allCases.count,
      hidden.count < TimelinePostAction.allCases.count
    else { return nil }
    self.order = order
    self.hidden = hidden
  }

  /// Compact stored format: comma-separated action names in order, prefixing hidden actions with `-`.
  public init?(storedValue: String) {
    let parts = storedValue.split(separator: ",", omittingEmptySubsequences: false)
    guard parts.count == TimelinePostAction.allCases.count else { return nil }
    var decodedOrder: [TimelinePostAction] = []
    var decodedHidden: Set<TimelinePostAction> = []
    decodedOrder.reserveCapacity(parts.count)
    for part in parts {
      let isHidden = part.hasPrefix("-")
      let raw = isHidden ? String(part.dropFirst()) : String(part)
      guard let action = TimelinePostAction(rawValue: raw) else { return nil }
      decodedOrder.append(action)
      if isHidden { decodedHidden.insert(action) }
    }
    self.init(order: decodedOrder, hidden: decodedHidden)
  }

  public var storedValue: String {
    order.map { action in
      hidden.contains(action) ? "-" + action.rawValue : action.rawValue
    }.joined(separator: ",")
  }

  public var visibleActions: [TimelinePostAction] {
    order.filter { !hidden.contains($0) }
  }

  public var isDefault: Bool { self == Self.defaultValue }

  public func isVisible(_ action: TimelinePostAction) -> Bool {
    !hidden.contains(action)
  }

  public func canHide(_ action: TimelinePostAction) -> Bool {
    !hidden.contains(action) && visibleActions.count > 1
  }

  public func setting(_ action: TimelinePostAction, visible: Bool) -> Self? {
    var nextHidden = hidden
    if visible {
      nextHidden.remove(action)
    } else {
      nextHidden.insert(action)
    }
    return Self(order: order, hidden: nextHidden)
  }

  public func moving(_ action: TimelinePostAction, by offset: Int) -> Self? {
    guard let index = order.firstIndex(of: action) else { return nil }
    let target = index + offset
    guard order.indices.contains(target), target != index else { return nil }
    var next = order
    next.remove(at: index)
    next.insert(action, at: target)
    return Self(order: next, hidden: hidden)
  }

  public func moving(fromOffsets source: IndexSet, toOffset destination: Int) -> Self? {
    guard !source.isEmpty, source.allSatisfy({ order.indices.contains($0) }) else { return nil }
    var next = order
    let moved = source.sorted().map { next[$0] }
    for index in source.sorted(by: >) { next.remove(at: index) }
    let removedBeforeDestination = source.filter { $0 < destination }.count
    let target = max(0, min(next.count, destination - removedBeforeDestination))
    next.insert(contentsOf: moved, at: target)
    return Self(order: next, hidden: hidden)
  }
}
