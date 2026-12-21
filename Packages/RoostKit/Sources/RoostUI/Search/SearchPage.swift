import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

struct SearchPage: View {
  private struct RefinementSheet: Identifiable {
    let id = UUID()
    let draft: SearchRefinement
  }
  let account: AccountRef
  let reading: ReadingServices
  private let initialQuery: String?
  private let initialFilter: String?
  /// Opened from a profile: the search starts limited to this account's posts.
  private let initialAuthor: SearchAuthor?
  /// The field opens once, when a search from a profile first appears; coming back to the page
  /// leaves it as the person left it.
  @State private var openedField = false
  @Environment(\.openRoute) private var openRoute
  @State private var text: String
  @State private var filter: SearchResultFilter
  @State private var unsupportedFilter: Bool
  @State private var initialized = false
  @State private var model: SearchModel
  private var history: SearchHistoryModel { reading.searchHistory }
  @State private var confirmingClear = false
  @FocusState private var searchFocused: Bool
  /// The field is open, even while a menu or the keyboard has taken its focus.
  @State private var searchPresented = false
  @Environment(\.dynamicTypeSize) private var dynamicType
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var refinementSheet: RefinementSheet?
  @State private var refinement = SearchRefinement()
  /// X's own people and topic suggestions, next to this account's local search history.
  @State private var suggestions = SearchSuggestionModel()
  @State private var lastRefinedText: String?
  @State private var openingPerson = false
  /// The account's search languages, kept across openings of Advanced search.
  @State private var languages: SearchLanguagesModel
  init(
    account: AccountRef, reading: ReadingServices, initialQuery: String? = nil,
    initialFilter: String? = nil, initialAuthor: SearchAuthor? = nil
  ) {
    self.account = account
    self.reading = reading
    self.initialQuery = initialQuery
    self.initialFilter = initialFilter
    self.initialAuthor = initialAuthor
    _model = State(initialValue: SearchModel(author: initialAuthor))
    _languages = State(initialValue: SearchLanguagesModel(owner: account))
    // A navigation destination seeds a new editable search session; later edits belong to this view.
    text = initialQuery ?? ""
    filter = Self.filter(initialFilter) ?? .top
    unsupportedFilter = initialQuery != nil && Self.filter(initialFilter) == nil
  }
  private static var refinementPlacement: ToolbarItemPlacement {
    #if os(iOS)
      .topBarTrailing
    #else
      .primaryAction
    #endif
  }
  /// The system field in its usual place under the title. Over results it is kept open, so a
  /// search chosen from recent searches, suggestions, a trend or a link opens with its term in
  /// view even after the idle page had scrolled the field away. The idle page keeps the
  /// system's own behaviour: kept open there, the list under it gained a section's worth of
  /// space above its first card.
  static func fieldPlacement(showingResults: Bool) -> SearchFieldPlacement {
    #if os(iOS)
      showingResults ? .navigationBarDrawer(displayMode: .always) : .automatic
    #else
      .automatic
    #endif
  }
  private static var endSearchPlacement: ToolbarItemPlacement {
    #if os(iOS)
      .topBarLeading
    #else
      .navigation
    #endif
  }
  /// The six result types belong to a search: they show once the field opens or a search
  /// exists, so the idle page's Explore is not read as filtered by them.
  private var showsFilters: Bool {
    searchPresented || searchFocused || !text.isEmpty || model.selection != nil
      || unsupportedFilter || initialQuery != nil || model.author != nil
  }
  nonisolated enum Content: Equatable { case unsupported, results, authorIdle, idle }
  /// Which page the search shows. Results fade in over the idle page, without a movement of
  /// their own that would race the system field's. They leave at once (`endSearch`): results
  /// still leaving would be taken back by a search chosen again in that moment, at the place
  /// they were read to, with the field folded away (ba690600).
  nonisolated static func content(
    unsupportedFilter: Bool, selection: SearchSelection?, author: SearchAuthor?
  ) -> Content {
    if unsupportedFilter { return .unsupported }
    if selection != nil { return .results }
    return author != nil ? .authorIdle : .idle
  }
  /// Global suggestions and recent searches belong to whole-X search; while limited to one
  /// author, they stay hidden so they do not cover the author placeholder or mix global queries
  /// into the author's scope.
  nonisolated static func showsSuggestions(focused: Bool, author: SearchAuthor?) -> Bool {
    focused && author == nil
  }
  private var content: Content {
    Self.content(
      unsupportedFilter: unsupportedFilter, selection: model.selection, author: model.author)
  }
  static func contentAnimation(showingResults: Bool) -> Animation? {
    showingResults ? ReadingStyle.fade : nil
  }
  /// Ending a search: the results, the result types and the room they took go in one frame,
  /// whatever animations the page has for its other changes.
  static func withoutAnimation(_ changes: () -> Void) {
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction, changes)
  }
  var body: some View {
    pageContent
      .animation(Self.contentAnimation(showingResults: model.selection != nil), value: content)
      // The six result types sit over the results as every page's segments do; when their titles
      // do not fit, or at accessibility sizes, they become the same menu picker as elsewhere.
      .pageSegments {
        if let author = model.author {
          SearchAuthorScope(
            author: author, owner: account, images: reading.images,
            environment: reading.network.environment, remove: removeAuthor,
            showAll: showAllPosts
          )
          .transition(.opacity)
        }
        if showsFilters {
          picker.categoryPickerStyle()
            .frame(maxWidth: .infinity, alignment: .leading)
            .readingColumn()
            .accessibilityIdentifier("search-filter")
            .transition(.opacity)
        }
      }
      // Opening the field brings the result types in and the page below makes room with them;
      // ending the search takes them away the same way.
      .animation(ReadingStyle.motion(reduced: reduceMotion), value: showsFilters)
      .animation(ReadingStyle.motion(reduced: reduceMotion), value: model.author)
      .stackedTimelineNavigation(
        query: unsupportedFilter ? nil : model.selection?.query, account: account
      )
      .searchable(
        text: $text, isPresented: $searchPresented,
        placement: Self.fieldPlacement(showingResults: model.selection != nil),
        prompt: "Search"
      )
      .toolbar {
        // The field names the submitted query, so ending the search sits in the bar instead of
        // a row of its own above the results: the system close mark, where a sheet's close
        // goes, so no title capsule crowds the account picture or pushes the title aside.
        if model.selection != nil, !unsupportedFilter, initialQuery == nil, initialAuthor == nil {
          ToolbarItem(placement: Self.endSearchPlacement) {
            // Not a confirming or composing action, so not the accent (D32).
            Button(role: .close, action: endSearch).secondaryToolbarTool()
              .accessibilityLabel(Text("End search"))
              .accessibilityIdentifier("search-end")
          }
        }
        // Advanced search is a page action, in the bar where it stays reachable from the
        // idle page too.
        ToolbarItem(placement: Self.refinementPlacement) {
          Button {
            var draft =
              lastRefinedText == text
              ? refinement
              : SearchRefinement(term: text.isEmpty ? model.selection?.keywords ?? "" : text)
            // The author moves into the form's own field, where it can be changed like the rest.
            if let author = model.author { draft.author = author.username }
            searchFocused = false
            refinementSheet = RefinementSheet(draft: draft)
          } label: {
            Label("Advanced search", systemImage: "slider.horizontal.3")
          }
          .secondaryToolbarTool()
          .accessibilityIdentifier("search-refinements")
        }
      }
      .sheet(item: $refinementSheet) { sheet in
        SearchRefinementView(
          draft: sheet.draft, owner: account, source: reading.searchLanguages,
          languages: languages
        ) { draft, query in
          beginWithoutSavedFilter()
          refinement = draft
          lastRefinedText = query
          text = query
          unsupportedFilter = false
          model.dropAuthor()
          submit(query)
          searchFocused = false
          searchPresented = false
        }
      }
      .searchFocused($searchFocused)
      .scrollDismissesKeyboard(.interactively)
      .searchSuggestions {
        if Self.showsSuggestions(focused: searchFocused, author: model.author) {
          if exactUsername != nil || !suggestions.people.isEmpty || !suggestions.topics.isEmpty {
            Section("Suggestions") {
              if let username = exactUsername,
                !suggestions.people.contains(where: { $0.username.lowercased() == username })
              {
                Button {
                  openUsername(username)
                } label: {
                  Label {
                    Text("Open @\(username)")
                  } icon: {
                    suggestionIcon("person.crop.circle")
                  }
                  .foregroundStyle(.primary)
                }
                .accessibilityIdentifier("search-open-username")
              }
              ForEach(suggestedPeople) { person in
                Button {
                  // Closing native suggestions can submit the field while navigation starts.
                  openingPerson = true
                  searchFocused = false
                  open(person)
                } label: {
                  Label {
                    VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
                      Text(person.name).foregroundStyle(.primary)
                      Text("@" + person.username).font(ReadingStyle.metadata)
                        .foregroundStyle(.secondary)
                    }
                  } icon: {
                    ReadingAvatar(
                      url: person.avatarURL, owner: account, images: reading.images,
                      environment: reading.network.environment, diameter: ReadingStyle.smallAvatar)
                  }
                }
                .foregroundStyle(.primary)
                .accessibilityIdentifier("search-suggestion-person-" + person.id.userID)
              }
              ForEach(suggestions.topics, id: \.self) { topic in
                Button {
                  beginWithoutSavedFilter()
                  searchFocused = false
                  searchPresented = false
                  text = topic
                  submit(topic)
                } label: {
                  Label {
                    Text(topic)
                  } icon: {
                    suggestionIcon("number")
                  }
                  .foregroundStyle(.primary)
                }
                .accessibilityIdentifier("search-suggestion-topic-" + topic)
              }
            }.tint(.primary)
          }
          ForEach(history.matches(text, current: filter)) { entry in
            Button {
              choose(entry)
            } label: {
              HStack {
                Label {
                  Text(entry.term)
                } icon: {
                  suggestionIcon("clock")
                }
                Spacer()
                Text(entry.filter.title).font(.caption).foregroundStyle(.secondary)
              }
            }.foregroundStyle(.primary)
          }
          if !history.entries.isEmpty {
            Button("Clear search history", role: .destructive) { confirmingClear = true }
              .accessibilityIdentifier("clear-search-history-suggestions")
          }
        }
      }
      .onChange(of: text) {
        // The field reports its own clearing on Cancel. Restoring inside that same update left
        // the field blank above the kept results, so the restore waits for the update to finish.
        // Only a cleared field with kept results can need it; typing spawns no task.
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, model.selection != nil {
          Task { restoreCancelledInput() }
        }
        schedule()
      }
      .alert("Clear recent searches?", isPresented: $confirmingClear) {
        Button("Clear search history", role: .destructive) {
          withAnimation(ReadingStyle.motion(reduced: reduceMotion)) { history.clear() }
        }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text("This removes this account’s recent searches from this device.")
      }
      .onChange(of: searchFocused) {
        if searchFocused {
          openingPerson = false
          schedule()
        } else {
          suggestions.cancel()
          Task { restoreCancelledInput() }
        }
      }
      .onChange(of: searchPresented) {
        if !searchPresented {
          suggestions.cancel()
          Task { restoreCancelledInput() }
        }
      }
      .onChange(of: filter) {
        unsupportedFilter = false
        if initialized, let selection = model.selection, model.isSubmitted(text) {
          if selection.query.child != filter.queryFilter { submit(text) }
        } else {
          schedule()
        }
      }
      .onChange(of: reading.preferences.accountState) { initialize() }
      .onSubmit(of: .search) {
        if !unsupportedFilter, !openingPerson {
          beginWithoutSavedFilter()
          submit(text)
          searchFocused = false
          searchPresented = false
        }
      }
      .onAppear {
        openingPerson = false
        // A search from a profile opens ready for its keywords, and asks X nothing until then.
        if initialAuthor != nil, !openedField {
          openedField = true
          searchPresented = true
          searchFocused = true
        }
      }
      .task(id: account) {
        model.bind(account)
        if languages.owner != account { languages = SearchLanguagesModel(owner: account) }
        history.reload()
        initialize()
        schedule()
      }
      .onChange(of: history.enabled) { history.reload() }
      .onDisappear {
        suggestions.cancel()
      }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("search-page")
  }
  @ViewBuilder private var pageContent: some View {
    if unsupportedFilter {
      unsupportedFilterView
    } else if let selection = model.selection {
      SearchResultsStack(
        selection: selection, reader: reading.reader, images: reading.images,
        environment: reading.network.environment, seen: reading.seen)
    } else if let author = model.author {
      SearchAuthorIdlePage(author: author)
    } else {
      idlePage
    }
  }
  private var unsupportedFilterView: some View {
    ContentUnavailableView {
      Label("Search filter unavailable", systemImage: "slider.horizontal.3")
    } description: {
      Text("Choose a filter above or open this search on X.")
    } actions: {
      Button("Use Top results") {
        unsupportedFilter = false
        filter = .top
        model.submit(text: text, filter: filter.queryFilter, account: account)
      }
      .emptyStateAction()
      if let url = externalSearch {
        Link("Open on X", destination: url)
          .failureRetryStyle()
          .environment(\.openURL, OpenURLAction { _ in .systemAction })
      }
    }
  }
  /// Before a search, the page offers Explore and the discovery directories, then this
  /// device's recent searches.
  private var idlePage: some View {
    SearchIdlePage(
      account: account, explore: reading.explore,
      recent: history.entries, historyFailed: history.enabled && history.failed,
      retryHistory: { history.reload() }, choose: choose, remove: removeRecent,
      clear: { confirmingClear = true })
  }
  /// Symbols take the avatar's width, so suggestion and history titles start at one edge.
  private func suggestionIcon(_ systemImage: String) -> some View {
    Image(systemName: systemImage).frame(width: ReadingStyle.smallAvatar)
  }
  private func removeRecent(_ entry: RecentSearch) {
    withAnimation(ReadingStyle.motion(reduced: reduceMotion)) { history.remove(entry) }
  }
  /// Leaves the results for the page before a search; the category stays as chosen.
  private func endSearch() {
    Self.withoutAnimation {
      model.cancel()
      text = ""
      searchFocused = false
      searchPresented = false
    }
    suggestions.cancel()
  }
  private func choose(_ entry: RecentSearch) {
    beginWithoutSavedFilter()
    unsupportedFilter = false
    text = entry.term
    // A search limited to an author finds posts; people and lists keep the filter on screen.
    if Self.filters(author: model.author).contains(entry.filter) { filter = entry.filter }
    submit(entry.term)
    searchFocused = false
    searchPresented = false
  }
  /// Submits `text` in the current scope and keeps it as a recent search: the query as sent,
  /// author included, so choosing it again repeats the same search.
  private func submit(_ text: String) {
    model.submit(text: text, filter: filter.queryFilter, account: account)
    if let selection = model.selection { history.record(selection.query.filter, filter: filter) }
  }
  /// The keyboard's Search key needs text; a search of all the author's posts needs none.
  private var showAllPosts: (() -> Void)? {
    guard text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !model.isSubmitted("")
    else { return nil }
    return searchAllPosts
  }
  private func searchAllPosts() {
    beginWithoutSavedFilter()
    text = ""
    submit("")
    searchFocused = false
    searchPresented = false
  }
  private func removeAuthor() {
    let searched = model.selection != nil
    withAnimation(ReadingStyle.motion(reduced: reduceMotion)) {
      model.removeAuthor(text: text, filter: filter.queryFilter, account: account)
    }
    if searched, let selection = model.selection {
      history.record(selection.query.filter, filter: filter)
    } else {
      schedule()
    }
  }
  /// The result types a search can show. People and lists are not posts, so a search limited
  /// to one author's posts leaves them out.
  static func filters(author: SearchAuthor?) -> [SearchResultFilter] {
    author == nil ? SearchResultFilter.allCases : [.top, .latest, .photos, .videos]
  }
  private var picker: some View {
    Picker("Search filter", selection: $filter) {
      ForEach(Self.filters(author: model.author), id: \.self) { filter in
        Text(filter.title).tag(filter)
      }
    }
  }
  /// A search the person starts before the account's saved filter is read uses the filter on
  /// screen; the saved one then no longer replaces it.
  private func beginWithoutSavedFilter() {
    if !initialized { initialized = true }
  }
  private func initialize() {
    guard !initialized else { return }
    if initialQuery == nil, initialAuthor == nil {
      guard reading.preferences.account == account,
        reading.preferences.accountState == .ready || reading.preferences.accountState == .failed
      else { return }
      filter = reading.preferences.searchFilter(for: account)
    }
    initialized = true
    if initialQuery != nil, !unsupportedFilter {
      model.submit(text: text, filter: filter.queryFilter, account: account)
    } else {
      schedule()
    }
  }
  private func schedule() {
    guard initialized, !unsupportedFilter else { return }
    model.update(text: text, filter: filter.queryFilter, account: account)
    if Self.showsSuggestions(focused: searchFocused, author: model.author) {
      suggestions.update(text: text, account: account, source: reading.typeahead)
    } else {
      suggestions.cancel()
    }
  }
  /// Cancel can clear the field before or after focus changes. Merely dismissing the keyboard
  /// leaves a nonempty unfinished edit alone; explicit clearing has already removed selection.
  private func restoreCancelledInput() {
    guard !searchFocused, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      let selection = model.selection, selection.account == account
    else { return }
    text = selection.keywords
    filter = Self.filter(selection.query.child) ?? .top
  }
  private var exactUsername: String? {
    SearchModel.profileUsername(in: text, peopleOnly: filter == .people)
  }
  private var suggestedPeople: [TypeaheadUser] {
    guard let username = exactUsername,
      let index = suggestions.people.firstIndex(where: { $0.username.lowercased() == username })
    else { return suggestions.people }
    var people = suggestions.people
    let matched = people.remove(at: index)
    people.insert(matched, at: 0)
    return people
  }
  private func openUsername(_ username: String) {
    openingPerson = true
    searchFocused = false
    suggestions.cancel()
    openRoute?.open(.user(.username(username)))
  }
  /// A suggested person opens that profile instead of typing a query.
  private func open(_ person: TypeaheadUser) {
    openRoute?.open(.user(.id(person.id)))
  }
  static func filter(_ raw: String?) -> SearchResultFilter? {
    switch raw {
    case nil: .top
    case "live": .latest
    case "user": .people
    case "image": .photos
    case "video": .videos
    case "list": .lists
    default: nil
    }
  }
  private var externalSearch: URL? {
    var parts = URLComponents()
    parts.scheme = "https"
    parts.host = "x.com"
    parts.path = "/search"
    parts.queryItems = [
      URLQueryItem(name: "q", value: text), URLQueryItem(name: "f", value: initialFilter),
    ].filter { $0.value != nil }
    return parts.url
  }
}

