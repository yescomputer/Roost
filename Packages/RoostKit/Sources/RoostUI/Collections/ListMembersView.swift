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
    @State private var header: ListSummary?
    /// Members, X's suggested people for the owner's list, or a people search to add from.
    private enum Mode: Hashable { case members, suggested, find }
    @State private var mode: Mode
    @State private var text = ""
    @State private var submitted = ""
    @FocusState private var searchFocused: Bool
    @State private var knownMembers: Set<UserIdentity> = []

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
    private var searchTitle: LocalizedStringKey {
      mode == .find ? "Search people" : "Search members"
    }
    private func submitSearch() {
      submitted = text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private var canManage: Bool {
      header.map { manager.canManage($0, owner: owner) } ?? false
    }
    var body: some View {
      VStack(spacing: 0) {
        if let header {
          Text(header.name).font(.headline).padding(.top, 8).readingColumn()
        }
        if header?.ownerID == owner.id.userID, manager.available {
          Picker("Directory", selection: $mode) {
            Text("Members").tag(Mode.members)
            Text("Suggested").tag(Mode.suggested)
            Text("Find people").tag(Mode.find)
          }.categoryPickerStyle().padding(.vertical, 8).readingColumn()
            .accessibilityIdentifier("list-members-mode")
        }
        if mode != .suggested {
          HStack(spacing: 8) {
            // Clearing empties the field for a new word; the results stay until it is searched.
            CapsuleSearchField(
              Text(searchTitle), text: $text, focus: $searchFocused,
              fieldIdentifier: "list-members-search",
              clearIdentifier: "list-members-search-clear", submit: submitSearch)
            Button(action: submitSearch) {
              Text("Search").minimumTapTarget()
            }
            .fixedSize()
          }
          .padding(.vertical, 6)
          .readingColumn()
        }
        ZStack {
          ListPeopleResults(
            query: QueryIdentity(account: owner.id, timeline: .listMembers, owner: list),
            list: list, owner: owner, reading: reading, collections: collections,
            localSearch: mode == .members ? submitted : "",
            memberDirectory: true, active: mode == .members, knownMembers: $knownMembers,
            canManage: canManage,
            isMember: { user in manager.membership[list]?[user] ?? knownMembers.contains(user) },
            // A member is added back from the same page, so removing one needs no question.
            action: { user in
              Task { await manager.changeMember(false, user: user.id, list: list, owner: owner) }
            }, knownEmptyMembers: header?.memberCount == 0,
            findPeople: { mode = .find }
          )
          .opacity(mode == .members ? 1 : 0).allowsHitTesting(mode == .members)
          if mode == .suggested {
            ListPeopleResults(
              query: QueryIdentity(account: owner.id, timeline: .listSuggestions, owner: list),
              list: list, owner: owner, reading: reading, collections: collections, localSearch: "",
              memberDirectory: false, suggestions: true, active: true,
              knownMembers: $knownMembers, canManage: canManage,
              isMember: { user in manager.membership[list]?[user] ?? knownMembers.contains(user) },
              action: { user in
                Task { await manager.changeMember(true, user: user.id, list: list, owner: owner) }
              })
          }
          if mode == .find {
            if submitted.isEmpty {
              ContentUnavailableView(
                "Find people", systemImage: "person.crop.circle.badge.plus",
                description: Text("Submit a name or username to find people to add."))
            } else {
              ListPeopleResults(
                query: QueryIdentity(
                  account: owner.id, timeline: .search, child: "user", filter: submitted),
                list: list, owner: owner, reading: reading, collections: collections,
                localSearch: "",
                memberDirectory: false,
                active: true,
                knownMembers: $knownMembers, canManage: canManage,
                isMember: { user in manager.membership[list]?[user] ?? knownMembers.contains(user)
                },
                action: { user in
                  Task { await manager.changeMember(true, user: user.id, list: list, owner: owner) }
                })
            }
          }
        }
        ListManagementNotice(manager: manager).readingColumn()
      }
      .navigationTitle("Members").navigationBarTitleDisplayMode(.inline)
      .task(id: owner) { header = await manager.refresh(list, owner: owner) }
      .onChange(of: mode) {
        text = ""
        submitted = ""
      }
      .onChange(of: manager.revision) { header = manager.summaries[list] ?? header }
    }
  }

  private struct ListPeopleResults: View {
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
    @Binding var knownMembers: Set<UserIdentity>
    let canManage: Bool
    let isMember: (UserIdentity) -> Bool
    let action: (UserRowModel) -> Void
    var knownEmptyMembers = false
    var findPeople: (() -> Void)? = nil
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.timelinePageVisible) private var pageVisible
    @State private var model = TimelinePageModel()
    @State private var shown = false
    @State private var scroll = ScrollPosition(idType: UserIdentity.self)

    private var people: [UserRowModel] {
      guard model.owns(query: query, account: owner) else { return [] }
      return model.rows.flatMap(\.children).compactMap {
        // A confirmed removal leaves the loaded directory without another read.
        if case .user(let user) = $0.content, !memberDirectory || isMember(user.id) {
          return user
        }
        return nil
      }
    }
    private var filtered: [UserRowModel] {
      guard !localSearch.isEmpty else { return people }
      return people.filter {
        $0.name.localizedStandardContains(localSearch)
          || $0.username?.localizedStandardContains(localSearch) == true
      }
    }
    var body: some View {
      let visible = filtered
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 0) {
          LocalRequestCooldownNotice(cooldown: model.cooldown).readingColumn()
          if visible.isEmpty {
            resultStatus(empty: true).containerRelativeFrame(.vertical)
          } else {
            resultStatus(empty: false)
          }
          ForEach(visible, id: \.id) { user in
            personRow(user)
            Divider()
          }
          pageControls
        }
      }
      .accessibilityIdentifier(memberDirectory ? "list-members-results" : "list-people-results")
      .scrollPosition($scroll)
      .refreshable { await model.refresh() }
      .task(id: query) {
        if model.owns(query: query, account: owner) {
          model.refreshIfOlder(than: TimelineRefreshGate())
        } else {
          model.start(
            query: query, account: owner, reader: reading.reader,
            exposureActive: false,
            sceneActive: active && shown && scenePhase == .active && pageVisible,
            path: reading.network.path)
        }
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
      .onChange(of: model.rows) { if memberDirectory { knownMembers = Set(people.map(\.id)) } }
    }
    @ViewBuilder private func resultStatus(empty filteredIsEmpty: Bool) -> some View {
      if model.phase == .opening || model.state?.loads[.refresh].isLoading == true {
        ProgressView("Loading…").padding(.vertical).readingColumn()
      } else if failedRead || model.phase == .failed {
        ContentUnavailableView(
          "People could not be read", systemImage: "exclamationmark.circle",
          description: Text("Try again. Any loaded results are kept."))
      } else if filteredIsEmpty, suggestions {
        ContentUnavailableView(
          "No suggestions right now", systemImage: "person.2",
          description: Text("X hasn’t suggested anyone for this list. Find people to add instead."))
      } else if filteredIsEmpty {
        let empty = ListPeopleEmptyState.resolve(
          memberDirectory: memberDirectory, searched: !localSearch.isEmpty,
          state: model.state,
          knownEmptyMembers: knownEmptyMembers)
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
          case .noMatchingMembers: Text("Try another name or username.")
          case .notLoaded: Text("Read or load more members to check this list.")
          case .noPeople: Text("Try another name or username.")
          }
        } actions: {
          if memberDirectory, localSearch.isEmpty, canManage, let findPeople {
            Button("Find people", action: findPeople).accessibilityIdentifier(
              "list-empty-find-people")
          }
        }
      }
    }
    @ViewBuilder private var pageControls: some View {
      if failedRead || model.phase == .failed {
        Button("Read latest members") { model.reload() }.buttonStyle(.bordered).padding(.vertical)
          .readingColumn().disabled(model.cooldown.waiting)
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
    private var loadMoreTitle: LocalizedStringKey {
      memberDirectory
        ? "Load more members" : suggestions ? "Load more suggestions" : "Load more people"
    }
    private var failedRead: Bool {
      if case .failed = model.state?.loads[.refresh] { return true }
      if case .failed = model.state?.loads[.append] { return true }
      return false
    }
    private func activity() {
      model.sceneActivity(
        active && shown && scenePhase == .active && pageVisible, renderingID: model.renderingID)
    }
    private func actionTitle(_ user: UserIdentity) -> String {
      if memberDirectory { return String(localized: "Remove") }
      return isMember(user) ? String(localized: "Added") : String(localized: "Add")
    }
    private func personRow(_ user: UserRowModel) -> some View {
      HStack(alignment: .top, spacing: ReadingStyle.columnSpacing) {
        NavigationLink(value: AppRoute.user(.id(user.id))) {
          HStack(alignment: .top, spacing: ReadingStyle.columnSpacing) {
            ReadingAvatar(
              url: user.avatar, owner: owner, images: reading.images,
              environment: reading.network.environment)
            VStack(alignment: .leading, spacing: 4) {
              Text(user.name).font(ReadingStyle.name)
              if let username = user.username {
                Text("@\(username)").font(ReadingStyle.metadata).foregroundStyle(.secondary)
              }
              if let bio = user.bio { Text(bio).font(ReadingStyle.metadata).lineLimit(2) }
            }.frame(maxWidth: .infinity, alignment: .leading)
          }
        }.buttonStyle(.plain).frame(minHeight: 44)
        if canManage, user.available {
          let title = actionTitle(user.id)
          let pending = collections.listManagement.isBusy(list, user: user.id)
          BoundedPostButton(
            count: title,
            image: memberDirectory ? "minus" : isMember(user.id) ? "checkmark" : "plus",
            tint: readingAccent,
            pending: pending, selected: false,
            identifier: memberDirectory
              ? "list-member-remove" : isMember(user.id) ? "list-member-added" : "list-member-add",
            action: { action(user) }
          )
          .fixedSize().frame(minHeight: 44)
          .disabled(pending || (!memberDirectory && isMember(user.id)))
        }
      }.padding(.horizontal, ReadingStyle.pageInset).padding(.vertical, ReadingStyle.rowTop)
        .frame(maxWidth: ReadingStyle.readingWidth).frame(maxWidth: .infinity).id(user.id)
    }
  }
#endif
