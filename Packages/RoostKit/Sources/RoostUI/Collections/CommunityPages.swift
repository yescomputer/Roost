/// Bounded least-recently-used retention for hidden timeline pages. Always keeps the most
/// recently visited key and evicts the oldest unused key once `limit` is exceeded.
public nonisolated struct RetainedPages<Key: Hashable & Sendable>: Sendable, Equatable {
  public let limit: Int
  /// Retained keys ordered from least recently used to most recently used.
  public private(set) var order: [Key] = []

  public init(limit: Int = 4) {
    self.limit = max(1, limit)
  }

  @discardableResult
  public mutating func visit(_ key: Key) -> [Key] {
    if let existing = order.firstIndex(of: key) {
      order.remove(at: existing)
    }
    order.append(key)
    guard order.count > limit else { return [] }
    let overflow = order.count - limit
    let evicted = Array(order.prefix(overflow))
    order.removeFirst(overflow)
    return evicted
  }

  @discardableResult
  public mutating func removeAll(where shouldRemove: (Key) -> Bool) -> [Key] {
    var removed: [Key] = []
    order.removeAll { key in
      if shouldRemove(key) {
        removed.append(key)
        return true
      }
      return false
    }
    return removed
  }

  public mutating func removeAll() {
    order.removeAll()
  }

  public func contains(_ key: Key) -> Bool {
    order.contains(key)
  }

  public var count: Int { order.count }
}

