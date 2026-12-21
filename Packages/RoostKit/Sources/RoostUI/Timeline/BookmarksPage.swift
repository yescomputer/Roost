import RoostDomain
import RoostIdentity
import SwiftUI

struct BookmarksPage: View {
  let account: AccountRef
  let reading: ReadingServices
  @Environment(\.timelinePageVisible) private var pageVisible
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @FocusState private var searchFocused: Bool
  @State private var text = ""
  /// An attachment kind filters the loaded bookmarks on the device. While one is chosen the
  /// field filters them too, as it does liked posts; with all posts it searches X as before.
  @State private var media = LoadedPostMedia.all
  @State private var search: BookmarkSearchModel
  init(account: AccountRef, reading: ReadingServices) {
    self.account = account
    self.reading = reading
    _search = State(initialValue: BookmarkSearchModel(owner: account))
  }
  var body: some View {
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
    // The search's source and any wait sit over the results as status bars, under which the
    // rows scroll, as every timeline's statuses do; they are not a block above the list.
    .pageStatusBars(edge: .top) {
      VStack(spacing: 0) {
        if search.source != .server {
          LocalRequestCooldownNotice(cooldown: search.cooldown, bar: true)
        }
        LoadedPostMediaStatusBar(media: media) { media = .all }
        BookmarkSearchSourceBanner(
          source: search.source, cooldownWaiting: search.cooldown.waiting, retry: submit,
          searchAgain: searchOnXAgain)
      }
      .animation(ReadingStyle.motion(reduced: reduceMotion), value: search.source)
      .animation(ReadingStyle.motion(reduced: reduceMotion), value: media)
    }
    .stackedTimelineNavigation(
      query: search.source == .server
        ? (search.serverQuery ?? QueryIdentity(account: account.id, timeline: .bookmarks))
        : QueryIdentity(account: account.id, timeline: .bookmarks),
      account: account
    )
    .searchable(text: $text, prompt: searchPrompt)
    .searchFocused($searchFocused)
    .onSubmit(of: .search, submit)
    // Clearing the field keeps the submitted results while it is still being edited; leaving
    // the search (Cancel, or the field losing focus empty) returns to all bookmarks.
    .onChange(of: text) {
      if media == .all { endSearchIfLeft() } else { filterLoaded() }
    }
    .onChange(of: searchFocused) { endSearchIfLeft() }
    .onChange(of: media) { chooseMedia() }
    // A page that opens again starts without a filter; the one chosen here still applies.
    .onChange(of: search.library.phase) { filterLoaded() }
    .toolbar {
      ToolbarItem(placement: .primaryAction) { LoadedPostFilterMenu(media: $media) }
    }
    .onChange(of: account) {
      text = ""
      media = .all
      search.stop()
      if search.owner != account {
        search = BookmarkSearchModel(owner: account)
      }
    }

  }
  private var searchPrompt: Text {
    media == .all ? Text("Search bookmarks on X") : Text("Search loaded bookmarks")
  }
  /// An X search and an attachment filter never show together: choosing a kind returns to the
  /// loaded bookmarks and filters them by it and by the field's words; all posts ends the
  /// filter and leaves the words in the field for a search on X.
  private func chooseMedia() {
    if media != .all, search.source != .library {
      search.submit("", owner: account)
    }
    filterLoaded()
  }
  private func filterLoaded() {
    if media != .all {
      search.library.filterLoadedPosts(LoadedPostFilter(text: text, media: media))
    } else if search.library.localSearchMedia != .all {
      // Without a kind the field searches X, whose fallback filters loaded bookmarks itself.
      search.library.filterLoadedPosts(LoadedPostFilter())
    }
  }
  private func endSearchIfLeft() {
    if text.isEmpty && !searchFocused && !search.submitted.isEmpty {
      search.submit("", owner: account)
    }
  }
  private func submit() {
    searchFocused = false
    guard media == .all else { return }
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
    // Status bars above the results, in the one status bar look.
    if source == .server {
      PageStatusBar(systemImage: "magnifyingglass", Text("Source: X bookmark search"))
        .accessibilityIdentifier("bookmark-search-server-source")
    } else if source == .localFallback {
      PageStatusBar(
        tone: .failure,
        Text("X search failed. Showing loaded or cached bookmarks on this device.")
      ) {
        PageStatusBarButton("Retry search on X", identifier: "bookmark-search-retry") {
          retry()
        }
      }
      .accessibilityIdentifier("bookmark-search-local-source")
    } else if source == .localAfterEmpty {
      PageStatusBar(
        systemImage: "bookmark",
        Text(
          "X found no matching bookmarks. Showing matches from loaded bookmarks on this device.")
      ) {
        PageStatusBarButton("Search on X again", identifier: "bookmark-search-again") {
          searchAgain()
        }
        .disabled(cooldownWaiting)
      }
      .accessibilityIdentifier("bookmark-search-local-empty-fallback-source")
    }
  }
}
