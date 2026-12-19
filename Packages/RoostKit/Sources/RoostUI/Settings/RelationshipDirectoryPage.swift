#if canImport(UIKit)
  import RoostDomain
  import RoostIdentity
  import SwiftUI

  /// The accounts this account mutes or blocks on X, laid out as its sibling X muted words: one
  /// group of accounts that says so inside it when there are none, where they come from in its
  /// footer, and the page's own state (loading, a read that failed) in the last group.
  struct RelationshipDirectoryPage: View {
    let directory: RelationshipDirectory
    let owner: AccountRef
    let reading: ReadingServices
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.timelinePageVisible) private var pageVisible
    @State private var model = TimelinePageModel()
    @State private var shown = false

    private var query: QueryIdentity {
      QueryIdentity(
        account: owner.id, timeline: .relationshipDirectory, owner: owner.id.userID,
        child: directory.rawValue)
    }
    private var blocked: Bool { directory == .blocked }
    private var users: [UserRowModel] {
      guard model.owns(query: query, account: owner) else { return [] }
      return model.rows.flatMap(\.children).compactMap {
        if case .user(let user) = $0.content { user } else { nil }
      }
    }
    private var loading: Bool {
      model.phase == .idle || model.phase == .opening
        || model.state?.loads[.refresh].isLoading == true
    }
    private var failure: TimelineFailure? {
      for direction in [LoadDirection.refresh, .append] {
        if case .failed(let failure) = model.state?.loads[direction] { return failure }
      }
      return nil
    }

    var body: some View {
      let users = users
      ReadingList {
        Section {
          if users.isEmpty, !loading, failure == nil, model.phase != .failed {
            InlineState(
              empty: blocked ? Text("No blocked accounts yet") : Text("No muted accounts yet")
            )
            .accessibilityIdentifier("relationship-directory-empty")
          }
          ForEach(users, id: \.id) { user in
            RelationshipDirectoryRow(
              user: user, owner: owner, directory: directory, images: reading.images,
              environment: reading.network.environment)
          }
          if !users.isEmpty, TimelineContinuation.hasMore(in: model.state) {
            Button("Load more") { model.load(.append) }
              .disabled(
                model.cooldown.waiting || model.state?.loads[.append].isLoading == true
              )
              .readingLinkTint()
              .accessibilityIdentifier("relationship-directory-more")
          }
        } header: {
          Text(blocked ? "Blocked accounts" : "Muted accounts")
        } footer: {
          SettingsFooterLines {
            blocked
              ? Text("Accounts you block on X appear here.")
              : Text("Accounts you mute on X appear here.")
            Text(
              "X settings affect notifications and other X clients. Local filters stay on this device."
            )
          }
        }
        // The page's own state, last.
        if loading || failure != nil || model.phase == .failed || model.cooldown.waiting {
          Section {
            LocalRequestCooldownNotice(cooldown: model.cooldown)
            if loading {
              StatusRow(working: Text("Loading…"))
            } else if let failure {
              StatusRow(
                tone: .failure, Text(TimelineFailureLabel.key(failure)),
                retry: RetryAction(disabled: model.cooldown.waiting) { reload() })
            } else if model.phase == .failed {
              StatusRow(
                tone: .failure, Text("People could not be read"),
                retry: RetryAction(disabled: model.cooldown.waiting) { reload() })
            }
          }
        }
      }
      .refreshable { await refresh() }
      .accessibilityIdentifier("relationship-directory")
      .task(id: query) {
        if model.owns(query: query, account: owner) {
          model.refreshIfOlder(than: TimelineRefreshGate())
        } else {
          start()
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
      .onChange(of: pageVisible) { activity() }
      .onChange(of: reading.network.path) {
        model.networkPath(reading.network.path, renderingID: model.renderingID)
      }
    }

    private func start() {
      model.start(
        query: query, account: owner, reader: reading.reader, exposureActive: false,
        sceneActive: shown && scenePhase == .active && pageVisible, path: reading.network.path)
    }
    private func refresh() async {
      if !model.owns(query: query, account: owner) || model.phase == .failed {
        start()
        model.reload(notBefore: .now)
      } else {
        await model.refresh()
      }
    }
    private func reload() {
      if !model.owns(query: query, account: owner) || model.phase == .failed {
        start()
        model.reload(notBefore: .now)
      } else {
        model.reload()
      }
    }
    private func activity() {
      model.sceneActivity(
        shown && scenePhase == .active && pageVisible, renderingID: model.renderingID)
    }
  }
#endif
