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

/// A timeline's title after its kind's symbol, in the symbol column every symbol row shares
/// (`IconColumnLabelStyle`); at accessibility sizes the title alone takes the row.
struct PinnedTimelineLabel<Title: View>: View {
  let symbol: String
  let identifier: String
  @ViewBuilder let title: Title
  @Environment(\.dynamicTypeSize) private var dynamicType
  var body: some View {
    if dynamicType.isAccessibilitySize {
      title
    } else {
      Label {
        title
      } icon: {
        Image(systemName: symbol).accessibilityIdentifier(identifier)
      }
      .labelStyle(.iconColumn)
    }
  }
}

extension PinnedTimelineLabel where Title == Text {
  init(item: PinnedTimelineItem) {
    symbol = item.symbol
    identifier = "pinned-type-" + item.id
    title = Text(verbatim: item.title)
  }
}

extension PinnedTimelineLabel {
  /// A custom source's row, beside the directory's lists, communities and topics.
  init(customSource id: UUID, @ViewBuilder title: () -> Title) {
    symbol = "antenna.radiowaves.left.and.right"
    identifier = "custom-source-type-" + id.uuidString
    self.title = title()
  }
}

/// The add or remove mark that leads a row of an editor whose rows join or leave a set (the
/// bottom bar's tabs, Home's pinned timelines): the system edit control's look, a white mark on
/// green or red, overhanging the line instead of making the row taller. A mark that can't act
/// now is gray.
struct RowEditMark: View {
  let adding: Bool
  var enabled = true
  var body: some View {
    Image(systemName: adding ? "plus.circle.fill" : "minus.circle.fill")
      .imageScale(.large)
      .symbolRenderingMode(.palette)
      .foregroundStyle(.white, enabled ? (adding ? Color.green : Color.red) : Color.secondary)
      .padding(.vertical, -ReadingStyle.inlineGap)
      .accessibilityHidden(true)
  }
}
