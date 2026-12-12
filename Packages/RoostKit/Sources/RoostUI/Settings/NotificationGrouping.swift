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
  private nonisolated struct GroupSlot {
    let rowIndex: Int
    var mergeIndex: Int?
  }
  private nonisolated struct PendingMerge {
    let rowIndex: Int
    let kind: Kind
    let representative: TimelineEntryRow
    let first: NotificationRowModel
    var actors: [UserRowModel]
    var seenActors: Set<UserIdentity>
    var occurrences: [OccurrenceIdentity]
    var unread: Bool?
    var notificationSources: [String]

    init(
      rowIndex: Int, kind: Kind, representative: TimelineEntryRow, first: NotificationRowModel
    ) {
      self.rowIndex = rowIndex
      self.kind = kind
      self.representative = representative
      self.first = first
      self.actors = first.actors
      self.seenActors = [first.actors[0].id]
      self.occurrences = representative.occurrences
      self.unread = representative.unread
      self.notificationSources =
        representative.notificationSources.isEmpty
        ? [representative.id.entryID] : representative.notificationSources
    }

    mutating func append(_ row: TimelineEntryRow, notification: NotificationRowModel) {
      let actor = notification.actors[0]
      if seenActors.insert(actor.id).inserted { actors.append(actor) }
      if !row.occurrences.isEmpty {
        occurrences.append(contentsOf: row.occurrences)
      }
      unread =
        unread == true || row.unread == true
        ? true : (unread == false && row.unread == false ? false : nil)
      notificationSources.append(row.id.entryID)
    }

    func build() -> TimelineEntryRow {
      let text: AttributedString
      if actors.count > 1 {
        switch kind {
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
        ], occurrences: occurrences, unread: unread)
      merged.notificationSources = notificationSources
      return merged
    }
  }
  let rows: [TimelineEntryRow]
  let aliases: [String: String]

  init(_ input: [TimelineEntryRow]) {
    var rows: [TimelineEntryRow] = []
    var materialized = false
    var groups: [Key: GroupSlot] = [:]
    var merges: [PendingMerge] = []
    var aliases: [String: String] = [:]
    for index in input.indices {
      let row = input[index]
      guard let (key, next) = Self.groupable(row) else {
        if materialized { rows.append(row) }
        continue
      }
      guard var slot = groups[key] else {
        groups[key] = GroupSlot(rowIndex: materialized ? rows.count : index, mergeIndex: nil)
        if materialized { rows.append(row) }
        continue
      }
      if !materialized {
        materialized = true
        rows.append(contentsOf: input[..<index])
      }
      let mergeIndex: Int
      if let existing = slot.mergeIndex {
        mergeIndex = existing
      } else {
        let representative = rows[slot.rowIndex]
        guard case .notification(let first) = representative.children[0].content else {
          rows.append(row)
          continue
        }
        mergeIndex = merges.count
        slot.mergeIndex = mergeIndex
        groups[key] = slot
        merges.append(
          PendingMerge(
            rowIndex: slot.rowIndex, kind: key.kind, representative: representative, first: first))
      }
      merges[mergeIndex].append(row, notification: next)
      aliases[row.id.entryID] = merges[mergeIndex].representative.id.entryID
    }
    guard materialized else {
      self.rows = input
      self.aliases = [:]
      return
    }
    for merge in merges {
      rows[merge.rowIndex] = merge.build()
    }
    self.rows = rows
    self.aliases = aliases
  }

  private static func groupable(_ row: TimelineEntryRow) -> (Key, NotificationRowModel)? {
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
    return (Key(query: row.id.query, kind: kind, target: notification.target), notification)
  }
}
