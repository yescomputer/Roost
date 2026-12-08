import Foundation
import RoostIdentity

/// Keeps occurrence identity, order and unrelated posts while replacing one list's summary.
enum ListTimelineProjection {
  static func entries(
    _ entries: [TimelineEntry], deleted: Set<String>, updated: [String: ListSummary]
  ) -> [TimelineEntry] {
    func item(_ content: TimelineItemContent) -> TimelineItemContent? {
      guard case .list(let list) = content else { return content }
      if deleted.contains(list.id) { return nil }
      return .list(updated[list.id]?.keepingMembership(of: list) ?? list)
    }
    return entries.compactMap { entry in
      let content: TimelineEntryContent
      switch entry.content {
      case .item(let value):
        guard let value = item(value) else { return nil }
        content = .item(value)
      case .module(let children):
        let values = children.compactMap { child -> TimelineModuleItem? in
          guard let value = item(child.content) else { return nil }
          return TimelineModuleItem(id: child.id, content: value, feedback: child.feedback)
        }
        guard !values.isEmpty else { return nil }
        content = .module(values)
      }
      var updated = entry
      updated.content = content
      return updated
    }
  }
}
