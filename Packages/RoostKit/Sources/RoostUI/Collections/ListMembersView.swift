import Foundation
import RoostDomain
import RoostIdentity
import RoostPlatform
import SwiftUI

#if os(iOS)
  struct ListMembersView: View {
    let list: String
    let owner: AccountRef
    let reading: ReadingServices
    let collections: CollectionServices
    /// Members, X's suggested people for the owner's list, or a people search to add from.
    private nonisolated enum Mode: Hashable, Sendable { case members, suggested, find }
    private nonisolated struct ListScope: Hashable, Sendable {
      let list: String
      let owner: AccountRef
    }
    private struct ScopedHeader {
      let scope: ListScope
      let summary: ListSummary
    }
    private nonisolated struct SearchScope: Hashable, Sendable {
      let list: String
      let owner: AccountRef
      let mode: Mode
    }
    private struct ScopedSearch: Equatable {
      let scope: SearchScope
      let query: String
    }
    @State private var headerState: ScopedHeader?
    @State private var mode: Mode
    @State private var submittedState: ScopedSearch?
    @State private var knownMembers = ListKnownMembersStore()

    init(
      list: String, owner: AccountRef, reading: ReadingServices, collections: CollectionServices,
      startFindingPeople: Bool = false
    ) {
      self.list = list
      self.owner = owner
      self.reading = reading
      self.collections = collections
      _mode = State(initialValue: startFindingPeople ? .find : .members)
    }

    private var manager: ListManagementModel { collections.listManagement }
    private var scope: ListScope { ListScope(list: list, owner: owner) }
    private var searchScope: SearchScope { SearchScope(list: list, owner: owner, mode: mode) }
    private var searchTitle: LocalizedStringKey {
      mode == .find ? "Search people" : "Search members"
    }
    var body: some View {
      let currentScope = scope
      let currentSearchScope = searchScope
      let currentHeader = headerState?.scope == currentScope ? headerState?.summary : nil
      let activeSubmitted =
        submittedState?.scope == currentSearchScope ? submittedState?.query ?? "" : ""
      let canManage = currentHeader.map { manager.canManage($0, owner: owner) } ?? false
      VStack(spacing: 0) {
        if currentHeader?.ownerID == owner.id.userID, manager.available {
          Picker("Directory", selection: $mode) {
            Text("Members").tag(Mode.members)
            Text("Suggested").tag(Mode.suggested)
            Text("Find people").tag(Mode.find)
          }.categoryPickerStyle().padding(.vertical, 4).readingColumn()
            .accessibilityIdentifier("list-members-mode")
        }
        if mode != .suggested {
          ListMembersSearchBar(title: searchTitle, resetToken: currentSearchScope) { query in
            let next = ScopedSearch(scope: currentSearchScope, query: query)
            if submittedState != next { submittedState = next }
          }
        }
        ZStack {
          ListPeopleResults(
            query: QueryIdentity(account: owner.id, timeline: .listMembers, owner: list),
            list: list, owner: owner, reading: reading, collections: collections,
            localSearch: mode == .members ? activeSubmitted : "",
            memberDirectory: true, active: mode == .members, knownMembers: knownMembers,
            canManage: canManage,
            knownEmptyMembers: currentHeader?.memberCount == 0,
            findPeople: { mode = .find }
          )
          .equatable()
          .opacity(mode == .members ? 1 : 0).allowsHitTesting(mode == .members)
          .accessibilityHidden(mode != .members)
          if mode == .suggested {
            ListPeopleResults(
              query: QueryIdentity(account: owner.id, timeline: .listSuggestions, owner: list),
              list: list, owner: owner, reading: reading, collections: collections, localSearch: "",
              memberDirectory: false, suggestions: true, active: true,
              knownMembers: knownMembers, canManage: canManage
            )
            .equatable()
          }
          if mode == .find {
            if activeSubmitted.isEmpty {
              ContentUnavailableView(
                "Find people", systemImage: "person.crop.circle.badge.plus",
                description: Text("Submit a name or username to find people to add."))
            } else {
              ListPeopleResults(
                query: QueryIdentity(
                  account: owner.id, timeline: .search, child: "user", filter: activeSubmitted),
                list: list, owner: owner, reading: reading, collections: collections,
                localSearch: "",
                memberDirectory: false,
                active: true,
                knownMembers: knownMembers, canManage: canManage
              )
              .equatable()
            }
          }
        }
        ListManagementNotice(manager: manager).readingColumn()
      }
      .navigationTitle("Members").navigationBarTitleDisplayMode(.inline)
      // The list's name rides under the title instead of taking a row above the controls.
      .navigationSubtitle(Text(verbatim: currentHeader?.name ?? ""))
      .task(id: currentScope) {
        let refreshed = await manager.refresh(currentScope.list, owner: currentScope.owner)
        guard !Task.isCancelled, scope == currentScope else { return }
        if let refreshed {
          headerState = ScopedHeader(scope: currentScope, summary: refreshed)
        }
      }
      .onChange(of: currentScope) {
        headerState = nil
        knownMembers.clear(list: list, owner: owner)
      }
      .onChange(of: currentSearchScope) {
        submittedState = nil
      }
      .onChange(of: manager.revision) {
        if manager.owner == owner, let summary = manager.summaries[list] {
          headerState = ScopedHeader(scope: scope, summary: summary)
        }
      }
    }
  }

  /// Isolates draft search text and focus from `ListMembersView` so typing before submit
  /// does not invalidate the member directory or search results.
  private struct ListMembersSearchBar<ResetToken: Equatable>: View {
    let title: LocalizedStringKey
    let resetToken: ResetToken
    let onSubmit: (String) -> Void
    @State private var text = ""
    @FocusState private var searchFocused: Bool

    private func submitSearch() {
      onSubmit(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var body: some View {
      HStack(spacing: 8) {
        // Clearing empties the field for a new word; the results stay until it is searched.
        CapsuleSearchField(
          Text(title), text: $text, focus: $searchFocused,
          fieldIdentifier: "list-members-search",
          clearIdentifier: "list-members-search-clear", submit: submitSearch)
        Button(action: submitSearch) {
          Text("Search").minimumTapTarget()
        }
        .fixedSize()
      }
      .padding(.vertical, 6)
      .readingColumn()
      .onChange(of: resetToken) {
        text = ""
      }
    }
  }

  private struct ListPeopleResults: View, Equatable {
    private nonisolated struct TaskKey: Hashable, Sendable {
      let query: QueryIdentity
      let owner: AccountRef
    }
    private final class ProjectionMemo {
      var projection = ListPeopleProjection()
    }

    @Environment(\.readingDisplay.accent) private var readingAccent
    let query: QueryIdentity
    let list: String
    let owner: AccountRef
    let reading: ReadingServices
    let collections: CollectionServices
    let localSearch: String
    let memberDirectory: Bool
    var suggestions = false
    let active: Bool
    let knownMembers: ListKnownMembersStore
    let canManage: Bool
    var knownEmptyMembers = false
    var findPeople: (() -> Void)? = nil
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.timelinePageVisible) private var pageVisible
    @State private var model = TimelinePageModel()
    @State private var projection = ProjectionMemo()
    @State private var shown = false

    static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.query == rhs.query
        && lhs.list == rhs.list
        && lhs.owner == rhs.owner
        && lhs.reading.reader === rhs.reading.reader
        && lhs.reading.images === rhs.reading.images
        && lhs.reading.network === rhs.reading.network
        && lhs.collections.listManagement === rhs.collections.listManagement
        && lhs.localSearch == rhs.localSearch
        && lhs.memberDirectory == rhs.memberDirectory
        && lhs.suggestions == rhs.suggestions
        && lhs.active == rhs.active
        && lhs.knownMembers === rhs.knownMembers
        && lhs.canManage == rhs.canManage
        && lhs.knownEmptyMembers == rhs.knownEmptyMembers
        && (lhs.findPeople != nil) == (rhs.findPeople != nil)
    }

    private var manager: ListManagementModel { collections.listManagement }
    private var memberReadBarrier: ContinuousClock.Instant? {
      guard memberDirectory, manager.owner == owner else { return nil }
      return manager.readBarrier(for: query)
    }

    var body: some View {
      let owns = model.owns(query: query, account: owner)
      let baseKey = ListPeopleProjection.BaseKey(
        query: query, owner: owner, list: list, memberDirectory: memberDirectory,
        owns: owns, rowsRevision: model.rowsRevision, renderingID: model.renderingID)
      let overrides =
        memberDirectory || canManage
        ? ListPeopleProjection.overrides(
          for: list, owner: owner, managerOwner: manager.owner, membership: manager.membership)
        : nil
      let added =
        memberDirectory
        ? ListPeopleProjection.addedMembers(
          for: list, owner: owner, managerOwner: manager.owner, added: manager.addedMembers,
          overrides: overrides)
        : []
      let knownSnapshot = memberDirectory || !canManage ? nil : knownMembers.snapshot
      let projected = projection.projection.resolve(
        baseKey: baseKey, localSearch: localSearch, overrides: overrides, addedMembers: added,
        rows: { model.rows })
      let visible = projected.visible
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 0) {
          LocalRequestCooldownNotice(cooldown: model.cooldown).readingColumn()
          if visible.isEmpty {
            resultStatus(empty: true).containerRelativeFrame(.vertical)
          } else {
            resultStatus(empty: false)
          }
          ForEach(visible, id: \.id) { user in
            personRow(user, overrides: overrides, knownSnapshot: knownSnapshot)
            Divider()
          }
          if !visible.isEmpty { pageControls }
        }
      }
      .scrollBounceBehavior(.always, axes: .vertical)
      .accessibilityIdentifier(memberDirectory ? "list-members-results" : "list-people-results")
      .refreshable { await refreshDirectory() }
      .task(id: TaskKey(query: query, owner: owner)) {
        if model.owns(query: query, account: owner) {
          if let barrier = memberReadBarrier {
            model.reload(notBefore: barrier)
          } else {
            model.refreshIfOlder(than: TimelineRefreshGate())
          }
        } else {
          model.start(
            query: query, account: owner, reader: reading.reader,
            exposureActive: false,
            sceneActive: active && shown && scenePhase == .active && pageVisible,
            path: reading.network.path)
          if let barrier = memberReadBarrier {
            model.reload(notBefore: barrier)
          }
        }
      }
      .onChange(of: memberReadBarrier) {
        guard let barrier = memberReadBarrier, model.owns(query: query, account: owner) else {
          return
        }
        model.reload(notBefore: barrier)
      }
      .onAppear {
        shown = true
        activity()
      }
      .onDisappear {
        shown = false
        activity()
      }
      .onChange(of: scenePhase) { activity() }
      .onChange(of: active) { activity() }
      .onChange(of: pageVisible) { activity() }
      .onChange(of: reading.network.path) {
        model.networkPath(reading.network.path, renderingID: model.renderingID)
      }
      .onChange(of: baseKey, initial: true) {
        guard memberDirectory, let snapshot = projected.knownMembers else { return }
        knownMembers.update(snapshot)
      }
    }
    @ViewBuilder private func resultStatus(empty filteredIsEmpty: Bool) -> some View {
      if model.phase == .opening || model.state?.loads[.refresh].isLoading == true {
        ProgressView("Loading…").padding(.vertical).readingColumn()
      } else if failedRead || model.phase == .failed {
        ContentUnavailableView {
          Label("People could not be read", systemImage: "exclamationmark.circle")
        } description: {
          Text("Try again. Any loaded results are kept.")
        } actions: {
          if filteredIsEmpty {
            Button(readLatestTitle) { reloadDirectory() }
              .buttonStyle(.bordered)
              .disabled(model.cooldown.waiting)
              .accessibilityIdentifier("list-read-latest-members")
          }
        }
      } else if filteredIsEmpty, suggestions {
        ContentUnavailableView(
          "No suggestions right now", systemImage: "person.2",
          description: Text("X hasn’t suggested anyone for this list. Find people to add instead."))
      } else if filteredIsEmpty {
        let empty = ListPeopleEmptyState.resolve(
          memberDirectory: memberDirectory, searched: !localSearch.isEmpty,
          state: model.state,
          knownEmptyMembers: knownEmptyMembers)
        let hasMore = TimelineContinuation.hasMore(in: model.state)
        ContentUnavailableView {
          switch empty {
          case .noMembers: Label("No members yet", systemImage: "person.2")
          case .noMatchingMembers:
            Label("No matching members", systemImage: "magnifyingglass")
          case .notLoaded: Label("No members to show", systemImage: "person.2")
          case .noPeople: Label("No people found", systemImage: "person.2")
          }
        } description: {
          switch empty {
          case .noMembers: Text("Find people to add members to this list.")
          case .noMatchingMembers:
            if hasMore {
              Text("Load more members to include them in this search.")
            } else {
              Text("Try another name or username.")
            }
          case .notLoaded: Text("Read or load more members to check this list.")
          case .noPeople: Text("Try another name or username.")
          }
        } actions: {
          if empty == .notLoaded {
            Button("Read latest members") { reloadDirectory() }
              .buttonStyle(.bordered)
              .disabled(model.cooldown.waiting)
              .accessibilityIdentifier("list-read-latest-members")
            if hasMore {
              Button(loadMoreTitle) { model.load(.append) }
                .buttonStyle(.bordered)
                .disabled(model.cooldown.waiting || model.state?.loads[.append].isLoading == true)
            }
          } else if empty == .noMatchingMembers, hasMore {
            Button(loadMoreTitle) { model.load(.append) }
              .buttonStyle(.bordered)
              .disabled(model.cooldown.waiting || model.state?.loads[.append].isLoading == true)
          }
          if memberDirectory, localSearch.isEmpty, canManage, let findPeople {
            Button("Find people", action: findPeople).accessibilityIdentifier(
              "list-empty-find-people")
          }
        }
      }
    }
    @ViewBuilder private var pageControls: some View {
      if failedRead || model.phase == .failed {
        Button(readLatestTitle) { reloadDirectory() }.buttonStyle(.bordered).padding(.vertical)
          .readingColumn().disabled(model.cooldown.waiting)
          .accessibilityIdentifier("list-read-latest-members")
      }
      if TimelineContinuation.hasMore(in: model.state) {
        Button(loadMoreTitle) { model.load(.append) }
          .buttonStyle(.bordered).padding(.vertical).readingColumn()
          .disabled(model.cooldown.waiting || model.state?.loads[.append].isLoading == true)
      }
      if memberDirectory, !localSearch.isEmpty, TimelineContinuation.hasMore(in: model.state) {
        Text("Load more members to include them in this search.")
          .font(.footnote).foregroundStyle(.secondary).padding(.vertical).readingColumn()
      }
    }
    private var readLatestTitle: LocalizedStringKey {
      memberDirectory ? "Read latest members" : "Retry"
    }
    private var loadMoreTitle: LocalizedStringKey {
      memberDirectory
        ? "Load more members" : suggestions ? "Load more suggestions" : "Load more people"
    }
    private var failedRead: Bool {
      if case .failed = model.state?.loads[.refresh] { return true }
      if case .failed = model.state?.loads[.append] { return true }
      return false
    }
    private func refreshDirectory() async {
      if !model.owns(query: query, account: owner) || model.phase == .failed {
        model.start(
          query: query, account: owner, reader: reading.reader,
          exposureActive: false,
          sceneActive: active && shown && scenePhase == .active && pageVisible,
          path: reading.network.path)
        model.reload(notBefore: .now)
      } else {
        await model.refresh()
      }
    }
    private func reloadDirectory() {
      if !model.owns(query: query, account: owner) || model.phase == .failed {
        model.start(
          query: query, account: owner, reader: reading.reader,
          exposureActive: false,
          sceneActive: active && shown && scenePhase == .active && pageVisible,
          path: reading.network.path)
        model.reload(notBefore: .now)
      } else {
        model.reload()
      }
    }
    private func activity() {
      model.sceneActivity(
        active && shown && scenePhase == .active && pageVisible, renderingID: model.renderingID)
    }
    private func personRow(
      _ user: UserRowModel,
      overrides: [UserIdentity: Bool]?,
      knownSnapshot: ListKnownMembers?
    ) -> some View {
      HStack(alignment: .top, spacing: ReadingStyle.columnSpacing) {
        NavigationLink(value: AppRoute.user(.id(user.id))) {
          HStack(alignment: .top, spacing: ReadingStyle.columnSpacing) {
            ReadingAvatar(
              url: user.avatar, owner: owner, images: reading.images,
              environment: reading.network.environment)
            VStack(alignment: .leading, spacing: 4) {
              Text(user.name).font(ReadingStyle.name).lineLimit(1)
              if let username = user.username {
                Text("@\(username)").font(ReadingStyle.metadata).foregroundStyle(.secondary)
                  .lineLimit(1)
              }
              if let bio = user.bio { Text(bio).font(ReadingStyle.metadata).lineLimit(2) }
            }.frame(maxWidth: .infinity, alignment: .leading)
          }
        }.buttonStyle(.plain).frame(minHeight: ReadingStyle.minimumTap)
        if canManage, user.available {
          let member =
            memberDirectory
            ? true
            : ListPeopleProjection.isMember(
              user.id, list: list, owner: owner, overrides: overrides, knownMembers: knownSnapshot)
          let title =
            memberDirectory
            ? String(localized: "Remove")
            : member ? String(localized: "Added") : String(localized: "Add")
          let pending = manager.isBusy(list, user: user.id)
          BoundedPostButton(
            count: title,
            image: memberDirectory ? "minus" : member ? "checkmark" : "plus",
            tint: readingAccent,
            pending: pending, selected: false,
            identifier: memberDirectory
              ? "list-member-remove" : member ? "list-member-added" : "list-member-add",
            // A member is added back from the same page, so removing one needs no question.
            action: {
              let desired = !memberDirectory
              Task {
                await manager.changeMember(
                  desired, user: user.id, list: list, owner: owner,
                  profile: desired ? user : nil)
              }
            }
          )
          .fixedSize().frame(minHeight: ReadingStyle.minimumTap)
          .disabled(pending || (!memberDirectory && member))
        }
      }.padding(.horizontal, ReadingStyle.pageInset).padding(.vertical, ReadingStyle.rowTop)
        .frame(maxWidth: ReadingStyle.readingWidth).frame(maxWidth: .infinity).id(user.id)
    }
  }
#endif
