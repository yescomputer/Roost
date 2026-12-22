import RoostDomain
import RoostIdentity
import SwiftUI

struct ReadingHistoryView: View {
  let account: AccountRef
  @State private var model: ReadingHistoryModel
  @State private var text = ""
  @State private var kind: ReadingHistoryKind?
  @State private var period = 0
  @State private var confirmingClear = false
  @State private var pendingDays: Int?
  @State private var confirmingRetention = false
  @State private var initialized = false
  @Environment(\.dynamicTypeSize) private var typeSize
  @State private var width: CGFloat = 0

  init(account: AccountRef, store: any ReadingHistoryStoring) {
    self.account = account
    model = ReadingHistoryModel(store: store, owner: account)
  }
  private var query: ReadingHistoryQuery {
    ReadingHistoryQuery(
      text: text, kind: kind,
      since: period == 0 ? nil : Date().addingTimeInterval(-Double(period) * 86_400))
  }
  private var searchKey: String { text + "\n" + (kind?.rawValue ?? "") + "\n" + String(period) }
  var body: some View {
    ReadingList {
      // The filters take one compact row at regular sizes, so the first screen is mostly
      // history; at accessibility sizes each keeps its own labelled row. Either way a filter is
      // a menu that shows its value in the accent (colour rule 3).
      Section {
        if typeSize.isAccessibilitySize {
          filter(
            Text("Content type"), value: Text(kind?.historyTitle ?? "All types"),
            selection: $kind
          ) { typeOptions }
          .accessibilityIdentifier("history-type")
          filter(Text("Read during"), value: Text(periodTitle), selection: $period) {
            periodOptions
          }
          .accessibilityIdentifier("history-period")
        } else {
          HStack(spacing: ReadingStyle.groupGap) {
            filter(
              Text("Content type"), value: Text(kind?.historyTitle ?? "All types"),
              selection: $kind
            ) { typeOptions }
            .accessibilityIdentifier("history-type")
            filter(Text("Read during"), value: Text(periodTitle), selection: $period) {
              periodOptions
            }
            .accessibilityIdentifier("history-period")
            Spacer(minLength: 0)
          }
          // Lines up with the rows' text below it; the row itself takes no background.
          .listRowBackground(Color.clear)
        }
      }
      if model.failed {
        Section {
          StatusRow(
            tone: .failure, Text("Reading history could not be updated."),
            retry: RetryAction { Task { await model.load(query) } })
        }
      }
      if model.unreadableCount > 0 {
        StatusRow(tone: .unknown, Text("Some saved history could not be read."))
      }
      if model.entries.isEmpty && !model.loading && !model.failed {
        // An empty history is the page's state, not a row under the "Most recently read" header.
        Section {
          PageState(
            empty: Text(emptyTitle), systemImage: "clock",
            description: Text("Only locally recorded posts from this account appear here."))
        }
        .listRowBackground(Color.clear)
      }
      Section {
        ForEach(model.entries) { entry in
          NavigationLink(value: AppRoute.post(entry.id)) {
            HistoryEntryLabel(entry: entry, account: account)
          }
          .accessibilityIdentifier("history-post-" + entry.id.postID)
          .swipeActions(allowsFullSwipe: false) {
            Button("Remove from history", role: .destructive) {
              Task { await model.erase(entry.id) }
            }
          }
          // The same removal without swiping, for VoiceOver, pointers and keyboards.
          .readingContextMenu {
            Button("Remove from history", systemImage: "trash", role: .destructive) {
              Task { await model.erase(entry.id) }
            }
          }
          .disabled(model.changing)
        }
        if model.loading { InlineState(loading: Text("Loading history…")) }
        if model.hasMore {
          Button("Older history") { Task { await model.load(model.query, more: true) } }
            .disabled(model.loading || model.changing)
            .accessibilityIdentifier("history-older")
        }
      } header: {
        if !model.entries.isEmpty { Text("Most recently read") }
      }
      Section {
      } footer: {
        Text(
          "Posts visible for at least one second are recorded on this device. Search covers saved text and authors. Older records may have no saved summary."
        )
        Text(
          "History is separate from cached pages. Clearing it removes local summaries and leaves saved drafts and posts on X unchanged. Up to 10,000 posts are kept per account."
        )
      }
    }
    // On a wide screen the list keeps the timeline's reading width, so opening a post from it
    // does not change the column's width.
    .contentMargins(
      .horizontal, max(0, (width - ReadingStyle.readingWidth) / 2), for: .scrollContent
    )
    .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width = $0 }
    .navigationTitle("Reading history")
    // Retention and clearing sit in the bar: at the end of up to 10,000 rows they were hard to
    // reach, and the bottom rows sat under the tab bar.
    .toolbar {
      ToolbarItem(placement: .primaryAction) {
        ReadingMenu {
          Picker(
            "Keep reading history", systemImage: "clock",
            selection: Binding(
              get: { model.retentionDays },
              set: { days in
                pendingDays = days
                if days < model.retentionDays {
                  confirmingRetention = true
                } else {
                  Task { await model.retain(days: days) }
                }
              })
          ) {
            ForEach([7, 30, 90], id: \.self) { days in Text("\(days) days").tag(days) }
          }
          .pickerStyle(.menu)
          Divider()
          Button("Clear reading history", systemImage: "trash", role: .destructive) {
            confirmingClear = true
          }
          .accessibilityIdentifier("history-clear")
        } label: {
          Label("History options", systemImage: "ellipsis")
        }
        .secondaryToolbarTool()
        .disabled(model.changing)
        .accessibilityIdentifier("history-options")
      }
    }
    .alert("Shorten history retention?", isPresented: $confirmingRetention) {
      Button("Remove older history", role: .destructive) {
        if let pendingDays { Task { await model.retain(days: pendingDays) } }
      }
      Button("Cancel", role: .cancel) { pendingDays = nil }
    } message: {
      Text(
        "Records outside the new period will be removed immediately. Increasing the period later will not restore them."
      )
    }
    .alert("Clear reading history?", isPresented: $confirmingClear) {
      Button("Clear reading history", role: .destructive) { Task { await model.erase(nil) } }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("This removes only this account's local reading history. This cannot be undone.")
    }
    // The system's placement, as on every page that searches its own content.
    .searchable(text: $text, prompt: Text("Search saved text or author"))
    .refreshable { await model.load(query) }
    .task(id: account) {
      guard !initialized else {
        await model.refreshExisting()
        return
      }
      initialized = true
      await model.load(query)
    }
    .onChange(of: searchKey) { model.search(query) }

  }
  private var emptyTitle: LocalizedStringKey {
    if text.isEmpty && kind == nil && period == 0 {
      "No reading history"
    } else {
      "No matching history"
    }
  }
  @ViewBuilder private var typeOptions: some View {
    Text("All types").tag(Optional<ReadingHistoryKind>.none)
    ForEach(ReadingHistoryKind.allCases, id: \.self) { value in
      Text(value.historyTitle).tag(Optional(value))
    }
  }
  @ViewBuilder private var periodOptions: some View {
    Text("Any time").tag(0)
    Text("Last 24 hours").tag(1)
    Text("Last 7 days").tag(7)
    Text("Last 30 days").tag(30)
  }
  /// A filter as a menu of its choices. In the compact row it shows only its value; at
  /// accessibility sizes its own row names it, as a settings picker does.
  private func filter<Value: Hashable, Options: View>(
    _ title: Text, value: Text, selection: Binding<Value>, @ViewBuilder options: () -> Options
  ) -> some View {
    ReadingMenu {
      Picker(selection: selection) {
        options()
      } label: {
        title
      }
    } label: {
      if typeSize.isAccessibilitySize {
        MenuPickerLabel {
          title
        } value: {
          value
        }
      } else {
        MenuValueLabel { value.lineLimit(1) }
      }
    }
    .accessibilityLabel(title)
    .accessibilityValue(value)
  }
  private var periodTitle: LocalizedStringKey {
    switch period {
    case 1: "Last 24 hours"
    case 7: "Last 7 days"
    case 30: "Last 30 days"
    default: "Any time"
    }
  }
}

