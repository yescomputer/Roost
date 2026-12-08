import Foundation
import RoostIdentity

/// Rebuild from the complete retained window, rather than grouping each incoming page.
/// The store, archive, server text, unread flags and wire identities remain authoritative.
nonisolated struct NotificationGrouping {
  private enum Kind: Hashable { case follow, like, repost }
  private struct Key: Hashable {
    let query: QueryIdentity
    let kind: Kind
    let target: PostIdentity?
  }
  let rows: [TimelineEntryRow]
  let aliases: [String: String]

  init(_ input: [TimelineEntryRow]) {
    var rows: [TimelineEntryRow] = []
    var groups: [Key: Int] = [:]
    var aliases: [String: String] = [:]
    for row in input {
      guard let key = Self.key(row), case .notification(let next) = row.children[0].content
      else {
        rows.append(row)
        continue
      }
      guard let index = groups[key], case .notification(let first) = rows[index].children[0].content
      else {
        groups[key] = rows.count
        rows.append(row)
        continue
      }
      let representative = rows[index]
      var seen = Set(first.actors.map(\.id))
      let actors = first.actors + next.actors.filter { seen.insert($0.id).inserted }
      let text: AttributedString
      if actors.count > 1 {
        switch key.kind {
        case .follow:
          text = AttributedString(String(localized: "\(actors.count) people followed you"))
        case .like:
          text = AttributedString(String(localized: "\(actors.count) people liked your post"))
        case .repost:
          text = AttributedString(String(localized: "\(actors.count) people reposted your post"))
        }
      } else {
        text = first.text
      }
      var merged = TimelineEntryRow(
        id: representative.id, pinned: representative.pinned,
        children: [
          TimelineChildRow(
            id: representative.children[0].id,
            content: .notification(
              NotificationRowModel(
                text: text, target: first.target, icon: first.icon, actors: actors,
                createdAt: first.createdAt, contextText: first.contextText)))
        ], occurrences: representative.occurrences + row.occurrences,
        unread: representative.unread == true || row.unread == true
          ? true : (representative.unread == false && row.unread == false ? false : nil))
      merged.notificationSources =
        (representative.notificationSources.isEmpty
          ? [representative.id.entryID] : representative.notificationSources) + [row.id.entryID]
      rows[index] = merged
      aliases[row.id.entryID] = representative.id.entryID
    }
    self.rows = rows
    self.aliases = aliases
  }

  private static func key(_ row: TimelineEntryRow) -> Key? {
    guard row.id.query.timeline == .notifications, !row.pinned, !row.preservesContext,
      row.windowGaps.isEmpty, row.children.count == 1,
      case .notification(let notification) = row.children[0].content,
      notification.canGroupLocally, notification.actors.count == 1
    else { return nil }
    let kind: Kind
    switch notification.icon {
    case "person_icon", "people_icon":
      guard notification.target == nil else { return nil }
      kind = .follow
    case "heart_icon" where notification.target != nil: kind = .like
    case "retweet_icon" where notification.target != nil: kind = .repost
    default: return nil
    }
    return Key(query: row.id.query, kind: kind, target: notification.target)
  }
}