/// Keeps each visited result category mounted inside one submitted `(account, term)` search
/// session so switching tabs preserves its page and reading position without re-fetching,
/// while a new query term or account switch replaces the stack cleanly.
struct SearchResultsStack: View {
  private struct Session: Hashable {
    let account: AccountRef
    let term: String
  }

  let selection: SearchSelection
  let reader: TimelineReader
  let images: any ImageLoading
  let environment: MediaEnvironment
  var seen: (any SeenStoring)? = nil

  @Environment(\.timelinePageVisible) private var pageVisible
  @State private var visitedSession: Session?
  @State private var visitedFilters: [SearchResultFilter] = []
  @State private var keyboardSelection = ReadingKeyboardSelection()

  var body: some View {
    let session = Session(account: selection.account, term: selection.query.filter)
    let activeFilter = SearchPage.filter(selection.query.child) ?? .top
    let tabs: [SearchResultFilter] =
      if visitedSession == session {
        visitedFilters.contains(activeFilter) ? visitedFilters : visitedFilters + [activeFilter]
      } else {
        [activeFilter]
      }
    ZStack {
      ForEach(tabs, id: \.self) { tab in
        let isSelected = tab == activeFilter
        let tabQuery = QueryIdentity(
          account: selection.account.id, timeline: .search, child: tab.queryFilter,
          filter: selection.query.filter)
        TimelinePageView(
          query: tabQuery, account: selection.account, reader: reader,
          images: images, environment: environment, seen: seen
        )
        .ownsNavigationChrome(false)
        .environment(\.timelinePageVisible, pageVisible && isSelected)
        .keptPage(selected: isSelected)
      }
    }
    .id(session)
    .environment(\.readingKeyboardSelection, keyboardSelection)
    .onChange(of: selection, initial: true) { _, next in
      let nextSession = Session(account: next.account, term: next.query.filter)
      let nextFilter = SearchPage.filter(next.query.child) ?? .top
      if visitedSession != nextSession {
        visitedSession = nextSession
        visitedFilters = [nextFilter]
      } else if !visitedFilters.contains(nextFilter) {
        visitedFilters.append(nextFilter)
      }
      keyboardSelection.select(next.query, owner: next.account)
    }
  }
}