#if os(iOS)
  import RoostDomain
  import RoostIdentity
  import SwiftUI

  /// The account's Communities: the communities it joined, posts from them, and Explore across
  /// communities by topic. Each visited section keeps its own page up to a bounded LRU limit,
  /// as a profile's sections do.
  struct CommunitiesPage: View {
    private static let maxRetainedPages = 4
    private enum Section: Hashable { case joined, posts, explore }
    let account: AccountRef
    let reading: ReadingServices
    @Environment(\.openRoute) private var openRoute
    @Environment(\.timelinePageVisible) private var active
    @State private var section = Section.joined
    @State private var feedSort = "recent"
    @State private var topic: String?
    @State private var visited = RetainedPages<QueryIdentity>(limit: maxRetainedPages)
    @State private var topicsBox = OwnedTimelinePageModel()
    private var topics: TimelinePageModel { topicsBox.model }
    @Environment(\.scenePhase) private var scenePhase

    private var selected: QueryIdentity {
      switch section {
      case .joined:
        QueryIdentity(account: account.id, timeline: .communities, owner: account.id.userID)
      case .posts:
        QueryIdentity(
          account: account.id, timeline: .communitiesFeed, owner: account.id.userID,
          sort: feedSort)
      case .explore:
        QueryIdentity(
          account: account.id, timeline: .communitiesExplore, owner: account.id.userID,
          child: topic)
      }
    }
    private var topicQuery: QueryIdentity {
      QueryIdentity(account: account.id, timeline: .communityTopics, owner: account.id.userID)
    }

    var body: some View {
      ZStack {
        ForEach(visited.order.sorted { key($0) < key($1) }, id: \.self) { query in
          TimelinePageView(
            query: query, account: account, reader: reading.reader, images: reading.images,
            environment: reading.network.environment, seen: reading.seen
          )
          .ownsNavigationChrome(false)
          .environment(\.timelinePageVisible, active && selected == query)
          .opacity(selected == query ? 1 : 0)
          .allowsHitTesting(selected == query)
          .accessibilityHidden(selected != query)
        }
      }
      .pageSegments {
        // The posts' order is a menu at the end of the sections' row, not a second row of
        // segments; its slot keeps one width so the segments stay put between sections.
        HStack(alignment: .center, spacing: ReadingStyle.cardInset) {
          Picker("Communities", selection: $section) {
            Text("Joined").tag(Section.joined)
            Text("Posts").tag(Section.posts)
            Text("Explore").tag(Section.explore)
          }
          .categoryPickerStyle()
          .accessibilityIdentifier("communities-section")
          Menu {
            Picker("Sort posts", selection: $feedSort) {
              Text("Latest").tag("recent")
              Text("Trending").tag("trending")
            }
          } label: {
            MenuValueLabel { Text(feedSort == "trending" ? "Trending" : "Latest") }
              .font(.subheadline)
          }
          .fixedSize()
          .opacity(section == .posts ? 1 : 0).allowsHitTesting(section == .posts)
          .accessibilityHidden(section != .posts)
          .accessibilityLabel(Text("Sort posts"))
          .accessibilityIdentifier("communities-feed-sort")
        }
        .readingColumn()
        if section == .explore { topicChips }
      }
      .stackedTimelineNavigation(query: nil, account: account)
      .toolbar {
        ToolbarItem(placement: .primaryAction) {
          Button {
            openRoute?.open(.communityDiscovery)
          } label: {
            Label("Discover communities", systemImage: "person.3")
          }
          .accessibilityIdentifier("communities-discover")
        }
      }
      .onChange(of: selected, initial: true) { visited.visit(selected) }
      .onChange(of: section) {
        guard section == .explore, !topics.owns(query: topicQuery, account: account) else {
          return
        }
        topics.start(
          query: topicQuery, account: account, reader: reading.reader, exposureActive: false,
          sceneActive: scenePhase == .active, path: reading.network.path)
      }
      .onChange(of: scenePhase) {
        if let topics = topicsBox.existing {
          topics.sceneActivity(scenePhase == .active, renderingID: topics.renderingID)
        }
      }
    }

    private func key(_ query: QueryIdentity) -> String {
      [query.timeline.rawValue, query.sort, query.child ?? ""].joined(separator: "\u{1F}")
    }

    /// X's topics for Explore; All shows every community's popular posts.
    private var topicChips: some View {
      let names: [TopicTimelineSummary] =
        topics.owns(query: topicQuery, account: account)
        ? topics.rows.flatMap(\.children).compactMap {
          if case .topic(let topic) = $0.content { topic } else { nil }
        } : []
      // The chips scroll to the screen's edges, but start at the reading column's leading edge,
      // under the segments, on an iPad as on a phone.
      return ScrollView(.horizontal) {
        HStack(spacing: ReadingStyle.columnSpacing) {
          chip(String(localized: "All"), id: nil)
          ForEach(names, id: \.id) { chip($0.name, id: $0.id) }
          if topics.phase == .opening || topics.state?.loads[.refresh].isLoading == true {
            ProgressView()
          }
        }
        .controlSize(.regular).buttonBorderShape(.capsule)
        .padding(.horizontal, ReadingStyle.pageInset)
      }
      .scrollIndicators(.hidden)
      .frame(maxWidth: ReadingStyle.readingWidth).frame(maxWidth: .infinity)
      .accessibilityIdentifier("communities-topics")
    }

    /// The chosen topic is the prominent capsule; the others are bordered.
    @ViewBuilder private func chip(_ title: String, id: String?) -> some View {
      if topic == id {
        Button(title) { topic = id }.buttonStyle(.borderedProminent)
          .accessibilityAddTraits(.isSelected)
      } else {
        Button(title) { topic = id }.buttonStyle(.bordered)
      }
    }
  }

  /// A community's members, or its moderators.
  struct CommunityMembersPage: View {
    let account: AccountRef
    let community: String
    let reading: ReadingServices
    @Environment(\.timelinePageVisible) private var active
    @State private var moderators = false
    @State private var visited: Set<Bool> = [false]

    var body: some View {
      ZStack {
        ForEach(Array(visited).sorted { !$0 && $1 }, id: \.self) { moderators in
          TimelinePageView(
            query: query(moderators), account: account, reader: reading.reader,
            images: reading.images, environment: reading.network.environment,
            seen: reading.seen
          )
          .ownsNavigationChrome(false)
          .environment(\.timelinePageVisible, active && self.moderators == moderators)
          .opacity(self.moderators == moderators ? 1 : 0)
          .allowsHitTesting(self.moderators == moderators)
          .accessibilityHidden(self.moderators != moderators)
        }
      }
      .pageSegments {
        Picker("Members", selection: $moderators) {
          Text("All").tag(false)
          Text("Moderators").tag(true)
        }
        .categoryPickerStyle().readingColumn()
        .accessibilityIdentifier("community-members-mode")
      }
      .stackedTimelineNavigation(query: nil, account: account)
      .onChange(of: moderators) { visited.insert(moderators) }
    }

    private func query(_ moderators: Bool) -> QueryIdentity {
      QueryIdentity(
        account: account.id, timeline: .communityMembers, owner: community,
        child: moderators ? "moderators" : nil)
    }
  }

  /// X's own search within one community, by relevance or recency. It covers the community on
  /// X, unlike the search of loaded posts on the community's page.
  struct CommunitySearchPage: View {
    let account: AccountRef
    let community: String
    let reading: ReadingServices
    @State private var text: String
    @State private var submitted: String
    @State private var sort = "top"
    @FocusState private var focused: Bool

    init(account: AccountRef, community: String, initialQuery: String?, reading: ReadingServices) {
      self.account = account
      self.community = community
      self.reading = reading
      _text = State(initialValue: initialQuery ?? "")
      _submitted = State(initialValue: initialQuery ?? "")
    }

    var body: some View {
      Group {
        if submitted.isEmpty {
          ContentUnavailableView(
            "Search this community", systemImage: "magnifyingglass",
            description: Text("X searches this community’s posts.")
          )
          .frame(maxHeight: .infinity)
        } else {
          TimelinePageView(
            query: QueryIdentity(
              account: account.id, timeline: .communitySearch, owner: community, sort: sort,
              filter: submitted),
            account: account, reader: reading.reader, images: reading.images,
            environment: reading.network.environment, seen: reading.seen
          )
          // A new search or order replaces the page's query in place, as any page input does.
        }
      }
      .pageSegments {
        // The field searches from the keyboard; the order is a menu at the row's end, as every
        // other order is, not a second row of segments.
        HStack(spacing: ReadingStyle.cardInset) {
          // Clearing empties the field for a new word; the results stay until it is searched.
          CapsuleSearchField(
            Text("Search this community"), text: $text, focus: $focused,
            fieldIdentifier: "community-search-text",
            clearIdentifier: "community-search-text-clear", submit: submit,
            clear: {
              text = ""
              focused = true
            })
          Menu {
            Picker("Sort", selection: $sort) {
              Text("Top").tag("top")
              Text("Latest").tag("latest")
            }
          } label: {
            MenuValueLabel { Text(sort == "top" ? "Top" : "Latest") }.font(.subheadline)
          }
          .fixedSize()
          .accessibilityLabel(Text("Sort"))
          .accessibilityValue(Text(sort == "top" ? "Top" : "Latest"))
          .accessibilityIdentifier("community-search-sort")
        }
        .readingColumn()
      }
      .onAppear { if submitted.isEmpty { focused = true } }
    }

    private func submit() {
      let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !value.isEmpty, value.utf8.count <= 512 else { return }
      focused = false
      submitted = value
    }
  }
#endif
