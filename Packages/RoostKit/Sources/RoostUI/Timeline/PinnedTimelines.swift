import Foundation
public import RoostDomain
import RoostIdentity
import SwiftUI

/// A pinned topic, list or community offered in Home's timeline strip, in the server's pinned order.
public nonisolated struct PinnedTimelineItem: Sendable, Hashable, Identifiable {
  public let id: String
  public let title: String
  public let route: AppRoute
  public var symbol: String {
    switch route {
    case .list: "list.bullet"
    case .community: "person.3"
    case .customTimeline: "antenna.radiowaves.left.and.right"
    default: "number"
    }
  }

  public static func items(from rows: [TimelineEntryRow]) -> [PinnedTimelineItem] {
    rows.compactMap { row in
      guard let content = row.children.first?.content else { return nil }
      switch content {
      case .list(let list):
        return PinnedTimelineItem(
          id: row.id.entryID, title: list.name, route: .list(list.id))
      case .community(let community):
        return PinnedTimelineItem(
          id: row.id.entryID, title: community.name, route: .community(community.id))
      case .topic(let topic):
        return PinnedTimelineItem(
          id: row.id.entryID, title: topic.name, route: .topic(topic.id))
      default: return nil
      }
    }
  }
}

struct PinnedTimelineIcon: View {
  let symbol: String
  let identifier: String
  init(item: PinnedTimelineItem) {
    symbol = item.symbol
    identifier = "pinned-type-" + item.id
  }
  /// A custom source's row, beside the directory's lists, communities and topics.
  init(customSource id: UUID) {
    symbol = "antenna.radiowaves.left.and.right"
    identifier = "custom-source-type-" + id.uuidString
  }
  /// The space between the symbol and the row's title, on every page that lists timelines.
  static let spacing = ReadingStyle.columnSpacing
  var body: some View {
    // One text style for every symbol keeps their weight and optical size equal; a resizable
    // symbol would stretch each glyph to the frame by its own aspect ratio.
    Image(systemName: symbol).font(.title3).imageScale(.medium)
      .foregroundStyle(.primary).frame(width: 36, height: ReadingStyle.minimumTap)
      .accessibilityIdentifier(identifier)
  }
}