private struct HistoryEntryLabel: View {
  let entry: ReadingHistoryEntry
  let account: AccountRef
  /// The timeline's sizes, so the in-app text size scales history as it scales posts.
  @Environment(\.readingDisplay.typography) private var typography
  var body: some View {
    VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
      if let content = entry.content {
        if content.authorName != nil || content.authorHandle != nil {
          // "Name @handle · 2h" on one line, as a timeline row reads.
          HStack(alignment: .firstTextBaseline, spacing: ReadingStyle.inlineGap) {
            if let name = content.authorName {
              Text(name).font(typography.name).lineLimit(1).layoutPriority(1)
            }
            if let handle = content.authorHandle {
              Text("@\(handle)").font(typography.metadata).foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Group {
              Text(verbatim: "·").accessibilityHidden(true)
              ReadingDate(date: entry.lastObservedAt)
            }
            .font(typography.metadata).foregroundStyle(.secondary).fixedSize()
          }
        }
        if let text = content.text, !HistorySummaryText.preview(text).isEmpty {
          HistorySummaryText(entry: entry, account: account, original: text)
        } else {
          // A post without words still says what it was.
          Group {
            if let title = content.linkTitle {
              Text(verbatim: title)
            } else {
              Text(content.wordlessTitle)
            }
          }
          .font(typography.body).foregroundStyle(.secondary).lineLimit(2)
          .accessibilityIdentifier("history-wordless-summary")
        }
        if content.authorName == nil, content.authorHandle == nil {
          ReadingDate(date: entry.lastObservedAt).font(typography.metadata)
            .foregroundStyle(.secondary)
        }
      } else {
        Text(status).font(typography.name)
        Text("Open the post to check its current availability.")
          .font(typography.metadata).foregroundStyle(.secondary)
        // The same row rule as posts and drafts: relative this week, then the date.
        ReadingDate(date: entry.lastObservedAt)
          .font(typography.metadata).foregroundStyle(.secondary)
      }
    }
    .padding(.vertical, ReadingStyle.inlineGap)

  }
  private var status: LocalizedStringKey {
    switch entry.status {
    case .saved, .missing: "No saved summary"
    case .unavailable: "Post unavailable"
    case .deleted: "Post deleted"
    }
  }
}

nonisolated extension ReadingHistoryContent {
  /// Names a post that has neither words nor a titled link, by what it carries.
  var wordlessTitle: LocalizedStringResource {
    if kinds.contains(.article) { return "Article" }
    if kinds.contains(.video) { return "Video" }
    if kinds.contains(.gif) { return "GIF" }
    if kinds.contains(.photo) { return "Photo" }
    return "Post without text"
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
