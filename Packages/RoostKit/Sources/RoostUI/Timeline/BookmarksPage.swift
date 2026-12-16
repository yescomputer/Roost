import RoostDomain
import RoostIdentity
import SwiftUI

struct BookmarksPage: View {
  let account: AccountRef
  let reading: ReadingServices
  @Environment(\.timelinePageVisible) private var pageVisible
  @FocusState private var searchFocused: Bool
  @State private var text = ""
  @State private var search: BookmarkSearchModel
  init(account: AccountRef, reading: ReadingServices) {
    self.account = account
    self.reading = reading
    _search = State(initialValue: BookmarkSearchModel(owner: account))
  }
  var body: some View {
    VStack(spacing: 0) {
      if search.source != .server {
        LocalRequestCooldownNotice(cooldown: search.cooldown).readingColumn()
      }
      BookmarkSearchSourceBanner(
        source: search.source, cooldownWaiting: search.cooldown.waiting, retry: submit,
        searchAgain: searchOnXAgain)
      ZStack {
        TimelinePageView(
          query: QueryIdentity(account: account.id, timeline: .bookmarks),
          account: account, reader: reading.reader, images: reading.images,
          environment: reading.network.environment, seen: reading.seen,
          model: search.library, showsLoadedSearch: false
        )
        .ownsNavigationChrome(false)
        .useLoadedContentOnly(search.source != .library)
        .opacity(search.source == .server ? 0 : 1)
        .allowsHitTesting(search.source != .server).accessibilityHidden(search.source == .server)
        .environment(\.timelinePageVisible, pageVisible && search.source != .server)
        if search.source == .server, let query = search.serverQuery {
          let generation = search.generation
          TimelinePageView(
            query: query, account: account, reader: reading.reader, images: reading.images,
            environment: reading.network.environment, seen: reading.seen, model: search.server,
            showsLoadedSearch: false
          )
          .ownsNavigationChrome(false)
          .id(generation)
          .onChange(of: search.server.phase) {
            search.serverChanged(generation: generation, owner: account)
          }
          .onChange(of: search.server.state?.loads, initial: true) {
            search.serverChanged(generation: generation, owner: account)
          }
          .onChange(of: search.server.awaitingRefresh) {
            search.serverChanged(generation: generation, owner: account)
          }
          .onChange(of: search.server.state?.lastRefresh) {
            search.serverChanged(generation: generation, owner: account)
          }
          .onChange(of: search.server.cooldown.until) {
            search.serverChanged(generation: generation, owner: account)
          }
        }
      }
    }
    .stackedTimelineNavigation(
      query: search.source == .server
        ? (search.serverQuery ?? QueryIdentity(account: account.id, timeline: .bookmarks))
        : QueryIdentity(account: account.id, timeline: .bookmarks),
      account: account
    )
    .searchable(text: $text, prompt: Text("Search bookmarks on X"))
    .searchFocused($searchFocused)
    .onSubmit(of: .search, submit)
    // Clearing the field keeps the submitted results while it is still being edited; leaving
    // the search (Cancel, or the field losing focus empty) returns to all bookmarks.
    .onChange(of: text) { endSearchIfLeft() }
    .onChange(of: searchFocused) { endSearchIfLeft() }
    .onChange(of: account) {
      text = ""
      search.stop()
      if search.owner != account {
        search = BookmarkSearchModel(owner: account)
      }
    }

  }
  private func endSearchIfLeft() {
    if text.isEmpty && !searchFocused && !search.submitted.isEmpty {
      search.submit("", owner: account)
    }
  }
  private func submit() {
    searchFocused = false
    search.submit(text, owner: account)
  }
  private func searchOnXAgain() {
    let query =
      text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? search.submitted : text
    text = query
    searchFocused = false
    search.submit(query, owner: account)
  }
}

struct BookmarkSearchSourceBanner: View {
  let source: BookmarkSearchSource
  let cooldownWaiting: Bool
  let retry: () -> Void
  let searchAgain: () -> Void

  var body: some View {
    if source == .server {
      Text("Source: X bookmark search").font(.caption).foregroundStyle(.secondary)
        .readingColumn().accessibilityIdentifier("bookmark-search-server-source")
    } else if source == .localFallback {
      VStack(alignment: .leading, spacing: 4) {
        Text("X search failed. Showing loaded or cached bookmarks on this device.")
          .accessibilityIdentifier("bookmark-search-local-source")
        Button(action: retry) {
          Text("Retry search on X").minimumTapTarget(alignment: .leading)
        }.accessibilityIdentifier("bookmark-search-retry")
      }.font(.caption).readingColumn()
    } else if source == .localAfterEmpty {
      VStack(alignment: .leading, spacing: 4) {
        Text(
          "X found no matching bookmarks. Showing matches from loaded bookmarks on this device."
        )
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("bookmark-search-local-empty-fallback-source")
        Button(action: searchAgain) {
          Text("Search on X again").minimumTapTarget(alignment: .leading)
        }
        .disabled(cooldownWaiting)
        .accessibilityIdentifier("bookmark-search-again")
      }.font(.caption).readingColumn()
    }
  }
}
