import RoostDomain
import SwiftUI

/// How far back the reading history shown goes; the raw value is its number of days.
nonisolated enum ReadingHistoryPeriod: Int, CaseIterable, Sendable {
  case any = 0
  case day = 1
  case week = 7
  case month = 30

  func since(_ now: Date) -> Date? {
    self == .any ? nil : now.addingTimeInterval(-Double(rawValue) * 86_400)
  }
  var title: LocalizedStringKey {
    switch self {
    case .any: "Any time"
    case .day: "Last 24 hours"
    case .week: "Last 7 days"
    case .month: "Last 30 days"
    }
  }
}

extension ReadingHistoryKind {
  var historyTitle: LocalizedStringKey {
    switch self {
    case .text: "Text posts"
    case .photo: "Photos"
    case .gif: "GIFs"
    case .video: "Videos"
    case .article: "Articles"
    case .unknown: "Unknown type"
    }
  }
}

/// The toolbar menu that narrows the reading history by what a post holds and when it was read.
struct ReadingHistoryFilterMenu: View {
  @Binding var kind: ReadingHistoryKind?
  @Binding var period: ReadingHistoryPeriod

  var body: some View {
    ReadingMenu {
      Picker(selection: $kind) {
        Text("All types").tag(Optional<ReadingHistoryKind>.none)
        ForEach(ReadingHistoryKind.allCases, id: \.self) { value in
          Text(value.historyTitle).tag(Optional(value))
        }
      } label: {
        Text("Content type")
      }
      .pickerStyle(.inline)
      Picker(selection: $period) {
        ForEach(ReadingHistoryPeriod.allCases, id: \.self) { value in
          Text(value.title).tag(value)
        }
      } label: {
        Text("Read during")
      }
      .pickerStyle(.inline)
    } label: {
      Label(
        "Filter posts",
        systemImage: kind == nil && period == .any
          ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
    }
    .secondaryToolbarTool()
    .accessibilityIdentifier("history-filter")
  }
}

/// The status bar over a filtered reading history: the filters in effect and the way back to all.
struct ReadingHistoryFilterStatusBar: View {
  @Binding var kind: ReadingHistoryKind?
  @Binding var period: ReadingHistoryPeriod

  var body: some View {
    if let message {
      PageStatusBar(systemImage: "line.3.horizontal.decrease.circle", message) {
        PageStatusBarButton("Show all", identifier: "history-filter-show-all") {
          kind = nil
          period = .any
        }
      }
      .accessibilityIdentifier("history-filter-status")
    }
  }
  private var message: Text? {
    switch (kind, period) {
    case (nil, .any): nil
    case (let kind?, .any): Text(kind.historyTitle)
    case (nil, let period): Text(period.title)
    case (let kind?, let period): Text("\(Text(kind.historyTitle)) · \(Text(period.title))")
    }
  }
}
